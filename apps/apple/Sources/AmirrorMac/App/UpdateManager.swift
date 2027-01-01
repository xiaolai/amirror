import AppKit
import Darwin
import Foundation

public struct StableAppVersion: Comparable, Sendable, Equatable {
    public let parts: [Int]

    public init?(_ raw: String) {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "v", with: "", options: [.anchored])
        guard !cleaned.isEmpty else { return nil }
        let pieces = cleaned.split(separator: ".", omittingEmptySubsequences: false)
        guard !pieces.isEmpty, pieces.count <= 4 else { return nil }
        var nums: [Int] = []
        for piece in pieces {
            guard !piece.isEmpty, piece.allSatisfy(\.isNumber), let n = Int(piece) else { return nil }
            nums.append(n)
        }
        self.parts = nums
    }

    public static func < (lhs: StableAppVersion, rhs: StableAppVersion) -> Bool {
        let count = max(lhs.parts.count, rhs.parts.count)
        for idx in 0..<count {
            let l = idx < lhs.parts.count ? lhs.parts[idx] : 0
            let r = idx < rhs.parts.count ? rhs.parts[idx] : 0
            if l != r { return l < r }
        }
        return false
    }
}

private struct DirectoryIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init?(_ url: URL) {
        var info = stat()
        guard url.path.withCString({ stat($0, &info) }) == 0 else { return nil }
        self.device = info.st_dev
        self.inode = info.st_ino
    }
}

public enum UpdateInstallChannel: Equatable, Sendable {
    case homebrewCask(caskroom: URL, version: String)
    case sparkleEmbedded(frameworkURL: URL, feedURL: String, hasPublicKey: Bool)
    case localBuild
}

/// Honest update coordinator:
/// - Matches Homebrew Caskroom ownership by comparing installed `CFBundleShortVersionString`
///   against `<caskroom>/amirror/<version>/aMirror.app` (or legacy `amirror.app`) symlink identity across custom `PATH` prefixes.
/// - Dynamically loads embedded `Sparkle.framework` (`SPUStandardUpdaterController`) when present.
/// - Never fabricates `"EdDSA appcast verified"` strings on dev/local builds.
@MainActor
public final class UpdateManager: NSObject {
    public nonisolated static let githubLatestURL = URL(string: "https://api.github.com/repos/xiaolai/amirror/releases/latest")!
    public nonisolated static let homebrewCaskURL = URL(string: "https://raw.githubusercontent.com/xiaolai/homebrew-tap/HEAD/Casks/amirror.rb")!
    public static let defaultBundleName = "aMirror.app"

    private let bundleURL: URL
    private let environment: [String: String]
    private var sparkleBundle: Bundle?
    private var sparkleController: NSObject?
    private var sparkleActivated = false
    public private(set) var channel: UpdateInstallChannel
    public private(set) var isChecking = false
    public var onStatusChange: ((String) -> Void)?

    public var supportsAutomaticChecks: Bool {
        if case .sparkleEmbedded = channel { return sparkleActivated }
        return false
    }

    public init(
        bundleURL: URL = Bundle.main.bundleURL,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.bundleURL = bundleURL
        self.environment = environment
        self.channel = Self.detectChannel(bundleURL: bundleURL, environment: environment)
        super.init()
    }

    public static func bundleVersion(at url: URL) -> String? {
        // Read directly from disk (Foundation caches the running bundle's Info.plist).
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }
        return plist["CFBundleShortVersionString"] as? String
    }

    public static func bundleInfo(at url: URL) -> [String: Any] {
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return [:]
        }
        return plist
    }

    public static func candidateCaskrooms(bundleURL: URL, environment: [String: String]) -> Set<URL> {
        let resolved = bundleURL.resolvingSymlinksInPath()
        var prefixes = ["/opt/homebrew", "/usr/local"]
        if let prefix = environment["HOMEBREW_PREFIX"], prefix.hasPrefix("/") {
            prefixes.append(prefix)
        }
        let fm = FileManager.default
        for entry in (environment["PATH"] ?? "").split(separator: ":") where entry.hasPrefix("/") {
            let bin = URL(fileURLWithPath: String(entry), isDirectory: true)
            let brew = bin.appendingPathComponent("brew")
            if fm.isExecutableFile(atPath: brew.path) {
                prefixes.append(bin.deletingLastPathComponent().path)
                prefixes.append(brew.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().path)
            }
        }
        var rooms = Set(prefixes.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("Caskroom", isDirectory: true)
        })
        if let room = environment["HOMEBREW_CASKROOM"], room.hasPrefix("/") {
            rooms.insert(URL(fileURLWithPath: room, isDirectory: true))
        }
        for candidate in [bundleURL, resolved] {
            let comps = candidate.standardizedFileURL.pathComponents
            if let idx = comps.lastIndex(of: "Caskroom") {
                rooms.insert(URL(fileURLWithPath: NSString.path(withComponents: Array(comps[...idx])), isDirectory: true))
            }
        }
        return rooms
    }

    /// Compares installed `CFBundleShortVersionString` against `<caskroom>/amirror/<version>/aMirror.app` (or legacy `amirror.app`)
    /// symlink target identity (rejecting stale or unrelated Caskroom entries).
    public static func owningCaskrooms(bundleURL: URL, environment: [String: String]) -> Set<URL> {
        guard bundleURL.isFileURL else { return [] }
        let resolved = bundleURL.resolvingSymlinksInPath()
        guard let installedID = DirectoryIdentity(resolved),
              let version = bundleVersion(at: resolved),
              StableAppVersion(version) != nil else {
            return []
        }
        let fm = FileManager.default
        let candidates = [defaultBundleName, "amirror.app", resolved.lastPathComponent]
        return candidateCaskrooms(bundleURL: bundleURL, environment: environment).filter { room in
            let versionDir = room
                .appendingPathComponent("amirror", isDirectory: true)
                .appendingPathComponent(version, isDirectory: true)
            for name in candidates {
                let record = versionDir.appendingPathComponent(name)
                if (try? fm.destinationOfSymbolicLink(atPath: record.path)) != nil,
                   DirectoryIdentity(record.resolvingSymlinksInPath()) == installedID {
                    return true
                }
                if DirectoryIdentity(record.resolvingSymlinksInPath()) == installedID {
                    return true
                }
            }
            return false
        }
    }

    public static func detectChannel(bundleURL: URL, environment: [String: String]) -> UpdateInstallChannel {
        if let version = bundleVersion(at: bundleURL),
           let room = owningCaskrooms(bundleURL: bundleURL, environment: environment).sorted(by: { $0.path < $1.path }).first {
            return .homebrewCask(caskroom: room, version: version)
        }
        let fwURL = bundleURL.appendingPathComponent("Contents/Frameworks/Sparkle.framework", isDirectory: true)
        let fwBin = fwURL.appendingPathComponent("Sparkle")
        if FileManager.default.fileExists(atPath: fwBin.path) {
            let info = bundleInfo(at: bundleURL)
            let feed = (info["SUFeedURL"] as? String) ?? ""
            let pubKey = (info["SUPublicEDKey"] as? String) ?? ""
            return .sparkleEmbedded(frameworkURL: fwURL, feedURL: feed, hasPublicKey: !pubKey.isEmpty)
        }
        return .localBuild
    }

    public var statusSummary: String {
        switch channel {
        case let .homebrewCask(_, version):
            return SpinaStrings.tr("update_status_cask_fmt").replacingOccurrences(of: "{version}", with: version)
        case let .sparkleEmbedded(_, feedURL, hasPublicKey):
            if feedURL.isEmpty || !hasPublicKey {
                return SpinaStrings.tr("update_status_sparkle_unconfigured")
            }
            return SpinaStrings.tr(sparkleActivated ? "update_status_sparkle_active" : "update_status_sparkle_inactive")
        case .localBuild:
            return SpinaStrings.tr("update_status_local")
        }
    }

    public func activateSparkleIfEmbedded(automaticChecks: Bool) {
        guard case let .sparkleEmbedded(fwURL, feedURL, hasPublicKey) = channel,
              !feedURL.isEmpty, hasPublicKey else {
            return
        }
        guard sparkleController == nil else {
            setSparkleAutomaticChecks(automaticChecks)
            return
        }
        guard let bundle = Bundle(url: fwURL), bundle.load(),
              let cls = NSClassFromString("SPUStandardUpdaterController") as? NSObject.Type else {
            onStatusChange?("Sparkle framework embedded but failed to load")
            return
        }
        sparkleBundle = bundle
        let initSel = NSSelectorFromString("initWithStartingUpdater:updaterDelegate:userDriverDelegate:")
        guard cls.instancesRespond(to: initSel),
              let imp = cls.instanceMethod(for: initSel),
              let obj = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue() as? NSObject else {
            onStatusChange?("Sparkle updater controller unavailable")
            return
        }
        typealias InitIMP = @convention(c) (AnyObject, Selector, Bool, AnyObject?, AnyObject?) -> Unmanaged<NSObject>
        let fn = unsafeBitCast(imp, to: InitIMP.self)
        let controller = fn(obj, initSel, true, nil, nil).takeRetainedValue()
        sparkleController = controller
        sparkleActivated = true
        setSparkleAutomaticChecks(automaticChecks)
        onStatusChange?(statusSummary)
    }

    public func setSparkleAutomaticChecks(_ enabled: Bool) {
        guard let controller = sparkleController,
              let updater = controller.value(forKey: "updater") as? NSObject else {
            return
        }
        updater.setValue(enabled, forKey: "automaticallyChecksForUpdates")
    }

    public func checkForUpdates(automaticChecks: Bool) {
        channel = Self.detectChannel(bundleURL: bundleURL, environment: environment)
        switch channel {
        case .sparkleEmbedded:
            activateSparkleIfEmbedded(automaticChecks: automaticChecks)
            if let controller = sparkleController {
                let sel = NSSelectorFromString("checkForUpdates:")
                if controller.responds(to: sel) {
                    _ = controller.perform(sel, with: nil)
                    onStatusChange?("Sparkle update check started")
                    return
                }
            }
            onStatusChange?("Sparkle updater unavailable in this bundle")
        case .homebrewCask:
            performRemoteCheck(homebrew: true)
        case .localBuild:
            performRemoteCheck(homebrew: false)
        }
    }

    private func performRemoteCheck(homebrew: Bool) {
        guard !isChecking else { return }
        isChecking = true
        let baseStatus = statusSummary
        let installed = Self.bundleVersion(at: bundleURL)
        onStatusChange?("Checking for updates…")
        Task { @MainActor [weak self] in
            defer { self?.isChecking = false }
            let result = await Self.fetchLatestVersion(homebrew: homebrew)
            guard let self else { return }
            switch result {
            case let .success(latest):
                if let installed,
                   let cur = StableAppVersion(installed),
                   let cand = StableAppVersion(latest),
                   cur < cand {
                    self.onStatusChange?(
                        homebrew
                            ? "Version \(latest) available via brew upgrade --cask xiaolai/tap/amirror"
                            : "Version \(latest) available (local build — Sparkle framework not embedded)"
                    )
                } else {
                    self.onStatusChange?(
                        homebrew
                            ? "Up to date (\(installed ?? latest)) via Homebrew Cask"
                            : "\(baseStatus) • latest \(latest)"
                    )
                }
            case let .failure(err):
                self.onStatusChange?("\(baseStatus) • \(err.message)")
            }
        }
    }

    private nonisolated static func fetchLatestVersion(homebrew: Bool) async -> Result<String, AmirrorMessageError> {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let url = homebrew ? homebrewCaskURL : githubLatestURL
        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return .failure(AmirrorMessageError("update feed unreachable"))
            }
            if homebrew {
                let text = String(decoding: data, as: UTF8.self)
                if let range = text.range(of: #"version\s+"([^"]+)""#, options: .regularExpression) {
                    let match = String(text[range])
                    let parts = match.split(separator: "\"")
                    if parts.count >= 2 { return .success(String(parts[1])) }
                }
                return .failure(AmirrorMessageError("unparseable cask version"))
            }
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let tag = obj["tag_name"] as? String else {
                return .failure(AmirrorMessageError("invalid release response"))
            }
            return .success(tag.replacingOccurrences(of: "v", with: "", options: [.anchored]))
        } catch {
            return .failure(AmirrorMessageError("update check failed: \(error.localizedDescription)"))
        }
    }
}

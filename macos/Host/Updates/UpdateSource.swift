import Foundation

struct UpdateRelease: Sendable {
    let version: String
    let notesURL: URL

    func isNewer(than installed: String) -> Bool {
        guard let candidate = StableVersion(version), let current = StableVersion(installed) else {
            return false
        }
        return current.parts.lexicographicallyPrecedes(candidate.parts)
    }
}

enum UpdateSource {
    private static let githubLatest = URL(string: "https://api.github.com/repos/xiaolai/amirror/releases/latest")!
    private static let tapCask = URL(string: "https://raw.githubusercontent.com/xiaolai/homebrew-tap/HEAD/Casks/amirror.rb")!
    private static let releaseNotes = URL(string: "https://github.com/xiaolai/amirror/releases/tag/")!
    private static let githubLimit = 512 * 1024
    private static let caskLimit = 16 * 1024
    private static let bundleName = "amirror.app"

    static func isHomebrewInstall(bundleURL: URL) -> Bool {
        isHomebrewInstall(bundleURL: bundleURL, environment: ProcessInfo.processInfo.environment)
    }

    static func isHomebrewInstall(bundleURL: URL, environment: [String: String]) -> Bool {
        !owningCaskrooms(bundleURL: bundleURL, environment: environment).isEmpty
    }

    static func owningCaskrooms(bundleURL: URL, environment: [String: String]) -> Set<URL> {
        guard bundleURL.isFileURL else { return [] }
        let bundle = bundleURL.resolvingSymlinksInPath()
        guard let identity = DirectoryIdentity(bundle),
              let version = bundleVersion(at: bundle),
              StableVersion(version) != nil
        else { return [] }

        let files = FileManager.default
        return caskrooms(bundleURLs: [bundleURL, bundle], environment: environment).filter { room in
            // Homebrew moves the app to the chosen app directory, then links back to it.
            let record = room.appendingPathComponent("amirror", isDirectory: true)
                .appendingPathComponent(version, isDirectory: true)
                .appendingPathComponent(bundleName)
            return (try? files.destinationOfSymbolicLink(atPath: record.path)) != nil
                && DirectoryIdentity(record.resolvingSymlinksInPath()) == identity
        }
    }

    static func bundleVersion(at url: URL) -> String? {
        // Read from disk. Foundation may cache the running bundle's Info.plist across replacement.
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return plist["CFBundleShortVersionString"] as? String
    }

    private static func caskrooms(bundleURLs: [URL], environment: [String: String]) -> Set<URL> {
        var prefixes = ["/opt/homebrew", "/usr/local"]
        if let prefix = environment["HOMEBREW_PREFIX"], prefix.hasPrefix("/") {
            prefixes.append(prefix)
        }

        let files = FileManager.default
        for directory in (environment["PATH"] ?? "").split(separator: ":") where directory.hasPrefix("/") {
            let bin = URL(fileURLWithPath: String(directory), isDirectory: true)
            let brew = bin.appendingPathComponent("brew")
            if files.isExecutableFile(atPath: brew.path) {
                prefixes.append(bin.deletingLastPathComponent().path)
                prefixes.append(brew.resolvingSymlinksInPath().deletingLastPathComponent()
                    .deletingLastPathComponent().path)
            }
        }

        var rooms = Set(prefixes.map {
            URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("Caskroom", isDirectory: true)
        })
        if let room = environment["HOMEBREW_CASKROOM"], room.hasPrefix("/") {
            rooms.insert(URL(fileURLWithPath: room, isDirectory: true))
        }
        for bundleURL in bundleURLs {
            let components = bundleURL.standardizedFileURL.pathComponents
            if let index = components.lastIndex(of: "Caskroom") {
                rooms.insert(URL(fileURLWithPath: NSString.path(withComponents: Array(components[...index])),
                                 isDirectory: true))
            }
        }
        return rooms
    }

    static func latest(homebrew: Bool) async throws -> UpdateRelease {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        return try await latest(homebrew: homebrew) { url, limit in
            var request = URLRequest(url: url)
            request.setValue("amirror", forHTTPHeaderField: "User-Agent")
            request.setValue(homebrew ? "text/plain" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request, delegate: RejectRedirects())
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url else {
                throw DiscoveryError.unavailable
            }
            guard http.expectedContentLength <= Int64(limit) else {
                throw DiscoveryError.invalidResponse
            }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw DiscoveryError.invalidResponse }
                data.append(byte)
            }
            return data
        }
    }

    static func latest(
        homebrew: Bool,
        fetch: (URL, Int) async throws -> Data
    ) async throws -> UpdateRelease {
        if homebrew {
            let data = try await fetch(tapCask, caskLimit)
            let version = try caskVersion(data)
            return UpdateRelease(version: version, notesURL: releaseNotes.appendingPathComponent("v" + version))
        }

        let data = try await fetch(githubLatest, githubLimit)
        guard data.count <= githubLimit,
              let release = try? JSONDecoder().decode(GitHubRelease.self, from: data),
              !release.draft, !release.prerelease
        else { throw DiscoveryError.invalidResponse }

        let version = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
        guard StableVersion(version) != nil else { throw DiscoveryError.invalidResponse }
        return UpdateRelease(version: version, notesURL: releaseNotes.appendingPathComponent(release.tag_name))
    }

    private static func caskVersion(_ data: Data) throws -> String {
        guard data.count <= caskLimit, let source = String(data: data, encoding: .utf8) else {
            throw DiscoveryError.invalidResponse
        }
        // Read the tap's static version stanza and require its standard release asset URL.
        // A cask using computed or multiple versions needs a separate update metadata format.
        let lines = source.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let versionLines = lines.filter { $0.range(of: #"^version\b"#, options: .regularExpression) != nil }
        let download = #"url "https://github.com/xiaolai/amirror/releases/download/v#{version}/amirror-#{version}.zip""#
        guard lines.first == #"cask "amirror" do"#, lines.last == "end",
              versionLines.count == 1, let stanza = versionLines.first, lines.dropFirst().first == stanza,
              stanza.hasPrefix(#"version ""#), stanza.hasSuffix("\""),
              lines.contains(download), lines.contains(#"app "amirror.app""#)
        else { throw DiscoveryError.invalidResponse }
        let version = String(stanza.dropFirst("version \"".count).dropLast())
        guard StableVersion(version) != nil else { throw DiscoveryError.invalidResponse }
        return version
    }

    private struct GitHubRelease: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }

    private enum DiscoveryError: Error {
        case unavailable
        case invalidResponse
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private struct DirectoryIdentity: Equatable {
        let device: NSNumber
        let inode: NSNumber

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeDirectory,
                  let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber
            else { return nil }
            self.device = device
            self.inode = inode
        }
    }
}

private struct StableVersion {
    let parts: [Int]

    init?(_ string: String) {
        guard string.utf8.count <= 32 else { return nil }
        let components = string.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(components.count) else { return nil }
        let numbers = components.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int(part)
        }
        guard numbers.count == components.count else { return nil }
        parts = numbers + Array(repeating: 0, count: 3 - numbers.count)
    }
}

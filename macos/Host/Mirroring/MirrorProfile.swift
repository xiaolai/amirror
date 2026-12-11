import Foundation

enum VideoQuality: String, Codable, CaseIterable, Identifiable {
    case compact = "Low bandwidth", balanced = "Balanced", sharp = "High quality", original = "Native resolution"
    var id: Self { self }
    var arguments: [String] {
        switch self {
        case .compact: ["--max-size=1024", "--video-bit-rate=2M"]
        case .balanced: ["--max-size=1920", "--video-bit-rate=8M"]
        case .sharp: ["--max-size=2560", "--video-bit-rate=16M"]
        case .original: ["--video-bit-rate=24M"]
        }
    }
}

enum DeviceFrameStyle: String, Codable, CaseIterable {
    case plain, auto, phone, pixel, flip, book, tablet
    var title: String {
        switch self {
        case .auto: "Match device"
        case .phone: "Phone"
        case .pixel: "Pixel"
        case .flip: "Flip phone"
        case .book: "Book foldable"
        case .tablet: "Tablet"
        case .plain: "No frame"
        }
    }
}

enum ClipboardSyncMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case textOnly
    case textAndImages

    var id: Self { self }

    var title: String {
        switch self {
        case .off: "Off"
        case .textOnly: "Text Only"
        case .textAndImages: "Text & Images"
        }
    }

    var syncsText: Bool { self != .off }
    var syncsImages: Bool { self == .textAndImages }
}

struct MirrorProfile: Codable, Equatable {
    var quality = VideoQuality.balanced
    var fps = 60
    var audio = true
    var display = -1
    var reconnect = true
    private var clipboardMode: ClipboardSyncMode?
    private var syncClipboard: Bool?
    var clipboardSyncMode: ClipboardSyncMode {
        get {
            if let clipboardMode { return clipboardMode }
            if let syncClipboard { return syncClipboard ? .textOnly : .off }
            return .textAndImages
        }
        set {
            clipboardMode = newValue
            syncClipboard = newValue != .off
        }
    }
    var sharedClipboard: Bool {
        get { clipboardSyncMode != .off }
        set {
            if newValue {
                if clipboardSyncMode == .off { clipboardSyncMode = .textOnly }
            } else {
                clipboardSyncMode = .off
            }
        }
    }
    private var frameStyle: DeviceFrameStyle?
    private var keepScreenAwake: Bool?
    /// Last View-menu zoom as a fraction of the phone's native resolution. Nil means fit the screen.
    var windowZoom: Double?

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        quality = try container.decodeIfPresent(VideoQuality.self, forKey: .quality) ?? .balanced
        fps = try container.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        audio = try container.decodeIfPresent(Bool.self, forKey: .audio) ?? true
        display = try container.decodeIfPresent(Int.self, forKey: .display) ?? -1
        reconnect = try container.decodeIfPresent(Bool.self, forKey: .reconnect) ?? true
        clipboardMode = try container.decodeIfPresent(ClipboardSyncMode.self, forKey: .clipboardMode)
        syncClipboard = try container.decodeIfPresent(Bool.self, forKey: .syncClipboard)
        frameStyle = try container.decodeIfPresent(DeviceFrameStyle.self, forKey: .frameStyle)
        keepScreenAwake = try container.decodeIfPresent(Bool.self, forKey: .keepScreenAwake)
        windowZoom = try container.decodeIfPresent(Double.self, forKey: .windowZoom)
    }

    var keepsPhoneScreenAwake: Bool {
        get { keepScreenAwake ?? false }
        set { keepScreenAwake = newValue ? true : nil }
    }

    var preferredFrame: DeviceFrameStyle {
        get { frameStyle ?? .plain }
        set { frameStyle = newValue }
    }

    func requiresViewerRestart(from previous: Self) -> Bool {
        preferredFrame != previous.preferredFrame || display != previous.display ||
            quality != previous.quality || fps != previous.fps ||
            sharedClipboard != previous.sharedClipboard || audio != previous.audio
    }

    var arguments: [String] {
        // UniversalClipboardHub owns clipboard sync; disable scrcpy's built-in autosync to avoid dual-sync races.
        var options = quality.arguments + ["--max-fps=\(fps)", "--display-id=\(max(0, display))", "--no-clipboard-autosync"]
        if !audio { options.append("--no-audio") }
        if keepsPhoneScreenAwake {
            // scrcpy takes seconds and stores the Android timeout in signed 32-bit milliseconds.
            let timeoutSeconds = Int32.max / 1_000
            options.append("--screen-off-timeout=\(timeoutSeconds)")
        }
        return options
    }

    static func read(_ id: String) -> Self {
        guard let data = UserDefaults.standard.data(forKey: "mirror.profile." + id),
              let profile = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return profile
    }

    func save(_ id: String) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "mirror.profile." + id)
        }
    }
}

struct AndroidDisplay: Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let dimensions: String
    let physicalID: String?
    var title: String { "Display \(id) · \(name)" + (dimensions.isEmpty ? "" : " · " + dimensions) }

    static func parse(_ output: String) -> [Self] {
        func match(_ line: String, _ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let item = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let range = Range(item.range(at: 1), in: line) else { return nil }
            return String(line[range])
        }
        var found: [Int: Self] = [:]
        for raw in output.split(separator: "\n") {
            let line = String(raw)
            guard line.contains("mBaseDisplayInfo=DisplayInfo{") || line.hasPrefix("Display id ") else { continue }
            guard let digits = match(line, #"\bdisplayId\s+(\d+)"#) ?? match(line, #"^Display id (\d+)"#),
                  let id = Int(digits), found[id] == nil else { continue }
            found[id] = Self(id: id, name: match(line, #"DisplayInfo\{"([^"]+)""#) ?? "Android display",
                             dimensions: match(line, #"\breal (\d+ x \d+)"#)?.replacingOccurrences(of: " x ", with: "×") ?? "",
                             physicalID: match(line, #"uniqueId\s+"local:(\d+)""#))
        }
        return found.values.sorted { $0.id < $1.id }
    }
}

struct CaptureError: LocalizedError {
    let text: String
    var errorDescription: String? { text }
}

import Foundation
import Security

// MARK: - Wireless ADB Setup (QR Pairing, USB -> Wi-Fi, Saved Endpoints)

public struct SavedWirelessEndpoint: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var alias: String
    public var hostPort: String
    public var hardwareSerial: String?

    public init(
        id: UUID = UUID(),
        alias: String,
        hostPort: String,
        hardwareSerial: String? = nil
    ) {
        self.id = id
        self.alias = alias
        self.hostPort = hostPort
        self.hardwareSerial = hardwareSerial
    }
}

public enum SavedWirelessEndpointStore {
    public static let storageKey = "wireless.savedEndpoints.v1"

    public static func load(from defaults: UserDefaults) -> [SavedWirelessEndpoint] {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([SavedWirelessEndpoint].self, from: data) else {
            return []
        }
        return decoded
    }

    public static func save(_ endpoints: [SavedWirelessEndpoint], to defaults: UserDefaults) {
        if let encoded = try? JSONEncoder().encode(endpoints) {
            defaults.set(encoded, forKey: storageKey)
        }
    }
}

public enum WirelessAdbHelper {
    public struct PairingCredentials: Equatable, Sendable {
        public let serviceName: String
        public let password: String

        public init(serviceName: String, password: String) {
            self.serviceName = serviceName
            self.password = password
        }

        public var qrPayload: String {
            "WIFI:T:ADB;S:\(serviceName);P:\(password);;"
        }
    }

    public static func randomHex(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: max(1, byteCount))
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func generatePairingCredentials() -> PairingCredentials {
        PairingCredentials(
            serviceName: "amirror-\(randomHex(byteCount: 4))",
            password: randomHex(byteCount: 8)
        )
    }

    public static func qrPayload(serviceName: String, password: String) -> String {
        PairingCredentials(serviceName: serviceName, password: password).qrPayload
    }

    public static func validateIPv4(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let val = Int(part), (0...255).contains(val) else {
                return nil
            }
            if part.count > 1 && part.hasPrefix("0") { return nil }
            octets.append(val)
        }
        if octets[0] == 0 || octets[0] == 127 { return nil }
        return trimmed
    }

    public static func validateHostPort(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "'" || $0 == "\"" || $0 == ";" || $0 == "`" || $0 == "$" }) else {
            return nil
        }
        let host: String
        let portString: String
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]"),
                  close < trimmed.endIndex,
                  trimmed.index(after: close) < trimmed.endIndex,
                  trimmed[trimmed.index(after: close)] == ":" else {
                return nil
            }
            host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            portString = String(trimmed[trimmed.index(close, offsetBy: 2)...])
            guard !host.isEmpty, host.allSatisfy({ $0.isASCII && ($0.isHexDigit || $0 == ":") }) else {
                return nil
            }
        } else {
            guard let colon = trimmed.lastIndex(of: ":"),
                  trimmed.firstIndex(of: ":") == colon else {
                return nil
            }
            host = String(trimmed[..<colon])
            portString = String(trimmed[trimmed.index(after: colon)...])
            let validHost = !host.isEmpty
                && !host.hasPrefix(".")
                && !host.hasSuffix(".")
                && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
            guard validHost else { return nil }
            // Reject dotted all-numeric strings that aren't valid IPv4 octets.
            if host.allSatisfy({ $0.isNumber || $0 == "." }) && validateIPv4(host) == nil {
                return nil
            }
        }
        guard !portString.isEmpty,
              portString.allSatisfy({ $0.isASCII && $0.isNumber }),
              let port = Int(portString),
              (1...65535).contains(port) else {
            return nil
        }
        return trimmed.hasPrefix("[") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    public static func validatePairingCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 6, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return trimmed
    }

    /// Parses `wlan0` IPv4 from `ip -f inet addr show wlan0`, falling back to `ip route`.
    public static func parseWlanIPv4(ipAddrOutput: String, ipRouteOutput: String = "") -> String? {
        for rawLine in ipAddrOutput.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let range = line.range(of: "inet ") else { continue }
            let rest = line[range.upperBound...]
            let token = rest.prefix { $0 != "/" && !$0.isWhitespace }
            if let ip = validateIPv4(String(token)) {
                return ip
            }
        }
        for rawLine in ipRouteOutput.split(whereSeparator: \.isNewline) {
            let tokens = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            if let idx = tokens.firstIndex(of: "src"), idx + 1 < tokens.count,
               let ip = validateIPv4(tokens[idx + 1]) {
                return ip
            }
        }
        return nil
    }

    public static func friendlyErrorMessage(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("failed to authenticate")
            || lower.contains("wrong password")
            || lower.contains("pairing code")
            || lower.contains("protocol fault")
            || lower.contains("unauthorized") {
            return "Pairing refused. Check the 6-digit code, unlock the phone, and confirm Wireless debugging is enabled."
        }
        if lower.contains("connection refused") {
            return "Connection refused. Unlock the phone and re-enable Wireless debugging (ports change when toggled off)."
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return "Connection timed out. Confirm the Mac and phone are on the same Wi-Fi or Tailscale network."
        }
        if lower.contains("no route to host")
            || lower.contains("unreachable")
            || lower.contains("failed to connect")
            || lower.contains("cannot connect") {
            return "Host unreachable. Check the IP address and port, and verify Wireless debugging is active."
        }
        if lower.contains("no such file") || lower.contains("adb") && lower.contains("not found") {
            return "ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Wireless ADB operation failed." : cleaned
    }
}

// MARK: - Audio Source Presets (verified via dexdump on scrcpy-server 5.0.1)

public enum AudioSourcePreset: String, CaseIterable, Identifiable, Sendable {
    case output
    case playback
    case playbackDup
    case mic

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .output: "Device Output (Default)"
        case .playback: "Playback (App Audio)"
        case .playbackDup: "Playback + Phone Speaker (Dup)"
        case .mic: "Microphone"
        }
    }

    /// Exact `audio_source` value verified in `com.genymobile.scrcpy.audio.AudioSource`.
    public var scrcpyAudioSource: String {
        switch self {
        case .output: "output"
        case .playback, .playbackDup: "playback"
        case .mic: "mic"
        }
    }

    public var audioDup: Bool {
        self == .playbackDup
    }

    public static func normalize(_ raw: String?) -> AudioSourcePreset {
        guard let raw else { return .output }
        return AudioSourcePreset(rawValue: raw) ?? .output
    }
}

// MARK: - Per-Device Settings Profiles (`ro.serialno`)

public struct DeviceProfile: Codable, Equatable, Sendable {
    public var videoQuality: String?
    public var videoCodec: String?
    public var targetFps: Int?
    public var audioEnabled: Bool?
    public var audioSource: String?
    public var autoTurnScreenOff: Bool?
    public var powerOffOnClose: Bool?
    public var directHidKeyMode: Bool?
    public var clipboardAutoSyncEnabled: Bool?

    public init(
        videoQuality: String? = nil,
        videoCodec: String? = nil,
        targetFps: Int? = nil,
        audioEnabled: Bool? = nil,
        audioSource: String? = nil,
        autoTurnScreenOff: Bool? = nil,
        powerOffOnClose: Bool? = nil,
        directHidKeyMode: Bool? = nil,
        clipboardAutoSyncEnabled: Bool? = nil
    ) {
        self.videoQuality = videoQuality
        self.videoCodec = videoCodec
        self.targetFps = targetFps
        self.audioEnabled = audioEnabled
        self.audioSource = audioSource
        self.autoTurnScreenOff = autoTurnScreenOff
        self.powerOffOnClose = powerOffOnClose
        self.directHidKeyMode = directHidKeyMode
        self.clipboardAutoSyncEnabled = clipboardAutoSyncEnabled
    }

    public var hasOverrides: Bool {
        videoQuality != nil
            || videoCodec != nil
            || targetFps != nil
            || audioEnabled != nil
            || audioSource != nil
            || autoTurnScreenOff != nil
            || powerOffOnClose != nil
            || directHidKeyMode != nil
            || clipboardAutoSyncEnabled != nil
    }
}

public final class DeviceProfileStore {
    public static let storageKey = "device.profiles.v1"
    private let defaults: UserDefaults
    private var profiles: [String: DeviceProfile]

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: DeviceProfile].self, from: data) {
            self.profiles = decoded
        } else {
            self.profiles = [:]
        }
    }

    public static func profileKey(hardwareSerial: String?, transportSerial: String) -> String {
        let trimmedHw = hardwareSerial?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmedHw.isEmpty ? transportSerial : trimmedHw
    }

    public func profile(forKey key: String) -> DeviceProfile? {
        profiles[key]
    }

    public func hasOverrides(forKey key: String) -> Bool {
        profiles[key]?.hasOverrides == true
    }

    public func update(forKey key: String, _ mutate: (inout DeviceProfile) -> Void) {
        var entry = profiles[key] ?? DeviceProfile()
        mutate(&entry)
        if entry.hasOverrides {
            profiles[key] = entry
        } else {
            profiles.removeValue(forKey: key)
        }
        persist()
    }

    public func removeProfile(forKey key: String) {
        profiles.removeValue(forKey: key)
        persist()
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(profiles) {
            defaults.set(encoded, forKey: Self.storageKey)
        }
    }
}

// MARK: - Device Battery HUD

public struct DeviceBatteryInfo: Equatable, Sendable {
    public let level: Int
    public let scale: Int
    public let acPowered: Bool
    public let usbPowered: Bool
    public let wirelessPowered: Bool
    public let statusCode: Int?

    public init(
        level: Int,
        scale: Int,
        acPowered: Bool,
        usbPowered: Bool,
        wirelessPowered: Bool,
        statusCode: Int? = nil
    ) {
        self.level = level
        self.scale = max(1, scale)
        self.acPowered = acPowered
        self.usbPowered = usbPowered
        self.wirelessPowered = wirelessPowered
        self.statusCode = statusCode
    }

    public var percentage: Int {
        let ratio = Double(level) / Double(max(1, scale))
        return max(0, min(100, Int((ratio * 100.0).rounded())))
    }

    public var isCharging: Bool {
        acPowered || usbPowered || wirelessPowered || statusCode == 2
    }

    public var symbolName: String {
        if isCharging {
            return "battery.100percent.bolt"
        }
        switch percentage {
        case 88...100: return "battery.100percent"
        case 63..<88: return "battery.75percent"
        case 38..<63: return "battery.50percent"
        case 13..<38: return "battery.25percent"
        default: return "battery.0percent"
        }
    }

    public var accessibilitySummary: String {
        isCharging ? "Battery \(percentage) percent, charging" : "Battery \(percentage) percent"
    }

    public static func parse(dumpsysOutput: String) -> DeviceBatteryInfo? {
        var level: Int?
        var scale: Int?
        var ac = false
        var usb = false
        var wireless = false
        var status: Int?

        for rawLine in dumpsysOutput.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "level":
                level = Int(value)
            case "scale":
                scale = Int(value)
            case "AC powered":
                ac = value.lowercased() == "true"
            case "USB powered":
                usb = value.lowercased() == "true"
            case "Wireless powered":
                wireless = value.lowercased() == "true"
            case "status":
                status = Int(value)
            default:
                continue
            }
        }
        guard let level, let scale, scale > 0, (0...scale).contains(level) else {
            return nil
        }
        return DeviceBatteryInfo(
            level: level,
            scale: scale,
            acPowered: ac,
            usbPowered: usb,
            wirelessPowered: wireless,
            statusCode: status
        )
    }
}

// MARK: - One-Click URL Handoff

public enum UrlHandoffHelper {
    public static func validate(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline || $0.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) }) else {
            return nil
        }
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host,
              !host.isEmpty,
              let url = comps.url else {
            return nil
        }
        return url
    }

    public static func posixSingleQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    /// Builds `adb shell am start -a VIEW -d '<url>'` args.
    /// Single-quoting `-d` is required because Android `adb shell` concatenates arguments and
    /// passes them to remote POSIX `/bin/sh`, where unquoted `&`, `;`, `$`, or `'` would execute
    /// or split the URL instead of forwarding it literally to `am start`.
    public static func buildAdbArgs(serial: String, url: URL) -> [String] {
        [
            "-s",
            serial,
            "shell",
            "am",
            "start",
            "-a",
            "android.intent.action.VIEW",
            "-d",
            posixSingleQuote(url.absoluteString),
        ]
    }

    public static func clipboardPrefillURL(from pasteboardString: String?) -> String {
        guard let pasteboardString, let url = validate(pasteboardString) else {
            return ""
        }
        return url.absoluteString
    }
}

// MARK: - Trackpad Pinch-to-Zoom & Flex Virtual Display Sizing

public struct PinchGestureHelper: Equatable, Sendable {
    public enum Source: Hashable, Sendable {
        case magnify
        case rotate
    }

    public struct PointerPoint: Equatable, Sendable {
        public let pointerId: UInt64
        public let action: UInt32
        public let x: Double
        public let y: Double

        public init(pointerId: UInt64, action: UInt32, x: Double, y: Double) {
            self.pointerId = pointerId
            self.action = action
            self.x = x
            self.y = y
        }
    }

    public private(set) var isActive = false
    public private(set) var anchorX: Double = 0.5
    public private(set) var anchorY: Double = 0.5
    public private(set) var halfSpan: Double = MirrorMetrics.pinchInitialHalfSpan
    public private(set) var angleRadians: Double = 0.0
    public private(set) var displayWidth: Double = 1.0
    public private(set) var displayHeight: Double = 1.0
    private var activeSources: Set<Source> = []

    public init() {}

    public mutating func begin(anchorX: Double, anchorY: Double) -> [PointerPoint] {
        begin(anchorX: anchorX, anchorY: anchorY, source: .magnify)
    }

    public mutating func begin(
        anchorX: Double,
        anchorY: Double,
        source: Source,
        displayWidth: Double = 1.0,
        displayHeight: Double = 1.0
    ) -> [PointerPoint] {
        activeSources.insert(source)
        guard !isActive else {
            return []
        }
        let clampedX = Self.clampUnit(anchorX)
        let clampedY = Self.clampUnit(anchorY)
        self.isActive = true
        self.anchorX = clampedX
        self.anchorY = clampedY
        self.displayWidth = Self.sanitizeDimension(displayWidth)
        self.displayHeight = Self.sanitizeDimension(displayHeight)
        self.halfSpan = MirrorMetrics.pinchInitialHalfSpan
        self.angleRadians = 0.0
        return symmetricPair(action: 0)
    }

    public mutating func change(magnification: Double) -> [PointerPoint] {
        guard isActive, magnification.isFinite else { return [] }
        activeSources.insert(.magnify)
        let factor = max(0.05, 1.0 + magnification)
        halfSpan = min(
            MirrorMetrics.pinchMaxHalfSpan,
            max(MirrorMetrics.pinchMinHalfSpan, halfSpan * factor)
        )
        return symmetricPair(action: 2)
    }

    /// Applies a rotation delta in AppKit degrees (positive = counter-clockwise).
    /// Starts the gesture automatically when `rotate` arrives before `magnify`.
    public mutating func rotate(
        degrees: Double,
        anchorX: Double? = nil,
        anchorY: Double? = nil,
        displayWidth: Double? = nil,
        displayHeight: Double? = nil
    ) -> [PointerPoint] {
        guard degrees.isFinite else { return [] }
        return rotate(
            radians: -degrees * .pi / 180.0,
            anchorX: anchorX,
            anchorY: anchorY,
            displayWidth: displayWidth,
            displayHeight: displayHeight
        )
    }

    /// Applies a rotation delta in screen-space radians (Y-down).
    /// Starts the gesture automatically when not yet active.
    public mutating func rotate(
        radians: Double,
        anchorX: Double? = nil,
        anchorY: Double? = nil,
        displayWidth: Double? = nil,
        displayHeight: Double? = nil
    ) -> [PointerPoint] {
        guard radians.isFinite else { return [] }
        var output: [PointerPoint] = []
        if !isActive {
            output.append(
                contentsOf: begin(
                    anchorX: anchorX ?? 0.5,
                    anchorY: anchorY ?? 0.5,
                    source: .rotate,
                    displayWidth: displayWidth ?? 1.0,
                    displayHeight: displayHeight ?? 1.0
                )
            )
        } else {
            activeSources.insert(.rotate)
            if let displayWidth { self.displayWidth = Self.sanitizeDimension(displayWidth) }
            if let displayHeight { self.displayHeight = Self.sanitizeDimension(displayHeight) }
        }
        angleRadians += radians
        output.append(contentsOf: symmetricPair(action: 2))
        return output
    }

    public mutating func end() -> [PointerPoint] {
        guard isActive else {
            activeSources.removeAll()
            return []
        }
        activeSources.removeAll()
        return finalizeRelease()
    }

    public mutating func end(source: Source) -> [PointerPoint] {
        activeSources.remove(source)
        guard isActive, activeSources.isEmpty else {
            return []
        }
        return finalizeRelease()
    }

    private mutating func finalizeRelease() -> [PointerPoint] {
        let (first, second) = pairCoordinates()
        isActive = false
        angleRadians = 0.0
        // Release secondary pointer before primary so scrcpy emits ACTION_POINTER_UP then ACTION_UP.
        return [
            PointerPoint(pointerId: MirrorMetrics.pinchPointerIdSecond, action: 1, x: second.x, y: second.y),
            PointerPoint(pointerId: MirrorMetrics.pinchPointerIdFirst, action: 1, x: first.x, y: first.y),
        ]
    }

    private func symmetricPair(action: UInt32) -> [PointerPoint] {
        let (first, second) = pairCoordinates()
        return [
            PointerPoint(pointerId: MirrorMetrics.pinchPointerIdFirst, action: action, x: first.x, y: first.y),
            PointerPoint(pointerId: MirrorMetrics.pinchPointerIdSecond, action: action, x: second.x, y: second.y),
        ]
    }

    private func pairCoordinates() -> (first: (x: Double, y: Double), second: (x: Double, y: Double)) {
        // Compute rotated separation in pixel space so aspect ratios (e.g. 1080x2400) never cause unintended zoom.
        let w = displayWidth
        let h = displayHeight
        let radiusPx = halfSpan * min(w, h)
        let dx = (radiusPx * cos(angleRadians)) / w
        let dy = (radiusPx * sin(angleRadians)) / h
        let p1 = (Self.clampUnit(anchorX - dx), Self.clampUnit(anchorY - dy))
        let p2 = (Self.clampUnit(anchorX + dx), Self.clampUnit(anchorY + dy))
        return (p1, p2)
    }

    private static func sanitizeDimension(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 1.0 }
        return value
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return max(0.0, min(1.0, value))
    }

    public static func normalizeFlexDisplaySize(
        width: CGFloat,
        height: CGFloat,
        backingScale: CGFloat
    ) -> (width: UInt16, height: UInt16)? {
        guard width.isFinite, height.isFinite, backingScale.isFinite,
              width > 0, height > 0, backingScale > 0 else {
            return nil
        }
        let rawW = Int((width * backingScale).rounded())
        let rawH = Int((height * backingScale).rounded())
        let clampedW = max(MirrorMetrics.flexResizeMinSide, min(MirrorMetrics.flexResizeMaxSide, rawW)) & ~1
        let clampedH = max(MirrorMetrics.flexResizeMinSide, min(MirrorMetrics.flexResizeMaxSide, rawH)) & ~1
        return (UInt16(clampedW), UInt16(clampedH))
    }
}

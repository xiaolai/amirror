import AmirrorCoreFFI
import AppKit
import Foundation
import Observation

public struct AndroidDeviceRow: Identifiable, Hashable, Sendable {
    public let id: String
    public let serial: String
    public let displayName: String
    public let transportLabel: String
    public let online: Bool
    public let resolution: String
}

/// Parses `adb devices -l` output into structured `AndroidDeviceRow` items.
public enum AdbDeviceListParser {
    public static func parse(_ output: String) -> [AndroidDeviceRow] {
        var rows: [AndroidDeviceRow] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let state = parts[1]
            let online = state == "device"
            var model = serial
            for token in parts.dropFirst(2) {
                if let val = token.split(separator: ":", maxSplits: 1).dropFirst().first,
                   token.hasPrefix("model:") {
                    model = String(val).replacingOccurrences(of: "_", with: " ")
                }
            }
            let isWifi = serial.contains(":") || serial.contains("_adb-tls-connect")
            let transport = online ? (isWifi ? "Wi-Fi" : "USB") : state.capitalized
            rows.append(
                AndroidDeviceRow(
                    id: serial,
                    serial: serial,
                    displayName: model,
                    transportLabel: transport,
                    online: online,
                    resolution: online ? "Auto" : state
                )
            )
        }
        return rows
    }
}

/// Pure deterministic focus router for multi-mirror windows (refocus, close re-resolve, replace).
public struct MirrorSessionRouter: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let sessionId: UInt64
        public let serial: String
        public let displayId: Int
    }

    public private(set) var entries: [Entry] = []
    public private(set) var focusedSessionId: UInt64?

    public init() {}

    public mutating func register(sessionId: UInt64, serial: String, displayId: Int) {
        entries.removeAll { $0.sessionId == sessionId }
        entries.append(Entry(sessionId: sessionId, serial: serial, displayId: displayId))
        focusedSessionId = sessionId
    }

    public mutating func becomeKey(sessionId: UInt64) {
        if entries.contains(where: { $0.sessionId == sessionId }) {
            focusedSessionId = sessionId
        }
    }

    public mutating func close(sessionId: UInt64, keyWindowSessionId: UInt64?) {
        entries.removeAll { $0.sessionId == sessionId }
        if let keyId = keyWindowSessionId, entries.contains(where: { $0.sessionId == keyId }) {
            focusedSessionId = keyId
        } else if focusedSessionId == sessionId || focusedSessionId == nil {
            focusedSessionId = entries.last?.sessionId
        }
    }

    public func sessionIds(forSerial serial: String) -> [UInt64] {
        entries.filter { $0.serial == serial }.map(\.sessionId)
    }

    public var activeSerial: String? {
        guard let fid = focusedSessionId else { return entries.last?.serial }
        return entries.first { $0.sessionId == fid }?.serial ?? entries.last?.serial
    }
}

/// Physical display targeting & PNG integrity checks (mirrors `tests/macos/CaptureSmoke.swift`).
public enum DisplayCaptureHelper {
    public struct DisplayTarget: Equatable, Sendable {
        public let logicalId: Int
        public let physicalId: String

        public init(logicalId: Int, physicalId: String) {
            self.logicalId = logicalId
            self.physicalId = physicalId
        }
    }

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let pngIendChunk: [UInt8] = [
        0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ]

    public static func validatePNG(_ data: Data) -> Bool {
        let minLen = pngSignature.count + pngIendChunk.count
        guard data.count >= minLen else { return false }
        return data.prefix(pngSignature.count).elementsEqual(pngSignature)
            && data.suffix(pngIendChunk.count).elementsEqual(pngIendChunk)
    }

    public static func parsePhysicalDisplays(from dumpsys: String) -> [DisplayTarget] {
        var targets: [DisplayTarget] = []
        for rawLine in dumpsys.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("mBaseDisplayInfo=DisplayInfo{") || line.hasPrefix("DisplayDeviceInfo{") else {
                continue
            }
            guard line.contains("type INTERNAL") || line.contains("uniqueId=\"local:") || line.contains("uniqueId \"local:") else {
                continue
            }
            guard let logicalId = extractInt(after: ["displayId ", "displayId="], in: line),
                  let uniqueId = extractQuoted(after: ["uniqueId=\"", "uniqueId \""], in: line),
                  uniqueId.hasPrefix("local:") else {
                continue
            }
            let physical = String(uniqueId.dropFirst("local:".count))
            guard !physical.isEmpty else { continue }
            if !targets.contains(where: { $0.logicalId == logicalId }) {
                targets.append(DisplayTarget(logicalId: logicalId, physicalId: physical))
            }
        }
        return targets
    }

    public static func screenshotCommand(logicalDisplayId: Int, available: [DisplayTarget]) throws -> [String] {
        if available.count <= 1 && logicalDisplayId == 0 {
            return ["exec-out", "screencap", "-p"]
        }
        guard let target = available.first(where: { $0.logicalId == logicalDisplayId }),
              !target.physicalId.isEmpty else {
            throw AmirrorCoreError.invalidResponse
        }
        return ["exec-out", "screencap", "-p", "-d", target.physicalId]
    }

    private static func extractInt(after needles: [String], in line: String) -> Int? {
        for needle in needles {
            if let r = line.range(of: needle) {
                let digits = line[r.upperBound...].prefix { $0.isASCII && $0.isNumber }
                if let val = Int(digits) { return val }
            }
        }
        return nil
    }

    private static func extractQuoted(after needles: [String], in line: String) -> String? {
        for needle in needles {
            if let r = line.range(of: needle) {
                let rest = line[r.upperBound...]
                if let end = rest.firstIndex(of: "\"") {
                    return String(rest[..<end])
                }
            }
        }
        return nil
    }
}

@Observable
@MainActor
public final class AppState {
    private static let suiteName = "local.adbmirror.mac"
    private static let legacyClipboardKey = "amirror.defaults.clipboardSyncMode"
    private static let legacyProfilePrefix = "mirror.profile."
    private static var screenshotCounter: UInt64 = 0
    private enum Keys {
        static let videoQuality = "mirrorVideoQuality"
        static let targetFps = "mirrorTargetFps"
        static let audioEnabled = "mirrorAudioEnabled"
        static let autoReconnect = "mirrorAutoReconnect"
        static let keepScreenAwake = "mirrorKeepPhoneScreenAwake"
        static let clipboardSyncMode = "mirrorClipboardSyncMode"
        static let keepRunningInTray = "appKeepRunningInTray"
    }

    public var devices: [AndroidDeviceRow] = [] {
        didSet { syncMenuBar() }
    }
    public var selectedDeviceId: String? {
        didSet { syncMenuBar() }
    }
    public var showInspector = true
    public var activeMirrorSerial: String?
    public var statusMessage = "No Android device connected"
    public var coreStatus = "Initializing"

    private let defaults: UserDefaults
    private var isRefreshing = false
    private var pendingStartTokens: [String: UUID] = [:]
    private var trackerTask: Task<Void, Never>?

    // Persisted settings seeded from SpinaDefaults (with legacy v1.8.2 migration)
    public var videoQuality: String {
        didSet { defaults.set(videoQuality, forKey: Keys.videoQuality) }
    }
    public var targetFps: Int {
        didSet { defaults.set(targetFps, forKey: Keys.targetFps) }
    }
    public var audioEnabled: Bool {
        didSet { defaults.set(audioEnabled, forKey: Keys.audioEnabled) }
    }
    public var autoReconnect: Bool {
        didSet { defaults.set(autoReconnect, forKey: Keys.autoReconnect) }
    }
    public var keepScreenAwake: Bool {
        didSet { defaults.set(keepScreenAwake, forKey: Keys.keepScreenAwake) }
    }
    public var clipboardSyncMode: String {
        didSet { defaults.set(clipboardSyncMode, forKey: Keys.clipboardSyncMode) }
    }
    public var keepRunningInTray: Bool {
        didSet {
            defaults.set(keepRunningInTray, forKey: Keys.keepRunningInTray)
            AppDelegateState.shared.keepRunningInTray = keepRunningInTray
        }
    }

    public let coreClient: AmirrorCoreClient?
    private var mirrorWindows: [UInt64: MirrorWindowController] = [:]
    private var sessionRouter = MirrorSessionRouter()

    private static func normalizeClipboardMode(_ raw: String) -> String {
        // Migrate legacy image-sync defaults honestly to textOnly until Phase 3 (#3732).
        (raw == "textAndImages" || raw == "text_and_images") ? "textOnly" : raw
    }

    /// Reads explicit current `"off"` override first, then real legacy `MirrorProfile` fields
    /// (`clipboardMode` / `syncClipboard`) under `phone/<hw>`, `endpoint/<serial>`, `emulator/<serial>`,
    /// `phone/<serial>`, and bare `<serial>`, then legacy global default, then `SpinaDefaults`.
    public static func resolveInitialClipboardSyncMode(
        defaults: UserDefaults,
        deviceId: String? = nil,
        hardwareId: String? = nil
    ) -> String {
        let currentRaw = defaults.string(forKey: Keys.clipboardSyncMode)
        let currentNorm = currentRaw.map(normalizeClipboardMode)
        if let currentRaw, let currentNorm, currentNorm != currentRaw {
            defaults.set(currentNorm, forKey: Keys.clipboardSyncMode)
        }
        // Explicit current Settings "off" overrides legacy per-device enabled profiles.
        if currentNorm == "off" { return "off" }
        var keys: [String] = []
        if let hw = hardwareId, !hw.isEmpty {
            keys.append("\(legacyProfilePrefix)\(hw.hasPrefix("phone/") ? hw : "phone/\(hw)")")
            keys.append("\(legacyProfilePrefix)\(hw)")
        }
        if let d = deviceId, !d.isEmpty {
            let hasPfx = d.hasPrefix("phone/") || d.hasPrefix("endpoint/") || d.hasPrefix("emulator/")
            for pfx in hasPfx ? [""] : ["phone/", "endpoint/", "emulator/", ""] {
                let k = "\(legacyProfilePrefix)\(pfx)\(d)"
                if !keys.contains(k) { keys.append(k) }
            }
        }
        for key in keys {
            guard let data = defaults.data(forKey: key),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if let mode = obj["clipboardMode"] as? String { return normalizeClipboardMode(mode) }
            if let sync = obj["syncClipboard"] as? Bool { return sync ? "textOnly" : "off" }
        }
        if let currentNorm {
            return currentNorm
        }
        if let legacy = defaults.string(forKey: legacyClipboardKey) {
            let norm = normalizeClipboardMode(legacy)
            defaults.set(norm, forKey: Keys.clipboardSyncMode)
            return norm
        }
        return normalizeClipboardMode(SpinaDefaults.mirrorClipboardSyncMode)
    }

    public init(
        coreClient: AmirrorCoreClient? = nil,
        defaults: UserDefaults = UserDefaults(suiteName: "local.adbmirror.mac") ?? .standard
    ) {
        self.defaults = defaults
        let q = defaults.string(forKey: Keys.videoQuality) ?? SpinaDefaults.mirrorVideoQuality
        let fps = defaults.object(forKey: Keys.targetFps) != nil
            ? defaults.integer(forKey: Keys.targetFps)
            : SpinaDefaults.mirrorFps
        let audio = defaults.object(forKey: Keys.audioEnabled) != nil
            ? defaults.bool(forKey: Keys.audioEnabled)
            : SpinaDefaults.mirrorAudioEnabled
        let reconnect = defaults.object(forKey: Keys.autoReconnect) != nil
            ? defaults.bool(forKey: Keys.autoReconnect)
            : SpinaDefaults.mirrorAutoReconnect
        let awake = defaults.object(forKey: Keys.keepScreenAwake) != nil
            ? defaults.bool(forKey: Keys.keepScreenAwake)
            : SpinaDefaults.mirrorKeepPhoneScreenAwake
        let clip = Self.resolveInitialClipboardSyncMode(defaults: defaults)
        let tray = defaults.object(forKey: Keys.keepRunningInTray) != nil
            ? defaults.bool(forKey: Keys.keepRunningInTray)
            : SpinaDefaults.appKeepRunningInTray

        self.videoQuality = q
        self.targetFps = fps
        self.audioEnabled = audio
        self.autoReconnect = reconnect
        self.keepScreenAwake = awake
        self.clipboardSyncMode = clip
        self.keepRunningInTray = tray
        AppDelegateState.shared.keepRunningInTray = tray

        if let coreClient {
            self.coreClient = coreClient
            self.coreStatus = "Core ABI v\(coreClient.kernelAbiVersion) / Media v\(coreClient.mediaAbiVersion)"
        } else {
            do {
                let loaded = try AmirrorCoreClient()
                self.coreClient = loaded
                self.coreStatus = "Core ABI v\(loaded.kernelAbiVersion) / Media v\(loaded.mediaAbiVersion)"
            } catch {
                self.coreClient = nil
                self.coreStatus = "Core library unavailable"
            }
        }
    }

    public var selectedDevice: AndroidDeviceRow? {
        devices.first { $0.id == selectedDeviceId }
    }

    private var focusedMirrorWindow: MirrorWindowController? {
        if let id = sessionRouter.focusedSessionId, let win = mirrorWindows[id] {
            return win
        }
        return mirrorWindows.values.first
    }

    public static func locateAdbPath() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["ADB"], !env.isEmpty {
            candidates.append(env)
        }
        candidates.append(Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/adb").path)
        candidates.append("/opt/homebrew/bin/adb")
        candidates.append("/usr/local/bin/adb")
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/adb")
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    /// Standardizes on `Contents/Resources/scrcpy/scrcpy-server` (matching `packaging/third-party/package.sh`).
    public static func serverJarCandidates(
        bundleResourceURL: URL? = Bundle.main.resourceURL,
        env: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath
    ) -> [String] {
        var candidates: [String] = []
        if let explicit = env["AMIRROR_SCRCPY_SERVER_JAR"], !explicit.isEmpty {
            candidates.append(explicit)
        }
        if let res = bundleResourceURL {
            candidates.append(res.appendingPathComponent("scrcpy/scrcpy-server").path)
            candidates.append(res.appendingPathComponent("scrcpy-server.jar").path)
            candidates.append(res.appendingPathComponent("scrcpy-server-v5.0.1").path)
        }
        candidates.append("\(cwd)/packaging/third-party/cache/scrcpy-server-v5.0.1")
        return candidates
    }

    public static func locateServerJarPath() -> String? {
        let fm = FileManager.default
        return serverJarCandidates().first { fm.fileExists(atPath: $0) }
    }

    public static func nextScreenshotFilename(date: Date = Date()) -> String {
        screenshotCounter &+= 1
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return "aMirror-\(fmt.string(from: date))-\(screenshotCounter).png"
    }

    public func refreshDevices() {
        guard !isRefreshing else { return }
        guard let client = coreClient else {
            statusMessage = "Core library unavailable"
            return
        }
        guard let adbPath = Self.locateAdbPath() else {
            devices = []
            statusMessage = "No Android device connected (adb not found)"
            return
        }
        isRefreshing = true
        Task.detached { [weak self] in
            let outcome: Result<[AndroidDeviceRow], Error>
            do {
                let res = try client.adbExec(adbPath: adbPath, args: ["devices", "-l"], timeoutMs: 5_000)
                if res.ok, res.status == 0 {
                    let text = String(decoding: res.stdout, as: UTF8.self)
                    outcome = .success(AdbDeviceListParser.parse(text))
                } else {
                    let errText = String(decoding: res.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    let msg = res.error ?? (errText.isEmpty ? "adb devices exited \(res.status ?? -1)" : errText)
                    outcome = .failure(NSError(domain: "local.adbmirror.adb", code: Int(res.status ?? -1), userInfo: [NSLocalizedDescriptionKey: msg]))
                }
            } catch {
                outcome = .failure(error)
            }
            await MainActor.run {
                guard let self else { return }
                self.isRefreshing = false
                switch outcome {
                case let .success(rows):
                    self.devices = rows
                    if let sel = self.selectedDeviceId, !rows.contains(where: { $0.id == sel }) {
                        self.selectedDeviceId = rows.first?.id
                    } else if self.selectedDeviceId == nil {
                        self.selectedDeviceId = rows.first?.id
                    }
                    let onlineCount = rows.filter(\.online).count
                    self.statusMessage = onlineCount == 0
                        ? "No Android device connected"
                        : "\(onlineCount) device(s) ready"
                    self.followFoldablePostureChanges(adbPath: adbPath, rows: rows)
                case let .failure(err):
                    self.statusMessage = "Device scan failed: \(err.localizedDescription)"
                }
            }
        }
    }

    /// Starts periodic device & foldable-posture reconciliation (matching legacy `Sessions.sync`).
    public func startTrackingDevices() {
        guard trackerTask == nil else { return }
        trackerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refreshDevices()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    public func stopTrackingDevices() {
        trackerTask?.cancel()
        trackerTask = nil
    }

    private func followFoldablePostureChanges(adbPath: String, rows: [AndroidDeviceRow]) {
        guard let client = coreClient else { return }
        for win in mirrorWindows.values {
            let serial = win.deviceSerial
            guard pendingStartTokens[serial] == nil,
                  let dev = rows.first(where: { $0.serial == serial && $0.online }) else {
                continue
            }
            let currentDisplay = win.currentDisplayId
            let sid = win.mirrorSessionId
            Task.detached { [weak self] in
                // Ignore unresolved/ambiguous posture (`nil`) so cover mirror on display 7 stays live.
                guard let nextDisplay = Self.resolveActiveDisplayId(
                    client: client,
                    adbPath: adbPath,
                    serial: serial
                ), nextDisplay != currentDisplay else { return }
                await MainActor.run {
                    guard let self,
                          self.mirrorWindows[sid] != nil,
                          self.pendingStartTokens[serial] == nil else { return }
                    // Pass resolved foldable displayId directly (never discard & re-query).
                    self.startMirroring(dev, resolvedDisplayId: nextDisplay)
                }
            }
        }
    }

    private func qualityPreset() -> (maxSize: Int, bitRate: Int) {
        switch videoQuality {
        case "LowLatency": (1280, 4_000_000)
        case "HighDetail": (2560, 16_000_000)
        default: (1920, 8_000_000)
        }
    }

    public nonisolated static func resolveHardwareSerial(
        client: AmirrorCoreClient,
        adbPath: String,
        serial: String
    ) -> String? {
        let res = try? client.adbExec(
            adbPath: adbPath,
            args: ["-s", serial, "shell", "getprop", "ro.serialno"],
            timeoutMs: 2_000,
            maxBytes: 1024
        )
        guard let res, res.ok, res.status == 0, !res.stdoutTruncated else { return nil }
        let hw = String(decoding: res.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return hw.isEmpty || hw.contains(":") ? nil : hw
    }

    /// Returns `nil` when ADB fails or posture/panels are ambiguous (`unknown`), so callers never
    /// mistakenly tear down an active cover display (e.g. display 7) back to `0`.
    public nonisolated static func resolveActiveDisplayId(
        client: AmirrorCoreClient,
        adbPath: String,
        serial: String
    ) -> Int? {
        guard let disp = try? client.adbExec(
            adbPath: adbPath,
            args: ["-s", serial, "shell", "dumpsys", "display"],
            timeoutMs: 3_000,
            maxBytes: 1024 * 1024
        ), disp.ok, disp.status == 0, !disp.stdoutTruncated else {
            return nil
        }
        let state = try? client.adbExec(
            adbPath: adbPath,
            args: ["-s", serial, "shell", "cmd", "device_state", "state"],
            timeoutMs: 2_000,
            maxBytes: 16 * 1024
        )
        let combined = String(decoding: disp.stdout, as: UTF8.self)
            + "\n"
            + String(decoding: state?.stdout ?? Data(), as: UTF8.self)
        guard let id = client.parseActiveDisplay(from: combined) else {
            return nil
        }
        return Int(id)
    }

    public func buildSessionConfigJSON(
        adbPath: String,
        serial: String,
        serverJarPath: String,
        displayId: Int = 0,
        hardwareId: String? = nil
    ) throws -> Data {
        let preset = qualityPreset()
        let effectiveClipMode = Self.resolveInitialClipboardSyncMode(
            defaults: defaults,
            deviceId: serial,
            hardwareId: hardwareId
        )
        let dict: [String: Any] = [
            "adb_path": adbPath,
            "port": 5037,
            "serial": serial,
            "server_jar_path": serverJarPath,
            "video_codec": "h264",
            "max_size": preset.maxSize,
            "max_fps": max(1, targetFps),
            "video_bit_rate": preset.bitRate,
            "audio_enabled": audioEnabled,
            "clipboard_autosync": effectiveClipMode != "off",
            "display_id": max(0, displayId),
            "stay_awake": keepScreenAwake,
            "power_off_on_close": false,
            "auto_reconnect": autoReconnect,
        ]
        return try JSONSerialization.data(withJSONObject: dict)
    }

    private func closeExistingMirrors(forSerial serial: String) {
        // Cancel any pending async start for this serial before tearing down open mirrors.
        pendingStartTokens.removeValue(forKey: serial)
        let existingIds = sessionRouter.sessionIds(forSerial: serial)
        for id in existingIds {
            if let old = mirrorWindows.removeValue(forKey: id) {
                old.onClose = nil
                old.onBecomeKey = nil
                old.stopAndDrain()
                old.close()
            }
            let keyId = (NSApp.keyWindow?.windowController as? MirrorWindowController)?.mirrorSessionId
            sessionRouter.close(sessionId: id, keyWindowSessionId: keyId)
        }
        activeMirrorSerial = sessionRouter.activeSerial
    }

    public func startMirroring(_ device: AndroidDeviceRow, resolvedDisplayId: Int? = nil) {
        // Guard online state BEFORE closing any existing active mirror window.
        guard device.online else {
            statusMessage = "\(device.displayName) is \(device.transportLabel)"
            return
        }
        guard let client = coreClient else {
            statusMessage = "Cannot mirror: libamirror_core.dylib unavailable."
            return
        }
        guard let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot mirror: adb executable not found."
            return
        }
        guard let jarPath = Self.locateServerJarPath() else {
            statusMessage = "Cannot mirror: bundled scrcpy/scrcpy-server not found."
            return
        }

        // Resolve foldable active display (unless caller supplied it) and hardware serial off @MainActor.
        let token = UUID()
        pendingStartTokens[device.serial] = token
        statusMessage = "Preparing \(device.displayName)…"
        Task.detached { [weak self] in
            let displayId = resolvedDisplayId ?? Self.resolveActiveDisplayId(
                client: client,
                adbPath: adbPath,
                serial: device.serial
            ) ?? 0
            let hardwareId = Self.resolveHardwareSerial(
                client: client,
                adbPath: adbPath,
                serial: device.serial
            )
            await MainActor.run {
                guard let self, self.pendingStartTokens[device.serial] == token else { return }
                self.pendingStartTokens.removeValue(forKey: device.serial)
                self.openMirrorWindow(
                    device: device,
                    client: client,
                    adbPath: adbPath,
                    jarPath: jarPath,
                    displayId: displayId,
                    hardwareId: hardwareId
                )
            }
        }
    }

    private func openMirrorWindow(
        device: AndroidDeviceRow,
        client: AmirrorCoreClient,
        adbPath: String,
        jarPath: String,
        displayId: Int,
        hardwareId: String?
    ) {
        guard let cfgJSON = try? buildSessionConfigJSON(
            adbPath: adbPath,
            serial: device.serial,
            serverJarPath: jarPath,
            displayId: displayId,
            hardwareId: hardwareId
        ) else {
            statusMessage = "Cannot mirror: invalid session configuration."
            return
        }
        // Reconnect / re-mirror replaces the existing session for this serial (zero duplicates).
        closeExistingMirrors(forSerial: device.serial)

        let controller = MirrorWindowController(
            title: device.displayName,
            deviceSerial: device.serial,
            displayId: displayId,
            client: client
        )
        guard !controller.allocationFailed, controller.mirrorSessionId != 0 else {
            statusMessage = "Cannot mirror: all mirror session slots are occupied."
            return
        }
        let sid = controller.mirrorSessionId
        controller.onStatusMessage = { [weak self] msg in
            self?.statusMessage = msg
        }
        controller.onBecomeKey = { [weak self] keySid in
            guard let self else { return }
            self.sessionRouter.becomeKey(sessionId: keySid)
            self.activeMirrorSerial = self.sessionRouter.activeSerial
            if let menu = NSApp.mainMenu {
                MenuBarRepair.apply(to: menu, hasActiveMirror: true, hasOnlineSelection: self.selectedDevice?.online == true)
            }
        }
        controller.onClose = { [weak self] closedId in
            guard let self else { return }
            if let closed = self.mirrorWindows.removeValue(forKey: closedId) {
                self.pendingStartTokens.removeValue(forKey: closed.deviceSerial)
            }
            let keyId = (NSApp.keyWindow?.windowController as? MirrorWindowController)?.mirrorSessionId
            self.sessionRouter.close(sessionId: closedId, keyWindowSessionId: keyId)
            self.activeMirrorSerial = self.sessionRouter.activeSerial
            self.syncMenuBar()
        }
        mirrorWindows[sid] = controller
        sessionRouter.register(sessionId: sid, serial: device.serial, displayId: displayId)
        activeMirrorSerial = sessionRouter.activeSerial
        syncMenuBar()
        controller.showWindow(nil)
        controller.startMirrorSession(configJSON: cfgJSON, audioEnabled: audioEnabled)
        NSApp.activate()
    }

    public func shutdownAllSessions() {
        stopTrackingDevices()
        pendingStartTokens.removeAll()
        let active = Array(mirrorWindows.values)
        mirrorWindows.removeAll()
        sessionRouter = MirrorSessionRouter()
        activeMirrorSerial = nil
        for win in active {
            win.onClose = nil
            win.onBecomeKey = nil
            win.stopAndDrain(waitForTeardown: true)
            win.close()
        }
    }

    private var isHubKey: Bool {
        if let win = NSApp.keyWindow {
            return !(win.windowController is MirrorWindowController)
        }
        return false
    }

    private func captureScreenshot() {
        let targetSerial = isHubKey
            ? (selectedDevice?.serial ?? activeMirrorSerial)
            : (focusedMirrorWindow?.deviceSerial ?? activeMirrorSerial ?? selectedDevice?.serial)
        guard let client = coreClient,
              let serial = targetSerial,
              let adbPath = Self.locateAdbPath() else {
            statusMessage = "No active device for screenshot"
            return
        }
        let openDisplay: Int? = (focusedMirrorWindow?.deviceSerial == serial && !isHubKey)
            ? focusedMirrorWindow?.currentDisplayId
            : nil
        let filename = Self.nextScreenshotFilename()
        statusMessage = "Capturing screenshot…"
        Task.detached { [weak self] in
            do {
                let logicalDisplay = openDisplay ?? Self.resolveActiveDisplayId(
                    client: client, adbPath: adbPath, serial: serial
                ) ?? 0
                let dispRes = try client.adbExec(
                    adbPath: adbPath,
                    args: ["-s", serial, "shell", "dumpsys", "display"],
                    timeoutMs: 3_000,
                    maxBytes: 1024 * 1024
                )
                guard dispRes.ok, dispRes.status == 0, !dispRes.stdoutTruncated else {
                    await MainActor.run { self?.statusMessage = "Screenshot failed: display query error" }
                    return
                }
                let dispText = String(decoding: dispRes.stdout, as: UTF8.self)
                let targets = DisplayCaptureHelper.parsePhysicalDisplays(from: dispText)
                let cmdArgs = try DisplayCaptureHelper.screenshotCommand(
                    logicalDisplayId: logicalDisplay,
                    available: targets
                )
                let res = try client.adbExec(
                    adbPath: adbPath,
                    args: ["-s", serial] + cmdArgs,
                    timeoutMs: 10_000,
                    maxBytes: 24 * 1024 * 1024
                )
                guard res.ok, res.status == 0, !res.stdoutTruncated,
                      DisplayCaptureHelper.validatePNG(res.stdout) else {
                    await MainActor.run {
                        self?.statusMessage = res.stdoutTruncated
                            ? "Screenshot failed: output truncated"
                            : "Screenshot failed: invalid or incomplete PNG"
                    }
                    return
                }
                let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                let outURL = desktop.appendingPathComponent(filename)
                try res.stdout.write(to: outURL)
                await MainActor.run {
                    self?.statusMessage = "Saved \(outURL.lastPathComponent)"
                }
            } catch {
                await MainActor.run {
                    self?.statusMessage = "Screenshot failed: \(error.localizedDescription)"
                }
            }
        }
    }

    public func syncMenuBar() {
        guard let menu = NSApp?.mainMenu else { return }
        MenuBarRepair.apply(
            to: menu,
            hasActiveMirror: !mirrorWindows.isEmpty,
            hasOnlineSelection: selectedDevice?.online == true
        )
    }

    private func promptSendText() {
        let fallbackDevice = selectedDevice
        let activeWindow = isHubKey
            ? fallbackDevice.flatMap { dev in mirrorWindows.values.first { $0.deviceSerial == dev.serial } }
            : focusedMirrorWindow
        guard activeWindow != nil || (fallbackDevice?.online == true) else {
            statusMessage = "Connect an Android device before sending text"
            return
        }
        let alert = NSAlert()
        alert.messageText = "Send Text to Device"
        alert.informativeText = activeWindow != nil
            ? "ASCII types directly; Unicode/CJK preserves your clipboard (or warns if unreadable)."
            : "Sends text via a transient scrcpy control connection."
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: AppleDesignTokens.menuBarPanelWidth, height: AppleDesignTokens.controlHeight))
        field.placeholderString = "Text to send"
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue
        guard !text.isEmpty else { return }
        if let activeWindow {
            activeWindow.injectText(text)
            return
        }
        guard let dev = fallbackDevice,
              let client = coreClient,
              let adbPath = Self.locateAdbPath(),
              let jarPath = Self.locateServerJarPath() else {
            statusMessage = "Cannot send text: adb or bundled scrcpy-server unavailable"
            return
        }
        statusMessage = "Sending text to \(dev.displayName)…"
        Task.detached { [weak self] in
            do {
                let data = try client.dispatchJSON([
                    "op": "send_clipboard_text",
                    "adb_path": adbPath,
                    "port": 5037,
                    "serial": dev.serial,
                    "server_jar_path": jarPath,
                    "text": text,
                    "paste": true,
                ])
                let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let ok = obj?["ok"] as? Bool ?? false
                let err = obj?["error"] as? String ?? "send failed"
                await MainActor.run {
                    self?.statusMessage = ok
                        ? "Sent text to \(dev.displayName)"
                        : "Send text failed: \(err)"
                }
            } catch {
                await MainActor.run {
                    self?.statusMessage = "Send text failed: \(error.localizedDescription)"
                }
            }
        }
    }

    public func handleMenuCommand(_ id: MenuCommandID) {
        let targetMirror: MirrorWindowController? = isHubKey ? nil : focusedMirrorWindow
        switch id {
        case .reconnectDevice:
            // Never synthesize online: true or tear down an active mirror when offline/unauthorized.
            let preferred = isHubKey ? (selectedDevice?.serial ?? activeMirrorSerial) : (activeMirrorSerial ?? selectedDevice?.serial)
            if let serial = preferred, let dev = devices.first(where: { $0.serial == serial }) {
                if dev.online {
                    startMirroring(dev)
                } else {
                    statusMessage = "\(dev.displayName) is \(dev.transportLabel)"
                    refreshDevices()
                }
            } else {
                refreshDevices()
            }
        case .disconnectDevice:
            if isHubKey, let serial = selectedDevice?.serial {
                closeExistingMirrors(forSerial: serial)
            } else if let win = targetMirror {
                pendingStartTokens.removeValue(forKey: win.deviceSerial); win.close()
            } else if let serial = selectedDevice?.serial ?? activeMirrorSerial {
                pendingStartTokens.removeValue(forKey: serial)
            }
        case .zoomIn: targetMirror?.applyZoom(.zoomIn)
        case .zoomOut: targetMirror?.applyZoom(.zoomOut)
        case .actualSize: targetMirror?.applyZoom(.actualSize)
        case .fitWindow: targetMirror?.applyZoom(.fit)
        case .alwaysOnTop: targetMirror?.togglePin()
        case .back: targetMirror?.sendDisplayAction(0)
        case .home: targetMirror?.sendDisplayAction(1)
        case .appSwitcher: targetMirror?.sendDisplayAction(2)
        case .rotate: targetMirror?.sendDisplayAction(5)
        case .screenOff: _ = targetMirror?.setScreenPower(on: false)
        case .screenOn: _ = targetMirror?.setScreenPower(on: true)
        case .screenshot: captureScreenshot()
        case .sendText: promptSendText()
        case .getClipboard:
            if let win = targetMirror { _ = coreClient?.getClipboard(sessionId: win.mirrorSessionId) }
        }
    }
}

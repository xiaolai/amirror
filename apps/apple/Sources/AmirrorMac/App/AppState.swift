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

@Observable
@MainActor
public final class AppState {
    private static let suiteName = "local.adbmirror.mac"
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

    public var devices: [AndroidDeviceRow] = []
    public var selectedDeviceId: String?
    public var showInspector = true
    public var activeMirrorSerial: String?
    public var statusMessage = "No Android device connected"
    public var coreStatus = "Initializing"

    private let defaults: UserDefaults
    private var isRefreshing = false

    // Persisted settings seeded from SpinaDefaults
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
    private var focusedMirrorSessionId: UInt64?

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
        let rawClip = defaults.string(forKey: Keys.clipboardSyncMode) ?? SpinaDefaults.mirrorClipboardSyncMode
        // Migrate legacy image-sync defaults honestly to textOnly until Phase 3 (#3732).
        let clip: String = (rawClip == "textAndImages" || rawClip == "text_and_images") ? "textOnly" : rawClip
        if clip != rawClip {
            defaults.set(clip, forKey: Keys.clipboardSyncMode)
        }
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
        if let id = focusedMirrorSessionId, let win = mirrorWindows[id] {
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
                    self.statusMessage = rows.isEmpty
                        ? "No Android device connected"
                        : "\(rows.count) device(s) ready"
                case let .failure(err):
                    self.statusMessage = "Device scan failed: \(err.localizedDescription)"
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

    public func resolveActiveDisplayId(adbPath: String, serial: String) -> Int {
        guard let client = coreClient else { return 0 }
        let disp = try? client.adbExec(
            adbPath: adbPath,
            args: ["-s", serial, "shell", "dumpsys", "display"],
            timeoutMs: 3_000,
            maxBytes: 1024 * 1024
        )
        let state = try? client.adbExec(
            adbPath: adbPath,
            args: ["-s", serial, "shell", "cmd", "device_state", "state"],
            timeoutMs: 2_000,
            maxBytes: 16 * 1024
        )
        let combined = String(decoding: disp?.stdout ?? Data(), as: UTF8.self)
            + "\n"
            + String(decoding: state?.stdout ?? Data(), as: UTF8.self)
        if let id = client.parseActiveDisplay(from: combined) {
            return Int(id)
        }
        return 0
    }

    public func buildSessionConfigJSON(
        adbPath: String,
        serial: String,
        serverJarPath: String,
        displayId: Int = 0
    ) throws -> Data {
        let preset = qualityPreset()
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
            "clipboard_autosync": clipboardSyncMode != "off",
            "display_id": max(0, displayId),
            "stay_awake": keepScreenAwake,
            "power_off_on_close": false,
            "auto_reconnect": autoReconnect,
        ]
        return try JSONSerialization.data(withJSONObject: dict)
    }

    public func startMirroring(_ device: AndroidDeviceRow) {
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

        let displayId = resolveActiveDisplayId(adbPath: adbPath, serial: device.serial)
        guard let cfgJSON = try? buildSessionConfigJSON(
            adbPath: adbPath,
            serial: device.serial,
            serverJarPath: jarPath,
            displayId: displayId
        ) else {
            statusMessage = "Cannot mirror: invalid session configuration."
            return
        }

        let controller = MirrorWindowController(title: device.displayName, client: client)
        let sid = controller.mirrorSessionId
        controller.onStatusMessage = { [weak self] msg in
            self?.statusMessage = msg
        }
        controller.onClose = { [weak self] closedId in
            guard let self else { return }
            self.mirrorWindows.removeValue(forKey: closedId)
            if self.focusedMirrorSessionId == closedId {
                self.focusedMirrorSessionId = self.mirrorWindows.keys.first
            }
            if self.mirrorWindows.isEmpty {
                self.activeMirrorSerial = nil
            }
        }
        mirrorWindows[sid] = controller
        focusedMirrorSessionId = sid
        activeMirrorSerial = device.serial
        controller.showWindow(nil)
        controller.startMirrorSession(configJSON: cfgJSON, audioEnabled: audioEnabled)
        NSApp.activate()
    }

    public func shutdownAllSessions() {
        let active = Array(mirrorWindows.values)
        mirrorWindows.removeAll()
        focusedMirrorSessionId = nil
        activeMirrorSerial = nil
        for win in active {
            win.stopAndDrain()
            win.close()
        }
    }

    private func captureScreenshot() {
        guard let client = coreClient,
              let serial = activeMirrorSerial ?? selectedDevice?.serial,
              let adbPath = Self.locateAdbPath() else {
            statusMessage = "No active device for screenshot"
            return
        }
        let filename = Self.nextScreenshotFilename()
        statusMessage = "Capturing screenshot…"
        Task.detached { [weak self] in
            do {
                let res = try client.adbExec(
                    adbPath: adbPath,
                    args: ["-s", serial, "exec-out", "screencap", "-p"],
                    timeoutMs: 10_000,
                    maxBytes: 24 * 1024 * 1024
                )
                guard res.ok, res.status == 0, !res.stdout.isEmpty else {
                    await MainActor.run { self?.statusMessage = "Screenshot failed" }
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

    private func promptSendText() {
        guard let mirrorWindow = focusedMirrorWindow else {
            statusMessage = "Open a mirror window before sending text"
            return
        }
        let alert = NSAlert()
        alert.messageText = "Send Text to Device"
        alert.informativeText = "ASCII types directly; Unicode/CJK preserves your clipboard (or warns if unreadable)."
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: AppleDesignTokens.menuBarPanelWidth, height: AppleDesignTokens.controlHeight))
        field.placeholderString = "Text to send"
        alert.accessoryView = field
        if alert.runModal() == .alertFirstButtonReturn {
            let text = field.stringValue
            if !text.isEmpty {
                mirrorWindow.injectText(text)
            }
        }
    }

    public func handleMenuCommand(_ id: MenuCommandID) {
        switch id {
        case .reconnectDevice:
            if let serial = activeMirrorSerial,
               let dev = devices.first(where: { $0.serial == serial }) {
                startMirroring(dev)
            } else {
                refreshDevices()
            }
        case .disconnectDevice:
            focusedMirrorWindow?.close()
        case .zoomIn:
            focusedMirrorWindow?.applyZoom(.zoomIn)
        case .zoomOut:
            focusedMirrorWindow?.applyZoom(.zoomOut)
        case .actualSize:
            focusedMirrorWindow?.applyZoom(.actualSize)
        case .fitWindow:
            focusedMirrorWindow?.applyZoom(.fit)
        case .alwaysOnTop:
            focusedMirrorWindow?.togglePin()
        case .back:
            focusedMirrorWindow?.sendDisplayAction(0)
        case .home:
            focusedMirrorWindow?.sendDisplayAction(1)
        case .appSwitcher:
            focusedMirrorWindow?.sendDisplayAction(2)
        case .rotate:
            focusedMirrorWindow?.sendDisplayAction(5)
        case .screenOff:
            _ = focusedMirrorWindow?.setScreenPower(on: false)
        case .screenOn:
            _ = focusedMirrorWindow?.setScreenPower(on: true)
        case .screenshot:
            captureScreenshot()
        case .sendText:
            promptSendText()
        case .getClipboard:
            if let win = focusedMirrorWindow {
                _ = coreClient?.getClipboard(sessionId: win.mirrorSessionId)
            }
        }
    }
}

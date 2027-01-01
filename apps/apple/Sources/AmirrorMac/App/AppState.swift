import AmirrorCoreFFI
import AppKit
import CoreGraphics
import Foundation
import Observation
import SpinaGenerated

public enum LaunchRouteDecision: Equatable, Sendable {
    case stayInTray
    case mirrorDevice(AndroidDeviceRow)
    case showHub
}

public enum ClipboardAgentStatus: Equatable, Sendable {
    case bundledIdle
    case starting
    case active
    case unavailable(String)
}

@Observable
@MainActor
public final class AppState {
    static let suiteName = "local.adbmirror.mac"
    private static let legacyClipboardKey = "amirror.defaults.clipboardSyncMode"
    private static let legacyProfilePrefix = "mirror.profile."
    private static var screenshotCounter: UInt64 = 0

    enum Keys {
        static let videoQuality = "mirrorVideoQuality"
        static let videoCodec = "mirrorVideoCodec"
        static let targetFps = "mirrorTargetFps"
        static let audioEnabled = "mirrorAudioEnabled"
        static let audioSource = "mirrorAudioSource"
        static let autoReconnect = "mirrorAutoReconnect"
        static let keepScreenAwake = "mirrorKeepPhoneScreenAwake"
        static let autoTurnScreenOff = "mirrorAutoTurnScreenOff"
        static let powerOffOnClose = "mirrorPowerOffOnClose"
        static let clipboardSyncMode = "mirrorClipboardSyncMode"
        static let directHidKeyMode = "mirrorDirectHidKeyMode"
        static let trackpadGesturesEnabled = "mirrorTrackpadGesturesEnabled"
        static let notificationsEnabled = "notificationsEnabled"
        static let notificationRepliesEnabled = "notificationRepliesEnabled"
        static let automaticUpdateChecks = "amirror.automaticallyChecksForUpdates"
        static let dynamicDockIconEnabled = "amirror.dynamicDockIconEnabled"
        static let keepRunningInTray = "appKeepRunningInTray"
        static let profileStoreMigratedKey = "amirror.profileStoreMigrated.v2"
    }

    public var devices: [AndroidDeviceRow] = [] {
        didSet {
            syncMenuBar()
            notificationClient?.syncPollingState()
        }
    }
    public var selectedDeviceId: String? {
        didSet {
            syncMenuBar()
            if oldValue != selectedDeviceId {
                appsMutationSeq &+= 1
                launchableApps = []
            }
            if !isApplyingCoreSlice, oldValue != selectedDeviceId, let client = coreClient {
                try? client.deviceSelect(serial: selectedDeviceId)
            }
            loadEffectiveSettingsForSelectedDevice()
            loadNotificationAllowedAppsForSelectedDevice()
            notificationClient?.syncPollingState()
        }
    }
    public var activeSheet: ActiveHubSheet?
    public var showAppsSheet: Bool {
        get { activeSheet == .apps }
        set { activeSheet = newValue ? .apps : (activeSheet == .apps ? nil : activeSheet) }
    }
    public var showFilesSheet: Bool {
        get { activeSheet == .files }
        set { activeSheet = newValue ? .files : (activeSheet == .files ? nil : activeSheet) }
    }
    public var showCastSheet: Bool {
        get { activeSheet == .cast }
        set { activeSheet = newValue ? .cast : (activeSheet == .cast ? nil : activeSheet) }
    }
    public var showWirelessSheet: Bool {
        get { activeSheet == .wireless }
        set { activeSheet = newValue ? .wireless : (activeSheet == .wireless ? nil : activeSheet) }
    }
    public var activeMirrorSerial: String?
    public private(set) var mirrorStateVersion = 0
    public private(set) var resolvedHardwareSerials: [String: String] = [:]
    public var scanErrorMessage: String?
    public var noticeBannerMessage: String?
    public var statusMessage = SpinaStrings.tr("status_no_device") {
        didSet { updateNoticeBanner(from: statusMessage) }
    }
    public var coreStatus = "Initializing"

    // Phase 3B state (AppLauncher, Files, Cast, Clipboard, Notifications, Updates)
    @ObservationIgnored var appsMutationSeq: UInt64 = 0
    public var launchableApps: [LaunchableApp] = []
    public var appFavorites: [AppFavoriteEntry] = []
    public var currentRemoteFolder: [String] = ["Download"]
    public var remoteFiles: [RemoteFileEntry] = []
    public var fileTransferQueue: [FileTransferRow] = []
    public var fileStatusMessage = "Ready"
    public var trustedCastDevices: [TrustedCastEntry] = []
    public var castPairingURL = ""
    public var castFingerprintHex = ""
    public var castAdvertiseIP = ""
    public var castListenerPort: UInt16 = 0
    public var castListenerSessionId: UInt64?
    public var castPairingStatus = SpinaStrings.tr("cast_status_not_listening")
    public var castVideoMode = "Idle"
    public var clipboardStatusMessage = "" {
        didSet { updateNoticeBanner(from: clipboardStatusMessage) }
    }
    public var clipboardAgentAvailable: Bool
    public var clipboardAgentBundled: Bool
    public var clipboardAgentStatus: ClipboardAgentStatus
    public var notificationStatusSummary = SpinaStrings.tr("notify_status_off")
    public var notificationAllowedAppsText = ""
    public var updateStatusSummary = SpinaStrings.tr("update_status_local")
    public var wirelessEndpoints: [SavedWirelessEndpoint] = []
    public var deviceBatteryInfo: [String: DeviceBatteryInfo] = [:]

    let defaults: UserDefaults
    var cachedGlobalPrefs = AmirrorCoreClient.CoreGlobalPrefs()
    var cachedDeviceProfiles: [String: AmirrorCoreClient.CoreDeviceProfile] = [:]
    var transientProfileOverrides: [String: AmirrorCoreClient.CoreDeviceProfile] = [:]
    var focusedSessionId: UInt64?
    var lastWifiAdbEndpoint: String?
    var isLoadingDeviceProfile = false
    private final class DoorbellFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = false
        func arm() -> Bool { lock.lock(); defer { lock.unlock() }; if pending { return false }; pending = true; return true }
        func clear() { lock.lock(); pending = false; lock.unlock() }
    }

    private var isRefreshing = false
    private var isApplyingCoreSlice = false
    private var isTrackingActive = false
    private var foldableTask: Task<Void, Never>?
    private let doorbell = DoorbellFlag()
    private var hasCompletedLaunchRouting = false
    public var onOpenHubWindow: (() -> Void)?
    public var onWindowVisibilityChanged: (() -> Void)?
    var pendingStartTokens: [String: UUID] = [:]
    var audioVolumeCheckTasks: [String: Task<Void, Never>] = [:]
    var audioVolumeCheckTokens: [String: UUID] = [:]
    var audioVolumeCheckDeviceKeys: [UInt64: String] = [:]
    var castDrainInFlight = false; var castDrainDirty = false; var castAttachedSessionId: UInt64?
    var castMirrorWindow: MirrorWindowController?
    var castConnectedDeviceId: String?
    var castBoundSerial: String?
    var castPendingBindSerial: String?
    var castHandoffKey: String?
    var castHandoffTargetSerial: String?
    var sessionAutosyncEnabled: Set<UInt64> = []
    var liveClipboardAgentSessions: Set<UInt64> = []
    var clipboardAgentStates: [String: ClipboardAgentStatus] = [:]
    let clipboardAgentBridge = ClipboardAgentBridge()
    var screenLockObservers: [NSObjectProtocol] = []
    var notificationClient: NotificationBridgeClient?
    let updateManager: UpdateManager
    let dynamicDockIconController: DynamicDockIconController

    // Persisted settings seeded from SpinaDefaults (with legacy v1.8.2 migration).
    // When a device is selected, edits store per-device overrides keyed by `ro.serialno` (fallback serial).
    public var videoQuality: String {
        didSet {
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey {
                updateDeviceProfile(forKey: key) { $0.mirrorVideoQuality = videoQuality }
            } else {
                defaults.set(videoQuality, forKey: Keys.videoQuality)
            }
        }
    }
    public var videoCodec: String {
        didSet {
            let normalized = Self.normalizeVideoCodec(videoCodec)
            if videoCodec != normalized {
                videoCodec = normalized
                return
            }
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey {
                updateDeviceProfile(forKey: key) { $0.mirrorVideoCodec = normalized }
            } else {
                defaults.set(normalized, forKey: Keys.videoCodec)
            }
        }
    }
    public var targetFps: Int {
        didSet {
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey {
                updateDeviceProfile(forKey: key) { $0.mirrorFps = targetFps }
            } else {
                defaults.set(targetFps, forKey: Keys.targetFps)
            }
        }
    }
    public var audioEnabled: Bool {
        didSet {
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey {
                updateDeviceProfile(forKey: key) { $0.mirrorAudioEnabled = audioEnabled }
            } else {
                defaults.set(audioEnabled, forKey: Keys.audioEnabled)
            }
        }
    }
    public var audioSourcePreset: String {
        didSet {
            let normalized = AudioSourcePreset.normalize(audioSourcePreset).rawValue
            if audioSourcePreset != normalized {
                audioSourcePreset = normalized
                return
            }
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey {
                let preset = AudioSourcePreset.normalize(normalized)
                updateDeviceProfile(forKey: key) {
                    $0.mirrorAudioSource = preset.rawValue
                    $0.mirrorAudioDup = preset.audioDup
                }
            } else {
                defaults.set(normalized, forKey: Keys.audioSource)
            }
        }
    }
    public var autoReconnect: Bool {
        didSet { defaults.set(autoReconnect, forKey: Keys.autoReconnect) }
    }
    public var keepScreenAwake: Bool {
        didSet { defaults.set(keepScreenAwake, forKey: Keys.keepScreenAwake) }
    }
    public var autoTurnScreenOff: Bool {
        didSet {
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey {
                updateDeviceProfile(forKey: key) { $0.mirrorAutoScreenOff = autoTurnScreenOff }
            } else {
                defaults.set(autoTurnScreenOff, forKey: Keys.autoTurnScreenOff)
            }
        }
    }
    public var powerOffOnClose: Bool {
        didSet {
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey {
                updateDeviceProfile(forKey: key) { $0.mirrorPowerOffOnClose = powerOffOnClose }
            } else {
                defaults.set(powerOffOnClose, forKey: Keys.powerOffOnClose)
            }
        }
    }
    public var directHidKeyMode: Bool {
        didSet {
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey, let serial = selectedDevice?.serial {
                updateDeviceProfile(forKey: key) { $0.mirrorDirectHidMode = directHidKeyMode }
                for win in mirrorWindows.values where win.deviceSerial == serial {
                    win.directHidKeyMode = directHidKeyMode
                }
            } else {
                defaults.set(directHidKeyMode, forKey: Keys.directHidKeyMode)
                for win in mirrorWindows.values {
                    win.directHidKeyMode = directHidKeyMode
                }
            }
        }
    }
    public var trackpadGesturesEnabled: Bool {
        didSet {
            if !isLoadingDeviceProfile {
                persistGlobalPrefsPatch { $0.trackpadGesturesEnabled = trackpadGesturesEnabled }
            }
            for win in mirrorWindows.values {
                win.trackpadGesturesEnabled = trackpadGesturesEnabled
            }
        }
    }
    public var deviceClipboardAutoSyncEnabled: Bool {
        didSet {
            guard !isLoadingDeviceProfile else { return }
            if let key = activeDeviceProfileKey, let serial = selectedDevice?.serial {
                let nextClipMode = deviceClipboardAutoSyncEnabled
                    ? Self.resolveInitialClipboardSyncMode(defaults: defaults)
                    : "off"
                updateDeviceProfile(forKey: key) { $0.mirrorClipboardSyncMode = nextClipMode }
                for (sid, win) in mirrorWindows where !win.isCastMode && win.deviceSerial == serial {
                    applyClipboardPrivacy(to: sid)
                }
            }
        }
    }
    public var clipboardSyncMode: String {
        didSet {
            defaults.set(clipboardSyncMode, forKey: Keys.clipboardSyncMode)
            applyClipboardPrivacyToAllMirrors()
            if oldValue != clipboardSyncMode {
                syncClipboardAgentLifecycleForModeChange()
            }
        }
    }
    public var notificationsEnabled: Bool {
        didSet {
            if !isLoadingDeviceProfile {
                persistGlobalPrefsPatch { $0.notificationsEnabled = notificationsEnabled }
            }
            notificationClient?.syncPollingState()
        }
    }
    public var notificationRepliesEnabled: Bool {
        didSet {
            if !isLoadingDeviceProfile {
                persistGlobalPrefsPatch { $0.notificationRepliesEnabled = notificationRepliesEnabled }
            }
            notificationClient?.syncPollingState()
        }
    }
    public var automaticUpdateChecks: Bool {
        didSet {
            defaults.set(automaticUpdateChecks, forKey: Keys.automaticUpdateChecks)
            updateManager.setSparkleAutomaticChecks(automaticUpdateChecks)
        }
    }
    public var dynamicDockIconEnabled: Bool {
        didSet {
            dynamicDockIconController.setEnabled(dynamicDockIconEnabled)
        }
    }
    public var keepRunningInTray: Bool {
        didSet {
            guard !isLoadingDeviceProfile else { return }
            AppDelegateState.shared.keepRunningInTray = keepRunningInTray
            persistGlobalPrefsPatch { $0.keepRunningInTray = keepRunningInTray }
        }
    }

    public let coreClient: AmirrorCoreClient?
    var mirrorWindows: [UInt64: MirrorWindowController] = [:]

    public static func normalizeVideoCodec(_ raw: String?) -> String {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "h265", "hevc": "h265"
        default: "h264"
        }
    }

    public static func normalizeClipboardMode(_ raw: String) -> String {
        switch raw {
        case "text_and_images", "textAndImages": "textAndImages"
        case "text_only", "textOnly": "textOnly"
        case "off": "off"
        default: raw
        }
    }

    public static func clipboardModeCode(_ mode: String) -> UInt32 {
        switch normalizeClipboardMode(mode) {
        case "textOnly": 1
        case "textAndImages": 2
        default: 0
        }
    }

    public func hasVerifiedClipboardAgent(for sessionId: UInt64) -> Bool {
        liveClipboardAgentSessions.contains(sessionId)
    }

    public nonisolated static func isMacScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool { return locked }
        if let locked = session["CGSSessionScreenIsLocked"] as? NSNumber { return locked.boolValue }
        return false
    }

    /// Reads explicit current `"off"` override first, then legacy `MirrorProfile` fields
    /// (`clipboardMode` / `syncClipboard`), then legacy global default, then `SpinaDefaults`.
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
        if let currentNorm { return currentNorm }
        if let legacy = defaults.string(forKey: legacyClipboardKey) {
            let norm = normalizeClipboardMode(legacy)
            defaults.set(norm, forKey: Keys.clipboardSyncMode)
            return norm
        }
        return normalizeClipboardMode(SpinaDefaults.mirrorClipboardSyncMode)
    }

    public static func defaultProfilePath() -> String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("aMirror/profiles.json").path
    }

    public init(
        coreClient: AmirrorCoreClient? = nil,
        defaults: UserDefaults = UserDefaults(suiteName: "local.adbmirror.mac") ?? .standard,
        profilePath: String? = nil,
        updateManager: UpdateManager? = nil,
        clipboardAgentBundled: Bool? = nil
    ) {
        self.defaults = defaults
        self.updateManager = updateManager ?? UpdateManager()
        let iconController = DynamicDockIconController(defaults: defaults)
        self.dynamicDockIconController = iconController
        let bundledAgent = clipboardAgentBundled ?? (ClipboardAgentBridge.locateClipboardAgentJarPath() != nil)
        self.clipboardAgentBundled = bundledAgent
        self.clipboardAgentStatus = bundledAgent
            ? .bundledIdle
            : .unavailable("Bundled amirror-clipboard-agent.jar missing")
        self.clipboardAgentAvailable = false
        self.videoQuality = defaults.string(forKey: Keys.videoQuality) ?? SpinaDefaults.mirrorVideoQuality
        self.videoCodec = Self.normalizeVideoCodec(defaults.string(forKey: Keys.videoCodec))
        self.targetFps = defaults.object(forKey: Keys.targetFps) != nil
            ? defaults.integer(forKey: Keys.targetFps)
            : SpinaDefaults.mirrorFps
        self.audioEnabled = defaults.object(forKey: Keys.audioEnabled) != nil
            ? defaults.bool(forKey: Keys.audioEnabled)
            : SpinaDefaults.mirrorAudioEnabled
        self.audioSourcePreset = AudioSourcePreset.normalize(defaults.string(forKey: Keys.audioSource)).rawValue
        self.autoReconnect = defaults.object(forKey: Keys.autoReconnect) != nil
            ? defaults.bool(forKey: Keys.autoReconnect)
            : SpinaDefaults.mirrorAutoReconnect
        self.keepScreenAwake = defaults.object(forKey: Keys.keepScreenAwake) != nil
            ? defaults.bool(forKey: Keys.keepScreenAwake)
            : SpinaDefaults.mirrorKeepPhoneScreenAwake
        self.autoTurnScreenOff = defaults.bool(forKey: Keys.autoTurnScreenOff)
        self.powerOffOnClose = defaults.bool(forKey: Keys.powerOffOnClose)
        self.directHidKeyMode = defaults.object(forKey: Keys.directHidKeyMode) != nil
            ? defaults.bool(forKey: Keys.directHidKeyMode)
            : true
        self.trackpadGesturesEnabled = defaults.object(forKey: Keys.trackpadGesturesEnabled) != nil
            ? defaults.bool(forKey: Keys.trackpadGesturesEnabled)
            : true
        self.deviceClipboardAutoSyncEnabled = true
        self.clipboardSyncMode = Self.resolveInitialClipboardSyncMode(defaults: defaults)
        self.notificationsEnabled = defaults.bool(forKey: Keys.notificationsEnabled)
        self.notificationRepliesEnabled = defaults.bool(forKey: Keys.notificationRepliesEnabled)
        self.automaticUpdateChecks = defaults.bool(forKey: Keys.automaticUpdateChecks)
        self.dynamicDockIconEnabled = iconController.isEnabled
        let tray = defaults.object(forKey: Keys.keepRunningInTray) != nil
            ? defaults.bool(forKey: Keys.keepRunningInTray)
            : true
        self.keepRunningInTray = tray
        AppDelegateState.shared.keepRunningInTray = tray

            if let coreClient {
            self.coreClient = coreClient
            self.coreStatus = SpinaStrings.tr("core_ready")
        } else {
            do {
                let loaded = try AmirrorCoreClient(profilePath: profilePath)
                self.coreClient = loaded
                self.coreStatus = SpinaStrings.tr("core_ready")
            } catch {
                self.coreClient = nil
                self.coreStatus = SpinaStrings.tr("core_unavailable")
            }
        }
        self.migrateUserDefaultsToProfileStoreIfNeeded()

        self.updateStatusSummary = self.updateManager.statusSummary
        self.updateManager.onStatusChange = { [weak self] msg in
            self?.updateStatusSummary = msg
        }
        self.loadAppFavorites()
        self.loadPersistedTrustedCastDevices()
        self.loadNotificationAllowedAppsForSelectedDevice()
        self.seedTrustedCastDevicesIntoKernel()
        self.registerScreenLockObservers()
        let bridge = NotificationBridgeClient(state: self)
        bridge.onStatusMessage = { [weak self] msg in self?.statusMessage = msg }
        self.notificationClient = bridge
        self.notificationClient?.syncPollingState()
        self.updateManager.activateSparkleIfEmbedded(automaticChecks: self.automaticUpdateChecks)
        self.dynamicDockIconController.startObserving()
        self.clipboardAgentBridge.coreClient = self.coreClient
        self.clipboardAgentBridge.onCheckMacPrivacy = { [weak self] in
            self?.checkClipboardPrivacyForSync(isImage: false) ?? false
        }
        self.clipboardAgentBridge.shouldAcceptIncoming = { [weak self] isImage in
            guard let self else { return false }
            return isImage
                ? self.clipboardSyncMode == "textAndImages"
                : self.clipboardSyncMode != "off"
        }
    }

    public var hasOpenMirrorWindow: Bool {
        !mirrorWindows.isEmpty
    }

    public var hasOpenAppWindow: Bool {
        !mirrorWindows.isEmpty || castMirrorWindow != nil
    }

    public var selectedDevice: AndroidDeviceRow? {
        devices.first { $0.id == selectedDeviceId }
    }

    var focusedMirrorWindow: MirrorWindowController? {
        if let id = focusedSessionId, let win = mirrorWindows[id] {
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

    public static var previewDeviceMode: String? {
        let mode = ProcessInfo.processInfo.environment["AMIRROR_PREVIEW_DEVICES"]
        return (mode == "1" || mode == "2") ? mode : nil
    }

    public static var isPreviewDevicesEnabled: Bool {
        previewDeviceMode != nil
    }

    public static func previewDevices(mode: String? = previewDeviceMode) -> [AndroidDeviceRow] {
        if mode == "2" {
            return [
                AndroidDeviceRow(
                    id: "192.0.2.42:5555",
                    serial: "192.0.2.42:5555",
                    displayName: "Pixel 10a",
                    transportLabel: "Wi-Fi",
                    online: true,
                    resolution: "Auto"
                ),
                AndroidDeviceRow(
                    id: "R5CY100001A",
                    serial: "R5CY100001A",
                    displayName: "Galaxy S25",
                    transportLabel: "USB",
                    online: true,
                    resolution: "Auto"
                ),
            ]
        }
        return [
            AndroidDeviceRow(
                id: "192.0.2.42:5555",
                serial: "192.0.2.42:5555",
                displayName: "Pixel 10a",
                transportLabel: "Wi-Fi",
                online: true,
                resolution: "Auto"
            ),
            AndroidDeviceRow(
                id: "R5CY100001A",
                serial: "R5CY100001A",
                displayName: "Galaxy S25 Ultra",
                transportLabel: "Offline",
                online: false,
                resolution: "offline"
            ),
        ]
    }

    public static func isActionableNotice(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed == "No Android device connected" || trimmed == SpinaStrings.tr("status_no_device")
            || trimmed == "No Android device connected (adb not found)"
            || trimmed.hasSuffix("device ready") || (Int(trimmed.prefix(while: \.isNumber)) != nil && trimmed == SpinaStrings.tr("status_devices_ready_fmt").replacingOccurrences(of: "{count}", with: String(trimmed.prefix(while: \.isNumber))))
            || trimmed.hasSuffix("devices ready")
            || trimmed.hasPrefix("Preparing ")
            || trimmed.hasPrefix("Launching ")
            || trimmed.hasPrefix("Sending text to ")
            || trimmed.hasPrefix("Sending clipboard image to ")
            || trimmed.hasPrefix("Capturing screenshot") {
            return false
        }
        return true
    }

    private func updateNoticeBanner(from text: String) {
        if Self.isActionableNotice(text) {
            noticeBannerMessage = text
        }
    }

    public func dismissNoticeBanner() {
        noticeBannerMessage = nil
    }

    public func isDeviceMirroring(_ device: AndroidDeviceRow) -> Bool {
        _ = mirrorStateVersion
        return mirrorWindows.values.contains {
            $0.deviceSerial == device.serial && !$0.isCastMode && !$0.isCameraMode && $0.isSessionConnected
        }
    }

    public func isDeviceCameraOpen(_ device: AndroidDeviceRow) -> Bool {
        _ = mirrorStateVersion
        return mirrorWindows.values.contains {
            $0.deviceSerial == device.serial && $0.isCameraMode
        }
    }

    public func hasMirrorWindow(_ device: AndroidDeviceRow) -> Bool {
        _ = mirrorStateVersion
        return mirrorWindows.values.contains {
            $0.deviceSerial == device.serial && !$0.isCastMode
        }
    }

    func bumpMirrorStateVersionForTesting() {
        mirrorStateVersion &+= 1
    }

    public func openHubWindow() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        onOpenHubWindow?()
        NSApp.activate()
        onWindowVisibilityChanged?()
    }

    public func openSettingsWindow() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate()
        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            if let appMenu = NSApp.mainMenu?.items.first?.submenu,
               let settingsItem = appMenu.items.first(where: {
                   $0.keyEquivalent == "," && $0.keyEquivalentModifierMask.contains(.command)
               }),
               let action = settingsItem.action {
                NSApp.sendAction(action, to: settingsItem.target, from: nil)
            }
        }
        onWindowVisibilityChanged?()
    }

    public func performLaunchBootstrap() {
        AppDelegateState.shared.onTerminate = { [weak self] in
            self?.shutdownAllSessions()
        }
        MenuBarActions.shared.perform = { [weak self] cmd in
            self?.handleMenuCommand(cmd)
        }
        syncMenuBar()
        startTrackingDevices()
    }

    static func shouldCompleteLaunchRouting(scanSucceeded: Bool, initialViewEnv: String?) -> Bool {
        if let route = initialViewEnv, !route.isEmpty {
            return true
        }
        return scanSucceeded
    }

    @discardableResult
    func consumeLaunchRoute(
        scanSucceeded: Bool,
        initialViewEnv: String? = ProcessInfo.processInfo.environment["AMIRROR_INITIAL_VIEW"]
    ) -> LaunchRouteDecision? {
        guard !hasCompletedLaunchRouting else { return nil }
        guard Self.shouldCompleteLaunchRouting(scanSucceeded: scanSucceeded, initialViewEnv: initialViewEnv) else {
            return nil
        }
        hasCompletedLaunchRouting = true
        return evaluateLaunchRoute(initialViewEnv: initialViewEnv, isReopen: false)
    }

    public func decideReopenRoute() -> LaunchRouteDecision {
        evaluateLaunchRoute(initialViewEnv: nil, isReopen: true)
    }

    public func evaluateLaunchRoute(initialViewEnv: String?, isReopen: Bool) -> LaunchRouteDecision {
        guard let client = coreClient else { return isReopen ? .showHub : .stayInTray }
        let coreRows: [AmirrorDeviceSnapshotRow]? = devices.isEmpty ? nil : devices.map {
            AmirrorDeviceSnapshotRow(
                serial: $0.serial,
                state: $0.online ? "device" : $0.resolution,
                online: $0.online,
                unauthorized: !$0.online && $0.transportLabel.caseInsensitiveCompare("Unauthorized") == .orderedSame,
                model: nil, product: nil, transportId: nil, displayName: $0.displayName,
                isWifi: $0.transportLabel == "Wi-Fi" || $0.serial.contains(":") || $0.serial.contains("_adb-tls-connect"),
                isEmulator: $0.isEmulator, transportLabel: $0.transportLabel, resolution: $0.resolution,
                hardwareSerial: resolvedHardwareSerials[$0.serial], battery: nil
            )
        }
        guard let res = try? client.evaluateLaunchRoute(initialView: initialViewEnv, isReopen: isReopen, devices: coreRows) else {
            return isReopen ? .showHub : .stayInTray
        }
        switch res.kind {
        case AmirrorLaunchRoute.mirrorDevice:
            return res.serial.flatMap { s in devices.first { $0.serial == s }.map(LaunchRouteDecision.mirrorDevice) } ?? .showHub
        case AmirrorLaunchRoute.showHub: return .showHub
        default: return .stayInTray
        }
    }

    private func completeLaunchRoutingIfNeeded(
        scanSucceeded: Bool,
        initialViewEnv: String? = ProcessInfo.processInfo.environment["AMIRROR_INITIAL_VIEW"]
    ) {
        guard let decision = consumeLaunchRoute(scanSucceeded: scanSucceeded, initialViewEnv: initialViewEnv) else {
            return
        }
        switch decision {
        case .stayInTray:
            if initialViewEnv == "mirror_cast" {
                openPreviewCastMirrorIfRequested()
            } else {
                onWindowVisibilityChanged?()
            }
        case let .mirrorDevice(device):
            selectedDeviceId = device.id
            showOrStartMirroring(device)
            onWindowVisibilityChanged?()
        case .showHub:
            switch initialViewEnv {
            case "apps":
                activeSheet = .apps
            case "files":
                activeSheet = .files
            case "cast":
                activeSheet = .cast
            case "wireless":
                activeSheet = .wireless
            default:
                break
            }
            openHubWindow()
        }
    }

    private func openPreviewCastMirrorIfRequested() {
        guard let client = coreClient else {
            onWindowVisibilityChanged?()
            return
        }
        let win = MirrorWindowController(title: "Pixel 10a", deviceSerial: "preview", displayId: 0, client: client)
        win.enterCastMode(title: "Pixel 10a")
        win.directHidKeyMode = directHidKeyMode
        let sid = win.mirrorSessionId
        if sid != 0 {
            mirrorWindows[sid] = win
            castMirrorWindow = win
            win.onClose = { [weak self] closedId in
                guard let self else { return }
                self.mirrorWindows.removeValue(forKey: closedId)
                if self.castMirrorWindow?.mirrorSessionId == closedId {
                    self.castMirrorWindow = nil
                }
                self.mirrorStateVersion &+= 1
                self.syncMenuBar()
                self.onWindowVisibilityChanged?()
            }
        }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        win.showWindow(nil)
        NSApp.activate()
        onWindowVisibilityChanged?()
    }

    static func shouldRetargetSelectionForTrayAction(activeSheet: ActiveHubSheet?) -> Bool {
        activeSheet == nil
    }

    public func handleMenuBarMirrorTap(_ device: AndroidDeviceRow) {
        if Self.shouldRetargetSelectionForTrayAction(activeSheet: activeSheet) {
            selectedDeviceId = device.id
        }
        showOrStartMirroring(device)
    }

    public func handleMenuBarCameraTap(_ device: AndroidDeviceRow) {
        if Self.shouldRetargetSelectionForTrayAction(activeSheet: activeSheet) {
            selectedDeviceId = device.id
        }
        showOrStartCameraMirroring(device)
    }

    public func showOrStartMirroring(_ device: AndroidDeviceRow) {
        if let win = mirrorWindows.values.first(where: {
            $0.deviceSerial == device.serial && !$0.isCastMode && !$0.isCameraMode && $0.isSessionConnected
        }) {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            win.showWindow(nil)
            win.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            onWindowVisibilityChanged?()
            return
        }
        startMirroring(device)
    }

    public func showOrStartCameraMirroring(
        _ device: AndroidDeviceRow,
        facing: CameraFacing = .back,
        torch: Bool = false
    ) {
        if let win = mirrorWindows.values.first(where: {
            $0.deviceSerial == device.serial && $0.isCameraMode
        }) {
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            win.showWindow(nil)
            win.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            onWindowVisibilityChanged?()
            if win.isSessionConnected || win.isCameraRestarting || win.isSessionStartInFlight {
                return
            }
            // Existing camera window disconnected or failed: restart cleanly in-place (preserving facing/torch).
            if let cfgJSON = win.onCameraRestartConfig?(win.cameraConfig) {
                win.restartCameraSession(config: win.cameraConfig, configJSON: cfgJSON)
            } else {
                startCameraMirroring(device, facing: win.cameraConfig.facing, torch: win.cameraConfig.torch)
            }
            return
        }
        startCameraMirroring(device, facing: facing, torch: torch)
    }

    public func isDeviceRecording(_ device: AndroidDeviceRow) -> Bool {
        _ = mirrorStateVersion
        return mirrorWindows.values.contains {
            $0.deviceSerial == device.serial && !$0.isCastMode && !$0.isCameraMode && $0.isRecording
        }
    }

    public func toggleRecording(for device: AndroidDeviceRow) {
        guard let win = mirrorWindows.values.first(where: {
            $0.deviceSerial == device.serial && !$0.isCastMode && !$0.isCameraMode && $0.isSessionConnected
        }) else {
            statusMessage = "Open a mirror window for \(device.displayName) to record."
            return
        }
        _ = win.toggleRecording()
    }

    public func requestClipboardGet(for device: AndroidDeviceRow) {
        guard let win = mirrorWindows.values.first(where: {
            $0.deviceSerial == device.serial && !$0.isCastMode && !$0.isCameraMode && $0.isSessionConnected
        }) else {
            statusMessage = "Open a mirror window for \(device.displayName) to fetch clipboard."
            return
        }
        _ = win.requestClipboardGet()
    }

    public func refreshDevices() {
        if Self.isPreviewDevicesEnabled {
            let preview = Self.previewDevices()
            resolvedHardwareSerials = [:]
            devices = preview
            seedPreviewWaveBDataIfNeeded(for: preview)
            if selectedDeviceId == nil {
                selectedDeviceId = preview.first?.id
            }
            let onlineCount = preview.filter(\.online).count
            scanErrorMessage = nil
            statusMessage = onlineCount == 0
                ? SpinaStrings.tr("status_no_device")
                : SpinaStrings.tr("status_devices_ready_fmt").replacingOccurrences(of: "{count}", with: "\(onlineCount)")
            noticeBannerMessage = nil
            completeLaunchRoutingIfNeeded(scanSucceeded: true)
            return
        }
        guard !isRefreshing else { return }
        guard let client = coreClient else {
            scanErrorMessage = "Core library unavailable"
            statusMessage = "Core library unavailable"
            completeLaunchRoutingIfNeeded(scanSucceeded: false)
            return
        }
        guard let adbPath = Self.locateAdbPath() else {
            resolvedHardwareSerials = [:]
            devices = []
            scanErrorMessage = "ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."
            statusMessage = scanErrorMessage ?? "No Android device connected (adb not found)"
            completeLaunchRoutingIfNeeded(scanSucceeded: false)
            return
        }
        isRefreshing = true
        Task.detached { [weak self] in
            let outcome: Result<(Bool, AmirrorDevicesSlice), Error>
            do {
                let res = try client.deviceRefresh(
                    adbPath: adbPath,
                    timeoutMs: 5_000,
                    enrichSerial: true,
                    enrichBattery: false
                )
                outcome = .success((res.ok, res.slice))
            } catch {
                outcome = .failure(error)
            }
            await MainActor.run {
                guard let self else { return }
                self.isRefreshing = false
                switch outcome {
                case let .success((ok, slice)):
                    self.applyDevicesSlice(slice, adbPath: adbPath, scanSucceeded: ok)
                case let .failure(err):
                    let msg = err.localizedDescription
                    self.scanErrorMessage = msg
                    self.statusMessage = msg
                    self.completeLaunchRoutingIfNeeded(scanSucceeded: false)
                }
            }
        }
    }

    nonisolated func scheduleDoorbellDrain() {
        guard doorbell.arm() else { return }
        Task { @MainActor [weak self] in
            self?.drainCoreSnapshotDoorbell()
        }
    }

    private func drainCoreSnapshotDoorbell() {
        doorbell.clear()
        guard let client = coreClient else { return }
        let mask: AmirrorDirtyMask = [.devices, .files, .apps, .cast, .notify, .clipboard]
        if let res = try? client.snapshotSlicesWithMask(mask: mask, clear: true) {
            let cleared = res.clearedMask
            let slices = res.slices
            if (cleared & AmirrorDirtyMask.devices.rawValue) != 0,
               let devDict = slices["devices"] as? [String: Any],
               let devData = try? JSONSerialization.data(withJSONObject: devDict),
               let devSlice = try? JSONDecoder().decode(AmirrorDevicesSlice.self, from: devData) {
                applyDevicesSlice(devSlice, adbPath: Self.locateAdbPath(), scanSucceeded: devSlice.hasScanned && devSlice.scanError == nil)
            }
            if (cleared & AmirrorDirtyMask.files.rawValue) != 0,
               let filesDict = slices["files"] as? [String: Any] { applyFilesSlice(filesDict, rev: (filesDict["queue_rev"] as? NSNumber)?.uint64Value) }
            if (cleared & AmirrorDirtyMask.apps.rawValue) != 0,
               let appsDict = slices["apps"] as? [String: Any],
               appsDict["device_key"] as? String == selectedDeviceId { applyAppsSlice(appsDict) }
            if (cleared & AmirrorDirtyMask.cast.rawValue) != 0 { drainCastEventsIfNeeded() }
            if (cleared & AmirrorDirtyMask.notify.rawValue) != 0,
               let key = (slices["notify"] as? [String: Any])?["status_i18n_key"] as? String,
               !Self.shouldPreserveNotifyGuidance(incomingStatusKey: key, notificationsEnabled: notificationsEnabled, deviceOnline: selectedDevice?.online == true, allowlistEmpty: selectedDevice.map { allowedNotificationApps(forDeviceKey: $0.serial).isEmpty } ?? true, companionBundled: NotificationBridgeClient.bundledCompanionAPKURL() != nil) {
                notificationStatusSummary = NotificationBridgeClient.displayStatus(forKey: key)
            }
        }
        // Drain full FIFO batches of 32 (bounded to 32 batches / 1024 effects) so bursts never strand.
        for drained in 1...32 {
            let batch = client.pollEffects(maxItems: 32)
            for eff in batch {
                switch eff["kind"] as? String {
                case "show_toast":
                    if let key = eff["i18n_key"] as? String { statusMessage = Self.displayToastText(forKey: key, params: (eff["params"] as? [String: String]) ?? [:]) }
                case "show_os_notification": notificationClient?.handleShowOsNotificationEffect(eff)
                case "dismiss_os_notification": notificationClient?.handleDismissOsNotificationEffect(eff)
                case "write_host_clipboard": clipboardAgentBridge.handleWriteHostClipboardEffect(eff)
                default: break
                }
            }
            if batch.count < 32 { break }
            if drained == 32 { scheduleDoorbellDrain() }
        }
    }

    public nonisolated static func shouldPreserveNotifyGuidance(incomingStatusKey: String, notificationsEnabled: Bool, deviceOnline: Bool, allowlistEmpty: Bool, companionBundled: Bool) -> Bool {
        incomingStatusKey == "notify.status.off" && notificationsEnabled && (!deviceOnline || allowlistEmpty || !companionBundled)
    }

    private func applyDevicesSlice(_ slice: AmirrorDevicesSlice, adbPath: String?, scanSucceeded: Bool) {
        let prevScanErr = scanErrorMessage
        let rows = slice.devices.map(AndroidDeviceRow.init(from:))
        var hwMap: [String: String] = [:]
        var batMap: [String: DeviceBatteryInfo] = [:]
        for d in slice.devices {
            if let hw = d.hardwareSerial, !hw.isEmpty {
                hwMap[d.serial] = hw
            }
            if let b = d.battery, let lvl = b.level {
                batMap[d.serial] = DeviceBatteryInfo(
                    level: Int(lvl),
                    scale: 100,
                    acPowered: false,
                    usbPowered: false,
                    wirelessPowered: b.wirelessPowered,
                    statusCode: b.status.map(Int.init),
                    isCharging: b.charging
                )
            }
        }
        isApplyingCoreSlice = true
        resolvedHardwareSerials = hwMap
        devices = rows
        if deviceBatteryInfo != batMap {
            deviceBatteryInfo = batMap
        }
        if let sel = slice.selectedSerial, rows.contains(where: { $0.id == sel }) {
            selectedDeviceId = sel
        } else if let cur = selectedDeviceId, !rows.contains(where: { $0.id == cur }) {
            selectedDeviceId = rows.first?.id
        } else if selectedDeviceId == nil {
            selectedDeviceId = rows.first?.id
        }
        isApplyingCoreSlice = false

        if let err = slice.scanError, !err.isEmpty {
            scanErrorMessage = err
            statusMessage = err
            completeLaunchRoutingIfNeeded(scanSucceeded: false)
            return
        }
        scanErrorMessage = nil
        if prevScanErr != nil && noticeBannerMessage == prevScanErr {
            noticeBannerMessage = nil
        }
        let onlineCount = rows.filter(\.online).count
        statusMessage = onlineCount == 0
            ? SpinaStrings.tr("status_no_device")
            : SpinaStrings.tr("status_devices_ready_fmt").replacingOccurrences(of: "{count}", with: "\(onlineCount)")
        if let adbPath {
            followFoldablePostureChanges(adbPath: adbPath, rows: rows)
        }
        if slice.hasScanned {
            completeLaunchRoutingIfNeeded(scanSucceeded: scanSucceeded)
        }
    }

    public func startTrackingDevices() {
        if Self.isPreviewDevicesEnabled { refreshDevices(); return }
        guard !isTrackingActive else { return }
        guard let client = coreClient else { refreshDevices(); return }
        // Register effect wakeup even before adb is installed so Helper Cast events always arrive.
        client.setEffectWakeup { [weak self] _, _ in self?.scheduleDoorbellDrain() }
        guard let adbPath = Self.locateAdbPath() else { refreshDevices(); return }
        isTrackingActive = true
        try? client.deviceStartTracking(adbPath: adbPath, port: 5037, batteryPollSecs: 30)
        drainCoreSnapshotDoorbell()
        foldableTask?.cancel()
        foldableTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, !self.mirrorWindows.isEmpty, let p = Self.locateAdbPath() else { continue }
                self.followFoldablePostureChanges(adbPath: p, rows: self.devices)
            }
        }
    }

    public func stopTrackingDevices() {
        foldableTask?.cancel(); foldableTask = nil
        if isTrackingActive { isTrackingActive = false; try? coreClient?.deviceStopTracking() }
        coreClient?.setEffectWakeup(nil)
    }

    private func followFoldablePostureChanges(adbPath: String, rows: [AndroidDeviceRow]) {
        guard let client = coreClient else { return }
        for win in mirrorWindows.values where !win.isCastMode && !win.isCameraMode {
            let serial = win.deviceSerial
            guard pendingStartTokens[serial] == nil,
                  let dev = rows.first(where: { $0.serial == serial && $0.online }) else {
                continue
            }
            let currentDisplay = win.currentDisplayId
            let sid = win.mirrorSessionId
            Task.detached { [weak self] in
                guard let nextDisplay = Self.resolveActiveDisplayId(
                    client: client, adbPath: adbPath, serial: serial
                ), nextDisplay != currentDisplay else { return }
                await MainActor.run {
                    guard let self, self.mirrorWindows[sid] != nil, self.pendingStartTokens[serial] == nil else { return }
                    self.startMirroring(dev, resolvedDisplayId: nextDisplay)
                }
            }
        }
    }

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
        guard let id = client.parseActiveDisplay(from: combined) else { return nil }
        return Int(id)
    }

    public func buildSessionConfigJSON(
        adbPath: String,
        serial: String,
        serverJarPath: String,
        displayId: Int = 0,
        hardwareId: String? = nil,
        startApp: String? = nil,
        newDisplay: VirtualDisplayConfig? = nil,
        cameraConfig: CameraLaunchConfig? = nil,
        clipboardAgentAvailable agentOverride: Bool? = nil
    ) throws -> Data {
        guard let client = coreClient else { throw AmirrorCoreError.libraryNotFound }
        let effective = effectiveProfileValues(hardwareSerial: hardwareId, serial: serial)
        let effectiveClipMode = Self.resolveInitialClipboardSyncMode(
            defaults: defaults,
            deviceId: serial,
            hardwareId: hardwareId
        )
        var overrides: [String: Any] = [
            "video_quality": effective.videoQuality, "video_codec": effective.videoCodec,
            "max_fps": max(1, effective.targetFps), "audio_enabled": effective.audioEnabled,
            "clipboard_sync_mode": effectiveClipMode, "clipboard_auto_sync_enabled": effective.clipboardAutoSyncEnabled,
            "stay_awake": keepScreenAwake, "power_off_on_close": effective.powerOffOnClose, "auto_reconnect": autoReconnect,
        ]
        if let src = explicitAudioSourceOverride(hardwareSerial: hardwareId, serial: serial) { overrides["audio_source"] = src }
        var req: [String: Any] = [
            "adb_path": adbPath, "port": 5037, "serial": serial, "server_jar_path": serverJarPath,
            "display_id": max(0, displayId), "clipboard_agent_available": agentOverride ?? self.clipboardAgentAvailable,
            "overrides": overrides,
        ]
        if let hardwareId, !hardwareId.isEmpty { req["hardware_serial"] = hardwareId }
        if let cameraConfig {
            let norm = cameraConfig.normalized
            var cam: [String: Any] = ["facing": norm.facing.rawValue, "torch": norm.torch]
            if !norm.size.isEmpty { cam["size"] = norm.size }
            if let fps = norm.fps { cam["fps"] = fps }
            if let zoom = norm.zoom, zoom.isFinite, zoom > 0 { cam["zoom"] = zoom }
            req["camera_config"] = cam
        } else {
            if let startApp, !startApp.isEmpty { req["start_app"] = startApp }
            if let newDisplay {
                req["new_display"] = ["width": newDisplay.width, "height": newDisplay.height, "dpi": newDisplay.dpi, "flex_display": newDisplay.flexDisplay, "no_vd_destroy_content": newDisplay.noVdDestroyContent]
            }
        }
        return try client.buildSessionConfig(payload: req).configData
    }

    func closeExistingMirrors(forSerial serial: String, includeCamera: Bool = true) {
        pendingStartTokens.removeValue(forKey: serial)
        let existingIds = mirrorWindows.filter { _, win in
            win.deviceSerial == serial && (includeCamera || !win.isCameraMode)
        }.map(\.key)
        var removedAny = false
        var closedDeviceKeys = Set<String>()
        for id in existingIds {
            if let key = audioVolumeCheckDeviceKeys.removeValue(forKey: id) {
                closedDeviceKeys.insert(key)
            }
            sessionAutosyncEnabled.remove(id)
            liveClipboardAgentSessions.remove(id)
            if let old = mirrorWindows.removeValue(forKey: id) {
                removedAny = true
                old.onClose = nil
                old.onBecomeKey = nil
                old.onSessionStateChanged = nil
                old.stopAndDrain()
                old.close()
            }
            let keyId = (NSApp.keyWindow?.windowController as? MirrorWindowController)?.mirrorSessionId
            if let res = try? coreClient?.sessionFocus(action: "close", sessionId: id, keyWindowSessionId: keyId) {
                focusedSessionId = res.focusedSessionId
                activeMirrorSerial = res.activeSerial
            } else {
                focusedSessionId = mirrorWindows.keys.first
                activeMirrorSerial = focusedMirrorWindow?.deviceSerial
            }
        }
        let removedAnySerial = serial
        stopClipboardAgentIfUnused(forSerial: removedAnySerial)
        if closedDeviceKeys.isEmpty {
            cancelAudioVolumeCheckIfUnused(forSerial: removedAnySerial)
        } else {
            for key in closedDeviceKeys {
                cancelAudioVolumeCheckIfUnused(forDeviceKey: key, forSerial: removedAnySerial)
            }
        }
        if removedAny {
            mirrorStateVersion &+= 1
            onWindowVisibilityChanged?()
        }
        notificationClient?.syncPollingState()
    }

    func recomputeClipboardAgentStatus() {
        let hasActive = clipboardAgentStates.values.contains {
            if case .active = $0 { return true }
            return false
        }
        if hasActive {
            clipboardAgentAvailable = true
            clipboardAgentStatus = .active
            return
        }
        clipboardAgentAvailable = false
        let hasStarting = clipboardAgentStates.values.contains {
            if case .starting = $0 { return true }
            return false
        }
        if hasStarting {
            clipboardAgentStatus = .starting
            return
        }
        if let firstUnavailable = clipboardAgentStates.values.compactMap({ status -> String? in
            if case let .unavailable(reason) = status { return reason }
            return nil
        }).first {
            clipboardAgentStatus = .unavailable(firstUnavailable)
            return
        }
        clipboardAgentStatus = clipboardAgentBundled
            ? .bundledIdle
            : .unavailable("Bundled amirror-clipboard-agent.jar missing")
    }

    func handleClipboardAgentStateChange(serial: String, status: ClipboardAgentStatus) {
        clipboardAgentStates[serial] = status
        switch status {
        case .active:
            for (sid, win) in mirrorWindows where !win.isCastMode && win.deviceSerial == serial && win.isSessionConnected {
                liveClipboardAgentSessions.insert(sid)
                applyClipboardPrivacy(to: sid)
            }
        case .starting:
            break
        case .bundledIdle, .unavailable:
            for (sid, win) in mirrorWindows where !win.isCastMode && win.deviceSerial == serial {
                liveClipboardAgentSessions.remove(sid)
                applyClipboardPrivacy(to: sid)
            }
        }
        recomputeClipboardAgentStatus()
    }

    private func startClipboardAgentIfNeeded(for serial: String, sessionId: UInt64) {
        guard clipboardSyncMode != "off" else { return }
        guard let jarPath = ClipboardAgentBridge.locateClipboardAgentJarPath() else {
            clipboardAgentBundled = false
            handleClipboardAgentStateChange(
                serial: serial,
                status: .unavailable("Bundled amirror-clipboard-agent.jar missing")
            )
            return
        }
        clipboardAgentBundled = true
        guard let adbPath = Self.locateAdbPath() else {
            handleClipboardAgentStateChange(
                serial: serial,
                status: .unavailable("adb executable not found")
            )
            return
        }
        let allowImages = (clipboardSyncMode == "textAndImages")
        if clipboardAgentBridge.activeAllowImages(serial: serial) == allowImages {
            if clipboardAgentBridge.isActive(serial: serial) {
                liveClipboardAgentSessions.insert(sessionId)
                applyClipboardPrivacy(to: sessionId)
                recomputeClipboardAgentStatus()
                return
            }
            if clipboardAgentBridge.hasSession(serial: serial) {
                return
            }
        }
        clipboardAgentBridge.start(
            serial: serial,
            adbPath: adbPath,
            jarPath: jarPath,
            allowImages: allowImages,
            onStateChange: { [weak self] newStatus in
                self?.handleClipboardAgentStateChange(serial: serial, status: newStatus)
            }
        )
    }

    func handleMirrorWindowClosed(_ closedId: UInt64) {
        let closedDeviceKey = audioVolumeCheckDeviceKeys.removeValue(forKey: closedId)
        sessionAutosyncEnabled.remove(closedId)
        liveClipboardAgentSessions.remove(closedId)
        var closedSerial: String?
        if let closed = mirrorWindows.removeValue(forKey: closedId) {
            closedSerial = closed.deviceSerial
            if !closed.isCameraMode {
                pendingStartTokens.removeValue(forKey: closed.deviceSerial)
            }
            if closed === castMirrorWindow {
                castMirrorWindow = nil
            }
        }
        if let closedSerial {
            stopClipboardAgentIfUnused(forSerial: closedSerial)
            cancelAudioVolumeCheckIfUnused(forDeviceKey: closedDeviceKey, forSerial: closedSerial)
        }
        let keyId = (NSApp.keyWindow?.windowController as? MirrorWindowController)?.mirrorSessionId
        if let res = try? coreClient?.sessionFocus(action: "close", sessionId: closedId, keyWindowSessionId: keyId) {
            focusedSessionId = res.focusedSessionId
            activeMirrorSerial = res.activeSerial
        } else {
            focusedSessionId = mirrorWindows.keys.first
            activeMirrorSerial = focusedMirrorWindow?.deviceSerial
        }
        mirrorStateVersion &+= 1
        syncMenuBar()
        notificationClient?.syncPollingState()
        onWindowVisibilityChanged?()
    }
    func stopClipboardAgentIfUnused(forSerial serial: String) {
        let stillUsed = mirrorWindows.values.contains {
            !$0.isCastMode && !$0.isCameraMode && $0.deviceSerial == serial
        }
        if !stillUsed {
            clipboardAgentBridge.stop(serial: serial)
            clipboardAgentStates.removeValue(forKey: serial)
            recomputeClipboardAgentStatus()
        }
    }

    func syncClipboardAgentLifecycleForModeChange() {
        if clipboardSyncMode == "off" {
            clipboardAgentBridge.stopAll()
            clipboardAgentStates.removeAll()
            liveClipboardAgentSessions.removeAll()
            recomputeClipboardAgentStatus()
            return
        }
        var seenSerials = Set<String>()
        for (sid, win) in mirrorWindows where !win.isCastMode && !win.isCameraMode && win.isSessionConnected {
            if seenSerials.insert(win.deviceSerial).inserted {
                startClipboardAgentIfNeeded(for: win.deviceSerial, sessionId: sid)
            }
        }
        if seenSerials.isEmpty {
            recomputeClipboardAgentStatus()
        }
    }

    public func startMirroring(
        _ device: AndroidDeviceRow,
        resolvedDisplayId: Int? = nil,
        startApp: String? = nil,
        newDisplay: VirtualDisplayConfig? = nil
    ) {
        guard device.online else {
            statusMessage = "\(device.displayName) is \(device.transportLabel)"
            return
        }
        guard let client = coreClient else {
            statusMessage = "Cannot mirror: core engine unavailable."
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

        let token = UUID()
        let replaceExisting = (newDisplay == nil)
        if replaceExisting {
            pendingStartTokens[device.serial] = token
        }
        statusMessage = newDisplay != nil
            ? "Opening \(startApp ?? "app") in virtual display…"
            : "Preparing \(device.displayName)…"
        let knownHardwareId = resolvedHardwareSerials[device.serial]
        Task.detached { [weak self] in
            let displayId = resolvedDisplayId ?? (newDisplay != nil ? 0 : (Self.resolveActiveDisplayId(
                client: client, adbPath: adbPath, serial: device.serial
            ) ?? 0))
            let hardwareId = knownHardwareId
            await MainActor.run {
                guard let self else { return }
                if replaceExisting {
                    guard self.pendingStartTokens[device.serial] == token else { return }
                    self.pendingStartTokens.removeValue(forKey: device.serial)
                }
                self.openMirrorWindow(
                    device: device,
                    client: client,
                    adbPath: adbPath,
                    jarPath: jarPath,
                    displayId: displayId,
                    hardwareId: hardwareId,
                    startApp: startApp,
                    newDisplay: newDisplay,
                    replaceExisting: replaceExisting
                )
            }
        }
    }

    public func startCameraMirroring(
        _ device: AndroidDeviceRow,
        facing: CameraFacing = .back,
        torch: Bool = false
    ) {
        guard device.online else {
            statusMessage = "\(device.displayName) is \(device.transportLabel)"
            return
        }
        guard let client = coreClient else {
            statusMessage = "Cannot open camera: core engine unavailable."
            return
        }
        guard let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot open camera: adb executable not found."
            return
        }
        guard let jarPath = Self.locateServerJarPath() else {
            statusMessage = "Cannot open camera: bundled scrcpy/scrcpy-server not found."
            return
        }
        let camConfig = CameraLaunchConfig(facing: facing, torch: torch).normalized
        statusMessage = "Opening \(device.displayName) camera…"
        openMirrorWindow(
            device: device,
            client: client,
            adbPath: adbPath,
            jarPath: jarPath,
            displayId: 0,
            hardwareId: resolvedHardwareSerials[device.serial],
            replaceExisting: false,
            isCameraMode: true,
            cameraConfig: camConfig
        )
    }

    func openMirrorWindow(
        device: AndroidDeviceRow,
        client: AmirrorCoreClient,
        adbPath: String,
        jarPath: String,
        displayId: Int,
        hardwareId: String?,
        startApp: String? = nil,
        newDisplay: VirtualDisplayConfig? = nil,
        replaceExisting: Bool = true,
        isCameraMode: Bool = false,
        cameraConfig: CameraLaunchConfig? = nil
    ) {
        // Keep stock scrcpy-server clipboard_autosync false in live sessions; ClipboardAgentBridge
        // provides the verified IS_SENSITIVE-filtering bidirectional clipboard channel.
        guard let cfgJSON = try? buildSessionConfigJSON(
            adbPath: adbPath,
            serial: device.serial,
            serverJarPath: jarPath,
            displayId: displayId,
            hardwareId: hardwareId,
            startApp: startApp,
            newDisplay: newDisplay,
            cameraConfig: isCameraMode ? (cameraConfig ?? CameraLaunchConfig()) : nil,
            clipboardAgentAvailable: false
        ) else {
            statusMessage = "Cannot mirror: invalid session configuration."
            return
        }
        if isCameraMode {
            let existingCamIds = mirrorWindows.filter { $0.value.deviceSerial == device.serial && $0.value.isCameraMode }.map(\.key)
            for id in existingCamIds {
                if let old = mirrorWindows.removeValue(forKey: id) {
                    old.onClose = nil
                    old.onBecomeKey = nil
                    old.onSessionStateChanged = nil
                    old.stopAndDrain()
                    old.close()
                }
                let keyId = (NSApp.keyWindow?.windowController as? MirrorWindowController)?.mirrorSessionId
                if let res = try? client.sessionFocus(action: "close", sessionId: id, keyWindowSessionId: keyId) {
                    focusedSessionId = res.focusedSessionId
                    activeMirrorSerial = res.activeSerial
                }
            }
        } else if replaceExisting {
            closeExistingMirrors(forSerial: device.serial, includeCamera: false)
        }
        let matchesCast = !isCameraMode && replaceExisting && matchesActiveCastDevice(serial: device.serial, hardwareId: hardwareId)
        if matchesCast {
            castHandoffTargetSerial = device.serial
            stepCastHandoff(event: "adb_begin_probe", adbReady: false, helperLive: true, targetSerial: device.serial, hardwareId: hardwareId)
        }

        let effectiveCamera = isCameraMode ? (cameraConfig ?? CameraLaunchConfig()).normalized : nil
        let title: String = if let effectiveCamera {
            "\(device.displayName) — Camera (\(effectiveCamera.facing.displayLabel))"
        } else if let startApp {
            "\(device.displayName) — \(startApp)"
        } else {
            device.displayName
        }
        let controller = MirrorWindowController(
            title: title,
            deviceSerial: device.serial,
            displayId: displayId,
            client: client,
            isCameraMode: isCameraMode,
            cameraConfig: effectiveCamera
        )
        guard !controller.allocationFailed, controller.mirrorSessionId != 0 else {
            statusMessage = "Cannot mirror: all mirror session slots are occupied."
            return
        }
        let cfgObj = (try? JSONSerialization.jsonObject(with: cfgJSON)) as? [String: Any]
        let effective = effectiveProfileValues(hardwareSerial: hardwareId, serial: device.serial)
        let effectiveAudioSource: AudioSourcePreset = (cfgObj?["audio_dup"] as? Bool == true) ? .playbackDup
            : AudioSourcePreset.normalize(cfgObj?["audio_source"] as? String ?? effective.audioSource)
        controller.directHidKeyMode = effective.directHidKeyMode
        controller.trackpadGesturesEnabled = trackpadGesturesEnabled
        controller.audioSourcePreset = effectiveAudioSource
        controller.isFlexDisplay = !isCameraMode && (newDisplay?.flexDisplay == true)
        controller.clipboardLocallyDisabled = isCameraMode || (clipboardSyncMode == "off") || !effective.clipboardAutoSyncEnabled
        if isCameraMode {
            controller.onCameraRestartConfig = { [weak self] nextCam in
                guard let self else { return nil }
                return try? self.buildSessionConfigJSON(
                    adbPath: adbPath,
                    serial: device.serial,
                    serverJarPath: jarPath,
                    displayId: 0,
                    hardwareId: hardwareId,
                    cameraConfig: nextCam,
                    clipboardAgentAvailable: false
                )
            }
        }
        let sid = controller.mirrorSessionId
        if cfgObj?["clipboard_autosync"] as? Bool == true { sessionAutosyncEnabled.insert(sid) }
        controller.onStatusMessage = { [weak self] msg in self?.statusMessage = msg }
        controller.onSessionStateChanged = { [weak self] in
            guard let self else { return }
            if let win = self.mirrorWindows[sid] {
                _ = try? client.sessionFocus(action: "update", sessionId: sid, status: win.sessionStatus, recordingActive: win.isRecording)
            }
            self.mirrorStateVersion &+= 1
            self.syncMenuBar()
        }
        controller.onBeforeUnicodePaste = { [weak self] text in
            self?.clipboardAgentBridge.suppressIncomingText(text)
        }
        controller.onFilesDropped = { [weak self] urls in
            self?.handleDroppedFiles(urls, onDeviceSerial: device.serial, displayName: device.displayName)
        }
        controller.onSessionConnected = { [weak self] connectedSid in
            guard let self else { return }
            _ = try? client.sessionFocus(action: "update", sessionId: connectedSid, status: "connected")
            guard !isCameraMode else { return }
            self.applyClipboardPrivacy(to: connectedSid)
            self.startClipboardAgentIfNeeded(for: device.serial, sessionId: connectedSid)
            self.scheduleRemoteSubmixVolumeCheck(
                sessionId: connectedSid,
                serial: device.serial,
                hardwareId: hardwareId,
                adbPath: adbPath,
                client: client,
                audioEnabled: effective.audioEnabled,
                audioSource: effectiveAudioSource
            )
        }
        let mirrorHardwareId = hardwareId
        controller.onFirstDecodedFrame = { [weak self] frameSid in
            guard let self, !isCameraMode else { return }
            if effective.autoTurnScreenOff, let win = self.mirrorWindows[frameSid], !win.isCastMode {
                _ = win.setScreenPower(on: false)
            }
            if self.matchesActiveCastDevice(serial: device.serial, hardwareId: mirrorHardwareId) {
                self.stepCastHandoff(event: "adb_first_frame", adbReady: true, helperLive: self.castMirrorWindow != nil, targetSerial: device.serial, hardwareId: mirrorHardwareId)
            }
        }
        controller.onBecomeKey = { [weak self] keySid in
            guard let self else { return }
            if let res = try? client.sessionFocus(action: "focus", sessionId: keySid) {
                self.focusedSessionId = res.focusedSessionId
                self.activeMirrorSerial = res.activeSerial
            }
            self.syncMenuBar()
        }
        controller.onClose = { [weak self] closedId in
            self?.handleMirrorWindowClosed(closedId)
        }
        mirrorWindows[sid] = controller
        let kind = isCameraMode ? "camera" : (newDisplay != nil ? "virtual_display" : "mirror")
        if let res = try? client.sessionFocus(
            action: "register", sessionId: sid, serial: device.serial, hardwareSerial: hardwareId, kind: kind, displayId: displayId,
            audioEnabled: cfgObj?["audio_enabled"] as? Bool, audioSource: cfgObj?["audio_source"] as? String,
            audioDup: cfgObj?["audio_dup"] as? Bool, videoCodec: cfgObj?["video_codec"] as? String
        ) {
            focusedSessionId = res.focusedSessionId
            activeMirrorSerial = res.activeSerial
        } else {
            focusedSessionId = sid
            activeMirrorSerial = device.serial
        }
        mirrorStateVersion &+= 1
        syncMenuBar()
        notificationClient?.syncPollingState()
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        controller.showWindow(nil)
        controller.startMirrorSession(
            configJSON: cfgJSON,
            audioEnabled: isCameraMode ? false : effective.audioEnabled,
            useSerialCameraQueue: isCameraMode
        )
        NSApp.activate()
        controller.window?.makeKeyAndOrderFront(nil)
        controller.window?.makeFirstResponder(controller.videoViewForTesting())
        onWindowVisibilityChanged?()
    }

    private func deviceKeyForAudioCheck(hardwareId: String?, serial: String) -> String {
        WirelessAdbHelper.profileKey(
            hardwareSerial: hardwareId ?? resolvedHardwareSerials[serial],
            transportSerial: serial
        )
    }

    private func cancelAudioVolumeCheckIfUnused(forDeviceKey deviceKey: String? = nil, forSerial serial: String? = nil) {
        let key = deviceKey ?? serial.map { deviceKeyForAudioCheck(hardwareId: nil, serial: $0) }
        guard let key else { return }
        let stillUsed = mirrorWindows.contains { sid, win in
            guard !win.isCastMode, win.isSessionConnected else { return false }
            let winKey = audioVolumeCheckDeviceKeys[sid] ?? deviceKeyForAudioCheck(hardwareId: nil, serial: win.deviceSerial)
            return winKey == key
        }
        if !stillUsed {
            audioVolumeCheckTasks.removeValue(forKey: key)?.cancel()
            audioVolumeCheckTokens.removeValue(forKey: key)
        }
    }

    private func scheduleRemoteSubmixVolumeCheck(
        sessionId: UInt64,
        serial: String,
        hardwareId: String?,
        adbPath: String,
        client: AmirrorCoreClient,
        audioEnabled: Bool,
        audioSource: AudioSourcePreset
    ) {
        guard let win = mirrorWindows[sessionId],
              RemoteSubmixVolumeHelper.shouldRunCheck(
                  audioEnabled: audioEnabled,
                  audioSource: audioSource,
                  isCastMode: win.isCastMode,
                  audioStreamUnsupported: win.audioStreamUnsupported
              ) else {
            return
        }
        let deviceKey = deviceKeyForAudioCheck(hardwareId: hardwareId, serial: serial)
        audioVolumeCheckDeviceKeys[sessionId] = deviceKey
        // Deduplicate in-flight mute checks by physical device key so concurrent virtual-display
        // sessions on the same phone never double-toggle KEYCODE_VOLUME_MUTE back to muted.
        guard audioVolumeCheckTasks[deviceKey] == nil else { return }
        let token = UUID()
        audioVolumeCheckTokens[deviceKey] = token
        let hasEligibleWindow: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.mirrorWindows.contains { sid, current in
                let winKey = self.audioVolumeCheckDeviceKeys[sid]
                    ?? self.deviceKeyForAudioCheck(hardwareId: nil, serial: current.deviceSerial)
                return winKey == deviceKey && current.isSessionConnected && RemoteSubmixVolumeHelper.shouldRunCheck(
                    audioEnabled: current.audioWanted, audioSource: current.audioSourcePreset,
                    isCastMode: current.isCastMode, audioStreamUnsupported: current.audioStreamUnsupported
                )
            }
        }
        let isEligible: @Sendable () async -> Bool = { await hasEligibleWindow() }
        let clearTask: @Sendable () async -> Void = { [weak self] in
            _ = await MainActor.run {
                guard let self, self.audioVolumeCheckTokens[deviceKey] == token else { return }
                self.audioVolumeCheckTasks.removeValue(forKey: deviceKey)
                self.audioVolumeCheckTokens.removeValue(forKey: deviceKey)
            }
        }
        let task = Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: RemoteSubmixVolumeHelper.initialSettleNanoseconds)
            guard !Task.isCancelled, await isEligible(), !Task.isCancelled else {
                await clearTask()
                return
            }
            let warning = await RemoteSubmixVolumeHelper.checkAndRemediate(
                client: client, adbPath: adbPath, serial: serial, isStillEligible: isEligible
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                if self.audioVolumeCheckTokens[deviceKey] == token {
                    self.audioVolumeCheckTasks.removeValue(forKey: deviceKey)
                    self.audioVolumeCheckTokens.removeValue(forKey: deviceKey)
                }
                guard !Task.isCancelled, let warning, hasEligibleWindow() else { return }
                self.statusMessage = warning
            }
        }
        audioVolumeCheckTasks[deviceKey] = task
    }

    public func shutdownAllSessions() {
        for task in audioVolumeCheckTasks.values {
            task.cancel()
        }
        audioVolumeCheckTasks.removeAll()
        audioVolumeCheckTokens.removeAll()
        audioVolumeCheckDeviceKeys.removeAll()
        stopTrackingDevices()
        stopFilePolling()
        stopCastListener()
        clipboardAgentBridge.stopAll()
        clipboardAgentStates.removeAll()
        liveClipboardAgentSessions.removeAll()
        recomputeClipboardAgentStatus()
        notificationClient?.stopPolling(sendPause: true)
        dynamicDockIconController.stopObserving()
        removeScreenLockObservers()
        pendingStartTokens.removeAll()
        let active = Array(mirrorWindows.values)
        mirrorWindows.removeAll()
        castMirrorWindow = nil
        focusedSessionId = nil
        activeMirrorSerial = nil
        mirrorStateVersion &+= 1
        for win in active {
            win.onClose = nil
            win.onBecomeKey = nil
            win.onSessionStateChanged = nil
            win.stopAndDrain(waitForTeardown: true)
            win.close()
        }
        // Also drain any teardown previously dispatched asynchronously by `windowWillClose`.
        MirrorWindowController.waitForPendingTeardowns(timeout: .seconds(5))
    }

    public func checkForUpdates() {
        updateManager.checkForUpdates(automaticChecks: automaticUpdateChecks)
    }

    var isHubKey: Bool {
        if let win = NSApp.keyWindow {
            return !(win.windowController is MirrorWindowController)
        }
        return false
    }
}

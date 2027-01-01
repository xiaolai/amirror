import AmirrorCoreFFI
import AppKit
import CAmirrorCore
import Foundation
import os

private final class WeakDecoderBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var _decoder: VideoDecoder?

    var decoder: VideoDecoder? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _decoder
        }
        set {
            lock.lock()
            _decoder = newValue
            lock.unlock()
        }
    }
}

private final class MirrorCallbackRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var invalidated = false
    private var lastRecordingFinalization: (event: UInt32, message: String)?
    private var videoHandler: (@Sendable (UInt64, VideoPacketMeta, Data) -> Void)?
    private var statusHandler: (@Sendable (UInt64, UInt32, Int32, String) -> Void)?

    func configure(
        onVideo: @escaping @Sendable (UInt64, VideoPacketMeta, Data) -> Void,
        onStatus: @escaping @Sendable (UInt64, UInt32, Int32, String) -> Void
    ) {
        lock.lock()
        invalidated = false
        generation &+= 1
        videoHandler = onVideo
        statusHandler = onStatus
        lock.unlock()
    }

    func clearAndInvalidate() {
        lock.lock()
        invalidated = true
        generation &+= 1
        videoHandler = nil
        statusHandler = nil
        lock.unlock()
    }

    func currentGeneration() -> UInt64 {
        lock.lock()
        let gen = generation
        lock.unlock()
        return gen
    }

    func resetLastRecordingFinalization() {
        lock.lock()
        lastRecordingFinalization = nil
        lock.unlock()
    }

    func takeLastRecordingFinalization() -> (event: UInt32, message: String)? {
        lock.lock()
        let value = lastRecordingFinalization
        lastRecordingFinalization = nil
        lock.unlock()
        return value
    }

    func isValid(generation expected: UInt64) -> Bool {
        lock.lock()
        let ok = (!invalidated && generation == expected)
        lock.unlock()
        return ok
    }

    func isInvalidated() -> Bool {
        lock.lock()
        let flag = invalidated
        lock.unlock()
        return flag
    }

    func handleVideo(meta: VideoPacketMeta, data: Data) {
        lock.lock()
        let gen = generation
        let fn = videoHandler
        lock.unlock()
        fn?(gen, meta, data)
    }

    func handleStatus(event: UInt32, code: Int32, message: String) {
        lock.lock()
        let gen = generation
        let fn = statusHandler
        if event == AmirrorCoreClient.StatusEvent.recordingSaved.rawValue
            || event == AmirrorCoreClient.StatusEvent.recordingPartial.rawValue
            || event == AmirrorCoreClient.StatusEvent.recordingCorrupt.rawValue {
            lastRecordingFinalization = (event: event, message: message)
        }
        lock.unlock()
        fn?(gen, event, code, message)
    }

    func replayStatus(generation gen: UInt64, event: UInt32, code: Int32, message: String) {
        lock.lock()
        let fn = statusHandler
        if event == AmirrorCoreClient.StatusEvent.recordingSaved.rawValue
            || event == AmirrorCoreClient.StatusEvent.recordingPartial.rawValue
            || event == AmirrorCoreClient.StatusEvent.recordingCorrupt.rawValue {
            lastRecordingFinalization = (event: event, message: message)
        }
        lock.unlock()
        fn?(gen, event, code, message)
    }
}

/// Pure AppKit mirror window controller (`NSToolbar` `.unifiedCompact`, `titleVisibility = .hidden`,
/// native traffic lights intact). Owns a unique monotonic `mirrorSessionId` and retains its
/// `MirrorCallbackRelay` until Rust confirms both callbacks are unregistered and drained.
@MainActor
public final class MirrorWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSToolbarItemValidation {
    private nonisolated static let pendingTeardownGroup = DispatchGroup()
    private nonisolated static let inputLogger = Logger(subsystem: "local.adbmirror.mac", category: "mirror")
    private let lastInputErrorUptime = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
    private static let toolbarIdentifier = NSToolbar.Identifier("local.adbmirror.mirror.toolbar")
    private static let itemBack = NSToolbarItem.Identifier("mirror.back")
    private static let itemHome = NSToolbarItem.Identifier("mirror.home")
    private static let itemRecents = NSToolbarItem.Identifier("mirror.recents")
    private static let itemRecord = NSToolbarItem.Identifier("mirror.record")
    private static let itemMute = NSToolbarItem.Identifier("mirror.mute")
    private static let itemScreenOff = NSToolbarItem.Identifier("mirror.screenOff")
    private static let itemZoom = NSToolbarItem.Identifier("mirror.zoom")
    private static let itemPin = NSToolbarItem.Identifier("mirror.pin")
    private static let itemFlipCamera = NSToolbarItem.Identifier("camera.flip")
    private static let itemTorch = NSToolbarItem.Identifier("camera.torch")
    private static let itemSnapshot = NSToolbarItem.Identifier("camera.snapshot")

    private let client: AmirrorCoreClient
    public let mirrorSessionId: UInt64
    private let inputQueue: DispatchQueue
    private let cameraLifecycleQueue: DispatchQueue
    public let deviceSerial: String
    public let currentDisplayId: Int
    public let isCameraMode: Bool
    public private(set) var cameraConfig: CameraLaunchConfig
    public let allocationFailed: Bool
    private let videoView: MetalVideoView
    private let statusLabel: NSTextField
    private let decoder: VideoDecoder
    private let audio: AudioOutputEngine
    private let relay = MirrorCallbackRelay()
    private var retainedRelay: Unmanaged<MirrorCallbackRelay>?
    private var nativeSize = CGSize.zero
    private var hasReceivedNativeSize = false
    private var screenOff = false
    private var pinned = false
    private var cmdHeld = false
    private var hidState = HidKeyboardState()
    private var heldMacKeys = Set<UInt16>()
    private var sessionActive = false
    private var sessionReleased = false
    public private(set) var audioWanted = false
    public var audioSourcePreset: AudioSourcePreset = .playback
    private var hasFiredFirstFrame = false
    private var manualClipboardGetPending = 0
    private var lastWatchdogOverlay: String?
    private var castDragOrigin: (UInt32, UInt32)?
    private var recordingURL: URL?
    private var activeRecordingId: UInt64 = 0
    private var pinchHelper: PinchGestureHelper
    private var threeFingerSwipeTracker: ThreeFingerSwipeTracker
    private var optionScrollSwipeTracker: OptionScrollSwipeTracker
    private var doubleTapTask: Task<Void, Never>?
    private var flexResizeWorkItem: DispatchWorkItem?
    private var flexResizeWatchdogWorkItem: DispatchWorkItem?
    private var pendingFlexResizeTarget: CGSize?
    private var flexResizeRequiresIntermediateChange = false
    private var flexResizeSawIntermediateOrChange = false
    private var pendingCameraRestart: (config: CameraLaunchConfig, configJSON: Data)?
    private var suppressNextRestartDisconnect = false
    public private(set) var isCameraRestarting = false
    public private(set) var isSessionStartInFlight = false
    private weak var recordToolbarItem: NSToolbarItem?
    private weak var muteToolbarItem: NSToolbarItem?
    private weak var screenOffToolbarItem: NSToolbarItem?
    private weak var flipCameraToolbarItem: NSToolbarItem?
    private weak var torchToolbarItem: NSToolbarItem?
    private weak var snapshotToolbarItem: NSToolbarItem?

    public private(set) var isSessionConnected = false
    public private(set) var sessionStatus = "connecting"
    public private(set) var isCastMode = false
    public private(set) var isRecording = false
    public private(set) var audioStreamUnsupported = false
    public var isFlexDisplay: Bool = false {
        didSet {
            if isFlexDisplay {
                window?.contentAspectRatio = NSSize(width: 0, height: 0)
            } else if hasReceivedNativeSize {
                window?.contentAspectRatio = nativeSize
            }
        }
    }
    public var isAudioMuted: Bool { audio.isMuted }
    public var audioVolume: Float { audio.volume }
    public var castControlsActive = false
    public var castScreenLocked = false
    public var clipboardLocallyDisabled = false
    public var onCastClipboardText: ((String) -> Void)?
    public var directHidKeyMode: Bool = true {
        didSet { videoView.directHidKeyMode = directHidKeyMode }
    }
    public var trackpadGesturesEnabled: Bool = true {
        didSet {
            videoView.trackpadGesturesEnabled = trackpadGesturesEnabled
            if !trackpadGesturesEnabled {
                cancelAllTrackpadGestures()
            }
        }
    }

    public var onClose: ((UInt64) -> Void)?
    public var onBecomeKey: ((UInt64) -> Void)?
    public var onSessionStateChanged: (() -> Void)?
    public var onStatusMessage: ((String) -> Void)?
    public var onSessionConnected: ((UInt64) -> Void)?
    public var onFirstDecodedFrame: ((UInt64) -> Void)?
    public var onBeforeUnicodePaste: ((String) -> Void)?
    public var onFilesDropped: (([URL]) -> Void)?
    public var onCastGesture: ((UInt8, UInt32, UInt32, UInt32, UInt32) -> Void)?
    public var onCameraConfigChanged: ((CameraLaunchConfig) -> Void)?
    public var onCameraRestartConfig: ((CameraLaunchConfig) -> Data?)?
    var startSessionOverrideForTesting: ((Data, @escaping @Sendable (Int32) -> Void) -> Void)?
    var onPointerDispatchForTesting: (@Sendable (UInt32, UInt32, Int32, Int32, Double, Double, Int32) -> Void)?
    var onMultiTouchDispatchForTesting: (@Sendable (UInt64, UInt32, Int32, Int32, Double, Double, Int32) -> Void)?
    var onResizeDisplayDispatchForTesting: (@Sendable (UInt16, UInt16, Int32) -> Void)?
    var onKeycodeDispatchForTesting: (@Sendable (UInt32, Int32, Int32, Int32) -> Void)?

    public nonisolated static func nextRecordingFilename(
        date: Date = Date(),
        fileExists: (String) -> Bool = { _ in false }
    ) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let base = "aMirror-Recording-\(fmt.string(from: date))"
        let primary = "\(base).mp4"
        if !fileExists(primary) {
            return primary
        }
        var suffix = 2
        while fileExists("\(base)-\(suffix).mp4") {
            suffix += 1
        }
        return "\(base)-\(suffix).mp4"
    }

    public nonisolated static func nextRecordingURL(
        in directory: URL? = nil,
        date: Date = Date(),
        fileExists: ((String) -> Bool)? = nil
    ) -> URL {
        let dir = directory
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let checker: (String) -> Bool = fileExists ?? { name in
            FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
        }
        return dir.appendingPathComponent(nextRecordingFilename(date: date, fileExists: checker))
    }

    public nonisolated static func displayRecordingLabel(from message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "recording.mp4" }
        let suffixMarkers = [" (stopped on config change)", " (stopped on write error)"]
        for marker in suffixMarkers where trimmed.hasSuffix(marker) {
            let pathPart = String(trimmed.dropLast(marker.count))
            let name = URL(fileURLWithPath: pathPart).lastPathComponent
            return "\(name.isEmpty ? pathPart : name)\(marker)"
        }
        let name = URL(fileURLWithPath: trimmed).lastPathComponent
        return name.isEmpty ? trimmed : name
    }

    public nonisolated static func nextCameraSnapshotFilename(
        date: Date = Date(),
        fileExists: (String) -> Bool = { _ in false }
    ) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let base = "aMirror-Camera-\(fmt.string(from: date))"
        let primary = "\(base).png"
        if !fileExists(primary) {
            return primary
        }
        var suffix = 2
        while fileExists("\(base)-\(suffix).png") {
            suffix += 1
        }
        return "\(base)-\(suffix).png"
    }

    public nonisolated static func nextCameraSnapshotURL(
        in directory: URL? = nil,
        date: Date = Date(),
        fileExists: ((String) -> Bool)? = nil
    ) -> URL {
        let dir = directory
            ?? FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let checker: (String) -> Bool = fileExists ?? { name in
            FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
        }
        return dir.appendingPathComponent(nextCameraSnapshotFilename(date: date, fileExists: checker))
    }

    func recordToolbarItemForTesting() -> NSToolbarItem? {
        recordToolbarItem
    }

    func torchToolbarItemForTesting() -> NSToolbarItem? {
        torchToolbarItem
    }

    func flipCameraToolbarItemForTesting() -> NSToolbarItem? {
        flipCameraToolbarItem
    }

    func snapshotToolbarItemForTesting() -> NSToolbarItem? {
        snapshotToolbarItem
    }

    func triggerFirstDecodedFrameForTesting() {
        guard !isCastMode, !hasFiredFirstFrame else { return }
        hasFiredFirstFrame = true
        onFirstDecodedFrame?(mirrorSessionId)
    }

    func resetFirstFrameForTesting() {
        hasFiredFirstFrame = false
    }

    func videoViewForTesting() -> MetalVideoView {
        videoView
    }

    public init(
        title: String,
        deviceSerial: String = "",
        displayId: Int = 0,
        client: AmirrorCoreClient,
        mirrorSessionId: UInt64? = nil,
        isCameraMode: Bool = false,
        cameraConfig: CameraLaunchConfig? = nil
    ) {
        self.client = client
        self.pinchHelper = PinchGestureHelper(client: client)
        self.threeFingerSwipeTracker = ThreeFingerSwipeTracker(client: client)
        self.optionScrollSwipeTracker = OptionScrollSwipeTracker(client: client)
        self.deviceSerial = deviceSerial
        self.currentDisplayId = displayId
        self.isCameraMode = isCameraMode
        self.cameraConfig = (cameraConfig ?? CameraLaunchConfig()).normalized
        let allocated = mirrorSessionId ?? client.allocMirrorSession()
        // Fail closed when session slots are exhausted — NEVER substitute `client.sessionId`.
        self.mirrorSessionId = allocated
        self.inputQueue = DispatchQueue(label: "amirror.input.\(allocated)")
        self.cameraLifecycleQueue = DispatchQueue(label: "amirror.camera.lifecycle.\(allocated)")
        self.allocationFailed = (allocated == 0)
        let sid = allocated

        let initialW = isCameraMode ? MirrorMetrics.cameraInitialWidth : MirrorMetrics.initialVideoWidth
        let initialH = isCameraMode ? MirrorMetrics.cameraInitialHeight : MirrorMetrics.initialVideoHeight
        let initialRect = NSRect(x: 0, y: 0, width: initialW, height: initialH)
        // faber-allow: chrome-native Aspect-locked Metal video mirror window requires AppKit NSWindow contentAspectRatio and direct HID responder
        let win = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = title
        win.titleVisibility = .hidden
        win.toolbarStyle = .unifiedCompact
        win.isReleasedWhenClosed = false
        win.contentAspectRatio = CGSize(width: initialW, height: initialH)
        win.center()

        let hostView = NSView(frame: initialRect)
        hostView.autoresizingMask = [.width, .height]
        let mv = MetalVideoView(frame: initialRect)
        mv.inputForwardingEnabled = !isCameraMode
        mv.autoresizingMask = [.width, .height]
        hostView.addSubview(mv)

        let label = NSTextField(labelWithString: "")
        label.alignment = .center
        label.textColor = .lightGray
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isHidden = true
        hostView.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: hostView.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: hostView.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: hostView.widthAnchor, constant: -AppleDesignTokens.space24),
        ])

        self.videoView = mv
        self.statusLabel = label
        self.audio = AudioOutputEngine(client: client, sessionId: sid)
        let decoderBox = WeakDecoderBox()
        self.decoder = VideoDecoder { [weak mv, weak label, client, sid, decoderBox] decoded in
            guard decoderBox.decoder?.isCurrentDecodeEpoch(decoded.decodeEpoch) ?? true else { return }
            client.notifyFrameDecoded(sessionId: sid)
            Task { @MainActor in
                guard decoderBox.decoder?.isCurrentDecodeEpoch(decoded.decodeEpoch) ?? true else { return }
                label?.isHidden = true
                mv?.present(frame: decoded)
            }
        }
        decoderBox.decoder = self.decoder
        win.contentView = hostView
        win.initialFirstResponder = mv

        super.init(window: win)
        win.delegate = self
        self.decoder.onError = { [weak self] msg in
            Task { @MainActor in
                self?.lastWatchdogOverlay = msg
                self?.showOverlay(msg)
                self?.onStatusMessage?(msg)
            }
        }
        self.decoder.onDecoded = { [weak self] in
            Task { @MainActor in
                guard let self, self.sessionActive, !self.isCastMode, !self.hasFiredFirstFrame else { return }
                self.hasFiredFirstFrame = true
                self.onFirstDecodedFrame?(self.mirrorSessionId)
            }
        }

        let bar = NSToolbar(identifier: Self.toolbarIdentifier)
        bar.delegate = self
        bar.displayMode = .iconOnly
        bar.allowsUserCustomization = false
        win.toolbar = bar

        wireVideoCallbacks()
    }

    public required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private func isSdkMode() -> Bool {
        client.sessionKeyboardMode(sessionId: mirrorSessionId) != 0
    }

    private func wireVideoCallbacks() {
        videoView.isSdkKeyboardMode = { [weak self] in
            self?.isSdkMode() ?? false
        }
        videoView.onPointerEvent = { [weak self] event in
            self?.forwardPointer(event)
        }
        videoView.onMagnifyEvent = { [weak self] event in
            self?.forwardMagnify(event)
        }
        videoView.onRotateEvent = { [weak self] event in
            self?.forwardRotate(event)
        }
        videoView.onSmartMagnifyEvent = { [weak self] event in
            self?.forwardSmartMagnify(event)
        }
        videoView.onThreeFingerTouches = { [weak self] touches in
            self?.handleThreeFingerTouches(touches)
        }
        videoView.onThreeFingerCancel = { [weak self] in
            self?.threeFingerSwipeTracker.reset()
        }
        videoView.onOptionScrollEvent = { [weak self] event in
            self?.handleOptionScroll(event)
        }
        videoView.onOptionScrollReset = { [weak self] in
            self?.optionScrollSwipeTracker.reset()
        }
        videoView.onGesturesCancelled = { [weak self] in
            self?.cancelAllTrackpadGestures()
        }
        videoView.onNavAction = { [weak self] action in
            self?.sendDisplayAction(action)
        }
        videoView.onFilesDropped = { [weak self] urls in
            self?.handleDroppedFiles(urls)
        }
        videoView.onKeyEvent = { [weak self] event, isDown in
            self?.forwardKey(event, isDown: isDown)
        }
        videoView.onFlagsChangedEvent = { [weak self] event in
            self?.handleFlagsChanged(event)
        }
        videoView.onTextCommit = { [weak self] text in
            guard let self else { return }
            if self.isCastMode {
                if self.castControlsActive && !self.castScreenLocked {
                    self.onCastClipboardText?(text)
                } else {
                    self.onStatusMessage?(self.castScreenLocked
                        ? "Phone is locked. Unlock your Android device to resume remote controls."
                        : "Helper controls are off. Enable remote controls in the aMirror Android app before sharing.")
                }
            } else {
                self.injectText(text)
            }
        }
        videoView.onFocusLost = { [weak self] in
            self?.releaseAllHeldKeys()
        }
    }

    public func startMirrorSession(
        configJSON: Data,
        audioEnabled: Bool,
        useSerialCameraQueue: Bool = false,
        onStartComplete: (@MainActor () -> Void)? = nil
    ) {
        guard !sessionReleased, !allocationFailed, mirrorSessionId != 0 else {
            showOverlay("No free mirror session slot")
            onStatusMessage?("Cannot mirror: all session slots are busy")
            onStartComplete?()
            return
        }
        audioWanted = audioEnabled
        audioStreamUnsupported = false
        hasFiredFirstFrame = false
        isCastMode = false
        isSessionStartInFlight = true
        setSessionConnected(false, status: "connecting")
        updateCameraToolbarItems()
        showOverlay(isCameraMode ? "Connecting camera…" : "Connecting…")
        relay.configure(
            onVideo: { [weak self] gen, meta, data in
                guard let self else { return }
                Task { @MainActor in
                    guard self.relay.isValid(generation: gen) else { return }
                    self.submitEncodedPacket(meta: meta, data: data)
                }
            },
            onStatus: { [weak self] gen, event, code, message in
                guard let self else { return }
                Task { @MainActor in
                    let isRecFinal = (event == AmirrorCoreClient.StatusEvent.recordingSaved.rawValue
                        || event == AmirrorCoreClient.StatusEvent.recordingPartial.rawValue
                        || event == AmirrorCoreClient.StatusEvent.recordingCorrupt.rawValue)
                    let validGen = self.relay.isValid(generation: gen)
                    guard validGen || (isRecFinal && !self.relay.isInvalidated()) else { return }
                    self.handleSessionStatus(
                        event: event,
                        code: code,
                        message: message,
                        isSupersededGeneration: !validGen
                    )
                }
            }
        )
        if retainedRelay == nil {
            retainedRelay = Unmanaged.passRetained(relay)
        }
        let rawRelay = retainedRelay?.toOpaque()
        _ = client.setVideoCallback(sessionId: mirrorSessionId, Self.cVideoCallback, userData: rawRelay)
        _ = client.setStatusCallback(sessionId: mirrorSessionId, Self.cStatusCallback, userData: rawRelay)
        sessionActive = true

        let finish: @Sendable (Int32) -> Void = { [weak self] rc in
            Task { @MainActor in
                guard let self else { return }
                self.isSessionStartInFlight = false
                if rc != 0 && self.sessionActive {
                    self.setSessionConnected(false, status: "disconnected")
                    self.showOverlay("Connection failed (err \(rc))")
                    self.onStatusMessage?("Mirror start failed (err \(rc))")
                }
                onStartComplete?()
                if self.isCameraMode {
                    guard !self.sessionReleased else {
                        self.pendingCameraRestart = nil
                        self.isCameraRestarting = false
                        return
                    }
                    if let next = self.pendingCameraRestart {
                        self.pendingCameraRestart = nil
                        self.restartCameraSession(config: next.config, configJSON: next.configJSON)
                    } else {
                        self.updateCameraToolbarItems()
                    }
                }
            }
        }
        if let testOverride = startSessionOverrideForTesting {
            testOverride(configJSON, finish)
            return
        }
        let core = client
        let sid = mirrorSessionId
        let targetQueue = (useSerialCameraQueue || isCameraMode)
            ? cameraLifecycleQueue
            : DispatchQueue.global(qos: .userInitiated)
        targetQueue.async {
            let rc = core.startSession(sessionId: sid, configJSON: configJSON)
            finish(rc)
        }
    }

    /// Waits (bounded) for async `windowWillClose` teardowns before app exit.
    public nonisolated static func waitForPendingTeardowns(timeout: DispatchTimeInterval = .seconds(5)) {
        _ = pendingTeardownGroup.wait(timeout: .now() + timeout)
    }

    public func stopAndDrain(waitForTeardown: Bool = false) {
        flexResizeWorkItem?.cancel()
        flexResizeWorkItem = nil
        cancelFlexResizeWatchdog()
        pendingCameraRestart = nil
        isCameraRestarting = false
        isSessionStartInFlight = false
        releaseAllHeldKeys()
        var drainedRecordingURL: URL?
        var drainedRecordingStopRc: Int32?
        if isRecording {
            relay.resetLastRecordingFinalization()
            drainedRecordingURL = recordingURL
            drainedRecordingStopRc = stopRecording()
        }
        let drainedFinalization = relay.takeLastRecordingFinalization()
        let core = client
        let sid = mirrorSessionId
        let shouldStop = sessionActive || retainedRelay != nil
        let rel = retainedRelay
        retainedRelay = nil
        sessionActive = false
        setSessionConnected(false)
        hasFiredFirstFrame = false
        manualClipboardGetPending = 0
        let shouldRelease = !sessionReleased && sid != 0 && sid != core.sessionId
        if shouldRelease {
            sessionReleased = true
        }
        // Invalidate queued main-actor callback tasks immediately without blocking @MainActor.
        relay.clearAndInvalidate()
        if let url = drainedRecordingURL {
            if let final = drainedFinalization, let kind = AmirrorCoreClient.StatusEvent(rawValue: final.event) {
                switch kind {
                case .recordingSaved: onStatusMessage?("Saved recording: \(Self.displayRecordingLabel(from: final.message))")
                case .recordingPartial: onStatusMessage?("Saved partial recording: \(Self.displayRecordingLabel(from: final.message))")
                case .recordingCorrupt: onStatusMessage?(final.message.isEmpty ? "Recording ended without saved video" : "Recording error: \(final.message)")
                default: onStatusMessage?("Recording ended without saved video")
                }
            } else if let rc = drainedRecordingStopRc, rc == 0, FileManager.default.fileExists(atPath: url.path) {
                onStatusMessage?("Recording stopped: \(url.lastPathComponent)")
            } else {
                onStatusMessage?("Recording ended without saved video")
            }
        }
        audio.stop()
        videoView.flushTextureCache()
        decoder.reset()

        guard shouldStop || shouldRelease else { return }
        let rawRelAddr = rel.map { UInt(bitPattern: $0.toOpaque()) } ?? 0
        let inQ = inputQueue
        let teardownWork: @Sendable () -> Void = {
            // Drain serialized inputQueue first so any final key-up / text precedes session stop.
            inQ.sync {}
            if shouldStop {
                _ = core.stopSession(sessionId: sid)
                // Unregister drains all in-flight Rust callbacks; NEVER release retainedRelay
                // unless both unregister calls return OK (0) off-callback.
                let vRc = core.setVideoCallback(sessionId: sid, nil, userData: nil)
                let sRc = core.setStatusCallback(sessionId: sid, nil, userData: nil)
                if vRc != 0 || sRc != 0 {
                    DispatchQueue.global(qos: .utility).async {
                        let vRetry = vRc == 0 ? 0 : core.setVideoCallback(sessionId: sid, nil, userData: nil)
                        let sRetry = sRc == 0 ? 0 : core.setStatusCallback(sessionId: sid, nil, userData: nil)
                        if vRetry == 0 && sRetry == 0 && rawRelAddr != 0,
                           let ptr = UnsafeMutableRawPointer(bitPattern: rawRelAddr) {
                            Unmanaged<MirrorCallbackRelay>.fromOpaque(ptr).release()
                        }
                    }
                } else if rawRelAddr != 0, let ptr = UnsafeMutableRawPointer(bitPattern: rawRelAddr) {
                    Unmanaged<MirrorCallbackRelay>.fromOpaque(ptr).release()
                }
            }
            if shouldRelease {
                _ = core.releaseMirrorSession(sid)
            }
        }
        let group = DispatchGroup()
        Self.pendingTeardownGroup.enter()
        group.enter()
        DispatchQueue.global(qos: waitForTeardown ? .userInitiated : .utility).async {
            teardownWork()
            group.leave()
            Self.pendingTeardownGroup.leave()
        }
        if waitForTeardown { _ = group.wait(timeout: .now() + .seconds(5)) }
    }

    private func handleSessionStatus(
        event: UInt32,
        code: Int32,
        message: String,
        isSupersededGeneration: Bool = false
    ) {
        guard let kind = AmirrorCoreClient.StatusEvent(rawValue: event) else { return }
        switch kind {
        case .connecting:
            suppressNextRestartDisconnect = false
            setSessionConnected(false, status: "connecting")
            showOverlay(isCameraMode ? "Connecting camera…" : "Connecting…")
        case .connected:
            suppressNextRestartDisconnect = false
            setSessionConnected(true, status: "connected")
            hasFiredFirstFrame = false
            onSessionConnected?(mirrorSessionId)
            showOverlay(
                isCameraMode
                    ? "Waiting for camera video…"
                    : "Waiting for video… Wake the phone screen if it is asleep."
            )
            if audioWanted {
                do {
                    try audio.start()
                } catch {
                    onStatusMessage?("Audio unavailable: \(error.localizedDescription)")
                }
            }
        case .clipboard:
            guard !isCameraMode else { break }
            let decision = Self.shouldForwardClipboardEvent(
                clipboardLocallyDisabled: clipboardLocallyDisabled,
                manualGetPending: manualClipboardGetPending,
                message: message
            )
            if decision.consumedManualGet { manualClipboardGetPending = max(0, manualClipboardGetPending - 1) }
            if decision.forward {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(message, forType: .string)
            }
        case .noData:
            lastWatchdogOverlay = isCameraMode
                ? "No camera video data received"
                : "No video data received — wake the phone screen and retry."
            showOverlay(lastWatchdogOverlay ?? "No video data received")
        case .undecodable:
            lastWatchdogOverlay = "Video stream undecodable"
            showOverlay("Video stream undecodable")
        case .reconnecting:
            audioStreamUnsupported = false
            setSessionConnected(false, status: "reconnecting")
            lastWatchdogOverlay = nil
            showOverlay("Reconnecting in \(code)s…")
        case .disconnected:
            if suppressNextRestartDisconnect {
                suppressNextRestartDisconnect = false
                break
            }
            cancelFlexResizeWatchdog()
            setSessionConnected(false, status: "disconnected")
            setRecording(false)
            recordingURL = nil
            activeRecordingId = 0
            audio.stop()
            releaseAllHeldKeys()
            showOverlay(lastWatchdogOverlay ?? "Disconnected")
        case .teardownError:
            onStatusMessage?(message.isEmpty ? "Session error" : message)
        case .audioUnsupported:
            let msg = message.isEmpty ? "Audio unsupported" : message
            if !msg.lowercased().contains("opus decode") {
                audioStreamUnsupported = true
            }
            Self.inputLogger.error("audioUnsupported (sid=\(self.mirrorSessionId), code=\(code)): \(msg, privacy: .public)")
            onStatusMessage?(msg)
        case .recordingSaved:
            let recStatus = try? client.recordingStatus(sessionId: mirrorSessionId)
            if Self.shouldClearRecordingOnFinalization(
                isSupersededGeneration: isSupersededGeneration,
                activeRecordingId: activeRecordingId,
                status: recStatus
            ) {
                setRecording(false)
                recordingURL = nil
                activeRecordingId = 0
            }
            onStatusMessage?("Saved recording: \(Self.displayRecordingLabel(from: message))")
        case .recordingPartial:
            let recStatus = try? client.recordingStatus(sessionId: mirrorSessionId)
            if Self.shouldClearRecordingOnFinalization(
                isSupersededGeneration: isSupersededGeneration,
                activeRecordingId: activeRecordingId,
                status: recStatus
            ) {
                setRecording(false)
                recordingURL = nil
                activeRecordingId = 0
            }
            onStatusMessage?("Saved partial recording: \(Self.displayRecordingLabel(from: message))")
        case .recordingCorrupt:
            let recStatus = try? client.recordingStatus(sessionId: mirrorSessionId)
            if Self.shouldClearRecordingOnFinalization(
                isSupersededGeneration: isSupersededGeneration,
                activeRecordingId: activeRecordingId,
                status: recStatus
            ) {
                setRecording(false)
                recordingURL = nil
                activeRecordingId = 0
            }
            onStatusMessage?("Recording error: \(message)")
        }
    }

    private func setRecording(_ recording: Bool) {
        let changed = (isRecording != recording)
        isRecording = recording
        updateRecordToolbarItem()
        if changed {
            onSessionStateChanged?()
        }
    }

    private func updateRecordToolbarItem() {
        guard let item = recordToolbarItem else { return }
        let startLabel = SpinaStrings.tr(isCameraMode ? "mirror_record_camera" : "mirror_record_screen")
        let title = isRecording ? SpinaStrings.tr("mirror_stop_recording") : startLabel
        item.label = SpinaStrings.tr(isRecording ? "mirror_stop" : "mirror_record")
        if isRecording {
            let symbol = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: title)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
            symbol?.isTemplate = false
            symbol?.accessibilityDescription = title
            item.image = symbol
        } else {
            let symbol = NSImage(systemSymbolName: "record.circle", accessibilityDescription: title)
            symbol?.isTemplate = true
            item.image = symbol
        }
        if isCastMode {
            item.toolTip = SpinaStrings.tr("mirror_record_cast_unavailable")
        } else if !isSessionConnected && !isRecording {
            item.toolTip = SpinaStrings.tr(isCameraMode ? "mirror_record_connect_camera" : "mirror_record_connect_mirror")
        } else {
            item.toolTip = title
        }
        item.isEnabled = isRecording || (isSessionConnected && !isCastMode && mirrorSessionId != 0)
    }

    private func updateCameraToolbarItems() {
        let busy = isCameraRestarting || isSessionStartInFlight
        if let flip = flipCameraToolbarItem {
            let nextLabel = SpinaStrings.tr(cameraConfig.facing.toggled == .front ? "mirror_camera_front" : "mirror_camera_back")
            flip.label = SpinaStrings.tr("mirror_flip")
            flip.image = NSImage(systemSymbolName: "camera.rotate", accessibilityDescription: SpinaStrings.tr("mirror_flip_camera"))
            flip.toolTip = busy ? SpinaStrings.tr("mirror_camera_switching") : "\(SpinaStrings.tr("mirror_flip_camera")) (\(nextLabel))"
            flip.isEnabled = isCameraMode && !busy && mirrorSessionId != 0
        }
        if let torch = torchToolbarItem {
            let supported = cameraConfig.facing.supportsTorch
            let on = supported && cameraConfig.torch
            let symbolName = on ? "flashlight.on.fill" : "flashlight.off.fill"
            let desc = supported
                ? SpinaStrings.tr(on ? "mirror_turn_torch_off" : "mirror_turn_torch_on")
                : SpinaStrings.tr("mirror_torch_back_only")
            torch.label = SpinaStrings.tr("mirror_torch")
            torch.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: desc)
            torch.toolTip = busy ? SpinaStrings.tr("mirror_torch_updating") : desc
            torch.isEnabled = isCameraMode && !busy && supported && mirrorSessionId != 0
        }
        if let snap = snapshotToolbarItem {
            snap.label = SpinaStrings.tr("mirror_snapshot")
            snap.image = NSImage(systemSymbolName: "camera", accessibilityDescription: SpinaStrings.tr("mirror_save_snapshot"))
            snap.toolTip = isSessionConnected ? "\(SpinaStrings.tr("mirror_save_snapshot")) (⇧⌘S)" : SpinaStrings.tr("mirror_snapshot_connect_camera")
            snap.isEnabled = isCameraMode && isSessionConnected && mirrorSessionId != 0
        }
    }

    public func captureSnapshotPNG() -> Data? {
        videoView.captureSnapshotPNG()
    }

    @discardableResult
    public func saveSnapshot(to destinationURL: URL? = nil) -> Bool {
        guard let pngData = captureSnapshotPNG() else {
            onStatusMessage?("No camera frame available yet")
            return false
        }
        let targetURL = destinationURL ?? Self.nextCameraSnapshotURL()
        do {
            try pngData.write(to: targetURL)
            onStatusMessage?("Saved \(targetURL.lastPathComponent)")
            return true
        } catch {
            onStatusMessage?("Snapshot save failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    public func copySnapshotToClipboard(pasteboard: NSPasteboard = .general) -> Bool {
        guard let pngData = captureSnapshotPNG() else {
            onStatusMessage?("No camera frame available yet")
            return false
        }
        if AppState.writeScreenshotToPasteboard(pngData, pasteboard: pasteboard) {
            onStatusMessage?("Copied camera snapshot to clipboard")
            return true
        }
        onStatusMessage?("Snapshot copy failed: could not write clipboard")
        return false
    }

    public func flipCamera() {
        guard isCameraMode else { return }
        let updated = CameraLaunchConfig(
            facing: cameraConfig.facing.toggled,
            size: cameraConfig.size,
            fps: cameraConfig.fps,
            torch: false,
            zoom: cameraConfig.zoom
        )
        requestCameraRestart(updated)
    }

    public func toggleCameraTorch() {
        guard isCameraMode, cameraConfig.facing.supportsTorch else { return }
        var updated = cameraConfig
        updated.torch.toggle()
        requestCameraRestart(updated)
    }

    private func requestCameraRestart(_ updated: CameraLaunchConfig) {
        let normalized = updated.normalized
        cameraConfig = normalized
        updateCameraToolbarItems()
        onCameraConfigChanged?(normalized)
        if let cfgJSON = onCameraRestartConfig?(normalized) {
            restartCameraSession(config: normalized, configJSON: cfgJSON)
        }
    }

    public func restartCameraSession(config: CameraLaunchConfig, configJSON: Data) {
        guard isCameraMode else { return }
        let normalized = config.normalized
        cameraConfig = normalized
        if isCameraRestarting || isSessionStartInFlight {
            // Coalesce rapid Flip/Torch requests during initial startup or restart so
            // amirror_session_start never overlaps and always converges on the latest config.
            pendingCameraRestart = (normalized, configJSON)
            updateCameraToolbarItems()
            return
        }
        isCameraRestarting = true
        updateCameraToolbarItems()
        if isRecording {
            _ = stopRecording()
        }
        let baseTitle = window?.title.components(separatedBy: " — Camera").first ?? deviceSerial
        window?.title = "\(baseTitle) — Camera (\(cameraConfig.facing.displayLabel))"
        videoView.clearPresentation()
        decoder.reset()
        suppressNextRestartDisconnect = true
        startMirrorSession(
            configJSON: configJSON,
            audioEnabled: false,
            useSerialCameraQueue: true,
            onStartComplete: { [weak self] in
                self?.isCameraRestarting = false
            }
        )
    }

    private func updateScreenOffToolbarItem() {
        guard let item = screenOffToolbarItem else { return }
        let symbolName = screenOff ? "moon.fill" : "moon"
        let desc = SpinaStrings.tr(screenOff ? "mirror_turn_phone_screen_on" : "mirror_turn_phone_screen_off")
        item.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: desc)
        item.toolTip = desc
    }

    private func updateMuteToolbarItem() {
        guard let item = muteToolbarItem else { return }
        let muted = audio.isMuted
        let symbolName = muted ? "speaker.slash.fill" : "speaker.wave.2"
        let desc = SpinaStrings.tr(muted ? "mirror_unmute_audio" : "mirror_mute_audio")
        item.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: desc)
        item.label = SpinaStrings.tr(muted ? "mirror_unmute" : "mirror_mute")
        item.toolTip = desc
        item.isEnabled = !isCastMode
    }

    @discardableResult
    public func toggleAudioMute() -> Bool {
        let muted = audio.toggleMute()
        updateMuteToolbarItem()
        return muted
    }

    public func setAudioVolume(_ volume: Float) {
        audio.setVolume(volume)
        if volume > MirrorMetrics.audioMinGain && audio.isMuted {
            audio.setMuted(false)
            updateMuteToolbarItem()
        }
    }

    @discardableResult
    public func startRecording(to destinationURL: URL? = nil) -> Bool {
        guard !isRecording else { return false }
        guard !isCastMode else {
            onStatusMessage?("Screen recording is unavailable in Helper Cast mode")
            return false
        }
        guard isSessionConnected, mirrorSessionId != 0 else {
            onStatusMessage?("Connect a mirror session before recording")
            return false
        }
        let targetURL = destinationURL ?? Self.nextRecordingURL()
        let rc = client.startRecording(sessionId: mirrorSessionId, path: targetURL.path)
        if rc == 0 {
            recordingURL = targetURL
            if let st = try? client.recordingStatus(sessionId: mirrorSessionId), st.found, st.recordingId > 0 {
                activeRecordingId = st.recordingId
            } else {
                activeRecordingId = 0
            }
            setRecording(true)
            onStatusMessage?("Recording to \(targetURL.lastPathComponent)…")
            return true
        }
        onStatusMessage?("Could not start recording (err \(rc))")
        return false
    }

    nonisolated static func shouldClearRecordingOnFinalization(
        isSupersededGeneration: Bool,
        activeRecordingId: UInt64,
        status: AmirrorCoreClient.RecordingStatusResult?
    ) -> Bool {
        if isSupersededGeneration { return false }
        guard let status, status.ok, status.found else { return true }
        if status.active { return false }
        if activeRecordingId > 0, status.lastFinalizedId < activeRecordingId {
            return false
        }
        return true
    }

    func decoderForTesting() -> VideoDecoder {
        decoder
    }

    func currentRelayGenerationForTesting() -> UInt64 {
        relay.currentGeneration()
    }

    func replayRelayStatusForTesting(generation: UInt64, event: UInt32, code: Int32 = 0, message: String = "") {
        relay.replayStatus(generation: generation, event: event, code: code, message: message)
    }

    func recordFinalizationBeforeStopForTesting(event: UInt32, message: String) {
        relay.handleStatus(event: event, code: 0, message: message)
    }

    var onStopRecordingForTesting: (() -> Void)?

    @discardableResult
    public func stopRecording() -> Int32 {
        guard isRecording || recordingURL != nil else { return 0 }
        onStopRecordingForTesting?()
        let rc = client.stopRecording(sessionId: mirrorSessionId)
        setRecording(false)
        recordingURL = nil
        activeRecordingId = 0
        if rc != 0 {
            onStatusMessage?("Recording stop failed (err \(rc))")
        }
        return rc
    }

    @discardableResult
    public func toggleRecording() -> Bool {
        if isRecording {
            return stopRecording() == 0
        }
        return startRecording()
    }

    func handleDroppedFiles(_ urls: [URL]) {
        guard !isCameraMode else { return }
        guard !isCastMode else {
            onStatusMessage?("Drag-and-drop is unavailable in Helper Cast mode")
            return
        }
        guard isSessionConnected, mirrorSessionId != 0 else {
            onStatusMessage?("Connect a mirror session before dropping files")
            return
        }
        onFilesDropped?(urls)
    }

    func handleSessionStatusForTesting(
        event: UInt32,
        code: Int32 = 0,
        message: String = "",
        isSupersededGeneration: Bool = false
    ) {
        handleSessionStatus(
            event: event,
            code: code,
            message: message,
            isSupersededGeneration: isSupersededGeneration
        )
    }

    func setRecordingForTesting(_ recording: Bool, url: URL? = nil) {
        recordingURL = url
        setRecording(recording)
    }

    public nonisolated static func shouldForwardClipboardEvent(
        clipboardLocallyDisabled: Bool,
        manualGetPending: Int,
        message: String
    ) -> (forward: Bool, consumedManualGet: Bool) {
        if manualGetPending > 0 {
            return (forward: !message.isEmpty, consumedManualGet: true)
        }
        return (forward: !clipboardLocallyDisabled && !message.isEmpty, consumedManualGet: false)
    }

    @discardableResult
    public func requestClipboardGet(copyKey: UInt8 = 0) -> Int32 {
        guard !isCameraMode else { return -3 }
        let rc = client.getClipboard(sessionId: mirrorSessionId, copyKey: copyKey)
        if rc == 0 { manualClipboardGetPending += 1 }
        return rc
    }

    private func showOverlay(_ text: String) {
        statusLabel.stringValue = text
        statusLabel.isHidden = text.isEmpty
    }

    private func setSessionConnected(_ connected: Bool, status: String? = nil) {
        let next = status ?? (connected ? "connected" : "disconnected")
        guard isSessionConnected != connected || sessionStatus != next else { return }
        isSessionConnected = connected; sessionStatus = next
        updateRecordToolbarItem(); updateCameraToolbarItems(); onSessionStateChanged?()
    }

    func setSessionConnectedForTesting(_ connected: Bool) {
        setSessionConnected(connected)
    }

    public func enterCastMode(title: String) {
        isCastMode = true
        setSessionConnected(true)
        updateRecordToolbarItem()
        updateMuteToolbarItem()
        window?.title = title
        showOverlay("Waiting for Helper video…")
    }

    public func exitCastMode() {
        isCastMode = false
        castControlsActive = false; castScreenLocked = false
        castDragOrigin = nil
        relay.clearAndInvalidate()
        if mirrorSessionId != 0 {
            _ = client.setVideoCallback(sessionId: mirrorSessionId, nil, userData: nil)
        }
        setSessionConnected(false)
        updateRecordToolbarItem()
        updateMuteToolbarItem()
        videoView.clearPresentation()
        decoder.reset()
    }

    /// Registers the binary `amirror_media.h` video callback (copies borrowed C bytes into `Data` per frame).
    /// Control gating never upgrades `false -> true` from a replayed JPEG; `updateCastStatus` is authoritative.
    public func attachCastVideoRelay() {
        guard !sessionReleased, mirrorSessionId != 0 else { return }
        relay.configure(
            onVideo: { [weak self] gen, meta, data in
                guard let self else { return }
                Task { @MainActor in
                    guard self.relay.isValid(generation: gen), self.isCastMode else { return }
                    if meta.isJpeg {
                        if !meta.castControlAllowed { self.castControlsActive = false }
                        self.presentCastJpeg(data)
                    } else {
                        self.castControlsActive = false
                        self.submitEncodedPacket(meta: meta, data: data)
                    }
                }
            },
            onStatus: { _, _, _, _ in }
        )
        if retainedRelay == nil {
            retainedRelay = Unmanaged.passRetained(relay)
        }
        let rawRelay = retainedRelay?.toOpaque()
        _ = client.setVideoCallback(sessionId: mirrorSessionId, Self.cVideoCallback, userData: rawRelay)
    }

    public func presentCastJpeg(_ data: Data) {
        guard let sz = videoView.presentJpeg(data) else { return }
        statusLabel.isHidden = true
        if !hasReceivedNativeSize
            || abs(sz.width - nativeSize.width) > 1
            || abs(sz.height - nativeSize.height) > 1 {
            updateNativeSize(sz)
        }
    }

    public func updateCastStatus(controlsActive: Bool, screenLocked: Bool, blockedReason: String) {
        castControlsActive = controlsActive
        castScreenLocked = screenLocked
        if !blockedReason.isEmpty && !controlsActive {
            onStatusMessage?("Helper view-only: \(blockedReason)")
        }
    }

    public func showStatusOverlay(_ text: String) {
        showOverlay(text)
    }

    private var effectiveNativeSize: CGSize {
        if hasReceivedNativeSize {
            return nativeSize
        }
        return isCameraMode
            ? CGSize(width: MirrorMetrics.cameraInitialWidth, height: MirrorMetrics.cameraInitialHeight)
            : CGSize(width: MirrorMetrics.initialVideoWidth, height: MirrorMetrics.initialVideoHeight)
    }

    public func submitEncodedPacket(meta: VideoPacketMeta, data: Data) {
        if meta.width > 1, meta.height > 1 {
            if let target = pendingFlexResizeTarget {
                let matchesTarget = abs(Double(meta.width) - Double(target.width)) <= 1
                    && abs(Double(meta.height) - Double(target.height)) <= 1
                if !matchesTarget {
                    flexResizeSawIntermediateOrChange = true
                } else if !flexResizeRequiresIntermediateChange || flexResizeSawIntermediateOrChange {
                    cancelFlexResizeWatchdog()
                }
            }
            let incoming = CGSize(width: meta.width, height: meta.height)
            if !hasReceivedNativeSize
                || abs(incoming.width - nativeSize.width) > 1
                || abs(incoming.height - nativeSize.height) > 1 {
                updateNativeSize(incoming)
            }
        }
        decoder.submitAnnexB(meta: meta, data: data)
    }

    func pendingFlexResizeTargetForTesting() -> CGSize? {
        pendingFlexResizeTarget
    }

    private func cancelFlexResizeWatchdog() {
        flexResizeWatchdogWorkItem?.cancel()
        flexResizeWatchdogWorkItem = nil
        pendingFlexResizeTarget = nil
        flexResizeRequiresIntermediateChange = false
        flexResizeSawIntermediateOrChange = false
    }

    private func armFlexResizeWatchdog(targetWidth: UInt16, targetHeight: UInt16) {
        flexResizeWatchdogWorkItem?.cancel()
        pendingFlexResizeTarget = CGSize(width: Int(targetWidth), height: Int(targetHeight))
        flexResizeRequiresIntermediateChange = hasReceivedNativeSize
            && abs(Double(targetWidth) - Double(nativeSize.width)) <= 1
            && abs(Double(targetHeight) - Double(nativeSize.height)) <= 1
        flexResizeSawIntermediateOrChange = false
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.pendingFlexResizeTarget != nil, self.isFlexDisplay, self.isSessionConnected else {
                    return
                }
                self.cancelFlexResizeWatchdog()
                Self.inputLogger.warning("flex resize stalled waiting for updated SessionMeta")
                self.onStatusMessage?("Virtual display resize did not report new dimensions — reopen the flex display if needed.")
            }
        }
        flexResizeWatchdogWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + MirrorMetrics.flexResizeWatchdogSeconds, execute: item)
    }

    public func updateNativeSize(_ newSize: CGSize) {
        guard newSize.width > 1, newSize.height > 1 else { return }
        hasReceivedNativeSize = true
        nativeSize = newSize
        guard let window else { return }
        if !isFlexDisplay {
            window.contentAspectRatio = newSize
        }
        let visible = (window.screen ?? NSScreen.main)?.visibleFrame ?? window.frame
        let chrome = CGSize(
            width: max(0, window.frame.width - videoView.bounds.width),
            height: max(0, window.frame.height - videoView.bounds.height)
        )
        let constrained = MirrorWindowZoom.constrainFrameSize(
            window.frame.size,
            nativePixels: newSize,
            chrome: chrome,
            visible: visible,
            minimumContentWidth: MirrorMetrics.defaultToolbarMinWidth,
            client: client
        )
        var frame = window.frame
        frame.origin.y = frame.maxY - constrained.height
        frame.size = constrained
        if frame.maxX > visible.maxX { frame.origin.x = visible.maxX - frame.width }
        if frame.minX < visible.minX { frame.origin.x = visible.minX }
        if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - frame.height }
        if frame.minY < visible.minY { frame.origin.y = visible.minY }
        window.setFrame(frame, display: true, animate: false)
    }

    public func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let visible = (sender.screen ?? NSScreen.main)?.visibleFrame ?? sender.frame
        let chrome = CGSize(
            width: max(0, sender.frame.width - videoView.bounds.width),
            height: max(0, sender.frame.height - videoView.bounds.height)
        )
        if isFlexDisplay {
            let minW = MirrorMetrics.defaultToolbarMinWidth + chrome.width
            let minH = MirrorMetrics.minimumShortSide + chrome.height
            return NSSize(
                width: min(visible.width, max(minW, frameSize.width)),
                height: min(visible.height, max(minH, frameSize.height))
            )
        }
        return MirrorWindowZoom.constrainFrameSize(
            frameSize,
            nativePixels: effectiveNativeSize,
            chrome: chrome,
            visible: visible,
            minimumContentWidth: MirrorMetrics.defaultToolbarMinWidth,
            client: client
        )
    }

    public func windowDidResize(_ notification: Notification) {
        guard isFlexDisplay, !isCastMode, isSessionConnected, mirrorSessionId != 0, let window else {
            return
        }
        let contentSize = videoView.bounds.size
        let scale = window.backingScaleFactor
        flexResizeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.isFlexDisplay, !self.isCastMode, self.isSessionConnected else { return }
                self.sendFlexResizeDisplay(contentSize: contentSize, backingScale: scale)
            }
        }
        flexResizeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + MirrorMetrics.flexResizeDebounceSeconds, execute: item)
    }

    func sendFlexResizeDisplay(contentSize: CGSize, backingScale: CGFloat) {
        guard !isCameraMode, let dims = PinchGestureHelper.normalizeFlexDisplaySize(
            width: contentSize.width,
            height: contentSize.height,
            backingScale: backingScale,
            client: client
        ) else { return }
        // Ignore no-op resizes matching current native dimensions ONLY when no resize is in flight,
        // so reversing 800x640 -> 1000x640 -> 800x640 while 1000x640 is pending still dispatches.
        if pendingFlexResizeTarget == nil,
           hasReceivedNativeSize,
           abs(Double(dims.width) - Double(nativeSize.width)) <= 1,
           abs(Double(dims.height) - Double(nativeSize.height)) <= 1 {
            return
        }
        armFlexResizeWatchdog(targetWidth: dims.width, targetHeight: dims.height)
        let core = client
        let sid = mirrorSessionId
        let testHook = onResizeDisplayDispatchForTesting
        inputQueue.async {
            var ev = amirror_input_event_t(
                session_id: sid,
                kind: AMIRROR_INPUT_DISPLAY_ACTION.rawValue,
                action: MirrorMetrics.flexResizeActionCode,
                arg0: Int32(dims.width),
                arg1: Int32(dims.height),
                x: 0,
                y: 0,
                data: nil,
                len: 0
            )
            let rc = core.sendInput(sessionId: sid, &ev)
            testHook?(dims.width, dims.height, rc)
            if rc != 0 {
                Self.inputLogger.error("sendInput resizeDisplay(\(dims.width)x\(dims.height)) failed (sid=\(sid), rc=\(rc))")
            }
        }
    }

    public func applyZoom(_ action: MirrorWindowZoom.Action) {
        guard let window, let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let chrome = CGSize(
            width: window.frame.width - videoView.bounds.width,
            height: window.frame.height - videoView.bounds.height
        )
        guard let plan = MirrorWindowZoom.plan(
            nativePixels: effectiveNativeSize,
            backingScale: window.backingScaleFactor,
            chrome: chrome,
            frame: window.frame,
            visible: visible,
            currentContent: videoView.bounds.size,
            action: action,
            minimumContentWidth: MirrorMetrics.defaultToolbarMinWidth,
            client: client
        ) else { return }
        window.setFrame(plan.frame, display: true, animate: false)
    }

    public func togglePin() {
        pinned.toggle()
        window?.level = pinned ? .floating : .normal
    }

    @discardableResult
    public func setScreenPower(on: Bool) -> Int32 {
        guard !isCameraMode else { return -3 }
        let rc = client.setScreenPower(sessionId: mirrorSessionId, on: on)
        if rc == 0 {
            screenOff = !on
            updateScreenOffToolbarItem()
        }
        return rc
    }

    public func sendAndroidKeycodeClick(_ keycode: Int32) {
        guard !isCameraMode else { return }
        if isCastMode {
            onStatusMessage?("Hardware keys are unavailable in Helper Cast mode")
            return
        }
        sendKeycode(action: 2, keycode: keycode, metaState: 0)
    }

    public func toggleScreenOff() {
        guard !isCameraMode else { return }
        _ = setScreenPower(on: screenOff)
    }

    public override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
        window?.makeFirstResponder(videoView)
    }

    public func injectText(_ text: String) {
        guard !isCameraMode, !text.isEmpty else { return }
        if !text.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) || text.utf8.count > 300 {
            onBeforeUnicodePaste?(text)
        }
        let core = client
        let sid = mirrorSessionId
        // Serialize text commit and key dispatch onto per-window inputQueue (strict text/Return order).
        inputQueue.async { [weak self] in
            let data = Data(text.utf8)
            let rc = data.withUnsafeBytes { raw -> Int32 in
                var ev = amirror_input_event_t(
                    session_id: sid,
                    kind: AMIRROR_INPUT_TEXT_COMMIT.rawValue,
                    action: 0,
                    arg0: 0,
                    arg1: 0,
                    x: 0,
                    y: 0,
                    data: raw.bindMemory(to: UInt8.self).baseAddress,
                    len: raw.count
                )
                return core.sendInput(sessionId: sid, &ev)
            }
            if rc != 0 {
                Task { @MainActor in
                    self?.onStatusMessage?("Text commit failed (err \(rc))")
                }
            }
        }
    }

    public func sendDisplayAction(_ action: UInt32) {
        guard !isCameraMode else { return }
        if isCastMode {
            guard castControlsActive && !castScreenLocked else {
                onStatusMessage?(castScreenLocked
                    ? "Phone is locked. Unlock your Android device to resume remote controls."
                    : "Helper controls are off. Enable remote controls in the aMirror Android app before sharing.")
                return
            }
            let castAction: UInt8? = switch action {
            case 0: 3 // Back
            case 1: 4 // Home
            case 2: 5 // Overview
            default: nil
            }
            if let castAction { onCastGesture?(castAction, 0, 0, 0, 0) }
            return
        }
        let core = client
        let sid = mirrorSessionId
        let errLock = lastInputErrorUptime
        inputQueue.async { [weak self] in
            var ev = amirror_input_event_t(
                session_id: sid,
                kind: AMIRROR_INPUT_DISPLAY_ACTION.rawValue,
                action: action,
                arg0: 0,
                arg1: 0,
                x: 0,
                y: 0,
                data: nil,
                len: 0
            )
            let rc = core.sendInput(sessionId: sid, &ev)
            if Self.shouldSurfaceInputError(op: "displayAction(\(action))", sessionId: sid, rc: rc, throttle: true, lock: errLock) {
                Task { @MainActor in
                    self?.onStatusMessage?("Navigation input failed (err \(rc))")
                }
            }
        }
    }

    public func releaseAllHeldKeys() {
        cancelAllTrackpadGestures()
        let mode = client.sessionKeyboardMode(sessionId: mirrorSessionId)
        if mode == 0 {
            hidState.clear()
            sendUhidReport(hidState.toReportBytes())
        } else if mode == 1 {
            for macCode in heldMacKeys {
                if let akey = KeyMap.androidKeyCode(forMacKeyCode: macCode) {
                    sendKeycode(action: 1, keycode: akey, metaState: 0)
                }
            }
        }
        // Always clear local held state even when sessionKeyboardMode returns ERR_NOT_FOUND.
        hidState.clear()
        heldMacKeys.removeAll()
        cmdHeld = false
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        guard !isCameraMode else { return }
        cmdHeld = event.modifierFlags.contains(.command)
        if !event.modifierFlags.contains(.option) {
            optionScrollSwipeTracker.reset()
        }
        let useUhid = client.sessionKeyboardMode(sessionId: mirrorSessionId) == 0
        if event.keyCode == KeyMap.capsLockMacKeyCode {
            if useUhid {
                var down = hidState
                down.press(KeyMap.capsLockHidUsage)
                sendUhidSynthPair(down: down.toReportBytes(), up: hidState.toReportBytes())
            } else {
                sendKeycodeSynthClick(keycode: KeyMap.capsLockAndroidKeyCode, metaState: 0)
            }
            return
        }
        if useUhid {
            hidState.modifiers = KeyMap.hidModifierMask(from: event.modifierFlags, mapCommandToControl: true)
            sendUhidReport(hidState.toReportBytes())
        }
    }

    private func forwardKey(_ event: NSEvent, isDown: Bool) {
        guard !isCameraMode else { return }
        let useUhid = client.sessionKeyboardMode(sessionId: mirrorSessionId) == 0
        let mods = event.modifierFlags
        let cmdIsDown = mods.contains(.command) || cmdHeld

        if useUhid {
            let nextMods = KeyMap.hidModifierMask(from: mods, mapCommandToControl: true)
            let modsChanged = (hidState.modifiers != nextMods)
            hidState.modifiers = nextMods
            if let usage = KeyMap.hidUsage(forMacKeyCode: event.keyCode) {
                if isDown {
                    if cmdIsDown {
                        var down = hidState
                        down.press(usage)
                        var up = down
                        up.release(usage)
                        hidState = up
                        sendUhidSynthPair(down: down.toReportBytes(), up: up.toReportBytes())
                    } else {
                        heldMacKeys.insert(event.keyCode)
                        hidState.press(usage)
                        sendUhidReport(hidState.toReportBytes())
                    }
                } else {
                    heldMacKeys.remove(event.keyCode)
                    hidState.release(usage)
                    sendUhidReport(hidState.toReportBytes())
                }
            } else if modsChanged {
                sendUhidReport(hidState.toReportBytes())
            }
            return
        }

        guard let akey = KeyMap.androidKeyCode(forMacKeyCode: event.keyCode) else { return }
        let meta = KeyMap.androidMetaState(from: mods, mapCommandToControl: true)
        if isDown {
            if cmdIsDown {
                sendKeycodeSynthClick(keycode: akey, metaState: meta)
            } else {
                heldMacKeys.insert(event.keyCode)
                sendKeycode(action: 0, keycode: akey, metaState: meta)
            }
        } else {
            // Avoid duplicate SDK ACTION_UP for keys not tracked as held down.
            guard heldMacKeys.remove(event.keyCode) != nil else { return }
            sendKeycode(action: 1, keycode: akey, metaState: meta)
        }
    }

    private func sendUhidSynthPair(down: [UInt8], up: [UInt8]) {
        guard down.count == up.count, !down.isEmpty else { return }
        let paired = down + up
        let core = client
        let sid = mirrorSessionId
        inputQueue.async {
            paired.withUnsafeBufferPointer { ptr in
                var ev = amirror_input_event_t(
                    session_id: sid,
                    kind: AMIRROR_INPUT_UHID.rawValue,
                    action: 1,
                    arg0: 1,
                    arg1: 0,
                    x: 0,
                    y: 0,
                    data: ptr.baseAddress,
                    len: ptr.count
                )
                let rc = core.sendInput(sessionId: sid, &ev)
                if rc != 0 {
                    Self.inputLogger.error("sendInput uhidPair failed (sid=\(sid), rc=\(rc))")
                }
            }
        }
    }

    private func sendKeycodeSynthClick(keycode: Int32, metaState: Int32) {
        sendKeycode(action: 2, keycode: keycode, metaState: metaState)
    }

    private func sendUhidReport(_ bytes: [UInt8]) {
        let core = client
        let sid = mirrorSessionId
        inputQueue.async {
            bytes.withUnsafeBufferPointer { ptr in
                var ev = amirror_input_event_t(
                    session_id: sid,
                    kind: AMIRROR_INPUT_UHID.rawValue,
                    action: 0,
                    arg0: 1,
                    arg1: 0,
                    x: 0,
                    y: 0,
                    data: ptr.baseAddress,
                    len: ptr.count
                )
                let rc = core.sendInput(sessionId: sid, &ev)
                if rc != 0 {
                    Self.inputLogger.error("sendInput uhid failed (sid=\(sid), rc=\(rc))")
                }
            }
        }
    }

    private nonisolated static func shouldSurfaceInputError(
        op: String,
        sessionId: UInt64,
        rc: Int32,
        throttle: Bool,
        lock: OSAllocatedUnfairLock<TimeInterval>
    ) -> Bool {
        guard rc != 0 else { return false }
        inputLogger.error("sendInput \(op, privacy: .public) failed (sid=\(sessionId), rc=\(rc))")
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock { last in
            if throttle && last > 0 && now - last < 1.0 { return false }
            last = now
            return true
        }
    }

    private func forwardPointer(_ event: NSEvent) {
        guard !isCameraMode else { return }
        let pt = videoView.convert(event.locationInWindow, from: nil)
        let w = max(1, videoView.bounds.width)
        let h = max(1, videoView.bounds.height)
        let nx = Double(max(0, min(1, pt.x / w)))
        let ny = Double(max(0, min(1, 1 - (pt.y / h))))
        if isCastMode {
            guard castControlsActive && !castScreenLocked else { return }
            let cx = UInt32((nx * 10_000.0).rounded())
            let cy = UInt32((ny * 10_000.0).rounded())
            switch event.type {
            case .leftMouseDown:
                castDragOrigin = (cx, cy)
            case .leftMouseUp:
                let start = castDragOrigin ?? (cx, cy)
                castDragOrigin = nil
                let isDrag = abs(Int(cx) - Int(start.0)) > 80 || abs(Int(cy) - Int(start.1)) > 80
                onCastGesture?(isDrag ? 2 : 1, start.0, start.1, cx, cy)
            default:
                break
            }
            return
        }
        let eff = effectiveNativeSize
        let eventType = event.type
        // Only read scrollingDeltaX/Y for .scrollWheel; AppKit raises NSInternalInconsistencyException otherwise.
        let scrollDeltas: (dx: Double, dy: Double)? = if eventType == .scrollWheel {
            (Double(event.scrollingDeltaX), Double(event.scrollingDeltaY))
        } else {
            nil
        }
        let core = client
        let sid = mirrorSessionId
        let errLock = lastInputErrorUptime
        let testHook = onPointerDispatchForTesting
        // Serialize pointer events behind inputQueue to preserve ordering with keys and text.
        inputQueue.async { [weak self] in
            let iw = max(1, Int32(eff.width))
            let ih = max(1, Int32(eff.height))
            if let scrollDeltas {
                let px = min(iw - 1, max(0, Int32((nx * Double(iw)).rounded())))
                let py = min(ih - 1, max(0, Int32((ny * Double(ih)).rounded())))
                var coords = [UInt8]()
                coords.reserveCapacity(8)
                withUnsafeBytes(of: px.littleEndian) { coords.append(contentsOf: $0) }
                withUnsafeBytes(of: py.littleEndian) { coords.append(contentsOf: $0) }
                let rc = coords.withUnsafeBufferPointer { ptr -> Int32 in
                    var ev = amirror_input_event_t(
                        session_id: sid,
                        kind: AMIRROR_INPUT_SCROLL.rawValue,
                        action: 0,
                        arg0: iw,
                        arg1: ih,
                        x: scrollDeltas.dx,
                        y: scrollDeltas.dy,
                        data: ptr.baseAddress,
                        len: ptr.count
                    )
                    return core.sendInput(sessionId: sid, &ev)
                }
                testHook?(AMIRROR_INPUT_SCROLL.rawValue, 0, iw, ih, scrollDeltas.dx, scrollDeltas.dy, rc)
                if Self.shouldSurfaceInputError(op: "scroll", sessionId: sid, rc: rc, throttle: true, lock: errLock) {
                    Task { @MainActor in
                        self?.onStatusMessage?("Pointer input failed (err \(rc))")
                    }
                }
                return
            }
            let action: UInt32
            switch eventType {
            case .leftMouseDown: action = 0
            case .leftMouseUp: action = 1
            case .leftMouseDragged: action = 2
            default: return
            }
            var ev = amirror_input_event_t(
                session_id: sid,
                kind: AMIRROR_INPUT_TOUCH.rawValue,
                action: action,
                arg0: iw,
                arg1: ih,
                x: nx,
                y: ny,
                data: nil,
                len: 0
            )
            let rc = core.sendInput(sessionId: sid, &ev)
            testHook?(AMIRROR_INPUT_TOUCH.rawValue, action, iw, ih, nx, ny, rc)
            if Self.shouldSurfaceInputError(
                op: "touch(\(action))",
                sessionId: sid,
                rc: rc,
                throttle: action == 2,
                lock: errLock
            ) {
                Task { @MainActor in
                    self?.onStatusMessage?("Pointer input failed (err \(rc))")
                }
            }
        }
    }

    func cancelAllTrackpadGestures() {
        doubleTapTask?.cancel()
        doubleTapTask = nil
        threeFingerSwipeTracker.reset()
        optionScrollSwipeTracker.reset()
        let pinchUps = pinchHelper.end()
        if !pinchUps.isEmpty {
            dispatchPinchPoints(pinchUps)
        }
    }

    private func normalizedVideoPoint(for event: NSEvent) -> (x: Double, y: Double) {
        let pt = videoView.convert(event.locationInWindow, from: nil)
        let w = max(1, videoView.bounds.width)
        let h = max(1, videoView.bounds.height)
        return TrackpadGestureHelper.clampNormalizedPoint(
            x: Double(pt.x / w),
            y: Double(1 - (pt.y / h))
        )
    }

    func forwardMagnify(_ event: NSEvent) {
        guard trackpadGesturesEnabled, !isCastMode, isSessionConnected, mirrorSessionId != 0 else {
            cancelAllTrackpadGestures()
            return
        }
        let (nx, ny) = normalizedVideoPoint(for: event)
        let eff = effectiveNativeSize
        let dispW = Double(max(1, eff.width))
        let dispH = Double(max(1, eff.height))
        let points: [PinchGestureHelper.PointerPoint]
        switch event.phase {
        case .began:
            points = pinchHelper.begin(
                anchorX: nx,
                anchorY: ny,
                source: .magnify,
                displayWidth: dispW,
                displayHeight: dispH
            )
        case .changed:
            if !pinchHelper.isActive {
                points = pinchHelper.begin(
                    anchorX: nx,
                    anchorY: ny,
                    source: .magnify,
                    displayWidth: dispW,
                    displayHeight: dispH
                ) + pinchHelper.change(magnification: Double(event.magnification))
            } else {
                points = pinchHelper.change(magnification: Double(event.magnification))
            }
        case .ended, .cancelled:
            points = pinchHelper.end(source: .magnify)
        default:
            return
        }
        if !points.isEmpty {
            dispatchPinchPoints(points)
        }
    }

    func forwardRotate(_ event: NSEvent) {
        guard trackpadGesturesEnabled, !isCastMode, isSessionConnected, mirrorSessionId != 0 else {
            cancelAllTrackpadGestures()
            return
        }
        let (nx, ny) = normalizedVideoPoint(for: event)
        let eff = effectiveNativeSize
        let dispW = Double(max(1, eff.width))
        let dispH = Double(max(1, eff.height))
        let points: [PinchGestureHelper.PointerPoint]
        switch event.phase {
        case .began:
            points = pinchHelper.begin(
                anchorX: nx,
                anchorY: ny,
                source: .rotate,
                displayWidth: dispW,
                displayHeight: dispH
            )
        case .changed:
            points = pinchHelper.rotate(
                degrees: Double(event.rotation),
                anchorX: nx,
                anchorY: ny,
                displayWidth: dispW,
                displayHeight: dispH
            )
        case .ended, .cancelled:
            points = pinchHelper.end(source: .rotate)
        default:
            return
        }
        if !points.isEmpty {
            dispatchPinchPoints(points)
        }
    }

    func forwardSmartMagnify(_ event: NSEvent) {
        guard trackpadGesturesEnabled, !isCastMode, isSessionConnected, mirrorSessionId != 0 else {
            return
        }
        dispatchDoubleTap(at: normalizedVideoPoint(for: event))
    }

    func handleThreeFingerTouches(_ touches: [(id: AnyHashable, x: Double, y: Double)]) {
        guard trackpadGesturesEnabled, !isCastMode, isSessionConnected, mirrorSessionId != 0 else {
            threeFingerSwipeTracker.reset()
            return
        }
        if let action = threeFingerSwipeTracker.update(touches: touches) {
            sendDisplayAction(action)
        }
    }

    func handleOptionScroll(_ event: NSEvent) {
        guard trackpadGesturesEnabled, !isCastMode, isSessionConnected, mirrorSessionId != 0 else {
            optionScrollSwipeTracker.reset()
            return
        }
        let action = optionScrollSwipeTracker.consume(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
            isMomentum: !event.momentumPhase.isEmpty,
            isBegan: event.phase == .began,
            isEndedOrCancelled: event.phase == .ended || event.phase == .cancelled
        )
        if let action {
            sendDisplayAction(action)
        }
    }

    func dispatchDoubleTap(at normalized: (x: Double, y: Double)) {
        guard trackpadGesturesEnabled, !isCastMode, isSessionConnected, mirrorSessionId != 0 else {
            return
        }
        let clamped = TrackpadGestureHelper.clampNormalizedPoint(x: normalized.x, y: normalized.y)
        doubleTapTask?.cancel()
        dispatchSingleTap(at: clamped)
        doubleTapTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: TrackpadGestureHelper.doubleTapDelayNanoseconds)
            guard !Task.isCancelled,
                  let self,
                  self.trackpadGesturesEnabled,
                  !self.isCastMode,
                  self.isSessionConnected,
                  self.mirrorSessionId != 0 else {
                return
            }
            self.doubleTapTask = nil
            self.dispatchSingleTap(at: clamped)
        }
    }

    private func dispatchSingleTap(at clamped: (x: Double, y: Double)) {
        let eff = effectiveNativeSize
        let core = client
        let sid = mirrorSessionId
        let pointerHook = onPointerDispatchForTesting
        let multiTouchHook = onMultiTouchDispatchForTesting
        let pointerId = MirrorMetrics.pinchPointerIdFirst
        inputQueue.async {
            let iw = max(1, Int32(eff.width))
            let ih = max(1, Int32(eff.height))
            var pidBytes = [UInt8]()
            pidBytes.reserveCapacity(8)
            withUnsafeBytes(of: pointerId.littleEndian) { pidBytes.append(contentsOf: $0) }
            for action: UInt32 in [0, 1] {
                let rc = pidBytes.withUnsafeBufferPointer { ptr -> Int32 in
                    var ev = amirror_input_event_t(
                        session_id: sid,
                        kind: AMIRROR_INPUT_TOUCH.rawValue,
                        action: action,
                        arg0: iw,
                        arg1: ih,
                        x: clamped.x,
                        y: clamped.y,
                        data: ptr.baseAddress,
                        len: ptr.count
                    )
                    return core.sendInput(sessionId: sid, &ev)
                }
                pointerHook?(AMIRROR_INPUT_TOUCH.rawValue, action, iw, ih, clamped.x, clamped.y, rc)
                multiTouchHook?(pointerId, action, iw, ih, clamped.x, clamped.y, rc)
                if rc != 0 {
                    Self.inputLogger.error("sendInput doubleTap(action=\(action)) failed (sid=\(sid), rc=\(rc))")
                }
            }
        }
    }

    func dispatchPinchPoints(_ points: [PinchGestureHelper.PointerPoint]) {
        let eff = effectiveNativeSize
        let core = client
        let sid = mirrorSessionId
        let testHook = onMultiTouchDispatchForTesting
        inputQueue.async {
            let iw = max(1, Int32(eff.width))
            let ih = max(1, Int32(eff.height))
            for pt in points {
                var pidBytes = [UInt8]()
                pidBytes.reserveCapacity(8)
                withUnsafeBytes(of: pt.pointerId.littleEndian) { pidBytes.append(contentsOf: $0) }
                let rc = pidBytes.withUnsafeBufferPointer { ptr -> Int32 in
                    var ev = amirror_input_event_t(
                        session_id: sid,
                        kind: AMIRROR_INPUT_TOUCH.rawValue,
                        action: pt.action,
                        arg0: iw,
                        arg1: ih,
                        x: pt.x,
                        y: pt.y,
                        data: ptr.baseAddress,
                        len: ptr.count
                    )
                    return core.sendInput(sessionId: sid, &ev)
                }
                testHook?(pt.pointerId, pt.action, iw, ih, pt.x, pt.y, rc)
                if rc != 0 {
                    Self.inputLogger.error("sendInput pinch(pid=\(pt.pointerId), action=\(pt.action)) failed (sid=\(sid), rc=\(rc))")
                }
            }
        }
    }

    private func sendKeycode(action: UInt32, keycode: Int32, metaState: Int32) {
        let core = client
        let sid = mirrorSessionId
        let testHook = onKeycodeDispatchForTesting
        inputQueue.async {
            var ev = amirror_input_event_t(
                session_id: sid,
                kind: AMIRROR_INPUT_KEYCODE.rawValue,
                action: action,
                arg0: keycode,
                arg1: metaState,
                x: 0,
                y: 0,
                data: nil,
                len: 0
            )
            let rc = core.sendInput(sessionId: sid, &ev)
            testHook?(action, keycode, metaState, rc)
            if rc != 0 {
                Self.inputLogger.error("sendInput keycode(\(keycode), action=\(action)) failed (sid=\(sid), rc=\(rc))")
            }
        }
    }

    @objc private func toolbarBack() { sendDisplayAction(0) }
    @objc private func toolbarHome() { sendDisplayAction(1) }
    @objc private func toolbarRecents() { sendDisplayAction(2) }
    @objc private func toolbarRecord() { toggleRecording() }
    @objc private func toolbarMute() { toggleAudioMute() }
    @objc private func toolbarScreenOff() { toggleScreenOff() }
    @objc private func toolbarZoomFit() { applyZoom(.fit) }
    @objc private func toolbarPin() { togglePin() }
    @objc private func toolbarFlipCamera() { flipCamera() }
    @objc private func toolbarTorch() { toggleCameraTorch() }
    @objc private func toolbarSnapshot() { _ = saveSnapshot() }

    public func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if item.itemIdentifier == Self.itemRecord {
            return isRecording || (isSessionConnected && !isCastMode && mirrorSessionId != 0)
        }
        if item.itemIdentifier == Self.itemMute {
            return !isCastMode && !isCameraMode
        }
        let busy = isCameraRestarting || isSessionStartInFlight
        if item.itemIdentifier == Self.itemFlipCamera {
            return isCameraMode && !busy && mirrorSessionId != 0
        }
        if item.itemIdentifier == Self.itemTorch {
            return isCameraMode && !busy && cameraConfig.facing.supportsTorch && mirrorSessionId != 0
        }
        if item.itemIdentifier == Self.itemSnapshot {
            return isCameraMode && isSessionConnected && mirrorSessionId != 0
        }
        return true
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        if isCameraMode {
            return [.flexibleSpace, Self.itemFlipCamera, Self.itemTorch, Self.itemRecord, Self.itemSnapshot, Self.itemPin]
        }
        return [.flexibleSpace, Self.itemBack, Self.itemHome, Self.itemRecents, Self.itemRecord, Self.itemMute, Self.itemScreenOff, Self.itemZoom, Self.itemPin]
    }

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.itemFlipCamera:
            item.action = #selector(toolbarFlipCamera)
            item.target = self
            item.isBordered = true
            flipCameraToolbarItem = item
            updateCameraToolbarItems()
            return item
        case Self.itemTorch:
            item.action = #selector(toolbarTorch)
            item.target = self
            item.isBordered = true
            torchToolbarItem = item
            updateCameraToolbarItems()
            return item
        case Self.itemSnapshot:
            item.action = #selector(toolbarSnapshot)
            item.target = self
            item.isBordered = true
            snapshotToolbarItem = item
            updateCameraToolbarItems()
            return item
        case Self.itemBack:
            let lbl = SpinaStrings.tr("mirror_back")
            item.label = lbl
            item.image = NSImage(systemSymbolName: "chevron.backward", accessibilityDescription: lbl)
            item.action = #selector(toolbarBack)
        case Self.itemHome:
            let lbl = SpinaStrings.tr("mirror_home")
            item.label = lbl
            item.image = NSImage(systemSymbolName: "circle", accessibilityDescription: lbl)
            item.action = #selector(toolbarHome)
        case Self.itemRecents:
            let lbl = SpinaStrings.tr("mirror_recents")
            item.label = lbl
            item.image = NSImage(systemSymbolName: "square", accessibilityDescription: lbl)
            item.action = #selector(toolbarRecents)
        case Self.itemRecord:
            item.action = #selector(toolbarRecord)
            item.target = self
            item.isBordered = true
            recordToolbarItem = item
            updateRecordToolbarItem()
            return item
        case Self.itemMute:
            item.action = #selector(toolbarMute)
            item.target = self
            item.isBordered = true
            muteToolbarItem = item
            updateMuteToolbarItem()
            return item
        case Self.itemScreenOff:
            item.label = SpinaStrings.tr("mirror_screen_off")
            item.image = NSImage(systemSymbolName: "moon", accessibilityDescription: SpinaStrings.tr("mirror_toggle_phone_screen"))
            item.action = #selector(toolbarScreenOff)
            screenOffToolbarItem = item
        case Self.itemZoom:
            item.label = SpinaStrings.tr("mirror_fit")
            item.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: SpinaStrings.tr("mirror_fit_window"))
            item.action = #selector(toolbarZoomFit)
        case Self.itemPin:
            item.label = SpinaStrings.tr("mirror_pin")
            item.image = NSImage(systemSymbolName: "pin", accessibilityDescription: SpinaStrings.tr("mirror_always_on_top"))
            item.action = #selector(toolbarPin)
        default:
            return nil
        }
        item.target = self
        item.isBordered = true
        item.toolTip = item.label
        return item
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        if let window, window.firstResponder !== videoView {
            window.makeFirstResponder(videoView)
        }
        onBecomeKey?(mirrorSessionId)
    }

    public func windowDidResignKey(_ notification: Notification) {
        releaseAllHeldKeys()
    }

    public func windowWillClose(_ notification: Notification) {
        stopAndDrain()
        onClose?(mirrorSessionId)
    }

    private nonisolated static let cVideoCallback: amirror_video_callback_t = { pktPtr, userData in
        guard let pktPtr, let userData else { return }
        let pkt = pktPtr.pointee
        let copy: Data
        if let base = pkt.data, pkt.len > 0 {
            copy = Data(bytes: base, count: pkt.len)
        } else {
            copy = Data()
        }
        let meta = VideoPacketMeta(
            sessionId: pkt.session_id,
            ptsUs: pkt.pts_us,
            frameSeq: pkt.frame_seq,
            width: Int(pkt.width),
            height: Int(pkt.height),
            cropLeft: Int(pkt.crop_left),
            cropTop: Int(pkt.crop_top),
            cropRight: Int(pkt.crop_right),
            cropBottom: Int(pkt.crop_bottom),
            codec: pkt.codec,
            flags: pkt.flags,
            colorSpace: VideoColorSpaceTag(rawMatrix: pkt.color_matrix, rawRange: pkt.color_range)
        )
        let relay = Unmanaged<MirrorCallbackRelay>.fromOpaque(userData).takeUnretainedValue()
        relay.handleVideo(meta: meta, data: copy)
    }

    private nonisolated static let cStatusCallback: amirror_status_callback_t = {
        _, eventKind, code, msgPtr, msgLen, userData in
        guard let userData else { return }
        let message: String
        if let msgPtr, msgLen > 0 {
            message = String(decoding: UnsafeBufferPointer(start: msgPtr, count: msgLen), as: UTF8.self)
        } else {
            message = ""
        }
        let relay = Unmanaged<MirrorCallbackRelay>.fromOpaque(userData).takeUnretainedValue()
        relay.handleStatus(event: eventKind, code: code, message: message)
    }
}

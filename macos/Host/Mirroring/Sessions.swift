import Accessibility
import AppKit
import CryptoKit
import Observation
import OSLog

private struct Recording {
    let destination: URL
    let temporary: URL

    init(_ url: URL) {
        destination = url
        temporary = url.deletingLastPathComponent().appendingPathComponent(".adb-mirror-\(UUID().uuidString).mp4")
    }

    func finish() throws {
        // A finalized MP4 contains its top-level movie metadata box. Skip the media payload.
        let input = try FileHandle(forReadingFrom: temporary)
        defer { try? input.close() }
        let length = try input.seekToEnd()
        var offset: UInt64 = 0
        var hasMedia = false
        var hasMetadata = false
        while offset < length {
            try input.seek(toOffset: offset)
            guard let box = try input.read(upToCount: 8), box.count == 8 else { break }
            var size = box.prefix(4).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            var headerSize: UInt64 = 8
            if size == 1 {
                headerSize = 16
                guard let extended = try input.read(upToCount: 8), extended.count == 8 else { break }
                size = extended.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            }
            if size == 0 { size = length - offset }
            guard size >= headerSize, size <= length - offset else { break }
            if size > headerSize {
                switch String(decoding: box.suffix(4), as: UTF8.self) {
                case "mdat": hasMedia = true
                case "moov": hasMetadata = true
                default: break
                }
            }
            if hasMedia && hasMetadata {
                guard rename(temporary.path, destination.path) == 0 else {
                    throw CaptureError(text: "Couldn’t save the recording. The completed temporary file is at \(temporary.path).")
                }
                return
            }
            offset += size
        }
        if length == 0 { try? FileManager.default.removeItem(at: temporary) }
        throw CaptureError(text: length == 0 ? "No video was received. Unlock the selected display and try recording again." :
            "The recording was interrupted before Android video could be finalized. Partial data is at \(temporary.path).")
    }
}

struct RecordingSaveFailure {
    let destination: URL
    let temporary: URL
    let reason: String

    var recoveryFile: URL? {
        FileManager.default.fileExists(atPath: temporary.path) ? temporary : nil
    }
}

struct MirrorIssue: Identifiable {
    let id = UUID()
    let device: MirrorDevice
    let message: String
    let recoveryFile: URL?
}

struct ClipboardNotice: Identifiable, Equatable {
    let id = UUID()
    let deviceName: String
    let message: String
}

@MainActor @Observable
final class MirrorSessions {
    private static let recordingLog = Logger(subsystem: "local.adbmirror.mac", category: "Recording")
    private(set) var active: Set<String> = []
    private(set) var recording: Set<String> = []
    private(set) var waitingDevices: [MirrorDevice] = []
    var reconnecting: Set<String> { Set(waitingDevices.map(\.id)) }
    private(set) var issues: [MirrorIssue] = []
    private(set) var clipboardNotice: ClipboardNotice?
    @ObservationIgnored private var clipboardNoticeTask: Task<Void, Never>?

    func report(_ message: String, for device: MirrorDevice, recoveryFile: URL? = nil) {
        // Keep recovery files available even if a subsequent connection error arrives.
        issues.removeAll { $0.device.id == device.id && $0.recoveryFile == nil }
        issues.append(MirrorIssue(device: device, message: message, recoveryFile: recoveryFile))
        AccessibilityNotification.Announcement("\(device.name): \(message)").post()
    }

    func notifyClipboard(_ message: String, for device: MirrorDevice) {
        clipboardNoticeTask?.cancel()
        let notice = ClipboardNotice(deviceName: device.name, message: message)
        clipboardNotice = notice
        AccessibilityNotification.Announcement("\(device.name): \(message)").post()
        if let window = windows[device.id], window.isVisible {
            window.presentFeedback(message)
        }
        clipboardNoticeTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard !Task.isCancelled, self?.clipboardNotice?.id == notice.id else { return }
            self?.clipboardNotice = nil
        }
    }

    func dismissClipboardNotice() {
        clipboardNoticeTask?.cancel()
        clipboardNoticeTask = nil
        clipboardNotice = nil
    }

    func dismissIssue(_ id: UUID) {
        issues.removeAll { $0.id == id }
    }
    @ObservationIgnored var viewerProcessesChanged: (() -> Void)?
    @ObservationIgnored var onProfileConfigured: ((MirrorDevice) -> Void)?
    @ObservationIgnored var onScreenshotRequested: ((MirrorDevice, Int) -> Void)?
    @ObservationIgnored var onClipboardRequested: ((MirrorDevice, ViewerController.ClipboardAction) -> Void)?
    @ObservationIgnored private var processes: [String: Process] = [:] {
        didSet { viewerProcessesChanged?() }
    }
    @ObservationIgnored private var activeViewerSerials: [String: String] = [:]

    var activeTransportSerials: Set<String> {
        Set(activeViewerSerials.values)
    }

    var pinnedTransportSerials: Set<String> {
        Set(recording.compactMap { activeViewerSerials[$0] }).union(adbHandoffs.values.map(\.device.serial))
    }

    var hasViewerProcess: Bool { processes.values.contains { $0.isRunning } }
    var hasRecordingActivity: Bool {
        !recording.isEmpty || displayChecks.values.contains { $0.recording } ||
            adbHandoffs.values.contains { $0.movie != nil } ||
            transitions.values.contains {
                if case .reopen(_, .some) = $0 { return true }
                return false
            }
    }
    @ObservationIgnored private var windows: [String: MirrorWindow] = [:]
    @ObservationIgnored private var knownDevices: [String: MirrorDevice] = [:]
    private(set) var focusedMirrorID: String?
    private(set) var menuEpoch = 0
    @ObservationIgnored private var menuFocusObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var transports: [String: HostedADBTransport] = [:]
    private var helperStops: [String: () -> Void] = [:]
    private var adbHandoffs: [String: ADBHandoff] = [:]
    @ObservationIgnored private var helperPairings: [String: HelperPairing] = [:]
    @ObservationIgnored private var devicesByID: [String: MirrorDevice]?
    @ObservationIgnored private var files: [String: Recording] = [:]
    @ObservationIgnored private var transitions: [String: Transition] = [:]
    @ObservationIgnored private var recovery: [String: Recovery] = [:]
    @ObservationIgnored private var started: [String: ContinuousClock.Instant] = [:]

    @ObservationIgnored private var displayChecks: [String: (recording: Bool, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var showingDisplay: [String: Int] = [:]

    private enum Transition { case close(discarding: Recording? = nil), reopen(MirrorDevice, URL?), follow(MirrorDevice, Int) }
    private struct ADBHandoff {
        let device: MirrorDevice
        let movie: URL?
        let timeout: Task<Void, Never>
        var file: Recording?
    }
    private struct HelperPairing {
        let token = UUID()
        let cancel: () -> Void
    }
    private struct Recovery {
        var deadline = ContinuousClock.now.advanced(by: .seconds(600))
        var earliest = ContinuousClock.now.advanced(by: .seconds(1))
        var attempts = 0
    }

    private let executablePath: String?
    private let awakeDisplay: @Sendable (MirrorDevice) async -> Int?
    private let handoffTimeout: Duration
    init(scrcpy: String? = MirrorTools.hostedScrcpyPath,
         handoffTimeout: Duration = .seconds(15),
         awakeDisplay: @escaping @Sendable (MirrorDevice) async -> Int? = MirrorSessions.readAwakeDisplay) {
        executablePath = scrcpy
        self.handoffTimeout = handoffTimeout
        self.awakeDisplay = awakeDisplay
    }

    func showOrStart(_ device: MirrorDevice) {
        let id = device.id
        if device.online, windows[id] == nil, case .close(nil) = transitions[id] {
            transitions[id] = .reopen(device, nil)
        } else if active.contains(id) || windows[id] != nil {
            focus(id)
        } else {
            start(device)
        }
    }

    func start(_ device: MirrorDevice) {
        guard device.online, !active.contains(device.id), processes[device.id] == nil else { return }
        cancelRecovery(device.id)
        launch(device, movie: nil)
    }

    private func launch(_ device: MirrorDevice, movie: URL?) {
        let requested = MirrorProfile.read(device.id).display
        if requested >= 0 {
            launch(device, movie: movie, display: requested)
            return
        }
        active.insert(device.id)
        displayChecks.removeValue(forKey: device.id)?.task.cancel()
        displayChecks[device.id] = (movie != nil, Task { @MainActor in
            let display = await awakeDisplay(device) ?? 0
            guard !Task.isCancelled else { return }
            displayChecks.removeValue(forKey: device.id)
            launch(device, movie: movie, display: display)
        })
    }

    nonisolated static func readAwakeDisplay(_ device: MirrorDevice) async -> Int? {
        let controls = AndroidControls(adbPath: DeviceDiscovery.adbPath, serial: device.serial,
                                       serverPort: device.port, display: 0)
        return try? await controls.activeBuiltInDisplay()
    }

    func screenshotDisplay(_ device: MirrorDevice) async -> Int {
        if let visible = showingDisplay[device.id] { return visible }
        let display = MirrorProfile.read(device.id).display
        if display >= 0 { return display }
        return await awakeDisplay(device) ?? 0
    }

    private func launch(_ device: MirrorDevice, movie: URL?, display: Int) {
        let model = (device.frameModel + " " + device.name).lowercased()
        guard model.contains("razr") || model.contains("xt2655") else {
            launchViewer(device, movie: movie, display: display, geometry: nil)
            return
        }
        active.insert(device.id)
        displayChecks.removeValue(forKey: device.id)?.task.cancel()
        displayChecks[device.id] = (movie != nil, Task { @MainActor in
            let controls = AndroidControls(adbPath: DeviceDiscovery.adbPath, serial: device.serial,
                                           serverPort: device.port, display: display)
            let geometry = try? await controls.foldMirrorGeometry()
            guard !Task.isCancelled else { return }
            displayChecks.removeValue(forKey: device.id)
            launchViewer(device, movie: movie, display: display, geometry: geometry)
        })
    }

    private func launchViewer(_ device: MirrorDevice, movie: URL?, display: Int, geometry: FoldMirrorGeometry?) {
        let id = device.id
        let replacingHelper = adbHandoffs[id] != nil
        // Injected executables used by the session smoke test have no frame bridge.
        guard let executable = executablePath else {
            launchFailed("The bundled scrcpy executable is missing. Reinstall amirror and try again.", for: device)
            return
        }
        let hosted = executable == MirrorTools.hostedScrcpyPath
        guard !replacingHelper || hosted else {
            launchFailed("scrcpy cannot send video to the mirror window.", for: device)
            return
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        let title = device.isEmulator ? "\(device.name) · \(device.serial)" : device.name
        var profile = MirrorProfile.read(device.id)
        profile.display = display
        let file = movie.map(Recording.init)
        child.arguments = ["--serial", device.serial, "--window-title", title] + profile.arguments
            + (file.map { ["--record", $0.temporary.path, "--record-format=mp4"] } ?? [])
        var env = MirrorTools.environment
        env["SDL_MAC_BACKGROUND_APP"] = "1"
        env["ADB_SERVER_SOCKET"] = "tcp:127.0.0.1:\(device.port)"
        env["ANDROID_ADB_SERVER_PORT"] = String(device.port)
        env["ADB_MIRROR_SERIAL"] = device.serial
        env["ADB_MIRROR_DISPLAY_ID"] = String(display)
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = Self.terminationHandler(owner: self, device: device)
        do {
            let transport = try hosted ? HostedADBTransport() : nil
            if let transport {
                env["AMIRROR_HOST_VIEWER"] = "1"
                env.removeValue(forKey: "DYLD_INSERT_LIBRARIES")
                transport.attach(to: child)
            }
            child.environment = env
            try child.run()
            if replacingHelper { adbHandoffs[id]?.file = file }
            else { showingDisplay[id] = display }
            processes[id] = child
            activeViewerSerials[id] = device.serial
            started[id] = .now
            active.insert(id)
            if !replacingHelper, let file { files[id] = file; recording.insert(id) }
            if let transport {
                transports[id] = transport
                let (window, created) = mirrorWindow(for: device)
                let installADB = { [weak self, weak window, weak transport] in
                    guard let window, let transport else { return }
                    window.clearBackend(transition: .connecting(onCancel: { [weak self] in self?.stop(id) }))
                    let feedback = ViewerFeedback(window: window)
                    let input = HostedADBInput(window: window, target: MirrorInputTarget(environment: env),
                                               feedback: feedback, send: transport.send,
                                               windowAction: { [weak window] in window?.resizeVideo($0) })
                    let controls = AndroidControls(adbPath: DeviceDiscovery.adbPath, serial: device.serial,
                                                   serverPort: device.port, display: display)
                    var foldScale: ViewerController.FoldScale?
                    var preferredWidth: CGFloat?
                    if let geometry {
                        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
                        let key = "mirror.scale." + hash
                        foldScale = ViewerController.FoldScale(key: key, panelInches: geometry.current.inches)
                        if let screen = window.screen ?? NSScreen.main {
                            let usable = screen.visibleFrame.insetBy(dx: MirrorMetrics.foldedScreenMargin,
                                                                    dy: MirrorMetrics.foldedScreenMargin).size
                            let stored = UserDefaults.standard.object(forKey: key) as? Double
                            preferredWidth = geometry.windowWidth(available: usable, savedScale: stored).map { CGFloat($0) }
                        }
                    }
                    let screenshotAction: (() -> Void)? = self?.onScreenshotRequested.map { handler in
                        { handler(device, display) }
                    }
                    let clipboardAction: ((ViewerController.ClipboardAction) -> Void)? = self?.onClipboardRequested.map { handler in
                        { action in handler(device, action) }
                    }
                    window.installADB(device: device, displayID: display, profile: profile, controls: controls, input: input,
                                      feedback: feedback, foldScale: foldScale, preferredWidth: preferredWidth,
                                      onScreenshot: screenshotAction, onClipboard: clipboardAction)
                }
                if !replacingHelper { installADB() }
                if created { window.show() }
                transport.start(onFrame: { [weak self, weak child, weak window] image in
                    guard let self, let child, let window, self.processes[id] === child, child.isRunning,
                          self.transitions[id] == nil else { return }
                    if self.helperStops[id] != nil {
                        guard let handoff = self.adbHandoffs.removeValue(forKey: id) else { return }
                        handoff.timeout.cancel()
                        self.helperStops.removeValue(forKey: id)?()
                        self.showingDisplay[id] = display
                        if let file = handoff.file { self.files[id] = file; self.recording.insert(id) }
                        installADB()
                    }
                    window.update(image)
                }, onFailure: { [weak self, weak child] error in
                    guard let self, let child, self.processes[id] === child,
                          self.transitions[id] == nil else { return }
                    if replacingHelper, self.adbHandoffs[id] != nil {
                        self.failADBHandoff(id, error.localizedDescription)
                        return
                    }
                    guard child.isRunning else { return }
                    self.report("Couldn’t display the Android mirror. \(error.localizedDescription)", for: device)
                    if self.helperPairings[id] != nil {
                        self.cancelRecovery(id)
                        self.transitions[id] = .close()
                        self.finishBackend(id, child)
                    } else {
                        self.stop(id)
                    }
                })
            }
        } catch {
            launchFailed("Couldn’t start scrcpy. \(error.localizedDescription)", for: device)
        }
    }

    private func launchFailed(_ message: String, for device: MirrorDevice) {
        if adbHandoffs[device.id] != nil {
            failADBHandoff(device.id, message)
        } else {
            cancelRecovery(device.id)
            active.remove(device.id)
            closeADBWindow(device.id)
            report(message, for: device)
        }
    }

    private func mirrorWindow(for device: MirrorDevice) -> (MirrorWindow, Bool) {
        knownDevices[device.id] = device
        if let window = windows[device.id] { return (window, false) }
        let title = device.isEmulator ? "\(device.name) · \(device.serial)" : device.name
        let window = MirrorWindow(title: title, screen: NSScreen.main)
        window.onClose = { [weak self] in
            self?.windows.removeValue(forKey: device.id)
            self?.stop(device.id)
        }
        window.onChromeChanged = { [weak self] in self?.touchMenu() }
        window.onZoomChanged = { factor in
            var profile = MirrorProfile.read(device.id)
            guard profile.windowZoom != factor else { return }
            profile.windowZoom = factor
            profile.save(device.id)
        }
        windows[device.id] = window
        return (window, true)
    }

    private func closeWindow(_ id: String) {
        guard let window = windows.removeValue(forKey: id) else { return }
        window.onClose = nil
        window.close()
    }

    /// ADB can finish while the phone is still approving Helper screen sharing.
    private func closeADBWindow(_ id: String) {
        if helperPairings[id] != nil, let window = windows[id] {
            active.insert(id)
            window.clearBackend(transition: .waitingForHelper(onCancel: { [weak self] in
                self?.cancelHelperPairingFromWindow(id)
            }))
        } else {
            closeWindow(id)
        }
    }

    private func cancelHelperPairingFromWindow(_ id: String) {
        if let pairing = helperPairings[id] {
            pairing.cancel()
        } else {
            stop(id)
        }
    }

    func retryReconnect(_ id: String) {
        guard var retry = recovery[id] else { return }
        retry.earliest = .now
        retry.deadline = ContinuousClock.now.advanced(by: .seconds(600))
        retry.attempts = 0
        recovery[id] = retry
        if let connected = devicesByID?[id], connected.online, processes[id] == nil {
            waitingDevices.removeAll { $0.id == id }
            launch(connected, movie: nil)
        }
    }

    func beginHelperPairing(for id: String, cancel: @escaping () -> Void) -> UUID? {
        guard helperPairings[id] == nil, helperStops[id] == nil, !isPreparingOrRecording(id) else { return nil }
        let pairing = HelperPairing(cancel: cancel)
        helperPairings[id] = pairing
        if windows[id] != nil { active.insert(id) }
        return pairing.token
    }

    func cancelHelperPairing(for id: String, token: UUID) {
        guard helperPairings[id]?.token == token else { return }
        helperPairings.removeValue(forKey: id)
        guard processes[id] == nil, displayChecks[id] == nil else { return }
        active.remove(id)
        if recovery[id] != nil {
            windows[id]?.clearBackend(transition: .reconnecting(
                onRetry: { [weak self] in self?.retryReconnect(id) },
                onCancel: { [weak self] in self?.stop(id) }))
        } else {
            closeWindow(id)
        }
    }

    /// The user selects the same phone when pairing. Helper v2 authenticates device identity via CastTrustStore.
    func useHelper(for device: MirrorDevice, token: UUID,
                   controlsActive: Bool = true, blockedReason: String = "",
                   send: @escaping (CastGesture, CastPoint, CastPoint) -> Void,
                   stop: @escaping () -> Void) -> MirrorWindow? {
        let id = device.id
        guard helperPairings[id]?.token == token, !isPreparingOrRecording(id) else { return nil }
        helperPairings.removeValue(forKey: id)
        cancelRecovery(id)
        displayChecks.removeValue(forKey: id)?.task.cancel()
        let (window, _) = mirrorWindow(for: device)
        window.installHelper(model: device.frameModel.isEmpty ? device.name : device.frameModel,
                             switchToADB: { [weak self] in
            self?.beginADBHandoff(device, movie: nil)
        }, controlsActive: controlsActive, blockedReason: blockedReason,
           rememberedZoom: MirrorProfile.read(id).windowZoom, send: send)
        helperStops[id] = stop
        active.insert(id)
        if let child = processes[id] {
            transitions[id] = .close()
            finishBackend(id, child, retiringForHelper: true)
        }
        return window
    }

    func helperEnded(for id: String) {
        guard helperStops.removeValue(forKey: id) != nil else { return }
        stop(id)
    }

    private func beginADBHandoff(_ device: MirrorDevice, movie: URL?) {
        let id = device.id
        guard helperStops[id] != nil, adbHandoffs[id] == nil else { return }
        let connected = devicesByID == nil ? device : devicesByID?[id]
        guard let connected, connected.online else {
            report("Connect and authorize this device over ADB, then try again.", for: device)
            return
        }
        issues.removeAll { $0.device.id == id && $0.recoveryFile == nil }
        let timeout = Task { [weak self, handoffTimeout] in
            do { try await Task.sleep(for: handoffTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            self?.failADBHandoff(id, "Timed out waiting for an Android screen.")
        }
        adbHandoffs[id] = ADBHandoff(device: connected, movie: movie, timeout: timeout)
        // A previous ADB child can still be exiting after handing off to Helper.
        if processes[id] == nil { launch(connected, movie: movie) }
    }

    private func failADBHandoff(_ id: String, _ reason: String) {
        guard let device = adbHandoffs[id]?.device else { return }
        cancelADBHandoff(id)
        report("Couldn’t switch to ADB. \(reason) Try again from the mirror controls.", for: device)
    }

    private func cancelADBHandoff(_ id: String) {
        guard let handoff = adbHandoffs.removeValue(forKey: id) else { return }
        handoff.timeout.cancel()
        displayChecks.removeValue(forKey: id)?.task.cancel()
        if let child = processes[id], transitions[id] == nil {
            transitions[id] = .close(discarding: handoff.file)
            transports[id]?.stop()
            finishBackend(id, child, retiringForHelper: true)
        } else {
            discardRecording(handoff.file)
        }
    }

    private func discardRecording(_ file: Recording?) {
        if let file { try? FileManager.default.removeItem(at: file.temporary) }
    }

    private nonisolated static func terminationHandler(owner: MirrorSessions, device: MirrorDevice)
        -> @Sendable (Process) -> Void {
        { [weak owner] process in
            Task { @MainActor in owner?.ended(device, process) }
        }
    }

    private func finishRecording(_ id: String) -> RecordingSaveFailure? {
        recording.remove(id)
        guard let file = files.removeValue(forKey: id) else { return nil }
        do {
            try file.finish()
            return nil
        } catch {
            return RecordingSaveFailure(destination: file.destination, temporary: file.temporary,
                                        reason: error.localizedDescription)
        }
    }

    private func ended(_ device: MirrorDevice, _ child: Process) {
        let id = device.id
        guard processes[id] === child else { return }
        displayChecks.removeValue(forKey: id)?.task.cancel()
        showingDisplay.removeValue(forKey: id)
        transports.removeValue(forKey: id)?.stop()
        processes.removeValue(forKey: id)
        activeViewerSerials.removeValue(forKey: id)
        if helperStops[id] == nil { active.remove(id) }
        if let failure = finishRecording(id) {
            report("Recording could not be saved. \(failure.reason)", for: device, recoveryFile: failure.recoveryFile)
        }
        let uptime = started.removeValue(forKey: id)?.duration(to: .now) ?? .zero
        let transition = transitions.removeValue(forKey: id)
        if let transition {
            switch transition {
            case let .close(discarding):
                discardRecording(discarding)
                if let handoff = adbHandoffs[id] { launch(handoff.device, movie: handoff.movie) }
                else if helperStops[id] == nil { closeADBWindow(id) }
            case let .reopen(next, movie): launch(next, movie: movie)
            case let .follow(next, display): launch(next, movie: nil, display: display)
            }
            return
        }
        if adbHandoffs[id] != nil {
            failADBHandoff(id, "scrcpy exited before sending an Android screen.")
            return
        }
        let status = child.terminationStatus
        guard status != 0 else { cancelRecovery(id); closeADBWindow(id); return }
        if status == 2 || (recovery[id] != nil && uptime < .seconds(12)) {
            if MirrorProfile.read(id).reconnect {
                if uptime > .seconds(12) { recovery.removeValue(forKey: id) }
                var retry = recovery[id] ?? Recovery()
                let backoff = min(15, 1 << min(retry.attempts, 4))
                retry.earliest = .now.advanced(by: .seconds(backoff))
                recovery[id] = retry
                if !reconnecting.contains(id) { waitingDevices.append(device) }
                if helperPairings[id] != nil { closeADBWindow(id) }
                else {
                    windows[id]?.clearBackend(transition: .reconnecting(
                        onRetry: { [weak self] in self?.retryReconnect(id) },
                        onCancel: { [weak self] in self?.stop(id) }))
                }
                return
            }
        }
        cancelRecovery(id)
        closeADBWindow(id)
        report(status == 2 ? "Disconnected. Reconnect the device and choose Mirror." :
            "Couldn’t mirror this device. Unlock and authorize it, then check the display selection and video quality in Mirror Settings.",
            for: device)
    }

    func updateADBDiscovery(_ devices: [MirrorDevice]) {
        devicesByID = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, device) in devicesByID ?? [:] where knownDevices[id] != nil {
            knownDevices[id] = device
        }
        touchMenu()
        for (id, handoff) in adbHandoffs {
            let connected = devicesByID?[id]
            guard let connected, connected.online else {
                failADBHandoff(id, "The ADB connection changed or is no longer available.")
                continue
            }
            // Validate by hardware identity; do not let a USB plug/unplug abort an active healthy wireless handoff.
            if handoff.device.isWireless {
                if connected.hardwareSerial != handoff.device.hardwareSerial {
                    failADBHandoff(id, "The ADB connection changed or is no longer available.")
                }
            } else if connected.serial != handoff.device.serial || connected.port != handoff.device.port {
                failADBHandoff(id, "The ADB connection changed or is no longer available.")
            }
        }
    }

    func sync(_ devices: [MirrorDevice]) {
        updateADBDiscovery(devices)
        for device in devices where device.online {
            let id = device.id
            guard helperStops[id] == nil, let child = processes[id], let visible = showingDisplay[id], displayChecks[id] == nil,
                  transitions[id] == nil, !recording.contains(id), MirrorProfile.read(id).display < 0 else { continue }
            displayChecks[id] = (false, Task { @MainActor [weak self] in
                guard let self else { return }
                let next = await awakeDisplay(device)
                guard !Task.isCancelled else { return }
                displayChecks.removeValue(forKey: id)
                guard let next, next != visible, processes[id] === child, transitions[id] == nil,
                      !recording.contains(id), MirrorProfile.read(id).display < 0 else { return }
                transitions[id] = .follow(device, next)
                windows[id]?.clearBackend(transition: .switchingDisplay(onCancel: { [weak self] in self?.stop(id) }))
                finishBackend(id, child)
            })
        }
        for device in waitingDevices {
            let id = device.id
            guard var retry = recovery[id], processes[id] == nil else { continue }
            if retry.deadline <= .now {
                cancelRecovery(id)
                closeADBWindow(id)
                report("Couldn’t reconnect. Check USB or wireless debugging, then choose Mirror again.", for: device)
                continue
            }
            guard retry.earliest <= .now, let connected = devices.first(where: { $0.id == id && $0.online }) else { continue }
            retry.attempts += 1
            recovery[id] = retry
            waitingDevices.removeAll { $0.id == id }
            launch(connected, movie: nil)
        }
    }

    private func cancelRecovery(_ id: String) {
        recovery.removeValue(forKey: id)
        waitingDevices.removeAll { $0.id == id }
    }

    func configure(_ device: MirrorDevice, _ profile: MirrorProfile) {
        let previous = MirrorProfile.read(device.id)
        guard profile != previous else { return }
        profile.save(device.id)
        onProfileConfigured?(device)
        if !profile.reconnect, recovery[device.id] != nil {
            if waitingDevices.contains(where: { $0.id == device.id }) { closeADBWindow(device.id) }
            cancelRecovery(device.id)
        }
        if profile.requiresViewerRestart(from: previous), isMirroringADB(device.id),
           !isPreparingOrRecording(device.id) {
            change(device, movie: nil)
        }
    }

    func isMirroringADB(_ id: String) -> Bool {
        active.contains(id) && helperStops[id] == nil
            && (helperPairings[id] == nil || processes[id] != nil || displayChecks[id] != nil)
    }

    func isPreparingOrRecording(_ id: String) -> Bool {
        if case .reopen(_, .some) = transitions[id] { return true }
        return recording.contains(id) || displayChecks[id]?.recording == true || adbHandoffs[id]?.movie != nil
    }

    func canStartRecording(_ id: String) -> Bool {
        adbHandoffs[id] == nil && !isPreparingOrRecording(id)
    }

    func change(_ device: MirrorDevice, movie: URL?) {
        guard device.online else { return }
        let id = device.id
        if helperStops[id] != nil {
            beginADBHandoff(device, movie: movie)
            return
        }
        cancelRecovery(id)
        displayChecks.removeValue(forKey: id)?.task.cancel()
        windows[id]?.clearBackend(transition: .switchingConnection(onCancel: { [weak self] in self?.stop(id) }))
        guard let child = processes[id] else {
            launch(device, movie: movie)
            return
        }
        transitions[id] = .reopen(device, movie)
        finishBackend(id, child)
    }

    private func finishBackend(_ id: String, _ child: Process, retiringForHelper: Bool = false) {
        let transport = transports[id]
        // A queued frame can outlive the child's exit notification.
        transport?.finishInput()
        guard child.isRunning else { return }
        if transport == nil {
            child.interrupt()
            if !retiringForHelper { return }
        }
        // The child may still be connecting and has not started reading its socket.
        Task { [weak self, weak child] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, let child, processes[id] === child, child.isRunning else { return }
            child.interrupt()
            guard retiringForHelper else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard processes[id] === child, child.isRunning else { return }
            child.terminate()
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard processes[id] === child, child.isRunning else { return }
            _ = kill(child.processIdentifier, SIGKILL)
        }
    }

    @ObservationIgnored private var focusRequest: Task<Void, Never>?

    func focus(_ id: String) {
        guard let window = windows[id] else { return }
        // A status menu can restore the previous frontmost app when tracking ends.
        focusRequest?.cancel()
        focusRequest = Task { [weak self, weak window] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let window, self?.windows[id] === window else { return }
            window.show()
        }
    }

    func beginMenuFocusTracking() {
        guard menuFocusObservers.isEmpty else { return }
        let names = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification]
        menuFocusObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshMenuFocus()
                }
            }
        }
        refreshMenuFocus()
    }

    func endMenuFocusTracking() {
        for token in menuFocusObservers { NotificationCenter.default.removeObserver(token) }
        menuFocusObservers.removeAll()
    }

    func menuMirrorSnapshot(standaloneKeyWindow: MirrorWindow? = nil) -> MenuMirrorSnapshot? {
        _ = menuEpoch
        if let id = focusedMirrorID, let window = windows[id] {
            let device = deviceForMenu(id)
            let online = device?.online == true
            return MenuMirrorSnapshot(
                controls: Set(window.menuControls.map(\.rawValue)),
                canScreenshot: window.canCaptureScreenshot,
                canSetScreenPower: window.canSetScreenPower,
                canResize: window.canResizeVideo,
                canZoomIn: window.canZoomIn,
                canZoomOut: window.canZoomOut,
                canPin: window.hasChrome,
                pinned: window.keepsOnTop,
                canReconnect: focusedCanReconnect(id),
                canDisconnect: true,
                canSendText: online,
                canSendImage: online
            )
        }
        guard let window = standaloneKeyWindow ?? activeStandaloneMirrorWindow else { return nil }
        return MenuMirrorSnapshot(
            controls: Set(window.menuControls.map(\.rawValue)),
            canScreenshot: window.canCaptureScreenshot,
            canSetScreenPower: window.canSetScreenPower,
            canResize: window.canResizeVideo,
            canZoomIn: window.canZoomIn,
            canZoomOut: window.canZoomOut,
            canPin: window.hasChrome,
            pinned: window.keepsOnTop,
            canReconnect: false,
            canDisconnect: true,
            canSendText: false,
            canSendImage: false
        )
    }

    func reconnectFocusedMirror() {
        guard let id = focusedMirrorID, focusedCanReconnect(id) else { return }
        if reconnecting.contains(id) {
            retryReconnect(id)
            return
        }
        guard let device = deviceForMenu(id) else { return }
        change(device, movie: nil)
    }

    func disconnectFocusedMirror() {
        if let id = focusedMirrorID {
            stop(id)
        } else {
            activeStandaloneMirrorWindow?.performClose(nil)
        }
    }

    func sendFocusedClipboard(_ action: MenuClipboardAction) {
        guard let id = focusedMirrorID, let device = deviceForMenu(id), device.online else { return }
        let mapped: ViewerController.ClipboardAction
        switch action {
        case .copyText: mapped = .copyMacText
        case .pasteText: mapped = .pasteMacText
        case .copyImage: mapped = .copyMacImage
        }
        onClipboardRequested?(device, mapped)
    }

    @discardableResult
    func sendFocusedControl(_ control: PhoneControl) -> Bool {
        focusedWindow?.sendMenuControl(control) ?? false
    }

    @discardableResult
    func setFocusedScreenPower(_ on: Bool) -> Bool {
        focusedWindow?.sendMenuScreenPower(on) ?? false
    }

    func captureFocusedMirror() {
        if let id = focusedMirrorID, let device = deviceForMenu(id), windows[id]?.canCaptureScreenshot == true {
            Task { @MainActor in
                let display = await screenshotDisplay(device)
                guard focusedMirrorID == id else { return }
                onScreenshotRequested?(device, display)
            }
            return
        }
        _ = activeStandaloneMirrorWindow?.sendMenuScreenshot()
    }

    func resizeFocusedMirror(_ mode: MenuResize) {
        if let id = focusedMirrorID, let window = windows[id] {
            guard window.applyZoom(mode) else { return }
            var profile = MirrorProfile.read(id)
            let next = window.persistedZoomFactor
            guard profile.windowZoom != next else { return }
            profile.windowZoom = next
            profile.save(id)
            return
        }
        _ = activeStandaloneMirrorWindow?.applyZoom(mode)
    }

    func toggleFocusedPin() {
        focusedWindow?.toggleMenuPin()
    }

    private var activeStandaloneMirrorWindow: MirrorWindow? {
        let app: NSApplication? = NSApp
        return app?.keyWindow as? MirrorWindow
    }

    private var focusedWindow: MirrorWindow? {
        if let id = focusedMirrorID, let tracked = windows[id] { return tracked }
        return activeStandaloneMirrorWindow
    }

    private func deviceForMenu(_ id: String) -> MirrorDevice? {
        if let live = devicesByID?[id] { return live }
        if let known = knownDevices[id] { return known }
        return waitingDevices.first { $0.id == id }
    }

    private func focusedCanReconnect(_ id: String) -> Bool {
        MenuCommandCatalog.canReconnect(
            reconnecting: reconnecting.contains(id),
            online: deviceForMenu(id)?.online == true,
            adbMirror: isMirroringADB(id),
            preparingOrRecording: isPreparingOrRecording(id)
        )
    }

    private func refreshMenuFocus() {
        // Headless session tests have no NSApplication. NSApp is an implicit unwrap.
        guard let app = NSApp else {
            touchMenu()
            return
        }
        let key = app.keyWindow
        let match = windows.first { $0.value === key }?.key
        if focusedMirrorID != match { focusedMirrorID = match }
        touchMenu()
    }

    private func touchMenu() { menuEpoch += 1 }

    func stop(_ id: String) {
        helperPairings.removeValue(forKey: id)?.cancel()
        cancelRecovery(id)
        cancelADBHandoff(id)
        displayChecks.removeValue(forKey: id)?.task.cancel()
        helperStops.removeValue(forKey: id)?()
        closeWindow(id)
        knownDevices.removeValue(forKey: id)
        if processes[id] == nil { active.remove(id) }
        if let child = processes[id] {
            if case .close = transitions[id] {
                refreshMenuFocus()
                return
            }
            transitions[id] = .close()
            finishBackend(id, child)
        }
        refreshMenuFocus()
    }

    @discardableResult
    func stopAll() -> [RecordingSaveFailure] {
        waitingDevices.removeAll()
        recovery.removeAll()
        for id in active.union(windows.keys).union(helperPairings.keys) { stop(id) }
        let children = processes
        let closing = transitions
        // Termination callbacks cannot run on the main actor until this method returns.
        processes.removeAll()
        activeViewerSerials.removeAll()
        active.removeAll()
        showingDisplay.removeAll()
        started.removeAll()
        transitions.removeAll()
        func waitForChildren(for duration: Duration) {
            let deadline = ContinuousClock.now.advanced(by: duration)
            while children.values.contains(where: { $0.isRunning }), ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        // EOF normally lets hosted scrcpy finalize. The main actor is blocked here,
        // so run finishBackend's interrupt fallback synchronously for slow children.
        waitForChildren(for: .seconds(1))
        for (id, child) in children where transports[id] != nil && child.isRunning { child.interrupt() }
        waitForChildren(for: .seconds(3))
        for transport in transports.values { transport.stop() }
        transports.removeAll()
        for child in children.values where child.isRunning { child.terminate() }
        waitForChildren(for: .seconds(2))
        for child in children.values where child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
        waitForChildren(for: .seconds(1))
        var failures: [RecordingSaveFailure] = []
        for (id, child) in children {
            if child.isRunning {
                if let file = files[id] {
                    failures.append(RecordingSaveFailure(destination: file.destination, temporary: file.temporary,
                                                         reason: "The recorder did not exit."))
                }
            } else if let failure = finishRecording(id) {
                failures.append(failure)
            }
            if !child.isRunning, case let .close(discarding) = closing[id] { discardRecording(discarding) }
        }
        for failure in failures {
            Self.recordingLog.error("Recording could not be saved on quit: \(failure.reason, privacy: .private)")
        }
        return failures.sorted { $0.destination.path < $1.destination.path }
    }
}

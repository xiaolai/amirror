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

@MainActor @Observable
final class MirrorSessions {
    private static let recordingLog = Logger(subsystem: "local.adbmirror.mac", category: "Recording")
    private(set) var active: Set<String> = []
    private(set) var recording: Set<String> = []
    private(set) var waitingDevices: [MirrorDevice] = []
    var reconnecting: Set<String> { Set(waitingDevices.map(\.id)) }
    private(set) var issues: [MirrorIssue] = []

    func report(_ message: String, for device: MirrorDevice, recoveryFile: URL? = nil) {
        // Keep recovery files available even if a subsequent connection error arrives.
        issues.removeAll { $0.device.id == device.id && $0.recoveryFile == nil }
        issues.append(MirrorIssue(device: device, message: message, recoveryFile: recoveryFile))
        AccessibilityNotification.Announcement("\(device.name): \(message)").post()
    }

    func dismissIssue(_ id: UUID) {
        issues.removeAll { $0.id == id }
    }
    @ObservationIgnored var viewerProcessesChanged: (() -> Void)?
    @ObservationIgnored private var processes: [String: Process] = [:] {
        didSet { viewerProcessesChanged?() }
    }

    var hasViewerProcess: Bool { processes.values.contains { $0.isRunning } }
    var hasRecordingActivity: Bool {
        !recording.isEmpty || displayChecks.values.contains { $0.recording } ||
            transitions.values.contains {
                if case .reopen(_, .some) = $0 { return true }
                return false
            }
    }
    @ObservationIgnored private var files: [String: Recording] = [:]
    @ObservationIgnored private var transitions: [String: Transition] = [:]
    @ObservationIgnored private var recovery: [String: Recovery] = [:]
    @ObservationIgnored private var started: [String: ContinuousClock.Instant] = [:]

    @ObservationIgnored private var displayChecks: [String: (recording: Bool, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var showingDisplay: [String: Int] = [:]

    private enum Transition { case close, reopen(MirrorDevice, URL?), follow(MirrorDevice, Int) }
    private struct Recovery {
        var deadline = ContinuousClock.now.advanced(by: .seconds(60))
        var earliest = ContinuousClock.now.advanced(by: .seconds(1))
        var attempts = 0
    }

    private let executablePath: String?
    private let awakeDisplay: @Sendable (MirrorDevice) async -> Int?
    init(scrcpy: String? = MirrorTools.scrcpyPath,
         awakeDisplay: @escaping @Sendable (MirrorDevice) async -> Int? = MirrorSessions.readAwakeDisplay) {
        executablePath = scrcpy
        self.awakeDisplay = awakeDisplay
    }

    func showOrStart(_ device: MirrorDevice) {
        if active.contains(device.id) { focus(device.id) }
        else { start(device) }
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
        guard let executable = executablePath else {
            cancelRecovery(device.id)
            active.remove(device.id)
            report("The bundled scrcpy executable is missing. Reinstall amirror and try again.", for: device)
            return
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: executable)
        let title = device.isEmulator ? "\(device.name) · \(device.serial)" : device.name
        var profile = MirrorProfile.read(device.id)
        let followsDisplay = profile.display < 0
        profile.display = display
        let file = movie.map(Recording.init)
        child.arguments = ["--serial", device.serial, "--window-title", title] + profile.arguments
            + (file.map { ["--record", $0.temporary.path, "--record-format=mp4"] } ?? [])
        var env = MirrorTools.environment
        // SDL otherwise upgrades each viewer to a separate foreground Dock application.
        env["SDL_MAC_BACKGROUND_APP"] = "1"
        if let geometry, let screen = NSScreen.main ?? NSScreen.screens.first {
            let hash = SHA256.hash(data: Data(device.id.utf8)).map { String(format: "%02x", $0) }.joined()
            let key = "mirror.scale." + hash
            let stored = UserDefaults.standard.object(forKey: key) as? Double
            // Same usable-area margin as scrcpy's get_preferred_display_bounds().
            let usable = screen.visibleFrame.insetBy(dx: MirrorMetrics.foldedScreenMargin, dy: MirrorMetrics.foldedScreenMargin).size
            if let width = geometry.windowWidth(available: usable, savedScale: stored) {
                child.arguments?.append("--window-width=\(width)")
                env["ADB_MIRROR_SCALE_KEY"] = key
                env["ADB_MIRROR_PANEL_INCHES"] = String(Double(geometry.current.inches.width))
                env["ADB_MIRROR_PANEL_HEIGHT_INCHES"] = String(Double(geometry.current.inches.height))
            }
        }
        env["ADB_SERVER_SOCKET"] = "tcp:127.0.0.1:\(device.port)"
        env["ANDROID_ADB_SERVER_PORT"] = String(device.port)
        if let chrome = MirrorTools.viewerChromePath, executable == MirrorTools.scrcpyPath {
            env["DYLD_INSERT_LIBRARIES"] = chrome
            env["ADB_MIRROR_CHROME"] = "1"
            env["ADB_MIRROR_MODEL"] = device.frameModel.isEmpty ? device.name : device.frameModel
            env["ADB_MIRROR_FRAME"] = profile.preferredFrame.rawValue
            env["ADB_MIRROR_SERIAL"] = device.serial
            env["ADB_MIRROR_DISPLAY_ID"] = String(display)
            env["ADB_MIRROR_FOLLOWS_DISPLAY"] = followsDisplay ? "1" : "0"
            env["ADB_MIRROR_EMULATOR"] = device.isEmulator ? "1" : "0"
        }
        child.environment = env
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = Self.terminationHandler(owner: self, device: device)
        do {
            try child.run()
            showingDisplay[device.id] = display
            processes[device.id] = child
            started[device.id] = .now
            active.insert(device.id)
            if let file { files[device.id] = file; recording.insert(device.id) }
        } catch {
            cancelRecovery(device.id)
            active.remove(device.id)
            report("Couldn’t start scrcpy. \(error.localizedDescription)", for: device)
        }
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
        processes.removeValue(forKey: id)
        active.remove(id)
        if let failure = finishRecording(id) {
            report("Recording could not be saved. \(failure.reason)", for: device, recoveryFile: failure.recoveryFile)
        }
        let uptime = started.removeValue(forKey: id)?.duration(to: .now) ?? .zero
        let transition = transitions.removeValue(forKey: id)
        if let transition {
            switch transition {
            case .close: break
            case let .reopen(next, movie): launch(next, movie: movie)
            case let .follow(next, display): launch(next, movie: nil, display: display)
            }
            return
        }
        let status = child.terminationStatus
        guard status != 0 else { cancelRecovery(id); return }
        if status == 2 || (recovery[id] != nil && uptime < .seconds(12)) {
            if MirrorProfile.read(id).reconnect {
                if uptime > .seconds(12) { recovery.removeValue(forKey: id) }
                var retry = recovery[id] ?? Recovery()
                retry.earliest = .now.advanced(by: .seconds(1 + retry.attempts))
                recovery[id] = retry
                if !reconnecting.contains(id) { waitingDevices.append(device) }
                return
            }
        }
        cancelRecovery(id)
        report(status == 2 ? "Disconnected. Reconnect the device and choose Mirror." :
            "Couldn’t mirror this device. Unlock and authorize it, then check the display selection and video quality in Mirror Settings.",
            for: device)
    }

    func sync(_ devices: [MirrorDevice]) {
        for device in devices where device.online {
            let id = device.id
            guard let child = processes[id], let visible = showingDisplay[id], displayChecks[id] == nil,
                  transitions[id] == nil, !recording.contains(id), MirrorProfile.read(id).display < 0 else { continue }
            displayChecks[id] = (false, Task { @MainActor in
                let next = await awakeDisplay(device)
                guard !Task.isCancelled else { return }
                displayChecks.removeValue(forKey: id)
                guard let next, next != visible, processes[id] === child, transitions[id] == nil,
                      !recording.contains(id), MirrorProfile.read(id).display < 0 else { return }
                transitions[id] = .follow(device, next)
                if child.isRunning { child.interrupt() }
            })
        }
        for device in waitingDevices {
            let id = device.id
            guard var retry = recovery[id], processes[id] == nil else { continue }
            if retry.deadline <= .now || retry.attempts >= 3 {
                cancelRecovery(id)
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
        if !profile.reconnect { cancelRecovery(device.id) }
        if profile.requiresViewerRestart(from: previous), active.contains(device.id),
           !isPreparingOrRecording(device.id) {
            change(device, movie: nil)
        }
    }

    func isPreparingOrRecording(_ id: String) -> Bool {
        if case .reopen(_, .some) = transitions[id] { return true }
        return recording.contains(id) || displayChecks[id]?.recording == true
    }

    func change(_ device: MirrorDevice, movie: URL?) {
        cancelRecovery(device.id)
        displayChecks.removeValue(forKey: device.id)?.task.cancel()
        guard let child = processes[device.id] else {
            if device.online { launch(device, movie: movie) }
            return
        }
        transitions[device.id] = .reopen(device, movie)
        if child.isRunning { child.interrupt() }
    }
    @ObservationIgnored private var focusRequest: Task<Void, Never>?

    func focus(_ id: String) {
        guard let child = processes[id], child.isRunning,
              let app = NSRunningApplication(processIdentifier: child.processIdentifier) else { return }
        // AppKit may restore the previous frontmost app when a status menu closes.
        // Transfer activation after menu tracking ends, from an active controller.
        focusRequest?.cancel()
        focusRequest = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            NSApp.activate()
            for _ in 0..<12 where !NSApp.isActive {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
            }
            guard self.processes[id] === child, child.isRunning else { return }
            NSApp.yieldActivation(to: app)
            app.activate(from: NSRunningApplication.current, options: [.activateAllWindows])
            // Accessory viewers have no Dock tile to raise their SDL window.
            DistributedNotificationCenter.default().postNotificationName(
                .init("local.adbmirror.mac.showViewer"), object: String(child.processIdentifier),
                userInfo: nil, deliverImmediately: true)
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            guard self.processes[id] === child, child.isRunning,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier != child.processIdentifier else { return }
            // Multiple SDL windows belong to separate processes with the same executable.
            // Target the chosen process when workspace activation selected its sibling.
            bringMirrorWindowForward(child.processIdentifier)
        }
    }

    func stop(_ id: String) {
        cancelRecovery(id)
        displayChecks.removeValue(forKey: id)?.task.cancel()
        if processes[id] == nil { active.remove(id) }
        transitions[id] = processes[id] == nil ? nil : .close
        if let child = processes[id], child.isRunning { child.interrupt() }
    }

    @discardableResult
    func stopAll() -> [RecordingSaveFailure] {
        waitingDevices.removeAll()
        recovery.removeAll()
        for id in Array(active) { stop(id) }
        let children = processes
        // Termination callbacks cannot run on the main actor until this method returns.
        processes.removeAll()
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
        waitForChildren(for: .seconds(4))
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
        }
        for failure in failures {
            Self.recordingLog.error("Recording could not be saved on quit: \(failure.reason, privacy: .private)")
        }
        return failures.sorted { $0.destination.path < $1.destination.path }
    }
}

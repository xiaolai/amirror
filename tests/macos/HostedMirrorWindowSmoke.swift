import AppKit
import Darwin

/// Run on a test Mac with a graphical session. Build this executable into a test
/// .app and copy it to Contents/Helpers/scrcpy-hosted for a deterministic backend fixture.
/// Compile with Swift 6 from App/Metrics.swift, Cast/{CastAddress,CastIdentity,CastListener}.swift,
/// Devices/Devices.swift, all Mirroring sources except MirrorCapture.swift, and all Shared sources.
/// Set CFBundleExecutable to the test executable's name. Pass a screenshot directory as
/// the sole argument to capture the three stages.
@main
struct HostedMirrorWindowSmoke {
    @MainActor
    static func main() {
        if ProcessInfo.processInfo.environment["AMIRROR_HOST_VIEWER"] == "1" {
            runADBFixture()
            return
        }
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)
        Task { @MainActor in
            do {
                try await runWindowSmoke()
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        NSApp.run()
    }

    @MainActor
    private static func runWindowSmoke() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessions = MirrorSessions(awakeDisplay: { _ in 0 })
        let pidFile = directory.appendingPathComponent("scrcpy.pid")
        let device = MirrorDevice(id: UUID().uuidString, name: "Mirror handoff test", detail: "Fixture",
                                  serial: pidFile.path, port: 0, online: true, isEmulator: false)
        var profile = MirrorProfile()
        profile.reconnect = false
        profile.save(device.id)
        defer { UserDefaults.standard.removeObject(forKey: "mirror.profile." + device.id) }
        defer { sessions.stopAll() }
        sessions.start(device)
        try await until("the first ADB frame") {
            mirrorWindows().first?.viewport != nil
        }
        guard let window = mirrorWindows().first else { throw Failure("The ADB window did not appear.") }
        let number = window.windowNumber
        let visible = window.screen!.visibleFrame
        window.setContentSize(NSSize(width: 240, height: 480))
        window.setFrameOrigin(NSPoint(x: visible.minX + 80, y: visible.minY + 40))
        try activate(toolbarItem("mirror.pin", in: window))
        let frame = window.frame
        try check(window, number: number, frame: frame)
        try screenshot("adb", window: window)

        var gestures: [CastGesture] = []
        var helperStops = 0
        let token = try reserve(sessions, device)
        try disconnectADB(pidFile)
        try await until("ADB loss while Helper is pairing") { !sessions.hasViewerProcess && window.viewport == nil }
        guard mirrorWindows() == [window], window.windowNumber == number, window.frame == frame,
              window.level == .floating, sessions.active.contains(device.id), sessions.reconnecting.isEmpty else {
            throw Failure("ADB loss changed the pending Helper window with auto-reconnect disabled.")
        }
        let helper = sessions.useHelper(for: device, token: token, send: { gesture, _, _ in gestures.append(gesture) },
                                        stop: { helperStops += 1 })
        guard helper === window else { throw Failure("Helper opened a different window.") }
        helper?.update(helperImage())
        try await until("scrcpy to give way to Helper") { !sessions.hasViewerProcess }
        try check(window, number: number, frame: frame)
        guard let viewport = window.viewport, viewport.width > viewport.height else {
            throw Failure("The incoming Helper aspect ratio did not reach the same window's viewport.")
        }
        guard toolbarItem("mirror.keyboard", in: window) == nil,
              toolbarItem("mirror.screenPower", in: window) == nil else {
            throw Failure("ADB-only controls remained visible in Helper.")
        }
        let controls = toolbarItem("mirror.controls", in: window) as? NSMenuToolbarItem
        guard let menu = controls?.menu else { throw Failure("The Helper controls menu is missing.") }
        menu.delegate?.menuNeedsUpdate?(menu)
        try activate(menu.item(withTitle: "Home"))
        try await until("Helper to receive Home") { gestures == [.home] }
        try screenshot("helper", window: window)

        for issue in sessions.issues { sessions.dismissIssue(issue.id) }
        let rejectADB = pidFile.appendingPathExtension("reject")
        try Data().write(to: rejectADB)
        try activate(menu.item(withTitle: "Switch to ADB"))
        try await until("the ADB launch failure") { sessions.issues.contains { $0.device.id == device.id } }
        try check(window, number: number, frame: frame)
        guard helperStops == 0, !sessions.hasViewerProcess, window.viewport == viewport else {
            throw Failure("An unsuccessful ADB launch interrupted the working Helper mirror.")
        }
        try FileManager.default.removeItem(at: rejectADB)

        try activate(menu.item(withTitle: "Switch to ADB"))
        try await until("ADB to resume") { toolbarItem("mirror.keyboard", in: window) != nil && window.viewport != nil }
        try check(window, number: number, frame: frame)
        guard helperStops == 1, toolbarItem("mirror.keyboard", in: window) != nil,
              toolbarItem("mirror.screenPower", in: window) != nil else {
            throw Failure("Switching back did not stop Helper and restore ADB controls.")
        }
        try screenshot("adb-restored", window: window)
        try activate(toolbarItem("mirror.pin", in: window))
        guard window.level == .normal else { throw Failure("Pin control could not restore the original window level.") }

        let liveToken = try reserve(sessions, device)
        sessions.cancelHelperPairing(for: device.id, token: liveToken)
        guard mirrorWindows() == [window], window.viewport != nil, sessions.isMirroringADB(device.id) else {
            throw Failure("Canceling a pending pairing disturbed the live ADB mirror.")
        }

        let lostToken = try reserve(sessions, device)
        try disconnectADB(pidFile)
        try await until("ADB teardown before cancel or expiry") { !sessions.hasViewerProcess && window.viewport == nil }
        sessions.cancelHelperPairing(for: device.id, token: lostToken)
        try checkClosed(sessions)
        // A canceled attempt cannot adopt a new reservation for the same device.
        let nextToken = try reserve(sessions, device)
        try checkStale(sessions, device, lostToken)
        sessions.cancelHelperPairing(for: device.id, token: nextToken)

        profile.reconnect = true
        profile.save(device.id)
        sessions.start(device)
        try await until("a new ADB mirror") { mirrorWindows().first?.viewport != nil }
        guard let nextWindow = mirrorWindows().first else { throw Failure("The new ADB window did not appear.") }
        let reconnectToken = try reserve(sessions, device)
        try disconnectADB(pidFile)
        try await until("ADB recovery") { sessions.reconnecting.contains(device.id) }
        sessions.cancelHelperPairing(for: device.id, token: reconnectToken)
        guard mirrorWindows() == [nextWindow], nextWindow.title.hasSuffix("Reconnecting") else {
            throw Failure("Canceling pairing did not restore ADB recovery in the existing window.")
        }
        try await until("the same window to reconnect over ADB") {
            sessions.sync([device])
            return nextWindow.viewport != nil && sessions.hasViewerProcess
        }

        var canceled = false
        let closeToken = try reserve(sessions, device) { canceled = true }
        try disconnectADB(pidFile)
        try await until("ADB loss before explicit close") { sessions.reconnecting.contains(device.id) }
        nextWindow.performClose(nil)
        guard canceled else { throw Failure("Closing the reserved window did not cancel pairing.") }
        try checkStale(sessions, device, closeToken)
        sessions.sync([device])
        try checkClosed(sessions)

        sessions.start(device)
        try await until("ADB before closing during pairing") { mirrorWindows().first?.viewport != nil }
        guard let liveWindow = mirrorWindows().first else { throw Failure("The live ADB window did not appear.") }
        canceled = false
        let liveCloseToken = try reserve(sessions, device) { canceled = true }
        liveWindow.performClose(nil)
        guard canceled else { throw Failure("Closing a live ADB window did not cancel pairing.") }
        try checkStale(sessions, device, liveCloseToken)
        try await until("the closed window's ADB process to finish") { sessions.active.isEmpty && !sessions.hasViewerProcess }
        try checkStale(sessions, device, liveCloseToken)
        try checkClosed(sessions)
        print("ADB loss before Helper's first frame preserved AppKit window \(number), its frame, and its floating level.")
        print("Cancel restored live ADB or reconnect, released a disconnected window, and rejected old pairing frames.")
        print("Closing during pairing canceled it before and after ADB loss, with no resurrected window.")
    }

    @MainActor
    private static func reserve(_ sessions: MirrorSessions, _ device: MirrorDevice,
                                cancel: @escaping () -> Void = {}) throws -> UUID {
        guard let token = sessions.beginHelperPairing(for: device.id, cancel: cancel) else {
            throw Failure("The Helper pairing could not reserve the mirror.")
        }
        return token
    }

    private static func disconnectADB(_ pidFile: URL) throws {
        let value = try String(contentsOf: pidFile, encoding: .utf8)
        guard let pid = Int32(value), pid > 0, kill(pid, SIGUSR1) == 0 else {
            throw Failure("The ADB fixture did not receive the disconnect signal.")
        }
    }

    @MainActor
    private static func checkStale(_ sessions: MirrorSessions, _ device: MirrorDevice, _ token: UUID) throws {
        guard sessions.useHelper(for: device, token: token, send: { _, _, _ in }, stop: {}) == nil else {
            throw Failure("A stale first frame reopened the mirror window.")
        }
    }

    @MainActor
    private static func checkClosed(_ sessions: MirrorSessions) throws {
        guard mirrorWindows().isEmpty, sessions.active.isEmpty, !sessions.hasViewerProcess,
              sessions.reconnecting.isEmpty else {
            throw Failure("The mirror window or its backend survived teardown.")
        }
    }

    @MainActor
    private static func check(_ window: MirrorWindow, number: Int, frame: NSRect) throws {
        guard window.windowNumber == number, mirrorWindows() == [window] else {
            throw Failure("The mirror window was replaced or duplicated.")
        }
        guard window.frame == frame else {
            throw Failure("The window moved or resized from \(frame) to \(window.frame).")
        }
        guard window.level == .floating, toolbarItem("mirror.pin", in: window)?.label == "Stop Keeping on Top" else {
            throw Failure("The window lost its pin state.")
        }
    }

    @MainActor
    private static func mirrorWindows() -> [MirrorWindow] {
        NSApp.windows.compactMap { $0 as? MirrorWindow }.filter(\.isVisible)
    }

    @MainActor
    private static func toolbarItem(_ identifier: String, in window: NSWindow) -> NSToolbarItem? {
        window.toolbar?.items.first { $0.itemIdentifier.rawValue == identifier }
    }

    @MainActor
    private static func activate(_ item: NSToolbarItem?) throws {
        guard let item, let action = item.action, NSApp.sendAction(action, to: item.target, from: item) else {
            throw Failure("The toolbar command could not be invoked.")
        }
    }

    @MainActor
    private static func activate(_ item: NSMenuItem?) throws {
        guard let item, let action = item.action, NSApp.sendAction(action, to: item.target, from: item) else {
            throw Failure("The menu command could not be invoked.")
        }
    }

    @MainActor
    private static func until(_ state: String, _ test: () -> Bool) async throws {
        for _ in 0..<240 {
            if test() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure("Timed out waiting for \(state).")
    }

    @MainActor
    private static func screenshot(_ name: String, window: NSWindow) throws {
        guard CommandLine.arguments.count == 2 else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        process.arguments = ["-x", "-l", String(window.windowNumber), directory.appendingPathComponent(name + ".png").path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure("Could not capture the \(name) window.") }
    }

    private static let width = 180
    private static let height = 360

    private static func pixels(width: Int, height: Int, helper: Bool) -> Data {
        let colors: [[UInt8]] = helper
            ? [[45, 118, 237, 255], [91, 46, 26, 255], [113, 178, 242, 255]]
            : [[184, 60, 18, 255], [114, 22, 28, 255], [220, 135, 42, 255]]
        var bytes = Data(capacity: width * height * 4)
        for y in 0..<height {
            let row = Data(Array(repeating: colors[y / (height / colors.count)], count: width).joined())
            bytes.append(row)
        }
        return bytes
    }

    private static func helperImage() -> CGImage {
        // A landscape replacement should change the letterboxing without moving
        // or resizing the user-positioned portrait window.
        let width = Self.height
        let height = Self.width
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
                           .union(.byteOrder32Little),
                       provider: CGDataProvider(data: pixels(width: width, height: height, helper: true) as CFData)!,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    private static func runADBFixture() {
        signal(SIGUSR1) { _ in _exit(2) }
        guard let path = ProcessInfo.processInfo.environment["ADB_MIRROR_SERIAL"] else { exit(1) }
        do {
            try String(getpid()).write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            exit(1)
        }
        if FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathExtension("reject").path) {
            exit(2)
        }
        let image = pixels(width: width, height: height, helper: false)
        let fields = [UInt32(width), UInt32(height), UInt32(image.count), 0].map(\.littleEndian)
        fields.withUnsafeBytes(write)
        image.withUnsafeBytes(write)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while recv(STDIN_FILENO, &buffer, buffer.count, 0) > 0 {}
    }

    private static func write(_ bytes: UnsafeRawBufferPointer) {
        guard let base = bytes.baseAddress else { return }
        var sent = 0
        while sent < bytes.count {
            let count = Darwin.send(STDIN_FILENO, base.advanced(by: sent), bytes.count - sent, 0)
            guard count > 0 else { exit(1) }
            sent += count
        }
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

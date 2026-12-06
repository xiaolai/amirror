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
        let sessions = MirrorSessions(awakeDisplay: { _ in 0 })
        let device = MirrorDevice(id: UUID().uuidString, name: "Mirror handoff test", detail: "Fixture",
                                  serial: "fixture", port: 0, online: true, isEmulator: false)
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
        let helper = sessions.useHelper(for: device, send: { gesture, _, _ in gestures.append(gesture) },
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

        try activate(menu.item(withTitle: "Switch to ADB"))
        try await until("ADB to resume") { window.viewport != nil && sessions.hasViewerProcess }
        try check(window, number: number, frame: frame)
        guard helperStops == 1, toolbarItem("mirror.keyboard", in: window) != nil,
              toolbarItem("mirror.screenPower", in: window) != nil else {
            throw Failure("Switching back did not stop Helper and restore ADB controls.")
        }
        try screenshot("adb-restored", window: window)
        try activate(toolbarItem("mirror.pin", in: window))
        guard window.level == .normal else { throw Failure("Pin control could not restore the original window level.") }

        window.performClose(nil)
        try await until("the mirror to close") { sessions.active.isEmpty && !sessions.hasViewerProcess }
        guard mirrorWindows().isEmpty, sessions.issues.isEmpty else {
            throw Failure("Closing the mirror did not shut down its backend cleanly.")
        }
        print("ADB → Helper → ADB preserved AppKit window \(number), its user-set frame, and its floating level.")
        print("Helper Home targeted the active backend, ADB controls returned, and closing stopped scrcpy.")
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

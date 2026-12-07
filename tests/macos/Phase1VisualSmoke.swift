import AppKit
import SwiftUI

/// Run ONLY on an idle remote test Mac with a graphical session.
/// Captures screenshots of the Unified Connect Phone sheet, actionable .window MenuBarPanel,
/// and View-Only Helper MirrorWindow, and asserts ViewerKeyboardInput default center anchor.
@main
struct Phase1VisualSmoke {
    @MainActor
    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.regular)
        Task { @MainActor in
            do {
                try await runVisualChecks()
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        }
        NSApp.run()
    }

    @MainActor
    private static func runVisualChecks() async throws {
        guard CommandLine.arguments.count == 2 else {
            throw Failure("Pass an output screenshot directory.")
        }
        let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
        let sessions = MirrorSessions()
        let catalog = DeviceCatalog(sessions: sessions)
        let castSession = CastSession(sessions: sessions)
        let updates = AppUpdates(
            canRelaunch: { false },
            terminateForUpdate: { false },
            canUseHomebrew: { false },
            terminateForHomebrew: { _ in false }
        )

        let samplePhone = MirrorDevice(
            id: "phone/SAMPLE01", name: "Pixel 10a", detail: "USB",
            serial: "SAMPLE01", port: 5037, online: true, isEmulator: false
        )
        let sampleFold = MirrorDevice(
            id: "phone/SAMPLE02", name: "Razr 70 Ultra", detail: "Wireless",
            serial: "192.0.2.15:37000", port: 5037, online: true, isEmulator: false
        )
        catalog.devices = [samplePhone, sampleFold]
        catalog.scanned = true
        sessions.report("USB cable disconnected while mirroring.", for: sampleFold)

        // 1. Unified Connect Phone Sheet (auto-starts live Helper QR immediately!)
        let connectRoot = ConnectView(catalog: catalog, sessions: sessions, onConnected: {})
            .environment(\.castSession, castSession)
        let connectWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: ConnectMetrics.idealWidth, height: ConnectMetrics.idealHeight),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        connectWindow.title = "Connect Phone"
        connectWindow.contentView = NSHostingView(rootView: connectRoot)
        connectWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(700))
        try capture(connectWindow, to: outDir.appendingPathComponent("connect-phone.png"))
        castSession.stop()
        connectWindow.orderOut(nil)

        // 2. Actionable .window MenuBarPanel (with Universal Clipboard status indicator)
        let menuRoot = MenuBarPanel(sessions: sessions, catalog: catalog, updates: updates,
                                    clipboardStatus: "Universal Clipboard · 2 active", quit: {})
            .environment(\.castSession, castSession)
        let menuHosting = NSHostingView(rootView: menuRoot)
        let menuSize = menuHosting.fittingSize
        let menuWindow = NSWindow(
            contentRect: NSRect(x: 160, y: 160, width: MirrorMetrics.menuBarWidth, height: max(280, menuSize.height)),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        menuWindow.title = "amirror MenuBar"
        menuWindow.contentView = menuHosting
        menuWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(400))
        try capture(menuWindow, to: outDir.appendingPathComponent("menubar-window.png"))
        menuWindow.orderOut(nil)

        // 3. Honest View-Only Helper MirrorWindow + ViewerKeyboardInput default center anchor
        let mirror = MirrorWindow(title: "Pixel 10a", screen: NSScreen.main)
        mirror.installHelper(
            model: "Pixel 10a",
            switchToADB: nil,
            controlsActive: false,
            blockedReason: "accessibility_disabled",
            send: { _, _, _ in }
        )
        mirror.update(sampleFrame())
        mirror.show()
        try await Task.sleep(for: .milliseconds(400))
        guard mirror.isHelperViewOnly, mirror.statusBadgeTitle == "View Only" else {
            throw Failure("Expected honest View Only badge on Helper window without controls.")
        }
        let navIDs: Set<String> = ["mirror.back", "mirror.home", "mirror.recents"]
        let presentNav = mirror.toolbar?.items.filter { navIDs.contains($0.itemIdentifier.rawValue) } ?? []
        guard presentNav.isEmpty else {
            throw Failure("Dead Back/Home/Recents toolbar buttons must not appear in View-Only Helper mode.")
        }
        try capture(mirror, to: outDir.appendingPathComponent("helper-view-only.png"))

        // Verify ViewerKeyboardInput defaults editor.anchor to display center immediately without first click!
        let kb = ViewerKeyboardInput(window: mirror, session: .fullDevice,
                                     feedback: ViewerFeedback(window: mirror), target: nil)
        defer { kb.close() }
        guard let anchor = kb.currentAnchor, anchor.x > 0, anchor.y > 0 else {
            throw Failure("ViewerKeyboardInput did not initialize default center anchor.")
        }
        mirror.close()
        print("Phase 1 visual smoke (Connect Phone sheet, .window MenuBarPanel, View-Only Helper badge, default IME anchor) passed.")
    }

    private static func sampleFrame() -> CGImage {
        let width = 240
        let height = 480
        var bytes = Data(capacity: width * height * 4)
        for y in 0..<height {
            let shade: [UInt8] = y < 160 ? [42, 72, 130, 255] : y < 320 ? [28, 36, 54, 255] : [64, 118, 175, 255]
            bytes.append(Data(Array(repeating: shade, count: width).joined()))
        }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue).union(.byteOrder32Little),
            provider: CGDataProvider(data: bytes as CFData)!,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    @MainActor
    private static func capture(_ window: NSWindow, to url: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-l", String(window.windowNumber), url.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure("Could not capture \(url.lastPathComponent).")
        }
    }

    private struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

import AppKit
import SwiftUI

/// Run ONLY on an idle remote test Mac with a graphical session.
/// Captures screenshots of the native List Devices Hub, Settings (⌘,), and Unified In-Process MirrorWindow.
@main
struct Phase2VisualSmoke {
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

        let pixel = MirrorDevice(
            id: "phone/SAMPLE01", name: "Pixel 10a", detail: "USB",
            serial: "SAMPLE01", port: 5037, online: true, isEmulator: false
        )
        let razr = MirrorDevice(
            id: "phone/SAMPLE02", name: "Razr 70 Ultra", detail: "Wireless",
            serial: "192.0.2.15:37000", port: 5037, online: true, isEmulator: false
        )
        let emu = MirrorDevice(
            id: "emulator/emu-5554", name: "Pixel Tablet API 35", detail: "Emulator · emulator-5554",
            serial: "emulator-5554", port: 5037, online: true, isEmulator: true
        )
        catalog.devices = [pixel, razr, emu]
        catalog.scanned = true

        // 1. Native List(selection:) Devices Hub
        NSApp.activate(ignoringOtherApps: true)
        let hubRoot = DevicePicker(sessions: sessions, catalog: catalog)
            .environment(\.castSession, castSession)
        let hubWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 140, width: DeviceLibraryMetrics.defaultWidth, height: 480),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        hubWindow.title = "Devices"
        hubWindow.toolbarStyle = .unified
        hubWindow.contentView = NSHostingView(rootView: hubRoot)
        hubWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))
        try capture(hubWindow, to: outDir.appendingPathComponent("devices-hub.png"))
        hubWindow.orderOut(nil)

        // 2. Native Connect Phone Grouped Form
        let connectRoot = ConnectView(
            catalog: catalog,
            sessions: sessions,
            onConnected: {}
        )
        .environment(\.castSession, castSession)
        let connectWindow = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: ConnectMetrics.idealWidth, height: ConnectMetrics.idealHeight),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        connectWindow.title = "Connect Phone"
        connectWindow.contentView = NSHostingView(rootView: connectRoot)
        connectWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))
        try capture(connectWindow, to: outDir.appendingPathComponent("connect-phone.png"))
        connectWindow.orderOut(nil)

        // 3. Native Settings Scene (⌘,)
        let settingsRoot = AppSettingsView(updates: updates, clipboardStatus: "Universal Clipboard · 2 active")
        let settingsWindow = NSWindow(
            contentRect: NSRect(x: 140, y: 160, width: AppleDesignTokens.settingsWidth, height: AppleDesignTokens.settingsHeight),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        settingsWindow.title = "amirror Settings"
        settingsWindow.contentView = NSHostingView(rootView: settingsRoot)
        settingsWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))
        try capture(settingsWindow, to: outDir.appendingPathComponent("settings-general.png"))
        settingsWindow.orderOut(nil)

        // 4. Native MenuBar Panel
        let menuBarRoot = MenuBarPanel(
            sessions: sessions,
            catalog: catalog,
            updates: updates,
            clipboardStatus: "Universal Clipboard · Synced",
            quit: {}
        )
        let menuBarWindow = NSWindow(
            contentRect: NSRect(x: 180, y: 180, width: MirrorMetrics.menuBarWidth, height: 340),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        menuBarWindow.title = "amirror Menu Bar"
        menuBarWindow.contentView = NSHostingView(rootView: menuBarRoot)
        menuBarWindow.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(500))
        try capture(menuBarWindow, to: outDir.appendingPathComponent("menubar-window.png"))
        menuBarWindow.orderOut(nil)

        // 5. Unified In-Process MirrorWindow (rounded corners, zero Chassis bezel, native toolbar)
        let mirror = MirrorWindow(title: "Pixel 10a", screen: NSScreen.main)
        let feedback = ViewerFeedback(window: mirror)
        let input = HostedADBInput(window: mirror, target: nil, feedback: feedback, send: { _ in true })
        let controls = AndroidControls(adbPath: "/usr/bin/true", serial: "SAMPLE01", serverPort: 5037, display: 0)
        mirror.installADB(
            device: pixel, displayID: 0, profile: MirrorProfile(), controls: controls,
            input: input, feedback: feedback, foldScale: nil, preferredWidth: nil,
            onScreenshot: {}, onClipboard: { _ in }
        )
        mirror.update(sampleFrame())
        mirror.show()
        try await Task.sleep(for: .milliseconds(500))
        let items = mirror.toolbar?.items ?? []
        let ids = Set(items.map(\.itemIdentifier.rawValue))
        for required in ["mirror.controls", "mirror.back", "mirror.home", "mirror.recents",
                         "mirror.zoomGroup",
                         "mirror.rotate", "mirror.clipboard", "mirror.screenshot"] {
            guard ids.contains(required) else {
                throw Failure("Missing expected native toolbar item: \(required)")
            }
        }
        guard let zoomGroup = items.first(where: { $0.itemIdentifier.rawValue == "mirror.zoomGroup" }) as? NSToolbarItemGroup,
              zoomGroup.subitems.map(\.itemIdentifier.rawValue) == ["mirror.zoomOut", "mirror.zoomIn"],
              let zoomOutAction = zoomGroup.subitems[0].action,
              let zoomInAction = zoomGroup.subitems[1].action else {
            throw Failure("Missing atomic mirror.zoomGroup segmented zoom controls.")
        }
        let initialMirrorSize = mirror.frame.size
        guard NSApp.sendAction(zoomOutAction, to: zoomGroup.subitems[0].target, from: zoomGroup.subitems[0]),
              mirror.frame.size.height < initialMirrorSize.height - 10 else {
            throw Failure("Zoom Out segment failed to shrink MirrorWindow.")
        }
        guard NSApp.sendAction(zoomInAction, to: zoomGroup.subitems[1].target, from: zoomGroup.subitems[1]),
              mirror.frame.size.height >= initialMirrorSize.height - 1.5 else {
            throw Failure("Zoom In segment failed to restore MirrorWindow.")
        }
        guard mirror.childWindows?.isEmpty ?? true else {
            throw Failure("Legacy ChassisPanel child window must not exist.")
        }
        try capture(mirror, to: outDir.appendingPathComponent("mirror-native.png"))

        // 6. Floating Liquid Glass HUD Overlay (blurred last-frame + .glass / .glassProminent buttons)
        mirror.clearBackend(transition: .reconnecting(onRetry: {}, onCancel: {}), preserveFrame: true)
        try await Task.sleep(for: .milliseconds(500))
        try capture(mirror, to: outDir.appendingPathComponent("mirror-glass-hud.png"))
        mirror.close()

        print("Phase 2 visual smoke (Devices Hub, Connect, Settings, MenuBar, Mirror, Liquid Glass HUD) passed.")
    }

    private static func sampleFrame() -> CGImage {
        let width = 320
        let height = 640
        var bytes = Data(capacity: width * height * 4)
        for y in 0..<height {
            let shade: [UInt8] = y < 200 ? [50, 110, 210, 255] : y < 440 ? [24, 34, 52, 255] : [45, 150, 130, 255]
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

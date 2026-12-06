import AppKit

@_silgen_name("ADBMirrorSetScreenPower")
private func setMirrorScreenPower(_ on: Bool) -> Bool

@_cdecl("ADBMirrorScheduleChrome")
public func scheduleViewerChrome() {
    DispatchQueue.main.async { ViewerInstaller.shared.watch() }
}

@MainActor
private final class ViewerInstaller: NSObject {
    static let shared = ViewerInstaller()
    private var installed: [ObjectIdentifier: ViewerController] = [:]
    private var keyboards: [ObjectIdentifier: ViewerKeyboardInput] = [:]
    private let isStandalone = ProcessInfo.processInfo.environment["ADB_MIRROR_STANDALONE_INPUT"] == "1"

    func watch() {
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased()
            if modifiers == .command, key == "q" {
                if !event.isARepeat { (NSApp.keyWindow ?? event.window)?.performClose(nil) }
                return nil
            }
            if modifiers == [.command, .shift], key == "k", let window = NSApp.keyWindow,
               let controller = self.installed[ObjectIdentifier(window)], self.keyboards[ObjectIdentifier(window)] == nil {
                if !event.isARepeat { controller.presentControls() }
                return nil
            }
            return event
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appeared(_:)), name: NSWindow.didBecomeKeyNotification, object: nil)
        center.addObserver(self, selector: #selector(closed(_:)), name: NSWindow.willCloseNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(showMirror), name: .init("local.adbmirror.mac.showViewer"),
            object: String(ProcessInfo.processInfo.processIdentifier))
        discoverViewer()
    }

    @objc private func showMirror() {
        guard let window = NSApp?.windows.first(where: { isSDLWindow($0) }) else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func isSDLWindow(_ window: NSWindow) -> Bool {
        guard let cls = NSClassFromString("SDL3Window") else { return false }
        return window.isKind(of: cls)
    }

    // SDL creates its window asynchronously and can show it without making it key
    // (for example when a second device opens while another app has focus).
    private func discoverViewer() {
        if let application = NSApp {
            // Keep the SDL-created application interactive without a Dock or ⌘Tab entry.
            if application.activationPolicy() != .accessory {
                application.setActivationPolicy(.accessory)
            }
            if let viewer = application.windows.first(where: { $0.isVisible && isSDLWindow($0) }) {
                attach(viewer)
                return
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { [weak self] in self?.discoverViewer() }
    }

    @objc private func appeared(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        attach(window)
        keyboards[ObjectIdentifier(window)]?.focusEditorIfReady()
    }

    private func attach(_ window: NSWindow) {
        let id = ObjectIdentifier(window)
        guard window.isVisible, isSDLWindow(window) else { return }
        guard keyboards[id] == nil, installed[id] == nil else { return }
        let feedback = ViewerFeedback(window: window)
        let route: (NSEvent) -> ViewerKeyboardInput.EventRoute = { [weak self] in
            self?.routeKeyboardEvent($0) ?? .sdl
        }
        if keyboards[id] == nil, ViewerKeyboardInput.installEventRouting(route) {
            keyboards[id] = ViewerKeyboardInput(window: window, session: isStandalone ? .standalone : .fullDevice,
                                                feedback: feedback)
        }
        guard !isStandalone, installed[id] == nil, let controls = AndroidControls() else { return }
        // Install after SDL has completed making its native window visible.
        let keyboard = keyboards[id]
        let keyboardControls = ViewerController.Keyboard(
            help: { [weak keyboard] in
                [keyboard?.inputStatus, ViewerKeyboardInput.modeHelp].compactMap { $0 }.joined(separator: "\n")
            },
            populateMenu: { [weak keyboard] menu in keyboard?.populateKeyboardMenu(menu) },
            makeTextPanel: { MacTextInputPanel(viewer: $0, feedback: $1) }
        )
        let env = ProcessInfo.processInfo.environment
        let controller = ViewerController(
            window: window, model: env["ADB_MIRROR_MODEL"] ?? window.title,
            frameStyle: env["ADB_MIRROR_FRAME"] ?? "plain", feedback: feedback,
            supportedControls: Set(PhoneControl.allCases), sendControl: controls.send,
            readPosture: controls.posture, setScreenPower: setMirrorScreenPower,
            keyboard: keyboardControls, foldScale: foldScale(from: env)
        )
        keyboard?.makeControlsMenu = { [weak controller] in controller?.makeControlsMenu() ?? NSMenu(title: "Mac Controls") }
        installed[id] = controller
        DispatchQueue.main.async { [weak controller] in controller?.install() }
    }

    private func foldScale(from environment: [String: String]) -> ViewerController.FoldScale? {
        guard let key = environment["ADB_MIRROR_SCALE_KEY"],
              let width = environment["ADB_MIRROR_PANEL_INCHES"].flatMap(Double.init),
              let height = environment["ADB_MIRROR_PANEL_HEIGHT_INCHES"].flatMap(Double.init),
              width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        return ViewerController.FoldScale(key: key, panelInches: CGSize(width: width, height: height))
    }

    private func routeKeyboardEvent(_ event: NSEvent) -> ViewerKeyboardInput.EventRoute {
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            // SDL dispatches according to its own keyboard focus, independently
            // of the AppKit window receiving the event.
            guard let window = NSApp.keyWindow else { return .appKit }
            return keyboards[ObjectIdentifier(window)]?.route(event) ?? .appKit
        case .leftMouseDown:
            guard let window = event.window else { return .sdl }
            return keyboards[ObjectIdentifier(window)]?.route(event) ?? .sdl
        default:
            return .sdl
        }
    }

    @objc private func closed(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let id = ObjectIdentifier(window)
        keyboards.removeValue(forKey: id)?.close()
        installed.removeValue(forKey: id)?.uninstall()
    }
}

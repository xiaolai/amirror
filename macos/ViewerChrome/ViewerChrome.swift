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
        let controller = ViewerController(window: window, controls: controls, keyboard: keyboards[id], feedback: feedback)
        installed[id] = controller
        DispatchQueue.main.async { [weak controller] in controller?.install() }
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

private enum NavigationItem: String, CaseIterable {
    case back, home, recents, allApps, frame
    var label: String {
        switch self { case .back: "Back"; case .home: "Home"; case .recents: "Recent Apps"; case .allApps: "All Apps"; case .frame: "Phone Frame" }
    }
    var symbol: String {
        switch self {
        case .back: "chevron.backward"
        case .home: "house"
        case .recents: "rectangle.on.rectangle"
        case .allApps: "square.grid.2x2"
        case .frame: "iphone"
        }
    }
    var action: PhoneControl? {
        switch self { case .back: .back; case .home: .home; case .recents: .recents; case .allApps: .allApps; case .frame: nil }
    }
    var identifier: NSToolbarItem.Identifier { NSToolbarItem.Identifier("mirror." + rawValue) }
}

@MainActor
private final class ViewerController: NSObject, NSToolbarDelegate, NSMenuItemValidation, NSMenuDelegate {
    private weak var window: NSWindow?
    private weak var keyboard: ViewerKeyboardInput?
    private let controls: AndroidControls
    private let feedback: ViewerFeedback
    private let shell: ChassisView
    private var chassis: ChassisPanel?
    private var crown: NSTitlebarAccessoryViewController?
    private var showFrame: Bool
    private var fullScreen = false
    private var macTextPanel: MacTextInputPanel?
    private var unpinnedLevel: NSWindow.Level?
    private static let controlsItem = NSToolbarItem.Identifier("mirror.controls")
    private static let keyboardItem = NSToolbarItem.Identifier("mirror.keyboard")
    private static let pinItem = NSToolbarItem.Identifier("mirror.pin")
    private static let screenItem = NSToolbarItem.Identifier("mirror.screenPower")
    private let keyboardMenu = NSMenu(title: "Keyboard")
    private let controlsMenu = NSMenu(title: "Mac Controls")
    private let screenMenu = NSMenu(title: "Phone Screen")
    private var lastScreenRequest: String?
    private var polling: Task<Void, Never>?
    private var posture = PhonePosture.unknown
    private var resizePanelInches: CGSize?
    private let scaleKey: String?
    private let panelInches: CGSize?

    init(window: NSWindow, controls: AndroidControls, keyboard: ViewerKeyboardInput?, feedback: ViewerFeedback) {
        self.window = window
        self.controls = controls
        self.keyboard = keyboard
        self.feedback = feedback
        let env = ProcessInfo.processInfo.environment
        let model = env["ADB_MIRROR_MODEL"] ?? window.title
        scaleKey = env["ADB_MIRROR_SCALE_KEY"]
        if let w = env["ADB_MIRROR_PANEL_INCHES"].flatMap(Double.init),
           let h = env["ADB_MIRROR_PANEL_HEIGHT_INCHES"].flatMap(Double.init),
           w.isFinite, h.isFinite, w > 0, h > 0 {
            panelInches = CGSize(width: w, height: h)
        } else { panelInches = nil }
        let style = env["ADB_MIRROR_FRAME"]
        let silhouette = style.flatMap(DeviceSilhouette.init(rawValue:))
        self.showFrame = style == "auto" || silhouette != nil
        self.shell = ChassisView(silhouette: silhouette ?? DeviceSilhouette(model: model))
        super.init()
        keyboard?.makeControlsMenu = { [weak self] in
            let menu = NSMenu(title: "Mac Controls")
            self?.populateControlsMenu(menu)
            return menu
        }
    }

    func install() {
        guard let window else { return }
        let initialVideoSize = window.contentView?.bounds.size
        let initialTop = window.frame.maxY
        let bar = NSToolbar(identifier: "Mirror.Device.Toolbar")
        bar.delegate = self
        bar.displayMode = .iconOnly
        bar.allowsUserCustomization = false
        window.toolbarStyle = .unifiedCompact
        window.toolbar = bar
        shell.send = { [weak self] in self?.send($0) }
        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeScreenNotification] {
            center.addObserver(self, selector: #selector(syncGeometry), name: name, object: window)
        }
        for name in [NSWindow.willEnterFullScreenNotification, NSWindow.willMiniaturizeNotification] {
            center.addObserver(self, selector: #selector(hideChassis(_:)), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(restoreChassis), name: NSWindow.didExitFullScreenNotification, object: window)
        if scaleKey != nil {
            center.addObserver(self, selector: #selector(beginScaleResize), name: NSWindow.willStartLiveResizeNotification, object: window)
            center.addObserver(self, selector: #selector(saveResizeScale), name: NSWindow.didEndLiveResizeNotification, object: window)
        }
        applyFrame()
        if let size = initialVideoSize, size.width > 0, size.height > 0 {
            // Adding a toolbar removes screen area from the original SDL layout.
            // Keep the original video aspect ratio, including on a small Mac display.
            let decorations = window.frame.height - (window.contentView?.bounds.height ?? size.height)
            let available = (window.screen?.visibleFrame.height ?? (size.height + decorations)) - decorations - ChromeMetrics.bottom
            let scale = min(1, max(1, available) / size.height)
            let desired = NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            window.setContentSize(desired)
            var frame = window.frame
            frame.origin.y = min(initialTop, window.screen?.visibleFrame.maxY ?? initialTop) - frame.height
            if let visible = window.screen?.visibleFrame { frame.origin.y = max(visible.minY + ChromeMetrics.bottom, frame.origin.y) }
            window.setFrame(frame, display: true)
            syncGeometry()
        }
        polling = Task { [weak self, controls] in
            while !Task.isCancelled {
                if let state = try? await controls.posture() {
                    guard !Task.isCancelled else { return }
                    self?.update(state)
                }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    @objc private func beginScaleResize() {
        guard !fullScreen, let panelInches, let size = window?.contentView?.bounds.size else { return }
        // SDL transposes its content window when Android rotates. Take the orientation
        // before the drag so a wide letterbox added by the user does not turn the phone.
        if (size.width > size.height) == (panelInches.width > panelInches.height) {
            resizePanelInches = panelInches
        } else {
            resizePanelInches = CGSize(width: panelInches.height, height: panelInches.width)
        }
    }

    @objc private func saveResizeScale() {
        defer { resizePanelInches = nil }
        guard !fullScreen, let panel = resizePanelInches, let key = scaleKey,
              let size = window?.contentView?.bounds.size else { return }
        let scale = min(size.width / panel.width, size.height / panel.height)
        guard scale.isFinite, scale > 0 else { return }
        let defaults = UserDefaults(suiteName: "local.adbmirror.mac")
        defaults?.set(Double(scale), forKey: key)
        defaults?.synchronize()
    }

    func uninstall() {
        macTextPanel?.endViewerSession()
        macTextPanel = nil
        polling?.cancel()
        feedback.clear()
        NotificationCenter.default.removeObserver(self)
        if let chassis { window?.removeChildWindow(chassis); chassis.orderOut(nil) }
        self.chassis = nil
    }

    private func update(_ next: PhonePosture) {
        guard posture != next else { return }
        posture = next
        shell.posture = next
        switch next {
        case .folded: window?.subtitle = "Folded"
        case .halfOpen: window?.subtitle = "Partially folded"
        case .unfolded: window?.subtitle = "Unfolded"
        case .unknown: window?.subtitle = ""
        }
    }

    @objc private func hideChassis(_ notification: Notification) {
        if notification.name == NSWindow.willEnterFullScreenNotification { fullScreen = true; crown?.isHidden = true }
        chassis?.orderOut(nil)
    }

    @objc private func restoreChassis() {
        fullScreen = false
        applyFrame()
    }

    private func applyFrame() {
        guard let window else { return }
        if showFrame && !fullScreen {
            if chassis == nil {
                let panel = ChassisPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hasShadow = true
                panel.isReleasedWhenClosed = false
                panel.hidesOnDeactivate = false
                panel.isExcludedFromWindowsMenu = true
                panel.setAccessibilityLabel("Device frame")
                panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
                panel.contentView = shell
                chassis = panel
            }
            if crown == nil {
                let controller = NSTitlebarAccessoryViewController()
                let view = ReceiverLip(frame: NSRect(x: 0, y: 0, width: window.frame.width, height: ChromeMetrics.top))
                view.heightAnchor.constraint(equalToConstant: ChromeMetrics.top).isActive = true
                controller.view = view
                controller.layoutAttribute = .bottom
                window.addTitlebarAccessoryViewController(controller)
                crown = controller
            }
            crown?.isHidden = false
            if let chassis, chassis.parent == nil { window.addChildWindow(chassis, ordered: .below) }
            syncGeometry()
        } else {
            crown?.isHidden = true
            if let chassis { if chassis.parent != nil { window.removeChildWindow(chassis) }; chassis.orderOut(nil) }
        }
    }

    @objc private func syncGeometry() {
        macTextPanel?.reposition()
        guard showFrame, !fullScreen, let window, window.isVisible, !window.isMiniaturized,
              let content = window.contentView, let chassis else { return }
        let video = window.convertToScreen(content.convert(content.bounds, to: nil))
        let width = shell.silhouette.rail + ChromeMetrics.sideReach
        let lipHeight = crown?.view.bounds.height ?? ChromeMetrics.top
        let body = NSRect(x: video.minX - width, y: video.minY - ChromeMetrics.bottom,
                          width: video.width + 2 * width, height: video.height + lipHeight + ChromeMetrics.bottom)
        if chassis.frame != body { chassis.setFrame(body, display: true); chassis.invalidateShadow() }
        if !chassis.isVisible { chassis.order(.below, relativeTo: window.windowNumber) }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.controlsItem] + NavigationItem.allCases.map(\.identifier) + [Self.keyboardItem, Self.pinItem, Self.screenItem]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.controlsItem {
            let item = toolbarMenu(id, menu: controlsMenu, symbol: "ellipsis.circle", help: ViewerKeyboardInput.controlsHelp)
            item.visibilityPriority = .high
            return item
        }
        if id == Self.keyboardItem {
            let help = [keyboard?.inputStatus, ViewerKeyboardInput.modeHelp].compactMap { $0 }.joined(separator: "\n")
            return toolbarMenu(id, menu: keyboardMenu, symbol: "keyboard", help: help)
        }
        if id == Self.pinItem {
            return toolbarButton(id, label: "Keep on Top", symbol: "pin", action: #selector(togglePin))
        }
        if id == Self.screenItem {
            return toolbarMenu(id, menu: screenMenu, symbol: "display", help: "Ask Android to turn its screen off or on while mirroring.")
        }
        guard let action = NavigationItem.allCases.first(where: { $0.identifier == id }) else { return nil }
        let symbol = action == .frame && showFrame ? "iphone.radiowaves.left.and.right" : action.symbol
        let item = toolbarButton(id, label: action.label, symbol: symbol, action: #selector(performNavigation(_:)))
        if action == .frame {
            item.toolTip = showFrame ? "Hide Phone Frame" : "Show Phone Frame"
            item.visibilityPriority = .low
        }
        item.menuFormRepresentation = navigationMenuItem(action)
        return item
    }

    private func toolbarMenu(_ id: NSToolbarItem.Identifier, menu: NSMenu, symbol: String, help: String) -> NSMenuToolbarItem {
        let item = NSMenuToolbarItem(itemIdentifier: id)
        item.label = menu.title
        item.toolTip = help
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: menu.title)
        menu.delegate = self
        menuNeedsUpdate(menu)
        item.menu = menu
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        switch menu {
        case controlsMenu: populateControlsMenu(menu)
        case keyboardMenu: populateKeyboardMenu(menu)
        case screenMenu: populateScreenMenu(menu)
        default: break
        }
    }

    private func populateControlsMenu(_ menu: NSMenu) {
        for item in NavigationItem.allCases { menu.addItem(navigationMenuItem(item)) }
        menu.addItem(.separator())
        for (label, control) in [("Volume Up", PhoneControl.volumeUp), ("Volume Down", .volumeDown), ("Power", .power)] {
            let item = menuAction(label, action: #selector(sendSideButton(_:)))
            item.representedObject = control.rawValue
            menu.addItem(item)
        }
        let screenMenu = NSMenu(title: "Phone Screen")
        populateScreenMenu(screenMenu)
        let screen = NSMenuItem()
        screen.title = screenMenu.title
        screen.submenu = screenMenu
        menu.addItem(screen)
        menu.addItem(menuAction("Keep on Top", action: #selector(togglePin)))
        menu.addItem(.separator())
        let keyboardMenu = NSMenu(title: "Keyboard")
        populateKeyboardMenu(keyboardMenu)
        let input = NSMenuItem()
        input.title = keyboardMenu.title
        input.submenu = keyboardMenu
        menu.addItem(input)
        let close = menuAction("Close Mirror Window", action: #selector(closeMirror))
        close.keyEquivalent = "q"
        menu.addItem(close)
    }

    private func populateKeyboardMenu(_ menu: NSMenu) {
        if let keyboard { keyboard.populateKeyboardMenu(menu) }
        menu.addItem(menuAction("Open Typing Panel…", action: #selector(showMacTextInput)))
    }

    private func populateScreenMenu(_ menu: NSMenu) {
        menu.addItem(menuAction("Turn Phone Screen Off", action: #selector(turnScreenOff)))
        menu.addItem(menuAction("Turn Phone Screen On", action: #selector(turnScreenOn)))
        if let lastScreenRequest {
            menu.addItem(.separator())
            menu.addItem(withTitle: lastScreenRequest, action: nil, keyEquivalent: "")
        }
    }

    func presentControls() {
        guard let content = window?.contentView else { return }
        let menu = NSMenu(title: "Mac Controls")
        populateControlsMenu(menu)
        let top = content.isFlipped ? content.bounds.minY : content.bounds.maxY
        menu.popUp(positioning: nil, at: NSPoint(x: content.bounds.midX, y: top), in: content)
    }

    private func toolbarButton(_ id: NSToolbarItem.Identifier, label: String,
                               symbol: String, action: Selector) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = label
        item.toolTip = label
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        item.target = self
        item.action = action
        item.menuFormRepresentation = menuAction(label, action: action)
        return item
    }

    private func menuAction(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(performNavigationMenuItem(_:)), item.representedObject as? String == NavigationItem.frame.rawValue {
            item.state = showFrame ? .on : .off
        }
        if item.action == #selector(togglePin) { item.state = unpinnedLevel == nil ? .off : .on }
        return true
    }

    private func navigationMenuItem(_ action: NavigationItem) -> NSMenuItem {
        let menu = menuAction(action.label, action: #selector(performNavigationMenuItem(_:)))
        menu.representedObject = action.rawValue
        return menu
    }

    @objc private func closeMirror() { window?.performClose(nil) }

    @objc private func showMacTextInput() {
        guard let window else { return }
        if macTextPanel == nil { macTextPanel = MacTextInputPanel(viewer: window, feedback: feedback) }
        guard let macTextPanel else {
            feedback.present("The typing panel is unavailable for this mirror session.")
            return
        }
        macTextPanel.focusEditor()
    }

    @objc private func togglePin() {
        guard let window else { return }
        let pinned: Bool
        if let unpinnedLevel {
            window.level = unpinnedLevel
            self.unpinnedLevel = nil
            pinned = false
        } else {
            unpinnedLevel = window.level
            window.level = .floating
            pinned = true
        }
        let item = window.toolbar?.items.first { $0.itemIdentifier == Self.pinItem }
        let label = pinned ? "Stop Keeping on Top" : "Keep on Top"
        item?.label = label
        item?.toolTip = label
        item?.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: label)
        item?.menuFormRepresentation?.title = label
    }

    @objc private func turnScreenOff() { setPhoneScreenPower(false) }
    @objc private func turnScreenOn() { setPhoneScreenPower(true) }

    private func setPhoneScreenPower(_ on: Bool) {
        guard setMirrorScreenPower(on) else {
            lastScreenRequest = nil
            feedback.present("The mirror could not request a phone screen power change.")
            return
        }
        let status = on ? "Screen on request sent" : "Screen off request sent"
        lastScreenRequest = status
        if let window {
            NSAccessibility.post(element: window, notification: .announcementRequested,
                                 userInfo: [.announcement: status, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
    }

    @objc private func performNavigationMenuItem(_ item: NSMenuItem) {
        if let name = item.representedObject as? String, let action = NavigationItem(rawValue: name) { perform(action) }
    }

    @objc private func performNavigation(_ item: NSToolbarItem) {
        if let action = NavigationItem.allCases.first(where: { $0.identifier == item.itemIdentifier }) { perform(action) }
    }

    @objc private func sendSideButton(_ item: NSMenuItem) {
        if let rawValue = item.representedObject as? String, let control = PhoneControl(rawValue: rawValue) { send(control) }
    }

    private func perform(_ item: NavigationItem) {
        if let action = item.action { send(action) }
        else {
            showFrame.toggle()
            applyFrame()
            let toolbarItem = window?.toolbar?.items.first { $0.itemIdentifier == item.identifier }
            let label = showFrame ? "Hide Phone Frame" : "Show Phone Frame"
            toolbarItem?.toolTip = label
            toolbarItem?.image = NSImage(systemSymbolName: showFrame ? "iphone.radiowaves.left.and.right" : item.symbol,
                                         accessibilityDescription: label)
        }
    }

    private func send(_ command: PhoneControl) {
        Task { [weak self, controls] in
            do { try await controls.send(command) }
            catch { self?.feedback.present("Android did not complete the command", detail: error.localizedDescription) }
        }
    }
}

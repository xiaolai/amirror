import AppKit

private enum NavigationItem: String, CaseIterable {
    case back, home, recents, rotate

    var label: String {
        switch self {
        case .back: "Back"
        case .home: "Home"
        case .recents: "Overview"
        case .rotate: "Rotate"
        }
    }

    var symbol: String {
        switch self {
        case .back: "chevron.backward"
        case .home: "house"
        case .recents: "rectangle.on.rectangle"
        case .rotate: "rotate.right"
        }
    }

    var action: PhoneControl {
        switch self {
        case .back: .back
        case .home: .home
        case .recents: .recents
        case .rotate: .rotate
        }
    }

    var identifier: NSToolbarItem.Identifier { NSToolbarItem.Identifier("mirror." + rawValue) }
}

@MainActor
protocol ViewerTextPanel: AnyObject {
    func focusEditor()
    func reposition()
    func endViewerSession()
}

@MainActor
final class ViewerController: NSObject, NSToolbarDelegate, NSToolbarItemValidation, NSMenuItemValidation, NSMenuDelegate {
    enum ClipboardAction: Sendable {
        case copyMacText
        case pasteMacText
        case copyMacImage
        case getPhoneClipboard
    }

    struct ZoomControls {
        let zoomIn: () -> Void
        let zoomOut: () -> Void
        let actualSize: () -> Void
        let fitWindow: () -> Void
        let canZoomIn: () -> Bool
        let canZoomOut: () -> Bool
        let canReset: () -> Bool
    }

    struct Keyboard {
        let help: () -> String
        let modeBadge: () -> String
        let observeMode: (@escaping () -> Void) -> Void
        let populateMenu: (NSMenu) -> Void
        let makeTextPanel: (NSWindow, ViewerFeedback) -> (any ViewerTextPanel)?

        init(help: @escaping () -> String,
             modeBadge: @escaping () -> String = { "Mac IME" },
             observeMode: @escaping (@escaping () -> Void) -> Void = { _ in },
             populateMenu: @escaping (NSMenu) -> Void,
             makeTextPanel: @escaping (NSWindow, ViewerFeedback) -> (any ViewerTextPanel)?) {
            self.help = help
            self.modeBadge = modeBadge
            self.observeMode = observeMode
            self.populateMenu = populateMenu
            self.makeTextPanel = makeTextPanel
        }
    }

    struct FoldScale {
        let key: String
        let panelInches: CGSize
    }

    static let controlsHelp = "Open Mac controls with Shift-Command-K."

    private static let sideControls: [(String, PhoneControl)] = [
        ("All Apps", .allApps),
        ("Volume Up", .volumeUp),
        ("Volume Down", .volumeDown),
        ("Power", .power),
    ]

    private weak var window: NSWindow?
    private let feedback: ViewerFeedback
    private let supportedControls: Set<PhoneControl>
    private let sendControl: @MainActor (PhoneControl) async throws -> Void
    private let readPosture: (@MainActor () async throws -> PhonePosture)?
    private let setScreenPower: ((Bool) -> Bool)?
    private let keyboard: Keyboard?
    private let foldScale: FoldScale?
    private let switchToADB: (() -> Void)?
    private let onScreenshot: (() -> Void)?
    private let onClipboard: ((ClipboardAction) -> Void)?
    private let zoom: ZoomControls?
    private var fullScreen = false
    private var macTextPanel: (any ViewerTextPanel)?
    private var unpinnedLevel: NSWindow.Level?
    private static let controlsItem = NSToolbarItem.Identifier("mirror.controls")
    private static let zoomGroupItem = NSToolbarItem.Identifier("mirror.zoomGroup")
    private static let zoomOutItem = NSToolbarItem.Identifier("mirror.zoomOut")
    private static let zoomInItem = NSToolbarItem.Identifier("mirror.zoomIn")
    private static let keyboardItem = NSToolbarItem.Identifier("mirror.keyboard")
    private static let clipboardItem = NSToolbarItem.Identifier("mirror.clipboard")
    private static let screenshotItem = NSToolbarItem.Identifier("mirror.screenshot")
    private static let pinItem = NSToolbarItem.Identifier("mirror.pin")
    private static let screenItem = NSToolbarItem.Identifier("mirror.screenPower")
    private let keyboardMenu = NSMenu(title: "Keyboard")
    private let clipboardMenu = NSMenu(title: "Clipboard")
    private let controlsMenu = NSMenu(title: "Mac Controls")
    private let screenMenu = NSMenu(title: "Phone Screen")
    private var lastScreenRequest: String?
    private var polling: Task<Void, Never>?
    private var posture = PhonePosture.unknown
    private var resizePanelInches: CGSize?
    var onChromeChanged: (() -> Void)?
    private var navigationItems: [NavigationItem] {
        NavigationItem.allCases.filter { supportedControls.contains($0.action) }
    }

    init(window: NSWindow, feedback: ViewerFeedback,
         supportedControls: Set<PhoneControl>, sendControl: @escaping @MainActor (PhoneControl) async throws -> Void,
         readPosture: (@MainActor () async throws -> PhonePosture)? = nil,
         setScreenPower: ((Bool) -> Bool)? = nil, keyboard: Keyboard? = nil, foldScale: FoldScale? = nil,
         switchToADB: (() -> Void)? = nil,
         onScreenshot: (() -> Void)? = nil,
         onClipboard: ((ClipboardAction) -> Void)? = nil,
         zoom: ZoomControls? = nil) {
        self.window = window
        self.feedback = feedback
        self.supportedControls = supportedControls
        self.sendControl = sendControl
        self.readPosture = readPosture
        self.setScreenPower = setScreenPower
        self.keyboard = keyboard
        self.foldScale = foldScale
        self.switchToADB = switchToADB
        self.onScreenshot = onScreenshot
        self.onClipboard = onClipboard
        self.zoom = zoom
        self.fullScreen = window.styleMask.contains(.fullScreen)
        if window.level == .floating { self.unpinnedLevel = .normal }
        super.init()
    }

    func install(adjustInitialSize: Bool = false) {
        guard let window else { return }
        let bar = NSToolbar(identifier: "Mirror.Device.Toolbar")
        bar.delegate = self
        bar.displayMode = .iconOnly
        bar.allowsUserCustomization = false
        window.toolbarStyle = .unifiedCompact
        window.toolbar = bar
        keyboard?.observeMode { [weak self] in self?.updateInputIndicator() }
        updateInputIndicator()

        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification, NSWindow.didChangeScreenNotification] {
            center.addObserver(self, selector: #selector(syncPanelPosition), name: name, object: window)
        }
        center.addObserver(self, selector: #selector(enteredFullScreen), name: NSWindow.willEnterFullScreenNotification, object: window)
        center.addObserver(self, selector: #selector(exitedFullScreen), name: NSWindow.didExitFullScreenNotification, object: window)
        if foldScale != nil {
            center.addObserver(self, selector: #selector(beginScaleResize), name: NSWindow.willStartLiveResizeNotification, object: window)
            center.addObserver(self, selector: #selector(saveResizeScale), name: NSWindow.didEndLiveResizeNotification, object: window)
        }
        guard let readPosture else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                if let state = try? await readPosture() {
                    guard !Task.isCancelled else { return }
                    self?.update(state)
                }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    var menuControls: Set<PhoneControl> { supportedControls }
    var canCaptureScreenshot: Bool { onScreenshot != nil }
    var canSetScreenPower: Bool { setScreenPower != nil }
    var keepsOnTop: Bool { unpinnedLevel != nil }
    var hasFoldScale: Bool { foldScale != nil }

    func performShortcutControl(_ control: PhoneControl) -> Bool {
        guard supportedControls.contains(control) else { return false }
        send(control)
        return true
    }

    func performMenuScreenshot() -> Bool {
        guard let onScreenshot else { return false }
        onScreenshot()
        return true
    }

    func performMenuScreenPower(_ on: Bool) -> Bool {
        guard setScreenPower != nil else { return false }
        setPhoneScreenPower(on)
        return true
    }

    func performMenuTogglePin() {
        togglePin()
    }

    @objc private func syncPanelPosition() {
        macTextPanel?.reposition()
    }

    @objc private func enteredFullScreen() { fullScreen = true }
    @objc private func exitedFullScreen() { fullScreen = false }

    @objc private func beginScaleResize() {
        guard !fullScreen, let panelInches = foldScale?.panelInches, let size = window?.contentView?.bounds.size else { return }
        if (size.width > size.height) == (panelInches.width > panelInches.height) {
            resizePanelInches = panelInches
        } else {
            resizePanelInches = CGSize(width: panelInches.height, height: panelInches.width)
        }
    }

    @objc private func saveResizeScale() {
        defer { resizePanelInches = nil }
        guard !fullScreen, let panel = resizePanelInches, let key = foldScale?.key,
              let size = window?.contentView?.bounds.size else { return }
        let scale = min(size.width / panel.width, size.height / panel.height)
        guard scale.isFinite, scale > 0 else { return }
        UserDefaults.standard.set(Double(scale), forKey: key)
    }

    func saveCurrentFoldScale() {
        guard !fullScreen, let foldScale, let size = window?.contentView?.bounds.size else { return }
        let panel = (size.width > size.height) == (foldScale.panelInches.width > foldScale.panelInches.height)
            ? foldScale.panelInches
            : CGSize(width: foldScale.panelInches.height, height: foldScale.panelInches.width)
        let scale = min(size.width / panel.width, size.height / panel.height)
        guard scale.isFinite, scale > 0 else { return }
        UserDefaults.standard.set(Double(scale), forKey: foldScale.key)
    }

    func uninstall() {
        macTextPanel?.endViewerSession()
        macTextPanel = nil
        polling?.cancel()
        feedback.clear()
        NotificationCenter.default.removeObserver(self)
    }

    private func update(_ next: PhonePosture) {
        guard posture != next else { return }
        posture = next
        updateInputIndicator()
    }

    private func updateInputIndicator() {
        let postureText: String? = switch posture {
        case .folded: "Folded"
        case .halfOpen: "Partially folded"
        case .unfolded: "Unfolded"
        case .unknown: nil
        }
        let modeText = keyboard?.modeBadge()
        window?.subtitle = [postureText, modeText].compactMap { $0 }.joined(separator: " · ")
        if let item = window?.toolbar?.items.first(where: { $0.itemIdentifier == Self.keyboardItem }),
           let modeText, let keyboard {
            item.label = modeText
            item.toolTip = "\(modeText)\n\(keyboard.help())"
        }
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var items = [Self.controlsItem]
        if zoom != nil { items.append(Self.zoomGroupItem) }
        items.append(contentsOf: navigationItems.map(\.identifier))
        if onClipboard != nil { items.append(Self.clipboardItem) }
        if onScreenshot != nil { items.append(Self.screenshotItem) }
        if keyboard != nil { items.append(Self.keyboardItem) }
        items.append(Self.pinItem)
        if setScreenPower != nil { items.append(Self.screenItem) }
        return items
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        if id == Self.controlsItem {
            let item = toolbarMenu(id, menu: controlsMenu, symbol: "ellipsis.circle", help: Self.controlsHelp)
            item.visibilityPriority = .standard
            return item
        }
        if id == Self.zoomGroupItem, let zoom {
            let outItem = toolbarButton(Self.zoomOutItem, label: "Shrink Window",
                                        symbol: "minus.magnifyingglass", action: #selector(performZoomOut))
            outItem.toolTip = "Shrink Window (⌘-)"
            outItem.isEnabled = zoom.canZoomOut()

            let inItem = toolbarButton(Self.zoomInItem, label: "Enlarge Window",
                                       symbol: "plus.magnifyingglass", action: #selector(performZoomIn))
            inItem.toolTip = "Enlarge Window (⌘+)"
            inItem.isEnabled = zoom.canZoomIn()

            let group = NSToolbarItemGroup(itemIdentifier: id)
            group.label = "Zoom"
            group.controlRepresentation = .automatic
            group.selectionMode = .momentary
            group.subitems = [outItem, inItem]
            group.visibilityPriority = .high
            return group
        }
        if id == Self.clipboardItem, onClipboard != nil {
            let item = toolbarMenu(id, menu: clipboardMenu, symbol: "doc.on.clipboard", help: "Clipboard actions")
            item.visibilityPriority = .standard
            return item
        }
        if id == Self.screenshotItem, onScreenshot != nil {
            let item = toolbarButton(id, label: "Screenshot", symbol: "camera", action: #selector(takeScreenshot))
            item.visibilityPriority = .standard
            return item
        }
        if id == Self.keyboardItem, let keyboard {
            let modeText = keyboard.modeBadge()
            let item = toolbarMenu(id, menu: keyboardMenu, symbol: "keyboard", help: "\(modeText)\n\(keyboard.help())")
            item.label = modeText
            item.visibilityPriority = .low
            return item
        }
        if id == Self.pinItem {
            let pinned = unpinnedLevel != nil
            let item = toolbarButton(id, label: pinned ? "Stop Keeping on Top" : "Keep on Top",
                                     symbol: pinned ? "pin.fill" : "pin", action: #selector(togglePin))
            item.visibilityPriority = .low
            return item
        }
        if id == Self.screenItem, setScreenPower != nil {
            let item = toolbarMenu(id, menu: screenMenu, symbol: "display", help: "Turn Android screen off or on while mirroring.")
            item.visibilityPriority = .low
            return item
        }
        guard let action = navigationItems.first(where: { $0.identifier == id }) else { return nil }
        let item = toolbarButton(id, label: action.label, symbol: action.symbol, action: #selector(performNavigation(_:)))
        item.visibilityPriority = .standard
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
        case clipboardMenu: populateClipboardMenu(menu)
        case screenMenu: populateScreenMenu(menu)
        default: break
        }
    }

    func makeControlsMenu() -> NSMenu {
        let menu = NSMenu(title: "Mac Controls")
        populateControlsMenu(menu)
        return menu
    }

    private func populateControlsMenu(_ menu: NSMenu) {
        for item in navigationItems { menu.addItem(navigationMenuItem(item)) }
        if !navigationItems.isEmpty { menu.addItem(.separator()) }
        for (label, control) in Self.sideControls where supportedControls.contains(control) {
            let item = menuAction(label, action: #selector(sendSideButton(_:)))
            item.representedObject = control.rawValue
            menu.addItem(item)
        }
        if onScreenshot != nil {
            menu.addItem(menuAction("Save Screenshot…", action: #selector(takeScreenshot)))
        }
        if onClipboard != nil {
            let clipSubmenu = NSMenu(title: "Clipboard")
            populateClipboardMenu(clipSubmenu)
            let clipItem = NSMenuItem()
            clipItem.title = clipSubmenu.title
            clipItem.submenu = clipSubmenu
            menu.addItem(clipItem)
        }
        if setScreenPower != nil {
            let screenMenu = NSMenu(title: "Phone Screen")
            populateScreenMenu(screenMenu)
            let screen = NSMenuItem()
            screen.title = screenMenu.title
            screen.submenu = screenMenu
            menu.addItem(screen)
        }
        menu.addItem(menuAction("Keep on Top", action: #selector(togglePin)))
        if zoom != nil {
            menu.addItem(.separator())
            let zoomIn = menuAction("Enlarge Window", action: #selector(performZoomIn))
            zoomIn.keyEquivalent = "+"
            menu.addItem(zoomIn)
            let zoomOut = menuAction("Shrink Window", action: #selector(performZoomOut))
            zoomOut.keyEquivalent = "-"
            menu.addItem(zoomOut)
            let actualSize = menuAction("Actual Size", action: #selector(performActualSize))
            actualSize.keyEquivalent = "0"
            menu.addItem(actualSize)
            menu.addItem(menuAction("Fit Window", action: #selector(performFitWindow)))
        }
        menu.addItem(.separator())
        if keyboard != nil {
            let keyboardMenu = NSMenu(title: "Keyboard")
            populateKeyboardMenu(keyboardMenu)
            let input = NSMenuItem()
            input.title = keyboardMenu.title
            input.submenu = keyboardMenu
            menu.addItem(input)
        }
        if switchToADB != nil { menu.addItem(menuAction("Switch to ADB", action: #selector(useADB))) }
        let close = menuAction("Close Mirror Window", action: #selector(closeMirror))
        close.keyEquivalent = "w"
        menu.addItem(close)
    }

    private func populateClipboardMenu(_ menu: NSMenu) {
        menu.addItem(menuAction("Copy Mac Text to Phone", action: #selector(copyMacText)))
        menu.addItem(menuAction("Copy Mac Image to Phone", action: #selector(copyMacImage)))
        menu.addItem(.separator())
        menu.addItem(menuAction("Get Clipboard Content", action: #selector(getPhoneClipboard)))
    }

    private func populateKeyboardMenu(_ menu: NSMenu) {
        keyboard?.populateMenu(menu)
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
        let menu = makeControlsMenu()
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

    func refreshZoomControls() {
        guard let toolbar = window?.toolbar else { return }
        let flat = toolbar.items.flatMap { ($0 as? NSToolbarItemGroup)?.subitems ?? [$0] }
        for item in flat {
            if item.itemIdentifier == Self.zoomOutItem {
                item.isEnabled = zoom?.canZoomOut() ?? false
            } else if item.itemIdentifier == Self.zoomInItem {
                item.isEnabled = zoom?.canZoomIn() ?? false
            }
        }
        toolbar.validateVisibleItems()
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch item.itemIdentifier {
        case Self.zoomOutItem: zoom?.canZoomOut() ?? false
        case Self.zoomInItem: zoom?.canZoomIn() ?? false
        default: true
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(togglePin) { item.state = unpinnedLevel == nil ? .off : .on }
        if item.action == #selector(performZoomIn) { return zoom?.canZoomIn() ?? false }
        if item.action == #selector(performZoomOut) { return zoom?.canZoomOut() ?? false }
        if item.action == #selector(performActualSize) || item.action == #selector(performFitWindow) {
            return zoom?.canReset() ?? false
        }
        return true
    }

    private func navigationMenuItem(_ action: NavigationItem) -> NSMenuItem {
        let menu = menuAction(action.label, action: #selector(performNavigationMenuItem(_:)))
        menu.representedObject = action.rawValue
        return menu
    }

    @objc private func performZoomIn() { zoom?.zoomIn() }
    @objc private func performZoomOut() { zoom?.zoomOut() }
    @objc private func performActualSize() { zoom?.actualSize() }
    @objc private func performFitWindow() { zoom?.fitWindow() }
    @objc private func useADB() { switchToADB?() }
    @objc private func closeMirror() { window?.performClose(nil) }
    @objc private func takeScreenshot() { onScreenshot?() }
    @objc private func copyMacText() { onClipboard?(.copyMacText) }
    @objc private func copyMacImage() { onClipboard?(.copyMacImage) }
    @objc private func getPhoneClipboard() { onClipboard?(.getPhoneClipboard) }

    @objc private func showMacTextInput() {
        guard let window, let keyboard else { return }
        if macTextPanel == nil { macTextPanel = keyboard.makeTextPanel(window, feedback) }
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
        onChromeChanged?()
    }

    @objc private func turnScreenOff() { setPhoneScreenPower(false) }
    @objc private func turnScreenOn() { setPhoneScreenPower(true) }

    private func setPhoneScreenPower(_ on: Bool) {
        guard setScreenPower?(on) == true else {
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
        if let name = item.representedObject as? String, let action = NavigationItem(rawValue: name) { send(action.action) }
    }

    @objc private func performNavigation(_ item: NSToolbarItem) {
        if let action = NavigationItem.allCases.first(where: { $0.identifier == item.itemIdentifier }) { send(action.action) }
    }

    @objc private func sendSideButton(_ item: NSMenuItem) {
        if let rawValue = item.representedObject as? String, let control = PhoneControl(rawValue: rawValue) { send(control) }
    }

    private func send(_ command: PhoneControl) {
        guard supportedControls.contains(command) else { return }
        Task { [weak self, sendControl] in
            do { try await sendControl(command) }
            catch { self?.feedback.present("Android did not complete the command", detail: error.localizedDescription) }
        }
    }
}

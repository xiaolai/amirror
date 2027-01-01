import AppKit
import SwiftUI

@MainActor
final class AppDelegateState {
    static let shared = AppDelegateState()
    var keepRunningInTray: Bool = true
    var state: AppState?
    var onTerminate: (() -> Void)?
    var onOpenHelpWindow: (() -> Void)?
}

@MainActor
final class AmirrorAppDelegate: NSObject, NSApplicationDelegate {
    private var hubWindowController: HubWindowController?
    private var helpWindowController: HelpWindowController?
    private var observingWindows = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        if let menu = NSApp.mainMenu {
            MenuBarRepair.apply(to: menu, hasActiveMirror: false)
        }
        let state = AppDelegateState.shared.state ?? {
            let created = AppState(profilePath: AppState.defaultProfilePath())
            AppDelegateState.shared.state = created
            return created
        }()
        let hub = HubWindowController(state: state)
        hub.onVisibilityChange = { [weak self] closingWindow in
            self?.updateDockVisibility(excluding: closingWindow)
        }
        hubWindowController = hub
        state.onOpenHubWindow = { [weak self] in
            self?.hubWindowController?.showAndActivate()
        }
        AppDelegateState.shared.onOpenHelpWindow = { [weak self] in
            guard let self else { return }
            if self.helpWindowController == nil {
                self.helpWindowController = HelpWindowController(state: state)
            }
            self.helpWindowController?.showAndActivate()
        }
        state.onWindowVisibilityChanged = { [weak self] in
            self?.updateDockVisibility()
        }

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleWindowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification,
            object: nil
        )
        observingWindows = true

        state.performLaunchBootstrap()
    }

    @objc private func handleWindowWillClose(_ notification: Notification) {
        updateDockVisibility(excluding: notification.object as? NSWindow)
    }

    @objc private func handleWindowDidBecomeKey(_ notification: Notification) {
        updateDockVisibility()
        AppDelegateState.shared.state?.syncMenuBar()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag, let state = AppDelegateState.shared.state else { return true }
        switch state.decideReopenRoute() {
        case let .mirrorDevice(device):
            state.selectedDeviceId = device.id
            state.showOrStartMirroring(device)
        case .showHub, .stayInTray:
            state.openHubWindow()
        }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !AppDelegateState.shared.keepRunningInTray
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ActiveTransferGuard.shared.hasActiveTransfers else {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = SpinaStrings.tr("files_transfer_in_progress")
        alert.informativeText = SpinaStrings.tr("files_transfer_quit_hint")
        alert.addButton(withTitle: SpinaStrings.tr("common_keep_open"))
        alert.runModal()
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        if observingWindows {
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            observingWindows = false
        }
        AppDelegateState.shared.onTerminate?()
    }

    private func updateDockVisibility(excluding closingWindow: NSWindow? = nil) {
        let hubWindow = hubWindowController?.window
        let hasVisibleAppWindow = NSApp.windows.contains { window in
            guard window !== closingWindow else { return false }
            return Self.isAppContentWindow(window, hubWindow: hubWindow)
        }
        let targetPolicy: NSApplication.ActivationPolicy = hasVisibleAppWindow ? .regular : .accessory
        if NSApp.activationPolicy() != targetPolicy {
            NSApp.setActivationPolicy(targetPolicy)
        }
        AppDelegateState.shared.state?.dynamicDockIconController.handleActivationPolicyChange(to: targetPolicy)
    }

    private static func isAppContentWindow(_ window: NSWindow, hubWindow: NSWindow?) -> Bool {
        guard window.isVisible || window.isMiniaturized else { return false }
        if let hubWindow, window === hubWindow { return true }
        if window.windowController is MirrorWindowController { return true }
        let className = NSStringFromClass(type(of: window))
        if className.contains("StatusBar") || className.contains("MenuBarExtra") {
            return false
        }
        guard window.level == .normal, window.styleMask.contains(.titled) else { return false }
        let identifier = window.identifier?.rawValue ?? ""
        if window.title == SpinaStrings.tr("settings_window_title")
            || identifier.localizedCaseInsensitiveContains("settings") {
            return true
        }
        return window.canBecomeMain
    }
}

@main
struct AmirrorApp: App {
    @NSApplicationDelegateAdaptor(AmirrorAppDelegate.self) private var appDelegate
    private let state: AppState

    init() {
        let shared = AppState(profilePath: AppState.defaultProfilePath())
        AppDelegateState.shared.state = shared
        self.state = shared
        Task { @MainActor in
            if let menu = NSApp.mainMenu {
                MenuBarRepair.apply(to: menu, hasActiveMirror: false)
            }
        }
    }

    var body: some Scene {
        Settings {
            SettingsView(state: state)
                .navigationTitle(SpinaStrings.tr("settings_window_title"))
        }
        .defaultSize(
            width: AppleDesignTokens.settingsWidth,
            height: AppleDesignTokens.settingsHeight
        )
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .textFormatting) {}
            CommandGroup(replacing: .help) {
                Button(SpinaStrings.tr("menu_user_guide")) {
                    NSWorkspace.shared.open(AmirrorHelpLinks.userGuideURL)
                }
                Button("\(SpinaStrings.tr("help_title"))…") {
                    AppDelegateState.shared.onOpenHelpWindow?()
                }
                Divider()
                Button(SpinaStrings.tr("menu_export_diagnostics")) {
                    DiagnosticsExporter.exportWithSavePanel(state: state)
                }
            }
            CommandGroup(after: .appInfo) {
                Button(SpinaStrings.tr("menu_check_updates")) {
                    state.checkForUpdates()
                }
            }
            CommandGroup(after: .newItem) {
                Button("\(SpinaStrings.tr("action_pair_helper"))…") {
                    state.showCastSheet = true
                    state.openHubWindow()
                }
                .keyboardShortcut("k", modifiers: .command)
                Button(MenuCommandCatalog.title(.connectWireless)) {
                    state.handleMenuCommand(.connectWireless)
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                Button("\(SpinaStrings.tr("nav_apps"))…") {
                    state.showAppsSheet = true
                    state.openHubWindow()
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                Button("\(SpinaStrings.tr("nav_files"))…") {
                    state.showFilesSheet = true
                    state.openHubWindow()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                Divider()
                Button(MenuCommandCatalog.title(.reconnectDevice)) {
                    state.handleMenuCommand(.reconnectDevice)
                }
                .keyboardShortcut("r", modifiers: .command)
                Button(MenuCommandCatalog.title(.disconnectDevice)) {
                    state.handleMenuCommand(.disconnectDevice)
                }
            }
            CommandGroup(after: .toolbar) {
                Button(MenuCommandCatalog.title(.zoomIn)) { state.handleMenuCommand(.zoomIn) }
                    .keyboardShortcut("=", modifiers: .command)
                Button(MenuCommandCatalog.title(.zoomOut)) { state.handleMenuCommand(.zoomOut) }
                    .keyboardShortcut("-", modifiers: .command)
                Button(MenuCommandCatalog.title(.actualSize)) { state.handleMenuCommand(.actualSize) }
                    .keyboardShortcut("0", modifiers: .command)
                Button(MenuCommandCatalog.title(.fitWindow)) { state.handleMenuCommand(.fitWindow) }
                    .keyboardShortcut("9", modifiers: .command)
                Divider()
                Button(MenuCommandCatalog.title(.alwaysOnTop)) { state.handleMenuCommand(.alwaysOnTop) }
            }
            CommandMenu(MenuCommandCatalog.deviceMenu) {
                Button(MenuCommandCatalog.title(.back)) { state.handleMenuCommand(.back) }
                    .keyboardShortcut("[", modifiers: .command)
                Button(MenuCommandCatalog.title(.home)) { state.handleMenuCommand(.home) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Button(MenuCommandCatalog.title(.appSwitcher)) { state.handleMenuCommand(.appSwitcher) }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Divider()
                Button(MenuCommandCatalog.title(.expandNotifications)) { state.handleMenuCommand(.expandNotifications) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button(MenuCommandCatalog.title(.collapsePanels)) { state.handleMenuCommand(.collapsePanels) }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Divider()
                Button(MenuCommandCatalog.title(.volumeUp)) { state.handleMenuCommand(.volumeUp) }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                Button(MenuCommandCatalog.title(.volumeDown)) { state.handleMenuCommand(.volumeDown) }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                Button(MenuCommandCatalog.title(.volumeMute)) { state.handleMenuCommand(.volumeMute) }
                    .keyboardShortcut("m", modifiers: [.command, .control])
                Button(MenuCommandCatalog.title(.toggleWindowMute)) { state.handleMenuCommand(.toggleWindowMute) }
                    .keyboardShortcut("m", modifiers: [.command, .option])
                Button(MenuCommandCatalog.title(.powerLock)) { state.handleMenuCommand(.powerLock) }
                    .keyboardShortcut("p", modifiers: [.command, .control])
                Divider()
                Button(MenuCommandCatalog.title(.screenOff)) { state.handleMenuCommand(.screenOff) }
                Button(MenuCommandCatalog.title(.screenOn)) { state.handleMenuCommand(.screenOn) }
                Divider()
                Button(MenuCommandCatalog.title(.rotate)) { state.handleMenuCommand(.rotate) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button(MenuCommandCatalog.title(.screenshot)) { state.handleMenuCommand(.screenshot) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button(MenuCommandCatalog.title(.copyScreenshot)) { state.handleMenuCommand(.copyScreenshot) }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                Button(MenuCommandCatalog.title(.toggleRecording)) { state.handleMenuCommand(.toggleRecording) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Divider()
                Button(MenuCommandCatalog.title(.openPhoneCamera)) { state.handleMenuCommand(.openPhoneCamera) }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                Divider()
                Button(MenuCommandCatalog.title(.sendText)) { state.handleMenuCommand(.sendText) }
                Button(MenuCommandCatalog.title(.openUrlOnPhone)) { state.handleMenuCommand(.openUrlOnPhone) }
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                Button(MenuCommandCatalog.title(.getClipboard)) { state.handleMenuCommand(.getClipboard) }
                Button(SpinaStrings.tr("mirror_send_image_clipboard")) {
                    state.pushClipboardImageToFocusedOrSelectedDevice()
                }
            }
        }

        MenuBarExtra {
            MenuBarPanelView(state: state)
        } label: {
            if let menuBarImage = Self.cachedMenuBarTemplateImage {
                Image(nsImage: menuBarImage)
                    .accessibilityLabel("aMirror")
            } else {
                Image(systemName: "rectangle.on.rectangle")
                    .accessibilityLabel("aMirror")
            }
        }
        .menuBarExtraStyle(.window)
    }

    private static let cachedMenuBarTemplateImage: NSImage? = {
        guard let image = Bundle.main.image(forResource: "MenuBarIconTemplate") else {
            return nil
        }
        let copy = (image.copy() as? NSImage) ?? image
        copy.size = NSSize(
            width: AppleDesignTokens.menuBarIconSize,
            height: AppleDesignTokens.menuBarIconSize
        )
        copy.isTemplate = true
        return copy
    }()
}

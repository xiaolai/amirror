import AppKit
import SwiftUI

@MainActor
final class AppDelegateState {
    static let shared = AppDelegateState()
    var keepRunningInTray: Bool = SpinaDefaults.appKeepRunningInTray
    var onTerminate: (() -> Void)?
}

final class AmirrorAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !AppDelegateState.shared.keepRunningInTray
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ActiveTransferGuard.shared.hasActiveTransfers else {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "File Transfer in Progress"
        alert.informativeText = "Wait for active Android file transfers or Finder drag downloads to finish before quitting aMirror."
        alert.addButton(withTitle: "Keep Open")
        alert.runModal()
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppDelegateState.shared.onTerminate?()
        }
    }
}

@main
struct AmirrorApp: App {
    @NSApplicationDelegateAdaptor(AmirrorAppDelegate.self) private var appDelegate
    @State private var state = AppState()

    init() {
        Task { @MainActor in
            if let menu = NSApp.mainMenu {
                MenuBarRepair.apply(to: menu, hasActiveMirror: false)
            }
        }
    }

    var body: some Scene {
        Window("aMirror", id: "hub") {
            HubWindowView(state: state)
                .task {
                    state.startTrackingDevices()
                    applyInitialRouteIfRequested()
                }
                .onAppear {
                    AppDelegateState.shared.onTerminate = {
                        state.shutdownAllSessions()
                    }
                    MenuBarActions.shared.perform = { cmd in
                        state.handleMenuCommand(cmd)
                    }
                    state.syncMenuBar()
                }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(
            width: AppleDesignTokens.hubIdealWidth,
            height: AppleDesignTokens.hubIdealHeight
        )
        .commands {
            CommandGroup(replacing: .textFormatting) {}
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    state.checkForUpdates()
                }
            }
            CommandGroup(after: .newItem) {
                Button("Pair Helper…") {
                    state.showCastSheet = true
                }
                .keyboardShortcut("k", modifiers: .command)
                Button("Apps…") {
                    state.showAppsSheet = true
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                Button("Files…") {
                    state.showFilesSheet = true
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
                Button(MenuCommandCatalog.title(.screenOff)) { state.handleMenuCommand(.screenOff) }
                Button(MenuCommandCatalog.title(.screenOn)) { state.handleMenuCommand(.screenOn) }
                Divider()
                Button(MenuCommandCatalog.title(.rotate)) { state.handleMenuCommand(.rotate) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button(MenuCommandCatalog.title(.screenshot)) { state.handleMenuCommand(.screenshot) }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Button(MenuCommandCatalog.title(.sendText)) { state.handleMenuCommand(.sendText) }
                Button(MenuCommandCatalog.title(.getClipboard)) { state.handleMenuCommand(.getClipboard) }
                Button("Send Image Clipboard") {
                    state.pushClipboardImageToFocusedOrSelectedDevice()
                }
            }
        }

        Settings {
            SettingsView(state: state)
                .navigationTitle("aMirror Settings")
        }
        .windowResizability(.contentSize)

        MenuBarExtra("aMirror", systemImage: "rectangle.on.rectangle") {
            MenuBarPanelView(state: state)
        }
        .menuBarExtraStyle(.window)
    }

    @MainActor
    private func applyInitialRouteIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let route = env["AMIRROR_INITIAL_VIEW"], !route.isEmpty else { return }
        switch route {
        case "hub_no_inspector", "hub_inspector":
            NSApp.activate()
        case "apps":
            state.activeSheet = .apps
            NSApp.activate()
        case "files":
            state.activeSheet = .files
            NSApp.activate()
        case "cast":
            state.activeSheet = .cast
            NSApp.activate()
        case "mirror_cast":
            if let client = state.coreClient {
                let win = MirrorWindowController(title: "Pixel 10a", deviceSerial: "preview", displayId: 0, client: client)
                win.enterCastMode(title: "Pixel 10a")
                win.directHidKeyMode = state.directHidKeyMode
                win.showWindow(nil)
                NSApp.activate()
            }
        default:
            break
        }
    }
}

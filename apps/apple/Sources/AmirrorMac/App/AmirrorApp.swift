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
                }
                .onAppear {
                    AppDelegateState.shared.onTerminate = {
                        state.shutdownAllSessions()
                    }
                    MenuBarActions.shared.perform = { cmd in
                        state.handleMenuCommand(cmd)
                    }
                    if let menu = NSApp.mainMenu {
                        MenuBarRepair.apply(to: menu, hasActiveMirror: state.activeMirrorSerial != nil)
                    }
                }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(
            width: AppleDesignTokens.hubIdealWidth,
            height: AppleDesignTokens.hubIdealHeight
        )
        .commands {
            CommandGroup(replacing: .textFormatting) {}
            CommandGroup(after: .newItem) {
                Button(MenuCommandCatalog.title(.reconnectDevice)) {
                    state.handleMenuCommand(.reconnectDevice)
                }
                .keyboardShortcut("r", modifiers: .command)
                Button(MenuCommandCatalog.title(.disconnectDevice)) {
                    state.handleMenuCommand(.disconnectDevice)
                }
            }
            CommandMenu(MenuCommandCatalog.viewMenu) {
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
}

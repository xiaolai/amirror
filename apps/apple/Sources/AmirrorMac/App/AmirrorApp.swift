import AppKit
import SwiftUI

@main
struct AmirrorApp: App {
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
                .onAppear {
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
                Button(MenuCommandCatalog.title(.getClipboard)) { state.handleMenuCommand(.getClipboard) }
            }
        }

        Settings {
            SettingsView(state: state)
        }
        .windowResizability(.contentSize)

        MenuBarExtra("amirror", systemImage: "rectangle.on.rectangle") {
            MenuBarPanelView(state: state)
        }
        .menuBarExtraStyle(.window)
    }
}

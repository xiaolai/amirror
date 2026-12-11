import AppKit
import SwiftUI

@MainActor
struct AmirrorCommands: Commands {
    let sessions: MirrorSessions
    let updates: AppUpdates
    let quit: () -> Void
    @Environment(\.openWindow) private var openWindow

    private var mirror: MenuMirrorSnapshot? { sessions.menuMirrorSnapshot() }

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            UpdateMenu(updates: updates)
        }
        CommandGroup(replacing: .appTermination) {
            commandButton(.quit)
        }

        CommandGroup(replacing: .newItem) {
            commandButton(.devicesWindow)
            Divider()
            commandButton(.reconnectDevice)
            commandButton(.disconnectDevice)
        }
        CommandGroup(replacing: .saveItem) { EmptyView() }
        CommandGroup(replacing: .importExport) { EmptyView() }
        CommandGroup(replacing: .printItem) { EmptyView() }

        CommandGroup(after: .pasteboard) {
            commandButton(.copyMacText)
            commandButton(.pasteMacText)
            commandButton(.copyMacImage)
        }
        // Empty replacement leaves the Format menu title in the menu bar.
        // MenuBarRepair removes that title from NSApp.mainMenu.
        CommandGroup(replacing: .textFormatting) { EmptyView() }

        // `.windowSize` is the Window menu. Sidebar commands live in the View menu.
        CommandGroup(replacing: .sidebar) {
            commandButton(.zoomIn)
            commandButton(.zoomOut)
            commandButton(.actualSize)
            commandButton(.fitWindow)
            Toggle(MenuCommandCatalog.title(.alwaysOnTop), isOn: Binding(
                get: { mirror?.pinned == true },
                set: { _ in perform(.alwaysOnTop) }
            ))
            .disabled(!MenuCommandCatalog.isEnabled(.alwaysOnTop, mirror: mirror))
        }

        CommandMenu(MenuCommandCatalog.deviceMenu) {
            commandButton(.back)
            commandButton(.home)
            commandButton(.appSwitcher)
            commandButton(.allApps)
            Divider()
            commandButton(.volumeUp)
            commandButton(.volumeDown)
            commandButton(.power)
            Divider()
            commandButton(.screenOff)
            commandButton(.screenOn)
            Divider()
            commandButton(.rotate)
            commandButton(.screenshot)
        }

        CommandGroup(replacing: .help) {
            commandButton(.help)
        }
    }

    private func commandButton(_ id: MenuCommandID) -> some View {
        Button(MenuCommandCatalog.title(id)) { perform(id) }
            .menuCommandShortcut(id)
            .disabled(!MenuCommandCatalog.isEnabled(id, mirror: mirror))
    }

    private func perform(_ id: MenuCommandID) {
        guard let route = MenuCommandCatalog.route(id, mirror: mirror) else { return }
        switch route {
        case .system:
            break
        case .openDevices:
            NSApp.activate()
            openWindow(id: "devices")
        case .openHelp:
            openWindow(id: "help")
        case .checkForUpdates:
            updates.checkManually()
        case .quit:
            quit()
        case .reconnect:
            sessions.reconnectFocusedMirror()
        case .disconnect:
            sessions.disconnectFocusedMirror()
        case .clipboard(let action):
            sessions.sendFocusedClipboard(action)
        case .control(let raw):
            guard let control = PhoneControl(rawValue: raw) else { return }
            _ = sessions.sendFocusedControl(control)
        case .screenPower(let on):
            _ = sessions.setFocusedScreenPower(on)
        case .screenshot:
            sessions.captureFocusedMirror()
        case .resize(let mode):
            sessions.resizeFocusedMirror(mode)
        case .togglePin:
            sessions.toggleFocusedPin()
        }
    }
}

private extension View {
    @ViewBuilder
    func menuCommandShortcut(_ id: MenuCommandID) -> some View {
        if id == .zoomIn {
            // "+" is what the menu shows as ⌘+. Cmd+= is the same key without Shift and is
            // handled by MenuBarRepair because this shortcut does not match it.
            self.keyboardShortcut(KeyEquivalent("+"), modifiers: .command)
        } else if let shortcut = MenuCommandCatalog.shortcut(id), let character = shortcut.key.first {
            self.keyboardShortcut(KeyEquivalent(character), modifiers: eventModifiers(shortcut))
        } else {
            self
        }
    }
}

private func eventModifiers(_ shortcut: MenuShortcut) -> EventModifiers {
    var modifiers = EventModifiers()
    if shortcut.modifiers.contains(.command) { modifiers.insert(.command) }
    if shortcut.modifiers.contains(.shift) { modifiers.insert(.shift) }
    if shortcut.modifiers.contains(.option) { modifiers.insert(.option) }
    if shortcut.modifiers.contains(.control) { modifiers.insert(.control) }
    return modifiers
}

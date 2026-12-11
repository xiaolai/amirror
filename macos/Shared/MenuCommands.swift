import Foundation

/// Menu bar structure, shortcuts, and enablement. SwiftUI commands and the mirror
/// key router both read this catalog so a shortcut cannot be wired twice.
enum MenuCommandID: String, CaseIterable, Sendable {
    case about
    case settings
    case checkForUpdates
    case quit
    case devicesWindow
    case reconnectDevice
    case disconnectDevice
    case closeWindow
    case undo
    case redo
    case cut
    case copy
    case paste
    case selectAll
    case copyMacText
    case pasteMacText
    case copyMacImage
    case back
    case home
    case appSwitcher
    case allApps
    case volumeUp
    case volumeDown
    case power
    case screenOff
    case screenOn
    case rotate
    case screenshot
    case zoomIn
    case zoomOut
    case actualSize
    case fitWindow
    case alwaysOnTop
    case minimize
    case zoom
    case bringAllToFront
    case help
}

enum MenuCommandSource: String, Sendable {
    case system
    case custom
}

struct MenuShortcut: Equatable, Hashable, Sendable, CustomStringConvertible {
    enum Modifier: String, CaseIterable, Sendable {
        case command, shift, option, control
    }

    var key: String
    var modifiers: Set<Modifier>

    var description: String {
        let order: [Modifier] = [.control, .option, .shift, .command]
        return (order.filter { modifiers.contains($0) }.map(\.rawValue) + [key]).joined(separator: "+")
    }
}

struct MenuCommandSpec: Equatable, Identifiable, Sendable {
    var id: MenuCommandID
    var menu: String
    var title: String
    var shortcut: MenuShortcut?
    var source: MenuCommandSource
}

enum MenuResize: String, Equatable, Sendable {
    case zoomIn
    case zoomOut
    case actualSize
    case fit
}

enum MenuClipboardAction: String, Equatable, Sendable {
    case copyText
    case pasteText
    case copyImage
}

enum MenuCommandRoute: Equatable, Sendable {
    case system
    case openDevices
    case openHelp
    case checkForUpdates
    case quit
    case reconnect
    case disconnect
    case clipboard(MenuClipboardAction)
    case control(String)
    case screenPower(Bool)
    case screenshot
    case resize(MenuResize)
    case togglePin
}

struct MenuMirrorSnapshot: Equatable, Sendable {
    var controls: Set<String> = []
    var canScreenshot = false
    var canSetScreenPower = false
    var canResize = false
    var canZoomIn: Bool? = nil
    var canZoomOut: Bool? = nil
    var canPin = false
    var pinned = false
    var canReconnect = false
    var canDisconnect = false
    var canSendText = false
    var canSendImage = false
}

enum MenuCommandCatalog {
    static let appMenu = "amirror"
    static let fileMenu = "File"
    static let editMenu = "Edit"
    static let viewMenu = "View"
    static let deviceMenu = "Device"
    static let windowMenu = "Window"
    static let helpMenu = "Help"

    static let commands: [MenuCommandSpec] = [
        spec(.about, appMenu, "About amirror", nil, .system),
        spec(.settings, appMenu, "Settings…", MenuShortcut(key: ",", modifiers: [.command]), .system),
        spec(.checkForUpdates, appMenu, "Check for Updates…", nil, .custom),
        spec(.quit, appMenu, "Quit amirror", MenuShortcut(key: "q", modifiers: [.command]), .custom),

        spec(.devicesWindow, fileMenu, "Devices Window", MenuShortcut(key: "1", modifiers: [.command]), .custom),
        spec(.reconnectDevice, fileMenu, "Reconnect Device", MenuShortcut(key: "r", modifiers: [.command]), .custom),
        spec(.disconnectDevice, fileMenu, "Disconnect Device", MenuShortcut(key: "w", modifiers: [.command, .shift]), .custom),
        spec(.closeWindow, fileMenu, "Close", MenuShortcut(key: "w", modifiers: [.command]), .system),

        spec(.undo, editMenu, "Undo", MenuShortcut(key: "z", modifiers: [.command]), .system),
        spec(.redo, editMenu, "Redo", MenuShortcut(key: "z", modifiers: [.command, .shift]), .system),
        spec(.cut, editMenu, "Cut", MenuShortcut(key: "x", modifiers: [.command]), .system),
        spec(.copy, editMenu, "Copy", MenuShortcut(key: "c", modifiers: [.command]), .system),
        spec(.paste, editMenu, "Paste", MenuShortcut(key: "v", modifiers: [.command]), .system),
        spec(.selectAll, editMenu, "Select All", MenuShortcut(key: "a", modifiers: [.command]), .system),
        spec(.copyMacText, editMenu, "Copy Mac Text to Phone", nil, .custom),
        spec(.pasteMacText, editMenu, "Paste Mac Text on Phone", nil, .custom),
        spec(.copyMacImage, editMenu, "Copy Mac Image to Phone", nil, .custom),

        spec(.zoomIn, viewMenu, "Zoom In", MenuShortcut(key: "=", modifiers: [.command]), .custom),
        spec(.zoomOut, viewMenu, "Zoom Out", MenuShortcut(key: "-", modifiers: [.command]), .custom),
        spec(.actualSize, viewMenu, "Actual Size", MenuShortcut(key: "0", modifiers: [.command]), .custom),
        spec(.fitWindow, viewMenu, "Fit Window", nil, .custom),
        spec(.alwaysOnTop, viewMenu, "Always on Top", nil, .custom),

        spec(.back, deviceMenu, "Back", nil, .custom),
        spec(.home, deviceMenu, "Home", nil, .custom),
        spec(.appSwitcher, deviceMenu, "Recent Apps", nil, .custom),
        spec(.allApps, deviceMenu, "All Apps", nil, .custom),
        spec(.volumeUp, deviceMenu, "Volume Up", nil, .custom),
        spec(.volumeDown, deviceMenu, "Volume Down", nil, .custom),
        spec(.power, deviceMenu, "Power", nil, .custom),
        spec(.screenOff, deviceMenu, "Turn Phone Screen Off", nil, .custom),
        spec(.screenOn, deviceMenu, "Turn Phone Screen On", nil, .custom),
        spec(.rotate, deviceMenu, "Rotate Screen", nil, .custom),
        spec(.screenshot, deviceMenu, "Take Screenshot", MenuShortcut(key: "s", modifiers: [.command, .shift]), .custom),

        spec(.minimize, windowMenu, "Minimize", MenuShortcut(key: "m", modifiers: [.command]), .system),
        spec(.zoom, windowMenu, "Zoom", nil, .system),
        spec(.bringAllToFront, windowMenu, "Bring All to Front", nil, .system),

        spec(.help, helpMenu, "amirror Help", MenuShortcut(key: "/", modifiers: [.command, .shift]), .custom),
    ]

    /// Shortcuts owned by ViewerKeyboardInput, scrcpy, or the global clipboard hotkey.
    /// Custom menu items must not use them. Command-R is listed separately in
    /// `yieldedAndroidShortcuts` because Reconnect takes the standard reload key.
    static let viewerReserved: Set<MenuShortcut> = [
        MenuShortcut(key: "k", modifiers: [.command, .shift]),
        MenuShortcut(key: "k", modifiers: [.command]),
        MenuShortcut(key: "h", modifiers: [.command]),
        MenuShortcut(key: "f", modifiers: [.command]),
        MenuShortcut(key: "g", modifiers: [.command]),
        MenuShortcut(key: "o", modifiers: [.command]),
        MenuShortcut(key: "o", modifiers: [.command, .shift]),
        MenuShortcut(key: "b", modifiers: [.command]),
        MenuShortcut(key: "s", modifiers: [.command]),
        MenuShortcut(key: "p", modifiers: [.command]),
        MenuShortcut(key: "m", modifiers: [.command]),
        MenuShortcut(key: "n", modifiers: [.command]),
        MenuShortcut(key: "n", modifiers: [.command, .shift]),
        MenuShortcut(key: "c", modifiers: [.command]),
        MenuShortcut(key: "x", modifiers: [.command]),
        MenuShortcut(key: "v", modifiers: [.command]),
        MenuShortcut(key: "v", modifiers: [.command, .shift]),
        MenuShortcut(key: "v", modifiers: [.command, .option, .control]),
        MenuShortcut(key: "z", modifiers: [.command]),
        MenuShortcut(key: "z", modifiers: [.command, .shift]),
        MenuShortcut(key: "w", modifiers: [.option]),
    ]

    /// scrcpy rotate (Left Command-R) yields to File > Reconnect Device.
    static let yieldedAndroidShortcuts: Set<MenuShortcut> = [
        MenuShortcut(key: "r", modifiers: [.command]),
    ]

    static func spec(_ id: MenuCommandID) -> MenuCommandSpec? {
        commands.first { $0.id == id }
    }

    static func title(_ id: MenuCommandID) -> String {
        spec(id)?.title ?? id.rawValue
    }

    static func shortcut(_ id: MenuCommandID) -> MenuShortcut? {
        spec(id)?.shortcut
    }

    static func validate() -> [String] {
        var problems: [String] = []
        let ids = commands.map(\.id)
        if Set(ids).count != ids.count { problems.append("duplicate command id") }
        if Set(ids) != Set(MenuCommandID.allCases) { problems.append("catalog is missing a command") }
        for command in commands {
            if let shortcut = command.shortcut, shortcut.key.count != 1 || shortcut.key != shortcut.key.lowercased() {
                problems.append("\(command.id) shortcut key must be one lowercase character")
            }
        }
        let menus = menuOrder()
        let expected = [appMenu, fileMenu, editMenu, viewMenu, deviceMenu, windowMenu, helpMenu]
        if menus != expected { problems.append("menu order \(menus) != \(expected)") }
        problems.append(contentsOf: shortcutConflicts())
        for shortcut in yieldedAndroidShortcuts {
            if viewerReserved.contains(shortcut) {
                problems.append("yielded shortcut \(shortcut) is also reserved")
            }
            let owners = commands.filter { $0.source == .custom && $0.shortcut == shortcut }
            if owners.count != 1 {
                problems.append("yielded shortcut \(shortcut) must belong to one custom command")
            }
        }
        return problems
    }

    static func menuOrder() -> [String] {
        var seen: [String] = []
        for command in commands where !seen.contains(command.menu) {
            seen.append(command.menu)
        }
        return seen
    }

    static func shortcutConflicts() -> [String] {
        var seen: [MenuShortcut: MenuCommandID] = [:]
        var problems: [String] = []
        for command in commands {
            guard let shortcut = command.shortcut else { continue }
            if let other = seen[shortcut] {
                problems.append("\(command.id) duplicates \(other) on \(shortcut)")
            }
            seen[shortcut] = command.id
            if command.source == .custom, viewerReserved.contains(shortcut) {
                problems.append("\(command.id) uses reserved shortcut \(shortcut)")
            }
        }
        return problems
    }

    /// Command-key menu shortcuts that must reach AppKit while a mirror is key.
    /// Option and Control combinations stay with scrcpy (Option-W is Fit).
    /// Standard edit keys and Minimize stay with the viewer; a text field already
    /// receives them through ViewerKeyboardInput when it is first responder.
    static func shouldYieldToMenu(key: String?, command: Bool, shift: Bool, option: Bool, control: Bool) -> Bool {
        guard command, !option, !control, let key else { return false }
        let normalized = key.lowercased()
        guard normalized.count == 1 else { return false }
        // Cmd+= reports "=", Cmd++ reports "=" with shift (or "+"). Both stay on the Mac.
        if normalized == "=" || normalized == "+" { return true }
        let modifiers: Set<MenuShortcut.Modifier> = shift ? [.command, .shift] : [.command]
        let shortcut = MenuShortcut(key: normalized, modifiers: modifiers)
        return commands.contains { spec in
            guard spec.shortcut == shortcut else { return false }
            if spec.source == .custom { return true }
            return spec.id == .closeWindow || spec.id == .settings
        }
    }

    static func canReconnect(reconnecting: Bool, online: Bool, adbMirror: Bool, preparingOrRecording: Bool) -> Bool {
        if reconnecting { return true }
        return online && adbMirror && !preparingOrRecording
    }

    static func isEnabled(_ id: MenuCommandID, mirror: MenuMirrorSnapshot?) -> Bool {
        switch id {
        case .about, .settings, .checkForUpdates, .quit, .devicesWindow, .closeWindow, .help,
             .undo, .redo, .cut, .copy, .paste, .selectAll, .minimize, .zoom, .bringAllToFront:
            return true
        case .reconnectDevice:
            return mirror?.canReconnect == true
        case .disconnectDevice:
            return mirror?.canDisconnect == true
        case .copyMacText, .pasteMacText:
            return mirror?.canSendText == true
        case .copyMacImage:
            return mirror?.canSendImage == true
        case .screenshot:
            return mirror?.canScreenshot == true
        case .screenOff, .screenOn:
            return mirror?.canSetScreenPower == true
        case .zoomIn:
            return (mirror?.canResize == true) && (mirror?.canZoomIn ?? true)
        case .zoomOut:
            return (mirror?.canResize == true) && (mirror?.canZoomOut ?? true)
        case .actualSize, .fitWindow:
            return mirror?.canResize == true
        case .alwaysOnTop:
            return mirror?.canPin == true
        case .back, .home, .appSwitcher, .allApps, .volumeUp, .volumeDown, .power, .rotate:
            guard let mirror, let raw = controlRawValue(id) else { return false }
            return mirror.controls.contains(raw)
        }
    }

    static func route(_ id: MenuCommandID, mirror: MenuMirrorSnapshot?) -> MenuCommandRoute? {
        guard isEnabled(id, mirror: mirror) else { return nil }
        switch id {
        case .about, .settings, .closeWindow, .undo, .redo, .cut, .copy, .paste, .selectAll,
             .minimize, .zoom, .bringAllToFront:
            return .system
        case .devicesWindow:
            return .openDevices
        case .help:
            return .openHelp
        case .checkForUpdates:
            return .checkForUpdates
        case .quit:
            return .quit
        case .reconnectDevice:
            return .reconnect
        case .disconnectDevice:
            return .disconnect
        case .copyMacText:
            return .clipboard(.copyText)
        case .pasteMacText:
            return .clipboard(.pasteText)
        case .copyMacImage:
            return .clipboard(.copyImage)
        case .back, .home, .appSwitcher, .allApps, .volumeUp, .volumeDown, .power, .rotate:
            guard let raw = controlRawValue(id) else { return nil }
            return .control(raw)
        case .screenOff:
            return .screenPower(false)
        case .screenOn:
            return .screenPower(true)
        case .screenshot:
            return .screenshot
        case .zoomIn:
            return .resize(.zoomIn)
        case .zoomOut:
            return .resize(.zoomOut)
        case .actualSize:
            return .resize(.actualSize)
        case .fitWindow:
            return .resize(.fit)
        case .alwaysOnTop:
            return .togglePin
        }
    }

    static func controlRawValue(_ id: MenuCommandID) -> String? {
        switch id {
        case .back: "back"
        case .home: "home"
        case .appSwitcher: "recents"
        case .allApps: "allApps"
        case .volumeUp: "volumeUp"
        case .volumeDown: "volumeDown"
        case .power: "power"
        case .rotate: "rotate"
        default: nil
        }
    }

    private static func spec(_ id: MenuCommandID, _ menu: String, _ title: String,
                             _ shortcut: MenuShortcut?, _ source: MenuCommandSource) -> MenuCommandSpec {
        MenuCommandSpec(id: id, menu: menu, title: title, shortcut: shortcut, source: source)
    }
}

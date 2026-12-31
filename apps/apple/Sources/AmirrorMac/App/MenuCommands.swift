import Foundation

public enum MenuCommandID: String, CaseIterable, Sendable {
    case reconnectDevice
    case disconnectDevice
    case connectWireless
    case zoomIn
    case zoomOut
    case actualSize
    case fitWindow
    case alwaysOnTop
    case back
    case home
    case appSwitcher
    case expandNotifications
    case collapsePanels
    case volumeUp
    case volumeDown
    case volumeMute
    case toggleWindowMute
    case powerLock
    case screenOff
    case screenOn
    case rotate
    case screenshot
    case copyScreenshot
    case toggleRecording
    case openPhoneCamera
    case sendText
    case openUrlOnPhone
    case getClipboard
}

public struct MenuShortcut: Equatable, Hashable, Sendable {
    public enum Modifier: String, CaseIterable, Sendable {
        case command, shift, option, control
    }

    public var key: String
    public var modifiers: Set<Modifier>

    public init(key: String, modifiers: Set<Modifier>) {
        self.key = key
        self.modifiers = modifiers
    }
}

public enum MenuCommandCatalog {
    public static let fileMenu = "File"
    public static let viewMenu = "View"
    public static let deviceMenu = "Device"

    public static func title(_ id: MenuCommandID) -> String {
        switch id {
        case .reconnectDevice: "Reconnect Device"
        case .disconnectDevice: SpinaStrings.tr("action_disconnect")
        case .connectWireless: "Connect Wi-Fi…"
        case .zoomIn: "Zoom In"
        case .zoomOut: "Zoom Out"
        case .actualSize: "Actual Size"
        case .fitWindow: "Fit Window to Screen"
        case .alwaysOnTop: "Always on Top"
        case .back: "Back"
        case .home: "Home"
        case .appSwitcher: "Recents"
        case .expandNotifications: "Show Notifications"
        case .collapsePanels: "Collapse Panels"
        case .volumeUp: "Volume Up"
        case .volumeDown: "Volume Down"
        case .volumeMute: "Mute Volume"
        case .toggleWindowMute: "Mute Mirror Audio"
        case .powerLock: "Power / Lock"
        case .screenOff: "Turn Screen Off"
        case .screenOn: "Turn Screen On"
        case .rotate: "Rotate Device"
        case .screenshot: SpinaStrings.tr("action_screenshot")
        case .copyScreenshot: "Copy Screenshot"
        case .toggleRecording: "Record Screen"
        case .openPhoneCamera: SpinaStrings.tr("action_open_camera")
        case .sendText: "\(SpinaStrings.tr("action_send_text"))…"
        case .openUrlOnPhone: "Open URL on Phone…"
        case .getClipboard: "Get Clipboard Content"
        }
    }

    /// Canonical keyboard shortcuts. `⌘R` yields strictly to Reconnect Device (never Rotate).
    public static func shortcut(_ id: MenuCommandID) -> MenuShortcut? {
        switch id {
        case .reconnectDevice: MenuShortcut(key: "r", modifiers: [.command])
        case .connectWireless: MenuShortcut(key: "w", modifiers: [.command, .shift])
        case .zoomIn: MenuShortcut(key: "=", modifiers: [.command])
        case .zoomOut: MenuShortcut(key: "-", modifiers: [.command])
        case .actualSize: MenuShortcut(key: "0", modifiers: [.command])
        case .fitWindow: MenuShortcut(key: "9", modifiers: [.command])
        case .rotate: MenuShortcut(key: "r", modifiers: [.command, .shift])
        case .back: MenuShortcut(key: "[", modifiers: [.command])
        case .home: MenuShortcut(key: "h", modifiers: [.command, .shift])
        case .appSwitcher: MenuShortcut(key: "o", modifiers: [.command, .shift])
        case .expandNotifications: MenuShortcut(key: "n", modifiers: [.command, .shift])
        case .collapsePanels: MenuShortcut(key: "l", modifiers: [.command, .shift])
        case .volumeUp: MenuShortcut(key: "\u{F700}", modifiers: [.command, .option])
        case .volumeDown: MenuShortcut(key: "\u{F701}", modifiers: [.command, .option])
        case .volumeMute: MenuShortcut(key: "m", modifiers: [.command, .control])
        case .toggleWindowMute: MenuShortcut(key: "m", modifiers: [.command, .option])
        case .powerLock: MenuShortcut(key: "p", modifiers: [.command, .control])
        case .screenshot: MenuShortcut(key: "s", modifiers: [.command, .shift])
        case .copyScreenshot: MenuShortcut(key: "c", modifiers: [.command, .shift])
        case .toggleRecording: MenuShortcut(key: "e", modifiers: [.command, .shift])
        case .openPhoneCamera: MenuShortcut(key: "v", modifiers: [.command, .shift])
        case .openUrlOnPhone: MenuShortcut(key: "u", modifiers: [.command, .shift])
        default: nil
        }
    }
}

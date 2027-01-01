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
    public static let deviceMenu = SpinaStrings.tr("menu_device")

    public static func title(_ id: MenuCommandID) -> String {
        switch id {
        case .reconnectDevice: SpinaStrings.tr("action_reconnect")
        case .disconnectDevice: SpinaStrings.tr("action_disconnect")
        case .connectWireless: "\(SpinaStrings.tr("wifi_title"))…"
        case .zoomIn: SpinaStrings.tr("mirror_zoom_in")
        case .zoomOut: SpinaStrings.tr("mirror_zoom_out")
        case .actualSize: SpinaStrings.tr("mirror_actual_size")
        case .fitWindow: SpinaStrings.tr("mirror_fit_window")
        case .alwaysOnTop: SpinaStrings.tr("mirror_always_on_top")
        case .back: SpinaStrings.tr("mirror_back")
        case .home: SpinaStrings.tr("mirror_home")
        case .appSwitcher: SpinaStrings.tr("mirror_recents")
        case .expandNotifications: SpinaStrings.tr("mirror_show_notifications")
        case .collapsePanels: SpinaStrings.tr("mirror_collapse_panels")
        case .volumeUp: SpinaStrings.tr("mirror_volume_up")
        case .volumeDown: SpinaStrings.tr("mirror_volume_down")
        case .volumeMute: SpinaStrings.tr("mirror_volume_mute")
        case .toggleWindowMute: SpinaStrings.tr("mirror_mute_audio")
        case .powerLock: SpinaStrings.tr("mirror_power_lock")
        case .screenOff: SpinaStrings.tr("mirror_turn_screen_off")
        case .screenOn: SpinaStrings.tr("mirror_turn_screen_on")
        case .rotate: SpinaStrings.tr("mirror_rotate_device")
        case .screenshot: SpinaStrings.tr("action_screenshot")
        case .copyScreenshot: SpinaStrings.tr("mirror_copy_screenshot")
        case .toggleRecording: SpinaStrings.tr("mirror_record_screen")
        case .openPhoneCamera: SpinaStrings.tr("action_open_camera")
        case .sendText: "\(SpinaStrings.tr("action_send_text"))…"
        case .openUrlOnPhone: SpinaStrings.tr("mirror_open_url")
        case .getClipboard: SpinaStrings.tr("mirror_get_clipboard")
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

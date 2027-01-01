import AppKit

@MainActor
public final class MenuBarActions: NSObject {
    public static let shared = MenuBarActions()
    public var perform: ((MenuCommandID) -> Void)?

    @objc public func performItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let id = MenuCommandID(rawValue: raw) else { return }
        perform?(id)
    }
}

/// Drops the empty Format menu left by SwiftUI and keeps canonical View/Device menu order.
@MainActor
public enum MenuBarRepair {
    public static let viewCommands: [MenuCommandID] = [
        .zoomIn, .zoomOut, .actualSize, .fitWindow, .alwaysOnTop,
    ]
    public static let deviceCommands: [[MenuCommandID]] = [
        [.back, .home, .appSwitcher],
        [.expandNotifications, .collapsePanels],
        [.volumeUp, .volumeDown, .volumeMute, .toggleWindowMute, .powerLock],
        [.screenOff, .screenOn],
        [.rotate, .screenshot, .copyScreenshot, .toggleRecording],
        [.openPhoneCamera],
        [.sendText, .openUrlOnPhone, .getClipboard],
    ]

    public static func apply(
        to main: NSMenu,
        hasActiveMirror: Bool,
        hasOnlineSelection: Bool = false,
        isRecording: Bool = false,
        isWindowMuted: Bool = false,
        isCameraMode: Bool = false
    ) {
        removeFormatMenu(from: main)
        let fileAliases = ["File", SpinaStrings.tr("menu_file")]
        let viewAliases = ["View", SpinaStrings.tr("menu_view")]
        let deviceAliases = ["Device", MenuCommandCatalog.deviceMenu]
        deduplicateMenu(matching: viewAliases, in: main)
        ensure(
            viewCommands,
            in: submenu(matching: viewAliases, preferredTitle: MenuCommandCatalog.viewMenu, in: main),
            enabled: hasActiveMirror,
            hasOnlineSelection: false,
            isRecording: false,
            isWindowMuted: false,
            isCameraMode: isCameraMode
        )
        ensureDeviceMenu(
            in: submenu(matching: deviceAliases, preferredTitle: MenuCommandCatalog.deviceMenu, in: main),
            enabled: hasActiveMirror,
            hasOnlineSelection: hasOnlineSelection,
            isRecording: isRecording,
            isWindowMuted: isWindowMuted,
            isCameraMode: isCameraMode
        )
        ensure(
            [.connectWireless, .reconnectDevice, .disconnectDevice],
            in: submenu(matching: fileAliases, preferredTitle: MenuCommandCatalog.fileMenu, in: main),
            enabled: hasActiveMirror,
            hasOnlineSelection: hasOnlineSelection,
            isRecording: false,
            isWindowMuted: false,
            isCameraMode: isCameraMode
        )
        removeFormatMenu(from: main)
        deduplicateMenu(matching: viewAliases, in: main)
    }

    private static func removeFormatMenu(from main: NSMenu) {
        for item in main.items where item.title == "Format" || item.submenu?.title == "Format" {
            main.removeItem(item)
        }
        main.update()
    }

    private static func deduplicateMenu(matching titles: [String], in main: NSMenu) {
        let titleSet = Set(titles)
        let extras = main.items.filter { titleSet.contains($0.title) || ($0.submenu.map { titleSet.contains($0.title) } ?? false) }.dropFirst()
        for item in extras {
            main.removeItem(item)
        }
        main.update()
    }

    private static func submenu(matching titles: [String], preferredTitle: String, in main: NSMenu) -> NSMenu {
        let titleSet = Set(titles)
        if let existingItem = main.items.first(where: { titleSet.contains($0.title) || ($0.submenu.map { titleSet.contains($0.title) } ?? false) }) {
            if let existing = existingItem.submenu {
                return existing
            }
            let menu = NSMenu(title: existingItem.title)
            existingItem.submenu = menu
            return menu
        }
        let item = NSMenuItem(title: preferredTitle, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: preferredTitle)
        item.submenu = menu
        let insertIndex = max(0, main.items.count - 2)
        main.insertItem(item, at: insertIndex)
        return menu
    }

    private static func isEnabled(
        _ id: MenuCommandID,
        hasActiveMirror: Bool,
        hasOnlineSelection: Bool,
        isCameraMode: Bool
    ) -> Bool {
        if id == .reconnectDevice || id == .connectWireless {
            return true
        }
        if id == .openPhoneCamera {
            return hasOnlineSelection || hasActiveMirror
        }
        if isCameraMode {
            switch id {
            case .zoomIn, .zoomOut, .actualSize, .fitWindow, .alwaysOnTop,
                 .disconnectDevice, .screenshot, .copyScreenshot, .toggleRecording,
                 .openUrlOnPhone:
                return hasActiveMirror
            default:
                return false
            }
        }
        let standaloneOk = hasOnlineSelection && (id == .sendText || id == .openUrlOnPhone || id == .screenshot || id == .copyScreenshot)
        return hasActiveMirror || standaloneOk
    }

    private static func ensure(
        _ ids: [MenuCommandID],
        in menu: NSMenu,
        enabled: Bool,
        hasOnlineSelection: Bool,
        isRecording: Bool,
        isWindowMuted: Bool,
        isCameraMode: Bool
    ) {
        var keepers: [NSMenuItem] = []
        for id in ids {
            let title = MenuCommandCatalog.title(id)
            let matches = menu.items.filter {
                ($0.representedObject as? String) == id.rawValue || $0.title == title
            }
            let keeper: NSMenuItem
            if let first = matches.first {
                keeper = first
                for extra in matches.dropFirst() {
                    menu.removeItem(extra)
                }
            } else {
                keeper = makeItem(id)
                menu.addItem(keeper)
            }
            keeper.title = title
            keeper.representedObject = id.rawValue
            keeper.isHidden = false
            keeper.isEnabled = isEnabled(
                id,
                hasActiveMirror: enabled,
                hasOnlineSelection: hasOnlineSelection,
                isCameraMode: isCameraMode
            )
            if id == .toggleRecording {
                keeper.state = isRecording ? .on : .off
            } else if id == .toggleWindowMute {
                keeper.state = isWindowMuted ? .on : .off
            }
            applyShortcut(id, to: keeper)
            keepers.append(keeper)
        }
        for (idx, item) in keepers.enumerated() where menu.index(of: item) != idx {
            menu.removeItem(item)
            menu.insertItem(item, at: min(idx, menu.items.count))
        }
        menu.autoenablesItems = false
        menu.update()
    }

    private static func ensureDeviceMenu(
        in menu: NSMenu,
        enabled: Bool,
        hasOnlineSelection: Bool,
        isRecording: Bool,
        isWindowMuted: Bool,
        isCameraMode: Bool
    ) {
        let flat = deviceCommands.flatMap { $0 }
        let catalogIds = Set(flat.map(\.rawValue))
        let catalogTitles = Set(flat.map { MenuCommandCatalog.title($0) })
        let missing = flat.contains { id in
            !menu.items.contains {
                ($0.representedObject as? String) == id.rawValue || $0.title == MenuCommandCatalog.title(id)
            }
        }
        if missing {
            let extras = menu.items.filter { item in
                guard !item.isSeparatorItem else { return false }
                if let raw = item.representedObject as? String, catalogIds.contains(raw) { return false }
                return !catalogTitles.contains(item.title)
            }
            menu.removeAllItems()
            for (groupIndex, group) in deviceCommands.enumerated() {
                if groupIndex > 0 { menu.addItem(.separator()) }
                for id in group {
                    let item = makeItem(id)
                    item.isEnabled = isEnabled(
                        id,
                        hasActiveMirror: enabled,
                        hasOnlineSelection: hasOnlineSelection,
                        isCameraMode: isCameraMode
                    )
                    if id == .toggleRecording {
                        item.state = isRecording ? .on : .off
                    } else if id == .toggleWindowMute {
                        item.state = isWindowMuted ? .on : .off
                    }
                    menu.addItem(item)
                }
            }
            for extra in extras {
                menu.addItem(extra)
            }
            menu.autoenablesItems = false
            menu.update()
        } else {
            ensure(
                flat,
                in: menu,
                enabled: enabled,
                hasOnlineSelection: hasOnlineSelection,
                isRecording: isRecording,
                isWindowMuted: isWindowMuted,
                isCameraMode: isCameraMode
            )
        }
    }

    private static func makeItem(_ id: MenuCommandID) -> NSMenuItem {
        let item = NSMenuItem(
            title: MenuCommandCatalog.title(id),
            action: #selector(MenuBarActions.performItem(_:)),
            keyEquivalent: ""
        )
        item.target = MenuBarActions.shared
        item.representedObject = id.rawValue
        applyShortcut(id, to: item)
        return item
    }

    private static func applyShortcut(_ id: MenuCommandID, to item: NSMenuItem) {
        guard let sc = MenuCommandCatalog.shortcut(id) else {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
            return
        }
        item.keyEquivalent = sc.key
        var mask: NSEvent.ModifierFlags = []
        if sc.modifiers.contains(.command) { mask.insert(.command) }
        if sc.modifiers.contains(.shift) { mask.insert(.shift) }
        if sc.modifiers.contains(.option) { mask.insert(.option) }
        if sc.modifiers.contains(.control) { mask.insert(.control) }
        item.keyEquivalentModifierMask = mask
    }
}

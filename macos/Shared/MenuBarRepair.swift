import AppKit

/// SwiftUI leaves the View menu empty (zoom commands were placed after the Window
/// menu's size group) and leaves a Format menu with no items after
/// `CommandGroup(replacing: .textFormatting)`. This repair runs on the live
/// `NSApp.mainMenu` so those items stay visible and greyed out, and Format is removed.
@MainActor
final class MenuBarActions: NSObject {
    static let shared = MenuBarActions()
    var perform: ((MenuCommandID) -> Void)?

    @objc func performItem(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = MenuCommandID(rawValue: raw) else { return }
        perform?(id)
    }
}

@MainActor
enum MenuBarRepair {
    static let viewCommands: [MenuCommandID] = [.zoomIn, .zoomOut, .actualSize, .fitWindow, .alwaysOnTop]
    static let editCommands: [MenuCommandID] = [.copyMacText, .pasteMacText, .copyMacImage]
    static let fileCommands: [MenuCommandID] = [.reconnectDevice, .disconnectDevice]
    static let deviceCommands: [[MenuCommandID]] = [
        [.back, .home, .appSwitcher, .allApps],
        [.volumeUp, .volumeDown, .power],
        [.screenOff, .screenOn],
        [.rotate, .screenshot],
    ]

    static func apply(to main: NSMenu, mirror: MenuMirrorSnapshot?) {
        removeFormatMenu(from: main)
        ensure(editCommands, menu: MenuCommandCatalog.editMenu, in: main, mirror: mirror)
        ensure(fileCommands, menu: MenuCommandCatalog.fileMenu, in: main, mirror: mirror)
        ensureView(in: main, mirror: mirror)
        ensureDevice(in: main, mirror: mirror)
        revealOwnedItems(in: main, mirror: mirror)
        removeFormatMenu(from: main)
        fillEmptyMenus(in: main)
    }

    /// Cmd+= does not match a menu item whose key equivalent is "+". Invoke Zoom In directly.
    @discardableResult
    static func performUnshiftedZoomIn(key: String?, command: Bool, shift: Bool, option: Bool, control: Bool) -> Bool {
        guard command, !shift, !option, !control, key == "=" || key == "+" else { return false }
        guard let main = NSApp?.mainMenu, let view = main.item(withTitle: MenuCommandCatalog.viewMenu)?.submenu,
              let item = view.item(withTitle: MenuCommandCatalog.title(.zoomIn)) else { return false }
        guard item.isEnabled, let action = item.action else { return true }
        NSApp.sendAction(action, to: item.target, from: item)
        return true
    }

    private static func removeFormatMenu(from main: NSMenu) {
        var removed = false
        for item in main.items where item.title == "Format" || item.submenu?.title == "Format" {
            main.removeItem(item)
            removed = true
        }
        if removed { main.update() }
    }

    private static func ensureView(in main: NSMenu, mirror: MenuMirrorSnapshot?) {
        let menu = submenu(MenuCommandCatalog.viewMenu, in: main)
        if menu.items.allSatisfy({ $0.isSeparatorItem || $0.isHidden }) {
            menu.removeAllItems()
        }
        ensure(viewCommands, menu: MenuCommandCatalog.viewMenu, in: main, mirror: mirror)
        for id in viewCommands {
            guard let item = menu.item(withTitle: MenuCommandCatalog.title(id)) else { continue }
            if let equivalent = keyEquivalent(id), item.keyEquivalent.isEmpty || id == .zoomIn || id == .zoomOut || id == .actualSize {
                item.keyEquivalent = equivalent.key
                item.keyEquivalentModifierMask = equivalent.mask
            }
        }
    }

    private static func ensureDevice(in main: NSMenu, mirror: MenuMirrorSnapshot?) {
        let menu = submenu(MenuCommandCatalog.deviceMenu, in: main)
        let missing = deviceCommands.flatMap { $0 }.contains { menu.item(withTitle: MenuCommandCatalog.title($0)) == nil }
        if missing && menu.items.allSatisfy({ $0.isSeparatorItem || $0.isHidden }) {
            menu.removeAllItems()
            for (index, group) in deviceCommands.enumerated() {
                if index > 0 { menu.addItem(.separator()) }
                for id in group {
                    menu.addItem(makeItem(id, mirror: mirror))
                }
            }
        }
        ensure(deviceCommands.flatMap { $0 }, menu: MenuCommandCatalog.deviceMenu, in: main, mirror: mirror)
    }

    private static func ensure(_ ids: [MenuCommandID], menu name: String, in main: NSMenu,
                               mirror: MenuMirrorSnapshot?) {
        let menu = submenu(name, in: main)
        var keepers: [NSMenuItem] = []
        for id in ids {
            let title = MenuCommandCatalog.title(id)
            let matches = menu.items.filter { $0.title == title }
            let keeper: NSMenuItem
            if matches.isEmpty {
                let created = makeItem(id, mirror: mirror)
                menu.addItem(created)
                keeper = created
            } else {
                // Prefer SwiftUI's native item over a launch-time fallback copy when both exist.
                keeper = matches.first { $0.target !== MenuBarActions.shared } ?? matches[0]
                for extra in matches where extra !== keeper {
                    menu.removeItem(extra)
                }
            }
            configure(keeper, id: id, mirror: mirror)
            keepers.append(keeper)
        }
        if name == MenuCommandCatalog.viewMenu {
            let expected = ids.map(MenuCommandCatalog.title)
            let current = menu.items.map(\.title).filter { expected.contains($0) }
            if current != expected {
                for item in keepers { menu.removeItem(item) }
                for (index, item) in keepers.enumerated() {
                    menu.insertItem(item, at: min(index, menu.items.count))
                }
            }
        }
    }

    private static func revealOwnedItems(in main: NSMenu, mirror: MenuMirrorSnapshot?) {
        let owned = Set((viewCommands + editCommands + fileCommands + deviceCommands.flatMap { $0 }).map(MenuCommandCatalog.title))
        for top in main.items {
            guard let menu = top.submenu else { continue }
            for item in menu.items where owned.contains(item.title) {
                item.isHidden = false
                if let id = MenuCommandID.allCases.first(where: { MenuCommandCatalog.title($0) == item.title }) {
                    item.isEnabled = MenuCommandCatalog.isEnabled(id, mirror: mirror)
                }
            }
        }
    }

    private static func fillEmptyMenus(in main: NSMenu) {
        for top in main.items {
            guard let menu = top.submenu else { continue }
            let visible = menu.items.filter { !$0.isHidden }
            if visible.isEmpty {
                let placeholder = NSMenuItem(title: top.title, action: nil, keyEquivalent: "")
                placeholder.isEnabled = false
                menu.addItem(placeholder)
            }
        }
    }

    private static func submenu(_ title: String, in main: NSMenu) -> NSMenu {
        if let item = main.item(withTitle: title), let menu = item.submenu { return menu }
        let menu = NSMenu(title: title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = menu
        main.addItem(item)
        return menu
    }

    private static func makeItem(_ id: MenuCommandID, mirror: MenuMirrorSnapshot?) -> NSMenuItem {
        let item = NSMenuItem(title: MenuCommandCatalog.title(id), action: #selector(MenuBarActions.performItem(_:)), keyEquivalent: "")
        item.target = MenuBarActions.shared
        item.representedObject = id.rawValue
        if let equivalent = keyEquivalent(id) {
            item.keyEquivalent = equivalent.key
            item.keyEquivalentModifierMask = equivalent.mask
        }
        configure(item, id: id, mirror: mirror)
        return item
    }

    private static func configure(_ item: NSMenuItem, id: MenuCommandID, mirror: MenuMirrorSnapshot?) {
        item.isHidden = false
        item.isEnabled = MenuCommandCatalog.isEnabled(id, mirror: mirror)
        if id == .alwaysOnTop, item.target === MenuBarActions.shared {
            item.state = mirror?.pinned == true ? .on : .off
        }
        if item.representedObject == nil, item.target === MenuBarActions.shared {
            item.representedObject = id.rawValue
        }
    }

    private static func keyEquivalent(_ id: MenuCommandID) -> (key: String, mask: NSEvent.ModifierFlags)? {
        switch id {
        case .zoomIn: return ("+", .command)
        case .zoomOut: return ("-", .command)
        case .actualSize: return ("0", .command)
        default: return nil
        }
    }
}

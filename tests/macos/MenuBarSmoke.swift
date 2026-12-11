import AppKit

@main
struct MenuBarSmoke {
    static func main() {
        MainActor.assumeIsolated {
            run()
        }
    }

    @MainActor
    private static func run() {
        let broken = brokenMenu()
        let app = NSApplication.shared
        app.mainMenu = broken
        MenuBarRepair.apply(to: app.mainMenu!, mirror: nil)
        check(app.mainMenu!, mirror: nil, label: "idle")
        MenuBarRepair.apply(to: app.mainMenu!, mirror: nil)
        check(app.mainMenu!, mirror: nil, label: "idle-again")

        var mirror = MenuMirrorSnapshot(
            controls: ["back", "home", "recents", "allApps", "rotate", "volumeUp", "volumeDown", "power"],
            canScreenshot: true, canSetScreenPower: true, canResize: true, canPin: true, pinned: true,
            canReconnect: true, canDisconnect: true, canSendText: true, canSendImage: true
        )
        MenuBarRepair.apply(to: app.mainMenu!, mirror: mirror)
        check(app.mainMenu!, mirror: mirror, label: "focused")
        let view = submenu(app.mainMenu!, "View")
        precondition(view.item(withTitle: "Always on Top")?.state == .on, "pin state")
        mirror.pinned = false
        mirror.canResize = false
        MenuBarRepair.apply(to: app.mainMenu!, mirror: mirror)
        precondition(view.item(withTitle: "Zoom In")?.isEnabled == false, "zoom disabled")
        precondition(view.item(withTitle: "Zoom In")?.isHidden == false, "zoom stays visible")
        precondition(view.item(withTitle: "Zoom In")?.keyEquivalent == "+", "zoom in shortcut")
        precondition(view.item(withTitle: "Zoom Out")?.keyEquivalent == "-", "zoom out shortcut")
        precondition(view.item(withTitle: "Actual Size")?.keyEquivalent == "0", "actual size shortcut")
    }

    @MainActor
    private static func check(_ main: NSMenu, mirror: MenuMirrorSnapshot?, label: String) {
        precondition(main.item(withTitle: "Format") == nil, "\(label): Format menu must not exist")
        precondition(main.items.filter { $0.title == "Format" }.isEmpty, "\(label): Format")
        for top in main.items {
            let visible = top.submenu?.items.filter { !$0.isHidden } ?? []
            precondition(!visible.isEmpty, "\(label): \(top.title) has no items")
        }
        let view = submenu(main, "View")
        let titles = ["Zoom In", "Zoom Out", "Actual Size", "Fit Window", "Always on Top"]
        precondition(view.items.map(\.title).filter { titles.contains($0) } == titles, "\(label): view titles \(view.items.map(\.title))")
        for title in titles {
            let item = view.item(withTitle: title)
            precondition(item?.isHidden == false, "\(label): \(title) hidden")
            let enabled = mirror?.canResize == true || (title == "Always on Top" && mirror?.canPin == true)
            if title == "Always on Top" {
                precondition(item?.isEnabled == (mirror?.canPin == true), "\(label): pin enablement")
            } else {
                precondition(item?.isEnabled == (mirror?.canResize == true), "\(label): \(title) enablement \(enabled)")
            }
        }
        let device = submenu(main, "Device")
        for title in ["Back", "Home", "Recent Apps", "Volume Up", "Power", "Rotate Screen", "Take Screenshot"] {
            let item = device.item(withTitle: title)
            precondition(item != nil && item?.isHidden == false, "\(label): missing \(title)")
        }
        precondition(device.item(withTitle: "Home")?.isEnabled == (mirror?.controls.contains("home") == true), "\(label): home")
        let edit = submenu(main, "Edit")
        for title in ["Copy Mac Text to Phone", "Paste Mac Text on Phone", "Copy Mac Image to Phone"] {
            let item = edit.item(withTitle: title)
            precondition(item != nil && item?.isHidden == false, "\(label): missing \(title)")
            let expect = title.contains("Image") ? mirror?.canSendImage == true : mirror?.canSendText == true
            precondition(item?.isEnabled == expect, "\(label): \(title) enablement")
        }
        precondition(view.items.filter { $0.title == "Zoom In" }.count == 1, "\(label): duplicate Zoom In")
    }

    @MainActor
    private static func submenu(_ main: NSMenu, _ title: String) -> NSMenu {
        guard let menu = main.item(withTitle: title)?.submenu else {
            preconditionFailure("missing \(title)")
        }
        return menu
    }

    @MainActor
    private static func brokenMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, items: [(String, Bool)]) {
            let menu = NSMenu(title: title)
            for (name, hidden) in items {
                let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
                item.isHidden = hidden
                item.isEnabled = !hidden
                menu.addItem(item)
            }
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = menu
            main.addItem(top)
        }
        add("amirror", items: [("About amirror", false)])
        add("File", items: [("Devices Window", false), ("Reconnect Device", true), ("Disconnect Device", true)])
        add("Edit", items: [
            ("Undo", false), ("Cut", false), ("Copy", false), ("Paste", false), ("Select All", false),
            ("Copy Mac Text to Phone", true),
        ])
        add("Format", items: [])
        add("View", items: [])
        add("Device", items: [])
        add("Window", items: [("Minimize", false), ("Zoom", false)])
        add("Help", items: [("amirror Help", false)])
        return main
    }
}

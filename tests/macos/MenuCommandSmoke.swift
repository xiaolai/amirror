import Foundation

@main
struct MenuCommandSmoke {
    static func main() {
        let problems = MenuCommandCatalog.validate()
        precondition(problems.isEmpty, problems.joined(separator: "\n"))

        func spec(_ id: MenuCommandID) -> MenuCommandSpec {
            guard let spec = MenuCommandCatalog.spec(id) else { preconditionFailure("missing \(id)") }
            return spec
        }

        precondition(spec(.devicesWindow).shortcut == MenuShortcut(key: "1", modifiers: [.command]))
        precondition(spec(.reconnectDevice).shortcut == MenuShortcut(key: "r", modifiers: [.command]))
        precondition(spec(.disconnectDevice).shortcut == MenuShortcut(key: "w", modifiers: [.command, .shift]))
        precondition(spec(.closeWindow).shortcut == MenuShortcut(key: "w", modifiers: [.command]))
        precondition(spec(.closeWindow).source == .system)
        precondition(spec(.screenshot).shortcut == MenuShortcut(key: "s", modifiers: [.command, .shift]))
        precondition(spec(.zoomIn).shortcut == MenuShortcut(key: "=", modifiers: [.command]))
        precondition(spec(.zoomOut).shortcut == MenuShortcut(key: "-", modifiers: [.command]))
        precondition(spec(.zoomIn).menu == MenuCommandCatalog.viewMenu)
        precondition(spec(.actualSize).shortcut == MenuShortcut(key: "0", modifiers: [.command]))
        precondition(spec(.quit).shortcut == MenuShortcut(key: "q", modifiers: [.command]))
        precondition(spec(.settings).shortcut == MenuShortcut(key: ",", modifiers: [.command]))
        precondition(spec(.help).title == "amirror Help")
        precondition(spec(.copyMacText).title == "Copy Mac Text to Phone")
        precondition(spec(.pasteMacText).title == "Paste Mac Text on Phone")
        precondition(spec(.copyMacImage).title == "Copy Mac Image to Phone")
        precondition(spec(.fitWindow).shortcut == nil)
        precondition(spec(.alwaysOnTop).shortcut == nil)
        precondition(spec(.home).shortcut == nil)
        precondition(spec(.back).shortcut == nil)
        precondition(!MenuCommandCatalog.commands.contains { $0.title.localizedStandardContains("Toolbar") })
        precondition(!MenuCommandCatalog.commands.contains { $0.title == "New" || $0.title.localizedStandardContains("Save") })

        let idle: MenuMirrorSnapshot? = nil
        for id in MenuCommandID.allCases {
            let enabled = MenuCommandCatalog.isEnabled(id, mirror: idle)
            switch id {
            case .about, .settings, .checkForUpdates, .quit, .devicesWindow, .closeWindow, .help,
                 .undo, .redo, .cut, .copy, .paste, .selectAll, .minimize, .zoom, .bringAllToFront:
                precondition(enabled, "\(id) should stay available with no mirror")
                precondition(MenuCommandCatalog.route(id, mirror: idle) != nil)
            default:
                precondition(!enabled, "\(id) must be disabled with no focused mirror")
                precondition(MenuCommandCatalog.route(id, mirror: idle) == nil, "\(id) routed without a mirror")
            }
        }

        var focused = MenuMirrorSnapshot(
            controls: ["back", "home", "recents", "allApps", "rotate", "volumeUp", "volumeDown", "power"],
            canScreenshot: true,
            canSetScreenPower: true,
            canResize: true,
            canPin: true,
            pinned: false,
            canReconnect: true,
            canDisconnect: true,
            canSendText: true,
            canSendImage: true
        )
        for id in [MenuCommandID.back, .home, .appSwitcher, .allApps, .volumeUp, .volumeDown, .power, .rotate,
                   .screenOff, .screenOn, .screenshot, .zoomIn, .zoomOut, .actualSize, .fitWindow, .alwaysOnTop,
                   .reconnectDevice, .disconnectDevice, .copyMacText, .pasteMacText, .copyMacImage] {
            precondition(MenuCommandCatalog.isEnabled(id, mirror: focused), "\(id) should be enabled for a full mirror")
        }
        precondition(MenuCommandCatalog.route(.home, mirror: focused) == .control("home"))
        precondition(MenuCommandCatalog.route(.appSwitcher, mirror: focused) == .control("recents"))
        precondition(MenuCommandCatalog.route(.screenshot, mirror: focused) == .screenshot)
        precondition(MenuCommandCatalog.route(.zoomIn, mirror: focused) == .resize(.zoomIn))
        precondition(MenuCommandCatalog.route(.zoomOut, mirror: focused) == .resize(.zoomOut))
        precondition(MenuCommandCatalog.route(.actualSize, mirror: focused) == .resize(.actualSize))
        precondition(MenuCommandCatalog.route(.fitWindow, mirror: focused) == .resize(.fit))
        precondition(MenuCommandCatalog.route(.alwaysOnTop, mirror: focused) == .togglePin)
        precondition(MenuCommandCatalog.route(.copyMacText, mirror: focused) == .clipboard(.copyText))
        precondition(MenuCommandCatalog.route(.pasteMacText, mirror: focused) == .clipboard(.pasteText))
        precondition(MenuCommandCatalog.route(.reconnectDevice, mirror: focused) == .reconnect)
        precondition(MenuCommandCatalog.route(.devicesWindow, mirror: focused) == .openDevices)

        focused.controls = ["back", "home", "recents"]
        focused.canScreenshot = false
        focused.canSetScreenPower = false
        focused.canResize = false
        focused.canReconnect = false
        focused.canSendText = false
        focused.canSendImage = false
        precondition(MenuCommandCatalog.isEnabled(.home, mirror: focused))
        precondition(MenuCommandCatalog.isEnabled(.appSwitcher, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.rotate, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.volumeUp, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.power, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.allApps, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.screenshot, mirror: focused))
        precondition(MenuCommandCatalog.route(.screenshot, mirror: focused) == nil)
        precondition(!MenuCommandCatalog.isEnabled(.screenOff, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.actualSize, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.zoomIn, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.zoomOut, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.reconnectDevice, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.copyMacText, mirror: focused))
        precondition(MenuCommandCatalog.isEnabled(.disconnectDevice, mirror: focused))
        precondition(MenuCommandCatalog.isEnabled(.alwaysOnTop, mirror: focused))

        focused.canPin = false
        precondition(!MenuCommandCatalog.isEnabled(.alwaysOnTop, mirror: focused))
        precondition(MenuCommandCatalog.route(.alwaysOnTop, mirror: focused) == nil)

        focused.canResize = true
        focused.canZoomIn = false
        focused.canZoomOut = true
        precondition(!MenuCommandCatalog.isEnabled(.zoomIn, mirror: focused))
        precondition(MenuCommandCatalog.isEnabled(.zoomOut, mirror: focused))
        precondition(MenuCommandCatalog.isEnabled(.actualSize, mirror: focused))
        precondition(MenuCommandCatalog.isEnabled(.fitWindow, mirror: focused))
        focused.canZoomIn = true
        focused.canZoomOut = false
        precondition(MenuCommandCatalog.isEnabled(.zoomIn, mirror: focused))
        precondition(!MenuCommandCatalog.isEnabled(.zoomOut, mirror: focused))

        precondition(MenuCommandCatalog.canReconnect(reconnecting: true, online: false, adbMirror: false, preparingOrRecording: false))
        precondition(MenuCommandCatalog.canReconnect(reconnecting: false, online: true, adbMirror: true, preparingOrRecording: false))
        precondition(!MenuCommandCatalog.canReconnect(reconnecting: false, online: true, adbMirror: false, preparingOrRecording: false))
        precondition(!MenuCommandCatalog.canReconnect(reconnecting: false, online: false, adbMirror: true, preparingOrRecording: false))
        precondition(!MenuCommandCatalog.canReconnect(reconnecting: false, online: true, adbMirror: true, preparingOrRecording: true))

        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "1", command: true, shift: false, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "r", command: true, shift: false, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "w", command: true, shift: true, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "w", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "w", command: true, shift: false, option: true, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "s", command: true, shift: true, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "s", command: true, shift: false, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "=", command: true, shift: false, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "=", command: true, shift: true, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "+", command: true, shift: false, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "-", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "-", command: true, shift: true, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "=", command: true, shift: false, option: true, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "0", command: true, shift: false, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "q", command: true, shift: false, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: ",", command: true, shift: false, option: false, control: false))
        precondition(MenuCommandCatalog.shouldYieldToMenu(key: "/", command: true, shift: true, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "h", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "k", command: true, shift: true, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "v", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "v", command: true, shift: false, option: true, control: true))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "f", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "g", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "o", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "m", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "c", command: true, shift: false, option: false, control: false))
        precondition(!MenuCommandCatalog.shouldYieldToMenu(key: "z", command: true, shift: false, option: false, control: false))

        let custom = MenuCommandCatalog.yieldedAndroidShortcuts
        precondition(custom == [MenuShortcut(key: "r", modifiers: [.command])])
        precondition(MenuCommandCatalog.route(.checkForUpdates, mirror: nil) == .checkForUpdates)
        precondition(MenuCommandCatalog.route(.quit, mirror: nil) == .quit)
        precondition(MenuCommandCatalog.route(.help, mirror: nil) == .openHelp)
    }
}

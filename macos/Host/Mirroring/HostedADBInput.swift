import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

/// Routes events from the host viewport through scrcpy's existing input manager.
@MainActor
final class HostedADBInput: NSObject {
    enum WindowAction { case fit, pixelPerfect }

    private weak var window: NSWindow?
    private let input: ViewerKeyboardInput
    private let target: MirrorInputTarget?
    private let send: (Data) -> Bool
    private let windowAction: (WindowAction) -> Void
    private var monitor: Any?
    private var pressedKeys: [UInt32: (code: UInt32, modifiers: UInt32)] = [:]
    private var pressedButtons: [UInt32: UInt32] = [:]
    private var lastPoint: CGPoint?
    private var menuYielded: Set<UInt16> = []
    var makeControlsMenu: (() -> NSMenu)? {
        get { input.makeControlsMenu }
        set { input.makeControlsMenu = newValue }
    }

    init(window: NSWindow, target: MirrorInputTarget?, feedback: ViewerFeedback,
         send: @escaping (Data) -> Bool, windowAction: @escaping (WindowAction) -> Void = { _ in }) {
        self.window = window
        self.target = target
        self.send = send
        self.windowAction = windowAction
        input = ViewerKeyboardInput(window: window, session: .fullDevice, feedback: feedback, target: target)
        super.init()
        input.sendDirectASCII = { [send] text in
            send(HostedInputPacket.make(.text, payload: Data(text.utf8)))
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, let window = self.window, window.isKeyWindow,
                  event.window == nil || event.window === window else { return event }
            return self.handleKey(event)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(resetInput),
                                               name: NSWindow.didResignKeyNotification, object: window)
    }

    var keyboard: ViewerController.Keyboard {
        ViewerController.Keyboard(
            help: { [weak input] in
                [input?.inputStatus, ViewerKeyboardInput.modeHelp].compactMap { $0 }.joined(separator: "\n")
            },
            modeBadge: { [weak input] in
                input?.mode.badgeTitle ?? ViewerKeyboardInput.Mode.mac.badgeTitle
            },
            observeMode: { [weak input] handler in
                input?.modeChanged = { _ in handler() }
            },
            populateMenu: { [weak input] menu in input?.populateKeyboardMenu(menu) },
            makeTextPanel: { [target] window, feedback in
                target.map { MacTextInputPanel(viewer: window, feedback: feedback, target: $0) }
            }
        )
    }

    func close() {
        menuYielded.removeAll()
        resetInput()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        input.close()
    }

    func setScreenPower(_ on: Bool) -> Bool {
        // Same scrcpy shortcut as the standalone SDL viewer: Command-O / Shift-Command-O.
        let modifiers = HostedKey.leftCommand | (on ? HostedKey.leftShift : 0)
        guard send(HostedInputPacket.key(scan: HostedKey.scanO, key: HostedKey.keyO, modifiers: modifiers, down: true)) else {
            return false
        }
        _ = send(HostedInputPacket.key(scan: HostedKey.scanO, key: HostedKey.keyO, modifiers: modifiers, down: false))
        return true
    }

    /// The display supplies coordinates measured from the top left of the rendered video.
    /// A nil location means letterboxing, so it can never start an Android gesture.
    func mouse(_ event: NSEvent, at point: CGPoint?) {
        guard window?.attachedSheet == nil else { return }
        let modifiers = HostedKey.modifiers(event.modifierFlags)
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            guard let point else {
                if event.type == .leftMouseDown, event.clickCount == 2 { windowAction(.fit) }
                return
            }
            guard let button = button(for: event) else { return }
            if event.type == .leftMouseDown { _ = input.route(event) }
            let clicks = UInt32(clamping: event.clickCount)
            if send(HostedInputPacket.button(button, at: point, down: true, clicks: clicks, modifiers: modifiers)) {
                pressedButtons[button] = modifiers
                lastPoint = point
            }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard let button = button(for: event), let initial = pressedButtons.removeValue(forKey: button),
                  let position = point ?? lastPoint else { return }
            // A Shift-click uses scrcpy's secondary bindings for the whole gesture.
            let releaseModifiers = (modifiers & ~HostedKey.shift) | (initial & HostedKey.shift)
            _ = send(HostedInputPacket.button(button, at: position, down: false,
                                              clicks: UInt32(clamping: event.clickCount), modifiers: releaseModifiers))
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard let point else { return }
            let mask = pressedButtons.keys.reduce(UInt32(0)) { $0 | (1 << ($1 - 1)) }
            _ = send(HostedInputPacket.motion(to: point, buttons: mask, modifiers: modifiers))
            lastPoint = point
        case .scrollWheel:
            guard let point else { return }
            // Convert pixel scrolling to SDL wheel units, matching Cocoa's SDL backend.
            let dx = event.hasPreciseScrollingDeltas ? -event.scrollingDeltaX * 0.1 : -event.deltaX.rounded(.awayFromZero)
            let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.1 : event.deltaY.rounded(.awayFromZero)
            _ = send(HostedInputPacket.wheel(at: point, x: Float(dx), y: Float(dy), modifiers: modifiers))
        default:
            break
        }
    }

    func resetPointer() {
        if let point = lastPoint {
            for (button, modifiers) in pressedButtons {
                _ = send(HostedInputPacket.button(button, at: point, down: false, clicks: 1, modifiers: modifiers))
            }
        }
        pressedButtons.removeAll()
        lastPoint = nil
    }

    func drop(_ urls: [URL]) -> Bool {
        var accepted = false
        for url in urls where url.isFileURL {
            let path = Data(url.path.utf8)
            guard !path.isEmpty, path.count <= HostedInputPacket.maximumDropBytes, !path.contains(0) else { continue }
            accepted = send(HostedInputPacket.make(.drop, payload: path)) || accepted
        }
        return accepted
    }

    @objc private func resetInput() {
        resetPointer()
        for (scan, press) in pressedKeys {
            let modifiers = HostedKey.isClientShortcut(press.modifiers) ? press.modifiers : 0
            _ = send(HostedInputPacket.key(scan: scan, key: press.code, modifiers: modifiers, down: false))
        }
        pressedKeys.removeAll()
        _ = send(HostedInputPacket.make(.focusLost))
    }

    private func button(for event: NSEvent) -> UInt32? {
        // AppKit's right and middle button indices are reversed from SDL's.
        switch event.buttonNumber {
        case 0: 1
        case 1: 3
        case 2: 2
        case 3, 4: UInt32(event.buttonNumber + 1)
        default: nil
        }
    }

    /// Menu shortcuts return to AppKit. Option-W still reaches scrcpy's fit shortcut.
    private func yieldMenuKey(_ event: NSEvent) -> NSEvent? {
        if event.type == .keyUp, menuYielded.remove(event.keyCode) != nil { return event }
        let flags = event.modifierFlags
        let key = event.charactersIgnoringModifiers?.lowercased()
        guard event.type == .keyDown, MenuCommandCatalog.shouldYieldToMenu(
            key: key,
            command: flags.contains(.command),
            shift: flags.contains(.shift),
            option: flags.contains(.option),
            control: flags.contains(.control)
        ) else { return nil }
        if !event.isARepeat { menuYielded.insert(event.keyCode) }
        // The View menu's Zoom In item is ⌘+. Cmd+= is the same key without Shift.
        if MenuBarRepair.performUnshiftedZoomIn(
            key: key, command: flags.contains(.command), shift: flags.contains(.shift),
            option: flags.contains(.option), control: flags.contains(.control)
        ) {
            return nil
        }
        return event
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        if let yielded = yieldMenuKey(event) { return yielded }
        let route = input.route(event)
        let scan = HostedKey.scanCode(event.keyCode)
        let modifiers = HostedKey.modifiers(event.modifierFlags)
        if event.type == .keyUp, let scan, let press = pressedKeys.removeValue(forKey: scan) {
            // A toolbar control can gain focus between down and up.
            let release = HostedKey.isClientShortcut(press.modifiers) ? press.modifiers : modifiers
            _ = send(HostedInputPacket.key(scan: scan, key: press.code, modifiers: release, down: false))
            return nil
        }
        switch route {
        case .appKit: return event
        case .consumed: return nil
        case .sdl, .sdlShortcut: break
        }
        guard let scan else { return event.type == .flagsChanged ? event : nil }
        let key = HostedKey.keyCode(scan: scan, event: event)
        let down = event.type == .flagsChanged ? HostedKey.isModifierDown(scan: scan, state: modifiers) : event.type == .keyDown
        let repeated = event.type == .keyDown && event.isARepeat
        if down {
            if !repeated, performWindowShortcut(key: key, modifiers: modifiers) { return nil }
            if repeated, pressedKeys[scan] == nil { return nil }
            if send(HostedInputPacket.key(scan: scan, key: key, modifiers: modifiers, down: true, repeatKey: repeated)) {
                if !repeated { pressedKeys[scan] = (key, modifiers) }
                if event.type == .keyDown { sendTypedCharacters(event, modifiers: modifiers) }
            }
        } else if let press = pressedKeys.removeValue(forKey: scan) {
            _ = send(HostedInputPacket.key(scan: scan, key: press.code, modifiers: modifiers, down: false))
        }
        return event.type == .flagsChanged ? event : nil
    }

    private func performWindowShortcut(key: UInt32, modifiers: UInt32) -> Bool {
        let active = modifiers & HostedKey.hotkeyModifiers
        let shortcut = HostedKey.isClientShortcut(active) && active & HostedKey.shift == 0
        if (key == HostedKey.f11 && active == 0) || (key == HostedKey.keyF && shortcut) {
            window?.toggleFullScreen(nil)
            return true
        }
        guard shortcut else { return false }
        switch key {
        case HostedKey.keyW: windowAction(.fit)
        case HostedKey.keyG: windowAction(.pixelPerfect)
        default: return false
        }
        return true
    }

    private func sendTypedCharacters(_ event: NSEvent, modifiers: UInt32) {
        // In scrcpy's mixed keyboard mode, letters and space are key events and
        // the remaining printable characters travel through SDL text input.
        guard modifiers & HostedKey.textBlockingModifiers == 0,
              let characters = event.characters?.precomposedStringWithCanonicalMapping else { return }
        for scalar in characters.unicodeScalars {
            guard !CharacterSet.controlCharacters.contains(scalar), !(0xF700...0xF8FF).contains(scalar.value),
                  scalar != " ", !(65...90).contains(scalar.value), !(97...122).contains(scalar.value) else { continue }
            _ = send(HostedInputPacket.make(.text, payload: Data(String(scalar).utf8)))
        }
    }
}

private enum HostedInputPacket {
    enum Kind: UInt32 { case key = 1, button, motion, wheel, drop, focusLost, text }

    static let maximumDropBytes = 4096

    static func make(_ kind: Kind, _ a: UInt32 = 0, _ b: UInt32 = 0, _ c: UInt32 = 0,
                     _ d: UInt32 = 0, _ e: UInt32 = 0, _ f: UInt32 = 0, payload: Data = Data()) -> Data {
        // The local scrcpy bridge uses eight little-endian 32-bit words.
        let words = [kind.rawValue, a, b, c, d, e, f, UInt32(payload.count)].map(\.littleEndian)
        var packet = words.withUnsafeBytes { Data($0) }
        packet.append(payload)
        return packet
    }

    static func key(scan: UInt32, key: UInt32, modifiers: UInt32, down: Bool, repeatKey: Bool = false) -> Data {
        make(.key, scan, key, modifiers, down ? 1 : 0, repeatKey ? 1 : 0)
    }

    static func button(_ button: UInt32, at point: CGPoint, down: Bool, clicks: UInt32, modifiers: UInt32) -> Data {
        make(.button, Float(point.x).bitPattern, Float(point.y).bitPattern, button, down ? 1 : 0, clicks, modifiers)
    }

    static func motion(to point: CGPoint, buttons: UInt32, modifiers: UInt32) -> Data {
        make(.motion, Float(point.x).bitPattern, Float(point.y).bitPattern, buttons, 0, 0, modifiers)
    }

    static func wheel(at point: CGPoint, x: Float, y: Float, modifiers: UInt32) -> Data {
        make(.wheel, Float(point.x).bitPattern, Float(point.y).bitPattern, x.bitPattern, y.bitPattern, 0, modifiers)
    }
}

private enum HostedKey {
    static let leftShift: UInt32 = 0x0001
    static let shift: UInt32 = leftShift | 0x0002
    static let leftOption: UInt32 = 0x0100
    static let leftCommand: UInt32 = 0x0400
    static let capsLock: UInt32 = 0x2000
    static let hotkeyModifiers: UInt32 = 0x0FC3 // Shift, Control, Option, Command.
    static let textBlockingModifiers: UInt32 = 0x0DC0 // Control, left Option, Command.
    static let scanO: UInt32 = 18
    static let keyO: UInt32 = 0x6F
    static let keyF: UInt32 = 0x66
    static let keyG: UInt32 = 0x67
    static let keyW: UInt32 = 0x77
    static let f11: UInt32 = 0x40000044

    static func isClientShortcut(_ modifiers: UInt32) -> Bool {
        modifiers & (leftCommand | leftOption) != 0
    }

    private struct Modifier {
        let leftScan: UInt32
        let rightScan: UInt32
        let aggregate: NSEvent.ModifierFlags
        let leftNative: Int32
        let rightNative: Int32
        let leftSDL: UInt32
        let rightSDL: UInt32
    }

    private static let sides = [
        Modifier(leftScan: 225, rightScan: 229, aggregate: .shift,
                 leftNative: NX_DEVICELSHIFTKEYMASK, rightNative: NX_DEVICERSHIFTKEYMASK, leftSDL: leftShift, rightSDL: 0x0002),
        Modifier(leftScan: 224, rightScan: 228, aggregate: .control,
                 leftNative: NX_DEVICELCTLKEYMASK, rightNative: NX_DEVICERCTLKEYMASK, leftSDL: 0x0040, rightSDL: 0x0080),
        Modifier(leftScan: 226, rightScan: 230, aggregate: .option,
                 leftNative: NX_DEVICELALTKEYMASK, rightNative: NX_DEVICERALTKEYMASK, leftSDL: leftOption, rightSDL: 0x0200),
        Modifier(leftScan: 227, rightScan: 231, aggregate: .command,
                 leftNative: NX_DEVICELCMDKEYMASK, rightNative: NX_DEVICERCMDKEYMASK, leftSDL: leftCommand, rightSDL: 0x0800),
    ]

    static func modifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = flags.contains(.capsLock) ? capsLock : 0
        for side in sides where flags.contains(side.aggregate) {
            let native = flags.rawValue
            if native & UInt(side.rightNative) != 0 { mask |= side.rightSDL }
            if native & UInt(side.leftNative) != 0 || native & UInt(side.rightNative) == 0 { mask |= side.leftSDL }
        }
        return mask
    }

    static func isModifierDown(scan: UInt32, state: UInt32) -> Bool {
        if scan == 57 { return state & capsLock != 0 }
        if let side = sides.first(where: { $0.leftScan == scan || $0.rightScan == scan }) {
            return state & (side.leftScan == scan ? side.leftSDL : side.rightSDL) != 0
        }
        return false
    }

    static func scanCode(_ virtualCode: UInt16) -> UInt32? {
        var index = Int(virtualCode)
        guard darwinScancodes.indices.contains(index) else { return nil }
        if KBGetLayoutType(Int16(LMGetKbdType())) == kKeyboardISO {
            if index == 10 { index = 50 }
            else if index == 50 { index = 10 }
        }
        let scan = darwinScancodes[index]
        return scan == 0 ? nil : scan
    }

    static func keyCode(scan: UInt32, event: NSEvent) -> UInt32 {
        switch scan {
        case 40: return 13 // Return
        case 41: return 27 // Escape
        case 42: return 8  // Backspace
        case 43: return 9  // Tab
        case 76: return 127 // Forward delete
        case 4...39, 44...56, 100, 135...140:
            if let scalar = (event.characters(byApplyingModifiers: []) ?? event.charactersIgnoringModifiers)?
                .lowercased().unicodeScalars.first {
                return scalar.value
            }
            return scan >= 4 && scan <= 29 ? scan + 93 : 0
        default:
            return 0x40000000 | scan // SDLK_SCANCODE_MASK.
        }
    }

    /*
     Adapted from SDL's Darwin virtual-key mapping by converting SDL_SCANCODE
     names to their USB usage values. The hardware-only Fn key is omitted.

     Simple DirectMedia Layer
     Copyright (C) 1997-2026 Sam Lantinga <slouken@libsdl.org>

     This software is provided 'as-is', without any express or implied
     warranty. In no event will the authors be held liable for any damages
     arising from the use of this software.

     Permission is granted to anyone to use this software for any purpose,
     including commercial applications, and to alter it and redistribute it
     freely, subject to the following restrictions:

     1. The origin of this software must not be misrepresented; you must not
        claim that you wrote the original software. If you use this software
        in a product, an acknowledgment in the product documentation would be
        appreciated but is not required.
     2. Altered source versions must be plainly marked as such, and must not be
        misrepresented as being the original software.
     3. This notice may not be removed or altered from any source distribution.
     */
    private static let darwinScancodes: [UInt32] = [
         4, 22,  7,  9, 11, 10, 29, 27,  6, 25,100,  5, 20, 26,  8, 21, // 0–15
        28, 23, 30, 31, 32, 33, 35, 34, 46, 38, 36, 45, 37, 39, 48, 18, // 16–31
        24, 47, 12, 19, 40, 15, 13, 52, 14, 51, 49, 54, 56, 17, 16, 55, // 32–47
        43, 44, 53, 42, 88, 41,231,227,225, 57,226,224,229,230,228,  0, // 48–63
       108, 99,  0, 85,  0, 87,  0, 83,128,129,127, 84, 88,  0, 86,109, // 64–79
       110,103, 98, 89, 90, 91, 92, 93, 94, 95,  0, 96, 97,137,135,140, // 80–95
        62, 63, 64, 60, 65, 66,145, 68,144, 70,107, 71,  0, 67,101, 69, // 96–111
         0, 72, 73, 74, 75, 76, 61, 77, 59, 78, 58, 80, 79, 81, 82,102  // 112–127
    ]
}

import AppKit
import IOKit.hidsystem
import ObjectiveC

@MainActor
final class ViewerKeyboardInput: NSObject {
    enum Session {
        case fullDevice, standalone

        var preference: String {
            switch self {
            case .fullDevice: "fullDeviceKeyboardMode"
            case .standalone: "standaloneKeyboardMode"
            }
        }
    }

    enum Mode: Int, CaseIterable {
        case mac, android

        var title: String {
            switch self {
            case .mac: "Mac Input"
            case .android: "Android Keys"
            }
        }

        var badgeTitle: String {
            switch self {
            case .mac: "Mac IME"
            case .android: "Direct Keys"
            }
        }
    }

    static let modeHelp = "Mac Input injects ASCII directly and preserves your clipboard for CJK/IME text. Use Android Keys for games or fields that reject IME."
    static let controlsHelp = ViewerController.controlsHelp

    enum EventRoute {
        case sdl, sdlShortcut, appKit, consumed
    }

    private static let modifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    private static let leftOption = NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICELALTKEYMASK))
    private static let rightOption = NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICERALTKEYMASK))
    private static let escapeCharacter = 0x1B
    private static var eventRoutingInstalled = false
    private let preferences = UserDefaults(suiteName: "local.adbmirror.mac") ?? .standard
    private let session: Session
    private weak var window: NSWindow?
    private weak var previousResponder: NSResponder?
    private let editor = InlineMirrorTextView()
    private let accessory = NSTitlebarAccessoryViewController()
    private let picker = NSPopUpButton(frame: .zero, pullsDown: false)
    private(set) var mode = Mode.mac
    private(set) var inputStatus: String? = "Waiting for Android Display…"
    var supportsMacInput: Bool { delivery != nil || sendDirectASCII != nil }
    var currentAnchor: NSPoint? { editor.anchor }
    var sendDirectASCII: ((String) -> Bool)? {
        didSet { editor.sendDirectASCII = sendDirectASCII }
    }
    var modeChanged: ((Mode) -> Void)?
    var makeControlsMenu: (() -> NSMenu)?
    private let feedback: ViewerFeedback
    private var binding: Task<Void, Never>?
    private var delivery: MirrorTextDelivery?
    private var capturedKeys: [UInt16: EventRoute] = [:]
    private var openingControls = false
    private var focusAfterControls = false

    // SDL3Application translates keys before calling AppKit's sendEvent, where
    // local monitors run. Intercept at SDL's entry point so composition is exclusive.
    static func installEventRouting(_ route: @escaping (NSEvent) -> EventRoute) -> Bool {
        if eventRoutingInstalled { return true }
        let selector = #selector(NSApplication.sendEvent(_:))
        guard let app = NSApp, let cls = NSClassFromString("SDL3Application"), app.isKind(of: cls),
              let method = class_getInstanceMethod(cls, selector),
              let parent = class_getSuperclass(cls),
              let appKitMethod = class_getInstanceMethod(parent, selector) else { return false }
        typealias SendEvent = @convention(c) (AnyObject, Selector, NSEvent) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: SendEvent.self)
        let appKit = unsafeBitCast(method_getImplementation(appKitMethod), to: SendEvent.self)
        let block: @convention(block) (AnyObject, NSEvent) -> Void = { app, event in
            MainActor.assumeIsolated {
                switch route(event) {
                case .sdl: original(app, selector, event)
                case .sdlShortcut: original(app, selector, shortcutEvent(event))
                case .appKit: appKit(app, selector, event)
                case .consumed: break
                }
            }
        }
        // Install on SDL's class so KVO subclasses inherit the same hook.
        class_replaceMethod(cls, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
        eventRoutingInstalled = true
        return true
    }

    private static func shortcutEvent(_ event: NSEvent) -> NSEvent {
        // Keep SDL's physical modifier state. Its text translator should see H,
        // for example, rather than the Option-produced character ˙.
        guard let characters = event.charactersIgnoringModifiers, event.characters != characters else { return event }
        return NSEvent.keyEvent(with: event.type, location: event.locationInWindow,
                                modifierFlags: event.modifierFlags, timestamp: event.timestamp,
                                windowNumber: event.windowNumber, context: nil, characters: characters,
                                charactersIgnoringModifiers: characters, isARepeat: event.isARepeat,
                                keyCode: event.keyCode) ?? event
    }

    init(window: NSWindow, session: Session, feedback: ViewerFeedback,
         target: MirrorInputTarget? = MirrorInputTarget()) {
        self.window = window
        self.session = session
        self.feedback = feedback
        super.init()
        mode = Mode(rawValue: preferences.integer(forKey: session.preference)) ?? .mac
        if session == .standalone {
            picker.addItems(withTitles: Mode.allCases.map(\.title))
            picker.controlSize = .small
            picker.target = self
            picker.action = #selector(selectModeFromPicker)
            picker.setAccessibilityLabel("Keyboard input mode")
            updatePicker()
            accessory.layoutAttribute = .right
            accessory.view = picker
            window.addTitlebarAccessoryViewController(accessory)
        }

        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
        editor.setAccessibilityLabel("Android text input")
        editor.send = { [weak self] in self?.enqueue($0) }
        window.contentView?.addSubview(editor, positioned: .above, relativeTo: nil)

        NotificationCenter.default.addObserver(self, selector: #selector(becameKey),
                                               name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.addObserver(self, selector: #selector(resignedKey),
                                               name: NSWindow.didResignKeyNotification, object: window)
        if let content = window.contentView, content.bounds.width > 0, content.bounds.height > 0 {
            editor.anchor = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
            editor.resizePreedit()
        }
        switch session {
        case .fullDevice:
            bindTarget(target)
        case .standalone:
            binding = Task.detached(priority: .userInitiated) { [weak self] in
                let record = FileHandle.standardInput.readDataToEndOfFile()
                guard !Task.isCancelled else { return }
                await self?.bindTarget(MirrorInputTarget(virtualDisplay: record))
            }
        }
    }

    func close() {
        binding?.cancel()
        delivery?.stop()
        delivery = nil
        editor.send = nil
        resignedKey()
        editor.removeFromSuperview()
        if let window, let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
            window.removeTitlebarAccessoryViewController(at: index)
        }
        NotificationCenter.default.removeObserver(self)
    }

    private func bindTarget(_ target: MirrorInputTarget?) {
        guard !Task.isCancelled else { return }
        binding = nil
        if let target {
            delivery = MirrorTextDelivery(target: target, feedback: feedback)
            inputStatus = nil
            updatePicker()
            focusEditorIfReady()
        } else {
            inputStatus = "Mac Input Unavailable"
            applyMode(.android, remember: false)
        }
    }

    private func updatePicker() {
        guard session == .standalone else { return }
        picker.autoenablesItems = false
        picker.item(at: Mode.mac.rawValue)?.isEnabled = supportsMacInput
        picker.item(at: Mode.android.rawValue)?.isEnabled = true
        let statusIndex = Mode.allCases.count
        if picker.numberOfItems > statusIndex { picker.removeItem(at: statusIndex) }
        if let inputStatus {
            picker.addItem(withTitle: inputStatus)
            picker.item(at: statusIndex)?.isEnabled = false
        }
        let displayStatus = inputStatus != nil && (mode == .mac || binding == nil)
        picker.selectItem(at: displayStatus ? statusIndex : mode.rawValue)
        picker.toolTip = [inputStatus, Self.modeHelp, Self.controlsHelp].compactMap { $0 }.joined(separator: "\n")
        picker.setAccessibilityHelp(picker.toolTip)
        picker.sizeToFit()
    }

    @objc private func selectModeFromPicker() {
        guard let selection = Mode(rawValue: picker.indexOfSelectedItem) else { return }
        selectMode(selection)
    }

    func selectMode(_ selection: Mode) {
        guard selection == .android || supportsMacInput else { return }
        applyMode(selection, remember: true)
    }

    private func applyMode(_ selection: Mode, remember: Bool) {
        mode = selection
        updatePicker()
        if remember { preferences.set(mode.rawValue, forKey: session.preference) }
        modeChanged?(mode)
        if mode == .android {
            discardComposition()
            restoreResponder()
        } else {
            focusEditorIfReady(initiatedByUser: true)
        }
    }

    @objc private func becameKey() {
        ensureDefaultAnchor()
        focusEditorIfReady()
    }

    func ensureDefaultAnchor() {
        guard editor.anchor == nil, let content = window?.contentView else { return }
        editor.anchor = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
        editor.resizePreedit()
    }

    @objc private func resignedKey() {
        capturedKeys.removeAll()
        discardComposition()
        restoreResponder()
    }

    private func discardComposition() {
        guard editor.hasMarkedText() else { return }
        let send = editor.send
        editor.send = nil
        editor.inputContext?.discardMarkedText()
        editor.string = ""
        editor.resizePreedit()
        editor.send = send
    }

    func focusEditorIfReady(initiatedByUser: Bool = false) {
        if openingControls {
            if initiatedByUser { focusAfterControls = true }
            return
        }
        ensureDefaultAnchor()
        guard mode == .mac, supportsMacInput, let window, window.isKeyWindow, window.attachedSheet == nil,
              initiatedByUser || !(window.firstResponder is NSControl),
              window.firstResponder !== editor else { return }
        previousResponder = window.firstResponder
        window.makeFirstResponder(editor)
        // NSTextView.becomeFirstResponder forces the I-beam. The mirror is not a text field
        // until marked text is actually on screen.
        if !editor.hasMarkedText() {
            MirrorCursorPolicy.cursor(showingMarkedText: false).set()
            if let content = window.contentView { window.invalidateCursorRects(for: content) }
        }
    }

    @objc func focusAndroidDisplay() {
        guard let window, let content = window.contentView else { return }
        discardComposition()
        restoreResponder()
        if !window.makeFirstResponder(content) { window.makeFirstResponder(nil) }
        editor.anchor = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
        editor.resizePreedit()
        focusEditorIfReady(initiatedByUser: true)
    }

    func presentControls() {
        guard let window, let content = window.contentView, !openingControls else { return }
        // A menu temporarily receives keystrokes, while the current IME candidate remains in the editor.
        openingControls = true
        let menu = makeControlsMenu?() ?? keyboardMenu()
        let top = content.isFlipped ? content.bounds.minY : content.bounds.maxY
        menu.popUp(positioning: nil, at: NSPoint(x: content.bounds.midX, y: top), in: content)
        openingControls = false
        if focusAfterControls {
            focusAfterControls = false
            focusEditorIfReady(initiatedByUser: true)
        }
    }

    func keyboardMenu() -> NSMenu {
        let menu = NSMenu(title: "Keyboard")
        populateKeyboardMenu(menu)
        return menu
    }

    func populateKeyboardMenu(_ menu: NSMenu) {
        menu.autoenablesItems = false
        for mode in Mode.allCases {
            let item = NSMenuItem(title: mode.title, action: #selector(selectModeFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = mode.rawValue
            item.isEnabled = mode == .android || supportsMacInput
            item.state = mode == self.mode ? .on : .off
            if mode == .mac { item.toolTip = Self.modeHelp }
            menu.addItem(item)
        }
        if let inputStatus {
            let status = NSMenuItem(title: inputStatus, action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
        }
        let help = NSMenuItem(title: "ASCII types directly; CJK preserves clipboard", action: nil, keyEquivalent: "")
        help.isEnabled = false
        menu.addItem(help)
        menu.addItem(.separator())
        let focus = NSMenuItem(title: "Focus Android Display", action: #selector(focusAndroidDisplay), keyEquivalent: "")
        focus.target = self
        menu.addItem(focus)
    }

    @objc private func selectModeFromMenu(_ item: NSMenuItem) {
        guard let selection = Mode(rawValue: item.tag) else { return }
        selectMode(selection)
    }

    private func restoreResponder() {
        guard let window, window.firstResponder === editor else { return }
        if !window.makeFirstResponder(previousResponder) {
            window.makeFirstResponder(nil)
        }
        previousResponder = nil
    }

    func route(_ event: NSEvent) -> EventRoute {
        guard let window else { return .sdl }
        // The click which makes a mirror key can arrive before AppKit activates it.
        if event.type == .leftMouseDown, let content = window.contentView {
            let point = content.convert(event.locationInWindow, from: nil)
            if content.bounds.contains(point) {
                discardComposition()
                if window.firstResponder is NSControl, !window.makeFirstResponder(content) {
                    window.makeFirstResponder(nil)
                }
                editor.anchor = point
                editor.resizePreedit()
                focusEditorIfReady(initiatedByUser: true)
            }
            return .sdl
        }
        guard event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged else { return .sdl }
        guard window.isKeyWindow, window.attachedSheet == nil else { return .appKit }
        if event.type == .flagsChanged { return .sdl }
        if openingControls { return .appKit }
        let modifiers = event.modifierFlags.intersection(Self.modifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()
        let nativeControl = window.firstResponder is NSControl
        // Match SDL's fallback when a synthetic event has only the aggregate Option flag.
        let leftOption = session == .fullDevice && modifiers.contains(.option) &&
            (event.modifierFlags.contains(Self.leftOption) || !event.modifierFlags.contains(Self.rightOption))
        if event.type == .keyUp {
            if let route = capturedKeys.removeValue(forKey: event.keyCode) {
                return route == .appKit && !nativeControl && window.firstResponder !== editor ? .consumed : route
            }
            if nativeControl { return .appKit }
            return leftOption ? .sdlShortcut : .sdl
        }
        if event.isARepeat {
            if let route = capturedKeys[event.keyCode] {
                return route == .appKit && !nativeControl && window.firstResponder !== editor ? .consumed : route
            }
            if nativeControl { return .appKit }
            // Its initial down went to SDL. Keep the repeat there even if a
            // click has since moved first responder to the inline editor.
            discardComposition()
            restoreResponder()
            return leftOption ? .sdlShortcut : .sdl
        }
        if modifiers == .command, key == "q" {
            if session == .standalone {
                capturedKeys[event.keyCode] = .consumed
                window.performClose(nil)
                return .consumed
            }
            capturedKeys[event.keyCode] = .consumed
            return .appKit
        }
        if modifiers == [.command, .shift], key == "k" {
            capturedKeys[event.keyCode] = .consumed
            presentControls()
            return .consumed
        }
        if modifiers == .control, let value = key?.unicodeScalars.first?.value,
           (NSF2FunctionKey...NSF8FunctionKey).contains(Int(value)) {
            // AppKit owns the system shortcuts for the menu bar, toolbar, and other Mac controls.
            capturedKeys[event.keyCode] = .consumed
            return .appKit
        }
        if MenuCommandCatalog.shouldYieldToMenu(
            key: key,
            command: modifiers.contains(.command),
            shift: modifiers.contains(.shift),
            option: modifiers.contains(.option),
            control: modifiers.contains(.control)
        ) {
            capturedKeys[event.keyCode] = .appKit
            return .appKit
        }
        if nativeControl {
            if modifiers.isEmpty, let scalar = key?.unicodeScalars.first?.value, Int(scalar) == Self.escapeCharacter {
                // Return focus from toolbar controls to the mirror instead of dismissing the window.
                capturedKeys[event.keyCode] = .consumed
                if let content = window.contentView, !window.makeFirstResponder(content) {
                    window.makeFirstResponder(nil)
                }
                return .consumed
            }
            return .appKit
        }
        let leftOptionPaste = leftOption && modifiers == .option
        guard mode == .mac else {
            return leftOption ? .sdlShortcut : .sdl
        }
        if key == "v", modifiers == .command || leftOptionPaste {
            discardComposition()
            editor.paste(nil)
            capturedKeys[event.keyCode] = .consumed
            return .consumed
        }
        if leftOption || !modifiers.intersection([.command, .control]).isEmpty ||
            isSDLKey(key, modifiers: modifiers) {
            discardComposition()
            restoreResponder()
            return leftOption ? .sdlShortcut : .sdl
        }
        focusEditorIfReady()
        let route: EventRoute = window.firstResponder === editor ? .appKit : .consumed
        capturedKeys[event.keyCode] = route
        return route
    }

    private func isSDLKey(_ key: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard let character = key?.unicodeScalars.first else { return false }
        let value = Int(character.value)
        if value == NSF11FunctionKey { return true }
        guard !editor.hasMarkedText() else { return false }
        switch value {
        case NSF1FunctionKey...NSF35FunctionKey, NSHomeFunctionKey, NSEndFunctionKey,
             NSPageUpFunctionKey, NSPageDownFunctionKey, NSInsertFunctionKey, Self.escapeCharacter:
            return true
        case NSUpArrowFunctionKey...NSRightArrowFunctionKey:
            // Modified arrows operate on the Android selection. During preedit,
            // the Mac input method gets them for candidate navigation.
            return !modifiers.intersection([.option, .shift]).isEmpty
        default:
            return false
        }
    }

    private func enqueue(_ data: Data) {
        if let delivery {
            delivery.enqueue(data)
        } else if let inputStatus {
            feedback.present(inputStatus, detail: "Choose Android Keys to send physical keys while Mac Input is unavailable.")
        }
    }
}

@MainActor
private final class InlineMirrorTextView: MirrorTextView {
    var anchor: NSPoint?
    override var canBecomeKeyView: Bool { false }

    // The preedit overlay is transparent to clicks. SDL still receives every mouse event.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted, !hasMarkedText() {
            MirrorCursorPolicy.cursor(showingMarkedText: false).set()
        }
        return accepted
    }

    override func resetCursorRects() {
        discardCursorRects()
        guard hasMarkedText(), !bounds.isEmpty else { return }
        addCursorRect(bounds, cursor: MirrorCursorPolicy.cursor(showingMarkedText: true))
    }

    override func drawInsertionPoint(in rect: NSRect, color: NSColor, turnedOn flag: Bool) {
        guard MirrorCursorPolicy.drawsInsertionPoint(showingMarkedText: hasMarkedText()) else { return }
        super.drawInsertionPoint(in: rect, color: color, turnedOn: flag)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        resizePreedit()
    }

    override func unmarkText() {
        super.unmarkText()
        resizePreedit()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        resizePreedit()
    }

    func resizePreedit() {
        guard let parent = superview else { return }
        let point = anchor ?? NSPoint(x: parent.bounds.midX, y: parent.bounds.midY)
        var size = NSSize.zero
        if hasMarkedText() {
            let bounds = attributedString().size()
            let inset = textContainerInset
            let padding = textContainer?.lineFragmentPadding ?? 0
            size.width = min(parent.bounds.width, ceil(bounds.width + 2 * (padding + inset.width)))
            size.height = min(parent.bounds.height, ceil(bounds.height + 2 * inset.height))
        }
        frame = NSRect(x: max(parent.bounds.minX, min(point.x, parent.bounds.maxX - size.width)),
                       y: max(parent.bounds.minY, min(point.y - size.height, parent.bounds.maxY - size.height)),
                       width: size.width, height: size.height)
        inputContext?.invalidateCharacterCoordinates()
        if !hasMarkedText() {
            MirrorCursorPolicy.cursor(showingMarkedText: false).set()
        }
        window?.invalidateCursorRects(for: self)
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard bounds.isEmpty, let window, let parent = superview else {
            return super.firstRect(forCharacterRange: range, actualRange: actualRange)
        }
        actualRange?.pointee = range
        let point = anchor ?? NSPoint(x: parent.bounds.midX, y: parent.bounds.midY)
        let rect = NSRect(origin: point, size: NSSize(width: 1, height: NSFont.systemFontSize))
        return window.convertToScreen(parent.convert(rect, to: nil))
    }
}

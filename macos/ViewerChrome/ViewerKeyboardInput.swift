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
    }

    static let modeHelp = "Mac Input uses the phone clipboard to paste. Use Android Keys in fields that reject paste."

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
    var supportsMacInput: Bool { target != nil }
    private var target: MirrorInputTarget?
    private var binding: Task<Void, Never>?
    private var messages: AsyncStream<Data>.Continuation?
    private var worker: Task<Void, Never>?
    private var capturedKeys: [UInt16: EventRoute] = [:]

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

    init(window: NSWindow, session: Session) {
        self.window = window
        self.session = session
        super.init()
        mode = Mode(rawValue: preferences.integer(forKey: session.preference)) ?? .mac
        if session == .standalone {
            picker.addItems(withTitles: Mode.allCases.map(\.title))
            picker.selectItem(at: mode.rawValue)
            picker.controlSize = .small
            picker.sizeToFit()
            picker.target = self
            picker.action = #selector(selectModeFromPicker)
            picker.setAccessibilityLabel("Keyboard input mode")
            picker.toolTip = Self.modeHelp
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

        NotificationCenter.default.addObserver(self, selector: #selector(resignedKey),
                                               name: NSWindow.didResignKeyNotification, object: window)
        switch session {
        case .fullDevice:
            bindTarget(MirrorInputTarget())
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
        stopDelivery()
        target = nil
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
        self.target = target
        if target == nil {
            picker.item(at: Mode.mac.rawValue)?.isEnabled = false
            picker.autoenablesItems = false
            applyMode(.android, remember: false)
            picker.toolTip = "Mac Input is unavailable because the Android display could not be connected."
        }
    }

    @objc private func selectModeFromPicker() {
        guard let selection = Mode(rawValue: picker.indexOfSelectedItem) else { return }
        applyMode(selection, remember: true)
    }

    func selectMode(_ selection: Mode) {
        guard selection == .android || supportsMacInput else { return }
        applyMode(selection, remember: true)
    }

    private func applyMode(_ selection: Mode, remember: Bool) {
        mode = selection
        if session == .standalone { picker.selectItem(at: mode.rawValue) }
        if remember { preferences.set(mode.rawValue, forKey: session.preference) }
        if mode == .android {
            discardComposition()
            restoreResponder()
        } else {
            focusEditorIfReady()
        }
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

    func focusEditorIfReady() {
        guard mode == .mac, let window, window.isKeyWindow, window.attachedSheet == nil,
              session == .standalone || editor.anchor != nil, window.firstResponder !== editor else { return }
        previousResponder = window.firstResponder
        window.makeFirstResponder(editor)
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
                editor.anchor = point
                editor.resizePreedit()
                focusEditorIfReady()
            }
            return .sdl
        }
        guard event.type == .keyDown || event.type == .keyUp || event.type == .flagsChanged else { return .sdl }
        guard window.isKeyWindow, window.attachedSheet == nil else { return .appKit }
        if event.type == .flagsChanged { return .sdl }
        let modifiers = event.modifierFlags.intersection(Self.modifiers)
        let key = event.charactersIgnoringModifiers?.lowercased()
        // Match SDL's fallback when a synthetic event has only the aggregate Option flag.
        let leftOption = session == .fullDevice && modifiers.contains(.option) &&
            (event.modifierFlags.contains(Self.leftOption) || !event.modifierFlags.contains(Self.rightOption))
        if event.type == .keyUp {
            if let route = capturedKeys.removeValue(forKey: event.keyCode) {
                return window.firstResponder === editor ? route : .consumed
            }
            return leftOption ? .sdlShortcut : .sdl
        }
        if event.isARepeat {
            if let route = capturedKeys[event.keyCode] {
                return window.firstResponder === editor ? route : .consumed
            }
            // Its initial down went to SDL. Keep the repeat there even if a
            // click has since moved first responder to the inline editor.
            discardComposition()
            restoreResponder()
            return leftOption ? .sdlShortcut : .sdl
        }
        if modifiers == .command, key == "q" {
            capturedKeys[event.keyCode] = .consumed
            window.performClose(nil)
            return .consumed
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
            (session == .fullDevice && editor.anchor == nil) || isSDLKey(key, modifiers: modifiers) {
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
        guard let target else { NSSound.beep(); return }
        guard data.count <= MirrorInputTarget.maximumTextBytes + 1 else {
            reportFailure("This text exceeds Android’s clipboard size limit. Try a shorter selection.")
            return
        }
        if messages == nil {
            let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(128))
            messages = continuation
            worker = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try await target.deliver(stream)
                } catch {
                    await self?.deliveryFailed()
                }
            }
        }
        if case .dropped = messages?.yield(data) {
            reportFailure("Android is still receiving earlier keystrokes. Retype any missing input.")
        }
    }

    private func stopDelivery() {
        worker?.cancel()
        worker = nil
        messages?.finish()
        messages = nil
    }

    private func deliveryFailed() {
        guard !Task.isCancelled else { return }
        stopDelivery()
        reportFailure("Check that Android is connected and unlocked. If the field rejects paste, use Android Keys and the phone’s keyboard.")
    }

    private func reportFailure(_ detail: String) {
        guard let window, window.isVisible, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Android text delivery failed"
        alert.informativeText = detail
        alert.beginSheetModal(for: window)
    }
}

@MainActor
private final class InlineMirrorTextView: MirrorTextView {
    var anchor: NSPoint?

    // The preedit overlay is transparent to clicks. SDL still receives every mouse event.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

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
        frame = NSRect(x: min(point.x, parent.bounds.maxX - size.width),
                       y: max(parent.bounds.minY, point.y - size.height),
                       width: size.width, height: size.height)
        inputContext?.invalidateCharacterCoordinates()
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

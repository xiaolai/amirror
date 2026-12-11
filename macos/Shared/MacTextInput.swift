import AppKit
import Darwin

/// A separate key panel lets AppKit receive composition keys without sending them through SDL.
@MainActor
final class MacTextInputPanel: NSPanel, NSWindowDelegate, ViewerTextPanel {
    private weak var viewer: NSWindow?
    private let editor = MirrorTextView()
    private let delivery: MirrorTextDelivery

    convenience init?(viewer: NSWindow, feedback: ViewerFeedback) {
        guard let target = MirrorInputTarget() else { return nil }
        self.init(viewer: viewer, feedback: feedback, target: target)
    }

    init(viewer: NSWindow, feedback: ViewerFeedback, target: MirrorInputTarget) {
        self.viewer = viewer
        self.delivery = MirrorTextDelivery(target: target, feedback: feedback)
        let content = NSRect(origin: .zero, size: ChromeMetrics.textPanelSize)
        super.init(contentRect: content, styleMask: [.titled, .closable, .utilityWindow],
                   backing: .buffered, defer: false)
        title = "Mac Text Input"
        feedback.prefer(self)
        isReleasedWhenClosed = false
        isExcludedFromWindowsMenu = true
        collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        delegate = self

        let scroll = NSScrollView(frame: content)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = editor
        editor.frame = scroll.contentView.bounds
        editor.autoresizingMask = [.width, .height]
        editor.isVerticallyResizable = true
        editor.textContainer?.widthTracksTextView = true
        editor.configurePlainTextInput()
        editor.setAccessibilityLabel("Text to type on Android")
        editor.dismiss = { [weak self] in self?.close() }
        contentView = scroll
        initialFirstResponder = editor
    }

    override var canBecomeKey: Bool { true }

    func focusEditor() {
        guard let viewer else { return }
        if parent == nil {
            position(relativeTo: viewer)
            viewer.addChildWindow(self, ordered: .above)
        }
        editor.send = { [weak self] in self?.delivery.enqueue($0) }
        makeKeyAndOrderFront(nil)
        makeFirstResponder(editor)
    }

    private func position(relativeTo viewer: NSWindow) {
        let parent = viewer.frame
        let visible = viewer.screen?.visibleFrame ?? parent
        let preferred = frameRect(forContentRect: NSRect(origin: .zero, size: ChromeMetrics.textPanelSize)).size
        let width = min(preferred.width, visible.width)
        let height = min(preferred.height, visible.height)
        let x = max(visible.minX, min(parent.midX - width / 2, visible.maxX - width))
        let y = max(visible.minY, min(parent.minY - height, visible.maxY - height))
        setFrame(NSRect(x: x, y: y, width: width, height: height), display: false)
    }

    func reposition() {
        if isVisible, let viewer { position(relativeTo: viewer) }
    }

    func windowWillClose(_ notification: Notification) {
        editor.send = nil
        editor.inputContext?.discardMarkedText()
        editor.string = ""
        let viewer = parent
        viewer?.removeChildWindow(self)
        if isKeyWindow { viewer?.makeKey() }
    }

    func endViewerSession() {
        delivery.stop()
        if isVisible { close() }
    }
}

@MainActor
final class MirrorTextDelivery {
    private let target: MirrorInputTarget
    private let feedback: ViewerFeedback
    private var input: AsyncStream<Data>.Continuation?
    private var worker: Task<Void, Never>?

    init(target: MirrorInputTarget, feedback: ViewerFeedback) {
        self.target = target
        self.feedback = feedback
    }

    func stop() {
        input?.finish()
        input = nil
        worker?.cancel()
        worker = nil
    }

    func enqueue(_ data: Data) {
        guard data.count <= MirrorInputTarget.maximumTextBytes + 1 else {
            reportFailure("This text exceeds Android’s clipboard size limit. Try a shorter selection.")
            return
        }
        if input == nil {
            let (messages, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(128))
            input = continuation
            worker = Task.detached(priority: .userInitiated) { [weak self, target] in
                do {
                    try await target.deliver(messages)
                } catch {
                    guard !Task.isCancelled else { return }
                    await self?.deliveryFailed()
                }
            }
        }
        if case .dropped = input?.yield(data) {
            reportFailure("Android is still receiving earlier keystrokes. Retype any missing input.")
        }
    }

    private func deliveryFailed() {
        stop()
        reportFailure("Check that Android is connected and unlocked, then retype any missing input. If the field rejects paste, use Android Keys and the phone’s keyboard.")
    }

    private func reportFailure(_ detail: String) {
        feedback.present("Android text delivery failed", detail: detail)
    }
}

enum MirrorTextRouting {
    static let maximumDirectASCIIBytes = 300

    static func isDirectASCII(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= maximumDirectASCIIBytes else { return false }
        return text.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
    }

    static func encodeIMEFrame(for text: String, allowDirectASCII: Bool = true) -> Data {
        let prefix = (allowDirectASCII && isDirectASCII(text)) ? "A" : "P"
        var message = Data(prefix.utf8)
        message.append(contentsOf: text.utf8)
        return message
    }
}

@MainActor
final class MirrorClipboardGuard {
    static let shared = MirrorClipboardGuard()
    static let suppressEchoNotification = Notification.Name("amirror.clipboard.suppressEcho")
    private var restoreTask: Task<Void, Never>?

    func protectDuringPaste(transientText: String, pasteboard: NSPasteboard = .general) {
        NotificationCenter.default.post(
            name: Self.suppressEchoNotification,
            object: nil,
            userInfo: ["text": transientText]
        )
        let previous = pasteboard.string(forType: .string)
        guard let previous, previous != transientText else { return }
        restoreTask?.cancel()
        restoreTask = Task { @MainActor in
            for delay in [Duration.milliseconds(500), Duration.milliseconds(1100)] {
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled else { return }
                if pasteboard.string(forType: .string) == transientText {
                    pasteboard.clearContents()
                    pasteboard.setString(previous, forType: .string)
                    return
                }
            }
        }
    }
}

@MainActor
class MirrorTextView: NSTextView {
    var send: ((Data) -> Void)?
    var sendDirectASCII: ((String) -> Bool)?
    var dismiss: (() -> Void)?
    private var updatingMarkedText = false

    private static let blockedFormattingSelectors: Set<Selector> = [
        #selector(NSFontManager.orderFrontFontPanel(_:)),
        #selector(NSFontManager.addFontTrait(_:)),
        #selector(NSFontManager.modifyFont(_:)),
        #selector(NSText.toggleRuler(_:)),
        #selector(NSText.copyFont(_:)),
        #selector(NSText.pasteFont(_:)),
        #selector(NSText.copyRuler(_:)),
        #selector(NSText.pasteRuler(_:)),
        #selector(NSText.alignLeft(_:)),
        #selector(NSText.alignCenter(_:)),
        #selector(NSText.alignRight(_:)),
        #selector(NSTextView.alignJustified(_:)),
        #selector(NSText.subscript(_:)),
        #selector(NSText.superscript(_:)),
        #selector(NSText.underline(_:)),
        #selector(NSText.unscript(_:)),
        #selector(NSApplication.orderFrontColorPanel(_:)),
        #selector(NSText.showGuessPanel(_:)),
    ]

    func configurePlainTextInput() {
        isRichText = false
        usesFontPanel = false
        usesRuler = false
        importsGraphics = false
        allowsDocumentBackgroundColorChange = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        font = .systemFont(ofSize: NSFont.systemFontSize)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let action = item.action, Self.blockedFormattingSelectors.contains(action) {
            return false
        }
        return super.validateUserInterfaceItem(item)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        updatingMarkedText = true
        defer { updatingMarkedText = false }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let text = (insertString as? NSAttributedString)?.string ?? (insertString as? String) ?? ""
        super.insertText(insertString, replacementRange: replacementRange)
        guard !updatingMarkedText, !text.isEmpty else { return }
        // The editor holds only marked text. A finalized string goes to the Android editor.
        string = ""
        if MirrorTextRouting.isDirectASCII(text), sendDirectASCII?(text) == true {
            return
        }
        if !MirrorTextRouting.isDirectASCII(text) {
            MirrorClipboardGuard.shared.protectDuringPaste(transientText: text)
        }
        send?(MirrorTextRouting.encodeIMEFrame(for: text))
    }

    override func paste(_ sender: Any?) {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    override func doCommand(by selector: Selector) {
        // AppKit and the input method own these keys for the duration of composition.
        if hasMarkedText() {
            super.doCommand(by: selector)
            return
        }
        if selector == #selector(cancelOperation(_:)) {
            dismiss?()
        } else if let key = Self.androidKey(for: selector) {
            send?(Data(("K" + key).utf8))
        } else {
            super.doCommand(by: selector)
        }
    }

    static func androidKey(for selector: Selector) -> String? {
        switch selector {
        case #selector(insertNewline(_:)): "enter"
        case #selector(insertTab(_:)): "tab"
        case #selector(deleteBackward(_:)): "delete"
        case #selector(deleteForward(_:)): "forwardDelete"
        case #selector(moveLeft(_:)): "left"
        case #selector(moveRight(_:)): "right"
        case #selector(moveUp(_:)): "up"
        case #selector(moveDown(_:)): "down"
        default: nil
        }
    }
}

struct MirrorInputTarget: Sendable {
    static let maximumTextBytes = 262_130

    let helper: URL
    let arguments: [String]

    init?(environment: [String: String] = ProcessInfo.processInfo.environment,
          virtualDisplay: Data? = nil, executable: URL? = Bundle.main.executableURL) {
        let display: Int32
        if let virtualDisplay {
            // Standalone requires a positive ID from the host pipe, even if an environment
            // display ID exists. A closed or malformed pipe never falls back to the phone.
            guard let record = String(data: virtualDisplay, encoding: .utf8), record.last == "\n",
                  let id = Int32(record.dropLast()), id > 0, record == "\(id)\n" else { return nil }
            display = id
        } else {
            guard environment["ADB_MIRROR_STANDALONE_INPUT"] != "1",
                  let id = environment["ADB_MIRROR_DISPLAY_ID"], let value = Int32(id), value >= 0 else { return nil }
            display = value
        }
        guard let adb = environment["ADB"], adb.hasPrefix("/"),
              let serial = environment["ADB_MIRROR_SERIAL"], !serial.isEmpty,
              let socket = environment["ADB_SERVER_SOCKET"], socket.hasPrefix("tcp:127.0.0.1:"),
              let port = UInt16(socket.dropFirst("tcp:127.0.0.1:".count)), port > 0,
              let executable else { return nil }
        helper = executable.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/send-text.pl")
        guard FileManager.default.isReadableFile(atPath: helper.path) else { return nil }
        arguments = [helper.path, adb, serial, String(port), "ime", String(display)]
    }

    private struct DeliveryFailure: Error {}

    func deliver(_ messages: AsyncStream<Data>) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        let requests = Pipe()
        let replies = Pipe()
        process.standardInput = requests
        process.standardOutput = replies
        process.standardError = FileHandle.nullDevice
        let writer = requests.fileHandleForWriting
        let reader = replies.fileHandleForReading
        _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
        try Task.checkCancellation()
        try process.run()
        defer {
            try? writer.close()
            try? reader.close()
            process.waitUntilExit()
        }

        try await withTaskCancellationHandler {
            for await message in messages {
                try deliver(message, writer: writer, reader: reader)
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private func deliver(_ message: Data, writer: FileHandle, reader: FileHandle) throws {
        try Task.checkCancellation()
        var length = UInt32(message.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(message)
        try writer.write(contentsOf: frame)
        // Each reply comes after Android's display-targeted key event has completed.
        guard try reader.read(upToCount: 3) == Data("OK\n".utf8) else { throw DeliveryFailure() }
    }
}

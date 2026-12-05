import AppKit
import Darwin

/// A separate key panel lets AppKit receive composition keys without sending them through SDL.
@MainActor
final class MacTextInputPanel: NSPanel, NSWindowDelegate {
    private weak var viewer: NSWindow?
    private let editor = MirrorTextView()
    private let delivery: MirrorTextDelivery

    init?(viewer: NSWindow, feedback: ViewerFeedback) {
        guard let target = MirrorInputTarget() else { return nil }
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
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.font = .systemFont(ofSize: NSFont.systemFontSize)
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

/// Keep a pending message when AppKit already has a sheet attached to the viewer.
@MainActor
final class ViewerFeedback: NSObject {
    private weak var window: NSWindow?
    private weak var preferredWindow: NSWindow?
    private var pending: (title: String, detail: String)?

    init(window: NSWindow) {
        self.window = window
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(sheetEnded),
                                               name: NSWindow.didEndSheetNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(sheetEnded),
                                               name: NSWindow.didBecomeKeyNotification, object: window)
    }

    func prefer(_ window: NSWindow) { preferredWindow = window }

    func clear() { pending = nil }

    func present(_ title: String, detail: String = "") {
        pending = (title, detail)
        showPending()
    }

    @objc private func sheetEnded() {
        DispatchQueue.main.async { [weak self] in self?.showPending() }
    }

    private func showPending() {
        guard let pending, let window, window.isVisible else { return }
        let host = preferredWindow.flatMap { $0.isVisible ? $0 : nil } ?? window
        guard host.attachedSheet == nil else { return }
        self.pending = nil
        let alert = NSAlert()
        alert.messageText = pending.title
        alert.informativeText = pending.detail
        alert.beginSheetModal(for: host)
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

@MainActor
class MirrorTextView: NSTextView {
    var send: ((Data) -> Void)?
    var dismiss: (() -> Void)?
    private var updatingMarkedText = false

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
        var message = Data("T".utf8)
        message.append(contentsOf: text.utf8)
        send?(message)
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

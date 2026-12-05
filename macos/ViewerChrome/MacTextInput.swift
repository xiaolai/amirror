import AppKit
import Darwin

/// A separate key panel lets AppKit receive composition keys without sending them through SDL.
@MainActor
final class MacTextInputPanel: NSPanel, NSWindowDelegate {
    private weak var viewer: NSWindow?
    private let editor = MirrorTextView()
    private let target: MirrorInputTarget
    private var input: AsyncStream<Data>.Continuation?
    private var worker: Task<Void, Never>?

    init?(viewer: NSWindow) {
        guard let target = MirrorInputTarget() else { return nil }
        self.target = target
        self.viewer = viewer
        let content = NSRect(origin: .zero, size: ChromeMetrics.textPanelSize)
        super.init(contentRect: content, styleMask: [.titled, .closable, .utilityWindow],
                   backing: .buffered, defer: false)
        title = "Mac Text Input"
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
        editor.send = { [weak self] in self?.enqueue($0) }
        makeKeyAndOrderFront(nil)
        makeFirstResponder(editor)
    }

    private func position(relativeTo viewer: NSWindow) {
        let parent = viewer.frame
        let visible = viewer.screen?.visibleFrame ?? parent
        let width = min(frame.width, visible.width)
        let x = max(visible.minX, min(parent.midX - width / 2, visible.maxX - width))
        let y = max(visible.minY, parent.minY - frame.height)
        setFrame(NSRect(x: x, y: y, width: width, height: frame.height), display: false)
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
        stop()
        if isVisible { close() }
    }

    private func stop() {
        input?.finish()
        input = nil
        worker?.cancel()
        worker = nil
    }

    private func enqueue(_ data: Data) {
        guard isVisible, data.count <= MirrorInputTarget.maximumTextBytes + 1 else {
            if isVisible { reportFailure("Text exceeds the 262,130-byte clipboard limit.") }
            return
        }
        if input == nil {
            let (messages, continuation) = AsyncStream<Data>.makeStream()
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
        input?.yield(data)
    }

    private func deliveryFailed() {
        stop()
        reportFailure("Check that Android is connected and unlocked, then retype any missing input.")
    }

    private func reportFailure(_ detail: String) {
        let host: NSWindow? = isVisible ? self : viewer
        guard let host, host.isVisible, host.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Android text delivery failed"
        alert.informativeText = detail
        alert.beginSheetModal(for: host)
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
    private let standalone: Bool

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
        standalone = virtualDisplay != nil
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

        // The clipboard is shared across displays. Hold the lock through Android's
        // acknowledgement so two separate windows cannot paste each other's text.
        let lock: Int32?
        if standalone {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("amirror-standalone-input.lock").path
            let descriptor = open(path, O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_RDWR, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw DeliveryFailure() }
            lock = descriptor
        } else {
            lock = nil
        }
        defer { if let lock { close(lock) } }

        try await withTaskCancellationHandler {
            for await message in messages {
                try await deliver(message, writer: writer, reader: reader, lock: lock)
            }
        } onCancel: {
            if standalone, process.isRunning { process.terminate() }
        }
    }

    private func deliver(_ message: Data, writer: FileHandle, reader: FileHandle, lock: Int32?) async throws {
        if let lock {
            while flock(lock, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK || errno == EINTR else { throw DeliveryFailure() }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { if let lock { flock(lock, LOCK_UN) } }
        try Task.checkCancellation()
        var length = UInt32(message.count).bigEndian
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(message)
        try writer.write(contentsOf: frame)
        // Each reply comes after Android's display-targeted key event has completed.
        guard try reader.read(upToCount: 3) == Data("OK\n".utf8) else { throw DeliveryFailure() }
    }
}

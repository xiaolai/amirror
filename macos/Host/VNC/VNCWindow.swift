import AppKit
import Observation
import SwiftUI

struct OpenVNCButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Connect via VNC…", systemImage: "rectangle.connected.to.line.below") {
            NSApp.activate()
            openWindow(id: "vnc")
        }
    }
}

enum VNCMetrics {
    static let windowWidth: CGFloat = 440
    static let windowHeight: CGFloat = 680
    static let minimumWidth: CGFloat = 350
    static let minimumHeight: CGFloat = 300
    static let margin: CGFloat = 20
    static let spacing: CGFloat = 12
}

struct VNCWindow: View {
    var activityChanged: (Bool) -> Void = { _ in }
    @State private var session = VNCSession()
    @State private var host = ""
    @State private var port = "5900"
    @State private var password = ""
    @State private var text = ""

    private var address: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var connectionPort: UInt16? {
        guard !address.isEmpty, let value = UInt16(port), value > 0,
              RFBClient.validPassword(password) else { return nil }
        return value
    }
    private var canSendText: Bool {
        session.image != nil && !text.isEmpty && text.unicodeScalars.count <= 256
    }

    var body: some View {
        Group {
            if session.connected {
                VStack(spacing: VNCMetrics.spacing) {
                    VNCDisplay(image: session.image, generation: session.generation, send: session.send)
                    HStack {
                        TextField("Text to send to Android", text: $text)
                            .onSubmit(sendText)
                            .disabled(session.image == nil)
                        Button("Send", action: sendText)
                            .disabled(!canSendText)
                    }
                    .padding(.horizontal, VNCMetrics.margin)
                    .padding(.bottom, VNCMetrics.spacing)
                }
                .overlay {
                    if session.image == nil {
                        ProgressView("Waiting for screen…")
                            .allowsHitTesting(false)
                    }
                }
                .toolbar {
                    Button("Disconnect", systemImage: "xmark.circle", action: disconnect)
                }
            } else {
                VStack(alignment: .leading, spacing: VNCMetrics.spacing) {
                    Form {
                        TextField("Server address", text: $host)
                        TextField("Port", text: $port)
                        SecureField("VNC password", text: $password, prompt: Text("1–8 ASCII characters"))
                    }
                    .disabled(session.connecting)
                    Text("Start droidVNC-NG on the phone and allow screen sharing and Accessibility. VNC traffic is unencrypted. Use a trusted local network or an encrypted tunnel.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let issue = session.issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Spacer()
                        if session.connecting {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Connecting")
                            Button("Cancel", action: disconnect)
                                .keyboardShortcut(.cancelAction)
                        } else {
                            Button("Connect", action: connect)
                                .keyboardShortcut(.defaultAction)
                                .disabled(connectionPort == nil)
                        }
                    }
                }
                .padding(VNCMetrics.margin)
            }
        }
        .frame(minWidth: VNCMetrics.minimumWidth, minHeight: VNCMetrics.minimumHeight)
        .onChange(of: session.connecting || session.connected) { _, active in activityChanged(active) }
        .onDisappear(perform: disconnect)
    }

    private func connect() {
        guard let connectionPort else { return }
        activityChanged(true)
        session.start(host: address, port: connectionPort, password: password)
        password = ""
    }

    private func sendText() {
        guard canSendText else { return }
        session.send(.text(text))
        text = ""
    }

    private func disconnect() {
        session.stop()
        activityChanged(false)
        password = ""
        text = ""
    }
}

private enum VNCInput: Sendable {
    case pointer(mask: UInt8, x: Int, y: Int, generation: Int, isDrag: Bool)
    case releasePointer(generation: Int)
    case press(UInt32)
    case text(String)

    var isDrag: Bool {
        if case .pointer(_, _, _, _, true) = self { return true }
        return false
    }
}

@MainActor @Observable
private final class VNCSession {
    private(set) var image: CGImage?
    private(set) var generation = 0
    private(set) var issue: String?
    private(set) var connected = false
    var connecting: Bool { client != nil && !connected }

    private var client: RFBClient?
    @ObservationIgnored private var receiver: Task<Void, Never>?
    @ObservationIgnored private var sender: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var input: AsyncStream<Void>.Continuation?
    @ObservationIgnored private var pendingInput: [VNCInput] = []

    func start(host: String, port: UInt16, password: String) {
        stop()
        issue = nil
        let client = RFBClient(host: host, port: port)
        self.client = client
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.fail(RFBError.timedOut, client: client)
        }
        receiver = Task { [weak self] in
            do {
                try await client.connect(password: password)
                guard self?.client === client else { return }
                self?.connected = true
                self?.startInput(client)
                while !Task.isCancelled {
                    let update = try await client.nextUpdate()
                    guard self?.client === client else { return }
                    switch update {
                    case .frame(let frame):
                        guard let image = Self.makeImage(frame) else { throw RFBError.invalidFrame }
                        self?.timeout?.cancel()
                        self?.timeout = nil
                        self?.image = image
                    case .resized(let generation):
                        self?.generation = generation
                        self?.image = nil
                    }
                }
            } catch {
                self?.fail(error, client: client)
            }
        }
    }

    func stop() {
        let previous = client
        client = nil
        receiver?.cancel()
        receiver = nil
        input?.finish()
        input = nil
        pendingInput.removeAll()
        sender?.cancel()
        sender = nil
        timeout?.cancel()
        timeout = nil
        connected = false
        image = nil
        generation = 0
        if let previous { Task { await previous.close() } }
    }

    func send(_ action: VNCInput) {
        guard let client, let input else { return }
        // Coalesce adjacent drag samples. A press, release, or key creates a new boundary.
        if action.isDrag, pendingInput.last?.isDrag == true {
            pendingInput[pendingInput.count - 1] = action
        } else if pendingInput.count < 128 {
            pendingInput.append(action)
        } else {
            fail(RFBError.inputBacklog, client: client)
            return
        }
        input.yield(())
    }

    private func startInput(_ client: RFBClient) {
        // The stream wakes the writer. The main-actor queue holds the actual events.
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        input = continuation
        sender = Task { [weak self] in
            do {
                for await _ in stream {
                    while let action = self?.dequeueInput(for: client) {
                        try Task.checkCancellation()
                        switch action {
                        case .pointer(let mask, let x, let y, let generation, _):
                            try await client.pointer(mask: mask, x: x, y: y, generation: generation)
                        case .releasePointer(let generation):
                            try await client.releasePointer(generation: generation)
                        case .press(let keysym):
                            try await client.press(keysym)
                        case .text(let value):
                            try await client.type(value)
                        }
                    }
                }
            } catch {
                self?.fail(error, client: client)
            }
        }
    }

    private func dequeueInput(for client: RFBClient) -> VNCInput? {
        guard self.client === client, !pendingInput.isEmpty else { return nil }
        return pendingInput.removeFirst()
    }

    private func fail(_ error: Error, client: RFBClient) {
        guard self.client === client else { return }
        stop()
        issue = error.localizedDescription
    }

    private static func makeImage(_ frame: RFBFrame) -> CGImage? {
        guard let provider = CGDataProvider(data: frame.pixels as CFData) else { return nil }
        let format = CGBitmapInfo.byteOrder32Little.union(
            CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue)
        )
        return CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: frame.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: format, provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }
}

private struct VNCDisplay: NSViewRepresentable {
    let image: CGImage?
    let generation: Int
    let send: (VNCInput) -> Void

    func makeNSView(context: Context) -> VNCDisplayView {
        VNCDisplayView()
    }

    func updateNSView(_ view: VNCDisplayView, context: Context) {
        view.generation = generation
        view.image = image
        view.send = send
    }
}

private final class VNCDisplayView: NSView {
    private var dragging = false
    var generation = 0 {
        didSet {
            if generation != oldValue { dragging = false }
        }
    }
    var send: ((VNCInput) -> Void)?
    var image: CGImage? {
        didSet {
            layer?.contents = image
            layer?.contentsGravity = .resizeAspect
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Android screen")
        setAccessibilityHelp("Click or drag on the Android screen. Use the text field to send text.")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            center.addObserver(self, selector: #selector(windowResignedKey(_:)),
                               name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        cancelDrag()
        return true
    }

    @objc private func windowResignedKey(_ notification: Notification) {
        cancelDrag()
    }

    private func cancelDrag() {
        guard dragging else { return }
        dragging = false
        send?(.releasePointer(generation: generation))
    }

    override func mouseDown(with event: NSEvent) {
        dragging = sendPointer(event, mask: 1, clamp: false)
        if dragging { window?.makeFirstResponder(self) }
    }

    override func mouseDragged(with event: NSEvent) {
        if dragging { _ = sendPointer(event, mask: 1, clamp: true, isDrag: true) }
    }

    override func mouseUp(with event: NSEvent) {
        if dragging { _ = sendPointer(event, mask: 0, clamp: true) }
        dragging = false
    }

    override func keyDown(with event: NSEvent) {
        guard image != nil, event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        let keysym: UInt32
        switch event.keyCode {
        case 36, 76: keysym = 0xff0d // Return, keypad Enter.
        case 48: keysym = 0xff09 // Tab.
        case 51: keysym = 0xff08 // Backspace.
        case 53: keysym = 0xff1b // Escape.
        case 117: keysym = 0xffff // Delete.
        case 123: keysym = 0xff51 // Left.
        case 124: keysym = 0xff53 // Right.
        case 125: keysym = 0xff54 // Down.
        case 126: keysym = 0xff52 // Up.
        default:
            super.keyDown(with: event)
            return
        }
        send?(.press(keysym))
    }

    private func sendPointer(_ event: NSEvent, mask: UInt8, clamp: Bool, isDrag: Bool = false) -> Bool {
        guard let image, bounds.width > 0, bounds.height > 0 else { return false }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let size = NSSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        let picture = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                             width: size.width, height: size.height)
        let location = convert(event.locationInWindow, from: nil)
        guard clamp || picture.contains(location) else { return false }
        let x = max(0, min(image.width - 1, Int((location.x - picture.minX) / scale)))
        let y = max(0, min(image.height - 1, Int((location.y - picture.minY) / scale)))
        send?(.pointer(mask: mask, x: x, y: y, generation: generation, isDrag: isDrag))
        return true
    }
}

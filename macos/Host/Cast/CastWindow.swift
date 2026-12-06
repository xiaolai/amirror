import AppKit
import CoreImage.CIFilterBuiltins
import Observation
import SwiftUI

struct OpenCastButton: View {
    var onOpen: () -> Void = {}
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Connect with Android Helper…", systemImage: "qrcode.viewfinder") {
            NSApp.activate()
            openWindow(id: "android-helper")
            onOpen()
        }
    }
}

struct CastWindow: View {
    @State private var session = CastSession()
    @State private var addresses: [CastAddress] = []
    @State private var selectedAddress: CastAddress?

    var body: some View {
        Group {
            if session.connected {
                VStack(spacing: 0) {
                    CastScreen(session: session)
                    Divider()
                    controls
                }
                .toolbar {
                    Button("Disconnect", systemImage: "xmark.circle") { session.stop() }
                        .keyboardShortcut(.cancelAction)
                }
            } else {
                pairing
            }
        }
        .frame(minWidth: CastMetrics.minimumWidth, minHeight: CastMetrics.minimumHeight)
        .onAppear(perform: refreshAddresses)
        .onDisappear { session.stop() }
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: CastMetrics.spacing) {
            Text("Connect with amirror Helper")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text("Connect both devices to the same network. Click Show Pairing Code, then scan it in the amirror Helper app on Android and approve screen sharing.")
                .fixedSize(horizontal: false, vertical: true)

            if addresses.count > 1 {
                Picker("Mac address", selection: $selectedAddress) {
                    ForEach(addresses) { address in
                        Text(address.label).tag(Optional(address))
                    }
                }
                .disabled(session.pairing)
            } else if let address = selectedAddress {
                LabeledContent("Mac address", value: address.label)
                    .foregroundStyle(.secondary)
            }

            if let code = session.code {
                VStack(spacing: CastMetrics.spacing) {
                    Image(code, scale: 1, label: Text("amirror Helper pairing QR code"))
                        .interpolation(.none)
                        .resizable()
                        .frame(width: CastMetrics.codeSize, height: CastMetrics.codeSize)
                        .padding(CastMetrics.codeMargin)
                        .background(.white) // QR quiet zone must remain white in either appearance.
                    Text("This code is valid for two minutes and one connection.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("amirror-helper-qr")
            } else if session.pairing {
                ProgressView("Creating a secure pairing code…")
                    .frame(maxWidth: .infinity)
            } else if selectedAddress == nil {
                Text("Connect your Mac to a local network to create a pairing code.")
                    .foregroundStyle(.secondary)
            }
            if let issue = session.issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                if session.pairing {
                    Button("Cancel Pairing") { session.stop() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Refresh Network", action: refreshAddresses)
                }
                Button("Show Pairing Code") {
                    if let selectedAddress { session.start(address: selectedAddress) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selectedAddress == nil || session.pairing)
            }
        }
        .padding(CastMetrics.margin)
        .frame(maxWidth: CastMetrics.formWidth, maxHeight: .infinity, alignment: .topLeading)
    }

    private var controls: some View {
        VStack(spacing: CastMetrics.spacing) {
            HStack(spacing: CastMetrics.spacing) {
                Button("Back", systemImage: "chevron.backward") { session.send(.back) }
                Button("Home", systemImage: "house") { session.send(.home) }
                Button("Overview", systemImage: "rectangle.on.rectangle") { session.send(.overview) }
            }
            .disabled(!session.hasFrame)
            Text("Enable control in amirror Helper on Android to use clicks, drags, and navigation.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(CastMetrics.spacing)
    }

    private func refreshAddresses() {
        let available = CastAddress.available()
        if let selectedAddress, available.contains(selectedAddress) {
            addresses = available
        } else {
            addresses = available
            selectedAddress = available.first
        }
    }
}

enum CastMetrics {
    static let windowWidth: CGFloat = 460
    static let windowHeight: CGFloat = 700
    static let minimumWidth: CGFloat = 398
    static let minimumHeight: CGFloat = 540
    static let formWidth: CGFloat = 520
    static let margin: CGFloat = 20
    static let spacing: CGFloat = 12
    static let codeSize: CGFloat = 252
    static let codeMargin: CGFloat = 20
    static let dragThreshold: CGFloat = 4
}

@MainActor @Observable
private final class CastSession {
    private(set) var code: CGImage?
    private(set) var image: CGImage?
    private(set) var issue: String?
    private(set) var connected = false
    private(set) var pairing = false
    private(set) var hasFrame = false

    @ObservationIgnored private var listener: CastListener?
    @ObservationIgnored private var consumer: Task<Void, Never>?

    func start(address: CastAddress) {
        stop()
        let (stream, continuation) = AsyncStream<CastListener.Event>.makeStream(bufferingPolicy: .bufferingNewest(1))
        do {
            let listener = try CastListener(address: address, events: continuation)
            self.listener = listener
            pairing = true
            consumer = Task { [weak self] in
                for await event in stream {
                    guard let self, self.listener === listener else { return }
                    self.receive(event)
                }
            }
            listener.start()
        } catch {
            issue = (error as? CastError ?? .identity).localizedDescription
        }
    }

    func stop() {
        listener?.stop()
        listener = nil
        consumer?.cancel()
        consumer = nil
        code = nil
        image = nil
        issue = nil
        connected = false
        pairing = false
        hasFrame = false
    }

    func send(_ gesture: CastGesture, from start: CastPoint = .zero, to end: CastPoint = .zero) {
        guard hasFrame else { return }
        listener?.send(gesture.packet(from: start, to: end))
    }

    private func receive(_ event: CastListener.Event) {
        switch event {
        case .pairing(let url):
            let filter = CIFilter.qrCodeGenerator()
            filter.message = Data(url.utf8)
            guard let output = filter.outputImage,
                  let qr = CIContext().createCGImage(output, from: output.extent) else {
                stop()
                issue = CastError.identity.localizedDescription
                return
            }
            code = qr
        case .connected:
            didConnect()
        case .frame(let image):
            // The bounded queue can replace .connected with a frame.
            didConnect()
            self.image = image
            if !hasFrame { hasFrame = true }
        case .stopped(let error):
            stop()
            issue = error.localizedDescription
        }
    }

    private func didConnect() {
        guard !connected else { return }
        connected = true
        pairing = false
        code = nil
    }
}

private struct CastScreen: View {
    let session: CastSession

    var body: some View {
        CastDisplay(image: session.image, send: session.send)
            .overlay {
                if !session.hasFrame {
                    ProgressView("Waiting for the Android screen…")
                        .allowsHitTesting(false)
                }
            }
    }
}

private struct CastDisplay: NSViewRepresentable {
    let image: CGImage?
    let send: (CastGesture, CastPoint, CastPoint) -> Void

    func makeNSView(context: Context) -> CastDisplayView { CastDisplayView() }

    func updateNSView(_ view: CastDisplayView, context: Context) {
        view.image = image
        view.send = send
    }

    static func dismantleNSView(_ view: CastDisplayView, coordinator: ()) {
        view.send = nil
        view.image = nil
    }
}

private final class CastDisplayView: NSView {
    private var start: (gesture: CastPoint, view: CGPoint)?
    var send: ((CastGesture, CastPoint, CastPoint) -> Void)?
    var image: CGImage? {
        didSet {
            if image?.width != oldValue?.width || image?.height != oldValue?.height { start = nil }
            layer?.contents = image
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Android screen")
        setAccessibilityHelp("Click or drag to control the phone after enabling control in amirror Helper.")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        start = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { start = nil }
        super.setFrameSize(newSize)
    }

    @objc private func windowResignedKey(_ notification: Notification) { start = nil }

    override func mouseDown(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        start = point(at: location, clamp: false).map { ($0, location) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        let location = convert(event.locationInWindow, from: nil)
        guard let start, let end = point(at: location, clamp: true) else { return }
        if hypot(location.x - start.view.x, location.y - start.view.y) < CastMetrics.dragThreshold {
            send?(.tap, start.gesture, start.gesture)
        } else {
            send?(.drag, start.gesture, end)
        }
    }

    private func point(at location: CGPoint, clamp: Bool) -> CastPoint? {
        guard let image, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        let rect = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
        guard clamp || rect.contains(location) else { return nil }
        let x = min(1, max(0, (location.x - rect.minX) / width))
        let y = min(1, max(0, (location.y - rect.minY) / height))
        return CastPoint(x: UInt32((x * CastPoint.scale).rounded()), y: UInt32((y * CastPoint.scale).rounded()))
    }
}

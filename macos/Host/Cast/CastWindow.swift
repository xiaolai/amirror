import AppKit
import CoreImage.CIFilterBuiltins
import Observation
import SwiftUI

private struct CastSessionKey: EnvironmentKey {
    static let defaultValue: CastSession? = nil
}

extension EnvironmentValues {
    var castSession: CastSession? {
        get { self[CastSessionKey.self] }
        set { self[CastSessionKey.self] = newValue }
    }
}

struct OpenCastButton: View {
    var onOpen: () -> Void = {}
    @Environment(\.openWindow) private var openWindow
    @Environment(\.castSession) private var session

    var body: some View {
        Button("Connect with Android Helper…", systemImage: "qrcode.viewfinder") {
            NSApp.activate()
            if session?.showExistingWindow() != true { openWindow(id: "android-helper") }
            onOpen()
        }
    }
}

struct CastWindow: View {
    let session: CastSession
    @State private var addresses: [CastAddress] = []
    @State private var selectedAddress: CastAddress?

    var body: some View {
        pairing
            .frame(minWidth: CastMetrics.minimumWidth, minHeight: CastMetrics.minimumHeight)
            .background(PairingWindowObserver(session: session, refreshAddresses: refreshAddresses))
            .onAppear(perform: refreshAddresses)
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
            } else if session.waitingForScreen {
                ProgressView("Waiting for the Android screen…")
                    .frame(maxWidth: .infinity)
            } else if session.pairing {
                ProgressView("Creating a secure pairing code…")
                    .frame(maxWidth: .infinity)
            } else if selectedAddress == nil {
                Text("Connect your Mac to a local network to create a pairing code.")
                    .foregroundStyle(.secondary)
            }
            if !session.pairing {
                Text("For remote input, enable controls in amirror Helper. If the Android screen rotates or changes size, pair again to restore controls.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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

    private func refreshAddresses() {
        addresses = CastAddress.available()
        if let selectedAddress, addresses.contains(selectedAddress) { return }
        selectedAddress = addresses.first
    }
}

private struct PairingWindowObserver: NSViewRepresentable {
    let session: CastSession
    let refreshAddresses: () -> Void

    func makeNSView(context: Context) -> WindowView { WindowView(session: session) }
    func updateNSView(_ view: WindowView, context: Context) { view.refreshAddresses = refreshAddresses }

    final class WindowView: NSView {
        weak var session: CastSession?
        var refreshAddresses: (() -> Void)?

        init(session: CastSession) {
            self.session = session
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            session?.watchPairingWindow(window)
            NotificationCenter.default.addObserver(self, selector: #selector(closed(_:)),
                                                   name: NSWindow.willCloseNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(activated(_:)),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
        }

        @objc private func closed(_ notification: Notification) {
            if let window = notification.object as? NSWindow { session?.pairingWindowClosed(window) }
        }

        @objc private func activated(_ notification: Notification) {
            guard let window, let session else { return }
            session.watchPairingWindow(window)
            if !session.pairing { refreshAddresses?() }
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
final class CastSession {
    private(set) var code: CGImage?
    private(set) var issue: String?
    private(set) var pairing = false
    private(set) var waitingForScreen = false

    @ObservationIgnored private var listener: CastListener?
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private weak var pairingWindow: NSWindow?
    @ObservationIgnored private var viewer: CastViewerWindow?

    var active: Bool { listener != nil }

    func watchPairingWindow(_ window: NSWindow) { pairingWindow = window }

    func pairingWindowClosed(_ window: NSWindow) {
        guard pairingWindow === window else { return }
        pairingWindow = nil
        if viewer == nil { stop() }
    }

    func showExistingWindow() -> Bool {
        guard let window: NSWindow = viewer ?? pairingWindow else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        return true
    }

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
        let previousViewer = viewer
        viewer = nil
        previousViewer?.onClose = nil
        previousViewer?.close()
        listener?.stop()
        listener = nil
        consumer?.cancel()
        consumer = nil
        code = nil
        issue = nil
        pairing = false
        waitingForScreen = false
    }

    private func send(_ gesture: CastGesture, from start: CastPoint = .zero, to end: CastPoint = .zero) {
        guard viewer != nil else { return }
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
            code = nil
            waitingForScreen = true
        case .frame(let image):
            show(image)
        case .stopped(let error):
            let hadViewer = viewer != nil
            stop()
            issue = error.localizedDescription
            if hadViewer { pairingWindow?.makeKeyAndOrderFront(nil) }
        }
    }

    private func show(_ image: CGImage) {
        if let viewer {
            viewer.update(image)
            return
        }

        // The bounded queue can replace .connected with the first frame.
        pairing = false
        waitingForScreen = false
        code = nil
        let viewer = CastViewerWindow(image: image, screen: pairingWindow?.screen, send: { [weak self] in
            self?.send($0, from: $1, to: $2)
        })
        viewer.onClose = { [weak self] in
            self?.viewer = nil
            self?.stop()
        }
        self.viewer = viewer
        pairingWindow?.orderOut(nil)
        viewer.show()
    }
}

private final class CastViewerWindow: NSWindow, NSWindowDelegate {
    private let display = CastDisplayView()
    private var chrome: ViewerController?
    private var needsAspectUpdate = false
    var onClose: (() -> Void)?

    init(image: CGImage, screen: NSScreen?, send: @escaping (CastGesture, CastPoint, CastPoint) -> Void) {
        let size = Self.imageSize(image)
        let screen = screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(origin: .zero, size: size)
        let usable = visible.insetBy(dx: MirrorMetrics.foldedScreenMargin, dy: MirrorMetrics.foldedScreenMargin)
        let fitted = Self.fit(size, in: CGSize(width: min(size.width, usable.width), height: min(size.height, usable.height)))
        super.init(contentRect: NSRect(x: visible.midX - fitted.width / 2, y: visible.midY - fitted.height / 2,
                                      width: fitted.width, height: fitted.height),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        title = "Android Screen"
        isReleasedWhenClosed = false
        collectionBehavior = .fullScreenPrimary
        // Match the video viewport's letterboxing in the ADB viewer.
        backgroundColor = .black
        contentView = display
        contentAspectRatio = size
        delegate = self
        display.image = image
        display.send = send
        let navigation: [PhoneControl: CastGesture] = [.back: .back, .home: .home, .recents: .overview]
        chrome = ViewerController(window: self, model: title, frameStyle: DeviceFrameStyle.plain.rawValue,
                                  feedback: ViewerFeedback(window: self), supportedControls: Set(navigation.keys),
                                  sendControl: { control in
            if let gesture = navigation[control] { send(gesture, .zero, .zero) }
        })
    }

    required init?(coder: NSCoder) { nil }

    func show() {
        makeKeyAndOrderFront(nil)
        chrome?.install()
    }

    func update(_ image: CGImage) {
        let previous = display.image.map(Self.imageSize)
        display.image = image
        let size = Self.imageSize(image)
        if let previous, previous.width * size.height == size.width * previous.height { return }
        needsAspectUpdate = true
        adaptToScreen()
    }

    func windowDidEndLiveResize(_ notification: Notification) { adaptToScreen() }

    func windowDidExitFullScreen(_ notification: Notification) { adaptToScreen() }

    func windowWillClose(_ notification: Notification) {
        chrome?.uninstall()
        chrome = nil
        display.image = nil
        display.send = nil
        let didClose = onClose
        onClose = nil
        didClose?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if modifiers == [.command, .shift], key == "k" {
            if !event.isARepeat { chrome?.presentControls() }
            return true
        }
        if modifiers == .command, key == "w" {
            if !event.isARepeat { performClose(nil) }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) { performClose(sender) }

    private func adaptToScreen() {
        guard needsAspectUpdate, !styleMask.contains(.fullScreen), !inLiveResize, let image = display.image else { return }
        needsAspectUpdate = false
        let size = Self.imageSize(image)
        contentAspectRatio = size
        let current = display.bounds.size
        let visible = (screen ?? NSScreen.main)?.visibleFrame ?? frame
        let decorations = frame.height - current.height
        let usable = visible.insetBy(dx: MirrorMetrics.foldedScreenMargin, dy: 0)
        let available = CGSize(width: usable.width, height: usable.height - decorations - CastMetrics.spacing)
        let landscapeChanged = (current.width > current.height) != (size.width > size.height)
        let preference = landscapeChanged ? CGSize(width: current.height, height: current.width) : current
        let fitted = Self.fit(size, in: CGSize(width: min(preference.width, available.width),
                                              height: min(preference.height, available.height)))
        let width = fitted.width
        let height = fitted.height + decorations
        let x = min(max(frame.midX - width / 2, usable.minX), usable.maxX - width)
        let y = min(max(frame.maxY - height, visible.minY + CastMetrics.spacing), visible.maxY - height)
        let next = NSRect(x: x, y: y, width: width, height: height)
        if next != frame { setFrame(next, display: true) }
    }

    private static func imageSize(_ image: CGImage) -> CGSize { CGSize(width: image.width, height: image.height) }

    private static func fit(_ size: CGSize, in available: CGSize) -> CGSize {
        let scale = min(max(1, available.width) / size.width, max(1, available.height) / size.height)
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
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

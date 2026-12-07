import AppKit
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
    var device: MirrorDevice? = nil
    var onOpen: () -> Void = {}
    @Environment(\.openWindow) private var openWindow
    @Environment(\.castSession) private var session

    var body: some View {
        Button(device == nil ? "Connect with Android Helper…" : "Use Android Helper…", systemImage: "qrcode.viewfinder") {
            NSApp.activate()
            if session?.prepare(device: device) != true { openWindow(id: "android-helper") }
            onOpen()
        }
    }
}

struct CastWindow: View {
    let session: CastSession
    let catalog: DeviceCatalog
    @State private var addresses: [CastAddress] = []
    @State private var selectedAddress: CastAddress?

    var body: some View {
        pairing
            .frame(minWidth: CastMetrics.minimumWidth, minHeight: CastMetrics.minimumHeight)
            .background(PairingWindowObserver(session: session, refreshAddresses: refreshAddresses))
            .onAppear(perform: refreshAddresses)
    }

    private var pairingDevices: [MirrorDevice] {
        var devices = catalog.devices
        if let target = session.target, !devices.contains(where: { $0.id == target.id }) { devices.append(target) }
        return devices
    }

    private var pairing: some View {
        Form {
            Section {
                Text("Connect both devices to the same network, then scan this pairing code in the amirror Helper app on Android and approve screen sharing.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !pairingDevices.isEmpty {
                    Picker("Mirror window", selection: Binding(get: { session.target?.id }, set: { id in
                        session.selectDevice(pairingDevices.first { $0.id == id })
                    })) {
                        Text("New window").tag(nil as String?)
                        ForEach(pairingDevices) { device in
                            Text(catalog.menuName(for: device)).tag(Optional(device.id))
                        }
                    }
                    .disabled(session.pairing)
                    if let target = session.target {
                        Text("Scan the pairing code on \(target.name).")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                if addresses.count > 1 {
                    Picker("Mac address", selection: $selectedAddress) {
                        ForEach(addresses) { address in
                            Text(address.label).tag(Optional(address))
                        }
                    }
                    .disabled(session.pairing)
                } else if let address = selectedAddress {
                    LabeledContent("Mac address", value: address.label)
                }
            } header: {
                Text("Android Helper")
            }

            Section("Pairing Code") {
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
                    ContentUnavailableView(
                        "No local network",
                        systemImage: "wifi.slash",
                        description: Text("Connect your Mac to a local network to create a pairing code.")
                    )
                }
                if !session.pairing {
                    Text("For remote input, enable controls in amirror Helper.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let issue = session.issue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section {
                HStack {
                    Spacer()
                    if session.pairing {
                        Button("Cancel Pairing", role: .cancel) { session.stop() }
                            .buttonStyle(.bordered)
                            .keyboardShortcut(.cancelAction)
                    } else {
                        Button("Refresh Network") {
                            refreshAddresses()
                            if let selectedAddress { session.start(address: selectedAddress) }
                        }
                        .buttonStyle(.bordered)
                        Button("New Pairing Code") {
                            if let selectedAddress { session.start(address: selectedAddress) }
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(selectedAddress == nil)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: CastMetrics.formWidth, maxHeight: .infinity)
    }

    private func refreshAddresses() {
        addresses = CastAddress.available()
        if let selectedAddress, addresses.contains(selectedAddress) {
            if !session.pairing && !session.active { session.start(address: selectedAddress) }
            return
        }
        selectedAddress = CastAddress.preferred(from: addresses)
        if let selectedAddress, !session.pairing && !session.active {
            session.start(address: selectedAddress)
        }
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

@MainActor @Observable
final class CastSession {
    private(set) var code: CGImage?
    private(set) var issue: String?
    private(set) var pairing = false
    private(set) var waitingForScreen = false

    private(set) var target: MirrorDevice?
    private(set) var capabilities: CastCapabilities?
    @ObservationIgnored private var sessionTarget: MirrorDevice?
    @ObservationIgnored private var pairingToken: UUID?
    @ObservationIgnored private var identityValidated = false
    @ObservationIgnored private weak var sessions: MirrorSessions?
    @ObservationIgnored private var listener: CastListener?
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private weak var pairingWindow: NSWindow?
    @ObservationIgnored private var viewer: MirrorWindow?
    @ObservationIgnored private var clipboardDeviceID: String?
    @ObservationIgnored var onClipboardConnected: ((String, String, @escaping (Data) -> Void) -> Void)?
    @ObservationIgnored var onClipboardDisconnected: ((String) -> Void)?
    @ObservationIgnored var onClipboardReceived: ((CastClipboardPacket, String, String) -> Void)?

    init(sessions: MirrorSessions) { self.sessions = sessions }

    var active: Bool { listener != nil }
    var trustedDevices: [TrustedHelperDevice] { CastTrustStore.devices() }

    func watchPairingWindow(_ window: NSWindow) { pairingWindow = window }

    func pairingWindowClosed(_ window: NSWindow) {
        guard pairingWindow === window else { return }
        pairingWindow = nil
        if viewer == nil { stop() }
    }

    func prepare(device: MirrorDevice?) -> Bool {
        if let viewer, device == nil || sessionTarget?.id == device?.id {
            viewer.show()
            return true
        }
        if pairing, target?.id != device?.id { stop() }
        selectDevice(device)
        guard let pairingWindow else { return false }
        if pairingWindow.isMiniaturized { pairingWindow.deminiaturize(nil) }
        pairingWindow.makeKeyAndOrderFront(nil)
        return true
    }

    func selectDevice(_ device: MirrorDevice?) {
        guard !pairing else { return }
        if target?.id != device?.id { issue = nil }
        target = device
    }

    func start(address: CastAddress) {
        guard !pairing else { return }
        let target = self.target
        var reservation: UUID?
        if let target {
            guard let token = sessions?.beginHelperPairing(for: target.id, cancel: { [weak self] in
                self?.stop()
            }) else {
                issue = "Stop recording before switching this mirror to Android Helper."
                return
            }
            reservation = token
        }
        let (stream, continuation) = AsyncStream<CastListener.Event>.makeStream(bufferingPolicy: .bufferingNewest(32))
        do {
            let listener = try CastListener(address: address, events: continuation)
            // Keep an existing mirror until the target is reserved and the listener is created.
            stop()
            sessionTarget = target
            pairingToken = reservation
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
            if let target, let reservation { sessions?.cancelHelperPairing(for: target.id, token: reservation) }
            issue = (error as? CastError ?? .identity).localizedDescription
        }
    }

    func stop() { stop(detaching: false) }

    private func stop(detaching: Bool) {
        let previousViewer = viewer
        let previousTarget = sessionTarget
        let previousToken = pairingToken
        if let clipID = clipboardDeviceID {
            clipboardDeviceID = nil
            onClipboardDisconnected?(clipID)
        }
        viewer = nil
        sessionTarget = nil
        pairingToken = nil
        identityValidated = false
        listener?.stop()
        listener = nil
        consumer?.cancel()
        consumer = nil
        code = nil
        issue = nil
        capabilities = nil
        pairing = false
        waitingForScreen = false
        if let previousTarget {
            if let previousToken {
                sessions?.cancelHelperPairing(for: previousTarget.id, token: previousToken)
            } else if !detaching {
                sessions?.helperEnded(for: previousTarget.id)
            }
        } else {
            previousViewer?.onClose = nil
            previousViewer?.close()
        }
    }

    private func send(_ gesture: CastGesture, from start: CastPoint = .zero, to end: CastPoint = .zero) {
        guard viewer != nil else { return }
        listener?.send(gesture.packet(from: start, to: end))
    }

    private func receive(_ event: CastListener.Event) {
        switch event {
        case .pairing(let url):
            guard let qr = CastPairingCode.image(url) else {
                stop()
                issue = CastError.identity.localizedDescription
                return
            }
            code = qr
        case .connected:
            code = nil
            waitingForScreen = true
        case .status(let status):
            handleStatus(status)
        case .clipboard(let packet):
            guard identityValidated else { return }
            let id = clipboardDeviceID ?? sessionTarget?.id ?? capabilities?.deviceId ?? "helper"
            let name = capabilities?.deviceName.isEmpty == false ? capabilities!.deviceName : (sessionTarget?.name ?? "Android Phone")
            onClipboardReceived?(packet, id, name)
        case .frame(let image):
            guard sessionTarget == nil || identityValidated else { return }
            show(image)
        case .stopped(let error):
            let hadViewer = viewer != nil
            let failedDevice = sessionTarget
            stop()
            let message = error.localizedDescription
            if !hadViewer {
                issue = message
            } else if let pairingWindow, target?.id == failedDevice?.id {
                issue = message
                pairingWindow.makeKeyAndOrderFront(nil)
            } else if let failedDevice {
                sessions?.report(message, for: failedDevice)
            } else {
                NSApp.activate()
                NSAlert(error: error).runModal()
            }
        }
    }

    private func handleStatus(_ status: CastCapabilities) {
        let validation = CastTrustStore.validateAndTrust(
            deviceID: status.deviceId,
            name: status.deviceName,
            targetADBDeviceID: sessionTarget?.id
        )
        if case .rejectedMismatch = validation {
            let error = CastError.deviceMismatch
            stop()
            issue = error.localizedDescription
            if let pairingWindow {
                pairingWindow.makeKeyAndOrderFront(nil)
            } else if let failedDevice = target {
                sessions?.report(error.localizedDescription, for: failedDevice)
            }
            return
        }
        identityValidated = true
        capabilities = status
        let clipID = sessionTarget?.id ?? (status.deviceId.isEmpty ? "helper" : "helper/\(status.deviceId)")
        if clipboardDeviceID != clipID {
            if let old = clipboardDeviceID { onClipboardDisconnected?(old) }
            clipboardDeviceID = clipID
            let name = status.deviceName.isEmpty ? (sessionTarget?.name ?? "Android Phone") : status.deviceName
            onClipboardConnected?(clipID, name) { [weak self] packet in
                self?.listener?.send(packet)
            }
        }
        if let viewer {
            if status.screenLocked {
                viewer.showHelperLocked(onCancel: { [weak self] in self?.stop() })
            }
            viewer.updateHelperCapabilities(controlsActive: status.controlsActive, blockedReason: status.blockedReason)
        }
    }

    private func show(_ image: CGImage) {
        if let viewer {
            viewer.update(image)
            if let capabilities {
                viewer.updateHelperCapabilities(
                    controlsActive: capabilities.controlsActive,
                    blockedReason: capabilities.blockedReason
                )
            }
            return
        }

        // The bounded queue can replace .connected with the first frame.
        pairing = false
        waitingForScreen = false
        code = nil
        let send: (CastGesture, CastPoint, CastPoint) -> Void = { [weak self] in
            self?.send($0, from: $1, to: $2)
        }
        let controlsActive = capabilities?.controlsActive ?? true
        let blockedReason = capabilities?.blockedReason ?? ""
        let viewer: MirrorWindow
        if let device = sessionTarget {
            guard let pairingToken,
                  let window = sessions?.useHelper(for: device, token: pairingToken,
                                                   controlsActive: controlsActive,
                                                   blockedReason: blockedReason,
                                                   send: send, stop: { [weak self] in
                self?.stop(detaching: true)
            }) else {
                stop()
                issue = "Stop recording before switching this mirror to Android Helper."
                return
            }
            self.pairingToken = nil
            viewer = window
        } else {
            let title = capabilities?.deviceName.isEmpty == false ? capabilities!.deviceName : "Android Screen"
            viewer = MirrorWindow(title: title, screen: pairingWindow?.screen)
            viewer.installHelper(model: title, switchToADB: nil,
                                 controlsActive: controlsActive, blockedReason: blockedReason, send: send)
            viewer.onClose = { [weak self] in
                self?.viewer = nil
                self?.stop()
            }
        }
        self.viewer = viewer
        pairingWindow?.orderOut(nil)
        viewer.update(image)
        viewer.show()
    }
}

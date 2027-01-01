import AmirrorCoreFFI
import CoreImage.CIFilterBuiltins
import Network
import Observation
import SwiftUI

/// Live Bonjour/mDNS coordinator for Android 11+ Wireless Debugging QR pairing.
/// Browses `_adb-tls-pairing._tcp` and `_adb-tls-connect._tcp` and auto-pairs when the phone
/// advertises our generated `amirror-<8hex>` service name.
@Observable
@MainActor
final class WirelessPairingCoordinator {
    var credentials = WirelessAdbHelper.generatePairingCredentials()
    var pairingStatus = SpinaStrings.tr("wifi_waiting_qr_scan")
    var isWorking = false
    var lastError: String?
    var pairedHostIP: String?
    var hasPairedCurrentToken = false

    private var pairingBrowser: NWBrowser?
    private var connectBrowser: NWBrowser?
    private var resolvingConnections: [NWConnection] = []
    private var resolvingConnectNames = Set<String>()
    private var attemptedEndpoints = Set<String>()
    private weak var appState: AppState?
    private var autoConnectPending = false
    private var generation: UInt64 = 0

    func start(state: AppState) {
        self.appState = state
        stopBrowsers()
        generation &+= 1
        let gen = generation
        attemptedEndpoints.removeAll()
        resolvingConnectNames.removeAll()
        hasPairedCurrentToken = false
        autoConnectPending = false
        pairedHostIP = nil
        lastError = nil
        pairingStatus = SpinaStrings.tr("wifi_waiting_qr_scan")

        let pParams = NWParameters.tcp
        pParams.includePeerToPeer = true
        let pBrowser = NWBrowser(
            for: .bonjour(type: "_adb-tls-pairing._tcp", domain: nil),
            using: pParams
        )
        pBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.handlePairingResults(results, generation: gen)
            }
        }
        pBrowser.stateUpdateHandler = { [weak self] newState in
            Task { @MainActor in
                guard let self, self.generation == gen else { return }
                if case let .failed(err) = newState {
                    self.lastError = SpinaStrings.tr("wifi_status_bonjour_unavail_fmt").replacingOccurrences(of: "{reason}", with: err.localizedDescription)
                }
            }
        }
        pairingBrowser = pBrowser
        pBrowser.start(queue: .main)

        let cParams = NWParameters.tcp
        cParams.includePeerToPeer = true
        let cBrowser = NWBrowser(
            for: .bonjour(type: "_adb-tls-connect._tcp", domain: nil),
            using: cParams
        )
        cBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in
                self?.handleConnectResults(results, generation: gen)
            }
        }
        connectBrowser = cBrowser
        cBrowser.start(queue: .main)
    }

    func regenerate(state: AppState) {
        credentials = WirelessAdbHelper.generatePairingCredentials()
        start(state: state)
    }

    func stop() {
        generation &+= 1
        stopBrowsers()
    }

    private func stopBrowsers() {
        pairingBrowser?.cancel()
        pairingBrowser = nil
        connectBrowser?.cancel()
        connectBrowser = nil
        for conn in resolvingConnections {
            conn.cancel()
        }
        resolvingConnections.removeAll()
        resolvingConnectNames.removeAll()
    }

    private func handlePairingResults(_ results: Set<NWBrowser.Result>, generation gen: UInt64) {
        guard self.generation == gen, !hasPairedCurrentToken else { return }
        let targetService = credentials.serviceName
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            guard name.contains(targetService) else { continue }
            let key = "pair:\(name)"
            guard attemptedEndpoints.insert(key).inserted else { continue }
            pairingStatus = SpinaStrings.tr("wifi_status_phone_detected")
            resolveEndpoint(result.endpoint, generation: gen) { [weak self] host, port in
                Task { @MainActor in
                    guard let self, self.generation == gen, !self.hasPairedCurrentToken else { return }
                    guard let hostPort = Self.formatHostPort(host: host, port: port, client: self.appState?.coreClient) else {
                        self.lastError = SpinaStrings.tr(self.appState?.coreClient == nil ? "core_unavailable" : "wifi_status_resolve_failed")
                        return
                    }
                    await self.executeAutoPair(host: host, hostPort: hostPort, generation: gen)
                }
            }
        }
    }

    nonisolated static func shouldAttemptConnect(
        serviceName: String,
        resolvedHost: String,
        expectedPairedHost: String?,
        attempted: Set<String>
    ) -> Bool {
        let key = "connect:\(serviceName)"
        guard !attempted.contains(key) else { return false }
        if let expectedPairedHost,
           stripZone(resolvedHost) != stripZone(expectedPairedHost) {
            return false
        }
        return true
    }

    private func handleConnectResults(_ results: Set<NWBrowser.Result>, generation gen: UInt64) {
        guard self.generation == gen, autoConnectPending else { return }
        for result in results {
            guard case let .service(name, _, _, _) = result.endpoint else { continue }
            let key = "connect:\(name)"
            guard !attemptedEndpoints.contains(key),
                  resolvingConnectNames.insert(key).inserted else { continue }
            resolveEndpoint(result.endpoint, generation: gen) { [weak self] host, port in
                Task { @MainActor in
                    guard let self, self.generation == gen else { return }
                    self.resolvingConnectNames.remove(key)
                    guard self.autoConnectPending else { return }
                    guard Self.shouldAttemptConnect(
                        serviceName: name,
                        resolvedHost: host,
                        expectedPairedHost: self.pairedHostIP,
                        attempted: self.attemptedEndpoints
                    ) else {
                        return
                    }
                    guard let state = self.appState,
                          let hostPort = Self.formatHostPort(host: host, port: port, client: state.coreClient) else { return }
                    self.attemptedEndpoints.insert(key)
                    self.autoConnectPending = false
                    self.pairingStatus = SpinaStrings.tr("wifi_status_connecting_to_fmt").replacingOccurrences(of: "{addr}", with: hostPort)
                    let result = await state.connectWirelessAdb(hostPort: hostPort)
                    guard self.generation == gen else { return }
                    switch result {
                    case .success:
                        self.lastError = nil
                        self.pairingStatus = SpinaStrings.tr("wifi_status_connected_to_fmt").replacingOccurrences(of: "{addr}", with: hostPort)
                    case let .failure(err):
                        self.attemptedEndpoints.remove(key)
                        self.autoConnectPending = true
                        self.lastError = err.message
                    }
                }
            }
        }
    }

    private func executeAutoPair(host: String, hostPort: String, generation gen: UInt64) async {
        guard self.generation == gen, let state = appState else { return }
        isWorking = true
        lastError = nil
        pairingStatus = SpinaStrings.tr("wifi_status_pairing_with_fmt").replacingOccurrences(of: "{addr}", with: hostPort)
        let res = await state.runAdbPair(hostPort: hostPort, passwordOrCode: credentials.password)
        guard self.generation == gen else { return }
        isWorking = false
        switch res {
        case .success:
            hasPairedCurrentToken = true
            pairedHostIP = host
            autoConnectPending = true
            pairingStatus = SpinaStrings.tr("wifi_status_paired_waiting_fmt").replacingOccurrences(of: "{addr}", with: hostPort)
            // Re-scan already-discovered connect services because browseResultsChangedHandler
            // may not re-fire if _adb-tls-connect._tcp arrived before pairing finished.
            if let existing = connectBrowser?.browseResults, !existing.isEmpty {
                handleConnectResults(existing, generation: gen)
            }
        case let .failure(err):
            lastError = err.message
            pairingStatus = SpinaStrings.tr("wifi_pairing_failed")
        }
    }

    private func resolveEndpoint(
        _ endpoint: NWEndpoint,
        generation gen: UInt64,
        completion: @escaping @Sendable (String, UInt16) -> Void
    ) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        resolvingConnections.append(conn)
        conn.stateUpdateHandler = { [weak self, weak conn] newState in
            guard let conn else { return }
            switch newState {
            case .ready:
                if case let .hostPort(host, port) = conn.currentPath?.remoteEndpoint {
                    completion("\(host)", port.rawValue)
                }
                conn.cancel()
                Task { @MainActor in
                    self?.resolvingConnections.removeAll { $0 === conn }
                }
            case .failed, .cancelled:
                Task { @MainActor in
                    guard let self, self.generation == gen else { return }
                    self.resolvingConnections.removeAll { $0 === conn }
                }
            default:
                break
            }
        }
        conn.start(queue: .main)
    }

    private nonisolated static func stripZone(_ host: String) -> String {
        host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
    }

    private nonisolated static func formatHostPort(
        host: String,
        port: UInt16,
        client: AmirrorCoreClient?
    ) -> String? {
        guard let client else { return nil }
        let clean = stripZone(host)
        let candidate = clean.contains(":") ? "[\(clean)]:\(port)" : "\(clean):\(port)"
        return WirelessAdbHelper.validateHostPort(candidate, client: client)
    }
}

struct WirelessAdbSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var coordinator = WirelessPairingCoordinator()

    @State private var manualHostPort = ""
    @State private var manualPairCode = ""
    @State private var manualConnectHostPort = ""
    @State private var endpointAlias = ""
    @State private var usbAlias = ""
    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    @State private var isBusy = false
    @State private var showManualPairing = false

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space12) {
            HStack {
                Text(SpinaStrings.tr("wifi_title"))
                    .font(.title3)
                Spacer()
                if isBusy || coordinator.isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: AppleDesignTokens.space16) {
                    qrPairingSection
                    Divider()
                    usbToWifiSection
                    Divider()
                    savedEndpointsSection
                }
                .padding(.trailing, AppleDesignTokens.space4)
            }

            if let feedbackMessage {
                Label(
                    feedbackMessage,
                    systemImage: feedbackIsError ? "exclamationmark.triangle" : "checkmark.circle"
                )
                .font(.caption)
                .foregroundStyle(feedbackIsError ? Color.orange : Color.secondary)
                .textSelection(.enabled)
            }

            HStack {
                Spacer()
                Button(SpinaStrings.tr("common_done")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(AppleDesignTokens.space16)
        .frame(
            minWidth: AppleDesignTokens.wirelessSheetMinWidth,
            idealWidth: AppleDesignTokens.wirelessSheetIdealWidth,
            minHeight: AppleDesignTokens.wirelessSheetMinHeight,
            idealHeight: AppleDesignTokens.wirelessSheetIdealHeight
        )
        .onAppear {
            if !AppState.isPreviewDevicesEnabled {
                coordinator.start(state: state)
            }
        }
        .onDisappear {
            coordinator.stop()
        }
    }

    private var qrPairingSection: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space10) {
            HStack(alignment: .top, spacing: AppleDesignTokens.space16) {
                qrPreview
                    .frame(width: AppleDesignTokens.qrCodeSize, height: AppleDesignTokens.qrCodeSize)
                    .padding(AppleDesignTokens.qrCodePadding)
                    .background(AppleDesignTokens.controlBackground)
                    .clipShape(RoundedRectangle(cornerRadius: AppleDesignTokens.radiusMedium))

                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    Text(SpinaStrings.tr("wifi_qr_pairing_title"))
                        .font(.headline)
                    Text(SpinaStrings.tr("wifi_qr_instructions"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    LabeledContent(SpinaStrings.tr("wifi_service")) {
                        Text(coordinator.credentials.serviceName)
                            .font(.caption)
                            .fontDesign(.monospaced)
                    }
                    Text(coordinator.pairingStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let err = coordinator.lastError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    HStack(spacing: AppleDesignTokens.space8) {
                        Button(SpinaStrings.tr("wifi_new_qr")) {
                            coordinator.regenerate(state: state)
                        }
                        .adaptiveGlassButton(prominent: true)

                        Button(SpinaStrings.tr(showManualPairing ? "wifi_hide_manual_code" : "wifi_manual_code")) {
                            showManualPairing.toggle()
                        }
                        .adaptiveGlassButton()
                    }
                }
            }

            if showManualPairing {
                HStack(spacing: AppleDesignTokens.space8) {
                    TextField(SpinaStrings.tr("wifi_pairing_host_port"), text: $manualHostPort)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: AppleDesignTokens.wirelessHostFieldWidth)
                    TextField(SpinaStrings.tr("wifi_six_digit_code"), text: $manualPairCode)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: AppleDesignTokens.wirelessCodeFieldWidth)
                    Button(SpinaStrings.tr("common_pair")) {
                        Task { await runManualPair() }
                    }
                    .disabled(isBusy)
                }
            }
        }
    }

    private var usbToWifiSection: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
            Text(SpinaStrings.tr("wifi_usb_to_wifi"))
                .font(.headline)
            let usbDevices = state.onlineUsbDevices
            if usbDevices.isEmpty {
                Text(SpinaStrings.tr("wifi_usb_to_wifi_hint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(usbDevices) { dev in
                    HStack(spacing: AppleDesignTokens.space8) {
                        Image(systemName: "cable.connector")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                            Text(dev.displayName)
                                .font(.body.weight(.medium))
                            Text(dev.serial)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .fontDesign(.monospaced)
                        }
                        Spacer()
                        TextField(SpinaStrings.tr("wifi_save_name_opt"), text: $usbAlias)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: AppleDesignTokens.wirelessAliasFieldWidth)
                        Button(SpinaStrings.tr("wifi_switch_to_wifi")) {
                            Task { await runUsbToWifi(device: dev) }
                        }
                        .adaptiveGlassButton()
                        .disabled(isBusy)
                    }
                }
            }
        }
    }

    private var savedEndpointsSection: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
            Text(SpinaStrings.tr("wifi_saved_endpoints"))
                .font(.headline)
            HStack(spacing: AppleDesignTokens.space8) {
                TextField(SpinaStrings.tr("wifi_alias_opt"), text: $endpointAlias)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: AppleDesignTokens.wirelessAliasFieldWidth)
                TextField("192.0.2.42:5555", text: $manualConnectHostPort)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: AppleDesignTokens.wirelessHostFieldWidth)
                Button(SpinaStrings.tr("common_connect")) {
                    Task { await runConnectEndpoint(hostPort: manualConnectHostPort, saveAlias: endpointAlias) }
                }
                .adaptiveGlassButton(prominent: true)
                .disabled(isBusy)
                Button(SpinaStrings.tr("common_save")) {
                    saveEnteredEndpoint()
                }
                .adaptiveGlassButton()
            }

            if state.wirelessEndpoints.isEmpty {
                Text(SpinaStrings.tr("wifi_no_saved_endpoints"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(state.wirelessEndpoints) { entry in
                    HStack(spacing: AppleDesignTokens.space8) {
                        Image(systemName: "wifi")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                            Text(entry.alias)
                                .font(.body.weight(.medium))
                            HStack(spacing: AppleDesignTokens.space6) {
                                Text(entry.hostPort)
                                    .font(.caption)
                                    .fontDesign(.monospaced)
                                    .foregroundStyle(.secondary)
                                if let hw = entry.hardwareSerial, !hw.isEmpty {
                                    Text(hw)
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        Spacer()
                        Button(SpinaStrings.tr("common_connect")) {
                            Task { await runConnectEndpoint(hostPort: entry.hostPort, saveAlias: nil) }
                        }
                        .adaptiveGlassButton()
                        .disabled(isBusy)
                        Button(SpinaStrings.tr("common_delete"), role: .destructive) {
                            state.deleteWirelessEndpoint(id: entry.id)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, AppleDesignTokens.rowVerticalPadding)
                }
            }
        }
    }

    @ViewBuilder
    private var qrPreview: some View {
        if let cgImage = Self.makeQRCode(coordinator.credentials.qrPayload) {
            Image(decorative: cgImage, scale: 1)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .accessibilityLabel("Wireless ADB Pairing QR Code")
        } else {
            Image(systemName: "qrcode")
                .font(.system(size: AppleDesignTokens.heroIconSize))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func runManualPair() async {
        isBusy = true
        let res = await state.pairWirelessAdb(hostPort: manualHostPort, code: manualPairCode)
        isBusy = false
        switch res {
        case let .success(msg):
            feedbackIsError = false
            feedbackMessage = SpinaStrings.tr("wifi_status_paired_enter_fmt").replacingOccurrences(of: "{msg}", with: msg)
            manualPairCode = ""
        case let .failure(err):
            feedbackIsError = true
            feedbackMessage = err.message
        }
    }

    private func runUsbToWifi(device: AndroidDeviceRow) async {
        isBusy = true
        let res = await state.enableWirelessAdb(usbSerial: device.serial, alias: usbAlias.isEmpty ? device.displayName : usbAlias)
        isBusy = false
        switch res {
        case let .success(hostPort):
            feedbackIsError = false
            feedbackMessage = SpinaStrings.tr("wifi_status_connected_to_fmt").replacingOccurrences(of: "{addr}", with: hostPort)
            usbAlias = ""
        case let .failure(err):
            feedbackIsError = true
            feedbackMessage = err.message
        }
    }

    private func saveEnteredEndpoint() {
        guard let client = state.coreClient,
              let valid = WirelessAdbHelper.validateHostPort(manualConnectHostPort, client: client) else {
            feedbackIsError = true
            feedbackMessage = SpinaStrings.tr(state.coreClient == nil ? "core_unavailable" : "wifi_status_invalid_endpoint")
            return
        }
        state.saveWirelessEndpoint(alias: endpointAlias, hostPort: valid)
        feedbackIsError = false
        feedbackMessage = SpinaStrings.tr("wifi_status_saved_fmt").replacingOccurrences(of: "{addr}", with: valid)
        endpointAlias = ""
        manualConnectHostPort = ""
    }

    private func runConnectEndpoint(hostPort: String, saveAlias: String?) async {
        isBusy = true
        let res = await state.connectWirelessAdb(hostPort: hostPort, saveAlias: saveAlias)
        isBusy = false
        switch res {
        case let .success(connected):
            feedbackIsError = false
            feedbackMessage = SpinaStrings.tr("wifi_status_connected_to_fmt").replacingOccurrences(of: "{addr}", with: connected)
        case let .failure(err):
            feedbackIsError = true
            feedbackMessage = err.message
        }
    }

    static func makeQRCode(_ text: String) -> CGImage? {
        guard !text.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

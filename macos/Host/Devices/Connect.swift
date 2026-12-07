import Darwin
import Foundation
import SwiftUI

struct ADBEndpoint: Equatable, Hashable, Sendable {
    let address: String

    init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = text.lastIndex(of: ":") else { return nil }
        let host = String(text[..<colon])
        let digits = text[text.index(after: colon)...]
        guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let port = UInt16(digits), port > 0 else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") {
            var value = in6_addr()
            let address = String(host.dropFirst().dropLast())
            guard inet_pton(AF_INET6, address, &value) == 1 else { return nil }
        } else {
            let labels = host.split(separator: ".", omittingEmptySubsequences: false)
            guard !host.isEmpty, host.utf8.count <= 253,
                  labels.allSatisfy({ label in
                      !label.isEmpty && label.utf8.count <= 63 &&
                      label.first != "-" && label.last != "-" &&
                      label.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
                  }) else { return nil }
            if host.allSatisfy({ $0 == "." || $0.isNumber }) {
                var value = in_addr()
                guard inet_pton(AF_INET, host, &value) == 1 else { return nil }
            }
        }
        address = "\(host):\(port)"
    }
}

enum ConnectMethod: String, CaseIterable {
    case qr, nearby, usb, pair, connect

    var title: Text {
        switch self {
        case .qr: Text("ADB QR")
        case .nearby: Text("Nearby")
        case .usb: Text("USB")
        case .pair: Text("Pair with code")
        case .connect: Text("Connect")
        }
    }
}

enum UnifiedQRMode: String, CaseIterable {
    case helper, adb

    var title: String {
        switch self {
        case .helper: "amirror Helper QR"
        case .adb: "ADB Wireless QR"
        }
    }
}

enum AdvancedConnectTab: String, CaseIterable {
    case pair, connect, nearby, usb

    var title: String {
        switch self {
        case .pair: "Pair Code"
        case .connect: "IP:Port"
        case .nearby: "Nearby"
        case .usb: "USB Setup"
        }
    }
}

struct ConnectError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum ADBConnection {
    static func validCode(_ code: String) -> Bool {
        code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func perform(endpoint: ADBEndpoint, code: String?, adb: String,
                        serverPort: Int? = nil, timeout: Duration = .seconds(18)) async throws {
        if let code, !validCode(code) {
            throw ConnectError(message: "Enter the six digits shown on the phone.")
        }

        _ = try await handshake(endpoint: endpoint, secret: code, adb: adb, serverPort: serverPort, timeout: timeout)
    }

    static func handshake(endpoint: ADBEndpoint, secret: String?, adb: String,
                          serverPort: Int? = nil, timeout: Duration = .seconds(18)) async throws -> String? {
        let port = await resolvePort(serverPort)
        let isPairing = secret != nil
        let arguments = [isPairing ? "pair" : "connect", endpoint.address]
        let output = try await run(adb, port: port, arguments: arguments, input: secret, timeout: timeout)
        let expected = isPairing ? ["successfully paired to "] : ["connected to ", "already connected to "]
        let lines = output.text.lowercased().components(separatedBy: .newlines).map {
            $0.replacingOccurrences(of: "enter pairing code:", with: "").trimmingCharacters(in: .whitespaces)
        }
        guard output.status == 0, lines.contains(where: { line in expected.contains(where: line.hasPrefix) }) else {
            if isPairing {
                throw ConnectError(message: "Pairing failed. Open “Pair device with pairing code” again and enter its current address, port, and code.")
            }
            let reason = output.text.lowercased()
            if reason.contains("refused") {
                throw ConnectError(message: "The device refused this port. Turn on Wireless debugging and use the current connection port from its main screen.")
            }
            if reason.contains("authenticate") || reason.contains("unauthorized") {
                throw ConnectError(message: "The phone needs authorization. Unlock it and approve this Mac or pair again.")
            }
            throw ConnectError(message: "Device unreachable. Check the address and port and that Wi-Fi or your private network is connected, then retry.")
        }
        if !isPairing {
            let deadline = ContinuousClock.now.advanced(by: min(timeout, .seconds(4)))
            while true {
                let state = try await run(adb, port: port, arguments: ["-s", endpoint.address, "get-state"], input: nil, timeout: timeout)
                let text = state.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if state.status == 0 && text == "device" { break }
                if text.localizedCaseInsensitiveContains("unauthorized") {
                    throw ConnectError(message: "The phone is waiting for authorization. Unlock it, approve this Mac, then retry.")
                }
                if ContinuousClock.now >= deadline {
                    throw ConnectError(message: "ADB reached the address, but the phone is offline. Check its wireless debugging port, or reconnect its USB cable, then retry.")
                }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        guard isPairing, let start = output.text.range(of: "[guid="),
              let end = output.text[start.upperBound...].firstIndex(of: "]") else { return nil }
        return String(output.text[start.upperBound..<end])
    }

    static func services(adb: String, serverPort: Int? = nil) async throws -> [WirelessService] {
        let port = await resolvePort(serverPort)
        let result = try await run(adb, port: port, arguments: ["mdns", "services"], input: nil, timeout: .seconds(5))
        guard result.status == 0, result.text.contains("List of discovered mdns services") else {
            throw ConnectError(message: "Nearby discovery is unavailable. Check Local Network access for amirror or use Connect with an address.")
        }
        return WirelessService.parse(result.text)
    }

    // Pairing and connection are separate services. Only follow the device GUID
    // from the completed pairing handshake; another phone may share its host.
    static func finishPairing(guid: String?, adb: String, serverPort: Int? = nil,
                              wait: Duration = .seconds(12),
                              interval: Duration = .seconds(1)) async throws -> Bool {
        guard let guid, !guid.isEmpty else { return false }
        let port = await resolvePort(serverPort)
        let deadline = ContinuousClock.now.advanced(by: wait)
        let instance = guid + "._adb-tls-connect._tcp"
        repeat {
            try Task.checkCancellation()
            let list = try? await run(adb, port: port, arguments: ["devices"], input: nil, timeout: .seconds(3))
            try Task.checkCancellation()
            if list?.text.split(whereSeparator: \.isNewline).contains(where: { row in
                let fields = row.split(whereSeparator: \.isWhitespace)
                return fields.count == 2 && (fields[0] == instance || fields[0] == instance + ".") && fields[1] == "device"
            }) == true { return true }
            let found = (try? await services(adb: adb, serverPort: port)) ?? []
            try Task.checkCancellation()
            if let target = found.first(where: { $0.kind == .connect && $0.name == guid }) {
                try await perform(endpoint: target.endpoint, code: nil, adb: adb, serverPort: port)
                return true
            }
            if ContinuousClock.now >= deadline { return false }
            try await Task.sleep(for: interval)
        } while true
    }

    private static func resolvePort(_ explicit: Int?) async -> Int {
        if let explicit, (1...65535).contains(explicit) { return explicit }
        return await DeviceDiscovery.preferredADBPort()
    }

    private struct Output: Sendable {
        let text: String
        let status: Int32
    }

    private static func run(_ path: String, port: Int, arguments: [String], input: String?,
                            timeout: Duration) async throws -> Output {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: path)
            child.arguments = ["-P", String(port)] + arguments
            child.environment = DeviceDiscovery.localADBEnvironment
            let output = Pipe()
            child.standardOutput = output
            child.standardError = output
            // Feed the short-lived secret over stdin before spawn; it never enters argv.
            if let input {
                let stdin = Pipe()
                try stdin.fileHandleForWriting.write(contentsOf: Data((input + "\n").utf8))
                try stdin.fileHandleForWriting.close()
                child.standardInput = stdin.fileHandleForReading
            } else {
                child.standardInput = FileHandle.nullDevice
            }
            do { try child.run() } catch {
                throw ConnectError(message: "ADB could not start. Reopen amirror and try again.")
            }
            let reader = Task.detached { output.fileHandleForReading.readDataToEndOfFile() }
            do {
                let deadline = ContinuousClock.now.advanced(by: timeout)
                while child.isRunning {
                    try Task.checkCancellation()
                    if ContinuousClock.now >= deadline {
                        throw ConnectError(message: "The device didn’t respond in time. Check that both devices can reach each other and try again.")
                    }
                    try await Task.sleep(for: .milliseconds(80))
                }
            } catch {
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                child.waitUntilExit()
                throw error
            }
            let data = await reader.value
            try Task.checkCancellation()
            return Output(text: String(decoding: data, as: UTF8.self), status: child.terminationStatus)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

@MainActor
struct ConnectView: View {
    let catalog: DeviceCatalog?
    let sessions: MirrorSessions?
    let onConnected: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.castSession) private var castSession

    @State private var qrMode = UnifiedQRMode.helper
    @State private var addresses: [CastAddress] = []
    @State private var selectedAddress: CastAddress?
    @State private var showAdvanced = false
    @State private var advancedTab = AdvancedConnectTab.pair
    @State private var pairAddress = ""
    @State private var connectAddress = ""
    @State private var endpointName = ""
    @State private var code = ""
    @State private var qr = WirelessQR()
    @State private var expired = false
    @State private var services: [WirelessService] = []
    @State private var discoveryError: String?
    @State private var message: String?
    @State private var pairedGUID: String?
    @State private var progress: String?
    @State private var job: Task<Void, Never>?
    @AppStorage(SavedEndpoints.key) private var savedData = Data()

    init(catalog: DeviceCatalog? = nil, sessions: MirrorSessions? = nil, onConnected: @escaping () -> Void) {
        self.catalog = catalog
        self.sessions = sessions
        self.onConnected = onConnected
    }

    private var saved: [SavedEndpoint] { SavedEndpoints.decode(savedData) }
    private var pairEndpoint: ADBEndpoint? { ADBEndpoint(pairAddress) }
    private var connectEndpoint: ADBEndpoint? { ADBEndpoint(connectAddress) }
    private var attempting: Bool { progress != nil }
    private var onlineDevices: [MirrorDevice] { catalog?.devices.filter(\.online) ?? [] }
    private var nearbyConnectServices: [WirelessService] { services.filter { $0.kind == .connect } }
    private var trustedHelpers: [TrustedHelperDevice] { CastTrustStore.devices() }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: ConnectMetrics.rowSpacing) {
                Text("Connect Phone")
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Plug in via USB for 1-tap mirroring, or scan the live QR code below on the same Wi-Fi.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding([.top, .horizontal], ConnectMetrics.inset)
            .padding(.bottom, ConnectMetrics.rowSpacing)

            Form {
                if !onlineDevices.isEmpty || !nearbyConnectServices.isEmpty {
                    Section("Ready to Connect") {
                        ForEach(onlineDevices) { device in
                            HStack(spacing: ConnectMetrics.rowSpacing) {
                                Image(systemName: device.isEmulator ? "macwindow" : "smartphone")
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading) {
                                    Text(device.name).font(.body.weight(.medium)).lineLimit(1)
                                    Text(device.detail).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                let isActive = sessions?.active.contains(device.id) == true
                                if isActive {
                                    Button("Show") {
                                        sessions?.showOrStart(device)
                                        dismiss()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                } else {
                                    Button("Mirror") {
                                        sessions?.showOrStart(device)
                                        dismiss()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                        }
                        ForEach(nearbyConnectServices) { service in
                            HStack(spacing: ConnectMetrics.rowSpacing) {
                                Image(systemName: "wifi")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading) {
                                    Text(verbatim: service.name).font(.body.weight(.medium)).lineLimit(1)
                                    Text(verbatim: service.endpoint.address).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Connect") { startConnection(service.endpoint) }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                }

                Section("Wireless Pairing") {
                    Picker("Wireless pairing mode", selection: $qrMode) {
                        ForEach(UnifiedQRMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: .infinity)

                    if qrMode == .helper {
                        helperQRCard
                    } else {
                        adbQRCard
                    }
                }

                if !trustedHelpers.isEmpty {
                    Section("Trusted Helper Phones") {
                        ForEach(trustedHelpers) { trusted in
                            HStack(spacing: ConnectMetrics.rowSpacing) {
                                Image(systemName: "checkmark.shield")
                                    .foregroundStyle(.secondary)
                                Text(trusted.name)
                                    .font(.callout)
                                Spacer()
                                Button("Forget", role: .destructive) {
                                    CastTrustStore.forget(deviceID: trusted.deviceID)
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                            }
                        }
                    }
                }

                Section {
                    advancedDisclosureSection
                }
            }
            .formStyle(.grouped)
            .disabled(attempting)

            if let message {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, ConnectMetrics.inset)
                    .padding(.top, ConnectMetrics.rowSpacing)
            }

            if let pairedGUID {
                HStack(spacing: ConnectMetrics.rowSpacing) {
                    Label("Paired with this Mac", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer()
                    Button("Retry Connection") { retryPairedGUID(pairedGUID) }
                        .buttonStyle(.borderedProminent)
                        .disabled(attempting)
                }
                .padding(.horizontal, ConnectMetrics.inset)
                .padding(.top, ConnectMetrics.rowSpacing)
            }

            Divider()

            HStack {
                if let progress { ProgressView(progress).controlSize(.small) }
                Spacer()
                Button("Close") { close() }
                    .keyboardShortcut(.cancelAction)
                    .buttonStyle(.bordered)
            }
            .padding(ConnectMetrics.inset)
        }
        .frame(minWidth: ConnectMetrics.minimumWidth, idealWidth: ConnectMetrics.idealWidth,
               minHeight: ConnectMetrics.minimumHeight, idealHeight: ConnectMetrics.idealHeight, alignment: .topLeading)
        .onAppear { prepareHelperQR() }
        .onChange(of: qrMode) { _, mode in
            message = nil
            if mode == .helper {
                prepareHelperQR()
            } else {
                castSession?.stop()
                qr = WirelessQR()
                expired = false
            }
        }
        .onChange(of: selectedAddress) { _, next in
            guard qrMode == .helper, let next, let castSession else { return }
            castSession.stop()
            castSession.start(address: next)
        }
        .task(id: "\(qrMode.rawValue)|\(showAdvanced)|\(qr.name)") {
            await discoverADBServices()
        }
        .onDisappear {
            job?.cancel()
            code = ""
            if castSession?.pairing == true && castSession?.waitingForScreen == false {
                castSession?.stop()
            }
        }
    }

    @ViewBuilder
    private var helperQRCard: some View {
        VStack(spacing: ConnectMetrics.paragraphGap) {
            Text("Scan with amirror Helper on Android — no developer options needed.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if let castSession {
                if let codeImage = castSession.code {
                    qrImageView(codeImage, label: "amirror Helper pairing QR code")
                    Text("Live pairing code — valid for 2 minutes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if castSession.waitingForScreen {
                    ProgressView("Connected — approve screen sharing on your phone…")
                        .controlSize(.regular)
                } else if castSession.pairing {
                    ProgressView("Preparing secure QR code…")
                        .controlSize(.regular)
                } else if selectedAddress == nil {
                    Text("Connect your Mac to Wi-Fi or Ethernet to generate a pairing code.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Refresh Network") { prepareHelperQR() }
                        .buttonStyle(.bordered)
                } else {
                    Button("Refresh Pairing Code") {
                        if let selectedAddress { castSession.start(address: selectedAddress) }
                    }
                    .buttonStyle(.borderedProminent)
                }

                if let issue = castSession.issue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Open Connect Phone from the Devices window to pair with amirror Helper.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if addresses.count > 1, let selectedAddress {
                HStack {
                    Menu("Network: \(selectedAddress.label)") {
                        ForEach(addresses) { address in
                            Button(address.label) { self.selectedAddress = address }
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var adbQRCard: some View {
        VStack(spacing: ConnectMetrics.paragraphGap) {
            Text("Scan in Android Settings → Developer options → Wireless debugging → Pair device with QR code.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if expired {
                Button("Refresh ADB QR Code") {
                    qr = WirelessQR()
                    expired = false
                }
                .buttonStyle(.borderedProminent)
            } else if let image = qr.image {
                qrImageView(image, label: "Wireless debugging pairing QR code")
                if !attempting {
                    Text("Waiting for Wireless debugging to scan…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let discoveryError {
                Text(discoveryError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func qrImageView(_ image: CGImage, label: LocalizedStringKey) -> some View {
        Image(image, scale: 1, label: Text(label))
            .interpolation(.none)
            .resizable()
            .frame(width: ConnectMetrics.qrSide, height: ConnectMetrics.qrSide)
            .padding(ConnectMetrics.qrMargin)
            .background(.white) // QR quiet zone must remain white in Light and Dark appearances.
    }

    private var advancedDisclosureSection: some View {
        DisclosureGroup("Advanced / Developer Connection", isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: ConnectMetrics.paragraphGap) {
                Picker("Advanced mode", selection: $advancedTab) {
                    ForEach(AdvancedConnectTab.allCases, id: \.self) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                switch advancedTab {
                case .pair:
                    Text("Open Developer options → Wireless debugging → Pair device with pairing code.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    LabeledContent("Pairing address") { TextField("Host and pairing port", text: $pairAddress) }
                    LabeledContent("Pairing code") { SecureField("Six digits", text: $code) }
                    HStack {
                        Spacer()
                        Button("Pair") {
                            guard let endpoint = pairEndpoint else { return }
                            let secret = code
                            code = ""
                            startPairing(endpoint, secret: secret)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(attempting || pairEndpoint == nil || !ADBConnection.validCode(code))
                    }
                case .connect:
                    Text("Use the connection port from Wireless debugging or an authorized private-network address.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    LabeledContent("Connection address") { TextField("Hostname or IP and port", text: $connectAddress) }
                    LabeledContent("Save as") { TextField("Optional device name", text: $endpointName) }
                    HStack {
                        Spacer()
                        Button("Connect") {
                            guard let endpoint = connectEndpoint else { return }
                            startConnection(endpoint)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(attempting || connectEndpoint == nil)
                    }
                    if !saved.isEmpty {
                        Divider()
                        Text("Saved addresses").font(.subheadline.weight(.semibold))
                        ForEach(saved) { entry in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(verbatim: entry.name)
                                    Text(verbatim: entry.address).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Retry") {
                                    connectAddress = entry.address
                                    endpointName = entry.name
                                    if let target = ADBEndpoint(entry.address) { startConnection(target) }
                                }
                                .accessibilityLabel("Retry connecting to \(entry.name)")
                                Button(role: .destructive) {
                                    savedData = (try? JSONEncoder().encode(saved.filter { $0.id != entry.id })) ?? Data()
                                } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Forget " + entry.name)
                                .help("Forget \(entry.name)")
                            }
                        }
                    }
                case .nearby:
                    if services.isEmpty {
                        Text("No Wireless debugging mDNS services discovered yet.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(services) { service in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(verbatim: service.name).lineLimit(1)
                                Text(verbatim: service.endpoint.address).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(service.kind == .pairing ? "Pair with Code" : "Connect") {
                                if service.kind == .pairing {
                                    pairAddress = service.endpoint.address
                                    advancedTab = .pair
                                } else {
                                    startConnection(service.endpoint)
                                }
                            }
                        }
                    }
                case .usb:
                    Text("1. Tap Build number seven times in About phone to unlock Developer options.")
                        .font(.callout)
                    Text("2. Enable USB debugging, plug in a data cable, unlock the phone, and approve this Mac.")
                        .font(.callout)
                }
            }
            .padding(.top, ConnectMetrics.rowSpacing)
        }
    }

    private func prepareHelperQR() {
        addresses = CastAddress.available()
        if selectedAddress == nil || !addresses.contains(selectedAddress!) {
            selectedAddress = CastAddress.preferred(from: addresses)
        }
        guard qrMode == .helper, let selectedAddress, let castSession else { return }
        if !castSession.pairing && !castSession.active {
            castSession.selectDevice(nil)
            castSession.start(address: selectedAddress)
        }
    }

    private func close() {
        job?.cancel()
        onConnected()
        dismiss()
    }

    private func discoverADBServices() async {
        let shouldPollQR = qrMode == .adb
        let sessionName = qr.name
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        while !Task.isCancelled {
            if shouldPollQR && ContinuousClock.now >= deadline {
                expired = true
                return
            }
            if !attempting {
                do {
                    let found = try await ADBConnection.services(adb: DeviceDiscovery.adbPath)
                    try Task.checkCancellation()
                    services = found
                    discoveryError = nil
                    if shouldPollQR,
                       let peer = found.first(where: { $0.kind == .pairing && $0.name == sessionName }) {
                        startPairing(peer.endpoint, secret: qr.secret)
                        return
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    services = []
                    discoveryError = error.localizedDescription
                }
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private func startPairing(_ peer: ADBEndpoint, secret: String) {
        guard !attempting else { return }
        progress = "Pairing with the phone…"
        pairedGUID = nil
        message = nil
        job = Task {
            defer { progress = nil; job = nil }
            do {
                let adb = DeviceDiscovery.adbPath
                let guid = try await ADBConnection.handshake(endpoint: peer, secret: secret, adb: adb)
                try Task.checkCancellation()
                pairedGUID = guid
                onConnected()
                progress = "Paired. Looking for the phone’s connection service…"
                do {
                    if try await ADBConnection.finishPairing(guid: guid, adb: adb) {
                        try Task.checkCancellation()
                        onConnected()
                        dismiss()
                        return
                    }
                    message = "Paired successfully. Tap Retry Connection once Wireless debugging finishes advertising."
                } catch {
                    try Task.checkCancellation()
                    message = error.localizedDescription
                }
            } catch {
                guard !Task.isCancelled else { return }
                if qrMode == .adb { expired = true }
                message = error.localizedDescription
            }
        }
    }

    private func retryPairedGUID(_ guid: String) {
        guard !attempting else { return }
        progress = "Connecting to paired phone…"
        message = nil
        job = Task {
            defer { progress = nil; job = nil }
            do {
                if try await ADBConnection.finishPairing(guid: guid, adb: DeviceDiscovery.adbPath, wait: .seconds(8)) {
                    try Task.checkCancellation()
                    onConnected()
                    dismiss()
                    return
                }
                message = "Still waiting for the phone’s wireless connection service. Check that Wireless debugging is enabled, then tap Retry Connection."
            } catch {
                guard !Task.isCancelled else { return }
                message = error.localizedDescription
            }
        }
    }

    private func startConnection(_ target: ADBEndpoint) {
        guard !attempting else { return }
        let name = showAdvanced && advancedTab == .connect
            ? endpointName.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        // Remember intentionally named endpoints even if the route is temporarily down.
        if !name.isEmpty {
            savedData = SavedEndpoints.save(.init(name: name, address: target.address), in: saved)
        }
        progress = name.isEmpty ? "Connecting…" : "Connecting to \(name)…"
        message = nil
        job = Task {
            defer { progress = nil; job = nil }
            do {
                try await ADBConnection.perform(endpoint: target, code: nil, adb: DeviceDiscovery.adbPath)
                try Task.checkCancellation()
                onConnected()
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                message = name.isEmpty ? error.localizedDescription : "Couldn’t connect to \(name). \(error.localizedDescription)"
            }
        }
    }
}

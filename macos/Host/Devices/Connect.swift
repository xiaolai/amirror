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

struct ConnectError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum ADBConnection {
    static func validCode(_ code: String) -> Bool {
        code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func perform(endpoint: ADBEndpoint, code: String?, adb: String,
                        timeout: Duration = .seconds(18)) async throws {
        if let code, !validCode(code) {
            throw ConnectError(message: "Enter the six digits shown on the phone.")
        }

        _ = try await handshake(endpoint: endpoint, secret: code, adb: adb, timeout: timeout)
    }

    static func handshake(endpoint: ADBEndpoint, secret: String?, adb: String,
                          timeout: Duration = .seconds(18)) async throws -> String? {
        let isPairing = secret != nil
        let arguments = [isPairing ? "pair" : "connect", endpoint.address]
        let output = try await run(adb, arguments: arguments, input: secret, timeout: timeout)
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
                let state = try await run(adb, arguments: ["-s", endpoint.address, "get-state"], input: nil, timeout: timeout)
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

    static func services(adb: String) async throws -> [WirelessService] {
        let result = try await run(adb, arguments: ["mdns", "services"], input: nil, timeout: .seconds(5))
        guard result.status == 0, result.text.contains("List of discovered mdns services") else {
            throw ConnectError(message: "Nearby discovery is unavailable. Check Local Network access for amirror or use Connect with an address.")
        }
        return WirelessService.parse(result.text)
    }

    // Pairing and connection are separate services. Only follow the device GUID
    // from the completed pairing handshake; another phone may share its host.
    static func finishPairing(guid: String?, adb: String, wait: Duration = .seconds(12),
                              interval: Duration = .seconds(1)) async throws -> Bool {
        guard let guid, !guid.isEmpty else { return false }
        let deadline = ContinuousClock.now.advanced(by: wait)
        let instance = guid + "._adb-tls-connect._tcp"
        repeat {
            try Task.checkCancellation()
            let list = try? await run(adb, arguments: ["devices"], input: nil, timeout: .seconds(3))
            try Task.checkCancellation()
            if list?.text.split(whereSeparator: \.isNewline).contains(where: { row in
                let fields = row.split(whereSeparator: \.isWhitespace)
                return fields.count == 2 && (fields[0] == instance || fields[0] == instance + ".") && fields[1] == "device"
            }) == true { return true }
            let found = (try? await services(adb: adb)) ?? []
            try Task.checkCancellation()
            if let target = found.first(where: { $0.kind == .connect && $0.name == guid }) {
                try await perform(endpoint: target.endpoint, code: nil, adb: adb)
                return true
            }
            if ContinuousClock.now >= deadline { return false }
            try await Task.sleep(for: interval)
        } while true
    }

    private struct Output: Sendable {
        let text: String
        let status: Int32
    }

    private static func run(_ path: String, arguments: [String], input: String?,
                            timeout: Duration) async throws -> Output {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let child = Process()
            child.executableURL = URL(fileURLWithPath: path)
            child.arguments = ["-P", "5037"] + arguments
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
    let onConnected: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var method = ConnectMethod.qr
    @State private var pairAddress = ""
    @State private var connectAddress = ""
    @State private var endpointName = ""
    @State private var code = ""
    @State private var qr = WirelessQR()
    @State private var expired = false
    @State private var services: [WirelessService] = []
    @State private var discoveryError: String?
    @State private var message: String?
    @State private var paired = false
    @State private var followup: String?
    @State private var progress: String?
    @State private var job: Task<Void, Never>?
    @AppStorage(SavedEndpoints.key) private var savedData = Data()

    private var saved: [SavedEndpoint] { SavedEndpoints.decode(savedData) }
    private var endpoint: ADBEndpoint? { ADBEndpoint(method == .pair ? pairAddress : connectAddress) }
    private var attempting: Bool { progress != nil }

    private var methodPicker: some View {
        Picker("Connection method", selection: $method) {
            ForEach(ConnectMethod.allCases, id: \.self) { option in
                option.title.tag(option)
            }
        }
        .labelsHidden()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ConnectMetrics.paragraphGap) {
            Text("Connect a device").font(.title2.bold())
            OpenCastButton { dismiss() }
                .buttonStyle(.borderedProminent)
                .disabled(attempting)
            Divider()
            Text("Android debugging (ADB)").font(.headline)
            ViewThatFits(in: .horizontal) {
                methodPicker
                    .pickerStyle(.segmented)
                    .fixedSize(horizontal: true, vertical: false)
                methodPicker
                    .pickerStyle(.menu)
            }
            .disabled(attempting)
            .onChange(of: method) { _, new in
                code = ""
                message = nil
                if new == .qr { qr = WirelessQR(); expired = false }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: ConnectMetrics.paragraphGap) {
                    switch method {
                    case .qr:
                        Text("Scan this code in Android Settings → Developer options → Wireless debugging → Pair device with QR code. Keep both devices on the same Wi-Fi network.")
                        if expired {
                            Button("New QR Code") { qr = WirelessQR(); expired = false }
                        } else if let image = qr.image {
                            HStack {
                                Spacer()
                                Image(image, scale: 1, label: Text("Wireless debugging pairing QR code"))
                                    .interpolation(.none).resizable()
                                    .frame(width: ConnectMetrics.qrSide, height: ConnectMetrics.qrSide)
                                    .padding(ConnectMetrics.qrMargin)
                                    .background(.white)
                                Spacer()
                            }
                        }
                        if !expired && !attempting {
                            Text("Waiting for Wireless debugging to scan…").foregroundStyle(.secondary)
                        }
                        Button("Pair with a Code Instead") { method = .pair }
                    case .nearby:
                        if paired { Label("Paired with this Mac", systemImage: "checkmark.circle") }
                        if let followup { Text(followup).font(.callout) }
                        Text("Choose the device shown in Android’s Wireless debugging settings.")
                        if services.isEmpty {
                            Text("No devices discovered yet. Check that Wireless debugging is on and both devices are on the same Wi-Fi. For a routed network, use Connect with an address.")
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
                                        method = .pair
                                    } else {
                                        startConnection(service.endpoint)
                                    }
                                }
                            }
                        }
                    case .usb:
                        Text("Enable Developer options by tapping Build number seven times in About phone. Some phones list it under Software information.")
                        Text("Turn on USB debugging. Connect a data cable, unlock the phone and approve this Mac when prompted.")
                    case .pair:
                        Text("Open Developer options → Wireless debugging → Pair device with pairing code. Keep the pairing screen open.")
                        LabeledContent("Pairing address") { TextField("Host and pairing port", text: $pairAddress) }
                        if endpoint == nil {
                            Text("Enter the host and pairing port shown on the phone, separated by a colon.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        LabeledContent("Pairing code") { SecureField("Six digits", text: $code) }
                        if !ADBConnection.validCode(code) {
                            Text("Enter exactly six digits from the current pairing screen.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    case .connect:
                        if paired { Label("Paired with this Mac", systemImage: "checkmark.circle") }
                        Text("Use the connection port on Android’s main Wireless debugging screen, or an authorized private-network address.")
                        LabeledContent("Connection address") { TextField("Hostname or IP and port", text: $connectAddress) }
                        if endpoint == nil {
                            Text("Enter a hostname or IP address followed by a colon and a port from 1 to 65535. Put IPv6 addresses in brackets.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        LabeledContent("Save as") { TextField("Optional device name", text: $endpointName) }
                        if !saved.isEmpty {
                            Divider()
                            Text("Saved addresses").font(.headline)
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
                                    Button {
                                        savedData = (try? JSONEncoder().encode(saved.filter { $0.id != entry.id })) ?? Data()
                                    } label: { Image(systemName: "minus.circle") }
                                    .accessibilityLabel("Forget " + entry.name)
                                    .help("Forget \(entry.name)")
                                }
                            }
                        }
                    }
                    if let discoveryError, method == .qr || method == .nearby {
                        Text(discoveryError).font(.callout).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, ConnectMetrics.paragraphGap)
                .disabled(attempting)
            }
            if let message { Text(message).font(.callout) }
            HStack {
                if let progress { ProgressView(progress).controlSize(.small) }
                Spacer()
                Button("Close") { close() }.keyboardShortcut(.cancelAction)
                if method == .pair || method == .connect {
                    Button(method == .pair ? "Pair" : "Connect") {
                        guard let endpoint else { return }
                        if method == .pair {
                            let secret = code
                            code = ""
                            startPairing(endpoint, secret: secret)
                        } else {
                            startConnection(endpoint)
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(attempting || endpoint == nil || (method == .pair && !ADBConnection.validCode(code)))
                }
            }
        }
        .padding(ConnectMetrics.inset)
        .frame(minWidth: ConnectMetrics.minimumWidth, idealWidth: ConnectMetrics.idealWidth,
               minHeight: ConnectMetrics.minimumHeight, idealHeight: ConnectMetrics.idealHeight, alignment: .topLeading)
        .task(id: method.rawValue + qr.name) { await discover() }
        .onDisappear { job?.cancel(); code = "" }
    }

    private func close() {
        job?.cancel()
        onConnected()
        dismiss()
    }

    private func discover() async {
        guard method == .qr || method == .nearby else { return }
        let sessionName = qr.name
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        while !Task.isCancelled {
            if method == .qr && ContinuousClock.now >= deadline {
                expired = true
                return
            }
            if !attempting {
                do {
                    let found = try await ADBConnection.services(adb: DeviceDiscovery.adbPath)
                    try Task.checkCancellation()
                    services = found
                    discoveryError = nil
                    if method == .qr,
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
        paired = false
        followup = nil
        message = nil
        job = Task {
            defer { progress = nil; job = nil }
            do {
                let adb = DeviceDiscovery.adbPath
                let guid = try await ADBConnection.handshake(endpoint: peer, secret: secret, adb: adb)
                try Task.checkCancellation()
                paired = true
                onConnected()
                progress = "Paired. Looking for the phone’s connection service…"
                do {
                    if try await ADBConnection.finishPairing(guid: guid, adb: adb) {
                        try Task.checkCancellation()
                        onConnected()
                        dismiss()
                        return
                    }
                    followup = "If your phone already appears in Android Devices, close this window. Otherwise choose its connection service below, or enter the current port under Connect."
                } catch {
                    try Task.checkCancellation()
                    followup = error.localizedDescription
                }
                method = .nearby
            } catch {
                guard !Task.isCancelled else { return }
                if method == .qr { expired = true }
                message = error.localizedDescription
            }
        }
    }

    private func startConnection(_ target: ADBEndpoint) {
        guard !attempting else { return }
        let name = method == .connect ? endpointName.trimmingCharacters(in: .whitespacesAndNewlines) : ""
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

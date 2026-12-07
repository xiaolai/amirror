import AppKit
import Darwin
import Foundation
import Network
import Observation

/// Persistent ADB UID-2000 clipboard agent bridge for a single online Android device.
private final class ADBClipboardSession: @unchecked Sendable {
    enum SendOutcome: Sendable {
        case delivered
        case failed
        case cancelled
    }

    let device: MirrorDevice
    let mode: ClipboardSyncMode
    private let onText: @MainActor (String) -> Void
    private let onImage: @MainActor (Data) -> Void
    private let queue = DispatchQueue(label: "amirror.adb.clipboard")
    private let socketID = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    private var process: Process?
    private var connection: NWConnection?
    private var forwardedPort: UInt16?
    private var remoteJar: String?
    private var stopped = false
    private var ready = false
    private var ackContinuations: [CheckedContinuation<SendOutcome, Never>] = []

    init(device: MirrorDevice, mode: ClipboardSyncMode,
         onText: @escaping @MainActor (String) -> Void,
         onImage: @escaping @MainActor (Data) -> Void) {
        self.device = device
        self.mode = mode
        self.onText = onText
        self.onImage = onImage
    }

    func start() {
        Task.detached(priority: .utility) { [weak self] in
            await self?.bootstrap()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.stopped = true
            self.ready = false
            let pending = self.ackContinuations
            self.ackContinuations.removeAll()
            for cont in pending { cont.resume(returning: .cancelled) }
            self.connection?.cancel()
            self.connection = nil
            if let process = self.process, process.isRunning {
                process.terminate()
            }
            self.process = nil
            let port = self.forwardedPort
            let jar = self.remoteJar
            self.forwardedPort = nil
            self.remoteJar = nil
            let device = self.device
            if port != nil || jar != nil {
                Task.detached(priority: .utility) {
                    if let port { _ = try? Self.runADB(["forward", "--remove", "tcp:\(port)"], device: device) }
                    if let jar { _ = try? Self.runADB(["shell", "rm", "-f", jar], device: device) }
                }
            }
        }
    }

    func sendText(_ text: String) async -> SendOutcome {
        guard let packet = ADBClipboardWire.encode(.text, payload: Data(text.utf8)) else { return .failed }
        return await sendFrameAwaitingAck(packet)
    }

    func sendURI(_ uri: String) async -> SendOutcome {
        guard let packet = ADBClipboardWire.encode(.uriClip, payload: Data(uri.utf8)) else { return .failed }
        return await sendFrameAwaitingAck(packet)
    }

    private func sendFrameAwaitingAck(_ frame: Data) async -> SendOutcome {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                if self.stopped {
                    continuation.resume(returning: .cancelled)
                    return
                }
                guard self.ready, let connection = self.connection else {
                    continuation.resume(returning: .failed)
                    return
                }
                self.ackContinuations.append(continuation)
                connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                    guard let self, error != nil else { return }
                    if !self.ackContinuations.isEmpty {
                        self.ackContinuations.removeFirst().resume(returning: self.stopped ? .cancelled : .failed)
                    }
                })
            }
        }
    }

    private func bootstrap() async {
        guard let agentJar = Bundle.main.url(forResource: "amirror-clipboard-agent", withExtension: "jar") else {
            return
        }
        let remotePath = "/data/local/tmp/amirror-clip-\(socketID).jar"
        let socketName = "amirror_clip_\(socketID)"
        do {
            let push = try Self.runADB(["push", agentJar.path, remotePath], device: device)
            guard push.status == 0 else { return }
            let forward = try Self.runADB(["forward", "tcp:0", "localabstract:\(socketName)"], device: device)
            guard forward.status == 0,
                  let port = UInt16(forward.output.trimmingCharacters(in: .whitespacesAndNewlines)),
                  port > 0 else {
                _ = try? Self.runADB(["shell", "rm", "-f", remotePath], device: device)
                return
            }

            let agent = Process()
            agent.executableURL = URL(fileURLWithPath: DeviceDiscovery.adbPath)
            let imageArg = mode.syncsImages ? " images" : ""
            let cmd = "CLASSPATH=\(remotePath) app_process / app.amirror.clipboard.ClipboardAgent \(socketName)\(imageArg); rm -f \(remotePath)"
            agent.arguments = ["-H", "127.0.0.1", "-P", String(device.port), "-s", device.serial, "shell", cmd]
            agent.environment = DeviceDiscovery.localADBEnvironment
            agent.standardInput = FileHandle.nullDevice
            agent.standardOutput = FileHandle.nullDevice
            agent.standardError = FileHandle.nullDevice
            try agent.run()

            queue.async { [weak self] in
                guard let self, !self.stopped else {
                    agent.terminate()
                    return
                }
                self.process = agent
                self.forwardedPort = port
                self.remoteJar = remotePath
            }

            // Allow LocalServerSocket to bind cleanly before opening the forwarded loopback connection.
            try await Task.sleep(for: .milliseconds(250))
            connectSocket(port: port)
        } catch {
            stop()
        }
    }

    private func connectSocket(port: UInt16) {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcp)
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let conn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: params)
            self.connection = conn
            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.ready = true
                    self.readHeader(from: conn)
                case .failed, .cancelled:
                    self.stop()
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    private func readHeader(from conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, complete, error in
            guard let self, !self.stopped, !complete, error == nil, let header = data, header.count == 5 else {
                self?.stop()
                return
            }
            guard let type = ADBClipboardWire.FrameType(rawValue: header[0]) else {
                self.stop()
                return
            }
            let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
            guard ADBClipboardWire.isValidLength(type, count: length) else {
                self.stop()
                return
            }
            if length == 0 {
                self.handleFrame(ADBClipboardWire.Frame(type: type, payload: Data()))
                self.readHeader(from: conn)
                return
            }
            self.readPayload(from: conn, header: header, length: length)
        }
    }

    private func readPayload(from conn: NWConnection, header: Data, length: Int) {
        conn.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, complete, error in
            guard let self, !self.stopped, !complete, error == nil, let payload = data, payload.count == length,
                  let frame = ADBClipboardWire.decode(header: header, payload: payload) else {
                self?.stop()
                return
            }
            self.handleFrame(frame)
            self.readHeader(from: conn)
        }
    }

    private func handleFrame(_ frame: ADBClipboardWire.Frame) {
        switch frame.type {
        case .ack:
            if !ackContinuations.isEmpty {
                let ok = frame.payload.first == 1
                ackContinuations.removeFirst().resume(returning: ok ? .delivered : .failed)
            }
        case .text:
            if let text = String(data: frame.payload, encoding: .utf8), !text.isEmpty {
                Task { @MainActor [onText] in onText(text) }
            }
        case .imagePNG:
            let bytes = frame.payload
            Task { @MainActor [onImage] in onImage(bytes) }
        case .ping, .uriClip:
            break
        }
    }

    private static func runADB(_ arguments: [String], device: MirrorDevice) throws -> (status: Int32, output: String) {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: DeviceDiscovery.adbPath)
        child.arguments = ["-H", "127.0.0.1", "-P", String(device.port), "-s", device.serial] + arguments
        child.environment = DeviceDiscovery.localADBEnvironment
        let out = Pipe()
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = out
        child.standardError = out
        try child.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        return (child.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

@MainActor @Observable
final class UniversalClipboardHub {
    static let shared = UniversalClipboardHub()

    private(set) var activeDeviceCount: Int = 0
    private(set) var lastSyncSummary: String?

    @ObservationIgnored private let arbitrator = ClipboardArbitrator()
    @ObservationIgnored private var adbSessions: [String: ADBClipboardSession] = [:]
    @ObservationIgnored private var devicesByID: [String: MirrorDevice] = [:]
    @ObservationIgnored private var helperSinks: [String: (name: String, send: (Data) -> Void)] = [:]
    @ObservationIgnored private var pollingTask: Task<Void, Never>?
    @ObservationIgnored private var outgoingImageTask: Task<Void, Never>?
    @ObservationIgnored private var incomingImageTask: Task<Void, Never>?
    @ObservationIgnored private var lastIncomingRawImageSHA: String?
    @ObservationIgnored private var lastChangeCount: Int = NSPasteboard.general.changeCount
    @ObservationIgnored private var suppressObserver: NSObjectProtocol?

    private init() {
        suppressObserver = NotificationCenter.default.addObserver(
            forName: MirrorClipboardGuard.suppressEchoNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let text = notification.userInfo?["text"] as? String
            Task { @MainActor [weak self] in
                if let text {
                    self?.suppressEcho(text: text, deviceID: nil, duration: 3.0)
                }
            }
        }
    }

    func start() {
        guard pollingTask == nil else { return }
        lastChangeCount = NSPasteboard.general.changeCount
        pollingTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.pollPasteboardIfChanged()
                let interval: Duration = (self?.activeDeviceCount ?? 0) > 0 ? .milliseconds(250) : .milliseconds(750)
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    func shutdown() {
        pollingTask?.cancel()
        pollingTask = nil
        outgoingImageTask?.cancel()
        outgoingImageTask = nil
        incomingImageTask?.cancel()
        incomingImageTask = nil
        lastIncomingRawImageSHA = nil
        for session in adbSessions.values { session.stop() }
        adbSessions.removeAll()
        helperSinks.removeAll()
        devicesByID.removeAll()
        updateActiveCount()
    }

    func suppressEcho(text: String, deviceID: String? = nil, duration: TimeInterval = 3.0) {
        let sha = ClipboardArbitrator.sha256Hex(text)
        arbitrator.suppressEcho(sha256: sha, deviceID: deviceID, duration: duration)
    }

    func suppressEcho(sha256: String, deviceID: String? = nil, duration: TimeInterval = 3.0) {
        arbitrator.suppressEcho(sha256: sha256, deviceID: deviceID, duration: duration)
    }

    func syncDevices(_ devices: [MirrorDevice]) {
        let online = Dictionary(devices.filter(\.online).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        devicesByID = online

        for (id, existing) in Array(adbSessions) {
            guard let device = online[id] else {
                existing.stop()
                adbSessions.removeValue(forKey: id)
                continue
            }
            let desired = MirrorProfile.read(id).clipboardSyncMode
            if desired == .off || existing.mode != desired
                || existing.device.serial != device.serial || existing.device.port != device.port {
                existing.stop()
                adbSessions.removeValue(forKey: id)
            }
        }

        for (id, device) in online {
            let mode = MirrorProfile.read(id).clipboardSyncMode
            guard mode != .off, adbSessions[id] == nil else { continue }
            let session = ADBClipboardSession(
                device: device,
                mode: mode,
                onText: { [weak self] text in
                    self?.receiveAndroidText(text, from: id, deviceName: device.name)
                },
                onImage: { [weak self] png in
                    self?.receiveAndroidImage(png, from: id, deviceName: device.name)
                }
            )
            adbSessions[id] = session
            session.start()
        }
        updateActiveCount()
    }

    func attachHelper(deviceID: String, deviceName: String, send: @escaping (Data) -> Void) {
        helperSinks[deviceID] = (deviceName, send)
        updateActiveCount()
    }

    func detachHelper(deviceID: String) {
        helperSinks.removeValue(forKey: deviceID)
        incomingImageTask?.cancel()
        incomingImageTask = nil
        updateActiveCount()
    }

    private func effectiveMode(for deviceID: String) -> ClipboardSyncMode {
        if let session = adbSessions[deviceID] {
            return session.mode
        }
        return MirrorProfile.read(deviceID).clipboardSyncMode
    }

    func receiveHelperClipboard(_ packet: CastClipboardPacket, from deviceID: String, deviceName: String) {
        let mode = effectiveMode(for: deviceID)
        guard mode != .off else { return }
        switch packet.kind {
        case .text:
            if let text = packet.text {
                receiveAndroidText(text, from: deviceID, deviceName: deviceName)
            }
        case .imagePNG:
            guard mode.syncsImages else { return }
            receiveAndroidImage(packet.payload, from: deviceID, deviceName: deviceName)
        }
    }

    private func updateActiveCount() {
        activeDeviceCount = activeSyncTargets().count
    }

    private func activeSyncTargets() -> [(id: String, mode: ClipboardSyncMode)] {
        var result: [(String, ClipboardSyncMode)] = []
        for (id, session) in adbSessions where session.mode != .off {
            result.append((id, session.mode))
        }
        for id in helperSinks.keys where adbSessions[id] == nil {
            let mode = MirrorProfile.read(id).clipboardSyncMode
            if mode != .off {
                result.append((id, mode))
            }
        }
        return result
    }

    private func pollPasteboardIfChanged() {
        let pasteboard = NSPasteboard.general
        let beforeCount = pasteboard.changeCount
        guard beforeCount != lastChangeCount else { return }
        lastChangeCount = beforeCount
        guard activeDeviceCount > 0 else { return }

        // Inspect pasteboard types BEFORE reading any bytes (hard privacy gate).
        let rawTypes = (pasteboard.types ?? []).map(\.rawValue)
        let sourceApp = pasteboard.string(forType: ClipboardPrivacyPolicy.sourceType)
        guard !ClipboardPrivacyPolicy.shouldIgnorePasteboard(
            types: rawTypes,
            sourceApp: sourceApp,
            isScreenLocked: ClipboardPrivacyPolicy.isMacScreenLocked()
        ) else {
            return
        }

        let allTargets = activeSyncTargets()
        if let text = pasteboard.string(forType: .string), !text.isEmpty,
           text.utf8.count <= ADBClipboardWire.maxTextBytes {
            // Re-check changeCount after payload capture to prevent TOCTOU clipboard swap races.
            guard pasteboard.changeCount == beforeCount else { return }
            let sha = ClipboardArbitrator.sha256Hex(text)
            let targets = arbitrator.targetDevicesForMacClip(sha256: sha, allDevices: allTargets, isImage: false)
            guard !targets.isEmpty else { return }
            lastSyncSummary = "Synced text · Mac"
            for targetID in targets {
                pushTextToDevice(text, deviceID: targetID)
            }
            return
        }

        let supportsImages = allTargets.contains { $0.mode.syncsImages }
        if supportsImages, let rawImage = try? ImageClipboard.readImage(pasteboard) {
            guard pasteboard.changeCount == beforeCount else { return }
            outgoingImageTask?.cancel()
            outgoingImageTask = Task.detached(priority: .utility) { [weak self] in
                guard !Task.isCancelled, let png = try? ImageClipboard.normalize(rawImage) else { return }
                let sha = ClipboardArbitrator.sha256Hex(png)
                await MainActor.run { [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    let targets = self.arbitrator.targetDevicesForMacClip(
                        sha256: sha, allDevices: self.activeSyncTargets(), isImage: true
                    )
                    guard !targets.isEmpty else { return }
                    self.lastSyncSummary = "Synced image · Mac"
                    for targetID in targets {
                        self.pushImageToDevice(png, deviceID: targetID)
                    }
                }
            }
        }
    }

    private func receiveAndroidText(_ text: String, from deviceID: String, deviceName: String) {
        let sha = ClipboardArbitrator.sha256Hex(text)
        guard !arbitrator.shouldDropIncomingFromAndroid(sha256: sha, deviceID: deviceID) else { return }
        arbitrator.recordIncomingFromAndroid(sha256: sha, deviceID: deviceID)

        writeStampedTextToMacPasteboard(text, originDeviceID: deviceID)
        lastSyncSummary = "Synced text · \(deviceName)"

        // Multi-device fan-out: relay to other connected synced devices (skipping originDeviceID).
        let peers = arbitrator.targetDevicesForAndroidClip(
            sha256: sha, originDeviceID: deviceID, allDevices: activeSyncTargets(), isImage: false
        )
        for peerID in peers {
            pushTextToDevice(text, deviceID: peerID)
        }
    }

    private func receiveAndroidImage(_ rawBytes: Data, from deviceID: String, deviceName: String) {
        guard !rawBytes.isEmpty, rawBytes.count <= ImageClipboard.maxBytes else { return }
        let mode = effectiveMode(for: deviceID)
        guard mode.syncsImages else { return }
        // Deduplicate raw image payload BEFORE spawning decode/re-encode work and bound to 1 active decode task.
        let rawSHA = ClipboardArbitrator.sha256Hex(rawBytes)
        guard rawSHA != lastIncomingRawImageSHA,
              !arbitrator.shouldDropIncomingFromAndroid(sha256: rawSHA, deviceID: deviceID) else { return }
        lastIncomingRawImageSHA = rawSHA
        incomingImageTask?.cancel()
        incomingImageTask = Task.detached(priority: .utility) { [weak self] in
            guard !Task.isCancelled, let png = try? ImageClipboard.normalize(rawBytes) else { return }
            let sha = ClipboardArbitrator.sha256Hex(png)
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                guard self.effectiveMode(for: deviceID).syncsImages else { return }
                guard !self.arbitrator.shouldDropIncomingFromAndroid(sha256: sha, deviceID: deviceID) else { return }
                self.arbitrator.recordIncomingFromAndroid(sha256: sha, deviceID: deviceID)
                self.writeStampedPNGToMacPasteboard(png, originDeviceID: deviceID)
                self.lastSyncSummary = "Synced image · \(deviceName)"

                let peers = self.arbitrator.targetDevicesForAndroidClip(
                    sha256: sha, originDeviceID: deviceID, allDevices: self.activeSyncTargets(), isImage: true
                )
                for peerID in peers {
                    self.pushImageToDevice(png, deviceID: peerID)
                }
            }
        }
    }

    private func writeStampedTextToMacPasteboard(_ text: String, originDeviceID: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, ClipboardPrivacyPolicy.originMarkerType], owner: nil)
        pasteboard.setString(text, forType: .string)
        pasteboard.setString(originDeviceID, forType: ClipboardPrivacyPolicy.originMarkerType)
        lastChangeCount = pasteboard.changeCount
    }

    private func writeStampedPNGToMacPasteboard(_ png: Data, originDeviceID: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.declareTypes([.png, ClipboardPrivacyPolicy.originMarkerType], owner: nil)
        pasteboard.setData(png, forType: .png)
        pasteboard.setString(originDeviceID, forType: ClipboardPrivacyPolicy.originMarkerType)
        lastChangeCount = pasteboard.changeCount
    }

    private func pushTextToDevice(_ text: String, deviceID: String) {
        guard effectiveMode(for: deviceID) != .off else { return }
        if let helper = helperSinks[deviceID], let packet = CastClipboardPacket.encodeOutgoingTextPacket(text) {
            helper.send(packet)
            return
        }
        if let session = adbSessions[deviceID] {
            let device = session.device
            Task.detached(priority: .utility) { [weak self] in
                let outcome = await session.sendText(text)
                guard outcome == .failed else { return }
                let stillActive = await MainActor.run { [weak self] in
                    guard let self, self.adbSessions[deviceID] === session else { return false }
                    return session.mode != .off
                }
                guard stillActive else { return }
                try? await PhoneClipboard.send(text, to: device, paste: false)
            }
        }
    }

    private func pushImageToDevice(_ png: Data, deviceID: String) {
        guard let session = adbSessions[deviceID], session.mode.syncsImages else { return }
        let device = session.device
        let target = ImageClipboard.Target(
            adbPath: DeviceDiscovery.adbPath,
            serial: device.serial,
            port: device.port,
            hardwareSerial: device.hardwareSerial
        )
        Task.detached(priority: .utility) { [weak self] in
            do {
                let staged = try await ImageClipboard.stagePNG(png, to: target)
                let outcome = await session.sendURI(staged.contentURI)
                guard outcome == .failed else { return }
                let stillActive = await MainActor.run { [weak self] in
                    guard let self, self.adbSessions[deviceID] === session else { return false }
                    return session.mode.syncsImages
                }
                guard stillActive else { return }
                try await ImageClipboard.publishStagedViaActivity(staged, on: target)
            } catch {
                // ImageClipboardHelper APK may not be installed on this phone; stay quiet on background sync.
            }
        }
    }
}

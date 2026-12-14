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

    /// Resumes a continuation at most once, off the session queue.
    /// Resuming inline on that queue deadlocks supervise if it then blocks in `adb`.
    private final class OnceResume<T>: @unchecked Sendable {
        private var continuation: CheckedContinuation<T, Never>?
        init(_ continuation: CheckedContinuation<T, Never>) {
            self.continuation = continuation
        }
        func resume(_ value: T) {
            let continuation = self.continuation
            self.continuation = nil
            guard let continuation else { return }
            nonisolated(unsafe) let sendValue = value
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: sendValue)
            }
        }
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
    private var readyTickets: [OnceResume<Bool>] = []
    private var connectTicket: OnceResume<Bool>?
    private var disconnectTicket: OnceResume<Bool>?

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
            await self?.supervise()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.stopped = true
            self.ready = false
            self.failPendingAcks(.cancelled)
            self.drainReady(false)
            self.finishConnect(false)
            let disconnect = self.disconnectTicket
            self.disconnectTicket = nil
            disconnect?.resume(false)
            self.connection?.stateUpdateHandler = nil
            self.connection?.cancel()
            self.connection = nil
            let process = self.process
            let port = self.forwardedPort
            let jar = self.remoteJar
            self.process = nil
            self.forwardedPort = nil
            self.remoteJar = nil
            if let process, process.isRunning { process.terminate() }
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
        guard await waitUntilReady() else { return await isStopped() ? .cancelled : .failed }
        return await sendFrameAwaitingAck(packet)
    }

    func sendURI(_ uri: String) async -> SendOutcome {
        guard let packet = ADBClipboardWire.encode(.uriClip, payload: Data(uri.utf8)) else { return .failed }
        guard await waitUntilReady() else { return await isStopped() ? .cancelled : .failed }
        return await sendFrameAwaitingAck(packet)
    }

    /// Keeps the agent alive across dropped sockets. A failed `adb forward` or an
    /// early TCP connect used to mark the session stopped forever, so both directions died.
    private func supervise() async {
        var failures = 0
        while !(await isStopped()) {
            let connected: Bool
            if let port = await currentPort(), await agentIsRunning() {
                connected = await connectUntilReady(port: port)
            } else {
                await cleanupTransport()
                if await isStopped() { return }
                connected = await launchOnce()
            }
            if await isStopped() { return }
            if connected {
                failures = 0
                await waitForDisconnect()
                continue
            }
            failures += 1
            await cleanupTransport()
            if await isStopped() { return }
            let delay = ClipboardReconnectPolicy.delayMs(afterFailure: failures)
            try? await Task.sleep(for: .milliseconds(delay))
        }
    }

    private func launchOnce() async -> Bool {
        guard let agentJar = Bundle.main.url(forResource: "amirror-clipboard-agent", withExtension: "jar") else {
            return false
        }
        let remotePath = "/data/local/tmp/amirror-clip-\(socketID).jar"
        let socketName = "amirror_clip_\(socketID)"
        do {
            let push = try Self.runADB(["push", agentJar.path, remotePath], device: device)
            guard push.status == 0 else { return false }
            let forward = try Self.runADB(["forward", "tcp:0", "localabstract:\(socketName)"], device: device)
            guard forward.status == 0, let port = ADBForwardListing.tcpPort(from: forward.output) else {
                _ = try? Self.runADB(["shell", "rm", "-f", remotePath], device: device)
                return false
            }
            if await isStopped() {
                _ = try? Self.runADB(["forward", "--remove", "tcp:\(port)"], device: device)
                _ = try? Self.runADB(["shell", "rm", "-f", remotePath], device: device)
                return false
            }
            let agent = Process()
            agent.executableURL = URL(fileURLWithPath: DeviceDiscovery.adbPath)
            let imageArg = mode.syncsImages ? " images" : ""
            // Remove the jar when this process exits, not when the Mac socket drops.
            let cmd = "trap 'rm -f \(remotePath)' EXIT; CLASSPATH=\(remotePath) app_process / app.amirror.clipboard.ClipboardAgent \(socketName)\(imageArg)"
            agent.arguments = ["-H", "127.0.0.1", "-P", String(device.port), "-s", device.serial, "shell", cmd]
            agent.environment = DeviceDiscovery.localADBEnvironment
            agent.standardInput = FileHandle.nullDevice
            agent.standardOutput = FileHandle.nullDevice
            agent.standardError = FileHandle.nullDevice
            try agent.run()
            let stored = await storeTransport(agent: agent, port: port, jar: remotePath)
            if !stored {
                if agent.isRunning { agent.terminate() }
                _ = try? Self.runADB(["forward", "--remove", "tcp:\(port)"], device: device)
                _ = try? Self.runADB(["shell", "rm", "-f", remotePath], device: device)
                return false
            }
            try? await Task.sleep(for: .milliseconds(150))
            return await connectUntilReady(port: port)
        } catch {
            return false
        }
    }

    private func connectUntilReady(port: UInt16) async -> Bool {
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            if await isStopped() { return false }
            if await attemptConnect(port: port) { return true }
            if await isStopped() { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private func attemptConnect(port: UInt16) async -> Bool {
        await withCheckedContinuation { continuation in
            let ticket = OnceResume(continuation)
            queue.async { [weak self] in
                guard let self, !self.stopped else {
                    ticket.resume(false)
                    return
                }
                self.connectTicket = ticket
                self.openConnection(port: port)
                self.queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    guard let self, !self.ready, self.connectTicket != nil else { return }
                    self.connection?.stateUpdateHandler = nil
                    self.connection?.cancel()
                    self.connection = nil
                    self.finishConnect(false)
                }
            }
        }
    }

    private func openConnection(port: UInt16) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            finishConnect(false)
            return
        }
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        let conn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: params)
        connection = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.connection === conn else { return }
            switch state {
            case .ready:
                self.ready = true
                conn.stateUpdateHandler = { [weak self] next in
                    guard let self, self.connection === conn else { return }
                    switch next {
                    case .failed, .cancelled:
                        self.noteDisconnected()
                    default:
                        break
                    }
                }
                self.readHeader(from: conn)
                if self.ready {
                    self.drainReady(true)
                    self.finishConnect(true)
                } else {
                    self.finishConnect(false)
                }
            case .failed, .cancelled:
                self.ready = false
                self.connection = nil
                self.finishConnect(false)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func waitForDisconnect() async {
        let _: Bool = await withCheckedContinuation { continuation in
            let ticket = OnceResume<Bool>(continuation)
            queue.async { [weak self] in
                guard let self, !self.stopped, self.ready else {
                    ticket.resume(false)
                    return
                }
                self.disconnectTicket = ticket
            }
        }
    }

    private func waitUntilReady() async -> Bool {
        await withCheckedContinuation { continuation in
            let ticket = OnceResume(continuation)
            queue.async { [weak self] in
                guard let self else {
                    ticket.resume(false)
                    return
                }
                if self.stopped {
                    ticket.resume(false)
                    return
                }
                if self.ready {
                    ticket.resume(true)
                    return
                }
                self.readyTickets.append(ticket)
                self.queue.asyncAfter(deadline: .now() + 8) { [weak self] in
                    guard let self else { return }
                    if let index = self.readyTickets.firstIndex(where: { $0 === ticket }) {
                        self.readyTickets.remove(at: index)
                        ticket.resume(false)
                    }
                }
            }
        }
    }

    private func noteDisconnected() {
        guard !stopped else { return }
        ready = false
        failPendingAcks(.failed)
        let conn = connection
        connection = nil
        conn?.stateUpdateHandler = nil
        conn?.cancel()
        let waiter = disconnectTicket
        disconnectTicket = nil
        waiter?.resume(false)
    }

    private func finishConnect(_ value: Bool) {
        let ticket = connectTicket
        connectTicket = nil
        ticket?.resume(value)
    }

    private func drainReady(_ value: Bool) {
        let tickets = readyTickets
        readyTickets.removeAll()
        for ticket in tickets { ticket.resume(value) }
    }

    private func failPendingAcks(_ outcome: SendOutcome) {
        let pending = ackContinuations
        ackContinuations.removeAll()
        guard !pending.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for continuation in pending {
                continuation.resume(returning: outcome)
            }
        }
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
                    self.queue.async {
                        guard !self.ackContinuations.isEmpty else { return }
                        let pending = self.ackContinuations.removeFirst()
                        let outcome: SendOutcome = self.stopped ? .cancelled : .failed
                        DispatchQueue.global(qos: .utility).async {
                            pending.resume(returning: outcome)
                        }
                    }
                })
            }
        }
    }

    private func readHeader(from conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 5, maximumLength: 5) { [weak self] data, _, complete, error in
            guard let self else { return }
            // A full header is still a frame when the peer closes after it.
            guard !self.stopped, self.connection === conn, error == nil,
                  let header = data, header.count == 5 else {
                self.noteDisconnected()
                return
            }
            guard let type = ADBClipboardWire.FrameType(rawValue: header[0]) else {
                self.noteDisconnected()
                return
            }
            let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
            guard ADBClipboardWire.isValidLength(type, count: length) else {
                self.noteDisconnected()
                return
            }
            if length == 0 {
                self.handleFrame(ADBClipboardWire.Frame(type: type, payload: Data()))
                if complete || self.stopped {
                    self.noteDisconnected()
                } else {
                    self.readHeader(from: conn)
                }
                return
            }
            self.readPayload(from: conn, header: header, length: length)
        }
    }

    private func readPayload(from conn: NWConnection, header: Data, length: Int) {
        conn.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, complete, error in
            guard let self else { return }
            guard !self.stopped, self.connection === conn, error == nil,
                  let payload = data, payload.count == length,
                  let frame = ADBClipboardWire.decode(header: header, payload: payload) else {
                self.noteDisconnected()
                return
            }
            self.handleFrame(frame)
            if complete {
                self.noteDisconnected()
            } else {
                self.readHeader(from: conn)
            }
        }
    }

    private func handleFrame(_ frame: ADBClipboardWire.Frame) {
        switch frame.type {
        case .ack:
            guard !ackContinuations.isEmpty else { return }
            let ok = frame.payload.first == 1
            let continuation = ackContinuations.removeFirst()
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: ok ? .delivered : .failed)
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

    private func storeTransport(agent: Process, port: UInt16, jar: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let ticket = OnceResume(continuation)
            queue.async { [weak self] in
                guard let self, !self.stopped else {
                    ticket.resume(false)
                    return
                }
                self.process = agent
                self.forwardedPort = port
                self.remoteJar = jar
                ticket.resume(true)
            }
        }
    }

    private func cleanupTransport() async {
        let snapshot: (Process?, UInt16?, String?) = await withCheckedContinuation { continuation in
            let ticket = OnceResume<(Process?, UInt16?, String?)>(continuation)
            queue.async { [weak self] in
                guard let self else {
                    ticket.resume((nil, nil, nil))
                    return
                }
                self.ready = false
                self.connection?.stateUpdateHandler = nil
                self.connection?.cancel()
                self.connection = nil
                let process = self.process
                let port = self.forwardedPort
                let jar = self.remoteJar
                self.process = nil
                self.forwardedPort = nil
                self.remoteJar = nil
                ticket.resume((process, port, jar))
            }
        }
        if let process = snapshot.0, process.isRunning {
            process.terminate()
        }
        if let port = snapshot.1 {
            _ = try? Self.runADB(["forward", "--remove", "tcp:\(port)"], device: device)
        }
        if let jar = snapshot.2 {
            _ = try? Self.runADB(["shell", "rm", "-f", jar], device: device)
        }
    }

    private func currentPort() async -> UInt16? {
        await withCheckedContinuation { continuation in
            let ticket = OnceResume<UInt16?>(continuation)
            queue.async { [weak self] in
                ticket.resume(self?.forwardedPort)
            }
        }
    }

    private func agentIsRunning() async -> Bool {
        await withCheckedContinuation { continuation in
            let ticket = OnceResume(continuation)
            queue.async { [weak self] in
                ticket.resume(self?.process?.isRunning ?? false)
            }
        }
    }

    private func isStopped() async -> Bool {
        await withCheckedContinuation { continuation in
            let ticket = OnceResume(continuation)
            queue.async { [weak self] in
                ticket.resume(self?.stopped ?? true)
            }
        }
    }

    private static func runADB(_ arguments: [String], device: MirrorDevice) throws -> (status: Int32, output: String) {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: DeviceDiscovery.adbPath)
        child.arguments = ["-H", "127.0.0.1", "-P", String(device.port), "-s", device.serial] + arguments
        child.environment = DeviceDiscovery.localADBEnvironment
        let stdout = Pipe()
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = stdout
        // Warnings stay off stdout. `adb forward` prints only the chosen port there.
        child.standardError = FileHandle.nullDevice
        try child.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        return (child.terminationStatus, String(decoding: outData, as: UTF8.self))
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
        // No phone is listening. Remember the count so a later device does not
        // replay whatever was copied while the hub was idle.
        guard activeDeviceCount > 0 else {
            lastChangeCount = beforeCount
            return
        }

        // Inspect pasteboard types BEFORE reading any bytes (hard privacy gate).
        let rawTypes = (pasteboard.types ?? []).map(\.rawValue)
        let sourceApp: String?
        if rawTypes.contains(ClipboardPrivacyPolicy.sourceType.rawValue) {
            sourceApp = pasteboard.string(forType: ClipboardPrivacyPolicy.sourceType)
        } else {
            sourceApp = nil
        }
        guard !ClipboardPrivacyPolicy.shouldIgnorePasteboard(
            types: rawTypes,
            sourceApp: sourceApp,
            isScreenLocked: ClipboardPrivacyPolicy.isMacScreenLocked()
        ) else {
            if pasteboard.changeCount == beforeCount {
                lastChangeCount = beforeCount
            }
            return
        }

        let allTargets = activeSyncTargets()
        if let text = pasteboard.string(forType: .string), !text.isEmpty,
           text.utf8.count <= ADBClipboardWire.maxTextBytes {
            // A promised item can bump changeCount while the string stays the same.
            // A real replacement must be read on the next poll, so leave lastChangeCount alone.
            let stillMatches = pasteboard.string(forType: .string) == text
            guard PasteboardChangeGate.shouldPublish(
                capturedChangeCount: beforeCount,
                latestChangeCount: pasteboard.changeCount,
                payloadStillMatches: stillMatches
            ) else { return }
            lastChangeCount = pasteboard.changeCount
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
            let stillMatches = (try? ImageClipboard.readImage(pasteboard)) == rawImage
            guard PasteboardChangeGate.shouldPublish(
                capturedChangeCount: beforeCount,
                latestChangeCount: pasteboard.changeCount,
                payloadStillMatches: stillMatches
            ) else { return }
            lastChangeCount = pasteboard.changeCount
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
            return
        }

        if pasteboard.changeCount == beforeCount {
            lastChangeCount = beforeCount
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

    func adoptPulledAndroidText(_ text: String, from device: MirrorDevice) {
        let sha = ClipboardArbitrator.sha256Hex(text)
        arbitrator.recordIncomingFromAndroid(sha256: sha, deviceID: device.id)
        writeStampedTextToMacPasteboard(text, originDeviceID: device.id)
        lastSyncSummary = "Copied clipboard · \(device.name)"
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

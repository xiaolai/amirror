import AmirrorCoreFFI
import AppKit
import CryptoKit
import Foundation

public struct ClipboardWireFrame: Equatable, Sendable {
    public let type: UInt8
    public let payload: Data

    public init(type: UInt8, payload: Data = Data()) {
        self.type = type
        self.payload = payload
    }

    public var text: String? {
        String(data: payload, encoding: .utf8)
    }
}

public enum ClipboardWireError: LocalizedError, Equatable {
    case coreUnavailable
    case codecError(String)
    case unexpectedEOF

    public var errorDescription: String? {
        switch self {
        case .coreUnavailable:
            "Core library unavailable"
        case let .codecError(message):
            message
        case .unexpectedEOF:
            "Clipboard stream closed"
        }
    }
}

/// Thin Swift wrapper delegating `ClipboardAgent` wire framing strictly to Rust core
/// (`clip_wire_encode` / `clip_wire_decode`).
public enum ClipboardWireCodec {
    public static let typeText: UInt8 = 1
    public static let typeImagePng: UInt8 = 2
    public static let typeUriClip: UInt8 = 3
    public static let typeAck: UInt8 = 4
    public static let typePing: UInt8 = 5

    public static let maxTextBytes = 262_130
    public static let maxImageBytes = 8 * 1024 * 1024
    public static let maxUriBytes = 2_048

    public static func encode(
        type: UInt8,
        payload: Data = Data(),
        client: AmirrorCoreClient
    ) throws -> Data {
        let res: AmirrorCoreClient.ClipWireEncodeResult
        do {
            res = try client.clipWireEncode(type: type, payload: payload)
        } catch {
            throw ClipboardWireError.codecError(error.localizedDescription)
        }
        guard res.ok, let frame = res.frameData else {
            throw ClipboardWireError.codecError(res.error ?? "clip_wire_encode failed")
        }
        return frame
    }

    public static func decode(
        _ bytes: Data,
        client: AmirrorCoreClient
    ) throws -> (frame: ClipboardWireFrame, consumed: Int) {
        guard !bytes.isEmpty else {
            throw ClipboardWireError.unexpectedEOF
        }
        let res: AmirrorCoreClient.ClipWireDecodeResult
        do {
            res = try client.clipWireDecode(bytes: bytes)
        } catch {
            throw ClipboardWireError.codecError(error.localizedDescription)
        }
        guard res.ok,
              let type = res.type,
              let payload = res.payloadData,
              let consumed = res.consumed else {
            throw ClipboardWireError.codecError(res.error ?? "clip_wire_decode failed")
        }
        return (ClipboardWireFrame(type: type, payload: payload), consumed)
    }

    public static func isValidPng(_ data: Data, client: AmirrorCoreClient) -> Bool {
        guard let res = try? client.clipWireEncode(type: typeImagePng, payload: data) else {
            return false
        }
        return res.ok
    }
}

final class AgentLifecycleGate: @unchecked Sendable {
    private enum SerialState {
        case running(UInt64)
        case stopping(UInt64)
    }

    private let lock = NSLock()
    private var nextGen: UInt64 = 0
    private var states: [String: SerialState] = [:]
    private var globalStopGen: UInt64 = 0

    func beginStart(serial: String) -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        nextGen &+= 1
        let gen = nextGen
        states[serial] = .running(gen)
        // Advance globalStopGen so any earlier queued wildcard stop cannot kill this start.
        globalStopGen = gen
        return gen
    }

    /// Marks `serial` stopping unless a stop is already pending for it (redundant stops must
    /// never invalidate an already-queued Rust cleanup).
    func markStopped(serial: String, forceRustStop: Bool) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        if case .stopping = states[serial] {
            return nil
        }
        guard forceRustStop || states[serial] != nil else {
            return nil
        }
        nextGen &+= 1
        let gen = nextGen
        states[serial] = .stopping(gen)
        return gen
    }

    /// Captures per-serial stop tokens for every currently running serial so a later
    /// `beginStart` for one serial survives while other prior serials still stop cleanly.
    func markStoppedAll(activeSerials: [String]) -> (globalGen: UInt64, serialStops: [(serial: String, gen: UInt64)]) {
        lock.lock()
        defer { lock.unlock() }
        nextGen &+= 1
        globalStopGen = nextGen
        var targets = Set(activeSerials)
        for (serial, state) in states {
            if case .running = state {
                targets.insert(serial)
            }
        }
        var stops: [(serial: String, gen: UInt64)] = []
        for serial in targets.sorted() {
            if case .stopping = states[serial] {
                continue
            }
            nextGen &+= 1
            let gen = nextGen
            states[serial] = .stopping(gen)
            stops.append((serial: serial, gen: gen))
        }
        return (globalStopGen, stops)
    }

    func finishStop(serial: String, gen: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if case let .stopping(cur) = states[serial], cur == gen {
            states.removeValue(forKey: serial)
        }
    }

    func isRunCurrent(serial: String, gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if case let .running(cur) = states[serial] {
            return cur == gen
        }
        return false
    }

    func isStopCurrent(serial: String, gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if case let .stopping(cur) = states[serial] {
            return cur == gen
        }
        return false
    }

    func isGlobalStopCurrent(_ gen: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return globalStopGen == gen
    }
}

/// Manages per-device `amirror-clipboard-agent.jar` lifecycle via Rust core (`clip_agent_*`)
/// while retaining native `NSPasteboard` read/write, origin tagging, privacy checks, and
/// transient Unicode IME echo suppression strictly in Swift.
///
/// Outbound images stay routed through `UploadProvider` (`clip_push_image`); this bridge
/// never invokes `clip_agent_send_image`.
@MainActor
public final class ClipboardAgentBridge {
    public static let originPasteboardType = NSPasteboard.PasteboardType("app.amirror.clipboard.origin")
    public nonisolated static let remoteJarPath = "/data/local/tmp/amirror-clipboard-agent.jar"
    public static let defaultSuppressionSeconds: TimeInterval = 2.5

    public var coreClient: AmirrorCoreClient?
    public var onCheckMacPrivacy: (() -> Bool)?
    public var shouldAcceptIncoming: ((_ isImage: Bool) -> Bool)?
    public var isScreenLocked: () -> Bool = { AppState.isMacScreenLocked() }

    private struct SessionEntry {
        let serial: String
        let allowImages: Bool
        let generation: UInt64
        var rustGen: UInt64?
        var verifiedActive: Bool
        let onStateChange: @MainActor (ClipboardAgentStatus) -> Void
        let onReceiveText: (@MainActor (String) -> Void)?
        let onReceivePng: (@MainActor (Data) -> Void)?
    }

    private let isTestEnvironment: Bool
    private let lifecycleGate = AgentLifecycleGate()
    private var sessions: [String: SessionEntry] = [:]
    private var inFlightPolls = Set<String>()
    private var suppressionExpiry: [String: Date] = [:]
    private var pollTask: Task<Void, Never>?
    private var lastObservedChangeCount: Int = NSPasteboard.general.changeCount

    public init(coreClient: AmirrorCoreClient? = nil, isTestEnvironment: Bool? = nil) {
        self.coreClient = coreClient
        self.isTestEnvironment = isTestEnvironment
            ?? (ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil)
    }

    public static func locateClipboardAgentJarPath(
        bundle: Bundle = .main,
        env: [String: String] = ProcessInfo.processInfo.environment,
        cwd: String = FileManager.default.currentDirectoryPath
    ) -> String? {
        var candidates: [String] = []
        if let override = env["AMIRROR_CLIPBOARD_AGENT_JAR"], !override.isEmpty {
            candidates.append(override)
        }
        if let bundled = bundle.url(forResource: "amirror-clipboard-agent", withExtension: "jar")?.path {
            candidates.append(bundled)
        }
        candidates.append("\(cwd)/packaging/amirror-clipboard-agent.jar")
        candidates.append("\(cwd)/android/clipboard-agent/amirror-clipboard-agent.jar")
        candidates.append("\(cwd)/dist/aMirror.app/Contents/Resources/amirror-clipboard-agent.jar")
        candidates.append("\(cwd)/dist/amirror.app/Contents/Resources/amirror-clipboard-agent.jar")
        let fm = FileManager.default
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func isActive(serial: String) -> Bool {
        sessions[serial]?.verifiedActive == true
    }

    public func activeAllowImages(serial: String) -> Bool? {
        sessions[serial]?.allowImages
    }

    public func hasSession(serial: String) -> Bool {
        sessions[serial] != nil
    }

    func activeSessionCountForTesting() -> Int {
        sessions.count
    }

    public func suppressIncomingText(
        _ text: String,
        duration: TimeInterval = ClipboardAgentBridge.defaultSuppressionSeconds,
        now: Date = Date()
    ) {
        guard !text.isEmpty else { return }
        suppressIncomingData(Data(text.utf8), duration: duration, now: now)
    }

    public func suppressIncomingData(
        _ data: Data,
        duration: TimeInterval = ClipboardAgentBridge.defaultSuppressionSeconds,
        now: Date = Date()
    ) {
        pruneExpiredSuppressions(now: now)
        guard duration > 0 else { return }
        suppressionExpiry[Self.sha256Hex(data)] = now.addingTimeInterval(duration)
    }

    public func shouldSuppressIncomingData(_ data: Data, now: Date = Date()) -> Bool {
        pruneExpiredSuppressions(now: now)
        let key = Self.sha256Hex(data)
        guard let expiry = suppressionExpiry[key] else { return false }
        return expiry > now
    }

    private func pruneExpiredSuppressions(now: Date) {
        suppressionExpiry = suppressionExpiry.filter { $0.value > now }
    }

    public func evaluateIncomingText(
        _ data: Data,
        now: Date = Date(),
        onAccept: ((String) -> Void)? = nil
    ) -> Bool {
        guard !isScreenLocked() else { return false }
        guard shouldAcceptIncoming?(false) ?? true else { return false }
        guard data.count >= 1, data.count <= ClipboardWireCodec.maxTextBytes,
              let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            return false
        }
        guard !shouldSuppressIncomingData(data, now: now) else { return false }
        if let onAccept {
            onAccept(text)
        } else {
            writeTextToPasteboard(text)
        }
        return true
    }

    public func evaluateIncomingPng(
        _ data: Data,
        now: Date = Date(),
        onAccept: ((Data) -> Void)? = nil
    ) -> Bool {
        guard !isScreenLocked() else { return false }
        guard shouldAcceptIncoming?(true) ?? true else { return false }
        guard let client = coreClient, ClipboardWireCodec.isValidPng(data, client: client) else {
            return false
        }
        guard !shouldSuppressIncomingData(data, now: now) else { return false }
        if let onAccept {
            onAccept(data)
        } else {
            writePngToPasteboard(data)
        }
        return true
    }

    public func start(
        serial: String,
        adbPath: String,
        jarPath: String,
        allowImages: Bool,
        onStateChange: @escaping @MainActor (ClipboardAgentStatus) -> Void,
        onReceiveText: (@MainActor (String) -> Void)? = nil,
        onReceivePng: (@MainActor (Data) -> Void)? = nil
    ) {
        guard !isTestEnvironment else { return }
        guard let client = coreClient else {
            onStateChange(.unavailable("Core library unavailable"))
            return
        }

        let inheritedRustGen = sessions[serial]?.rustGen
        let generation = lifecycleGate.beginStart(serial: serial)
        sessions[serial] = SessionEntry(
            serial: serial,
            allowImages: allowImages,
            generation: generation,
            rustGen: inheritedRustGen,
            verifiedActive: false,
            onStateChange: onStateChange,
            onReceiveText: onReceiveText,
            onReceivePng: onReceivePng
        )
        inFlightPolls.remove(serial)
        onStateChange(.starting)

        let suppressionMs = UInt64(Self.defaultSuppressionSeconds * 1_000)
        let gate = lifecycleGate
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard gate.isRunCurrent(serial: serial, gen: generation) else { return }
            let outcome: Result<AmirrorCoreClient.ClipAgentStartResult, Error>
            do {
                let res = try client.clipAgentStart(
                    serial: serial,
                    jarPath: jarPath,
                    adbPath: adbPath,
                    allowImages: allowImages,
                    suppressionMs: suppressionMs
                )
                outcome = .success(res)
            } catch {
                outcome = .failure(error)
            }

            Task { @MainActor [weak self] in
                guard let self,
                      let current = self.sessions[serial],
                      current.generation == generation else {
                    if case let .success(res) = outcome, res.ok, let rustGen = res.gen {
                        DispatchQueue.global(qos: .utility).async {
                            _ = try? client.clipAgentStop(serial: serial, expectedGen: rustGen)
                        }
                    }
                    return
                }
                switch outcome {
                case let .success(res) where res.ok:
                    self.sessions[serial]?.verifiedActive = true
                    self.sessions[serial]?.rustGen = res.gen
                    self.startPollerIfNeeded()
                    current.onStateChange(.active)
                case let .success(res):
                    self.sessions.removeValue(forKey: serial)
                    self.inFlightPolls.remove(serial)
                    self.stopPollerIfIdle()
                    _ = self.lifecycleGate.markStopped(serial: serial, forceRustStop: false)
                    current.onStateChange(.unavailable(res.error ?? "ClipboardAgent start failed"))
                case let .failure(error):
                    self.sessions.removeValue(forKey: serial)
                    self.inFlightPolls.remove(serial)
                    self.stopPollerIfIdle()
                    _ = self.lifecycleGate.markStopped(serial: serial, forceRustStop: false)
                    current.onStateChange(.unavailable(error.localizedDescription))
                }
            }
        }
    }

    var stopDispatchOverrideForTesting: ((_ serial: String, _ expectedGen: UInt64?) -> Void)?

    public func stop(serial: String) {
        let removed = sessions.removeValue(forKey: serial)
        let hadSession = removed != nil
        let expectedGen = removed?.rustGen
        inFlightPolls.remove(serial)
        stopPollerIfIdle()
        guard let stopGen = lifecycleGate.markStopped(serial: serial, forceRustStop: hadSession) else {
            return
        }
        // Pending starts (rustGen == nil) must NOT emit an unconditional Rust stop that could
        // race and kill a replacement start; the in-flight start completion stops its own `res.gen`.
        guard let expectedGen else {
            lifecycleGate.finishStop(serial: serial, gen: stopGen)
            return
        }
        if let override = stopDispatchOverrideForTesting {
            override(serial, expectedGen)
            lifecycleGate.finishStop(serial: serial, gen: stopGen)
            return
        }
        guard let client = coreClient else {
            lifecycleGate.finishStop(serial: serial, gen: stopGen)
            return
        }
        let gate = lifecycleGate
        DispatchQueue.global(qos: .utility).async {
            guard gate.isStopCurrent(serial: serial, gen: stopGen) else { return }
            _ = try? client.clipAgentStop(serial: serial, expectedGen: expectedGen)
            gate.finishStop(serial: serial, gen: stopGen)
        }
    }

    public func stopAll() {
        let expectedGens = sessions.compactMapValues(\.rustGen)
        let activeSerials = Array(sessions.keys)
        sessions.removeAll()
        inFlightPolls.removeAll()
        stopPollerIfIdle()
        let (_, serialStops) = lifecycleGate.markStoppedAll(activeSerials: activeSerials)
        guard !serialStops.isEmpty else { return }
        let gate = lifecycleGate
        let targetedStops: [(serial: String, gen: UInt64, rustGen: UInt64)] = serialStops.compactMap { stop in
            guard let rustGen = expectedGens[stop.serial] else {
                // Pending start completion stops its own `res.gen` without risking a replacement start.
                gate.finishStop(serial: stop.serial, gen: stop.gen)
                return nil
            }
            return (serial: stop.serial, gen: stop.gen, rustGen: rustGen)
        }
        guard !targetedStops.isEmpty else { return }
        if let override = stopDispatchOverrideForTesting {
            for stop in targetedStops {
                override(stop.serial, stop.rustGen)
                gate.finishStop(serial: stop.serial, gen: stop.gen)
            }
            return
        }
        guard let client = coreClient else {
            for stop in targetedStops {
                gate.finishStop(serial: stop.serial, gen: stop.gen)
            }
            return
        }
        DispatchQueue.global(qos: .utility).async {
            for stop in targetedStops {
                guard gate.isStopCurrent(serial: stop.serial, gen: stop.gen) else { continue }
                _ = try? client.clipAgentStop(serial: stop.serial, expectedGen: stop.rustGen)
                gate.finishStop(serial: stop.serial, gen: stop.gen)
            }
        }
    }

    private func startPollerIfNeeded() {
        guard pollTask == nil else { return }
        lastObservedChangeCount = NSPasteboard.general.changeCount
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self else { break }
                self.pollMacPasteboardOnce()
                self.pollRemoteEventsOnce()
            }
        }
    }

    private func stopPollerIfIdle() {
        if !sessions.values.contains(where: \.verifiedActive) {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private func pollMacPasteboardOnce() {
        let pb = NSPasteboard.general
        let current = pb.changeCount
        guard current != lastObservedChangeCount else { return }
        lastObservedChangeCount = current

        let activeSessions = sessions.values.filter(\.verifiedActive)
        guard !activeSessions.isEmpty, let client = coreClient else { return }

        if let types = pb.types, types.contains(Self.originPasteboardType) {
            return
        }
        guard !isScreenLocked() else { return }
        guard onCheckMacPrivacy?() ?? false else { return }
        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        guard pb.changeCount == current else { return }

        let utf8 = Data(text.utf8)
        guard utf8.count <= ClipboardWireCodec.maxTextBytes else { return }
        suppressIncomingData(utf8, duration: Self.defaultSuppressionSeconds)
        for session in activeSessions {
            let serial = session.serial
            let gen = session.generation
            let gate = lifecycleGate
            DispatchQueue.global(qos: .utility).async {
                guard gate.isRunCurrent(serial: serial, gen: gen) else { return }
                _ = try? client.clipAgentSendText(serial: serial, text: text)
            }
        }
    }

    private func deliverEvents(
        _ events: [AmirrorCoreClient.ClipAgentEvent],
        allowImages: Bool,
        onReceiveText: (@MainActor (String) -> Void)?,
        onReceivePng: (@MainActor (Data) -> Void)?
    ) {
        for event in events {
            switch event {
            case let .text(text):
                _ = evaluateIncomingText(Data(text.utf8), onAccept: onReceiveText)
            case let .imagePng(png):
                guard allowImages else { continue }
                _ = evaluateIncomingPng(png, onAccept: onReceivePng)
            case .uriClip:
                continue
            }
        }
    }

    func handlePollResult(
        _ pollRes: Result<AmirrorCoreClient.ClipAgentPollResult, Error>,
        serial: String,
        generation gen: UInt64
    ) {
        guard let current = sessions[serial], current.generation == gen else {
            return
        }
        switch pollRes {
        case let .success(res):
            // Drain final queued events BEFORE EOF/inactive teardown.
            if res.ok {
                deliverEvents(
                    res.events,
                    allowImages: current.allowImages,
                    onReceiveText: current.onReceiveText,
                    onReceivePng: current.onReceivePng
                )
            }
            guard let currentAfter = sessions[serial], currentAfter.generation == gen else { return }
            if !res.ok || !res.active {
                let expectedGen = currentAfter.rustGen
                sessions.removeValue(forKey: serial)
                stopPollerIfIdle()
                if let stopGen = lifecycleGate.markStopped(serial: serial, forceRustStop: true) {
                    if let expectedGen, let client = coreClient {
                        let gate = lifecycleGate
                        DispatchQueue.global(qos: .utility).async {
                            guard gate.isStopCurrent(serial: serial, gen: stopGen) else { return }
                            _ = try? client.clipAgentStop(serial: serial, expectedGen: expectedGen)
                            gate.finishStop(serial: serial, gen: stopGen)
                        }
                    } else {
                        lifecycleGate.finishStop(serial: serial, gen: stopGen)
                    }
                }
                current.onStateChange(.unavailable(res.error ?? "ClipboardAgent disconnected"))
            }
        case let .failure(error):
            let expectedGen = current.rustGen
            sessions.removeValue(forKey: serial)
            stopPollerIfIdle()
            if let stopGen = lifecycleGate.markStopped(serial: serial, forceRustStop: true) {
                if let expectedGen, let client = coreClient {
                    let gate = lifecycleGate
                    DispatchQueue.global(qos: .utility).async {
                        guard gate.isStopCurrent(serial: serial, gen: stopGen) else { return }
                        _ = try? client.clipAgentStop(serial: serial, expectedGen: expectedGen)
                        gate.finishStop(serial: serial, gen: stopGen)
                    }
                } else {
                    lifecycleGate.finishStop(serial: serial, gen: stopGen)
                }
            }
            current.onStateChange(.unavailable(error.localizedDescription))
        }
    }

    func seedActiveSessionForTesting(
        serial: String,
        allowImages: Bool = false,
        rustGen: UInt64? = nil,
        onStateChange: @escaping @MainActor (ClipboardAgentStatus) -> Void,
        onReceiveText: (@MainActor (String) -> Void)? = nil,
        onReceivePng: (@MainActor (Data) -> Void)? = nil
    ) -> UInt64 {
        let gen = lifecycleGate.beginStart(serial: serial)
        sessions[serial] = SessionEntry(
            serial: serial,
            allowImages: allowImages,
            generation: gen,
            rustGen: rustGen,
            verifiedActive: true,
            onStateChange: onStateChange,
            onReceiveText: onReceiveText,
            onReceivePng: onReceivePng
        )
        return gen
    }

    func beginPendingReplacementForTesting(
        serial: String,
        allowImages: Bool = true,
        onStateChange: @escaping @MainActor (ClipboardAgentStatus) -> Void
    ) -> UInt64 {
        let inheritedRustGen = sessions[serial]?.rustGen
        let gen = lifecycleGate.beginStart(serial: serial)
        sessions[serial] = SessionEntry(
            serial: serial,
            allowImages: allowImages,
            generation: gen,
            rustGen: inheritedRustGen,
            verifiedActive: false,
            onStateChange: onStateChange,
            onReceiveText: nil,
            onReceivePng: nil
        )
        return gen
    }

    private func pollRemoteEventsOnce() {
        guard let client = coreClient else { return }
        let activeSessions = sessions.values.filter(\.verifiedActive)
        for session in activeSessions {
            let serial = session.serial
            let gen = session.generation
            guard inFlightPolls.insert(serial).inserted else { continue }
            let gate = lifecycleGate
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard gate.isRunCurrent(serial: serial, gen: gen) else { return }
                let pollRes = Result { try client.clipAgentPoll(serial: serial, maxItems: 64) }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.inFlightPolls.remove(serial)
                    self.handlePollResult(pollRes, serial: serial, generation: gen)
                }
            }
        }
    }

    private func writeTextToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data([1]), forType: Self.originPasteboardType)
        pb.clearContents()
        if pb.writeObjects([item]) {
            lastObservedChangeCount = pb.changeCount
        }
    }

    private func writePngToPasteboard(_ pngData: Data) {
        let pb = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        item.setData(Data([1]), forType: Self.originPasteboardType)
        pb.clearContents()
        if pb.writeObjects([item]) {
            lastObservedChangeCount = pb.changeCount
        }
    }
}

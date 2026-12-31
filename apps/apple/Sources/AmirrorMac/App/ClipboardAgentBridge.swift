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

    public var text: String? { String(data: payload, encoding: .utf8) }
}

public enum ClipboardWireError: LocalizedError, Equatable {
    case coreUnavailable
    case codecError(String)
    case unexpectedEOF

    public var errorDescription: String? {
        switch self {
        case .coreUnavailable: "Core library unavailable"
        case let .codecError(message): message
        case .unexpectedEOF: "Clipboard stream closed"
        }
    }
}

/// Thin Swift wrapper delegating `ClipboardAgent` wire framing strictly to Rust core.
public enum ClipboardWireCodec {
    public static let typeText: UInt8 = 1
    public static let typeImagePng: UInt8 = 2
    public static let typeUriClip: UInt8 = 3
    public static let typeAck: UInt8 = 4
    public static let typePing: UInt8 = 5
    public static let maxTextBytes = 262_130
    public static let maxImageBytes = 8 * 1024 * 1024
    public static let maxUriBytes = 2_048

    public static func encode(type: UInt8, payload: Data = Data(), client: AmirrorCoreClient) throws -> Data {
        let res = try client.clipWireEncode(type: type, payload: payload)
        guard res.ok, let frame = res.frameData else {
            throw ClipboardWireError.codecError(res.error ?? "clip_wire_encode failed")
        }
        return frame
    }

    public static func decode(_ bytes: Data, client: AmirrorCoreClient) throws -> (frame: ClipboardWireFrame, consumed: Int) {
        guard !bytes.isEmpty else { throw ClipboardWireError.unexpectedEOF }
        let res = try client.clipWireDecode(bytes: bytes)
        guard res.ok, let type = res.type, let payload = res.payloadData, let consumed = res.consumed else {
            throw ClipboardWireError.codecError(res.error ?? "clip_wire_decode failed")
        }
        return (ClipboardWireFrame(type: type, payload: payload), consumed)
    }

    public static func isValidPng(_ data: Data, client: AmirrorCoreClient) -> Bool {
        (try? client.clipWireEncode(type: typeImagePng, payload: data))?.ok == true
    }
}

/// Thin native `NSPasteboard` adapter delegating agent lifecycle, `#4040` atomic `gen`/`epoch`
/// race protection, echo suppression, and arbitration strictly to Rust `ClipboardCoordinator`.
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
        let requestSeq: UInt64
        let serial: String
        let allowImages: Bool
        var rustGen: UInt64?
        var verifiedActive: Bool
        let onStateChange: @MainActor (ClipboardAgentStatus) -> Void
        let onReceiveText: (@MainActor (String) -> Void)?
        let onReceivePng: (@MainActor (Data) -> Void)?
    }

    private nonisolated static let seqLock = NSLock()
    private nonisolated(unsafe) static var nextSeqValue: UInt64 = 0
    private nonisolated static func nextClientSeq() -> UInt64 {
        seqLock.lock(); defer { seqLock.unlock() }
        nextSeqValue = nextSeqValue &+ 1; if nextSeqValue == 0 { nextSeqValue = 1 }
        return nextSeqValue
    }

    private let isTestEnvironment: Bool
    private var sessions: [String: SessionEntry] = [:]
    private var inFlightPolls: [String: UInt64] = [:]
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
        if let override = env["AMIRROR_CLIPBOARD_AGENT_JAR"], !override.isEmpty { candidates.append(override) }
        if let bundled = bundle.url(forResource: "amirror-clipboard-agent", withExtension: "jar")?.path { candidates.append(bundled) }
        candidates.append("\(cwd)/packaging/amirror-clipboard-agent.jar")
        candidates.append("\(cwd)/android/clipboard-agent/amirror-clipboard-agent.jar")
        candidates.append("\(cwd)/dist/aMirror.app/Contents/Resources/amirror-clipboard-agent.jar")
        candidates.append("\(cwd)/dist/amirror.app/Contents/Resources/amirror-clipboard-agent.jar")
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func isActive(serial: String) -> Bool { sessions[serial]?.verifiedActive == true }
    public func activeAllowImages(serial: String) -> Bool? { sessions[serial]?.allowImages }
    public func hasSession(serial: String) -> Bool { sessions[serial] != nil }

    public func suppressIncomingText(_ text: String, duration: TimeInterval = defaultSuppressionSeconds, now: Date = Date()) {
        guard !text.isEmpty else { return }
        suppressIncomingData(Data(text.utf8), duration: duration, now: now)
    }

    public func suppressIncomingData(_ data: Data, duration: TimeInterval = defaultSuppressionSeconds, now: Date = Date()) {
        guard duration > 0, let client = coreClient else { return }
        let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1_000))
        _ = try? client.dispatchJSON([
            "op": "clip_suppress_echo",
            "sha256": Self.sha256Hex(data),
            "duration_ms": UInt64(duration * 1_000),
            "now_ms": nowMs,
        ])
    }

    public func evaluateIncomingText(_ data: Data, now: Date = Date(), onAccept: ((String) -> Void)? = nil) -> Bool {
        guard !isScreenLocked(), shouldAcceptIncoming?(false) ?? true,
              data.count >= 1, data.count <= ClipboardWireCodec.maxTextBytes,
              let text = String(data: data, encoding: .utf8), !text.isEmpty,
              allowIncomingArbitration(data, now: now) else { return false }
        if let onAccept { onAccept(text) } else { writeTextToPasteboard(text) }
        return true
    }

    public func evaluateIncomingPng(_ data: Data, now: Date = Date(), onAccept: ((Data) -> Void)? = nil) -> Bool {
        guard !isScreenLocked(), shouldAcceptIncoming?(true) ?? true,
              let client = coreClient, ClipboardWireCodec.isValidPng(data, client: client),
              allowIncomingArbitration(data, now: now) else { return false }
        if let onAccept { onAccept(data) } else { writePngToPasteboard(data) }
        return true
    }

    private func allowIncomingArbitration(_ data: Data, now: Date) -> Bool {
        guard let client = coreClient else { return false }
        let nowMs = UInt64(max(0, now.timeIntervalSince1970 * 1_000))
        guard let raw = try? client.dispatchJSON([
            "op": "clip_arbitrate_incoming",
            "sha256": Self.sha256Hex(data),
            "device_id": "host",
            "is_sensitive": false,
            "now_ms": nowMs,
        ]),
              let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any] else { return false }
        return obj["accept"] as? Bool == true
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
        guard let client = coreClient else { onStateChange(.unavailable("Core library unavailable")); return }
        let inherited = sessions[serial]?.rustGen
        let seq = Self.nextClientSeq()
        sessions[serial] = SessionEntry(
            requestSeq: seq, serial: serial, allowImages: allowImages, rustGen: inherited,
            verifiedActive: false, onStateChange: onStateChange,
            onReceiveText: onReceiveText, onReceivePng: onReceivePng
        )
        onStateChange(.starting)
        let suppressionMs = UInt64(Self.defaultSuppressionSeconds * 1_000)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            // Rust enforces atomic client_seq ordering inside begin_agent_start_with_seq.
            let res = Result {
                try client.clipAgentStart(serial: serial, jarPath: jarPath, adbPath: adbPath, allowImages: allowImages, suppressionMs: suppressionMs, clientSeq: seq)
            }
            Task { @MainActor [weak self] in
                guard let self, self.sessions[serial]?.requestSeq == seq else {
                    if case let .success(ok) = res, ok.ok, ok.aborted != true, let gen = ok.gen {
                        let stopSeq = Self.nextClientSeq()
                        DispatchQueue.global(qos: .utility).async { _ = try? client.clipAgentStop(serial: serial, expectedGen: gen, clientSeq: stopSeq) }
                    }
                    return
                }
                switch res {
                case let .success(ok) where ok.ok:
                    self.sessions[serial]?.verifiedActive = true; self.sessions[serial]?.rustGen = ok.gen
                    self.startPollerIfNeeded(); onStateChange(.active)
                case let .success(ok) where ok.aborted == true:
                    self.sessions.removeValue(forKey: serial); self.stopPollerIfIdle()
                    onStateChange(.unavailable(ok.error ?? "ClipboardAgent start aborted"))
                case let .success(ok):
                    self.sessions.removeValue(forKey: serial); self.stopPollerIfIdle()
                    onStateChange(.unavailable(ok.error ?? "ClipboardAgent start failed"))
                case let .failure(err):
                    self.sessions.removeValue(forKey: serial); self.stopPollerIfIdle()
                    onStateChange(.unavailable(err.localizedDescription))
                }
            }
        }
    }

    public func stop(serial: String) {
        let seq = Self.nextClientSeq()
        let removed = sessions.removeValue(forKey: serial)
        stopPollerIfIdle()
        guard let client = coreClient else { return }
        let gen = removed?.rustGen
        DispatchQueue.global(qos: .utility).async {
            _ = try? client.clipAgentStop(serial: serial, expectedGen: gen, clientSeq: seq)
        }
    }

    public func stopAll() {
        let seq = Self.nextClientSeq()
        let hadSessions = !sessions.isEmpty
        sessions.removeAll()
        stopPollerIfIdle()
        guard let client = coreClient, hadSessions else { return }
        DispatchQueue.global(qos: .utility).async {
            _ = try? client.clipAgentStop(serial: nil, expectedGen: nil, clientSeq: seq)
        }
    }

    func handleWriteHostClipboardEffect(_ effect: [String: Any]) {
        guard !isScreenLocked() else { return }
        if let serial = effect["serial"] as? String, !serial.isEmpty,
           sessions[serial]?.verifiedActive != true { return }
        if let text = effect["text"] as? String, !text.isEmpty, shouldAcceptIncoming?(false) ?? true {
            writeTextToPasteboard(text)
            if let serial = effect["serial"] as? String { sessions[serial]?.onReceiveText?(text) }
        } else if let b64 = effect["png_b64"] as? String, let data = Data(base64Encoded: b64),
                  shouldAcceptIncoming?(true) ?? true {
            writePngToPasteboard(data)
            if let serial = effect["serial"] as? String { sessions[serial]?.onReceivePng?(data) }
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
        let active = sessions.values.filter(\.verifiedActive)
        guard !active.isEmpty, let client = coreClient else { return }
        if let types = pb.types, types.contains(Self.originPasteboardType) { return }
        guard !isScreenLocked(), onCheckMacPrivacy?() ?? false,
              let text = pb.string(forType: .string), !text.isEmpty,
              pb.changeCount == current, text.utf8.count <= ClipboardWireCodec.maxTextBytes else { return }
        let types = (pb.types ?? []).map(\.rawValue)
        let sourceApp = pb.string(forType: NSPasteboard.PasteboardType("org.nspasteboard.source"))
        let targets = active.map { (serial: $0.serial, gen: $0.rustGen) }
        DispatchQueue.global(qos: .utility).async {
            for target in targets {
                if AppState.isMacScreenLocked() { break }
                var req: [String: Any] = [
                    "op": AmirrorDispatchOp.clipboardHostChanged,
                    "serial": target.serial,
                    "text": text,
                    "types": types,
                ]
                if let gen = target.gen { req["expected_gen"] = gen }
                if let sourceApp { req["source_app"] = sourceApp }
                _ = try? client.dispatchJSON(req)
            }
        }
    }

    private func pollRemoteEventsOnce() {
        guard let client = coreClient else { return }
        for session in sessions.values where session.verifiedActive {
            let serial = session.serial
            let reqSeq = session.requestSeq
            if inFlightPolls[serial] == reqSeq { continue }
            inFlightPolls[serial] = reqSeq
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let res = try? client.clipAgentPoll(serial: serial, maxItems: 64)
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.inFlightPolls[serial] == reqSeq {
                        self.inFlightPolls.removeValue(forKey: serial)
                    }
                    guard let res else { return }
                    // Rust ClipboardCoordinator delivers accepted items strictly via WriteHostClipboard
                    // effects (single delivery path); ignore stale poll completions for replaced sessions.
                    guard let cur = self.sessions[serial], cur.requestSeq == reqSeq else { return }
                    if !res.ok || !res.active {
                        let stopSeq = Self.nextClientSeq()
                        let gen = cur.rustGen
                        self.sessions.removeValue(forKey: serial)
                        self.stopPollerIfIdle()
                        if let gen {
                            DispatchQueue.global(qos: .utility).async {
                                _ = try? client.clipAgentStop(serial: serial, expectedGen: gen, clientSeq: stopSeq)
                            }
                        }
                        cur.onStateChange(.unavailable(res.error ?? "ClipboardAgent disconnected"))
                    }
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
        if pb.writeObjects([item]) { lastObservedChangeCount = pb.changeCount }
    }

    private func writePngToPasteboard(_ pngData: Data) {
        let pb = NSPasteboard.general
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        item.setData(Data([1]), forType: Self.originPasteboardType)
        pb.clearContents()
        if pb.writeObjects([item]) { lastObservedChangeCount = pb.changeCount }
    }
}

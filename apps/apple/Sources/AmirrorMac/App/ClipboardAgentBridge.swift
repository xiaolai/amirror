import AppKit
import CryptoKit
import Darwin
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
    case unknownType(UInt8)
    case invalidLength(type: UInt8, length: Int)
    case unexpectedEOF
    case ioError(String)

    public var errorDescription: String? {
        switch self {
        case let .unknownType(type):
            "Unknown clipboard frame type: \(type)"
        case let .invalidLength(type, length):
            "Invalid clipboard frame length \(length) for type \(type)"
        case .unexpectedEOF:
            "Clipboard stream closed"
        case let .ioError(message):
            message
        }
    }
}

/// Byte-compatible Swift codec matching `android/clipboard-agent/.../ClipboardWireCodec.java`.
/// Wire layout: 1-byte type + 4-byte big-endian UInt32 length + payload bytes.
public enum ClipboardWireCodec {
    public static let typeText: UInt8 = 1
    public static let typeImagePng: UInt8 = 2
    public static let typeUriClip: UInt8 = 3
    public static let typeAck: UInt8 = 4
    public static let typePing: UInt8 = 5

    public static let maxTextBytes = 262_130
    public static let maxImageBytes = 8 * 1024 * 1024
    public static let maxUriBytes = 2_048

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public static func validate(type: UInt8, length: Int) throws {
        guard length >= 0 else {
            throw ClipboardWireError.invalidLength(type: type, length: length)
        }
        switch type {
        case typeText:
            guard length >= 1 && length <= maxTextBytes else {
                throw ClipboardWireError.invalidLength(type: type, length: length)
            }
        case typeImagePng:
            guard length >= 1 && length <= maxImageBytes else {
                throw ClipboardWireError.invalidLength(type: type, length: length)
            }
        case typeUriClip:
            guard length >= 1 && length <= maxUriBytes else {
                throw ClipboardWireError.invalidLength(type: type, length: length)
            }
        case typeAck:
            guard length == 1 else {
                throw ClipboardWireError.invalidLength(type: type, length: length)
            }
        case typePing:
            guard length == 0 else {
                throw ClipboardWireError.invalidLength(type: type, length: length)
            }
        default:
            throw ClipboardWireError.unknownType(type)
        }
    }

    public static func encode(type: UInt8, payload: Data = Data()) throws -> Data {
        try validate(type: type, length: payload.count)
        var out = Data(capacity: 5 + payload.count)
        out.append(type)
        var beLen = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &beLen) { out.append(contentsOf: $0) }
        if !payload.isEmpty {
            out.append(payload)
        }
        return out
    }

    public static func readFrame(from handle: FileHandle) throws -> ClipboardWireFrame {
        try readFrame { count in
            var result = Data()
            result.reserveCapacity(count)
            while result.count < count {
                let remaining = count - result.count
                guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else {
                    throw ClipboardWireError.unexpectedEOF
                }
                result.append(chunk)
            }
            return result
        }
    }

    public static func readFrame(fromFd fd: Int32) throws -> ClipboardWireFrame {
        try readFrame { count in
            var buffer = [UInt8](repeating: 0, count: count)
            var offset = 0
            while offset < count {
                let n = buffer.withUnsafeMutableBytes { raw -> ssize_t in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.read(fd, base.advanced(by: offset), count - offset)
                }
                if n > 0 {
                    offset += n
                } else if n == 0 {
                    throw ClipboardWireError.unexpectedEOF
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    throw ClipboardWireError.ioError(String(cString: strerror(err)))
                }
            }
            return Data(buffer)
        }
    }

    public static func readFrame(from readExact: (Int) throws -> Data) throws -> ClipboardWireFrame {
        let header = try readExact(5)
        guard header.count == 5 else {
            throw ClipboardWireError.unexpectedEOF
        }
        let type = header[header.startIndex]
        let b0 = UInt32(header[header.index(header.startIndex, offsetBy: 1)])
        let b1 = UInt32(header[header.index(header.startIndex, offsetBy: 2)])
        let b2 = UInt32(header[header.index(header.startIndex, offsetBy: 3)])
        let b3 = UInt32(header[header.index(header.startIndex, offsetBy: 4)])
        let rawLen = (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
        guard rawLen <= UInt32(Int32.max) else {
            throw ClipboardWireError.invalidLength(type: type, length: Int.max)
        }
        let length = Int(rawLen)
        try validate(type: type, length: length)
        let payload = length > 0 ? try readExact(length) : Data()
        guard payload.count == length else {
            throw ClipboardWireError.unexpectedEOF
        }
        return ClipboardWireFrame(type: type, payload: payload)
    }

    public static func isValidPng(_ data: Data) -> Bool {
        guard data.count >= pngSignature.count, data.count <= maxImageBytes else {
            return false
        }
        return data.prefix(pngSignature.count).elementsEqual(pngSignature)
    }
}

final class BridgeSessionState: @unchecked Sendable {
    let serial: String
    let adbPath: String
    let socketName: String
    let allowImages: Bool
    let generation: UUID
    private let lock = NSLock()
    private var process: Process?
    private var localPort: UInt16?
    private var socketFd: Int32 = -1
    private var socketFdRefs: Int = 0
    private var stderrTail = Data()
    private var stopped = false
    let writeQueue: DispatchQueue
    var startupTask: Task<Void, Never>?
    var verifiedActive = false

    init(serial: String, adbPath: String, socketName: String, allowImages: Bool, generation: UUID) {
        self.serial = serial
        self.adbPath = adbPath
        self.socketName = socketName
        self.allowImages = allowImages
        self.generation = generation
        self.writeQueue = DispatchQueue(label: "amirror.clipbridge.write.\(socketName)")
    }

    func setProcess(_ proc: Process) {
        lock.lock()
        let shouldTerminate = stopped
        process = proc
        lock.unlock()
        if shouldTerminate && proc.isRunning {
            proc.terminate()
        }
    }

    func hasProcessExited() -> Bool {
        lock.lock()
        let exited = process.map { !$0.isRunning } ?? false
        lock.unlock()
        return exited
    }

    func appendStderr(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        lock.lock()
        stderrTail.append(chunk)
        if stderrTail.count > 2_048 {
            stderrTail = Data(stderrTail.suffix(2_048))
        }
        lock.unlock()
    }

    func stderrSummary() -> String {
        lock.lock()
        let copy = stderrTail
        lock.unlock()
        return String(decoding: copy, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setLocalPort(_ port: UInt16) -> Bool {
        lock.lock()
        let cancelled = stopped
        if !cancelled {
            localPort = port
        }
        lock.unlock()
        return !cancelled
    }

    func setSocketFd(_ fd: Int32) -> Bool {
        var oldToShutdown: Int32 = -1
        var oldShouldClose = false
        lock.lock()
        if stopped {
            lock.unlock()
            Darwin.close(fd)
            return false
        }
        if socketFd >= 0 {
            oldToShutdown = socketFd
            socketFdRefs = max(0, socketFdRefs - 1)
            oldShouldClose = (socketFdRefs == 0)
        }
        socketFd = fd
        socketFdRefs = 1
        lock.unlock()
        if oldToShutdown >= 0 {
            closeOwnedFd(oldToShutdown, closeNow: oldShouldClose)
        }
        return true
    }

    func acquireReadLoopFd(_ expected: Int32) -> Bool {
        lock.lock()
        let ok = !stopped && socketFd == expected
        if ok {
            socketFdRefs += 1
        }
        lock.unlock()
        return ok
    }

    func releaseReadLoopFd(_ expected: Int32) {
        lock.lock()
        socketFdRefs = max(0, socketFdRefs - 1)
        let shouldClose = (socketFdRefs == 0 && socketFd != expected)
        lock.unlock()
        if shouldClose {
            writeQueue.async {
                Darwin.close(expected)
            }
        }
    }

    func enqueueWrite(_ data: Data) {
        writeQueue.async { [self] in
            lock.lock()
            let activeFd = stopped ? -1 : socketFd
            lock.unlock()
            guard activeFd >= 0 else { return }
            _ = ClipboardAgentBridge.writeAll(fd: activeFd, data: data)
        }
    }

    func clearSocketFdIfMatching(_ expected: Int32) {
        var shouldClose = false
        var matched = false
        lock.lock()
        if socketFd == expected {
            socketFd = -1
            socketFdRefs = max(0, socketFdRefs - 1)
            shouldClose = (socketFdRefs == 0)
            matched = true
        }
        lock.unlock()
        if matched {
            closeOwnedFd(expected, closeNow: shouldClose)
        }
    }

    func isStopped() -> Bool {
        lock.lock()
        let s = stopped
        lock.unlock()
        return s
    }

    func markStoppedAndExtract() -> (process: Process?, port: UInt16?, fd: Int32, shouldCloseFd: Bool) {
        lock.lock()
        stopped = true
        let proc = process
        process = nil
        let port = localPort
        localPort = nil
        let fd = socketFd
        var shouldClose = false
        if fd >= 0 {
            socketFd = -1
            socketFdRefs = max(0, socketFdRefs - 1)
            shouldClose = (socketFdRefs == 0)
        }
        lock.unlock()
        return (proc, port, fd, shouldClose)
    }

    func closeOwnedFd(_ fd: Int32, closeNow: Bool) {
        Darwin.shutdown(fd, SHUT_RDWR)
        if closeNow {
            writeQueue.async {
                Darwin.close(fd)
            }
        }
    }
}

/// Manages per-device `amirror-clipboard-agent.jar` deployment over `adb forward` and enforces
/// bidirectional privacy checks, origin tagging, and transient Unicode IME echo suppression.
@MainActor
public final class ClipboardAgentBridge {
    public static let originPasteboardType = NSPasteboard.PasteboardType("app.amirror.clipboard.origin")
    public nonisolated static let remoteJarPath = "/data/local/tmp/amirror-clipboard-agent.jar"
    public static let defaultSuppressionSeconds: TimeInterval = 2.5

    public var onCheckMacPrivacy: (() -> Bool)?
    public var shouldAcceptIncoming: ((_ isImage: Bool) -> Bool)?
    public var isScreenLocked: () -> Bool = { AppState.isMacScreenLocked() }

    private let isTestEnvironment: Bool
    private var sessions: [String: BridgeSessionState] = [:]
    private var suppressionExpiry: [String: Date] = [:]
    private var pollTask: Task<Void, Never>?
    private var lastObservedChangeCount: Int = NSPasteboard.general.changeCount

    public init(isTestEnvironment: Bool? = nil) {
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

    public static func makeSocketName() -> String {
        var bytes = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let suffix = bytes.map { String(format: "%02x", $0) }.joined()
        return "amirror_clip_\(suffix)"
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
        guard ClipboardWireCodec.isValidPng(data) else { return false }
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
        stop(serial: serial)

        let generation = UUID()
        let socketName = Self.makeSocketName()
        let session = BridgeSessionState(
            serial: serial,
            adbPath: adbPath,
            socketName: socketName,
            allowImages: allowImages,
            generation: generation
        )
        sessions[serial] = session
        onStateChange(.starting)

        let startupTask = Task.detached(priority: .utility) { [weak self] in
            let result = Self.bootstrapSession(session: session, jarPath: jarPath)
            await MainActor.run { [weak self] in
                guard let self, self.sessions[serial]?.generation == generation else {
                    if case let .success(fd) = result {
                        // Session owns fd once setSocketFd succeeded; clear idempotently to prevent double-close.
                        session.clearSocketFdIfMatching(fd)
                    }
                    return
                }
                switch result {
                case let .success(fd):
                    guard !session.isStopped(), session.acquireReadLoopFd(fd) else {
                        session.clearSocketFdIfMatching(fd)
                        return
                    }
                    Self.setReceiveTimeout(fd: fd, seconds: 0)
                    session.verifiedActive = true
                    self.startPasteboardPollerIfNeeded()
                    onStateChange(.active)
                    self.startReadLoop(
                        session: session,
                        fd: fd,
                        onStateChange: onStateChange,
                        onReceiveText: onReceiveText,
                        onReceivePng: onReceivePng
                    )
                case let .failure(reason):
                    self.cleanupSession(session)
                    self.sessions.removeValue(forKey: serial)
                    self.stopPasteboardPollerIfIdle()
                    onStateChange(.unavailable(reason))
                }
            }
        }
        session.startupTask = startupTask
    }

    public func stop(serial: String) {
        guard let session = sessions.removeValue(forKey: serial) else { return }
        cleanupSession(session)
        stopPasteboardPollerIfIdle()
    }

    public func stopAll() {
        let all = Array(sessions.values)
        sessions.removeAll()
        for session in all {
            cleanupSession(session)
        }
        stopPasteboardPollerIfIdle()
    }

    private func cleanupSession(_ session: BridgeSessionState) {
        session.startupTask?.cancel()
        session.startupTask = nil
        session.verifiedActive = false
        let extracted = session.markStoppedAndExtract()
        if extracted.fd >= 0 {
            session.closeOwnedFd(extracted.fd, closeNow: extracted.shouldCloseFd)
        }
        if let proc = extracted.process, proc.isRunning {
            proc.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(400)) {
                if proc.isRunning {
                    kill(proc.processIdentifier, SIGKILL)
                }
            }
        }
        if let port = extracted.port {
            let adbPath = session.adbPath
            let serial = session.serial
            DispatchQueue.global(qos: .utility).async {
                _ = Self.runAdbCommand(
                    adbPath: adbPath,
                    args: ["-s", serial, "forward", "--remove", "tcp:\(port)"],
                    timeout: 5
                )
            }
        }
    }

    private func startReadLoop(
        session: BridgeSessionState,
        fd: Int32,
        onStateChange: @escaping @MainActor (ClipboardAgentStatus) -> Void,
        onReceiveText: (@MainActor (String) -> Void)?,
        onReceivePng: (@MainActor (Data) -> Void)?
    ) {
        let serial = session.serial
        let generation = session.generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var disconnectReason: String?
            while !session.isStopped() {
                do {
                    let frame = try ClipboardWireCodec.readFrame(fromFd: fd)
                    switch frame.type {
                    case ClipboardWireCodec.typeAck, ClipboardWireCodec.typePing:
                        continue
                    case ClipboardWireCodec.typeText:
                        let payload = frame.payload
                        Task { @MainActor [weak self] in
                            guard let self, self.sessions[serial]?.generation == generation else { return }
                            _ = self.evaluateIncomingText(payload, onAccept: onReceiveText)
                        }
                    case ClipboardWireCodec.typeImagePng:
                        guard session.allowImages else { continue }
                        let payload = frame.payload
                        Task { @MainActor [weak self] in
                            guard let self, self.sessions[serial]?.generation == generation else { return }
                            _ = self.evaluateIncomingPng(payload, onAccept: onReceivePng)
                        }
                    default:
                        continue
                    }
                } catch {
                    if !session.isStopped() {
                        disconnectReason = error.localizedDescription
                    }
                    break
                }
            }
            session.clearSocketFdIfMatching(fd)
            session.releaseReadLoopFd(fd)
            guard let reason = disconnectReason else { return }
            Task { @MainActor [weak self] in
                guard let self, self.sessions[serial]?.generation == generation else { return }
                self.cleanupSession(session)
                self.sessions.removeValue(forKey: serial)
                self.stopPasteboardPollerIfIdle()
                onStateChange(.unavailable("ClipboardAgent disconnected: \(reason)"))
            }
        }
    }

    private func startPasteboardPollerIfNeeded() {
        guard pollTask == nil else { return }
        lastObservedChangeCount = NSPasteboard.general.changeCount
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard let self else { break }
                self.pollMacPasteboardOnce()
            }
        }
    }

    private func stopPasteboardPollerIfIdle() {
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
        guard !activeSessions.isEmpty else { return }

        if let types = pb.types, types.contains(Self.originPasteboardType) {
            return
        }
        guard !isScreenLocked() else { return }
        guard onCheckMacPrivacy?() ?? false else { return }
        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        guard pb.changeCount == current else { return }

        let utf8 = Data(text.utf8)
        guard utf8.count <= ClipboardWireCodec.maxTextBytes else { return }
        guard let frame = try? ClipboardWireCodec.encode(type: ClipboardWireCodec.typeText, payload: utf8) else {
            return
        }
        suppressIncomingData(utf8, duration: Self.defaultSuppressionSeconds)
        for session in activeSessions {
            session.enqueueWrite(frame)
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

    // MARK: - ADB & Socket Transport

    private enum BootstrapResult: Sendable {
        case success(Int32)
        case failure(String)
    }

    private nonisolated static func bootstrapSession(
        session: BridgeSessionState,
        jarPath: String
    ) -> BootstrapResult {
        guard !session.isStopped() else { return .failure("Cancelled") }

        let push = runAdbCommand(
            adbPath: session.adbPath,
            args: ["-s", session.serial, "push", jarPath, remoteJarPath],
            timeout: 15
        )
        guard push.status == 0 else {
            let msg = push.stderr.isEmpty ? "adb push failed (\(push.status))" : push.stderr
            return .failure(msg)
        }
        guard !session.isStopped() else { return .failure("Cancelled") }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: session.adbPath)
        var shellArgs = [
            "-s", session.serial, "shell",
            "CLASSPATH=\(remoteJarPath)",
            "app_process", "/",
            "app.amirror.clipboard.ClipboardAgent",
            session.socketName,
        ]
        if session.allowImages {
            shellArgs.append("images")
        }
        proc.arguments = shellArgs
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty {
                session.appendStderr(chunk)
            }
        }
        proc.standardError = stderrPipe
        proc.terminationHandler = { _ in
            stderrPipe.fileHandleForReading.readabilityHandler = nil
        }

        do {
            try proc.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            return .failure("Failed to launch ClipboardAgent: \(error.localizedDescription)")
        }
        session.setProcess(proc)

        guard !session.isStopped() else { return .failure("Cancelled") }

        let fwd = runAdbCommand(
            adbPath: session.adbPath,
            args: ["-s", session.serial, "forward", "tcp:0", "localabstract:\(session.socketName)"],
            timeout: 10
        )
        guard fwd.status == 0,
              let portText = fwd.stdout.split(whereSeparator: \.isNewline).first,
              let port = UInt16(portText.trimmingCharacters(in: .whitespaces)),
              port > 0 else {
            let msg = fwd.stderr.isEmpty ? "adb forward failed" : fwd.stderr
            return .failure(msg)
        }
        guard session.setLocalPort(port) else {
            _ = runAdbCommand(
                adbPath: session.adbPath,
                args: ["-s", session.serial, "forward", "--remove", "tcp:\(port)"],
                timeout: 5
            )
            return .failure("Cancelled")
        }

        let pingFrame: Data
        do {
            pingFrame = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typePing)
        } catch {
            return .failure(error.localizedDescription)
        }

        let connectDeadline = Date().addingTimeInterval(2.5)
        var lastError = "ClipboardAgent did not respond to TYPE_PING"
        while Date() < connectDeadline && !session.isStopped() {
            if session.hasProcessExited() {
                let err = session.stderrSummary()
                return .failure(err.isEmpty ? "ClipboardAgent exited before handshake" : err)
            }
            if let fd = connectLoopbackTCP(port: port) {
                if !session.setSocketFd(fd) {
                    return .failure("Cancelled")
                }
                setReceiveTimeout(fd: fd, seconds: 2.0)
                if writeAll(fd: fd, data: pingFrame) {
                    let pingDeadline = Date().addingTimeInterval(2.0)
                    while Date() < pingDeadline && !session.isStopped() {
                        do {
                            let reply = try ClipboardWireCodec.readFrame(fromFd: fd)
                            if reply.type == ClipboardWireCodec.typePing {
                                return .success(fd)
                            }
                        } catch {
                            lastError = error.localizedDescription
                            break
                        }
                    }
                }
                session.clearSocketFdIfMatching(fd)
            }
            Thread.sleep(forTimeInterval: 0.08)
        }

        let stderr = session.stderrSummary()
        return .failure(stderr.isEmpty ? lastError : stderr)
    }

    private nonisolated static func connectLoopbackTCP(port: UInt16) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private nonisolated static func setReceiveTimeout(fd: Int32, seconds: TimeInterval) {
        let sec = Int(seconds)
        let usec = Int32((seconds - Double(sec)) * 1_000_000)
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    nonisolated static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private struct AdbCommandOutput {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    private final class BoundedDataBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private var data = Data()

        init(limit: Int) {
            self.limit = limit
        }

        func append(_ chunk: Data) {
            guard !chunk.isEmpty else { return }
            lock.lock()
            if data.count < limit {
                data.append(chunk.prefix(limit - data.count))
            }
            lock.unlock()
        }

        func string() -> String {
            lock.lock()
            let copy = data
            lock.unlock()
            return String(decoding: copy, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private nonisolated static func runAdbCommand(
        adbPath: String,
        args: [String],
        timeout: TimeInterval
    ) -> AdbCommandOutput {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: adbPath)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let outBuf = BoundedDataBuffer(limit: 32_768)
        let errBuf = BoundedDataBuffer(limit: 32_768)
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            outBuf.append(chunk)
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            errBuf.append(chunk)
        }

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }
        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return AdbCommandOutput(status: -1, stdout: "", stderr: error.localizedDescription)
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = sem.wait(timeout: .now() + 1.0)
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return AdbCommandOutput(status: -2, stdout: "", stderr: "adb command timed out")
        }
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        outBuf.append(Self.drainNonBlocking(handle: outPipe.fileHandleForReading, maxBytes: 32_768))
        errBuf.append(Self.drainNonBlocking(handle: errPipe.fileHandleForReading, maxBytes: 32_768))
        return AdbCommandOutput(status: proc.terminationStatus, stdout: outBuf.string(), stderr: errBuf.string())
    }

    private nonisolated static func drainNonBlocking(handle: FileHandle, maxBytes: Int) -> Data {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
        var collected = Data()
        var buf = [UInt8](repeating: 0, count: 4_096)
        while collected.count < maxBytes {
            let n = Darwin.read(fd, &buf, min(buf.count, maxBytes - collected.count))
            if n > 0 {
                collected.append(contentsOf: buf.prefix(n))
            } else {
                break
            }
        }
        return collected
    }
}

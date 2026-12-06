import CoreGraphics
import Darwin
import Foundation

/// The scrcpy child receives one end of a private, full-duplex socket as stdin.
@MainActor
final class HostedADBTransport {
    private let socket: HostedADBSocket
    private var child: FileHandle?
    private var consumer: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?

    init() throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw HostedADBBridgeError.socket }
        let local = HostedADBSocket(pair[0])
        let remote = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
        var one: Int32 = 1
        guard fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw HostedADBBridgeError.socket
        }

        // Give large frame writes more room without making success depend on the kernel's buffer limit.
        var buffer: Int32 = 256 * 1024
        _ = setsockopt(pair[1], SOL_SOCKET, SO_SNDBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(pair[0], SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size))
        self.socket = local
        self.child = remote
    }

    func attach(to process: Process) { process.standardInput = child }

    /// Call after Process.run() so only the child holds the writer end of the frame stream.
    func start(onFrame: @escaping (CGImage) -> Void, onFailure: @escaping (Error) -> Void) {
        guard let child else { return }
        try? child.close()
        self.child = nil
        let (frames, output) = AsyncThrowingStream<CGImage, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        socket.readFrames(output)
        consumer = Task { [weak self] in
            do {
                for try await frame in frames {
                    guard let self, !Task.isCancelled else { return }
                    self.watchdog?.cancel()
                    self.watchdog = nil
                    onFrame(frame)
                }
                self?.watchdog?.cancel()
                self?.watchdog = nil
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.stop()
                onFailure(error)
            }
        }
        watchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self else { return }
            self.stop()
            onFailure(HostedADBBridgeError.screenTimeout)
        }
    }

    func send(_ input: Data) -> Bool { socket.enqueue(input) }

    func finishInput() {
        consumer?.cancel()
        watchdog?.cancel()
        socket.finishInput()
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        consumer?.cancel()
        consumer = nil
        socket.stop()
        try? child?.close()
        child = nil
    }

    deinit {
        watchdog?.cancel()
        consumer?.cancel()
        socket.stop()
    }
}

private enum HostedADBBridgeError: LocalizedError {
    case socket, video, input, screenTimeout

    var errorDescription: String? {
        switch self {
        case .socket: "amirror couldn’t open the local connection to scrcpy."
        case .video: "amirror couldn’t read the screen from scrcpy."
        case .input: "scrcpy stopped accepting input from the mirror window."
        case .screenTimeout: "scrcpy started but didn’t send an Android screen."
        }
    }
}

/// A worker thread owns each direction. Shutdown wakes both workers, and only
/// deinit closes the descriptor so an outstanding syscall can never use a recycled FD.
private final class HostedADBSocket: @unchecked Sendable {
    private let descriptor: Int32
    private let reader = DispatchQueue(label: "amirror.adb.video", qos: .userInitiated)
    private let writer = DispatchQueue(label: "amirror.adb.input", qos: .userInteractive)
    private let lock = NSLock()
    private var pendingInputs = 0
    private var stopped = false
    private var finishingInput = false
    private var inputFailed = false

    init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit { Darwin.close(descriptor) }

    func stop() {
        lock.withLock { shutdown() }
    }

    func finishInput() {
        lock.withLock {
            guard !stopped, !finishingInput else { return }
            finishingInput = true
            // Drain key and button releases before signaling EOF. The reader
            // continues consuming frames until scrcpy finishes its teardown.
            writer.async { [self] in
                lock.withLock {
                    if !stopped { _ = Darwin.shutdown(descriptor, SHUT_WR) }
                }
            }
        }
    }

    private func shutdown() {
        guard !stopped else { return }
        stopped = true
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
    }

    func enqueue(_ input: Data) -> Bool {
        guard !input.isEmpty else { return false }
        return lock.withLock {
            guard !stopped, !finishingInput else { return false }
            // Do not lose individual key or button releases. Reset the bridge if
            // its peer falls so far behind that ordered input cannot be delivered.
            guard pendingInputs < 128 else {
                inputFailed = true
                shutdown()
                return false
            }
            pendingInputs += 1
            writer.async { [self] in
                let sent = input.withUnsafeBytes(write)
                lock.withLock {
                    pendingInputs -= 1
                    if !sent && !stopped {
                        inputFailed = true
                        shutdown()
                    }
                }
            }
            return true
        }
    }

    private func write(_ buffer: UnsafeRawBufferPointer) -> Bool {
        guard let address = buffer.baseAddress else { return false }
        var offset = 0
        while offset < buffer.count {
            let count = Darwin.send(descriptor, address.advanced(by: offset), buffer.count - offset, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            offset += count
        }
        return true
    }

    func readFrames(_ output: AsyncThrowingStream<CGImage, Error>.Continuation) {
        reader.async { [self] in
            do {
                while let frame = try readFrame() { output.yield(frame) }
                // EOF at a frame boundary is ordinarily followed by the Process
                // exit callback, which classifies disconnect and recovery.
                if lock.withLock({ inputFailed }) { throw HostedADBBridgeError.input }
                output.finish()
            } catch {
                let error = lock.withLock {
                    inputFailed ? HostedADBBridgeError.input : error
                }
                output.finish(throwing: error)
            }
        }
    }

    private func readFrame() throws -> CGImage? {
        var header = [UInt32](repeating: 0, count: 4)
        let present = try header.withUnsafeMutableBytes { try read($0, allowingEOF: true) }
        guard present else { return nil }

        let width = Int(UInt32(littleEndian: header[0]))
        let height = Int(UInt32(littleEndian: header[1]))
        let byteCount = Int(UInt32(littleEndian: header[2]))
        // Match the frame limits of the packaged C sender.
        guard (1...8192).contains(width), (1...8192).contains(height),
              byteCount <= 128 * 1024 * 1024, byteCount == width * height * 4, header[3] == 0,
              let pixels = malloc(byteCount) else { throw HostedADBBridgeError.video }

        do {
            try read(UnsafeMutableRawBufferPointer(start: pixels, count: byteCount))
        } catch {
            free(pixels)
            throw error
        }

        // Hand ownership of the received bytes to Core Graphics without a copy.
        guard let provider = CGDataProvider(dataInfo: nil, data: pixels, size: byteCount,
                                            releaseData: { _, bytes, _ in free(UnsafeMutableRawPointer(mutating: bytes)) }) else {
            free(pixels)
            throw HostedADBBridgeError.video
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo,
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw HostedADBBridgeError.video
        }
        return image
    }

    @discardableResult
    private func read(_ buffer: UnsafeMutableRawBufferPointer, allowingEOF: Bool = false) throws -> Bool {
        guard let address = buffer.baseAddress else { throw HostedADBBridgeError.video }
        var offset = 0
        while offset < buffer.count {
            let count = Darwin.recv(descriptor, address.advanced(by: offset), buffer.count - offset, 0)
            if count < 0, errno == EINTR { continue }
            if count == 0, offset == 0, allowingEOF { return false }
            guard count > 0 else { throw HostedADBBridgeError.video }
            offset += count
        }
        return true
    }
}

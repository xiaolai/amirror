import CoreImage
import Darwin
import Foundation
import VideoToolbox

/// Proof-only adapter for the pinned scrcpy 5.0.1 server. Production mirrors still
/// use the bundled client, which handles audio, recording, and advanced input.
@MainActor
final class SharedViewerADBProbe {
    private let adb: String
    private let serial: String
    private let server: String
    private var run: ProbeRun?
    private var consumer: Task<Void, Never>?
    private var worker: Task<Void, Never>?

    init(adb: String, serial: String, server: String) {
        self.adb = adb
        self.serial = serial
        self.server = server
    }

    deinit {
        consumer?.cancel()
        run?.cancel()
    }

    func start(frame: @escaping @MainActor (CGImage) -> Void, failed: @escaping @MainActor (String) -> Void) {
        stop()
        let run = ProbeRun(adb: adb, serial: serial, server: server)
        self.run = run
        let (frames, output) = AsyncThrowingStream<CGImage, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        output.onTermination = { _ in run.cancel() }
        consumer = Task {
            do {
                for try await image in frames {
                    guard !Task.isCancelled else { return }
                    frame(image)
                }
            } catch {
                guard !Task.isCancelled else { return }
                failed(error.localizedDescription)
            }
        }
        let previous = worker
        worker = Task.detached(priority: .userInitiated) {
            // Release the preceding ADB session before opening the next one.
            await previous?.value
            run.receiveFrames(output)
        }
    }

    func send(_ gesture: CastGesture, from start: CastPoint = .zero, to end: CastPoint = .zero) {
        run?.send(gesture, from: start, to: end)
    }

    func stop() {
        consumer?.cancel()
        consumer = nil
        run?.cancel()
        run = nil
    }

    func shutdown() async {
        stop()
        await worker?.value
    }
}

private struct ProbeADBError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private final class ProbeRun: @unchecked Sendable {
    private let adb: String
    private let serial: String
    private let server: String
    private let lock = NSLock()
    private let inputQueue = DispatchQueue(label: "amirror.shared-viewer-probe.control")
    // Socket ownership stays with the receiving thread. Cancel shuts down, and
    // the receiving thread closes under the same lock before descriptors can be reused.
    private var cancelled = false
    private var sockets: Set<Int32> = []
    private var control: Int32?
    private var size: (width: UInt16, height: UInt16)?

    init(adb: String, serial: String, server: String) {
        self.adb = adb
        self.serial = serial
        self.server = server
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            for socket in sockets { _ = Darwin.shutdown(socket, SHUT_RDWR) }
        }
    }

    func receiveFrames(_ output: AsyncThrowingStream<CGImage, Error>.Continuation) {
        do {
            try capture(output)
            output.finish()
        } catch {
            if lock.withLock({ cancelled }) { output.finish() }
            else { output.finish(throwing: error) }
        }
    }

    private func capture(_ output: AsyncThrowingStream<CGImage, Error>.Continuation) throws {
        try checkRunning()
        let scid = String(format: "%08x", UInt32.random(in: 1...0x7fff_ffff))
        let remoteJar = "/data/local/tmp/amirror-shared-viewer-\(scid).jar"
        defer { _ = try? command(["shell", "rm", "-f", remoteJar]) }
        _ = try command(["push", server, remoteJar])
        try checkRunning()
        let portText = try command(["forward", "tcp:0", "localabstract:scrcpy_\(scid)"])
        guard let port = UInt16(portText), port != 0 else {
            throw ProbeADBError("ADB did not assign a forwarded port.")
        }
        defer { _ = try? command(["forward", "--remove", "tcp:\(port)"]) }
        try checkRunning()

        let child = process(["shell", "CLASSPATH=\(remoteJar)", "app_process", "/",
                             "com.genymobile.scrcpy.Server", "5.0.1", "scid=\(scid)",
                             "tunnel_forward=true", "audio=false", "video_codec=h264",
                             "send_device_meta=false", "clipboard_autosync=false", "cleanup=false",
                             "max_size=1280", "max_fps=30", "log_level=warn"])
        child.standardOutput = FileHandle.standardError
        try child.run()
        defer { if child.isRunning { child.terminate() } }

        let video = try openVideo(port)
        defer { closeSocket(video) }
        let control = try openSocket(port)
        defer { closeSocket(control) }
        lock.withLock { self.control = control }

        let codec = try read(video, 4)
        guard codec == Data("h264".utf8) else { throw ProbeADBError("The server did not start an H.264 stream.") }
        let decoder = ProbeH264Decoder()
        while !lock.withLock({ cancelled }) {
            let header = try read(video, 12)
            if header[0] & 0x80 != 0 {
                let width = header.integer(at: 4, as: UInt32.self)
                let height = header.integer(at: 8, as: UInt32.self)
                guard let w = UInt16(exactly: width), let h = UInt16(exactly: height), w > 0, h > 0 else {
                    throw ProbeADBError("The server sent invalid video dimensions.")
                }
                lock.withLock { size = (w, h) }
                continue
            }
            let length = Int(header.integer(at: 8, as: UInt32.self))
            guard (1...(8 * 1024 * 1024)).contains(length) else {
                throw ProbeADBError("The server sent an invalid video packet size.")
            }
            let payload = try read(video, length)
            if header[0] & 0x40 != 0 {
                try decoder.configure(payload)
            } else {
                try decoder.decode(payload, output: output)
            }
        }
    }

    private func checkRunning() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }

    private func process(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["-s", serial] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.standardError
        return process
    }

    private func command(_ arguments: [String]) throws -> String {
        let command = process(arguments)
        let stdout = Pipe()
        command.standardOutput = stdout
        try command.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        guard command.terminationStatus == 0 else {
            throw ProbeADBError("ADB \(arguments[0]) failed (exit \(command.terminationStatus)).")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func openVideo(_ port: UInt16) throws -> Int32 {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline, !lock.withLock({ cancelled }) {
            if let socket = try? openSocket(port) {
                // ADB may accept TCP before the device-side localabstract listener is ready.
                var ready = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
                if poll(&ready, 1, 250) > 0, (try? read(socket, 1)) == Data([0]) { return socket }
                closeSocket(socket)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw ProbeADBError("The scrcpy server did not accept the forwarded video socket.")
    }

    private func openSocket(_ port: UInt16) throws -> Int32 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard socket >= 0 else { throw POSIXError(.ENOTSOCK) }
        guard lock.withLock({
            guard !cancelled else { return false }
            sockets.insert(socket)
            return true
        }) else {
            Darwin.close(socket)
            throw CancellationError()
        }
        var one: Int32 = 1
        _ = setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(socket, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        _ = setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                                  sin_port: port.bigEndian, sin_addr: in_addr(s_addr: INADDR_LOOPBACK.bigEndian),
                                  sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            closeSocket(socket)
            throw ProbeADBError("Couldn’t open the forwarded ADB socket.")
        }
        return socket
    }

    private func closeSocket(_ socket: Int32) {
        lock.withLock {
            if control == socket { control = nil }
            sockets.remove(socket)
            _ = Darwin.shutdown(socket, SHUT_RDWR)
            Darwin.close(socket)
        }
    }

    private func read(_ socket: Int32, _ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < count {
                let received = Darwin.recv(socket, base.advanced(by: offset), count - offset, 0)
                if received < 0, errno == EINTR { continue }
                guard received > 0 else { throw ProbeADBError("The ADB video connection closed.") }
                offset += received
            }
        }
        return data
    }

    func send(_ gesture: CastGesture, from start: CastPoint, to end: CastPoint) {
        inputQueue.async { [self] in
            let target: (Int32, UInt16, UInt16)? = lock.withLock {
                guard !cancelled, let control, let size else { return nil }
                let duplicate = dup(control)
                return duplicate >= 0 ? (duplicate, size.width, size.height) : nil
            }
            guard let (socket, width, height) = target else { return }
            defer { Darwin.close(socket) }
            switch gesture {
            case .back, .home, .overview:
                let key: UInt32
                switch gesture {
                case .back: key = 4
                case .home: key = 3
                default: key = 187
                }
                for action: UInt8 in [0, 1] {
                    var packet = Data([0, action]) // Inject keycode.
                    packet.appendInteger(key)
                    packet.appendInteger(UInt64(0)) // Repeat and meta state.
                    guard write(socket, packet) else { return }
                }
            case .tap, .drag:
                func touch(_ action: UInt8, _ point: CastPoint) -> Bool {
                    func coordinate(_ value: UInt32, extent: UInt16) -> UInt32 {
                        UInt32(extent - 1) * min(UInt32(CastPoint.scale), value) / UInt32(CastPoint.scale)
                    }
                    var packet = Data([2, action]) // Inject touch event.
                    packet.appendInteger(UInt64.max - 1) // scrcpy's virtual finger (no mouse buttons).
                    packet.appendInteger(coordinate(point.x, extent: width))
                    packet.appendInteger(coordinate(point.y, extent: height))
                    packet.appendInteger(width)
                    packet.appendInteger(height)
                    packet.appendInteger(action == 1 ? UInt16(0) : UInt16.max)
                    packet.appendInteger(UInt64(0)) // Action button and buttons.
                    return write(socket, packet)
                }
                guard touch(0, start) else { return }
                if gesture == .drag {
                    // Pace intermediate positions so Android recognizes a swipe.
                    for step in 1...8 {
                        let x = (Int(start.x) * (8 - step) + Int(end.x) * step) / 8
                        let y = (Int(start.y) * (8 - step) + Int(end.y) * step) / 8
                        Thread.sleep(forTimeInterval: 0.016)
                        guard touch(2, CastPoint(x: UInt32(x), y: UInt32(y))) else { return }
                    }
                }
                _ = touch(1, gesture == .tap ? start : end)
            }
        }
    }

    private func write(_ socket: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let sent = Darwin.send(socket, base.advanced(by: offset), bytes.count - offset, 0)
                if sent < 0, errno == EINTR { continue }
                guard sent > 0 else {
                    _ = Darwin.shutdown(socket, SHUT_RDWR)
                    return false
                }
                offset += sent
            }
            return true
        }
    }
}

private final class ProbeH264Decoder {
    private let context = CIContext()
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    func configure(_ data: Data) throws {
        let units = Self.nalUnits(data)
        guard let sps = units.first(where: { $0.first.map { $0 & 31 == 7 } ?? false }),
              let pps = units.first(where: { $0.first.map { $0 & 31 == 8 } ?? false }) else {
            throw ProbeADBError("The server’s H.264 configuration did not contain SPS and PPS.")
        }
        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBufferPointer { sps in
            pps.withUnsafeBufferPointer { pps in
                // The units were selected using their first byte, so neither is empty.
                let pointers = [sps.baseAddress!, pps.baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else { throw ProbeADBError("Invalid H.264 format (\(status)).") }
        if let session { VTDecompressionSessionInvalidate(session) }
        self.session = nil
        let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] as CFDictionary
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &session)
        guard sessionStatus == noErr else { throw ProbeADBError("Couldn’t create H.264 decoder (\(sessionStatus)).") }
        self.format = format
    }

    func decode(_ data: Data, output: AsyncThrowingStream<CGImage, Error>.Continuation) throws {
        guard let format, let session else { throw ProbeADBError("An H.264 frame arrived before configuration.") }
        var sampleData = Data()
        for unit in Self.nalUnits(data) {
            sampleData.appendInteger(UInt32(unit.count))
            sampleData.append(contentsOf: unit)
        }
        guard !sampleData.isEmpty else { throw ProbeADBError("The server sent an invalid Annex B frame.") }
        var block: CMBlockBuffer?
        let count = sampleData.count
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard blockStatus == noErr, let block else { throw ProbeADBError("Couldn’t allocate an H.264 sample.") }
        let copyStatus = sampleData.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: count)
        }
        guard copyStatus == noErr else { throw ProbeADBError("Couldn’t copy an H.264 sample.") }
        var sample: CMSampleBuffer?
        var sampleSize = count
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize,
            sampleBufferOut: &sample)
        guard sampleStatus == noErr, let sample else { throw ProbeADBError("Couldn’t create an H.264 sample (\(sampleStatus)).") }
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [context] status, _, pixels, _, _ in
                guard status == noErr, let pixels else {
                    output.finish(throwing: ProbeADBError("H.264 decoding failed (\(status))."))
                    return
                }
                let image = CIImage(cvPixelBuffer: pixels)
                if let rendered = context.createCGImage(image, from: image.extent) { output.yield(rendered) }
            }
        guard decodeStatus == noErr else { throw ProbeADBError("Couldn’t decode an H.264 frame (\(decodeStatus)).") }
    }

    private static func nalUnits(_ data: Data) -> [ArraySlice<UInt8>] {
        let bytes = Array(data)
        var units: [ArraySlice<UInt8>] = []
        var offset = 0
        var start: Int?
        while offset + 2 < bytes.count {
            guard bytes[offset] == 0, bytes[offset + 1] == 0 else {
                offset += 1
                continue
            }
            let markerLength: Int
            if bytes[offset + 2] == 1 { markerLength = 3 }
            else if offset + 3 < bytes.count, bytes[offset + 2] == 0, bytes[offset + 3] == 1 { markerLength = 4 }
            else {
                offset += 1
                continue
            }
            if let start, offset > start { units.append(bytes[start..<offset]) }
            offset += markerLength
            start = offset
        }
        if let start, start < bytes.count { units.append(bytes[start...]) }
        return units
    }
}

private extension Data {
    mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func integer<T: FixedWidthInteger>(at offset: Int, as: T.Type) -> T {
        self[offset..<(offset + MemoryLayout<T>.size)].reduce(0) { ($0 << 8) | T($1) }
    }
}

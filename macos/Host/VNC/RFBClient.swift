import CommonCrypto
import Foundation
import Network

struct RFBFrame: Sendable {
    let width: Int
    let height: Int
    let pixels: Data
}

enum RFBDisplayUpdate: Sendable {
    case frame(RFBFrame)
    case resized(generation: Int)
}

enum RFBError: LocalizedError {
    case unsupportedVersion, authenticationRequired, authenticationFailed, invalidPassword
    case invalidEndpoint, invalidFrame, unsupportedMessage, disconnected, timedOut, inputBacklog
    case connectionRefused, serverRefused

    var errorDescription: String? {
        switch self {
        case .unsupportedVersion: "This server does not support RFB 3.8."
        case .authenticationRequired: "Enable VNC password authentication in droidVNC-NG."
        case .authenticationFailed: "The VNC server rejected the password."
        case .invalidPassword: "Enter the server’s VNC password using 1–8 ASCII characters."
        case .invalidEndpoint: "Enter the server address and a port from 1 to 65535."
        case .invalidFrame: "The VNC server sent an invalid framebuffer."
        case .unsupportedMessage: "The VNC server sent an unsupported message."
        case .disconnected: "The VNC server disconnected."
        case .timedOut: "The server did not respond. Check the address and that screen sharing is running."
        case .inputBacklog: "The connection could not keep up with input. Reconnect to continue."
        case .connectionRefused: "The server refused the connection. Check the port and that droidVNC-NG is running."
        case .serverRefused: "The VNC server refused to start a session. Check droidVNC-NG on the phone."
        }
    }
}

actor RFBClient {
    private static let version = Data("RFB 003.008\n".utf8)
    private static let maximumPixels = 16_777_216
    // Allow overlapping dirty rectangles while bounding the total raw pixel data in one update.
    private static let maximumUpdateBytes = maximumPixels * 4 * 2
    private static let maximumMetadataBytes = 1_048_576
    private let host: String
    private let port: UInt16
    private var connection: NWConnection?
    private var connectionFailure: (any Error)?
    private var width = 0
    private var height = 0
    private var pixels = Data()
    private var needsFullFrame = true
    private var generation = 0
    private var pressedLocation: (x: Int, y: Int)?

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    func connect(password: String) async throws {
        guard Self.validPassword(password) else { throw RFBError.invalidPassword }
        guard connection == nil, !host.isEmpty, let endpointPort = NWEndpoint.Port(rawValue: port),
              port != 0 else { throw RFBError.invalidEndpoint }

        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 10
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpointPort,
                                      using: NWParameters(tls: nil, tcp: tcp))
        connectionFailure = nil
        self.connection = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            let failure: any Error
            switch state {
            case .waiting(.posix(.ECONNREFUSED)), .failed(.posix(.ECONNREFUSED)):
                failure = RFBError.connectionRefused
            case .failed(let error):
                failure = error
            default:
                return
            }
            guard let connection else { return }
            Task { await self?.failConnection(connection, error: failure) }
        }
        connection.start(queue: DispatchQueue(label: "amirror.rfb"))
        do {
            guard try await read(12) == Self.version else { throw RFBError.unsupportedVersion }
            try await send(Self.version)
            let count = Int(try await read(1)[0])
            guard count > 0 else { throw RFBError.serverRefused }
            guard try await read(count).contains(2) else { throw RFBError.authenticationRequired }
            try await send(Data([2]))
            let challenge = try await read(16)
            try await send(Self.challengeResponse(challenge, password: password))
            guard try await read(4).integer(at: 0, byteCount: 4) == 0 else {
                throw RFBError.authenticationFailed
            }
            try await send(Data([1])) // ClientInit, shared session.
            let info = try await read(24)
            try resize(width: info.integer(at: 0, byteCount: 2), height: info.integer(at: 2, byteCount: 2))
            try await skipMetadata(info.integer(at: 20, byteCount: 4))
            // 32-bit little-endian BGRX, 24-bit true color.
            try await send(Data([0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]))
            var encodings = Data([2, 0, 0, 2])
            encodings.appendInteger(0, byteCount: 4) // Raw.
            encodings.appendInteger(UInt32(bitPattern: -223), byteCount: 4) // DesktopSize.
            try await send(encodings)
        } catch {
            let failure = connectionFailure ?? error
            close()
            if case NWError.posix(.ECONNREFUSED) = failure { throw RFBError.connectionRefused }
            throw failure
        }
    }

    nonisolated static func validPassword(_ password: String) -> Bool {
        (1...8).contains(password.utf8.count) && password.utf8.allSatisfy { (32...126).contains($0) }
    }

    func close() {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        pixels = Data()
    }

    private func failConnection(_ connection: NWConnection, error: any Error) {
        guard self.connection === connection else { return }
        connectionFailure = error
        connection.cancel()
    }

    func nextUpdate() async throws -> RFBDisplayUpdate {
        while true {
            var request = Data([3, needsFullFrame ? 0 : 1, 0, 0, 0, 0])
            request.appendInteger(UInt32(width), byteCount: 2)
            request.appendInteger(UInt32(height), byteCount: 2)
            try await send(request)
            while true {
                let message = try await read(1)[0]
                switch message {
                case 0:
                    if let update = try await readUpdate() { return update }
                    // Some servers answer a request with no pixels. Wait before polling them again.
                    try await Task.sleep(for: .milliseconds(100))
                case 2:
                    continue // Bell.
                case 3:
                    let header = try await read(7)
                    try await skipMetadata(header.integer(at: 3, byteCount: 4))
                    continue // Discard server clipboard.
                default:
                    throw RFBError.unsupportedMessage
                }
                break
            }
        }
    }

    func pointer(mask: UInt8, x: Int, y: Int, generation: Int) async throws {
        guard generation == self.generation, !needsFullFrame else { return }
        pressedLocation = mask == 0 ? nil : (x, y)
        try await sendPointer(mask: mask, x: x, y: y)
    }

    func releasePointer(generation: Int) async throws {
        guard generation == self.generation, let pressedLocation else { return }
        self.pressedLocation = nil
        try await sendPointer(mask: 0, x: pressedLocation.x, y: pressedLocation.y)
    }

    private func sendPointer(mask: UInt8, x: Int, y: Int) async throws {
        var message = Data([5, mask])
        message.appendInteger(UInt32(min(max(0, x), width - 1)), byteCount: 2)
        message.appendInteger(UInt32(min(max(0, y), height - 1)), byteCount: 2)
        try await send(message)
    }

    func type(_ text: String) async throws {
        var strokes = Data()
        for scalar in text.unicodeScalars {
            let keysym: UInt32
            switch scalar {
            case "\n", "\r": keysym = 0xff0d // Return.
            case "\t": keysym = 0xff09
            default: keysym = scalar.value <= 0xff ? scalar.value : 0x0100_0000 | scalar.value
            }
            strokes.append(Self.keyStroke(keysym))
        }
        if !strokes.isEmpty { try await send(strokes) }
    }

    func press(_ keysym: UInt32) async throws {
        try await send(Self.keyStroke(keysym))
    }

    private static func keyStroke(_ keysym: UInt32) -> Data {
        var stroke = Self.keyEvent(keysym, down: true)
        stroke.append(Self.keyEvent(keysym, down: false))
        return stroke
    }

    private static func keyEvent(_ keysym: UInt32, down: Bool) -> Data {
        var message = Data([4, down ? 1 : 0, 0, 0])
        message.appendInteger(keysym, byteCount: 4)
        return message
    }

    private func readUpdate() async throws -> RFBDisplayUpdate? {
        let count = try await read(3).integer(at: 1, byteCount: 2)
        var rawBytes = 0
        for index in 0..<count {
            let header = try await read(12)
            let x = header.integer(at: 0, byteCount: 2)
            let y = header.integer(at: 2, byteCount: 2)
            let rectWidth = header.integer(at: 4, byteCount: 2)
            let rectHeight = header.integer(at: 6, byteCount: 2)
            switch Int32(bitPattern: UInt32(header.integer(at: 8, byteCount: 4))) {
            case 0:
                guard rectWidth > 0, rectHeight > 0, x + rectWidth <= width, y + rectHeight <= height else {
                    throw RFBError.invalidFrame
                }
                let rowBytes = rectWidth * 4
                let rectangleBytes = rowBytes * rectHeight
                rawBytes += rectangleBytes
                guard rawBytes <= Self.maximumUpdateBytes else { throw RFBError.invalidFrame }
                let rectangle = try await read(rectangleBytes)
                guard connection != nil else { throw RFBError.disconnected }
                pixels.withUnsafeMutableBytes { destination in
                    rectangle.withUnsafeBytes { source in
                        guard let from = source.baseAddress, let to = destination.baseAddress else { return }
                        for row in 0..<rectHeight {
                            let offset = ((y + row) * width + x) * 4
                            to.advanced(by: offset).copyMemory(from: from.advanced(by: row * rowBytes),
                                                               byteCount: rowBytes)
                        }
                    }
                }
            case -223:
                guard index == count - 1 else { throw RFBError.invalidFrame }
                try resize(width: rectWidth, height: rectHeight)
                generation += 1
                try await releasePointer(generation: generation)
                return .resized(generation: generation)
            default:
                throw RFBError.unsupportedMessage
            }
        }
        guard rawBytes > 0 else { return nil }
        needsFullFrame = false
        return .frame(RFBFrame(width: width, height: height, pixels: pixels))
    }

    private func resize(width: Int, height: Int) throws {
        guard width > 0, height > 0, width * height <= Self.maximumPixels else { throw RFBError.invalidFrame }
        self.width = width
        self.height = height
        needsFullFrame = true
        pixels = Data(count: width * height * 4)
    }

    private func skipMetadata(_ count: Int) async throws {
        guard count <= Self.maximumMetadataBytes else { throw RFBError.unsupportedMessage }
        _ = try await read(count)
    }

    private func read(_ count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            try Task.checkCancellation()
            guard let connection else { throw RFBError.disconnected }
            let length = min(count - result.count, 65_536)
            let chunk: Data = try await withCheckedThrowingContinuation { completion in
                connection.receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                    if let error {
                        completion.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        completion.resume(returning: data)
                    } else {
                        completion.resume(throwing: RFBError.disconnected)
                    }
                }
            }
            result.append(chunk)
        }
        return result
    }

    private func send(_ message: Data) async throws {
        try Task.checkCancellation()
        guard let connection else { throw RFBError.disconnected }
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            connection.send(content: message, completion: .contentProcessed { error in
                if let error { completion.resume(throwing: error) }
                else { completion.resume() }
            })
        }
    }

    private static func challengeResponse(_ challenge: Data, password: String) throws -> Data {
        // Type 2 uses a zero-padded DES key with the bits of each byte reversed.
        var key = [UInt8](repeating: 0, count: kCCKeySizeDES)
        for (index, byte) in password.utf8.enumerated() {
            key[index] = (0..<8).reduce(UInt8(0)) { ($0 << 1) | ((byte >> $1) & 1) }
        }
        var response = Data(count: challenge.count)
        let responseLength = response.count
        var written = 0
        let status = response.withUnsafeMutableBytes { output in
            challenge.withUnsafeBytes { input in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES), CCOptions(kCCOptionECBMode),
                        key, key.count, nil, input.baseAddress, input.count, output.baseAddress, responseLength, &written)
            }
        }
        guard status == kCCSuccess, written == responseLength else { throw RFBError.authenticationFailed }
        return response
    }
}

private extension Data {
    func integer(at offset: Int, byteCount: Int) -> Int {
        (offset..<(offset + byteCount)).reduce(0) { ($0 << 8) | Int(self[$1]) }
    }

    mutating func appendInteger(_ value: UInt32, byteCount: Int) {
        for byte in (0..<byteCount).reversed() {
            append(UInt8(truncatingIfNeeded: value >> (byte * 8)))
        }
    }
}

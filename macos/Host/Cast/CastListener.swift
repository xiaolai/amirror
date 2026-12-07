import CryptoKit
import Foundation
import ImageIO
import Network
import Security
import UniformTypeIdentifiers

enum CastError: LocalizedError {
    case identity, expired, network, disconnected, screenTimeout, invalidImage, inputBacklog, deviceMismatch

    var errorDescription: String? {
        switch self {
        case .identity: "amirror couldn’t create a secure pairing code."
        case .expired: "The pairing code expired. Create a new code and scan it again."
        case .network: "amirror couldn’t listen on this address. Check the network and Local Network access in System Settings."
        case .disconnected: "Android stopped sharing or the connection closed. Pair again to resume."
        case .screenTimeout: "The phone stopped sending its screen. Pair again to resume."
        case .invalidImage: "The phone sent an invalid screen image. Pair again to resume."
        case .inputBacklog: "The phone stopped accepting controls. Pair again to resume."
        case .deviceMismatch: "A different phone scanned this pairing code. Pair it in a new window instead."
        }
    }
}

struct CastCapabilities: Equatable, Sendable, Decodable {
    static let packetMagic: [UInt8] = [0x41, 0x4D, 0x53, 0x01] // "AMS\x01"
    private static let maximumPacketBytes = 4096

    let controlsActive: Bool
    let blockedReason: String
    let deviceId: String
    let deviceName: String
    let frameSeq: UInt64
    let screenLocked: Bool
    let videoCodec: String?

    init(
        controlsActive: Bool,
        blockedReason: String,
        deviceId: String,
        deviceName: String,
        frameSeq: UInt64,
        screenLocked: Bool,
        videoCodec: String? = nil
    ) {
        self.controlsActive = controlsActive
        self.blockedReason = blockedReason
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.frameSeq = frameSeq
        self.screenLocked = screenLocked
        self.videoCodec = videoCodec
    }

    static func decodePacket(_ data: Data) -> Self? {
        guard data.count > packetMagic.count, data.count <= maximumPacketBytes else { return nil }
        let prefix = Array(data.prefix(packetMagic.count))
        guard prefix == packetMagic else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data.dropFirst(packetMagic.count))
    }
}

struct CastClipboardPacket: Equatable, Sendable {
    enum Kind: UInt8, Sendable {
        case text = 1
        case imagePNG = 2
    }

    static let packetMagic: [UInt8] = [0x41, 0x4D, 0x43, 0x01] // "AMC\x01"
    static let maxTextBytes = 262_130
    static let maxImageBytes = 8 * 1024 * 1024

    let kind: Kind
    let payload: Data

    var text: String? {
        kind == .text ? String(data: payload, encoding: .utf8) : nil
    }

    static func decodePacket(_ data: Data) -> Self? {
        guard data.count >= packetMagic.count + 2 else { return nil }
        guard Array(data.prefix(packetMagic.count)) == packetMagic else { return nil }
        guard let kind = Kind(rawValue: data[packetMagic.count]) else { return nil }
        let payload = data.dropFirst(packetMagic.count + 1)
        switch kind {
        case .text:
            guard (1...maxTextBytes).contains(payload.count) else { return nil }
        case .imagePNG:
            guard (1...maxImageBytes).contains(payload.count) else { return nil }
        }
        return Self(kind: kind, payload: Data(payload))
    }

    static func encodeOutgoingTextPacket(_ text: String) -> Data? {
        let utf8 = Data(text.utf8)
        guard (1...maxTextBytes).contains(utf8.count) else { return nil }
        var packet = Data([6]) // action 6 = Mac -> Android Helper clipboard text
        var length = UInt32(utf8.count).bigEndian
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        packet.append(utf8)
        return packet
    }
}

enum CastGesture: UInt8 {
    case tap = 1, drag, back, home, overview

    func packet(from start: CastPoint = .zero, to end: CastPoint = .zero) -> Data {
        var packet = Data([rawValue])
        for coordinate in [start.x, start.y, end.x, end.y] {
            withUnsafeBytes(of: coordinate.bigEndian) { packet.append(contentsOf: $0) }
        }
        return packet
    }
}

struct CastPoint: Equatable {
    static let zero = Self(x: 0, y: 0)
    static let scale: CGFloat = 10_000
    let x: UInt32
    let y: UInt32
}

/// The listener, candidates and active connection are all confined to the same serial queue.
final class CastListener: @unchecked Sendable {
    enum Event: Sendable {
        case pairing(String)
        case connected
        case status(CastCapabilities)
        case clipboard(CastClipboardPacket)
        case frame(CGImage)
        case stopped(CastError)
    }

    private struct Candidate {
        let connection: NWConnection
        let timeout: DispatchWorkItem
    }

    private static let pairingLifetime = 120
    private static let candidateLimit = 4
    private static let maximumFrameBytes = 8 * 1024 * 1024
    private let queue = DispatchQueue(label: "amirror.cast")
    private let listener: NWListener
    private let address: CastAddress
    private let fingerprint: String
    private let events: AsyncStream<Event>.Continuation
    private var token: Data
    private var candidates: [UUID: Candidate] = [:]
    private var active: (id: UUID, connection: NWConnection)?
    private var expiry: DispatchTime = .now()
    private var timer: DispatchSourceTimer?
    private var published = false
    private var stopped = false
    private var hasFrame = false
    private var outstandingSends = 0
    private let h264Decoder = CastH264Decoder()

    init(address: CastAddress, events: AsyncStream<Event>.Continuation) throws {
        guard CastAddress.isPrivate(address.address) else { throw CastError.network }
        let identity = try CastIdentity(address: address.address.rawValue)
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity.identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_peer_authentication_required(tls.securityProtocolOptions, false)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(address.address), port: .any)
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw CastError.network
        }
        token = try CastIdentity.randomBytes(count: 32)
        fingerprint = identity.fingerprint
        self.address = address
        self.events = events
    }

    func start() {
        queue.async { [self] in
            guard !self.stopped else { return }
            self.expiry = .now() + .seconds(Self.pairingLifetime)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            self.timer = timer
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                self.finish(self.active == nil ? .expired : .screenTimeout)
            }
            timer.schedule(deadline: self.expiry)
            timer.activate()
            self.listener.stateUpdateHandler = { [weak self] state in self?.listenerChanged(state) }
            self.listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.acceptCandidate(connection)
            }
            self.listener.start(queue: self.queue)
        }
    }

    func stop() { queue.async { self.finish(nil) } }

    func send(_ packet: Data) {
        queue.async { [self] in
            guard let active = self.active, self.hasFrame else { return }
            guard self.outstandingSends < 16 else { self.finish(.inputBacklog); return }
            self.outstandingSends += 1
            active.connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                guard let self, self.active?.id == active.id else { return }
                self.outstandingSends -= 1
                if error != nil { self.finish(.disconnected) }
            })
        }
    }

    private func listenerChanged(_ state: NWListener.State) {
        guard !stopped, active == nil else { return }
        switch state {
        case .ready:
            guard !published else { return }
            guard let port = listener.port?.rawValue, port != 0 else { finish(.network); return }
            published = true
            let url = "amirror://pair?v=1&host=\(address.address)&port=\(port)&pin=\(fingerprint)&token=\(CastIdentity.hex(token))"
            events.yield(.pairing(url))
        case .failed, .waiting:
            finish(.network)
        default:
            break
        }
    }

    private func acceptCandidate(_ connection: NWConnection) {
        guard !stopped, active == nil, DispatchTime.now() < expiry,
              candidates.count < Self.candidateLimit, CastAddress.isPrivate(connection.endpoint) else {
            connection.cancel()
            return
        }
        let id = UUID()
        let timeout = DispatchWorkItem { [weak self] in self?.dropCandidate(id) }
        candidates[id] = Candidate(connection: connection, timeout: timeout)
        queue.asyncAfter(deadline: .now() + .seconds(8), execute: timeout)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.readToken(from: connection, id: id)
            case .failed, .waiting, .cancelled:
                if self.active?.id == id { self.finish(.disconnected) }
                else { self.dropCandidate(id) }
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func readToken(from connection: NWConnection, id: UUID) {
        guard candidates[id] != nil else { return }
        connection.receive(minimumIncompleteLength: 32, maximumLength: 32) { [weak self] data, _, complete, error in
            guard let self, self.candidates[id] != nil else { return }
            guard !complete, error == nil, let data, data.count == 32, self.active == nil,
                  DispatchTime.now() < self.expiry, Self.tokensMatch(data, self.token) else {
                self.dropCandidate(id)
                return
            }
            self.activate(connection, id: id)
        }
    }

    private static func tokensMatch(_ received: Data, _ token: Data) -> Bool {
        // CryptoKit verifies MACs in constant time. Treat the random credential as an HMAC key
        // and compare both sides' tags over the same fixed message.
        let message = Data("amirror-helper-v1".utf8)
        let tag = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: received))
        return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: message, using: SymmetricKey(data: token))
    }

    private func activate(_ connection: NWConnection, id: UUID) {
        candidates.removeValue(forKey: id)?.timeout.cancel()
        active = (id, connection)
        token.removeAll()
        closeListener()
        timer?.schedule(deadline: .now() + .seconds(25))
        events.yield(.connected)
        connection.send(content: Data([1]), completion: .contentProcessed { [weak self] error in
            guard let self, self.active?.id == id else { return }
            guard error == nil else { self.finish(.disconnected); return }
            self.readFrameHeader(from: connection, id: id)
        })
    }

    private func readFrameHeader(from connection: NWConnection, id: UUID) {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, complete, error in
            guard let self, self.active?.id == id else { return }
            guard !complete, error == nil, let data, data.count == 4 else { self.finish(.disconnected); return }
            let length = data.reduce(0) { ($0 << 8) | Int($1) }
            guard (1...Self.maximumFrameBytes).contains(length) else { self.finish(.invalidImage); return }
            self.readFrame(from: connection, id: id, length: length)
        }
    }

    private func readFrame(from connection: NWConnection, id: UUID, length: Int) {
        connection.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, complete, error in
            guard let self, self.active?.id == id else { return }
            guard !complete, error == nil, let data, data.count == length else { self.finish(.disconnected); return }
            if let status = CastCapabilities.decodePacket(data) {
                if status.screenLocked {
                    self.timer?.schedule(deadline: .now() + .seconds(25))
                }
                self.events.yield(.status(status))
                self.readFrameHeader(from: connection, id: id)
                return
            }
            if let clip = CastClipboardPacket.decodePacket(data) {
                self.events.yield(.clipboard(clip))
                self.readFrameHeader(from: connection, id: id)
                return
            }
            if let video = CastVideoPacket.decodePacket(data) {
                if let image = self.h264Decoder.decode(video) {
                    self.timer?.schedule(deadline: .now() + .seconds(25))
                    self.hasFrame = true
                    self.events.yield(.frame(image))
                } else if video.isConfig && !self.hasFrame {
                    self.timer?.schedule(deadline: .now() + .seconds(25))
                }
                self.readFrameHeader(from: connection, id: id)
                return
            }
            guard let image = Self.decodeJPEG(data) else { self.finish(.invalidImage); return }
            self.timer?.schedule(deadline: .now() + .seconds(25))
            self.hasFrame = true
            self.events.yield(.frame(image))
            self.readFrameHeader(from: connection, id: id)
        }
    }

    private static func decodeJPEG(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(width), (1...4096).contains(height), width * height <= 8 * 1024 * 1024,
              (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1 else { return nil }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    private func dropCandidate(_ id: UUID) {
        guard let candidate = candidates.removeValue(forKey: id) else { return }
        candidate.timeout.cancel()
        candidate.connection.stateUpdateHandler = nil
        candidate.connection.cancel()
    }

    private func closeListener() {
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        for id in Array(candidates.keys) { dropCandidate(id) }
    }

    private func finish(_ error: CastError?) {
        guard !stopped else { return }
        stopped = true
        closeListener()
        active?.connection.stateUpdateHandler = nil
        active?.connection.cancel()
        active = nil
        timer?.cancel()
        timer = nil
        token.removeAll()
        h264Decoder.reset()
        if let error { events.yield(.stopped(error)) }
        events.finish()
    }
}

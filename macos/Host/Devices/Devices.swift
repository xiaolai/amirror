import Foundation
import Darwin

struct MirrorDevice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let detail: String
    let serial: String
    let port: Int
    let online: Bool
    let isEmulator: Bool
    var frameModel: String = ""

    var isWireless: Bool {
        !isEmulator && (serial.contains(":") || serial.contains("._adb"))
    }

    var hardwareSerial: String {
        if id.hasPrefix("phone/") {
            return String(id.dropFirst("phone/".count))
        }
        return serial
    }
}

private struct Transport: Hashable, Sendable {
    struct Key: Hashable, Sendable {
        let serverPort: Int
        let serial: String
        let id: String
    }

    let serverPort: Int
    let serial: String
    let state: String
    let model: String
    let transport: String
    let hasUSBPath: Bool

    var emulator: Bool { serial.hasPrefix("emulator-") }
    var wireless: Bool { !hasUSBPath && !emulator && (serial.contains(":") || serial.contains("._adb")) }
    var connection: String { emulator ? "Emulator" : wireless ? "Wireless" : "USB" }
    var target: [String] { transport.isEmpty ? ["-s", serial] : ["-t", transport] }
    var key: Key { Key(serverPort: serverPort, serial: serial, id: transport) }
    static func parse(_ output: String, serverPort: Int = 5037) -> [Transport] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2,
                  ["device", "offline", "unauthorized", "recovery", "sideload", "bootloader",
                   "authorizing", "connecting", "rescue"].contains(fields[1]) else { return nil }
            let attributes = fields.dropFirst(2)
            func field(_ prefix: String) -> String {
                attributes.first(where: { $0.hasPrefix(prefix) }).map { String($0.dropFirst(prefix.count)) } ?? ""
            }
            let transport = field("transport_id:")
            return Transport(serverPort: serverPort, serial: fields[0], state: fields[1], model: field("model:"),
                             transport: UInt64(transport).map { $0 > 0 } == true ? transport : "",
                             hasUSBPath: !field("usb:").isEmpty)
        }
    }
}


private struct Discovered: Sendable {
    var link: Transport
    let identity: String
    let name: String
    var resolved = false
    var frameModel: String = ""
    var connection: PropertyConnection?
}

private actor MetadataCache {
    struct Entry: Sendable {
        let device: Discovered
        let expiry: ContinuousClock.Instant
    }

    private var entries: [Transport.Key: Entry] = [:]
    private var generation: UInt64 = 0

    func snapshot(for transports: [Transport]) -> (UInt64, [Transport.Key: Entry]) {
        generation &+= 1
        let live = Set(transports.filter { $0.state == "device" }.map(\.key))
        entries = entries.filter { live.contains($0.key) }
        return (generation, entries)
    }

    func store(_ devices: [Entry], generation scanGeneration: UInt64) {
        guard generation == scanGeneration else { return }
        entries = [:]
        for entry in devices.prefix(128) { entries[entry.device.link.key] = entry }
    }
}

// ADB can reconnect a TCP transport in place and can recycle IDs after a server
// restart. Only the persistent Rust-owned shell proves continuity.
private final class PropertyConnection: @unchecked Sendable {
    private let handle: UInt64
    private let lock = NSLock()
    private var failed = false

    private init(handle: UInt64) {
        self.handle = handle
    }

    deinit {
        AmirrorCoreBridge.closePropertyConnection(handle)
    }

    static func open(adb: URL, port: Int, targetArgs: [String], query: String, propertyCount: Int) async
        -> (PropertyConnection?, String?) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let (handle, data) = AmirrorCoreBridge.openPropertyConnection(
                    adbPath: adb.path,
                    port: port,
                    targetArgs: targetArgs,
                    query: query,
                    delimiterCount: propertyCount,
                    timeout: 4
                ) else {
                    continuation.resume(returning: (nil, nil))
                    return
                }
                let text = String(decoding: data, as: UTF8.self)
                continuation.resume(returning: (PropertyConnection(handle: handle), text))
            }
        }
    }

    func responds() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: self.checkResponse())
            }
        }
    }

    private func checkResponse() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return false }
        if AmirrorCoreBridge.pingPropertyConnection(handle, timeout: 1) {
            return true
        }
        failed = true
        return false
    }
}

private struct DiscoveryError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum DeviceDiscovery {
    private static let cache = MetadataCache()

    static var adbPath: String {
        if let bundled = MirrorTools.adbPath { return bundled }
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let developerPaths = ["ANDROID_HOME", "ANDROID_SDK_ROOT"].compactMap { env[$0].map { $0 + "/platform-tools/adb" } }
        let homeSdk = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Android/sdk/platform-tools/adb").path
        return (developerPaths + [homeSdk, "/opt/homebrew/bin/adb", "/usr/local/bin/adb"])
            .first(where: fm.isExecutableFile(atPath:)) ?? homeSdk
    }

    static var localADBEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in ["ADB_SERVER_SOCKET", "ANDROID_ADB_SERVER_ADDRESS", "ANDROID_ADB_SERVER_PORT", "ADB_TRACE"] {
            env.removeValue(forKey: key)
        }
        return env
    }

    private static func runADB(_ executable: URL, port: Int, pinHost: Bool = true, _ arguments: [String], timeout: TimeInterval) async throws -> String {
        let res = try await AmirrorCoreBridge.runAdb(
            adbPath: executable.path,
            port: port,
            pinHost: pinHost,
            arguments: arguments,
            timeout: timeout
        )
        let value = String(decoding: res.combined, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard res.succeeded else {
            throw DiscoveryError(message: value.isEmpty ? "Unable to contact ADB." : String(value.prefix(500)))
        }
        return value
    }

    private static func runLocalTool(_ executable: URL, _ arguments: [String], timeout: TimeInterval) async throws -> String {
        try await Task.detached(priority: .utility) {
            let command = Process()
            command.executableURL = executable
            command.arguments = arguments
            command.environment = localADBEnvironment
            command.standardInput = FileHandle.nullDevice
            let output = Pipe()
            command.standardOutput = output
            command.standardError = output
            try command.run()
            let deadline = DispatchWorkItem {
                if command.isRunning { command.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            command.waitUntilExit()
            deadline.cancel()
            let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard command.terminationStatus == 0 else {
                throw DiscoveryError(message: value.isEmpty ? "Unable to inspect local ADB ports." : String(value.prefix(500)))
            }
            return value
        }.value
    }

    private static func displayName(fields: [String], fallback: String) -> String {
        guard fields.count >= 4 else { return fallback }
        func clean(_ value: String) -> String {
            let name = value.components(separatedBy: .controlCharacters)
                .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if ["", "null", "unknown", "undefined", "android", "generic"].contains(name.lowercased()) { return "" }
            return String(name.prefix(160))
        }
        func normalized(_ name: String) -> String {
            name.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let global = clean(fields[0])
        let manufacturer = clean(fields[1])
        let brand = manufacturer.isEmpty ? clean(fields[2]) : manufacturer
        let model = clean(fields[3]).replacingOccurrences(of: "_", with: " ")
        if !global.isEmpty && normalized(global) != normalized(model) &&
            normalized(global) != normalized(fallback) { return global }
        if let marketName = fields.dropFirst(4).map(clean).first(where: { !$0.isEmpty }) {
            return marketName.replacingOccurrences(of: "_", with: " ")
        }
        let label = !global.isEmpty ? global : (model.isEmpty ? fallback : model)
        if brand.isEmpty || normalized(label).hasPrefix(normalized(brand)) { return label }
        return brand + " " + label
    }

    // A single adb process may also listen on arbitrary forwarded TCP ports. First
    // capture loopback listener ownership and then select the process's own server socket.
    private static func localListeners(_ listing: String) -> [Int: Set<Int>] {
        var listeners: [Int: Set<Int>] = [:]
        var pid: Int?
        var isADB = false
        for field in listing.split(whereSeparator: \.isNewline) {
            switch field.first {
            case "p": pid = Int(field.dropFirst()); isADB = false
            case "c": isADB = field == "cadb"
            case "n" where isADB:
                let address = field.dropFirst()
                guard let pid, pid > 0, let colon = address.lastIndex(of: ":"),
                      let port = Int(address[address.index(after: colon)...]),
                      (1...65535).contains(port) else { continue }
                let host = address[..<colon]
                if ["127.0.0.1", "[::1]", "*"].contains(host) { listeners[pid, default: []].insert(port) }
            default: continue
            }
        }
        return listeners
    }

    private static func serverPorts(listeners: [Int: Set<Int>], processList: String) -> [Int] {
        var ports: Set<Int> = [5037]
        for row in processList.split(whereSeparator: \.isNewline) {
            let args = row.split(whereSeparator: \.isWhitespace)
            guard let first = args.first, let pid = Int(first), let owned = listeners[pid],
                  args.contains("server") else { continue }
            var declared: Int?
            if let i = args.firstIndex(of: "-L"), i + 1 < args.count {
                let socket = args[i + 1]
                if socket.hasPrefix("tcp:"), let end = socket.split(separator: ":").last {
                    declared = Int(end)
                }
            } else if let i = args.firstIndex(of: "-P"), i + 1 < args.count {
                declared = Int(args[i + 1])
            }
            if let declared, owned.contains(declared) { ports.insert(declared) }
        }
        return ports.sorted()
    }

    private static func activePorts() async -> [Int] {
        let listing = (try? await runLocalTool(URL(fileURLWithPath: "/usr/sbin/lsof"),
            ["-nP", "-a", "-c", "adb", "-iTCP", "-sTCP:LISTEN", "-Fpcn"], timeout: 3)) ?? ""
        let listeners = localListeners(listing)
        guard !listeners.isEmpty else { return [5037] }
        let pids = listeners.keys.sorted().map(String.init).joined(separator: ",")
        let processes = (try? await runLocalTool(URL(fileURLWithPath: "/bin/ps"),
            ["-ww", "-p", pids, "-o", "pid=,command="], timeout: 3)) ?? ""
        return serverPorts(listeners: listeners, processList: processes)
    }

    static func preferredADBPort() async -> Int {
        if let raw = ProcessInfo.processInfo.environment["ANDROID_ADB_SERVER_PORT"],
           let envPort = Int(raw), (1...65535).contains(envPort) {
            return envPort
        }
        return await activePorts().first ?? 5037
    }

    private static func describe(_ link: Transport, adb: URL) async -> Discovered {
        let fallback = link.model.isEmpty ? "Android device" : link.model.replacingOccurrences(of: "_", with: " ")
        let args = link.target
        if link.emulator {
            let response = link.state == "device"
                ? try? await runADB(adb, port: link.serverPort, args + ["emu", "avd", "name"], timeout: 2)
                : nil
            var avd = response?.split(whereSeparator: \.isNewline).first.map(String.init)
            if avd == "OK" { avd = nil }
            // Remote ADB servers may lack access to the emulator's separate console.
            if avd?.isEmpty != false, link.state == "device" {
                let prop = try? await runADB(adb, port: link.serverPort, args + ["shell", "getprop", "ro.boot.qemu.avd_name"], timeout: 2)
                if let prop, !prop.isEmpty { avd = prop }
            }
            let name = avd?.replacingOccurrences(of: "_", with: " ") ?? "Android Emulator"
            return Discovered(link: link, identity: "emulator/\(link.serial)", name: name, resolved: avd != nil)
        }
        let fallbackIdentity = link.wireless ? "endpoint/\(link.serial)" : "phone/\(link.serial)"
        guard link.state == "device" else {
            return Discovered(link: link, identity: fallbackIdentity, name: fallback)
        }
        // NUL-delimited output preserves names containing spaces or non-Latin letters.
        let properties = ["ro.serialno", "ro.product.manufacturer", "ro.product.brand", "ro.product.model",
                          "ro.product.marketname", "ro.product.vendor.marketname", "ro.vendor.product.marketname",
                          "ro.product.odm.marketname", "ro.product.system.marketname", "ro.config.marketing_name",
                          "ro.product.market_name", "ro.product.market.name", "ro.vendor.oplus.market.name",
                          "ro.oppo.market.product.name", "ro.vivo.market.name"]
        let reads = properties.map { #""$(getprop \#($0))""# }
        let query = #"printf '%s\0' "$(settings get global device_name 2>/dev/null)" "# + reads.joined(separator: " ")
        let connection: PropertyConnection?
        let raw: String?
        if link.transport.isEmpty {
            connection = nil
            raw = try? await runADB(adb, port: link.serverPort, args + ["shell", query], timeout: 4)
        } else {
            (connection, raw) = await PropertyConnection.open(adb: adb, port: link.serverPort, targetArgs: args, query: query,
                                                              propertyCount: properties.count + 1)
        }
        guard let raw else {
            return Discovered(link: link, identity: fallbackIdentity, name: fallback)
        }
        var fields = raw.components(separatedBy: "\0")
        guard fields.count >= 5 else { return Discovered(link: link, identity: fallbackIdentity, name: fallback) }
        let hardware = fields.remove(at: 1)
        let validHardware = !["", "null", "unknown", "0000000000000000"].contains(hardware.lowercased())
        let identity = validHardware ? "phone/\(hardware)" : fallbackIdentity
        var name = displayName(fields: fields, fallback: fallback)
        if link.model == "XT2655_4", !name.localizedCaseInsensitiveContains("razr"),
           name.localizedCaseInsensitiveContains("XT2655") {
            name = "Motorola Razr 70 Ultra"
        }
        let model = fields.dropFirst().filter { !$0.isEmpty && $0.lowercased() != "null" }.joined(separator: " ")
        return Discovered(link: link, identity: identity, name: name, resolved: validHardware,
                          frameModel: String(model.prefix(1024)), connection: validHardware ? connection : nil)
    }

    private static func resolve(_ link: Transport, adb: URL, previous: MetadataCache.Entry?,
                                now: ContinuousClock.Instant) async -> (Discovered, MetadataCache.Entry?) {
        if let previous, previous.expiry > now, previous.device.link.model == link.model,
           let current = await confirmed(previous, on: link) {
            return (current, previous)
        }
        let fresh = await describe(link, adb: adb)
        if fresh.resolved, !link.transport.isEmpty, link.emulator || fresh.connection != nil {
            return (fresh, MetadataCache.Entry(device: fresh, expiry: now.advanced(by: .seconds(90))))
        }
        if let previous, !link.emulator, let current = await confirmed(previous, on: link) {
            return (current, previous)
        }
        return (fresh, nil)
    }

    private static func confirmed(_ previous: MetadataCache.Entry, on link: Transport) async -> Discovered? {
        guard link.state == "device" else { return nil }
        if !link.emulator {
            guard await previous.device.connection?.responds() == true else { return nil }
        }
        var device = previous.device
        device.link = link
        return device
    }

    struct ScanSnapshot: Sendable {
        fileprivate struct Candidate: Sendable {
            let identity: String
            let name: String
            let frameModel: String
            let serial: String
            let serverPort: Int
            let state: String
            let wireless: Bool
            let emulator: Bool
            let connection: String
        }

        fileprivate let candidates: [Candidate]

        func resolve(activeTransportSerials: Set<String> = [],
                     pinnedTransportSerials: Set<String> = []) -> [MirrorDevice] {
            DeviceDiscovery.deduplicate(
                candidates,
                activeTransportSerials: activeTransportSerials,
                pinnedTransportSerials: pinnedTransportSerials
            )
        }
    }

    private static func deduplicate(_ links: [ScanSnapshot.Candidate],
                                    activeTransportSerials: Set<String> = [],
                                    pinnedTransportSerials: Set<String> = []) -> [MirrorDevice] {
        let groups = Dictionary(grouping: links, by: \.identity)
        let items = groups.compactMap { identity, matches -> MirrorDevice? in
            // Prefer online, active/pinned wireless sessions, then USB via Rust dedup_select_transport.
            let preSorted = matches.sorted {
                if $0.serverPort != $1.serverPort { return $0.serverPort < $1.serverPort }
                return $0.serial < $1.serial
            }
            guard var best = preSorted.first else { return nil }
            for candidate in preSorted.dropFirst() {
                let decision = AmirrorCoreBridge.dedupSelectTransport(
                    sameSerial: true,
                    aOnline: best.state == "device",
                    aIsUSB: !best.wireless,
                    aActiveMirror: activeTransportSerials.contains(best.serial),
                    aPinned: pinnedTransportSerials.contains(best.serial),
                    bOnline: candidate.state == "device",
                    bIsUSB: !candidate.wireless,
                    bActiveMirror: activeTransportSerials.contains(candidate.serial),
                    bPinned: pinnedTransportSerials.contains(candidate.serial)
                )
                if decision == 2 {
                    best = candidate
                }
            }
            let online = best.state == "device"
            let both = preSorted.contains { $0.state == "device" && $0.wireless }
                && preSorted.contains { $0.state == "device" && !$0.wireless }
            var parts = [both ? "USB + Wireless" : best.connection]
            if best.emulator || !online { parts.append(best.serial) }
            if !online {
                switch best.state {
                case "unauthorized", "authorizing":
                    parts.append("Unlock the device and approve this Mac’s debugging key")
                case "offline" where best.wireless:
                    parts.append("Offline. Check wireless debugging, then retry in Connect Device")
                case "offline" where !best.emulator:
                    parts.append("Offline. Unlock the device and reconnect the USB cable")
                case "bootloader":
                    parts.append("Restart into Android, then enable USB debugging")
                case "sideload", "recovery":
                    parts.append("Exit recovery and restart into Android to mirror")
                default:
                    parts.append(best.state.capitalized)
                }
            }
            return MirrorDevice(id: identity, name: best.name, detail: parts.joined(separator: " · "),
                                serial: best.serial, port: best.serverPort, online: online, isEmulator: best.emulator,
                                frameModel: best.frameModel.isEmpty ? best.name : best.frameModel)
        }
        let counts = Dictionary(grouping: items, by: \.name)
        return items.map { item in
            guard item.online, !item.isEmulator, (counts[item.name]?.count ?? 0) > 1 else { return item }
            return MirrorDevice(id: item.id, name: item.name, detail: item.detail + " · " + item.serial,
                                serial: item.serial, port: item.port, online: item.online, isEmulator: item.isEmulator, frameModel: item.frameModel)
        }.sorted {
            if $0.online != $1.online { return $0.online }
            if $0.isEmulator != $1.isEmulator { return !$0.isEmulator }
            if $0.name != $1.name { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return $0.id < $1.id
        }
    }

    static func scanSnapshot() async throws -> ScanSnapshot {
        let adb = URL(fileURLWithPath: adbPath)
        guard FileManager.default.isExecutableFile(atPath: adb.path) else {
            throw DiscoveryError(message: "ADB is missing. Reinstall amirror from the complete app bundle.")
        }
        return try await scanSnapshot(adb: adb, ports: activePorts())
    }

    static func scanSnapshot(adb: URL, ports: [Int], now: ContinuousClock.Instant = .now) async throws -> ScanSnapshot {
        var rows: [Transport] = []
        var lastError: DiscoveryError?
        var responded = false
        await withTaskGroup(of: Result<[Transport], DiscoveryError>.self) { group in
            for port in ports {
                group.addTask {
                    do {
                        let output = try await runADB(adb, port: port, pinHost: false, ["devices", "-l"], timeout: 5)
                        return .success(Transport.parse(output, serverPort: port))
                    } catch { return .failure(DiscoveryError(message: error.localizedDescription)) }
                }
            }
            for await result in group {
                switch result {
                case .success(let entries): responded = true; rows += entries
                case .failure(let error): lastError = error
                }
            }
        }
        let (generation, cached) = await cache.snapshot(for: rows)
        if !responded, let lastError { throw lastError }
        let discovered = await withTaskGroup(of: (Discovered, MetadataCache.Entry?).self) { group in
            for row in rows {
                let previous = cached[row.key]
                group.addTask { await resolve(row, adb: adb, previous: previous, now: now) }
            }
            var matches: [(Discovered, MetadataCache.Entry?)] = []
            for await match in group { matches.append(match) }
            return matches
        }
        await cache.store(discovered.compactMap { $0.1 }, generation: generation)
        return ScanSnapshot(candidates: discovered.map { entry in
            let d = entry.0
            return ScanSnapshot.Candidate(
                identity: d.identity, name: d.name, frameModel: d.frameModel,
                serial: d.link.serial, serverPort: d.link.serverPort,
                state: d.link.state, wireless: d.link.wireless,
                emulator: d.link.emulator, connection: d.link.connection
            )
        })
    }

    static func scan(activeTransportSerials: Set<String> = [],
                     pinnedTransportSerials: Set<String> = []) async throws -> [MirrorDevice] {
        try await scanSnapshot().resolve(
            activeTransportSerials: activeTransportSerials,
            pinnedTransportSerials: pinnedTransportSerials
        )
    }

    static func scan(adb: URL, ports: [Int], now: ContinuousClock.Instant = .now,
                     activeTransportSerials: Set<String> = [],
                     pinnedTransportSerials: Set<String> = []) async throws -> [MirrorDevice] {
        try await scanSnapshot(adb: adb, ports: ports, now: now).resolve(
            activeTransportSerials: activeTransportSerials,
            pinnedTransportSerials: pinnedTransportSerials
        )
    }
}

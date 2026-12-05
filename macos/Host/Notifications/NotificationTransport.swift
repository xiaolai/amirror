import Darwin
import Foundation

struct NotificationAndroidApp: Codable, Identifiable, Sendable {
    let id: String
    let name: String
}

struct NotificationCatalog: Decodable, Sendable {
    let instance: UUID
    let access: Bool
    let apps: [NotificationAndroidApp]
}

struct NotificationReplyRecipient: Decodable, Sendable {
    let app: String
    let title: String

    var hasValidTitle: Bool {
        let scalars = title.unicodeScalars
        guard scalars.count <= 80, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return scalars.allSatisfy { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
    }
}

enum NotificationTransport {
    enum Failure: LocalizedError {
        case unavailable, packageMissing, installRequired, replyFailed

        var errorDescription: String? {
            switch self {
            case .unavailable: "The notification companion isn't available on the selected device."
            case .packageMissing: "This build doesn't include the Android notification companion."
            case .installRequired: "Install the bundled Android notification companion on the selected device."
            case .replyFailed: "Android did not confirm the reply."
            }
        }
    }

    private static let trust = AndroidProviderTrust(package: "local.adbmirror.notifications",
                                                    authority: "local.adbmirror.notifications",
                                                    provider: ".BridgeProvider")
    private static let endpoint = "content://\(trust.authority)/v2"

    private static var bundledAPK: URL? {
        Bundle.main.url(forResource: "notification-companion", withExtension: "apk")
    }

    private struct Target {
        let user: String
        let digest: String
        let serial: String?
    }

    static func catalog(_ device: MirrorDevice) async throws -> NotificationCatalog {
        try JSONDecoder().decode(NotificationCatalog.self, from: await read(device, "catalog"))
    }

    static func install(_ device: MirrorDevice) async throws {
        guard let apk = bundledAPK else {
            throw Failure.packageMissing
        }
        let listing = try await run(device, ["devices", "-l"], selectSerial: false)
        guard let transport = AndroidProviderTrust.transportID(in: String(decoding: listing, as: UTF8.self),
                                                               serial: device.serial) else {
            throw Failure.unavailable
        }
        if !device.isEmulator {
            let data = try await run(device, ["shell", "-T", "getprop ro.serialno"], transport: transport)
            let serial = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !serial.isEmpty, device.id == "phone/" + serial else { throw Failure.unavailable }
        }
        let target = try await selectedTarget(device, transport: transport)
        let installed = try await run(device, ["install", "--user", target.user, "-r", apk.path],
                                      transport: transport, timeout: 90)
        guard String(decoding: installed, as: UTF8.self).split(whereSeparator: \.isNewline)
            .contains("Success") else { throw Failure.unavailable }
        _ = try await read(device, "catalog", target: target, transport: transport)
    }

    static func openAndroidSettings(_ device: MirrorDevice, instance: UUID) async throws {
        let target = try await selectedTarget(device)
        let data = try await read(device, "catalog", target: target)
        guard try JSONDecoder().decode(NotificationCatalog.self, from: data).instance == instance else {
            throw Failure.unavailable
        }
        _ = try await runTrusted(device, ["am", "start", "--user", target.user,
            "-a", "android.settings.ACTION_NOTIFICATION_LISTENER_SETTINGS"], target: target)
    }

    static func poll(_ device: MirrorDevice, instance: UUID, session: UUID,
                     apps: Set<String>, replies: Bool) async throws -> NotificationPoll {
        let allow = apps.isEmpty ? "-" : apps.sorted().joined(separator: ",")
        guard allow.utf8.count <= 24000, apps.count <= 128,
              apps.allSatisfy({ $0.wholeMatch(of: /[A-Za-z0-9_]+(\.[A-Za-z0-9_]+)*/) != nil }) else {
            throw Failure.unavailable
        }
        let path = "\(segment(instance))/poll/\(segment(session))/\(replies ? 1 : 0)/\(allow)"
        return try JSONDecoder().decode(NotificationPoll.self, from: await read(device, path))
    }

    static func pause(_ device: MirrorDevice, instance: UUID, session: UUID) async {
        _ = try? await read(device, "\(segment(instance))/pause/\(segment(session))")
    }

    static func recipient(_ device: MirrorDevice, instance: UUID, session: UUID,
                        token: UUID) async throws -> NotificationReplyRecipient {
        let path = "\(segment(instance))/recipient/\(segment(session))/\(segment(token))"
        let recipient = try JSONDecoder().decode(NotificationReplyRecipient.self, from: await read(device, path))
        guard recipient.hasValidTitle else { throw Failure.replyFailed }
        return recipient
    }

    static func reply(_ text: String, device: MirrorDevice, instance: UUID, session: UUID, token: UUID) async throws {
        struct Result: Decodable { let status: String }
        let input = Data(text.utf8)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, input.count <= 4096 else {
            throw Failure.replyFailed
        }
        let ids = "\(segment(session))/\(segment(token))"
        let path = "\(segment(instance))/reply/\(ids)"
        let target = try await selectedTarget(device)
        _ = try await runTrusted(device, content("write", path, user: target.user), target: target, input: input)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(150))
            let data = try await read(device, "\(segment(instance))/result/\(ids)", target: target)
            let result = try JSONDecoder().decode(Result.self, from: data)
            if result.status == "sent" { return }
            if result.status != "pending" { break }
        }
        throw Failure.replyFailed
    }

    private static func segment(_ id: UUID) -> String { id.uuidString.lowercased() }

    private static func content(_ verb: String, _ path: String, user: String) -> [String] {
        ["content", verb, "--uri", "\(endpoint)/\(path)", "--user", user]
    }

    private static func selectedTarget(_ device: MirrorDevice, transport: String? = nil) async throws -> Target {
        guard let apk = bundledAPK else { throw Failure.packageMissing }
        guard let digest = AndroidProviderTrust.digest(of: apk) else { throw Failure.installRequired }
        let data = try await run(device, ["shell", "-n", "-T", "am get-current-user"], transport: transport)
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let user = Int32(value), user >= 0 else { throw Failure.unavailable }
        let prefix = "phone/"
        guard device.isEmulator || (device.id.hasPrefix(prefix) && device.id.count > prefix.count) else {
            throw Failure.unavailable
        }
        let serial = device.isEmulator ? nil : String(device.id.dropFirst(prefix.count))
        return Target(user: String(user), digest: digest, serial: serial)
    }

    private static func read(_ device: MirrorDevice, _ path: String) async throws -> Data {
        let target = try await selectedTarget(device)
        return try await read(device, path, target: target)
    }

    private static func read(
        _ device: MirrorDevice, _ path: String, target: Target, transport: String? = nil
    ) async throws -> Data {
        try await runTrusted(device, content("read", path, user: target.user), target: target, transport: transport)
    }

    private static func runTrusted(
        _ device: MirrorDevice, _ command: [String], target: Target, transport: String? = nil, input: Data? = nil
    ) async throws -> Data {
        let script = trust.command(user: target.user, digest: target.digest, serial: target.serial, operation: command)
        let shell = input == nil ? ["shell", "-n", "-T", script] : ["shell", "-T", script]
        return try await run(device, shell, transport: transport, input: input)
    }

    private static func run(_ device: MirrorDevice, _ arguments: [String], selectSerial: Bool = true,
                            transport: String? = nil, input: Data? = nil, timeout: Double = 5) async throws -> Data {
        guard device.online, (1...65535).contains(device.port) else { throw Failure.unavailable }
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: DeviceDiscovery.adbPath)
            var target = ["-H", "127.0.0.1", "-P", String(device.port)]
            if let transport { target += ["-t", transport] }
            else if selectSerial { target += ["-s", device.serial] }
            process.arguments = target + arguments
            process.environment = DeviceDiscovery.localADBEnvironment
            process.standardError = FileHandle.nullDevice
            let output = Pipe()
            process.standardOutput = output

            var sender: FileHandle?
            var receiver: FileHandle?
            if input != nil {
                var sockets: [Int32] = [-1, -1]
                guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw Failure.unavailable }
                let pair = sockets.map { FileHandle(fileDescriptor: $0, closeOnDealloc: true) }
                var enabled: Int32 = 1
                guard setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                                 socklen_t(MemoryLayout<Int32>.size)) == 0 else { throw Failure.unavailable }
                sender = pair[0]
                receiver = pair[1]
            }
            process.standardInput = receiver ?? FileHandle.nullDevice
            try process.run()
            try? receiver?.close()
            let deadline = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            defer {
                deadline.cancel()
                if process.isRunning { process.terminate() }
            }
            if let sender, let input {
                try sender.write(contentsOf: input)
                shutdown(sender.fileDescriptor, SHUT_WR)
                try sender.close()
            }
            var data = Data()
            while let chunk = try output.fileHandleForReading.read(upToCount: 16_384), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= 1_048_576 else { throw Failure.unavailable }
            }
            process.waitUntilExit()
            if process.terminationStatus == AndroidProviderTrust.mismatchExit { throw Failure.installRequired }
            guard process.terminationStatus == 0 else { throw Failure.unavailable }
            return data
        }.value
    }
}

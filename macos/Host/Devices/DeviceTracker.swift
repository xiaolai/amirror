import Darwin
import Foundation

/// Incremental parser for ADB's `track-devices` length-prefixed stream (`4 hex chars` + UTF-8 payload).
struct ADBTrackParser: Sendable {
    static let maxPayloadBytes = 262_144
    private var buffer = Data()

    mutating func feed(_ chunk: Data) -> [String]? {
        buffer.append(chunk)
        var snapshots: [String] = []
        while buffer.count >= 4 {
            let header = buffer.prefix(4)
            guard let hex = String(data: header, encoding: .ascii),
                  let length = Int(hex, radix: 16),
                  length >= 0, length <= Self.maxPayloadBytes else {
                buffer.removeAll(keepingCapacity: false)
                return nil
            }
            let total = 4 + length
            guard buffer.count >= total else { break }
            let payload = buffer.subdata(in: 4..<total)
            buffer.removeSubrange(0..<total)
            snapshots.append(String(decoding: payload, as: UTF8.self))
        }
        return snapshots
    }

    static func backoffSeconds(attempt: Int) -> Int {
        min(15, 1 << min(max(0, attempt), 4))
    }
}

/// Streams `adb track-devices` for near-zero idle CPU and instant USB hotplug detection,
/// automatically reconnecting with capped exponential backoff if the ADB server restarts.
final class ADBDeviceTracker: @unchecked Sendable {
    private let adbPathProvider: @Sendable () -> String
    private let portProvider: @Sendable () async -> Int
    private let onDevicesChanged: @Sendable () async -> Void
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var activeProcess: Process?
    private var stopped = false

    init(adbPathProvider: @escaping @Sendable () -> String = { DeviceDiscovery.adbPath },
         portProvider: @escaping @Sendable () async -> Int = { await DeviceDiscovery.preferredADBPort() },
         onDevicesChanged: @escaping @Sendable () async -> Void) {
        self.adbPathProvider = adbPathProvider
        self.portProvider = portProvider
        self.onDevicesChanged = onDevicesChanged
    }

    func start() {
        lock.withLock {
            guard !stopped, task == nil else { return }
            task = Task.detached(priority: .utility) { [weak self] in
                await self?.runLoop()
            }
        }
    }

    func stop() {
        let (runningTask, proc) = lock.withLock { () -> (Task<Void, Never>?, Process?) in
            stopped = true
            let t = task
            task = nil
            let p = activeProcess
            activeProcess = nil
            return (t, p)
        }
        runningTask?.cancel()
        if let proc, proc.isRunning { proc.terminate() }
    }

    private func runLoop() async {
        var attempt = 0
        while !Task.isCancelled && !isStopped() {
            let adb = adbPathProvider()
            guard FileManager.default.isExecutableFile(atPath: adb) else {
                let wait = ADBTrackParser.backoffSeconds(attempt: attempt)
                attempt += 1
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                continue
            }
            let port = await portProvider()
            let receivedAny = await streamOnce(adb: adb, port: port)
            if Task.isCancelled || isStopped() { return }
            if receivedAny {
                attempt = 0
            } else {
                attempt += 1
            }
            let wait = ADBTrackParser.backoffSeconds(attempt: attempt)
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            // Reconcile state once ADB restarts after a drop.
            if !Task.isCancelled && !isStopped() {
                await onDevicesChanged()
            }
        }
    }

    private func streamOnce(adb: String, port: Int) async -> Bool {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: adb)
        child.arguments = ["-H", "127.0.0.1", "-P", String(port), "track-devices"]
        child.environment = DeviceDiscovery.localADBEnvironment
        let stdout = Pipe()
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = stdout
        child.standardError = FileHandle.nullDevice

        let registered = lock.withLock { () -> Bool in
            if stopped { return false }
            activeProcess = child
            return true
        }
        guard registered else { return false }

        defer {
            lock.withLock {
                if activeProcess === child { activeProcess = nil }
            }
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }

        do {
            try child.run()
        } catch {
            return false
        }

        var parser = ADBTrackParser()
        var lastSnapshot: String?
        var receivedValidFrame = false
        let reader = stdout.fileHandleForReading

        while !Task.isCancelled && !isStopped() {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            guard let snapshots = parser.feed(chunk) else {
                // Malformed header — recycle the stream cleanly.
                break
            }
            for snapshot in snapshots {
                receivedValidFrame = true
                if snapshot != lastSnapshot {
                    lastSnapshot = snapshot
                    await onDevicesChanged()
                }
            }
        }
        return receivedValidFrame
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }
}

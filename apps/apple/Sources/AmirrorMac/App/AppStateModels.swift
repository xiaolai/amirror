import AmirrorCoreFFI
import Darwin
import Foundation

public struct AmirrorMessageError: LocalizedError, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public enum ActiveHubSheet: String, Identifiable, Sendable {
    case cast
    case wireless
    case files
    case apps

    public var id: String { rawValue }
}

public struct AndroidDeviceRow: Identifiable, Hashable, Sendable {
    public let id: String
    public let serial: String
    public let displayName: String
    public let transportLabel: String
    public let online: Bool
    public let resolution: String

    public var isEmulator: Bool {
        serial.hasPrefix("emulator-")
    }

    public init(id: String, serial: String, displayName: String, transportLabel: String, online: Bool, resolution: String) {
        self.id = id
        self.serial = serial
        self.displayName = displayName
        self.transportLabel = transportLabel
        self.online = online
        self.resolution = resolution
    }
}

/// Parses `adb devices -l` output into structured `AndroidDeviceRow` items.
public enum AdbDeviceListParser {
    public static func parse(_ output: String) -> [AndroidDeviceRow] {
        var rows: [AndroidDeviceRow] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let state = parts[1]
            let online = state == "device"
            var model = serial
            for token in parts.dropFirst(2) {
                if let val = token.split(separator: ":", maxSplits: 1).dropFirst().first,
                   token.hasPrefix("model:") {
                    model = String(val).replacingOccurrences(of: "_", with: " ")
                }
            }
            let isWifi = serial.contains(":") || serial.contains("_adb-tls-connect")
            let transport = online ? (isWifi ? "Wi-Fi" : "USB") : state.capitalized
            rows.append(
                AndroidDeviceRow(
                    id: serial,
                    serial: serial,
                    displayName: model,
                    transportLabel: transport,
                    online: online,
                    resolution: online ? "Auto" : state
                )
            )
        }
        return rows
    }
}

/// Pure deterministic focus router for multi-mirror windows (refocus, close re-resolve, replace).
public struct MirrorSessionRouter: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let sessionId: UInt64
        public let serial: String
        public let displayId: Int
    }

    public private(set) var entries: [Entry] = []
    public private(set) var focusedSessionId: UInt64?

    public init() {}

    public mutating func register(sessionId: UInt64, serial: String, displayId: Int) {
        entries.removeAll { $0.sessionId == sessionId }
        entries.append(Entry(sessionId: sessionId, serial: serial, displayId: displayId))
        focusedSessionId = sessionId
    }

    public mutating func becomeKey(sessionId: UInt64) {
        if entries.contains(where: { $0.sessionId == sessionId }) {
            focusedSessionId = sessionId
        }
    }

    public mutating func close(sessionId: UInt64, keyWindowSessionId: UInt64?) {
        entries.removeAll { $0.sessionId == sessionId }
        if let keyId = keyWindowSessionId, entries.contains(where: { $0.sessionId == keyId }) {
            focusedSessionId = keyId
        } else if focusedSessionId == sessionId || focusedSessionId == nil {
            focusedSessionId = entries.last?.sessionId
        }
    }

    public func sessionIds(forSerial serial: String) -> [UInt64] {
        entries.filter { $0.serial == serial }.map(\.sessionId)
    }

    public var activeSerial: String? {
        guard let fid = focusedSessionId else { return entries.last?.serial }
        return entries.first { $0.sessionId == fid }?.serial ?? entries.last?.serial
    }
}

/// Physical display targeting & PNG integrity checks.
public enum DisplayCaptureHelper {
    public struct DisplayTarget: Equatable, Sendable {
        public let logicalId: Int
        public let physicalId: String

        public init(logicalId: Int, physicalId: String) {
            self.logicalId = logicalId
            self.physicalId = physicalId
        }
    }

    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let pngIendChunk: [UInt8] = [
        0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
    ]

    public static func validatePNG(_ data: Data) -> Bool {
        let minLen = pngSignature.count + pngIendChunk.count
        guard data.count >= minLen else { return false }
        return data.prefix(pngSignature.count).elementsEqual(pngSignature)
            && data.suffix(pngIendChunk.count).elementsEqual(pngIendChunk)
    }

    public static func parsePhysicalDisplays(from dumpsys: String) -> [DisplayTarget] {
        var targets: [DisplayTarget] = []
        for rawLine in dumpsys.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("mBaseDisplayInfo=DisplayInfo{") || line.hasPrefix("DisplayDeviceInfo{") else {
                continue
            }
            guard line.contains("type INTERNAL") || line.contains("uniqueId=\"local:") || line.contains("uniqueId \"local:") else {
                continue
            }
            guard let logicalId = extractInt(after: ["displayId ", "displayId="], in: line),
                  let uniqueId = extractQuoted(after: ["uniqueId=\"", "uniqueId \""], in: line),
                  uniqueId.hasPrefix("local:") else {
                continue
            }
            let physical = String(uniqueId.dropFirst("local:".count))
            guard !physical.isEmpty else { continue }
            if !targets.contains(where: { $0.logicalId == logicalId }) {
                targets.append(DisplayTarget(logicalId: logicalId, physicalId: physical))
            }
        }
        return targets
    }

    public static func screenshotCommand(logicalDisplayId: Int, available: [DisplayTarget]) throws -> [String] {
        if available.count <= 1 && logicalDisplayId == 0 {
            return ["exec-out", "screencap", "-p"]
        }
        guard let target = available.first(where: { $0.logicalId == logicalDisplayId }),
              !target.physicalId.isEmpty else {
            throw AmirrorCoreError.invalidResponse
        }
        return ["exec-out", "screencap", "-p", "-d", target.physicalId]
    }

    private static func extractInt(after needles: [String], in line: String) -> Int? {
        for needle in needles {
            if let r = line.range(of: needle) {
                let digits = line[r.upperBound...].prefix { $0.isASCII && $0.isNumber }
                if let val = Int(digits) { return val }
            }
        }
        return nil
    }

    private static func extractQuoted(after needles: [String], in line: String) -> String? {
        for needle in needles {
            if let r = line.range(of: needle) {
                let rest = line[r.upperBound...]
                if let end = rest.firstIndex(of: "\"") {
                    return String(rest[..<end])
                }
            }
        }
        return nil
    }
}

public struct VirtualDisplayConfig: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let dpi: Int
    public let flexDisplay: Bool
    public let noVdDestroyContent: Bool

    public init(
        width: Int = 1080,
        height: Int = 1920,
        dpi: Int = 420,
        flexDisplay: Bool = false,
        noVdDestroyContent: Bool = true
    ) {
        self.width = width
        self.height = height
        self.dpi = dpi
        self.flexDisplay = flexDisplay
        self.noVdDestroyContent = noVdDestroyContent
    }
}

public enum CameraFacing: String, CaseIterable, Sendable {
    case back
    case front

    public var toggled: CameraFacing {
        self == .back ? .front : .back
    }

    public var displayLabel: String {
        self == .back ? "Back" : "Front"
    }

    public var supportsTorch: Bool {
        self == .back
    }
}

public struct CameraLaunchConfig: Equatable, Sendable {
    public static let defaultSize = "1280x720"
    public static let maxDimension = 8192

    public var facing: CameraFacing
    public var size: String
    public var fps: Int?
    public var torch: Bool
    public var zoom: Float?

    public init(
        facing: CameraFacing = .back,
        size: String = CameraLaunchConfig.defaultSize,
        fps: Int? = nil,
        torch: Bool = false,
        zoom: Float? = nil
    ) {
        self.facing = facing
        self.size = size
        self.fps = fps
        self.torch = facing.supportsTorch && torch
        self.zoom = zoom
    }

    public var normalized: CameraLaunchConfig {
        CameraLaunchConfig(
            facing: facing,
            size: size,
            fps: fps,
            torch: facing.supportsTorch && torch,
            zoom: zoom
        )
    }

    public static func isValidCameraSize(_ size: String) -> Bool {
        let parts = size.split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let wStr = parts[0]
        let hStr = parts[1]
        guard !wStr.isEmpty, !hStr.isEmpty,
              wStr.allSatisfy({ $0.isASCII && $0.isNumber }),
              hStr.allSatisfy({ $0.isASCII && $0.isNumber }),
              let w = Int(wStr), let h = Int(hStr) else {
            return false
        }
        return (1...maxDimension).contains(w) && (1...maxDimension).contains(h)
    }

    public func isValid() -> Bool {
        if !size.isEmpty && !Self.isValidCameraSize(size) {
            return false
        }
        if let fps, !(1...240).contains(fps) {
            return false
        }
        if torch && !facing.supportsTorch {
            return false
        }
        if let zoom, (!zoom.isFinite || zoom <= 0) {
            return false
        }
        return true
    }

    public func toSessionConfigFields() -> [String: Any] {
        var out: [String: Any] = [
            "video_source": "camera",
            "camera_facing": facing.rawValue,
            "camera_torch": facing.supportsTorch && torch,
        ]
        if !size.isEmpty {
            out["camera_size"] = size
        }
        if let fps {
            out["camera_fps"] = fps
        }
        if let zoom, zoom.isFinite, zoom > 0 {
            out["camera_zoom"] = zoom
        }
        return out
    }
}

public struct LaunchableApp: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct AppFavoriteEntry: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let deviceId: String

    public init(id: String, name: String, deviceId: String) {
        self.id = id
        self.name = name
        self.deviceId = deviceId
    }
}

public struct RemoteFileEntry: Identifiable, Hashable, Sendable {
    public var id: String { "\(directory ? "d" : "f"):\(name)" }
    public let name: String
    public let directory: Bool
    public let sizeBytes: Int64?

    public init(name: String, directory: Bool, sizeBytes: Int64? = nil) {
        self.name = name
        self.directory = directory
        self.sizeBytes = sizeBytes
    }
}

public struct FileTransferRow: Identifiable, Hashable, Sendable {
    public let id: String
    public let direction: String
    public let name: String
    public let remoteFolder: String
    public let localPath: String
    public let totalBytes: UInt64
    public let transferredBytes: UInt64
    public let state: String
    public let failureReason: String?

    public var isActive: Bool { state == "queued" || state == "running" }

    public var stateLabel: String {
        switch state {
        case "queued": "Queued"
        case "running": "Running"
        case "completed": "Done"
        case "cancelled": "Cancelled"
        case "failed": failureReason.map { "Failed: \($0)" } ?? "Failed"
        default: state.capitalized
        }
    }
}

public struct TrustedCastEntry: Identifiable, Hashable, Codable, Sendable {
    public var id: String { deviceId }
    public let deviceId: String
    public var name: String
    public var boundAdbDeviceId: String?

    public init(deviceId: String, name: String, boundAdbDeviceId: String? = nil) {
        self.deviceId = deviceId
        self.name = name
        self.boundAdbDeviceId = boundAdbDeviceId
    }
}

public enum SendTextTarget: Equatable, Sendable {
    case mirrorSession(sessionId: UInt64, serial: String, connected: Bool)
    case hubTransient(serial: String)
    case none
}

/// Process-wide quit guard tracking both active Finder `NSFilePromiseProvider` downloads and
/// Rust `FileTransferWorker` `quit_locked` state.
public final class ActiveTransferGuard: @unchecked Sendable {
    public static let shared = ActiveTransferGuard()
    private let lock = NSLock()
    private var promiseDownloads = 0
    private var workerQuitLocked = false

    public init() {}

    public func beginPromiseDownload() {
        lock.lock()
        promiseDownloads += 1
        lock.unlock()
    }

    public func endPromiseDownload() {
        lock.lock()
        promiseDownloads = max(0, promiseDownloads - 1)
        lock.unlock()
    }

    public func setWorkerQuitLocked(_ locked: Bool) {
        lock.lock()
        workerQuitLocked = locked
        lock.unlock()
    }

    public var activePromiseCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return promiseDownloads
    }

    public var hasActiveTransfers: Bool {
        lock.lock()
        defer { lock.unlock() }
        return promiseDownloads > 0 || workerQuitLocked
    }
}

/// Atomic no-overwrite commit using macOS `renamex_np(RENAME_EXCL)` so existing Finder files
/// are never clobbered by drags or pulls.
public enum AtomicFileCommit {
    public static func commitNoOverwrite(tempURL: URL, destinationURL: URL) throws {
        let rc = tempURL.path.withCString { src in
            destinationURL.path.withCString { dst in
                Darwin.renamex_np(src, dst, UInt32(RENAME_EXCL))
            }
        }
        if rc != 0 {
            let code = errno
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [
                    NSLocalizedDescriptionKey: code == EEXIST
                        ? "Destination file already exists: \(destinationURL.lastPathComponent)"
                        : String(cString: strerror(code)),
                ]
            )
        }
    }

    public static func siblingTempURL(for destinationURL: URL) -> URL {
        destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".amirror-drag-\(UUID().uuidString).part")
    }
}

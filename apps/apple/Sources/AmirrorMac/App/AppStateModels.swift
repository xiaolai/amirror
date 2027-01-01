import AmirrorCoreFFI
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

    public init(from core: AmirrorDeviceSnapshotRow) {
        self.init(
            id: core.serial,
            serial: core.serial,
            displayName: core.displayName,
            transportLabel: core.transportLabel,
            online: core.online,
            resolution: core.resolution
        )
    }
}

/// Parses `adb devices -l` output via Rust core `adb_parse_devices`.
public enum AdbDeviceListParser {
    public static func parse(_ output: String, client: AmirrorCoreClient) throws -> [AndroidDeviceRow] {
        try client.parseAdbDevices(stdout: output).map(AndroidDeviceRow.init(from:))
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
        case "queued": SpinaStrings.tr("files_state_queued")
        case "running": SpinaStrings.tr("files_state_running")
        case "completed": SpinaStrings.tr("files_state_completed")
        case "cancelled": SpinaStrings.tr("files_state_cancelled")
        case "failed": failureReason.map { SpinaStrings.tr("files_state_failed_fmt").replacingOccurrences(of: "{reason}", with: $0) } ?? SpinaStrings.tr("files_state_failed")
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
    private var lastWorkerRev: UInt64 = 0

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

    public func setWorkerQuitLocked(_ locked: Bool, rev: UInt64? = nil) {
        lock.lock()
        if let rev {
            if rev >= lastWorkerRev {
                lastWorkerRev = rev
                workerQuitLocked = locked
            }
        } else {
            workerQuitLocked = locked
        }
        lock.unlock()
    }

    public func resetWorkerQuitLockedForTesting() {
        lock.lock()
        workerQuitLocked = false
        lastWorkerRev = 0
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

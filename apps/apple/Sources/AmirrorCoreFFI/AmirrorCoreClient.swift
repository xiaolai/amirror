import CAmirrorCore
import Darwin
import Foundation
import SpinaGenerated

public enum ColorMatrixTag: UInt8, Sendable, Equatable {
    case bt601 = 0
    case bt709 = 1
    case bt2020 = 2
}

public struct VideoColorSpaceTag: Sendable, Equatable {
    public let matrix: ColorMatrixTag
    public let fullRange: Bool

    public init(matrix: ColorMatrixTag = .bt709, fullRange: Bool = false) {
        self.matrix = matrix
        self.fullRange = fullRange
    }

    public init(rawMatrix: UInt8, rawRange: UInt8) {
        self.matrix = ColorMatrixTag(rawValue: rawMatrix) ?? .bt709
        self.fullRange = rawRange != 0
    }
}

public struct VideoPacketMeta: Sendable, Equatable {
    public let sessionId: UInt64
    public let ptsUs: UInt64
    public let frameSeq: UInt64
    public let width: Int
    public let height: Int
    public let cropLeft: Int
    public let cropTop: Int
    public let cropRight: Int
    public let cropBottom: Int
    public let codec: UInt8
    public let flags: UInt8
    public let colorSpace: VideoColorSpaceTag

    public init(
        sessionId: UInt64,
        ptsUs: UInt64,
        frameSeq: UInt64,
        width: Int,
        height: Int,
        cropLeft: Int,
        cropTop: Int,
        cropRight: Int,
        cropBottom: Int,
        codec: UInt8,
        flags: UInt8,
        colorSpace: VideoColorSpaceTag
    ) {
        self.sessionId = sessionId
        self.ptsUs = ptsUs
        self.frameSeq = frameSeq
        self.width = width
        self.height = height
        self.cropLeft = cropLeft
        self.cropTop = cropTop
        self.cropRight = cropRight
        self.cropBottom = cropBottom
        self.codec = codec
        self.flags = flags
        self.colorSpace = colorSpace
    }

    public var isConfig: Bool { (flags & UInt8(AMIRROR_VIDEO_FLAG_CONFIG.rawValue)) != 0 }
    public var isKeyframe: Bool { (flags & UInt8(AMIRROR_VIDEO_FLAG_KEYFRAME.rawValue)) != 0 }
    public var isHevc: Bool { codec == UInt8(AMIRROR_CODEC_HEVC.rawValue) }
    public var isJpeg: Bool { codec == UInt8(AMIRROR_CODEC_JPEG.rawValue) }
    public var castControlAllowed: Bool { (flags & UInt8(AMIRROR_VIDEO_FLAG_CAST_CONTROL.rawValue)) != 0 }
}

public enum AmirrorCoreError: Error, Equatable, Sendable {
    case libraryNotFound
    case missingSymbol(String)
    case abiMismatch(expected: UInt32, actual: UInt32)
    case callFailed(Int32)
    case invalidResponse
}

public final class AmirrorCoreClient: @unchecked Sendable {
    public enum StatusEvent: UInt32, Sendable {
        case connecting = 0
        case connected = 1
        case clipboard = 2
        case noData = 3
        case undecodable = 4
        case teardownError = 5
        case audioUnsupported = 6
        case disconnected = 7
        case recordingSaved = 8
        case recordingPartial = 9
        case recordingCorrupt = 10
        case reconnecting = 11
    }

    public static let protocolSchemaVersion: UInt32 = AmirrorProtocolContract.schemaVersion
    public static let allDirtyMask: AmirrorDirtyMask = .all

    public struct AdbExecResult: Sendable {
        public let ok: Bool
        public let status: Int32?
        public let stdout: Data
        public let stderr: Data
        public let stdoutTruncated: Bool
        public let stderrTruncated: Bool
        public let error: String?

        public init(
            ok: Bool,
            status: Int32?,
            stdout: Data,
            stderr: Data,
            stdoutTruncated: Bool = false,
            stderrTruncated: Bool = false,
            error: String? = nil
        ) {
            self.ok = ok
            self.status = status
            self.stdout = stdout
            self.stderr = stderr
            self.stdoutTruncated = stdoutTruncated
            self.stderrTruncated = stderrTruncated
            self.error = error
        }
    }

    public struct CoreOpError: Error, LocalizedError, Equatable, Sendable {
        public let message: String

        public init(_ message: String) {
            self.message = message
        }

        public var errorDescription: String? { message }
    }

    public enum WifiConnectStatus: String, Sendable, Decodable {
        case connected
        case unauthorized
        case failed
    }

    public struct WifiConnectResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let status: WifiConnectStatus
        public let endpoint: String
        public let message: String
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32

        private enum CodingKeys: String, CodingKey {
            case ok
            case status
            case endpoint
            case message
            case stdout
            case stderr
            case exitCode = "exit_code"
        }
    }

    public struct WifiPairResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let endpoint: String
        public let message: String
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32

        private enum CodingKeys: String, CodingKey {
            case ok
            case endpoint
            case message
            case stdout
            case stderr
            case exitCode = "exit_code"
        }
    }

    public struct WifiTcpipResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let serial: String
        public let port: UInt16
        public let message: String
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32

        private enum CodingKeys: String, CodingKey {
            case ok
            case serial
            case port
            case message
            case stdout
            case stderr
            case exitCode = "exit_code"
        }
    }

    public struct OpenUrlResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let serial: String
        public let url: String
        public let message: String
        public let stdout: String
        public let stderr: String
        public let exitCode: Int32

        private enum CodingKeys: String, CodingKey {
            case ok
            case serial
            case url
            case message
            case stdout
            case stderr
            case exitCode = "exit_code"
        }
    }

    public struct CoreGlobalPrefs: Equatable, Sendable, Codable {
        public var keepRunningInTray: Bool?
        public var lastWifiAdbEndpoint: String?
        public var savedWifiEndpoints: [AmirrorSavedWifiEndpoint]
        public var notifyAllowedApps: [String: [String]]
        public var appFavorites: [String: [String]]
        public var notificationsEnabled: Bool?
        public var notificationRepliesEnabled: Bool?
        public var trackpadGesturesEnabled: Bool?

        private enum CodingKeys: String, CodingKey {
            case keepRunningInTray = "keep_running_in_tray"
            case lastWifiAdbEndpoint = "last_wifi_adb_endpoint"
            case savedWifiEndpoints = "saved_wifi_endpoints"
            case notifyAllowedApps = "notify_allowed_apps"
            case appFavorites = "app_favorites"
            case notificationsEnabled = "notifications_enabled"
            case notificationRepliesEnabled = "notification_replies_enabled"
            case trackpadGesturesEnabled = "trackpad_gestures_enabled"
        }

        public init(
            keepRunningInTray: Bool? = nil,
            lastWifiAdbEndpoint: String? = nil,
            savedWifiEndpoints: [AmirrorSavedWifiEndpoint] = [],
            notifyAllowedApps: [String: [String]] = [:],
            appFavorites: [String: [String]] = [:],
            notificationsEnabled: Bool? = nil,
            notificationRepliesEnabled: Bool? = nil,
            trackpadGesturesEnabled: Bool? = nil
        ) {
            self.keepRunningInTray = keepRunningInTray
            self.lastWifiAdbEndpoint = lastWifiAdbEndpoint
            self.savedWifiEndpoints = savedWifiEndpoints
            self.notifyAllowedApps = notifyAllowedApps
            self.appFavorites = appFavorites
            self.notificationsEnabled = notificationsEnabled
            self.notificationRepliesEnabled = notificationRepliesEnabled
            self.trackpadGesturesEnabled = trackpadGesturesEnabled
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            keepRunningInTray = try c.decodeIfPresent(Bool.self, forKey: .keepRunningInTray)
            lastWifiAdbEndpoint = try c.decodeIfPresent(String.self, forKey: .lastWifiAdbEndpoint)
            savedWifiEndpoints = try c.decodeIfPresent([AmirrorSavedWifiEndpoint].self, forKey: .savedWifiEndpoints) ?? []
            notifyAllowedApps = try c.decodeIfPresent([String: [String]].self, forKey: .notifyAllowedApps) ?? [:]
            appFavorites = try c.decodeIfPresent([String: [String]].self, forKey: .appFavorites) ?? [:]
            notificationsEnabled = try c.decodeIfPresent(Bool.self, forKey: .notificationsEnabled)
            notificationRepliesEnabled = try c.decodeIfPresent(Bool.self, forKey: .notificationRepliesEnabled)
            trackpadGesturesEnabled = try c.decodeIfPresent(Bool.self, forKey: .trackpadGesturesEnabled)
        }
    }

    public struct CoreDeviceProfile: Equatable, Sendable, Codable {
        public var mirrorVideoQuality: String
        public var mirrorFps: Int
        public var mirrorAudioEnabled: Bool
        public var mirrorDisplayId: Int
        public var mirrorAutoReconnect: Bool
        public var mirrorClipboardSyncMode: String
        public var mirrorKeepPhoneScreenAwake: Bool
        public var mirrorWindowZoom: Double?
        public var mirrorVideoCodec: String?
        public var mirrorAudioSource: String?
        public var mirrorAudioDup: Bool?
        public var mirrorDirectHidMode: Bool?
        public var mirrorAutoScreenOff: Bool?
        public var mirrorPowerOffOnClose: Bool?
        public var mirrorWindowMuted: Bool?
        public var mirrorWindowVolume: Double?

        private enum CodingKeys: String, CodingKey {
            case mirrorVideoQuality = "mirror_video_quality"
            case mirrorFps = "mirror_fps"
            case mirrorAudioEnabled = "mirror_audio_enabled"
            case mirrorDisplayId = "mirror_display_id"
            case mirrorAutoReconnect = "mirror_auto_reconnect"
            case mirrorClipboardSyncMode = "mirror_clipboard_sync_mode"
            case mirrorKeepPhoneScreenAwake = "mirror_keep_phone_screen_awake"
            case mirrorWindowZoom = "mirror_window_zoom"
            case mirrorVideoCodec = "mirror_video_codec"
            case mirrorAudioSource = "mirror_audio_source"
            case mirrorAudioDup = "mirror_audio_dup"
            case mirrorDirectHidMode = "mirror_direct_hid_mode"
            case mirrorAutoScreenOff = "mirror_auto_screen_off"
            case mirrorPowerOffOnClose = "mirror_power_off_on_close"
            case mirrorWindowMuted = "mirror_window_muted"
            case mirrorWindowVolume = "mirror_window_volume"
        }

        public init(
            mirrorVideoQuality: String,
            mirrorFps: Int,
            mirrorAudioEnabled: Bool,
            mirrorDisplayId: Int = 0,
            mirrorAutoReconnect: Bool,
            mirrorClipboardSyncMode: String,
            mirrorKeepPhoneScreenAwake: Bool,
            mirrorWindowZoom: Double? = nil,
            mirrorVideoCodec: String? = nil,
            mirrorAudioSource: String? = nil,
            mirrorAudioDup: Bool? = nil,
            mirrorDirectHidMode: Bool? = nil,
            mirrorAutoScreenOff: Bool? = nil,
            mirrorPowerOffOnClose: Bool? = nil,
            mirrorWindowMuted: Bool? = nil,
            mirrorWindowVolume: Double? = nil
        ) {
            self.mirrorVideoQuality = mirrorVideoQuality
            self.mirrorFps = mirrorFps
            self.mirrorAudioEnabled = mirrorAudioEnabled
            self.mirrorDisplayId = mirrorDisplayId
            self.mirrorAutoReconnect = mirrorAutoReconnect
            self.mirrorClipboardSyncMode = mirrorClipboardSyncMode
            self.mirrorKeepPhoneScreenAwake = mirrorKeepPhoneScreenAwake
            self.mirrorWindowZoom = mirrorWindowZoom
            self.mirrorVideoCodec = mirrorVideoCodec
            self.mirrorAudioSource = mirrorAudioSource
            self.mirrorAudioDup = mirrorAudioDup
            self.mirrorDirectHidMode = mirrorDirectHidMode
            self.mirrorAutoScreenOff = mirrorAutoScreenOff
            self.mirrorPowerOffOnClose = mirrorPowerOffOnClose
            self.mirrorWindowMuted = mirrorWindowMuted
            self.mirrorWindowVolume = mirrorWindowVolume
        }
    }

    public struct CorePrefsSnapshot: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let schemaVersion: Int?
        public let global: CoreGlobalPrefs
        public let profiles: [String: CoreDeviceProfile]
        private enum CodingKeys: String, CodingKey {
            case ok, global, profiles
            case schemaVersion = "schema_version"
        }
    }

    public struct CorePrefsMigrationResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let schemaVersion: Int?
        public let global: CoreGlobalPrefs?
        public let globalMerged: Bool?
        public let migratedProfiles: Int?
        public let skippedProfiles: Int?
        public let rejectedProfiles: Int?
        public let error: String?
        private enum CodingKeys: String, CodingKey {
            case ok, global, error
            case schemaVersion = "schema_version"
            case globalMerged = "global_merged"
            case migratedProfiles = "migrated_profiles"
            case skippedProfiles = "skipped_profiles"
            case rejectedProfiles = "rejected_profiles"
        }
    }

    public struct SessionFocusResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let focusedSessionId: UInt64?
        public let activeSerial: String?
        public let sessionIds: [UInt64]
        public let sessions: [AmirrorSessionSnapshotRow]
        private enum CodingKeys: String, CodingKey {
            case ok, sessions
            case focusedSessionId = "focused_session_id"
            case activeSerial = "active_serial"
            case sessionIds = "session_ids"
        }
    }

    public struct CorePrefsSetResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let global: CoreGlobalPrefs?
        public let profile: CoreDeviceProfile?
        public let error: String?
    }

    public struct AudioSubmixStatusResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let found: Bool
        public let muted: Bool?
        public let min: Int?
        public let max: Int?
        public let speakerVolume: Int?
        public let remoteSubmixVolume: Int?
        public let shouldAttemptUnmute: Bool?
        public let isRemoteSubmixZero: Bool?, isRemoteSubmixLow: Bool?
        public let warning: String?
        public let exitCode: Int32?
        public let error: String?

        private enum CodingKeys: String, CodingKey {
            case ok, found, muted, min, max, warning, error
            case speakerVolume = "speaker_volume"
            case remoteSubmixVolume = "remote_submix_volume"
            case shouldAttemptUnmute = "should_attempt_unmute"
            case isRemoteSubmixZero = "is_remote_submix_zero", isRemoteSubmixLow = "is_remote_submix_low"
            case exitCode = "exit_code"
        }
    }

    public struct UnmuteRemoteSubmixResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let found: Bool?
        public let cancelled: Bool?
        public let unmuteAttempted: Bool?
        public let unmuted: Bool
        public let muted: Bool?
        public let min: Int?
        public let max: Int?
        public let speakerVolume: Int?
        public let remoteSubmixVolume: Int?
        public let shouldAttemptUnmute: Bool?
        public let isRemoteSubmixZero: Bool?, isRemoteSubmixLow: Bool?
        public let warning: String?
        public let exitCode: Int32?
        public let error: String?

        private enum CodingKeys: String, CodingKey {
            case ok, found, cancelled, unmuted, muted, min, max, warning, error
            case unmuteAttempted = "unmute_attempted"
            case speakerVolume = "speaker_volume"
            case remoteSubmixVolume = "remote_submix_volume"
            case shouldAttemptUnmute = "should_attempt_unmute"
            case isRemoteSubmixZero = "is_remote_submix_zero", isRemoteSubmixLow = "is_remote_submix_low"
            case exitCode = "exit_code"
        }
    }

    public struct RecordingStatusResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let found: Bool
        public let active: Bool
        public let recordingId: UInt64
        public let lastFinalizedId: UInt64
        public let lastEvent: UInt32?
        public let lastMessage: String?

        public init(
            ok: Bool,
            found: Bool,
            active: Bool,
            recordingId: UInt64,
            lastFinalizedId: UInt64,
            lastEvent: UInt32? = nil,
            lastMessage: String? = nil
        ) {
            self.ok = ok
            self.found = found
            self.active = active
            self.recordingId = recordingId
            self.lastFinalizedId = lastFinalizedId
            self.lastEvent = lastEvent
            self.lastMessage = lastMessage
        }

        private enum CodingKeys: String, CodingKey {
            case ok, found, active
            case recordingId = "recording_id"
            case lastFinalizedId = "last_finalized_id"
            case lastEvent = "last_event"
            case lastMessage = "last_message"
        }
    }

    public struct ClipWireEncodeResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let type: UInt8?
        public let len: Int?
        public let frameB64: String?
        public let error: String?

        public var frameData: Data? {
            frameB64.flatMap { Data(base64Encoded: $0) }
        }

        private enum CodingKeys: String, CodingKey {
            case ok, type, len, error
            case frameB64 = "frame_b64"
        }
    }

    public struct ClipWireDecodeResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let type: UInt8?
        public let len: Int?
        public let consumed: Int?
        public let payloadB64: String?
        public let text: String?
        public let ackOk: Bool?
        public let error: String?

        public var payloadData: Data? {
            payloadB64.flatMap { Data(base64Encoded: $0) }
        }

        private enum CodingKeys: String, CodingKey {
            case ok, type, len, consumed, text, error
            case payloadB64 = "payload_b64"
            case ackOk = "ack_ok"
        }
    }

    public struct ClipAgentStatus: Equatable, Sendable, Decodable {
        public let active: Bool
        public let stopped: Bool
        public let serial: String
        public let socketName: String
        public let localPort: UInt16
        public let allowImages: Bool
        public let ackCount: UInt64
        public let lastAckOk: Bool?
        public let queuedEvents: Int
        public let droppedEvents: UInt64
        public let lastError: String?

        private enum CodingKeys: String, CodingKey {
            case active, stopped, serial
            case socketName = "socket_name"
            case localPort = "local_port"
            case allowImages = "allow_images"
            case ackCount = "ack_count"
            case lastAckOk = "last_ack_ok"
            case queuedEvents = "queued_events"
            case droppedEvents = "dropped_events"
            case lastError = "last_error"
        }
    }

    public struct ClipAgentStartResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let aborted: Bool?
        public let gen: UInt64?
        public let epoch: UInt64?
        public let status: ClipAgentStatus?
        public let error: String?
    }

    public struct ClipAgentStopResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let stoppedCount: Int
        public let stale: Bool?

        private enum CodingKeys: String, CodingKey {
            case ok, stale
            case stoppedCount = "stopped_count"
        }
    }

    public struct ClipAgentStatusResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let active: Bool?
        public let status: ClipAgentStatus?
        public let sessions: [ClipAgentStatus]?
    }

    public struct ClipAgentOpResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let error: String?
    }

    public enum ClipAgentEvent: Equatable, Sendable {
        case text(String)
        case imagePng(Data)
        case uriClip(String)
    }

    public struct ClipAgentPollResult: Equatable, Sendable {
        public let ok: Bool
        public let events: [ClipAgentEvent]
        public let active: Bool
        public let droppedEvents: UInt64
        public let error: String?

        public init(
            ok: Bool,
            events: [ClipAgentEvent],
            active: Bool,
            droppedEvents: UInt64,
            error: String? = nil
        ) {
            self.ok = ok
            self.events = events
            self.active = active
            self.droppedEvents = droppedEvents
            self.error = error
        }
    }

    public struct DeviceEnableWifiResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let status: String
        public let endpoint: String?
        public let hardwareSerial: String?
        public let attempts: UInt64
        public let message: String

        private enum CodingKeys: String, CodingKey {
            case ok, status, endpoint, attempts, message
            case hardwareSerial = "hardware_serial"
        }
    }

    public struct LaunchRouteEvalResult: Equatable, Sendable, Decodable {
        public let ok: Bool
        public let kind: String
        public let serial: String?
        public let suppressed: Bool
        public let distinctCount: Int

        private enum CodingKeys: String, CodingKey {
            case ok, kind, serial, suppressed
            case distinctCount = "distinct_count"
        }
    }

    public struct SnapshotDevicesSliceResult: Sendable {
        public let stateRev: UInt64
        public let dirtyMask: UInt64
        public let devices: AmirrorDevicesSlice
    }

    private final class EffectWakeupBox: @unchecked Sendable {
        let handler: @Sendable (UInt64, UInt64) -> Void
        init(_ handler: @escaping @Sendable (UInt64, UInt64) -> Void) {
            self.handler = handler
        }
    }

    private static let effectWakeupTrampoline: amirror_effect_wakeup_t = { rev, mask, userData in
        guard let userData else { return }
        let box = Unmanaged<EffectWakeupBox>.fromOpaque(userData).takeUnretainedValue()
        box.handler(rev, mask)
    }

    private typealias AbiVersionFn = @convention(c) () -> UInt32
    private typealias OpenFn = @convention(c) (
        UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<UnsafeMutableRawPointer?>?, UnsafeMutablePointer<SpinaBuf>?
    ) -> Int32
    private typealias DispatchFn = @convention(c) (
        UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int, UnsafeMutablePointer<SpinaBuf>?
    ) -> Int32
    private typealias SnapshotFn = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutablePointer<SpinaBuf>?) -> Int32
    private typealias PollEffectsFn = @convention(c) (UnsafeMutableRawPointer?, UInt32, UnsafeMutablePointer<SpinaBuf>?) -> Int32
    private typealias CloseFn = @convention(c) (UnsafeMutableRawPointer?) -> Void
    private typealias FreeBufFn = @convention(c) (SpinaBuf) -> Void
    private typealias AudioReadFn = @convention(c) (UInt64, UnsafeMutablePointer<Float>?, UInt32) -> UInt32
    private typealias AudioSetGainFn = @convention(c) (UInt64, Float) -> Int32
    private typealias AudioSetMutedFn = @convention(c) (UInt64, UInt8) -> Int32
    private typealias SetVideoCbFn = @convention(c) (UInt64, amirror_video_callback_t?, UnsafeMutableRawPointer?) -> Int32
    private typealias SetStatusCbFn = @convention(c) (UInt64, amirror_status_callback_t?, UnsafeMutableRawPointer?) -> Int32
    private typealias SetEffectWakeupFn = @convention(c) (UInt64, amirror_effect_wakeup_t?, UnsafeMutableRawPointer?) -> Int32
    private typealias SendInputFn = @convention(c) (UnsafePointer<amirror_input_event_t>?) -> Int32
    private typealias SessionStartFn = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias SessionStopFn = @convention(c) (UInt64) -> Int32
    private typealias ScreenPowerFn = @convention(c) (UInt64, UInt8) -> Int32
    private typealias RecStartFn = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias RecStopFn = @convention(c) (UInt64) -> Int32
    private typealias SetClipFn = @convention(c) (UInt64, UInt64, UInt8, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias SetClipPrivacyFn = @convention(c) (UInt64, UInt32, UInt8) -> Int32
    private typealias GetClipFn = @convention(c) (UInt64, UInt8) -> Int32
    private typealias InjectTextFn = @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Int32
    private typealias KeyboardModeFn = @convention(c) (UInt64) -> Int32
    private typealias NotifyFrameDecodedFn = @convention(c) (UInt64) -> Int32
    private typealias SessionAllocFn = @convention(c) (UInt64) -> UInt64
    private typealias SessionReleaseFn = @convention(c) (UInt64) -> Int32
    private typealias ParseActiveDisplayFn = @convention(c) (UnsafePointer<UInt8>?, Int) -> Int32

    private var dylib: UnsafeMutableRawPointer?
    private let fnOpen: OpenFn
    private let fnDispatch: DispatchFn
    private let fnSnapshot: SnapshotFn
    private let fnPollEffects: PollEffectsFn
    private let fnClose: CloseFn
    private let fnFreeBuf: FreeBufFn
    private let fnAudioRead: AudioReadFn
    private let fnAudioSetGain: AudioSetGainFn
    private let fnAudioSetMuted: AudioSetMutedFn
    private let fnSetVideoCb: SetVideoCbFn
    private let fnSetStatusCb: SetStatusCbFn
    private let fnSetEffectWakeup: SetEffectWakeupFn
    private var effectWakeupBox: EffectWakeupBox?
    private let fnSendInput: SendInputFn
    private let fnSessionStart: SessionStartFn
    private let fnSessionStop: SessionStopFn
    private let fnScreenPower: ScreenPowerFn
    private let fnRecStart: RecStartFn
    private let fnRecStop: RecStopFn
    private let fnSetClip: SetClipFn
    private let fnSetClipPrivacy: SetClipPrivacyFn
    private let fnGetClip: GetClipFn
    private let fnInjectText: InjectTextFn
    private let fnKeyboardMode: KeyboardModeFn
    private let fnNotifyFrameDecoded: NotifyFrameDecodedFn
    private let fnSessionAlloc: SessionAllocFn
    private let fnSessionRelease: SessionReleaseFn
    private let fnParseActiveDisplay: ParseActiveDisplayFn

    public let kernelAbiVersion: UInt32
    public let mediaAbiVersion: UInt32
    public let profilePath: String?
    public private(set) var handle: UnsafeMutableRawPointer?
    public private(set) var sessionId: UInt64 = 0

    public static func defaultSearchPaths() -> [String] {
        var candidates: [String] = []
        if let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"], !env.isEmpty {
            candidates.append(env)
        }
        if let fw = Bundle.main.privateFrameworksURL {
            candidates.append(fw.appendingPathComponent("libamirror_core.dylib").path)
        }
        let execDir = URL(fileURLWithPath: CommandLine.arguments.first ?? ".").deletingLastPathComponent()
        candidates.append(execDir.appendingPathComponent("libamirror_core.dylib").path)
        candidates.append(execDir.appendingPathComponent("../Frameworks/libamirror_core.dylib").path)
        let cwd = FileManager.default.currentDirectoryPath
        candidates.append("\(cwd)/target/release/libamirror_core.dylib")
        candidates.append("\(cwd)/target/debug/libamirror_core.dylib")
        candidates.append("\(cwd)/../../target/release/libamirror_core.dylib")
        candidates.append("\(cwd)/../../target/debug/libamirror_core.dylib")
        return candidates
    }

    public init(libraryPath: String? = nil, profilePath: String? = nil) throws {
        let normalizedProfilePath = profilePath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveProfilePath = (normalizedProfilePath?.isEmpty == false) ? normalizedProfilePath : nil
        let openCfgData: Data? = try effectiveProfilePath.map { path in
            try JSONSerialization.data(withJSONObject: ["profile_path": path])
        }
        let paths = libraryPath.map { [$0] } ?? Self.defaultSearchPaths()
        var loaded: UnsafeMutableRawPointer?
        for path in paths where FileManager.default.fileExists(atPath: path) {
            if let h = dlopen(path, RTLD_NOW | RTLD_LOCAL) {
                loaded = h
                break
            }
        }
        guard let rawDylib = loaded else { throw AmirrorCoreError.libraryNotFound }
        // Keep `self.dylib = nil` until every stored property is initialized; Swift does NOT run
        // `deinit` for throws before initialization completes, so local `dlclose(rawDylib)` closes
        // exactly once on pre-init errors, and `closeDylib()` closes once post-init!
        func sym<T>(_ name: String, as type: T.Type) throws -> T {
            guard let ptr = dlsym(rawDylib, name) else {
                dlclose(rawDylib)
                throw AmirrorCoreError.missingSymbol(name)
            }
            return unsafeBitCast(ptr, to: T.self)
        }

        let fnKernelAbi = try sym("spina_kernel_abi_version", as: AbiVersionFn.self)
        let fnMediaAbi = try sym("amirror_media_abi_version", as: AbiVersionFn.self)
        let kAbi = fnKernelAbi()
        let mAbi = fnMediaAbi()
        let expectedKernelAbi = SpinaKernelBridge.expectedAbiVersion
        guard SpinaKernelBridge.verifyAbiVersion(kAbi) else {
            dlclose(rawDylib)
            throw AmirrorCoreError.abiMismatch(expected: expectedKernelAbi, actual: kAbi)
        }
        guard mAbi == UInt32(AMIRROR_MEDIA_ABI_VERSION) else {
            dlclose(rawDylib)
            throw AmirrorCoreError.abiMismatch(expected: UInt32(AMIRROR_MEDIA_ABI_VERSION), actual: mAbi)
        }
        self.kernelAbiVersion = kAbi
        self.mediaAbiVersion = mAbi

        self.fnOpen = try sym("spina_kernel_open", as: OpenFn.self)
        self.fnDispatch = try sym("spina_kernel_dispatch", as: DispatchFn.self)
        self.fnSnapshot = try sym("spina_kernel_snapshot", as: SnapshotFn.self)
        self.fnPollEffects = try sym("spina_kernel_poll_effects", as: PollEffectsFn.self)
        self.fnClose = try sym("spina_kernel_close", as: CloseFn.self)
        self.fnFreeBuf = try sym("spina_buf_free", as: FreeBufFn.self)
        self.fnAudioRead = try sym("amirror_audio_read", as: AudioReadFn.self)
        self.fnAudioSetGain = try sym("amirror_audio_set_gain", as: AudioSetGainFn.self)
        self.fnAudioSetMuted = try sym("amirror_audio_set_muted", as: AudioSetMutedFn.self)
        self.fnSetVideoCb = try sym("amirror_set_video_callback", as: SetVideoCbFn.self)
        self.fnSetStatusCb = try sym("amirror_set_status_callback", as: SetStatusCbFn.self)
        self.fnSetEffectWakeup = try sym("amirror_set_effect_wakeup", as: SetEffectWakeupFn.self)
        self.fnSendInput = try sym("amirror_send_input", as: SendInputFn.self)
        self.fnSessionStart = try sym("amirror_session_start", as: SessionStartFn.self)
        self.fnSessionStop = try sym("amirror_session_stop", as: SessionStopFn.self)
        self.fnScreenPower = try sym("amirror_session_set_screen_power", as: ScreenPowerFn.self)
        self.fnRecStart = try sym("amirror_session_start_recording", as: RecStartFn.self)
        self.fnRecStop = try sym("amirror_session_stop_recording", as: RecStopFn.self)
        self.fnSetClip = try sym("amirror_session_set_clipboard", as: SetClipFn.self)
        self.fnSetClipPrivacy = try sym("amirror_session_set_clipboard_privacy", as: SetClipPrivacyFn.self)
        self.fnGetClip = try sym("amirror_session_get_clipboard", as: GetClipFn.self)
        self.fnInjectText = try sym("amirror_session_inject_text", as: InjectTextFn.self)
        self.fnKeyboardMode = try sym("amirror_session_keyboard_mode", as: KeyboardModeFn.self)
        self.fnNotifyFrameDecoded = try sym("amirror_session_notify_frame_decoded", as: NotifyFrameDecodedFn.self)
        self.fnSessionAlloc = try sym("amirror_session_alloc", as: SessionAllocFn.self)
        self.fnSessionRelease = try sym("amirror_session_release", as: SessionReleaseFn.self)
        self.fnParseActiveDisplay = try sym("amirror_parse_active_display", as: ParseActiveDisplayFn.self)
        self.profilePath = effectiveProfilePath
        self.dylib = rawDylib

        var outHandle: UnsafeMutableRawPointer?
        var outBuf = SpinaBuf(ptr: nil, len: 0, cap: 0)
        let rc: Int32
        if let openCfgData {
            rc = openCfgData.withUnsafeBytes { raw in
                fnOpen(raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &outHandle, &outBuf)
            }
        } else {
            rc = fnOpen(nil, 0, &outHandle, &outBuf)
        }
        guard rc == 0, let rawHandle = outHandle else {
            // Free Rust-allocated buffer BEFORE closing dylib, and nil `self.dylib` so `deinit` never double-closes!
            fnFreeBuf(outBuf)
            closeDylib()
            throw AmirrorCoreError.callFailed(rc)
        }
        defer { fnFreeBuf(outBuf) }
        self.handle = rawHandle
        if let ptr = outBuf.ptr, outBuf.len > 0 {
            let data = Data(bytes: ptr, count: outBuf.len)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let sid = obj["session_id"] as? NSNumber {
                self.sessionId = sid.uint64Value
            }
        }
    }

    private func closeDylib() {
        if let d = dylib {
            dylib = nil
            dlclose(d)
        }
    }

    deinit {
        if sessionId != 0 {
            let old = effectWakeupBox
            _ = fnSetEffectWakeup(sessionId, nil, nil)
            effectWakeupBox = nil
            withExtendedLifetime(old) {}
        }
        if let h = handle {
            handle = nil
            fnClose(h)
        }
        closeDylib()
    }

    @discardableResult
    public func setEffectWakeup(_ handler: (@Sendable (UInt64, UInt64) -> Void)?) -> Int32 {
        guard sessionId != 0 else { return -3 }
        let old = effectWakeupBox
        guard let handler else {
            let rc = fnSetEffectWakeup(sessionId, nil, nil)
            if rc == 0 {
                effectWakeupBox = nil
                withExtendedLifetime(old) {}
            }
            return rc
        }
        let next = EffectWakeupBox(handler)
        let ptr = Unmanaged.passUnretained(next).toOpaque()
        let rc = fnSetEffectWakeup(sessionId, Self.effectWakeupTrampoline, ptr)
        if rc == 0 {
            effectWakeupBox = next
            withExtendedLifetime(old) {}
        }
        return rc
    }

    public func snapshotDevicesSlice(clear: Bool = true) throws -> SnapshotDevicesSliceResult {
        struct RawSlice: Decodable {
            let devices: AmirrorDevicesSlice
        }
        struct Response: Decodable {
            let ok: Bool
            let stateRev: UInt64
            let dirtyMask: UInt64
            let slices: RawSlice
            private enum CodingKeys: String, CodingKey {
                case ok, slices
                case stateRev = "state_rev"
                case dirtyMask = "dirty_mask"
            }
        }
        let decoded = try decode(Response.self, from: [
            "op": AmirrorDispatchOp.snapshotSlice,
            "mask": AmirrorDirtyMask.devices.rawValue,
            "clear": clear,
        ])
        guard decoded.ok else { throw AmirrorCoreError.invalidResponse }
        return SnapshotDevicesSliceResult(stateRev: decoded.stateRev, dirtyMask: decoded.dirtyMask, devices: decoded.slices.devices)
    }

    public func snapshotSlices(mask: AmirrorDirtyMask, clear: Bool = true) throws -> [String: Any]? {
        try snapshotSlicesWithMask(mask: mask, clear: clear)?.slices
    }

    public func snapshotSlicesWithMask(mask: AmirrorDirtyMask, clear: Bool = true) throws -> (slices: [String: Any], clearedMask: UInt64, stateRev: UInt64)? {
        let data = try dispatchJSON([
            "op": AmirrorDispatchOp.snapshotSlice,
            "mask": mask.rawValue,
            "clear": clear,
        ])
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let slices = obj["slices"] as? [String: Any] else { return nil }
        let cleared = (obj["cleared_mask"] as? NSNumber)?.uint64Value ?? 0
        let rev = (obj["state_rev"] as? NSNumber)?.uint64Value ?? 0
        return (slices, cleared, rev)
    }

    public func pollEffects(maxItems: UInt32 = 32) -> [[String: Any]] {
        guard let h = handle else { return [] }
        var out = SpinaBuf(ptr: nil, len: 0, cap: 0)
        let rc = fnPollEffects(h, maxItems, &out)
        defer { fnFreeBuf(out) }
        guard rc == 0, let p = out.ptr, out.len > 0 else { return [] }
        let data = Data(bytes: p, count: out.len)
        return (try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]) ?? []
    }

    public func deviceRefresh(
        adbPath: String,
        port: UInt16 = 5037,
        timeoutMs: UInt64 = 5_000,
        enrichSerial: Bool = false,
        enrichBattery: Bool = false
    ) throws -> (ok: Bool, slice: AmirrorDevicesSlice) {
        let data = try dispatchJSON([
            "op": AmirrorDispatchOp.deviceRefresh,
            "adb_path": adbPath,
            "port": Int(port),
            "timeout_ms": timeoutMs,
            "enrich_serial": enrichSerial,
            "enrich_battery": enrichBattery,
        ])
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let ok = obj?["ok"] as? Bool ?? false
        let slice = try JSONDecoder().decode(AmirrorDevicesSlice.self, from: data)
        return (ok, slice)
    }

    public func deviceStartTracking(
        adbPath: String,
        port: UInt16 = 5037,
        batteryPollSecs: UInt64 = 30
    ) throws {
        _ = try dispatchJSON([
            "op": AmirrorDispatchOp.deviceStartTracking,
            "adb_path": adbPath,
            "port": Int(port),
            "battery_poll_secs": batteryPollSecs,
        ])
    }

    public func deviceStopTracking() throws {
        _ = try dispatchJSON(["op": AmirrorDispatchOp.deviceStopTracking])
    }

    public func deviceSelect(serial: String?) throws {
        var payload: [String: Any] = ["op": AmirrorDispatchOp.deviceSelect]
        if let serial {
            payload["serial"] = serial
        }
        _ = try dispatchJSON(payload)
    }

    private func decode<T: Decodable>(_ type: T.Type, from payload: [String: Any]) throws -> T {
        try JSONDecoder().decode(type, from: dispatchJSON(payload))
    }

    public func deviceEnableWifi(adbPath: String, usbSerial: String, port: UInt16 = 5037, tcpPort: UInt16 = 5_555, retryDelaysMs: [UInt64]? = nil) throws -> DeviceEnableWifiResult {
        var payload: [String: Any] = ["op": AmirrorDispatchOp.deviceEnableWifi, "adb_path": adbPath, "port": Int(port), "usb_serial": usbSerial, "tcp_port": Int(tcpPort)]
        if let retryDelaysMs { payload["retry_delays_ms"] = retryDelaysMs }
        return try decode(DeviceEnableWifiResult.self, from: payload)
    }

    public func evaluateLaunchRoute(initialView: String? = nil, isReopen: Bool = false, suppressAutoMirror: Bool? = nil, devices: [AmirrorDeviceSnapshotRow]? = nil) throws -> LaunchRouteEvalResult {
        var payload: [String: Any] = ["op": AmirrorDispatchOp.launchRouteEval, "is_reopen": isReopen]
        if let initialView { payload["initial_view"] = initialView }
        if let suppressAutoMirror { payload["suppress_auto_mirror"] = suppressAutoMirror }
        if let devices { payload["devices"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(devices)) }
        return try decode(LaunchRouteEvalResult.self, from: payload)
    }

    public func allocMirrorSession() -> UInt64 {
        fnSessionAlloc(sessionId)
    }

    @discardableResult
    public func releaseMirrorSession(_ sid: UInt64) -> Int32 {
        fnSessionRelease(sid)
    }

    public func parseActiveDisplay(from dumpsys: String) -> Int32? {
        let data = Data(dumpsys.utf8)
        let rc = data.withUnsafeBytes { raw in
            fnParseActiveDisplay(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        return rc >= 0 ? rc : nil
    }

    public func dispatchJSON(_ payload: [String: Any]) throws -> Data {
        guard let h = handle else { throw AmirrorCoreError.callFailed(-1) }
        let reqData = try JSONSerialization.data(withJSONObject: payload)
        var outBuf = SpinaBuf(ptr: nil, len: 0, cap: 0)
        let rc = reqData.withUnsafeBytes { raw in
            fnDispatch(h, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &outBuf)
        }
        defer { fnFreeBuf(outBuf) }
        guard rc == 0 else { throw AmirrorCoreError.callFailed(rc) }
        guard let ptr = outBuf.ptr else { return Data() }
        return Data(bytes: ptr, count: outBuf.len)
    }

    public func snapshotJSON() throws -> Data {
        guard let h = handle else { throw AmirrorCoreError.callFailed(-1) }
        var outBuf = SpinaBuf(ptr: nil, len: 0, cap: 0)
        let rc = fnSnapshot(h, &outBuf)
        defer { fnFreeBuf(outBuf) }
        guard rc == 0 else { throw AmirrorCoreError.callFailed(rc) }
        guard let ptr = outBuf.ptr else { return Data() }
        return Data(bytes: ptr, count: outBuf.len)
    }

    public func readAudioFrames(sessionId overrideId: UInt64? = nil, into outPtr: UnsafeMutablePointer<Float>, frameCount: UInt32) -> UInt32 {
        let sid = overrideId ?? sessionId
        guard sid != 0 else { return 0 }
        return fnAudioRead(sid, outPtr, frameCount)
    }

    @discardableResult
    public func setAudioGain(sessionId overrideId: UInt64? = nil, gain: Float) -> Int32 {
        let sid = overrideId ?? sessionId
        guard sid != 0, gain.isFinite else { return -3 }
        return fnAudioSetGain(sid, gain)
    }

    @discardableResult
    public func setAudioMuted(sessionId overrideId: UInt64? = nil, muted: Bool) -> Int32 {
        let sid = overrideId ?? sessionId
        guard sid != 0 else { return -3 }
        return fnAudioSetMuted(sid, muted ? 1 : 0)
    }

    public func migrateLegacyPrefs(
        global: CoreGlobalPrefs? = nil,
        profiles: [String: CoreDeviceProfile] = [:]
    ) throws -> CorePrefsMigrationResult {
        var payload: [String: Any] = ["op": AmirrorDispatchOp.prefsMigrateLegacy]
        let encoder = JSONEncoder()
        if let global {
            payload["global"] = try JSONSerialization.jsonObject(with: encoder.encode(global))
        }
        if !profiles.isEmpty {
            payload["profiles"] = try JSONSerialization.jsonObject(with: encoder.encode(profiles))
        }
        let respData = try dispatchJSON(payload)
        return try JSONDecoder().decode(CorePrefsMigrationResult.self, from: respData)
    }

    public func buildSessionConfig(payload: [String: Any]) throws -> (configData: Data, clipboardAutosync: Bool) {
        var req = payload
        req["op"] = AmirrorDispatchOp.sessionBuildConfig
        let respData = try dispatchJSON(req)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              obj["ok"] as? Bool == true,
              let cfg = obj["config"] as? [String: Any] else {
            throw AmirrorCoreError.invalidResponse
        }
        let cfgData = try JSONSerialization.data(withJSONObject: cfg)
        let autosync = obj["clipboard_autosync"] as? Bool ?? false
        return (cfgData, autosync)
    }

    @discardableResult
    public func sessionSetAudio(sessionId overrideId: UInt64? = nil, gain: Float? = nil, muted: Bool? = nil) throws -> (gain: Float, muted: Bool) {
        let sid = overrideId ?? sessionId
        var req: [String: Any] = ["op": AmirrorDispatchOp.sessionSetAudio, "session_id": sid]
        if let gain { req["gain"] = gain }
        if let muted { req["muted"] = muted }
        let respData = try dispatchJSON(req)
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any],
              obj["ok"] as? Bool == true else {
            throw AmirrorCoreError.invalidResponse
        }
        let outGain = (obj["gain"] as? NSNumber)?.floatValue ?? 1.0
        let outMuted = obj["muted"] as? Bool ?? false
        return (outGain, outMuted)
    }

    @discardableResult
    public func sessionFocus(
        action: String,
        sessionId: UInt64,
        serial: String? = nil,
        hardwareSerial: String? = nil,
        kind: String? = nil,
        displayId: Int? = nil,
        keyWindowSessionId: UInt64? = nil,
        status: String? = nil,
        recordingActive: Bool? = nil,
        audioEnabled: Bool? = nil,
        audioSource: String? = nil,
        audioDup: Bool? = nil,
        videoCodec: String? = nil
    ) throws -> SessionFocusResult {
        var req: [String: Any] = [
            "op": AmirrorDispatchOp.sessionFocus,
            "action": action,
            "session_id": sessionId,
        ]
        if let serial { req["serial"] = serial }
        if let hardwareSerial { req["hardware_serial"] = hardwareSerial }
        if let kind { req["kind"] = kind }
        if let displayId { req["display_id"] = max(0, displayId) }
        if let keyWindowSessionId { req["key_window_session_id"] = keyWindowSessionId }
        if let status { req["status"] = status }
        if let recordingActive { req["recording_active"] = recordingActive }
        if let audioEnabled { req["audio_enabled"] = audioEnabled }
        if let audioSource { req["audio_source"] = audioSource }
        if let audioDup { req["audio_dup"] = audioDup }
        if let videoCodec { req["video_codec"] = videoCodec }
        let respData = try dispatchJSON(req)
        return try JSONDecoder().decode(SessionFocusResult.self, from: respData)
    }

    public func setVideoCallback(sessionId overrideId: UInt64? = nil, _ cb: amirror_video_callback_t?, userData: UnsafeMutableRawPointer?) -> Int32 {
        fnSetVideoCb(overrideId ?? sessionId, cb, userData)
    }

    public func setStatusCallback(sessionId overrideId: UInt64? = nil, _ cb: amirror_status_callback_t?, userData: UnsafeMutableRawPointer?) -> Int32 {
        fnSetStatusCb(overrideId ?? sessionId, cb, userData)
    }

    public func sendInput(sessionId overrideId: UInt64? = nil, _ event: inout amirror_input_event_t) -> Int32 {
        event.session_id = overrideId ?? sessionId
        return withUnsafePointer(to: &event) { fnSendInput($0) }
    }

    public func startSession(sessionId overrideId: UInt64? = nil, configJSON: Data) -> Int32 {
        let sid = overrideId ?? sessionId
        return configJSON.withUnsafeBytes { raw in
            fnSessionStart(sid, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    public func stopSession(sessionId overrideId: UInt64? = nil) -> Int32 {
        fnSessionStop(overrideId ?? sessionId)
    }

    public func setScreenPower(sessionId overrideId: UInt64? = nil, on: Bool) -> Int32 {
        fnScreenPower(overrideId ?? sessionId, on ? 1 : 0)
    }

    public func startRecording(sessionId overrideId: UInt64? = nil, path: String) -> Int32 {
        let sid = overrideId ?? sessionId
        let data = Data(path.utf8)
        return data.withUnsafeBytes { raw in
            fnRecStart(sid, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    public func stopRecording(sessionId overrideId: UInt64? = nil) -> Int32 {
        fnRecStop(overrideId ?? sessionId)
    }

    public func setClipboard(sessionId overrideId: UInt64? = nil, sequence: UInt64, paste: Bool, text: String) -> Int32 {
        let sid = overrideId ?? sessionId
        let data = Data(text.utf8)
        return data.withUnsafeBytes { raw in
            fnSetClip(sid, sequence, paste ? 1 : 0, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    @discardableResult
    public func setClipboardPrivacy(sessionId overrideId: UInt64? = nil, syncMode: UInt32, screenLocked: Bool) -> Int32 {
        fnSetClipPrivacy(overrideId ?? sessionId, syncMode, screenLocked ? 1 : 0)
    }

    public func getClipboard(sessionId overrideId: UInt64? = nil, copyKey: UInt8 = 0) -> Int32 {
        fnGetClip(overrideId ?? sessionId, copyKey)
    }

    public func injectText(sessionId overrideId: UInt64? = nil, _ text: String) -> Int32 {
        let sid = overrideId ?? sessionId
        let data = Data(text.utf8)
        return data.withUnsafeBytes { raw in
            fnInjectText(sid, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    /// Returns `0` for UHID boot-keyboard mode, `1` for SDK `INJECT_KEYCODE` fallback, or `<0` on error.
    public func sessionKeyboardMode(sessionId overrideId: UInt64? = nil) -> Int32 {
        fnKeyboardMode(overrideId ?? sessionId)
    }

    @discardableResult
    public func notifyFrameDecoded(sessionId overrideId: UInt64? = nil) -> Int32 {
        fnNotifyFrameDecoded(overrideId ?? sessionId)
    }

    public func adbExec(
        adbPath: String,
        port: UInt16 = 5037,
        args: [String],
        timeoutMs: UInt64 = 10_000,
        maxBytes: Int = 4 * 1024 * 1024
    ) throws -> AdbExecResult {
        let respData = try dispatchJSON([
            "op": "adb_exec",
            "adb_path": adbPath,
            "host": "127.0.0.1",
            "port": Int(port),
            "pin_host": true,
            "args": args,
            "timeout_ms": timeoutMs,
            "max_bytes": maxBytes,
        ])
        guard let obj = try JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
            throw AmirrorCoreError.invalidResponse
        }
        let ok = obj["ok"] as? Bool ?? false
        let status = (obj["status"] as? NSNumber)?.int32Value
        let stdoutB64 = obj["stdout_b64"] as? String ?? ""
        let stderrB64 = obj["stderr_b64"] as? String ?? ""
        let stdout = Data(base64Encoded: stdoutB64) ?? Data()
        let stderr = Data(base64Encoded: stderrB64) ?? Data()
        let stdoutTruncated = obj["stdout_truncated"] as? Bool ?? false
        let stderrTruncated = obj["stderr_truncated"] as? Bool ?? false
        let err = obj["error"] as? String
        return AdbExecResult(
            ok: ok,
            status: status,
            stdout: stdout,
            stderr: stderr,
            stdoutTruncated: stdoutTruncated,
            stderrTruncated: stderrTruncated,
            error: err
        )
    }

    public func parseAdbDevices(stdout: String) throws -> [AmirrorDeviceSnapshotRow] {
        struct Response: Decodable {
            let ok: Bool
            let devices: [AmirrorDeviceSnapshotRow]?
        }
        let respData = try dispatchJSON(["op": "adb_parse_devices", "stdout": stdout])
        let decoded = try JSONDecoder().decode(Response.self, from: respData)
        guard decoded.ok, let devices = decoded.devices else { throw AmirrorCoreError.invalidResponse }
        return devices
    }

    public func parseBatteryDumpsys(stdout: String) throws -> AmirrorDeviceBatteryInfo? {
        struct Response: Decodable {
            let ok: Bool
            let level: UInt8?
            let charging: Bool
            let status: Int32?
            let wirelessPowered: Bool
            private enum CodingKeys: String, CodingKey {
                case ok, level, charging, status
                case wirelessPowered = "wireless_powered"
            }
        }
        let respData = try dispatchJSON(["op": "adb_parse_battery", "stdout": stdout])
        let decoded = try JSONDecoder().decode(Response.self, from: respData)
        guard decoded.ok else { throw AmirrorCoreError.invalidResponse }
        guard let level = decoded.level else { return nil }
        return AmirrorDeviceBatteryInfo(level: level, charging: decoded.charging, status: decoded.status, wirelessPowered: decoded.wirelessPowered)
    }

    public func validateWifiAdbEndpoint(_ input: String, defaultPort: UInt16 = 5555, rejectLoopback: Bool = true) throws -> Result<String, CoreOpError> {
        struct Response: Decodable { let ok: Bool; let endpoint: String?; let error: String? }
        let d = try decode(Response.self, from: ["op": "adb_validate_wifi_endpoint", "input": input, "default_port": Int(defaultPort), "reject_loopback": rejectLoopback])
        return (d.ok && d.endpoint != nil) ? .success(d.endpoint!) : .failure(CoreOpError(d.error ?? "Invalid Wi-Fi ADB endpoint."))
    }

    public func validatePairingCode(_ input: String, allowQrPassword: Bool = false) throws -> Result<String, CoreOpError> {
        struct Response: Decodable { let ok: Bool; let code: String?; let error: String? }
        let d = try decode(Response.self, from: ["op": "adb_validate_pairing_code", "input": input, "allow_qr_password": allowQrPassword])
        return (d.ok && d.code != nil) ? .success(d.code!) : .failure(CoreOpError(d.error ?? "Invalid pairing code."))
    }

    public func wifiConnect(adbPath: String, endpoint: String, defaultPort: UInt16 = 5555, timeoutMs: UInt64 = 10_000, rejectLoopback: Bool = true) throws -> WifiConnectResult {
        try decode(WifiConnectResult.self, from: ["op": "adb_wifi_connect", "adb_path": adbPath, "port": 5037, "endpoint": endpoint, "default_port": Int(defaultPort), "timeout_ms": timeoutMs, "reject_loopback": rejectLoopback])
    }

    public func wifiPair(adbPath: String, endpoint: String, code: String, timeoutMs: UInt64 = 15_000, allowQrPassword: Bool = false, rejectLoopback: Bool = true) throws -> WifiPairResult {
        try decode(WifiPairResult.self, from: ["op": "adb_wifi_pair", "adb_path": adbPath, "port": 5037, "endpoint": endpoint, "code": code, "timeout_ms": timeoutMs, "allow_qr_password": allowQrPassword, "reject_loopback": rejectLoopback])
    }

    public func audioSubmixStatus(adbPath: String, serial: String, port: UInt16 = 5037, timeoutMs: UInt64 = 3_000) throws -> AudioSubmixStatusResult {
        try decode(AudioSubmixStatusResult.self, from: ["op": "adb_audio_submix_status", "adb_path": adbPath, "port": Int(port), "serial": serial, "timeout_ms": timeoutMs])
    }

    public func audioSubmixStatus(dumpsysStdout: String) throws -> AudioSubmixStatusResult {
        try decode(AudioSubmixStatusResult.self, from: ["op": "adb_audio_submix_status", "stdout": dumpsysStdout])
    }

    public func unmuteRemoteSubmix(adbPath: String, serial: String, port: UInt16 = 5037, timeoutMs: UInt64 = 3_000, settleMs: UInt64 = 150, requestId: UInt64? = nil) throws -> UnmuteRemoteSubmixResult {
        var req: [String: Any] = ["op": "adb_unmute_remote_submix", "adb_path": adbPath, "port": Int(port), "serial": serial, "timeout_ms": timeoutMs, "settle_ms": settleMs]
        if let requestId { req["request_id"] = requestId }
        return try decode(UnmuteRemoteSubmixResult.self, from: req)
    }

    @discardableResult
    public func cancelAdbRequest(_ requestId: UInt64) -> Bool {
        guard requestId != 0,
              let data = try? dispatchJSON(["op": "adb_cancel", "request_id": requestId]),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return obj["cancelled"] as? Bool ?? false
    }

    public func recordingStatus(sessionId overrideId: UInt64? = nil) throws -> RecordingStatusResult {
        try decode(RecordingStatusResult.self, from: ["op": "recording_status", "session_id": overrideId ?? sessionId])
    }

    public func clipWireEncode(type: UInt8, payload: Data = Data()) throws -> ClipWireEncodeResult {
        var req: [String: Any] = ["op": "clip_wire_encode", "type": Int(type)]
        if !payload.isEmpty { req["payload_b64"] = payload.base64EncodedString() }
        return try decode(ClipWireEncodeResult.self, from: req)
    }

    public func clipWireDecode(bytes: Data) throws -> ClipWireDecodeResult {
        try decode(ClipWireDecodeResult.self, from: ["op": "clip_wire_decode", "frame_b64": bytes.base64EncodedString()])
    }

    public func clipAgentStart(serial: String, jarPath: String, adbPath: String, port: UInt16 = 5037, expectedJarSha256: String? = nil, allowImages: Bool = false, suppressionMs: UInt64 = 2_500, clientSeq: UInt64? = nil) throws -> ClipAgentStartResult {
        var req: [String: Any] = ["op": "clip_agent_start", "serial": serial, "jar_path": jarPath, "adb_path": adbPath, "port": Int(port), "allow_images": allowImages, "suppression_ms": suppressionMs]
        if let expectedJarSha256 { req["expected_jar_sha256"] = expectedJarSha256 }
        if let clientSeq { req["client_seq"] = clientSeq }
        return try decode(ClipAgentStartResult.self, from: req)
    }

    public func clipAgentStop(serial: String? = nil, expectedGen: UInt64? = nil, expectedEpoch: UInt64? = nil, clientSeq: UInt64? = nil) throws -> ClipAgentStopResult {
        var req: [String: Any] = ["op": "clip_agent_stop"]
        if let serial { req["serial"] = serial }
        if let expectedGen { req["expected_gen"] = expectedGen }
        if let expectedEpoch { req["expected_epoch"] = expectedEpoch }
        if let clientSeq { req["client_seq"] = clientSeq }
        return try decode(ClipAgentStopResult.self, from: req)
    }

    public func clipAgentStatus(serial: String? = nil) throws -> ClipAgentStatusResult {
        var req: [String: Any] = ["op": "clip_agent_status"]
        if let serial { req["serial"] = serial }
        return try decode(ClipAgentStatusResult.self, from: req)
    }

    public func clipAgentSendText(serial: String, text: String) throws -> ClipAgentOpResult {
        try decode(ClipAgentOpResult.self, from: ["op": "clip_agent_send_text", "serial": serial, "text": text])
    }

    public func clipAgentPoll(serial: String, maxItems: Int = 64) throws -> ClipAgentPollResult {
        struct RawEvent: Decodable {
            let type: String; let text: String?; let pngB64: String?; let uri: String?
            private enum CodingKeys: String, CodingKey { case type, text, uri; case pngB64 = "png_b64" }
        }
        struct Response: Decodable {
            let ok: Bool; let events: [RawEvent]?; let active: Bool?; let droppedEvents: UInt64?; let error: String?
            private enum CodingKeys: String, CodingKey { case ok, events, active, error; case droppedEvents = "dropped_events" }
        }
        let decoded = try decode(Response.self, from: ["op": "clip_agent_poll", "serial": serial, "max_items": max(1, maxItems)])
        let parsed: [ClipAgentEvent] = (decoded.events ?? []).compactMap { raw in
            switch raw.type {
            case "text": return raw.text.map(ClipAgentEvent.text)
            case "image_png": return raw.pngB64.flatMap { Data(base64Encoded: $0) }.map(ClipAgentEvent.imagePng)
            case "uri_clip": return raw.uri.map(ClipAgentEvent.uriClip)
            default: return nil
            }
        }
        return ClipAgentPollResult(ok: decoded.ok, events: parsed, active: decoded.active ?? false, droppedEvents: decoded.droppedEvents ?? 0, error: decoded.error)
    }

    public func wifiTcpip(adbPath: String, serial: String, port: UInt16 = 5_555, timeoutMs: UInt64 = 5_000) throws -> WifiTcpipResult {
        try decode(WifiTcpipResult.self, from: ["op": "adb_wifi_tcpip", "adb_path": adbPath, "adb_port": 5037, "serial": serial, "port": Int(port), "timeout_ms": timeoutMs])
    }

    public func openUrlOnPhone(
        adbPath: String,
        serial: String,
        url: String,
        timeoutMs: UInt64 = 5_000
    ) throws -> OpenUrlResult {
        let respData = try dispatchJSON([
            "op": "adb_open_url",
            "adb_path": adbPath,
            "port": 5037,
            "serial": serial,
            "url": url,
            "timeout_ms": timeoutMs,
        ])
        return try JSONDecoder().decode(OpenUrlResult.self, from: respData)
    }

    public func attachCastMedia(castSessionId: UInt64, mediaSessionId: UInt64) throws {
        let data = try dispatchJSON([
            "op": AmirrorDispatchOp.castAttachMedia,
            "session_id": castSessionId,
            "media_session_id": mediaSessionId,
        ])
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["ok"] as? Bool == true else {
            throw AmirrorCoreError.invalidResponse
        }
    }

    public func inputSwipeAction(
        dx: Double,
        dy: Double,
        threshold: Double,
        dominanceRatio: Double = 1.5
    ) -> UInt32? {
        guard dx.isFinite, dy.isFinite, threshold.isFinite, dominanceRatio.isFinite,
              let data = try? dispatchJSON([
                  "op": AmirrorDispatchOp.inputSwipeAction,
                  "dx": dx,
                  "dy": dy,
                  "threshold": threshold,
                  "dominance_ratio": dominanceRatio,
              ]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let num = obj["action"] as? NSNumber else {
            return nil
        }
        return num.uint32Value
    }

    public func normalizeFlexDisplaySize(
        widthPt: Double,
        heightPt: Double,
        scale: Double
    ) throws -> (width: UInt16, height: UInt16)? {
        guard widthPt.isFinite, heightPt.isFinite, scale.isFinite else { return nil }
        struct Response: Decodable {
            let ok: Bool
            let width: UInt32?
            let height: UInt32?
        }
        let respData = try dispatchJSON([
            "op": "geometry_normalize_flex",
            "width_pt": widthPt,
            "height_pt": heightPt,
            "scale": scale,
        ])
        let decoded = try JSONDecoder().decode(Response.self, from: respData)
        guard decoded.ok,
              let w = decoded.width, let h = decoded.height,
              w <= UInt32(UInt16.max), h <= UInt32(UInt16.max) else {
            return nil
        }
        return (UInt16(w), UInt16(h))
    }

    public func computePinchPoints(
        cx: Double,
        cy: Double,
        halfSpan: Double,
        angleRad: Double,
        videoW: UInt32,
        videoH: UInt32
    ) throws -> (p1: (x: Double, y: Double), p2: (x: Double, y: Double))? {
        guard cx.isFinite, cy.isFinite, halfSpan.isFinite, angleRad.isFinite else { return nil }
        struct Point: Decodable {
            let x: Double
            let y: Double
        }
        struct Response: Decodable {
            let ok: Bool
            let p1: Point?
            let p2: Point?
        }
        let respData = try dispatchJSON([
            "op": "geometry_pinch_points",
            "cx": cx,
            "cy": cy,
            "half_span": halfSpan,
            "angle_rad": angleRad,
            "video_w": Int(videoW),
            "video_h": Int(videoH),
        ])
        let decoded = try JSONDecoder().decode(Response.self, from: respData)
        guard decoded.ok, let p1 = decoded.p1, let p2 = decoded.p2 else { return nil }
        return ((p1.x, p1.y), (p2.x, p2.y))
    }

    public func getPrefs() throws -> CorePrefsSnapshot {
        let respData = try dispatchJSON(["op": "prefs_get"])
        return try JSONDecoder().decode(CorePrefsSnapshot.self, from: respData)
    }

    public func setPrefs(
        global: CoreGlobalPrefs? = nil,
        serial: String? = nil,
        profile: CoreDeviceProfile? = nil,
        deleteProfile: Bool = false
    ) throws -> CorePrefsSetResult {
        var payload: [String: Any] = ["op": "prefs_set"]
        let encoder = JSONEncoder()
        if let global {
            payload["global"] = try JSONSerialization.jsonObject(with: encoder.encode(global))
        }
        if let serial { payload["serial"] = serial }
        if deleteProfile {
            payload["delete_profile"] = true
        } else if let profile {
            payload["profile"] = try JSONSerialization.jsonObject(with: encoder.encode(profile))
        }
        let respData = try dispatchJSON(payload)
        return try JSONDecoder().decode(CorePrefsSetResult.self, from: respData)
    }

    public nonisolated static func staticAudioPull(
        rawClient: UnsafeMutableRawPointer?,
        sessionId: UInt64,
        outBuffer: UnsafeMutablePointer<Float>?,
        frameCount: UInt32
    ) -> UInt32 {
        guard let rawClient, let outBuffer else { return 0 }
        let client = Unmanaged<AmirrorCoreClient>.fromOpaque(rawClient).takeUnretainedValue()
        return client.readAudioFrames(sessionId: sessionId, into: outBuffer, frameCount: frameCount)
    }
}

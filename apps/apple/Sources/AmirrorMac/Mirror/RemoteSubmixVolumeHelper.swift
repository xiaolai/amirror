import AmirrorCoreFFI
import Foundation

/// Thin UI-policy wrapper over Rust core's `adb_audio_submix_status` / `adb_unmute_remote_submix` ops.
/// Holds only minimal UI warning copy and debounce timing; all `dumpsys audio` parsing and
/// `KEYCODE_VOLUME_MUTE` (164) dispatch live in `amirror-adb` / `amirror-ffi`.
public enum RemoteSubmixVolumeHelper {
    public static let initialSettleNanoseconds: UInt64 = 400_000_000
    public static let postUnmuteSettleMs: UInt64 = 150
    public static let zeroVolumeWarningMessage =
        "Android remote audio volume is 0 — press ⌥⌘↑ while audio plays or switch Audio Source to Playback in Settings."
    public static let lowVolumeWarningMessage =
        "Android remote audio volume is very low — press ⌥⌘↑ while audio plays, or on Android 13+ switch Audio Source to Playback (App Audio) in Settings."

    private final class RequestIdAllocator: @unchecked Sendable {
        private let lock = NSLock()
        private var next: UInt64 = 1

        func allocate() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            let id = next
            next = next == UInt64.max ? 1 : next + 1
            return id
        }
    }

    private static let requestIds = RequestIdAllocator()

    public static func shouldRunCheck(
        audioEnabled: Bool,
        audioSource: AudioSourcePreset,
        isCastMode: Bool,
        audioStreamUnsupported: Bool
    ) -> Bool {
        audioEnabled && audioSource == .output && !isCastMode && !audioStreamUnsupported
    }

    public static func checkAndRemediate(
        client: AmirrorCoreClient,
        adbPath: String,
        serial: String,
        timeoutMs: UInt64 = 3_000,
        settleMs: UInt64 = postUnmuteSettleMs,
        isStillEligible: @Sendable () async -> Bool = { true },
        isCancelled: @Sendable () -> Bool = { Task.isCancelled }
    ) async -> String? {
        guard !isCancelled() else { return nil }
        let requestId = requestIds.allocate()
        return await withTaskCancellationHandler {
            await checkAndRemediate(
                fetchStatus: {
                    try? client.audioSubmixStatus(
                        adbPath: adbPath,
                        serial: serial,
                        timeoutMs: timeoutMs
                    )
                },
                performUnmute: {
                    try? client.unmuteRemoteSubmix(
                        adbPath: adbPath,
                        serial: serial,
                        timeoutMs: timeoutMs,
                        settleMs: settleMs,
                        requestId: requestId
                    )
                },
                isStillEligible: isStillEligible,
                isCancelled: isCancelled
            )
        } onCancel: {
            _ = client.cancelAdbRequest(requestId)
        }
    }

    static func checkAndRemediate(
        fetchStatus: @Sendable () -> AmirrorCoreClient.AudioSubmixStatusResult?,
        performUnmute: @Sendable () -> AmirrorCoreClient.UnmuteRemoteSubmixResult?,
        isStillEligible: @Sendable () async -> Bool = { true },
        isCancelled: @Sendable () -> Bool = { Task.isCancelled }
    ) async -> String? {
        guard !isCancelled(), let status = fetchStatus(), status.ok, status.found else {
            return nil
        }
        if status.shouldAttemptUnmute == true {
            guard !isCancelled(), await isStillEligible(), !isCancelled() else {
                return nil
            }
            guard let res = performUnmute(), res.ok, res.cancelled != true else {
                return nil
            }
            return res.isRemoteSubmixZero == true ? (res.warning ?? zeroVolumeWarningMessage)
                : (res.isRemoteSubmixLow == true ? (res.warning ?? lowVolumeWarningMessage) : nil)
        }
        return status.isRemoteSubmixZero == true ? (status.warning ?? zeroVolumeWarningMessage)
            : (status.isRemoteSubmixLow == true ? (status.warning ?? lowVolumeWarningMessage) : nil)
    }
}

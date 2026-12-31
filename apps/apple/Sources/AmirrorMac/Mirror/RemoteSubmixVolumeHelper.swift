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
        settleMs: UInt64 = postUnmuteSettleMs
    ) -> String? {
        guard let res = try? client.unmuteRemoteSubmix(
            adbPath: adbPath,
            serial: serial,
            timeoutMs: timeoutMs,
            settleMs: settleMs
        ), res.ok else {
            return nil
        }
        return res.isRemoteSubmixZero == true ? (res.warning ?? zeroVolumeWarningMessage) : nil
    }
}

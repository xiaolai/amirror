import Foundation

public struct RemoteSubmixVolumeState: Equatable, Sendable {
    public let muted: Bool
    public let min: Int
    public let max: Int
    public let speakerVolume: Int?
    public let remoteSubmixVolume: Int?

    public init(
        muted: Bool,
        min: Int,
        max: Int,
        speakerVolume: Int?,
        remoteSubmixVolume: Int?
    ) {
        self.muted = muted
        self.min = min
        self.max = max
        self.speakerVolume = speakerVolume
        self.remoteSubmixVolume = remoteSubmixVolume
    }

    public var shouldAttemptUnmute: Bool {
        muted && (speakerVolume ?? 0) > 0
    }

    public var isRemoteSubmixZero: Bool {
        remoteSubmixVolume == 0
    }
}

/// Pure parser and remediation helper for Android `dumpsys audio` `STREAM_MUSIC:` state.
/// On Android 17 `AudioHardening`, `cmd media_session volume --set` from shell `uid 2000` is
/// ignored; only `input keyevent 164` (`KEYCODE_VOLUME_MUTE`) runs under `uid 1000`.
public enum RemoteSubmixVolumeHelper {
    public static let initialSettleNanoseconds: UInt64 = 400_000_000
    public static let postUnmuteSettleNanoseconds: UInt64 = 150_000_000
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

    public static func dumpsysAudioArgs(serial: String) -> [String] {
        ["-s", serial, "shell", "dumpsys", "audio"]
    }

    public static func unmuteKeycodeArgs(serial: String) -> [String] {
        ["-s", serial, "shell", "input", "keyevent", String(MirrorMetrics.controlKeycodeVolumeMute)]
    }

    public static func parseStreamMusic(from dumpsysAudio: String) -> RemoteSubmixVolumeState? {
        let lines = dumpsysAudio.split(whereSeparator: \.isNewline)
        var inStreamMusic = false
        var sawBlock = false
        var muted: Bool?
        var minVol = 0
        var maxVol = 0
        var speakerVol: Int?
        var remoteSubmixVol: Int?

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !inStreamMusic {
                if trimmed == "- STREAM_MUSIC:" || trimmed == "STREAM_MUSIC:" {
                    inStreamMusic = true
                    sawBlock = true
                }
                continue
            }
            if trimmed.isEmpty {
                continue
            }
            if isStreamHeader(trimmed) {
                break
            }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "muted":
                if value.lowercased() == "true" {
                    muted = true
                } else if value.lowercased() == "false" {
                    muted = false
                }
            case "min":
                if let parsed = Int(value) {
                    minVol = parsed
                }
            case "max":
                if let parsed = Int(value) {
                    maxVol = parsed
                }
            case "current":
                let parsedDevices = parseDeviceVolumes(value)
                if let spk = parsedDevices.speaker {
                    speakerVol = spk
                }
                if let rsm = parsedDevices.remoteSubmix {
                    remoteSubmixVol = rsm
                }
            default:
                continue
            }
        }

        guard sawBlock, muted != nil || speakerVol != nil || remoteSubmixVol != nil else {
            return nil
        }
        return RemoteSubmixVolumeState(
            muted: muted ?? false,
            min: minVol,
            max: maxVol,
            speakerVolume: speakerVol,
            remoteSubmixVolume: remoteSubmixVol
        )
    }

    public static func evaluateAndRemediate(
        readDumpsys: @Sendable () async -> String?,
        sendUnmuteKey: @Sendable () async -> Void,
        sleepAfterUnmute: @Sendable () async -> Void = {
            try? await Task.sleep(nanoseconds: postUnmuteSettleNanoseconds)
        }
    ) async -> String? {
        guard let initialRaw = await readDumpsys(),
              var state = parseStreamMusic(from: initialRaw) else {
            return nil
        }
        if state.shouldAttemptUnmute {
            await sendUnmuteKey()
            await sleepAfterUnmute()
            if let refreshedRaw = await readDumpsys(),
               let refreshed = parseStreamMusic(from: refreshedRaw) {
                state = refreshed
            }
        }
        return state.isRemoteSubmixZero ? zeroVolumeWarningMessage : nil
    }

    private static func isStreamHeader(_ trimmed: String) -> Bool {
        let stripped = trimmed.hasPrefix("-")
            ? trimmed.dropFirst().trimmingCharacters(in: .whitespaces)
            : trimmed
        return stripped.hasPrefix("STREAM_") && stripped.hasSuffix(":")
    }

    private static func parseDeviceVolumes(_ currentLine: String) -> (speaker: Int?, remoteSubmix: Int?) {
        var speaker: Int?
        var remoteSubmix: Int?
        for entry in currentLine.split(separator: ",") {
            let segment = entry.trimmingCharacters(in: .whitespaces)
            if let value = extractVolume(forTag: "(speaker)", in: segment) {
                speaker = value
            } else if let value = extractVolume(forTag: "(remote_submix)", in: segment) {
                remoteSubmix = value
            }
        }
        return (speaker, remoteSubmix)
    }

    private static func extractVolume(forTag tag: String, in segment: String) -> Int? {
        let lower = segment.lowercased()
        guard let tagRange = lower.range(of: tag) else { return nil }
        let afterTag = segment[tagRange.upperBound...]
        guard let colon = afterTag.firstIndex(of: ":") else { return nil }
        let numberText = afterTag[afterTag.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return Int(numberText)
    }
}

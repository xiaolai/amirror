import AmirrorCoreFFI
@testable import AmirrorMac
import Foundation
import XCTest

final class RemoteSubmixVolumeHelperTests: XCTestCase {
    private let mutedWithSpeakerAndZeroSubmix = """
    Stream volumes (device):
    - STREAM_VOICE_CALL:
       Muted: false
       Min: 1
       Max: 7
       Current: 2 (speaker): 5, 40000000 (default): 5
    - STREAM_MUSIC:
       Muted: true
       Muted Internally: false
       Min: 0
       Max: 25
       streamVolume:18
       Current: 2 (speaker): 18, 8000 (remote_submix): 0, 40000000 (default): 12
       Devices: speaker
    - STREAM_ALARM:
       Muted: false
       Min: 1
       Max: 7
       Current: 2 (speaker): 6
    """

    private let unmutedZeroSubmix = """
    - STREAM_MUSIC:
       Muted: false
       Muted Internally: false
       Min: 0
       Max: 25
       Current: 2 (speaker): 18, 8000 (remote_submix): 0, 40000000 (default): 12
    """

    private let healthyRemoteSubmix = """
    - STREAM_MUSIC:
       Muted: false
       Muted Internally: false
       Min: 0
       Max: 25
       Current: 2 (speaker): 18, 8000 (remote_submix): 12, 40000000 (default): 12
    """

    private let mutedSpeakerZero = """
    - STREAM_MUSIC:
       Muted: true
       Min: 0
       Max: 25
       Current: 2 (speaker): 0, 8000 (remote_submix): 0
    """

    func testParseStreamMusicCases() {
        let s1 = RemoteSubmixVolumeHelper.parseStreamMusic(from: mutedWithSpeakerAndZeroSubmix)
        XCTAssertEqual(
            s1,
            RemoteSubmixVolumeState(muted: true, min: 0, max: 25, speakerVolume: 18, remoteSubmixVolume: 0)
        )
        XCTAssertTrue(s1?.shouldAttemptUnmute == true)
        XCTAssertTrue(s1?.isRemoteSubmixZero == true)

        let s2 = RemoteSubmixVolumeHelper.parseStreamMusic(from: unmutedZeroSubmix)
        XCTAssertEqual(
            s2,
            RemoteSubmixVolumeState(muted: false, min: 0, max: 25, speakerVolume: 18, remoteSubmixVolume: 0)
        )
        XCTAssertFalse(s2?.shouldAttemptUnmute == true)
        XCTAssertTrue(s2?.isRemoteSubmixZero == true)

        let s3 = RemoteSubmixVolumeHelper.parseStreamMusic(from: healthyRemoteSubmix)
        XCTAssertEqual(s3?.remoteSubmixVolume, 12)
        XCTAssertFalse(s3?.shouldAttemptUnmute == true)
        XCTAssertFalse(s3?.isRemoteSubmixZero == true)

        let s4 = RemoteSubmixVolumeHelper.parseStreamMusic(from: mutedSpeakerZero)
        XCTAssertEqual(s4?.speakerVolume, 0)
        XCTAssertEqual(s4?.remoteSubmixVolume, 0)
        XCTAssertFalse(s4?.shouldAttemptUnmute == true)

        XCTAssertNil(RemoteSubmixVolumeHelper.parseStreamMusic(from: ""))
        XCTAssertNil(RemoteSubmixVolumeHelper.parseStreamMusic(from: "garbage output"))
        XCTAssertNil(RemoteSubmixVolumeHelper.parseStreamMusic(from: "- STREAM_MUSIC:\n   Devices: speaker\n"))
    }

    func testArgsNeverUseMediaSessionVolumeSet() {
        let unmuteArgs = RemoteSubmixVolumeHelper.unmuteKeycodeArgs(serial: "SER1")
        XCTAssertEqual(unmuteArgs, ["-s", "SER1", "shell", "input", "keyevent", "164"])
        XCTAssertEqual(
            RemoteSubmixVolumeHelper.dumpsysAudioArgs(serial: "SER1"),
            ["-s", "SER1", "shell", "dumpsys", "audio"]
        )
    }

    func testEvaluateAndRemediateUnmutesOnceAndReportsZeroSubmix() async {
        final class Counter: @unchecked Sendable {
            var reads = 0
            var unmutes = 0
        }
        let muted = mutedWithSpeakerAndZeroSubmix
        let unmutedZero = unmutedZeroSubmix
        let healthy = healthyRemoteSubmix

        // Case 1: muted with speaker=18, remote_submix stays 0 after unmute -> warns once.
        let c1 = Counter()
        let msg1 = await RemoteSubmixVolumeHelper.evaluateAndRemediate(
            readDumpsys: {
                c1.reads += 1
                return c1.reads == 1 ? muted : unmutedZero
            },
            sendUnmuteKey: { c1.unmutes += 1 },
            sleepAfterUnmute: {}
        )
        XCTAssertEqual(c1.unmutes, 1)
        XCTAssertEqual(c1.reads, 2)
        XCTAssertEqual(msg1, RemoteSubmixVolumeHelper.zeroVolumeWarningMessage)

        // Case 2: muted with speaker=18, unmute resolves remote_submix=12 -> no warning.
        let c2 = Counter()
        let msg2 = await RemoteSubmixVolumeHelper.evaluateAndRemediate(
            readDumpsys: {
                c2.reads += 1
                return c2.reads == 1 ? muted : healthy
            },
            sendUnmuteKey: { c2.unmutes += 1 },
            sleepAfterUnmute: {}
        )
        XCTAssertEqual(c2.unmutes, 1)
        XCTAssertEqual(c2.reads, 2)
        XCTAssertNil(msg2)

        // Case 3: unmuted but remote_submix=0 -> no unmute keyevent, warns honestly.
        let c3 = Counter()
        let msg3 = await RemoteSubmixVolumeHelper.evaluateAndRemediate(
            readDumpsys: {
                c3.reads += 1
                return unmutedZero
            },
            sendUnmuteKey: { c3.unmutes += 1 },
            sleepAfterUnmute: {}
        )
        XCTAssertEqual(c3.unmutes, 0)
        XCTAssertEqual(c3.reads, 1)
        XCTAssertEqual(msg3, RemoteSubmixVolumeHelper.zeroVolumeWarningMessage)

        // Case 4: healthy remote_submix=12 -> no unmute, no warning.
        let c4 = Counter()
        let msg4 = await RemoteSubmixVolumeHelper.evaluateAndRemediate(
            readDumpsys: {
                c4.reads += 1
                return healthy
            },
            sendUnmuteKey: { c4.unmutes += 1 },
            sleepAfterUnmute: {}
        )
        XCTAssertEqual(c4.unmutes, 0)
        XCTAssertNil(msg4)
    }

    @MainActor
    func testPlaybackAudioSourcePresetConfigEncoding() throws {
        XCTAssertEqual(AudioSourcePreset.allCases, [.output, .playback, .playbackDup, .mic])
        XCTAssertEqual(AudioSourcePreset.playback.title, "Playback (App Audio)")
        XCTAssertEqual(AudioSourcePreset.playback.scrcpyAudioSource, "playback")
        XCTAssertFalse(AudioSourcePreset.playback.audioDup)
        XCTAssertEqual(AudioSourcePreset.playbackDup.title, "Playback + Phone Speaker (Dup)")
        XCTAssertTrue(AudioSourcePreset.playbackDup.audioDup)
        XCTAssertEqual(AudioSourcePreset.normalize("playback"), .playback)
        XCTAssertEqual(AudioSourcePreset.normalize("unknown"), .output)

        let suite = "local.adbmirror.audio3969.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(coreClient: nil, defaults: defaults)
        state.audioSourcePreset = AudioSourcePreset.playback.rawValue
        let json = try state.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "SER1",
            serverJarPath: "/tmp/scrcpy-server"
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(obj["audio_source"] as? String, "playback")
        XCTAssertEqual(obj["audio_dup"] as? Bool, false)
    }

    func testShouldRunCheckSkipsAudioUnsupportedCastAndNonOutput() {
        XCTAssertTrue(
            RemoteSubmixVolumeHelper.shouldRunCheck(
                audioEnabled: true,
                audioSource: .output,
                isCastMode: false,
                audioStreamUnsupported: false
            )
        )
        XCTAssertFalse(
            RemoteSubmixVolumeHelper.shouldRunCheck(
                audioEnabled: false,
                audioSource: .output,
                isCastMode: false,
                audioStreamUnsupported: false
            )
        )
        XCTAssertFalse(
            RemoteSubmixVolumeHelper.shouldRunCheck(
                audioEnabled: true,
                audioSource: .playback,
                isCastMode: false,
                audioStreamUnsupported: false
            )
        )
        XCTAssertFalse(
            RemoteSubmixVolumeHelper.shouldRunCheck(
                audioEnabled: true,
                audioSource: .output,
                isCastMode: true,
                audioStreamUnsupported: false
            )
        )
        XCTAssertFalse(
            RemoteSubmixVolumeHelper.shouldRunCheck(
                audioEnabled: true,
                audioSource: .output,
                isCastMode: false,
                audioStreamUnsupported: true
            )
        )
    }

    @MainActor
    func testMirrorWindowMarksAudioStreamUnsupportedAndResetsOnConnected() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        let controller = MirrorWindowController(
            title: "Audio Flag Test",
            deviceSerial: "SER_AUDIO_FLAG",
            displayId: 0,
            client: client,
            mirrorSessionId: sid
        )
        defer {
            controller.window?.orderOut(nil)
            _ = client.releaseMirrorSession(sid)
        }
        XCTAssertFalse(controller.audioStreamUnsupported)
        // Recoverable per-packet Opus decode warning keeps audioStreamUnsupported false.
        controller.handleSessionStatusForTesting(
            event: AmirrorCoreClient.StatusEvent.audioUnsupported.rawValue,
            message: "opus decode error (1 total, 1 consecutive): bad packet"
        )
        XCTAssertFalse(controller.audioStreamUnsupported)
        // Non-recoverable audio stream failure sets audioStreamUnsupported true.
        controller.handleSessionStatusForTesting(
            event: AmirrorCoreClient.StatusEvent.audioUnsupported.rawValue,
            message: "audio stream disabled or unsupported codec"
        )
        XCTAssertTrue(controller.audioStreamUnsupported)
        // .connected must NOT clear it (audio reader spawns before CONNECTED).
        controller.handleSessionStatusForTesting(
            event: AmirrorCoreClient.StatusEvent.connected.rawValue
        )
        XCTAssertTrue(controller.audioStreamUnsupported)
        // .reconnecting resets it for the next connection attempt.
        controller.handleSessionStatusForTesting(
            event: AmirrorCoreClient.StatusEvent.reconnecting.rawValue,
            code: 1
        )
        XCTAssertFalse(controller.audioStreamUnsupported)
    }
}

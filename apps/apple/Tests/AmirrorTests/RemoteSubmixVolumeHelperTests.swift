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

    private func requireCoreClient() throws -> AmirrorCoreClient {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        return try AmirrorCoreClient(libraryPath: env)
    }

    private func makeStubAdbScript(body: String) throws -> (dir: URL, script: URL, log: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amirror-stub-submix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("argv.log")
        let script = dir.appendingPathComponent("adb")
        let content = "#!/bin/sh\nLOG='\(log.path)'\n\(body)\n"
        try content.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (dir, script, log)
    }

    func testRustAudioSubmixStatusParsing() throws {
        let client = try requireCoreClient()
        let s1 = try client.audioSubmixStatus(dumpsysStdout: mutedWithSpeakerAndZeroSubmix)
        XCTAssertTrue(s1.ok)
        XCTAssertTrue(s1.found)
        XCTAssertEqual(s1.muted, true)
        XCTAssertEqual(s1.min, 0)
        XCTAssertEqual(s1.max, 25)
        XCTAssertEqual(s1.speakerVolume, 18)
        XCTAssertEqual(s1.remoteSubmixVolume, 0)
        XCTAssertEqual(s1.shouldAttemptUnmute, true)
        XCTAssertEqual(s1.isRemoteSubmixZero, true)
        XCTAssertEqual(s1.isRemoteSubmixLow, true)
        XCTAssertEqual(s1.warning, RemoteSubmixVolumeHelper.zeroVolumeWarningMessage)

        let sLow = try client.audioSubmixStatus(dumpsysStdout: """
        - STREAM_MUSIC:
           Muted: false
           Min: 0
           Max: 25
           Current: 2 (speaker): 18, 8000 (remote_submix): 6
        """)
        XCTAssertEqual(sLow.isRemoteSubmixZero, false)
        XCTAssertEqual(sLow.isRemoteSubmixLow, true)
        XCTAssertEqual(sLow.warning, RemoteSubmixVolumeHelper.lowVolumeWarningMessage)

        let s2 = try client.audioSubmixStatus(dumpsysStdout: unmutedZeroSubmix)
        XCTAssertTrue(s2.found)
        XCTAssertEqual(s2.muted, false)
        XCTAssertEqual(s2.shouldAttemptUnmute, false)
        XCTAssertEqual(s2.isRemoteSubmixZero, true)

        let s3 = try client.audioSubmixStatus(dumpsysStdout: healthyRemoteSubmix)
        XCTAssertEqual(s3.remoteSubmixVolume, 12)
        XCTAssertEqual(s3.shouldAttemptUnmute, false)
        XCTAssertEqual(s3.isRemoteSubmixZero, false)
        XCTAssertEqual(s3.isRemoteSubmixLow, false)
        XCTAssertNil(s3.warning)

        let s4 = try client.audioSubmixStatus(dumpsysStdout: mutedSpeakerZero)
        XCTAssertEqual(s4.speakerVolume, 0)
        XCTAssertEqual(s4.remoteSubmixVolume, 0)
        XCTAssertEqual(s4.shouldAttemptUnmute, false)

        XCTAssertFalse(try client.audioSubmixStatus(dumpsysStdout: "").found)
        XCTAssertFalse(try client.audioSubmixStatus(dumpsysStdout: "garbage output").found)
        XCTAssertFalse(try client.audioSubmixStatus(dumpsysStdout: "- STREAM_MUSIC:\n   Devices: speaker\n").found)
    }

    func testRustUnmuteRemoteSubmixDispatchesKeycode164OnceAndWarnsWhenZero() async throws {
        let client = try requireCoreClient()

        // Case 1: muted with speaker=18, stays remote_submix=0 after keyevent 164 -> warns once.
        let stub1 = try makeStubAdbScript(body: """
        UNMUTED="$LOG.unmuted"
        printf '%s\\n' "$*" >> "$LOG"
        case "$*" in
          *"dumpsys audio"*)
            if [ ! -f "$UNMUTED" ]; then
              cat <<'EOF'
        \(mutedWithSpeakerAndZeroSubmix)
        EOF
            else
              cat <<'EOF'
        \(unmutedZeroSubmix)
        EOF
            fi
            ;;
          *"input keyevent 164"*)
            echo 1 > "$UNMUTED"
            exit 0
            ;;
          *)
            exit 9
            ;;
        esac
        """)
        defer { try? FileManager.default.removeItem(at: stub1.dir) }

        let warn1 = await RemoteSubmixVolumeHelper.checkAndRemediate(
            client: client,
            adbPath: stub1.script.path,
            serial: "SER1",
            settleMs: 0
        )
        XCTAssertEqual(warn1, RemoteSubmixVolumeHelper.zeroVolumeWarningMessage)
        let log1 = try String(contentsOf: stub1.log, encoding: .utf8)
        XCTAssertTrue(log1.contains("input keyevent 164"))
        XCTAssertFalse(log1.contains("media_session"))
        XCTAssertEqual(log1.components(separatedBy: "input keyevent 164").count - 1, 1)

        // Case 2: unmuted with remote_submix=0 -> does NOT send keyevent 164, still warns.
        let stub2 = try makeStubAdbScript(body: """
        printf '%s\\n' "$*" >> "$LOG"
        cat <<'EOF'
        \(unmutedZeroSubmix)
        EOF
        """)
        defer { try? FileManager.default.removeItem(at: stub2.dir) }
        let warn2 = await RemoteSubmixVolumeHelper.checkAndRemediate(
            client: client,
            adbPath: stub2.script.path,
            serial: "SER1",
            settleMs: 0
        )
        XCTAssertEqual(warn2, RemoteSubmixVolumeHelper.zeroVolumeWarningMessage)
        let log2 = try String(contentsOf: stub2.log, encoding: .utf8)
        XCTAssertFalse(log2.contains("input keyevent"))

        // Case 3: healthy remote_submix=12 -> no unmute, no warning.
        let stub3 = try makeStubAdbScript(body: """
        printf '%s\\n' "$*" >> "$LOG"
        cat <<'EOF'
        \(healthyRemoteSubmix)
        EOF
        """)
        defer { try? FileManager.default.removeItem(at: stub3.dir) }
        let warn3 = await RemoteSubmixVolumeHelper.checkAndRemediate(
            client: client,
            adbPath: stub3.script.path,
            serial: "SER1",
            settleMs: 0
        )
        XCTAssertNil(warn3)
        let log3 = try String(contentsOf: stub3.log, encoding: .utf8)
        XCTAssertFalse(log3.contains("input keyevent"))

        // Case 3b: unmuted low remote_submix=6/25 -> warns suggesting Playback (App Audio).
        let stubLow = try makeStubAdbScript(body: """
        printf '%s\\n' "$*" >> "$LOG"
        cat <<'EOF'
        - STREAM_MUSIC:
           Muted: false
           Min: 0
           Max: 25
           Current: 2 (speaker): 18, 8000 (remote_submix): 6
        EOF
        """)
        defer { try? FileManager.default.removeItem(at: stubLow.dir) }
        let warnLow = await RemoteSubmixVolumeHelper.checkAndRemediate(
            client: client,
            adbPath: stubLow.script.path,
            serial: "SER1",
            settleMs: 0
        )
        XCTAssertEqual(warnLow, RemoteSubmixVolumeHelper.lowVolumeWarningMessage)

        // Case 4: cancelled task or ineligible session after status read MUST NEVER call unmuteRemoteSubmix.
        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            var unmuteCalls = 0
            func inc() {
                lock.lock()
                unmuteCalls += 1
                lock.unlock()
            }
        }
        let counter = CallCounter()
        let mutedSample = mutedWithSpeakerAndZeroSubmix
        let cancelledWarn = await RemoteSubmixVolumeHelper.checkAndRemediate(
            fetchStatus: {
                try? client.audioSubmixStatus(dumpsysStdout: mutedSample)
            },
            performUnmute: {
                counter.inc()
                return nil
            },
            isStillEligible: { false },
            isCancelled: { false }
        )
        XCTAssertNil(cancelledWarn)
        XCTAssertEqual(counter.unmuteCalls, 0)

        let taskCancelledWarn = await RemoteSubmixVolumeHelper.checkAndRemediate(
            fetchStatus: {
                XCTFail("fetchStatus must not run when already cancelled")
                return nil
            },
            performUnmute: {
                counter.inc()
                return nil
            },
            isStillEligible: { true },
            isCancelled: { true }
        )
        XCTAssertNil(taskCancelledWarn)
        XCTAssertEqual(counter.unmuteCalls, 0)

        // Serial-validation error JSON omits `unmute_attempted` and must decode cleanly.
        let badSerialRes = try client.unmuteRemoteSubmix(adbPath: stub3.script.path, serial: "--bad")
        XCTAssertFalse(badSerialRes.ok)
        XCTAssertFalse(badSerialRes.unmuted)
        XCTAssertNil(badSerialRes.unmuteAttempted)
        XCTAssertNil(badSerialRes.cancelled)

        // Cancel API: requestId 0 returns false; pre-cancelled requestId skips keyevent 164.
        XCTAssertFalse(client.cancelAdbRequest(0))
        let stub4 = try makeStubAdbScript(body: """
        printf '%s\\n' "$*" >> "$LOG"
        cat <<'EOF'
        \(mutedWithSpeakerAndZeroSubmix)
        EOF
        """)
        defer { try? FileManager.default.removeItem(at: stub4.dir) }
        let cancelId: UInt64 = 99_4040
        XCTAssertTrue(client.cancelAdbRequest(cancelId))
        let cancelledRes = try client.unmuteRemoteSubmix(
            adbPath: stub4.script.path,
            serial: "SER1",
            settleMs: 0,
            requestId: cancelId
        )
        XCTAssertFalse(cancelledRes.ok)
        XCTAssertEqual(cancelledRes.cancelled, true)
        XCTAssertEqual(cancelledRes.unmuteAttempted, false)
        XCTAssertFalse(cancelledRes.unmuted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stub4.log.path))
    }

    @MainActor
    func testPlaybackAudioSourcePresetConfigEncoding() throws {
        XCTAssertEqual(AudioSourcePreset.allCases, [.playback, .playbackDup, .output, .mic])
        XCTAssertEqual(AudioSourcePreset.playback.title, SpinaStrings.tr("settings_audio_playback"))
        XCTAssertEqual(AudioSourcePreset.playback.scrcpyAudioSource, "playback")
        XCTAssertFalse(AudioSourcePreset.playback.audioDup)
        XCTAssertEqual(AudioSourcePreset.playbackDup.title, SpinaStrings.tr("settings_audio_playback_dup"))
        XCTAssertTrue(AudioSourcePreset.playbackDup.audioDup)
        XCTAssertEqual(AudioSourcePreset.output.title, SpinaStrings.tr("settings_audio_output"))
        XCTAssertEqual(AudioSourcePreset.normalize(nil), .playback)
        XCTAssertEqual(AudioSourcePreset.normalize("playback"), .playback)
        XCTAssertEqual(AudioSourcePreset.normalize("output"), .output)
        XCTAssertEqual(AudioSourcePreset.normalize("unknown"), .playback)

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

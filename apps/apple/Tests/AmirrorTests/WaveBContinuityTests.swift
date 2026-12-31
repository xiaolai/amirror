import AmirrorCoreFFI
@testable import AmirrorMac
import AVFoundation
import Foundation
import XCTest

final class WaveBContinuityTests: XCTestCase {
    @MainActor
    func testWirelessPairingCredentialsAndQrPayloadFormat() {
        let a = WirelessAdbHelper.generatePairingCredentials()
        let b = WirelessAdbHelper.generatePairingCredentials()
        XCTAssertNotEqual(a.serviceName, b.serviceName)
        XCTAssertNotEqual(a.password, b.password)
        XCTAssertTrue(a.serviceName.hasPrefix("amirror-"))
        XCTAssertEqual(a.serviceName.count, "amirror-".count + 8)
        XCTAssertEqual(a.password.count, 16)
        XCTAssertEqual(a.qrPayload, "WIFI:T:ADB;S:\(a.serviceName);P:\(a.password);;")

        let hexOnly = CharacterSet(charactersIn: "0123456789abcdef")
        XCTAssertTrue(a.serviceName.dropFirst("amirror-".count).unicodeScalars.allSatisfy { hexOnly.contains($0) })
        XCTAssertTrue(a.password.unicodeScalars.allSatisfy { hexOnly.contains($0) })
        XCTAssertNotNil(WirelessAdbSheet.makeQRCode(a.qrPayload))
    }

    func testWirelessEndpointAndPairingCodeValidation() {
        XCTAssertEqual(WirelessAdbHelper.validateHostPort("192.0.2.42:5555"), "192.0.2.42:5555")
        XCTAssertEqual(WirelessAdbHelper.validateHostPort(" 198.51.100.10:37123 "), "198.51.100.10:37123")
        XCTAssertEqual(WirelessAdbHelper.validateHostPort("pixel.local:5555"), "pixel.local:5555")
        XCTAssertEqual(WirelessAdbHelper.validateHostPort("[fe80::1]:5555"), "[fe80::1]:5555")

        XCTAssertNil(WirelessAdbHelper.validateHostPort(""))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.42"))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.42:0"))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.42:70000"))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.999:5555"))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("127.0.0.1:5555"))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.42:5555;id"))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("bad host:5555"))

        XCTAssertEqual(WirelessAdbHelper.validatePairingCode("123456"), "123456")
        XCTAssertNil(WirelessAdbHelper.validatePairingCode("12345"))
        XCTAssertNil(WirelessAdbHelper.validatePairingCode("12345a"))
        XCTAssertNil(WirelessAdbHelper.validatePairingCode("1234567"))
    }

    func testWlanIPv4ParserAndFriendlyErrors() {
        let ipAddr = """
        14: wlan0: <BROADCAST,MULTICAST,UP,LOWER_UP> mtu 1500
            inet 192.0.2.42/24 brd 192.0.2.255 scope global dynamic wlan0
               valid_lft 3500sec preferred_lft 3500sec
        """
        XCTAssertEqual(WirelessAdbHelper.parseWlanIPv4(ipAddrOutput: ipAddr), "192.0.2.42")

        let loopbackOnly = "    inet 127.0.0.1/8 scope host lo"
        let routeFallback = "192.0.2.0/24 dev wlan0 proto kernel scope link src 192.0.2.88"
        XCTAssertEqual(
            WirelessAdbHelper.parseWlanIPv4(ipAddrOutput: loopbackOnly, ipRouteOutput: routeFallback),
            "192.0.2.88"
        )
        XCTAssertNil(WirelessAdbHelper.parseWlanIPv4(ipAddrOutput: loopbackOnly, ipRouteOutput: ""))
        XCTAssertNil(WirelessAdbHelper.parseWlanIPv4(ipAddrOutput: "inet 999.0.2.1/24"))

        XCTAssertTrue(WirelessAdbHelper.friendlyErrorMessage("error: connection refused").localizedCaseInsensitiveContains("unlock"))
        XCTAssertTrue(WirelessAdbHelper.friendlyErrorMessage("Failed to authenticate").localizedCaseInsensitiveContains("6-digit"))
        XCTAssertTrue(WirelessAdbHelper.friendlyErrorMessage("No route to host").localizedCaseInsensitiveContains("unreachable"))
    }

    func testSavedWirelessEndpointPersistence() throws {
        let suite = "local.adbmirror.waveb.ep.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let ep = SavedWirelessEndpoint(alias: "Pixel Home", hostPort: "192.0.2.42:5555", hardwareSerial: "HW123")
        SavedWirelessEndpointStore.save([ep], to: defaults)
        let loaded = SavedWirelessEndpointStore.load(from: defaults)
        XCTAssertEqual(loaded, [ep])
    }

    func testPinchGeometrySymmetryClampingAndSequence() {
        var helper = PinchGestureHelper()
        let down = helper.begin(anchorX: 0.5, anchorY: 0.5)
        XCTAssertEqual(down.count, 2)
        XCTAssertEqual(down.map(\.pointerId), [1, 2])
        XCTAssertEqual(down.map(\.action), [0, 0])
        XCTAssertEqual(down[0].x + down[1].x, 1.0, accuracy: 0.0001)
        XCTAssertLessThan(down[0].x, down[1].x)

        let zoomIn = helper.change(magnification: 0.5)
        XCTAssertEqual(zoomIn.map(\.action), [2, 2])
        XCTAssertLessThan(zoomIn[0].x, down[0].x)
        XCTAssertGreaterThan(zoomIn[1].x, down[1].x)

        // Extreme edge anchor clamps strictly to [0, 1].
        var edge = PinchGestureHelper()
        _ = edge.begin(anchorX: 0.02, anchorY: 1.5)
        let edgeMove = edge.change(magnification: 5.0)
        XCTAssertGreaterThanOrEqual(edgeMove[0].x, 0.0)
        XCTAssertLessThanOrEqual(edgeMove[1].x, 1.0)
        XCTAssertEqual(edgeMove[0].y, 1.0)

        let up = helper.end()
        XCTAssertEqual(up.map(\.pointerId), [2, 1])
        XCTAssertEqual(up.map(\.action), [1, 1])
        XCTAssertTrue(helper.end().isEmpty)

        // Flex virtual display sizing clamps and forces even dimensions.
        let flex = PinchGestureHelper.normalizeFlexDisplaySize(width: 540.5, height: 901, backingScale: 2)
        XCTAssertEqual(flex?.width, 1080)
        XCTAssertEqual(flex?.height, 1802)
        let tiny = PinchGestureHelper.normalizeFlexDisplaySize(width: 100, height: 100, backingScale: 1)
        XCTAssertEqual(tiny?.width, 320)
        XCTAssertEqual(tiny?.height, 320)
        let huge = PinchGestureHelper.normalizeFlexDisplaySize(width: 5000, height: 3000, backingScale: 2)
        XCTAssertEqual(huge?.width, 4096)
        XCTAssertEqual(huge?.height, 4096)
        XCTAssertNil(PinchGestureHelper.normalizeFlexDisplaySize(width: 0, height: 500, backingScale: 2))
    }

    @MainActor
    func testDeviceProfileStoreIsolationAndPerDeviceClipboardToggle() throws {
        let suite = "local.adbmirror.waveb.prof.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(coreClient: nil, defaults: defaults)
        state.videoCodec = "h264"
        state.targetFps = 60
        state.audioSourcePreset = AudioSourcePreset.output.rawValue
        state.clipboardSyncMode = "textOnly"

        let phoneA = AndroidDeviceRow(id: "192.0.2.10:5555", serial: "192.0.2.10:5555", displayName: "Phone A", transportLabel: "Wi-Fi", online: true, resolution: "Auto")
        let phoneB = AndroidDeviceRow(id: "USB-B", serial: "USB-B", displayName: "Phone B", transportLabel: "USB", online: true, resolution: "Auto")
        state.devices = [phoneA, phoneB]

        state.selectedDeviceId = phoneA.id
        state.videoCodec = "h265"
        state.targetFps = 120
        state.audioSourcePreset = AudioSourcePreset.playbackDup.rawValue
        state.deviceClipboardAutoSyncEnabled = false

        // Switching to Phone B falls back cleanly to global defaults without leaking Phone A overrides.
        state.selectedDeviceId = phoneB.id
        XCTAssertEqual(state.videoCodec, "h264")
        XCTAssertEqual(state.targetFps, 60)
        XCTAssertEqual(state.audioSourcePreset, AudioSourcePreset.output.rawValue)
        XCTAssertTrue(state.deviceClipboardAutoSyncEnabled)

        // Build config reflects per-device audio_source + audio_dup + codec.
        let cfgA = try state.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: phoneA.serial,
            serverJarPath: "/tmp/scrcpy-server",
            hardwareId: nil,
            clipboardAgentAvailable: true
        )
        let objA = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgA) as? [String: Any])
        XCTAssertEqual(objA["video_codec"] as? String, "h265")
        XCTAssertEqual(objA["max_fps"] as? Int, 120)
        XCTAssertEqual(objA["audio_source"] as? String, "playback")
        XCTAssertEqual(objA["audio_dup"] as? Bool, true)
        XCTAssertEqual(objA["clipboard_autosync"] as? Bool, false)

        let cfgB = try state.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: phoneB.serial,
            serverJarPath: "/tmp/scrcpy-server",
            clipboardAgentAvailable: true
        )
        let objB = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgB) as? [String: Any])
        XCTAssertEqual(objB["video_codec"] as? String, "h264")
        XCTAssertEqual(objB["audio_source"] as? String, "output")
        XCTAssertEqual(objB["audio_dup"] as? Bool, false)
        XCTAssertEqual(objB["clipboard_autosync"] as? Bool, true)

        // Reload persists Phone A overrides keyed by hardware serial when provided.
        let store = DeviceProfileStore(defaults: defaults)
        store.update(forKey: "RO_SERIAL_A") {
            $0.videoCodec = "h265"
            $0.clipboardAutoSyncEnabled = false
        }
        let reloadedStore = DeviceProfileStore(defaults: defaults)
        XCTAssertEqual(reloadedStore.profile(forKey: "RO_SERIAL_A")?.videoCodec, "h265")
        XCTAssertEqual(reloadedStore.profile(forKey: "RO_SERIAL_A")?.clipboardAutoSyncEnabled, false)

        // Reset restores defaults.
        state.selectedDeviceId = phoneA.id
        XCTAssertTrue(state.selectedDeviceHasProfileOverrides)
        state.resetSelectedDeviceProfile()
        XCTAssertFalse(state.selectedDeviceHasProfileOverrides)
        XCTAssertEqual(state.videoCodec, "h264")
        XCTAssertTrue(state.deviceClipboardAutoSyncEnabled)
    }

    func testAudioOutputEngineGainAndMuteMath() {
        XCTAssertEqual(AudioOutputEngine.effectiveGain(gain: 0.75, isMuted: false), 0.75)
        XCTAssertEqual(AudioOutputEngine.effectiveGain(gain: 0.75, isMuted: true), 0.0)
        XCTAssertEqual(AudioOutputEngine.effectiveGain(gain: 2.0, isMuted: false), 1.0)
        XCTAssertEqual(AudioOutputEngine.effectiveGain(gain: -0.5, isMuted: false), 0.0)
        XCTAssertEqual(AudioOutputEngine.effectiveGain(gain: .nan, isMuted: false), 0.0)

        var left = [Float](repeating: 0, count: 4)
        var right = [Float](repeating: 0, count: 4)
        var scratch = [Float](repeating: 0, count: 8)
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(abl.unsafeMutablePointer) }
        let stride = MemoryLayout<Float>.stride

        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                scratch.withUnsafeMutableBufferPointer { sc in
                    abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(4 * stride), mData: lBuf.baseAddress)
                    abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(4 * stride), mData: rBuf.baseAddress)
                    AudioOutputEngine.fillAudioBufferList(abl, frameCount: 4, scratchInterleaved: sc.baseAddress!, scratchMaxFrames: 4, gain: 0.5) { out, count in
                        for i in 0..<Int(count) {
                            out[i * 2] = 0.8
                            out[i * 2 + 1] = -0.4
                        }
                        return count
                    }
                    XCTAssertEqual(Array(lBuf), [0.4, 0.4, 0.4, 0.4])
                    XCTAssertEqual(Array(rBuf), [-0.2, -0.2, -0.2, -0.2])

                    AudioOutputEngine.fillAudioBufferList(abl, frameCount: 4, scratchInterleaved: sc.baseAddress!, scratchMaxFrames: 4, gain: 0.0) { out, count in
                        for i in 0..<Int(count) {
                            out[i * 2] = 0.8
                            out[i * 2 + 1] = -0.4
                        }
                        return count
                    }
                    XCTAssertEqual(Array(lBuf), [0, 0, 0, 0])
                    XCTAssertEqual(Array(rBuf), [0, 0, 0, 0])
                }
            }
        }
    }

    func testDeviceBatteryInfoParser() {
        let chargingDump = """
        Current Battery Service state:
          AC powered: false
          USB powered: true
          Wireless powered: false
          status: 2
          level: 84
          scale: 100
        """
        let info = DeviceBatteryInfo.parse(dumpsysOutput: chargingDump)
        XCTAssertEqual(info?.percentage, 84)
        XCTAssertEqual(info?.isCharging, true)
        XCTAssertEqual(info?.symbolName, "battery.100percent.bolt")

        let unpluggedDump = """
          AC powered: false
          USB powered: false
          Wireless powered: false
          status: 3
          level: 19
          scale: 100
        """
        let low = DeviceBatteryInfo.parse(dumpsysOutput: unpluggedDump)
        XCTAssertEqual(low?.percentage, 19)
        XCTAssertEqual(low?.isCharging, false)
        XCTAssertEqual(low?.symbolName, "battery.25percent")

        XCTAssertNil(DeviceBatteryInfo.parse(dumpsysOutput: "scale: 0\nlevel: 10"))
        XCTAssertNil(DeviceBatteryInfo.parse(dumpsysOutput: "garbage"))
    }

    func testUrlHandoffValidationAndPosixEscaping() throws {
        let ok = try XCTUnwrap(UrlHandoffHelper.validate(" https://example.com/a?b=1&c='x' "))
        XCTAssertEqual(ok.scheme, "https")
        XCTAssertNotNil(UrlHandoffHelper.validate("http://example.org/test"))

        XCTAssertNil(UrlHandoffHelper.validate(""))
        XCTAssertNil(UrlHandoffHelper.validate("javascript:alert(1)"))
        XCTAssertNil(UrlHandoffHelper.validate("file:///etc/passwd"))
        XCTAssertNil(UrlHandoffHelper.validate("intent://foo#Intent;end"))
        XCTAssertNil(UrlHandoffHelper.validate("https://"))
        XCTAssertNil(UrlHandoffHelper.validate("https://example.com/bad path"))
        XCTAssertNil(UrlHandoffHelper.validate("https://example.com/\nid"))

        let args = UrlHandoffHelper.buildAdbArgs(serial: "SER1", url: ok)
        XCTAssertEqual(args.first, "-s")
        XCTAssertEqual(args.last, "'https://example.com/a?b=1&c='\\''x'\\'''")
        XCTAssertEqual(UrlHandoffHelper.posixSingleQuote("a'b"), "'a'\\''b'")
        XCTAssertEqual(UrlHandoffHelper.clipboardPrefillURL(from: "javascript:alert(1)"), "")
        XCTAssertEqual(UrlHandoffHelper.clipboardPrefillURL(from: "https://example.com"), "https://example.com")
    }

    func testMenuCommandCatalogHasZeroDuplicateShortcuts() {
        var seen: [MenuShortcut: MenuCommandID] = [:]
        for cmd in MenuCommandID.allCases {
            guard let sc = MenuCommandCatalog.shortcut(cmd) else { continue }
            if let existing = seen[sc] {
                XCTFail("Duplicate shortcut \(sc) shared by \(existing) and \(cmd)")
            }
            seen[sc] = cmd
        }
        XCTAssertEqual(MenuCommandCatalog.shortcut(.connectWireless), MenuShortcut(key: "w", modifiers: [.command, .shift]))
        XCTAssertEqual(MenuCommandCatalog.shortcut(.openUrlOnPhone), MenuShortcut(key: "u", modifiers: [.command, .shift]))
        XCTAssertEqual(MenuCommandCatalog.shortcut(.toggleWindowMute), MenuShortcut(key: "m", modifiers: [.command, .option]))
    }

    @MainActor
    func testMirrorWindowControllerMutePinchAndFlexResize() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        let controller = MirrorWindowController(
            title: "Wave B Test",
            deviceSerial: "SER_WAVE_B",
            displayId: 0,
            client: client,
            mirrorSessionId: sid
        )
        defer {
            controller.window?.orderOut(nil)
            _ = client.releaseMirrorSession(sid)
        }
        XCTAssertFalse(controller.isAudioMuted)
        XCTAssertTrue(controller.toggleAudioMute())
        XCTAssertTrue(controller.isAudioMuted)
        controller.setAudioVolume(0.5)
        XCTAssertEqual(controller.audioVolume, 0.5)
        XCTAssertFalse(controller.isAudioMuted)

        controller.isFlexDisplay = true
        let resized = controller.windowWillResize(try XCTUnwrap(controller.window), to: NSSize(width: 900, height: 600))
        XCTAssertEqual(resized.width, 900, accuracy: 2)
    }

    func testWirelessCoordinatorConnectAttemptGating() {
        XCTAssertFalse(
            WirelessPairingCoordinator.shouldAttemptConnect(
                serviceName: "adb-other",
                resolvedHost: "192.0.2.99",
                expectedPairedHost: "192.0.2.42",
                attempted: []
            ),
            "Mismatched IP must not start connect"
        )
        XCTAssertTrue(
            WirelessPairingCoordinator.shouldAttemptConnect(
                serviceName: "adb-pixel",
                resolvedHost: "192.0.2.42%en0",
                expectedPairedHost: "192.0.2.42",
                attempted: []
            ),
            "Matching IP (ignoring zone ID) should connect"
        )
        XCTAssertFalse(
            WirelessPairingCoordinator.shouldAttemptConnect(
                serviceName: "adb-pixel",
                resolvedHost: "192.0.2.42",
                expectedPairedHost: "192.0.2.42",
                attempted: ["connect:adb-pixel"]
            ),
            "Already-attempted connect service must be skipped"
        )
    }

    @MainActor
    func testEnableWirelessAdbRetryDelaysAndBoundedAttempts() async {
        XCTAssertEqual(
            MirrorMetrics.usbTcpipRetryDelaysNanoseconds,
            [1_000_000_000, 1_500_000_000, 2_000_000_000]
        )

        final class Box: @unchecked Sendable {
            var sleeps: [UInt64] = []
            var calls = 0
        }
        let box1 = Box()
        let okThird = await AppState.connectWithRetry(
            delaysNanoseconds: MirrorMetrics.usbTcpipRetryDelaysNanoseconds,
            sleep: { box1.sleeps.append($0) }
        ) {
            box1.calls += 1
            return box1.calls < 3
                ? .failure(AmirrorMessageError("refused \(box1.calls)"))
                : .success("192.0.2.42:5555")
        }
        XCTAssertEqual(okThird, .success("192.0.2.42:5555"))
        XCTAssertEqual(box1.calls, 3)
        XCTAssertEqual(box1.sleeps, [1_000_000_000, 1_500_000_000, 2_000_000_000])

        let box2 = Box()
        let okFirst = await AppState.connectWithRetry(
            delaysNanoseconds: MirrorMetrics.usbTcpipRetryDelaysNanoseconds,
            sleep: { box2.sleeps.append($0) }
        ) {
            box2.calls += 1
            return .success("192.0.2.42:5555")
        }
        XCTAssertEqual(okFirst, .success("192.0.2.42:5555"))
        XCTAssertEqual(box2.calls, 1)
        XCTAssertEqual(box2.sleeps, [1_000_000_000])

        let box3 = Box()
        let failAll = await AppState.connectWithRetry(
            delaysNanoseconds: MirrorMetrics.usbTcpipRetryDelaysNanoseconds,
            sleep: { box3.sleeps.append($0) }
        ) {
            box3.calls += 1
            return .failure(AmirrorMessageError("fail \(box3.calls)"))
        }
        XCTAssertEqual(failAll, .failure(AmirrorMessageError("fail 3")))
        XCTAssertEqual(box3.calls, 3)
    }

    func testResetProfileMatchesAllWindowsSharingHardwareSerial() {
        let windows: [(sessionId: UInt64, serial: String, isCastMode: Bool)] = [
            (1, "USB-PIXEL", false),
            (2, "192.0.2.42:5555", false),
            (3, "192.0.2.42:5555", true),
            (4, "USB-OTHER", false),
        ]
        let hwMap = [
            "USB-PIXEL": "RO_PIXEL_10A",
            "192.0.2.42:5555": "RO_PIXEL_10A",
            "USB-OTHER": "RO_S25",
        ]
        XCTAssertEqual(
            AppState.matchingMirrorSessionIds(
                forProfileKey: "RO_PIXEL_10A",
                windows: windows,
                hardwareSerials: hwMap
            ),
            [1, 2]
        )
    }

    func testUrlHandoffQuotesShellMetacharactersForRemotePosixSh() throws {
        let tricky = try XCTUnwrap(UrlHandoffHelper.validate("https://example.com/p?a=1&b='x';$(id)"))
        let args = UrlHandoffHelper.buildAdbArgs(serial: "SER1", url: tricky)
        let dIdx = try XCTUnwrap(args.firstIndex(of: "-d"))
        let quoted = args[dIdx + 1]
        XCTAssertTrue(quoted.hasPrefix("'") && quoted.hasSuffix("'"))
        XCTAssertEqual(quoted, "'https://example.com/p?a=1&b='\\''x'\\'';$(id)'")
    }
}

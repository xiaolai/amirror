import AmirrorCoreFFI
@testable import AmirrorMac
import AVFoundation
import Foundation
import XCTest

final class WaveBContinuityTests: XCTestCase {
    private func requireCoreClient(profilePath: String? = nil) throws -> AmirrorCoreClient {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        return try AmirrorCoreClient(libraryPath: env, profilePath: profilePath)
    }

    private func makeStubAdbScript(body: String) throws -> (dir: URL, script: URL, log: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amirror-stub-adb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let log = dir.appendingPathComponent("argv.log")
        let script = dir.appendingPathComponent("adb")
        let content = "#!/bin/sh\nLOG='\(log.path)'\n\(body)\n"
        try content.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (dir, script, log)
    }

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

    func testWirelessEndpointAndPairingCodeValidation() throws {
        let client = try requireCoreClient()
        XCTAssertEqual(WirelessAdbHelper.validateHostPort("192.0.2.42:5555", client: client), "192.0.2.42:5555")
        XCTAssertEqual(WirelessAdbHelper.validateHostPort(" 198.51.100.10:37123 ", client: client), "198.51.100.10:37123")
        XCTAssertEqual(WirelessAdbHelper.validateHostPort("pixel.local:5555", client: client), "pixel.local:5555")
        XCTAssertEqual(WirelessAdbHelper.validateHostPort("[fe80::1]:5555", client: client), "[fe80::1]:5555")

        XCTAssertNil(WirelessAdbHelper.validateHostPort("", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.42", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.42:0", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.42:70000", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.999:5555", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("127.0.0.1:5555", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("0.0.0.0:5555", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("[::1]:5555", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("localhost:5555", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("192.0.2.42:5555;id", client: client))
        XCTAssertNil(WirelessAdbHelper.validateHostPort("bad host:5555", client: client))
        XCTAssertEqual(try client.validateWifiAdbEndpoint("192.0.2.9"), .success("192.0.2.9:5555"))
        if case .success = try client.validateWifiAdbEndpoint("--version") {
            XCTFail("Leading dash host must fail")
        }

        XCTAssertEqual(WirelessAdbHelper.validatePairingCode("123456", client: client), "123456")
        XCTAssertEqual(WirelessAdbHelper.validatePairingCode("456-789", client: client), "456789")
        XCTAssertNil(WirelessAdbHelper.validatePairingCode("12345", client: client))
        XCTAssertNil(WirelessAdbHelper.validatePairingCode("12345a", client: client))
        XCTAssertNil(WirelessAdbHelper.validatePairingCode("1234567", client: client))
        XCTAssertEqual(
            try client.validatePairingCode("0123456789abcdef", allowQrPassword: true),
            .success("0123456789abcdef")
        )
        if case .success = try client.validatePairingCode("0123456789abcdef", allowQrPassword: false) {
            XCTFail("16-hex QR password must be rejected when allowQrPassword is false")
        }
        let qrStub = try makeStubAdbScript(body: """
        printf 'ARGV:%s\\n' "$*" > "$LOG"
        cat >> "$LOG"
        echo 'Successfully paired to 192.0.2.42:37123'
        """)
        defer { try? FileManager.default.removeItem(at: qrStub.dir) }
        let qrPair = try client.wifiPair(
            adbPath: qrStub.script.path,
            endpoint: "192.0.2.42:37123",
            code: "0123456789abcdef",
            allowQrPassword: true,
            rejectLoopback: true
        )
        XCTAssertTrue(qrPair.ok, qrPair.message)
        let qrLog = try String(contentsOf: qrStub.log, encoding: .utf8)
        let qrLines = qrLog.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertFalse(qrLines[0].contains("0123456789abcdef"), "QR password must travel via stdin, never argv")
        XCTAssertTrue(qrLog.contains("0123456789abcdef"))
        let loopbackRejected = try client.wifiPair(
            adbPath: qrStub.script.path,
            endpoint: "127.0.0.1:37123",
            code: "0123456789abcdef",
            allowQrPassword: true,
            rejectLoopback: true
        )
        XCTAssertFalse(loopbackRejected.ok)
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

    func testPinchGeometrySymmetryClampingAndSequence() throws {
        let client = try requireCoreClient()
        var helper = PinchGestureHelper(client: client)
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
        var edge = PinchGestureHelper(client: client)
        _ = edge.begin(anchorX: 0.02, anchorY: 1.5)
        let edgeMove = edge.change(magnification: 5.0)
        XCTAssertGreaterThanOrEqual(edgeMove[0].x, 0.0)
        XCTAssertLessThanOrEqual(edgeMove[1].x, 1.0)
        XCTAssertEqual(edgeMove[0].y, 1.0)

        let up = helper.end()
        XCTAssertEqual(up.map(\.pointerId), [2, 1])
        XCTAssertEqual(up.map(\.action), [1, 1])
        XCTAssertTrue(helper.end().isEmpty)

        // Direct Rust pixel-space pinch helper check.
        let pts = try XCTUnwrap(client.computePinchPoints(cx: 0.5, cy: 0.5, halfSpan: 0.25, angleRad: 0.0, videoW: 1080, videoH: 2400))
        XCTAssertEqual(pts.p1.x, 270.0, accuracy: 0.01)
        XCTAssertEqual(pts.p2.x, 810.0, accuracy: 0.01)
        XCTAssertEqual(pts.p1.y, 1200.0, accuracy: 0.01)

        // Flex virtual display sizing clamps and forces even dimensions via Rust core.
        let flex = PinchGestureHelper.normalizeFlexDisplaySize(width: 540.5, height: 901, backingScale: 2, client: client)
        XCTAssertEqual(flex?.width, 1080)
        XCTAssertEqual(flex?.height, 1802)
        let tiny = PinchGestureHelper.normalizeFlexDisplaySize(width: 100, height: 100, backingScale: 1, client: client)
        XCTAssertEqual(tiny?.width, 320)
        XCTAssertEqual(tiny?.height, 320)
        let huge = PinchGestureHelper.normalizeFlexDisplaySize(width: 5000, height: 3000, backingScale: 2, client: client)
        XCTAssertEqual(huge?.width, 4096)
        XCTAssertEqual(huge?.height, 4096)
        XCTAssertNil(PinchGestureHelper.normalizeFlexDisplaySize(width: 0, height: 500, backingScale: 2, client: client))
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

    func testDeviceBatteryInfoParser() throws {
        let client = try requireCoreClient()
        let chargingDump = """
        Current Battery Service state:
          AC powered: false
          USB powered: true
          Wireless powered: false
          status: 2
          level: 84
          scale: 100
        """
        let info = DeviceBatteryInfo.parse(dumpsysOutput: chargingDump, client: client)
        XCTAssertEqual(info?.percentage, 84)
        XCTAssertEqual(info?.isCharging, true)
        XCTAssertEqual(info?.symbolName, "battery.100percent.bolt")

        // Android BATTERY_STATUS_NOT_CHARGING (4) must override powered == true.
        let chargeLimitedDump = """
          AC powered: false
          USB powered: true
          Wireless powered: true
          status: 4
          level: 80
          scale: 100
        """
        let limited = DeviceBatteryInfo.parse(dumpsysOutput: chargeLimitedDump, client: client)
        XCTAssertEqual(limited?.percentage, 80)
        XCTAssertEqual(limited?.isCharging, false)
        XCTAssertEqual(limited?.wirelessPowered, true)
        XCTAssertEqual(limited?.statusCode, 4)

        let unpluggedDump = """
          AC powered: false
          USB powered: false
          Wireless powered: false
          status: 3
          level: 19
          scale: 100
        """
        let low = DeviceBatteryInfo.parse(dumpsysOutput: unpluggedDump, client: client)
        XCTAssertEqual(low?.percentage, 19)
        XCTAssertEqual(low?.isCharging, false)
        XCTAssertEqual(low?.symbolName, "battery.25percent")

        XCTAssertNil(DeviceBatteryInfo.parse(dumpsysOutput: "garbage", client: client))
    }

    func testUrlHandoffValidationAndPosixEscaping() throws {
        let client = try requireCoreClient()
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
        XCTAssertEqual(UrlHandoffHelper.clipboardPrefillURL(from: "javascript:alert(1)"), "")
        XCTAssertEqual(UrlHandoffHelper.clipboardPrefillURL(from: "https://example.com"), "https://example.com")

        let stub = try makeStubAdbScript(body: """
        printf '%s\\n' "$@" > "$LOG"
        echo 'Starting: Intent { act=android.intent.action.VIEW }'
        """)
        defer { try? FileManager.default.removeItem(at: stub.dir) }

        let badRes = try client.openUrlOnPhone(adbPath: stub.script.path, serial: "SER1", url: "javascript:alert(1)")
        XCTAssertFalse(badRes.ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stub.log.path))

        let res = try client.openUrlOnPhone(
            adbPath: stub.script.path,
            serial: "SER1",
            url: " https://example.com/a?b=1&c='x' "
        )
        XCTAssertTrue(res.ok, res.message)
        let argv = try String(contentsOf: stub.log, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(argv.last, "'https://example.com/a?b=1&c='\\''x'\\'''")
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
        let client = try requireCoreClient()
        let stub = try makeStubAdbScript(body: """
        printf '%s\\n' "$@" > "$LOG"
        echo 'Starting: Intent { act=android.intent.action.VIEW }'
        """)
        defer { try? FileManager.default.removeItem(at: stub.dir) }

        let res = try client.openUrlOnPhone(
            adbPath: stub.script.path,
            serial: "SER1",
            url: "https://example.com/p?a=1&b='x';$(id)"
        )
        XCTAssertTrue(res.ok, res.message)
        let argv = try String(contentsOf: stub.log, encoding: .utf8).split(separator: "\n").map(String.init)
        let dIdx = try XCTUnwrap(argv.firstIndex(of: "-d"))
        let quoted = argv[dIdx + 1]
        XCTAssertTrue(quoted.hasPrefix("'") && quoted.hasSuffix("'"))
        XCTAssertEqual(quoted, "'https://example.com/p?a=1&b='\\''x'\\'';$(id)'")
    }

    func testCoreWrapperAdbOpsListConnectPairTcpip() throws {
        let client = try requireCoreClient()
        let stub = try makeStubAdbScript(body: """
        printf '%s\\n' "$@" > "$LOG"
        if echo "$*" | grep -q ' devices -l'; then
          printf 'List of devices attached\\nR3CR123\\tdevice model:Pixel_10a transport_id:7\\nNOPERM1\\tno permissions transport_id:8\\n'
        elif echo "$*" | grep -q ' connect '; then
          echo 'connected to 192.0.2.42:5555'
        elif echo "$*" | grep -q ' pair '; then
          STDIN_VAL="$(cat)"
          printf 'STDIN:%s\\n' "$STDIN_VAL" >> "$LOG"
          echo 'Successfully paired to 192.0.2.42:37123'
        elif echo "$*" | grep -q ' tcpip '; then
          echo 'restarting in TCP mode port: 5555'
        fi
        """)
        defer { try? FileManager.default.removeItem(at: stub.dir) }

        let listed = try client.listAdbDevices(adbPath: stub.script.path)
        XCTAssertTrue(listed.ok)
        XCTAssertEqual(listed.devices.count, 2)
        XCTAssertEqual(listed.devices[0].displayName, "Pixel 10a")
        XCTAssertEqual(listed.devices[1].state, "no permissions")

        let connected = try client.wifiConnect(adbPath: stub.script.path, endpoint: "192.0.2.42")
        XCTAssertTrue(connected.ok)
        XCTAssertEqual(connected.status, .connected)
        XCTAssertEqual(connected.endpoint, "192.0.2.42:5555")

        let paired = try client.wifiPair(adbPath: stub.script.path, endpoint: "192.0.2.42:37123", code: "456-789")
        XCTAssertTrue(paired.ok)
        let pairLog = try String(contentsOf: stub.log, encoding: .utf8)
        XCTAssertTrue(pairLog.contains("STDIN:456789"))
        XCTAssertFalse(pairLog.split(separator: "\n").dropLast().contains("456789"))

        let tcpip = try client.wifiTcpip(adbPath: stub.script.path, serial: "R3CR123", port: 5555)
        XCTAssertTrue(tcpip.ok)
        XCTAssertEqual(tcpip.port, 5555)
    }

    @MainActor
    func testUserDefaultsMigrationToProfileStoreRoundTripAndBackup() throws {
        let suite = "local.adbmirror.waveb.mig.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amirror-profiles-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let profileFile = dir.appendingPathComponent("profiles.json")

        // Seed legacy UserDefaults with valid ro.serialno, transient ip:port, Wi-Fi endpoint, and tray flag.
        let legacyStore = DeviceProfileStore(defaults: defaults)
        legacyStore.update(forKey: "R3CR1234MIG") {
            $0.videoCodec = "h265"
            $0.targetFps = 120
            $0.audioSource = AudioSourcePreset.playbackDup.rawValue
            $0.clipboardAutoSyncEnabled = false
        }
        legacyStore.update(forKey: "192.0.2.55:5555") {
            $0.videoCodec = "h265"
        }
        let legacyEndpoint = SavedWirelessEndpoint(alias: "Desk Phone", hostPort: "192.0.2.42:5555", hardwareSerial: "R3CR1234MIG")
        SavedWirelessEndpointStore.save([legacyEndpoint], to: defaults)
        defaults.set(false, forKey: AppState.Keys.keepRunningInTray)

        // Failure case: target path is a directory -> must NOT mark migrated.
        let badDir = dir.appendingPathComponent("bad-profiles.json")
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        let badClient = try requireCoreClient(profilePath: badDir.path)
        _ = AppState(coreClient: badClient, defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: AppState.Keys.profileStoreMigratedKey))

        // Success case: creates profiles.json, skips transient ip:port, preserves UserDefaults backup.
        let client = try requireCoreClient(profilePath: profileFile.path)
        let state = AppState(coreClient: client, defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: AppState.Keys.profileStoreMigratedKey))

        let reloaded = try requireCoreClient(profilePath: profileFile.path)
        let snap = try reloaded.getPrefs()
        XCTAssertEqual(snap.global.keepRunningInTray, false)
        XCTAssertEqual(snap.global.savedWifiEndpoints, [.init(alias: "Desk Phone", endpoint: "192.0.2.42:5555")])
        XCTAssertNil(snap.profiles["192.0.2.55:5555"])
        let migProfile = try XCTUnwrap(snap.profiles["R3CR1234MIG"])
        XCTAssertEqual(migProfile.mirrorVideoCodec, "h265")
        XCTAssertEqual(migProfile.mirrorFps, 120)
        XCTAssertEqual(migProfile.mirrorAudioSource, "playbackDup")
        XCTAssertEqual(migProfile.mirrorAudioDup, true)
        XCTAssertEqual(migProfile.mirrorClipboardSyncMode, "off")

        // UserDefaults backup stays intact for rollback.
        XCTAssertEqual(SavedWirelessEndpointStore.load(from: defaults), [legacyEndpoint])
        XCTAssertEqual(DeviceProfileStore(defaults: defaults).profile(forKey: "R3CR1234MIG")?.videoCodec, "h265")

        // Future writes mirror through prefs_set (verify via fresh handle reading disk).
        state.keepRunningInTray = true
        state.saveWirelessEndpoint(alias: "Lab", hostPort: "198.51.100.7:5555")
        let migPhone = AndroidDeviceRow(
            id: "R3CR1234MIG",
            serial: "R3CR1234MIG",
            displayName: "Mig Phone",
            transportLabel: "USB",
            online: true,
            resolution: "Auto"
        )
        state.devices = [migPhone]
        state.selectedDeviceId = migPhone.id
        state.targetFps = 90
        let afterWrite = try requireCoreClient(profilePath: profileFile.path).getPrefs()
        XCTAssertEqual(afterWrite.global.keepRunningInTray, true)
        XCTAssertTrue(afterWrite.global.savedWifiEndpoints.contains(.init(alias: "Lab", endpoint: "198.51.100.7:5555")))
        XCTAssertEqual(afterWrite.profiles["R3CR1234MIG"]?.mirrorFps, 90)
        state.resetSelectedDeviceProfile()
        let afterReset = try requireCoreClient(profilePath: profileFile.path).getPrefs()
        XCTAssertNil(afterReset.profiles["R3CR1234MIG"]?.mirrorVideoCodec)

        // Additive merge: when migrated flag is false and profiles.json already exists, existing entries win.
        let mergeFile = dir.appendingPathComponent("merge.json")
        let seedClient = try requireCoreClient(profilePath: mergeFile.path)
        _ = try seedClient.setPrefs(
            global: .init(
                keepRunningInTray: true,
                lastWifiAdbEndpoint: "192.0.2.99:5555",
                savedWifiEndpoints: [.init(alias: "Existing", endpoint: "192.0.2.99:5555")]
            ),
            serial: "R3CR1234MIG",
            profile: .init(
                mirrorVideoQuality: "Balanced",
                mirrorFps: 60,
                mirrorAudioEnabled: true,
                mirrorAutoReconnect: true,
                mirrorClipboardSyncMode: "textOnly",
                mirrorKeepPhoneScreenAwake: false,
                mirrorWindowZoom: 1.5,
                mirrorVideoCodec: "h264",
                mirrorDirectHidMode: true,
                mirrorWindowMuted: true,
                mirrorWindowVolume: 0.4
            )
        )
        // Reseed conflicting legacy h265 profile in UserDefaults (cleared by resetSelectedDeviceProfile above).
        DeviceProfileStore(defaults: defaults).update(forKey: "R3CR1234MIG") {
            $0.videoCodec = "h265"
        }
        defaults.set(false, forKey: AppState.Keys.profileStoreMigratedKey)
        defaults.set(false, forKey: AppState.Keys.keepRunningInTray)
        let mergeClient = try requireCoreClient(profilePath: mergeFile.path)
        let mergeState = AppState(coreClient: mergeClient, defaults: defaults)
        let merged = try requireCoreClient(profilePath: mergeFile.path).getPrefs()
        XCTAssertEqual(merged.global.keepRunningInTray, true)
        XCTAssertEqual(
            Set(merged.global.savedWifiEndpoints.map(\.endpoint)),
            ["192.0.2.99:5555", "192.0.2.42:5555", "198.51.100.7:5555"]
        )
        XCTAssertEqual(merged.profiles["R3CR1234MIG"]?.mirrorVideoCodec, "h264")
        XCTAssertTrue(mergeState.wirelessEndpoints.contains { $0.hostPort == "192.0.2.99:5555" })

        // Toggling keepRunningInTray preserves core-only endpoints and lastWifiAdbEndpoint.
        mergeState.keepRunningInTray = false
        let afterTrayToggle = try requireCoreClient(profilePath: mergeFile.path).getPrefs()
        XCTAssertEqual(afterTrayToggle.global.keepRunningInTray, false)
        XCTAssertEqual(afterTrayToggle.global.lastWifiAdbEndpoint, "192.0.2.99:5555")
        XCTAssertEqual(
            Set(afterTrayToggle.global.savedWifiEndpoints.map(\.endpoint)),
            ["192.0.2.99:5555", "192.0.2.42:5555", "198.51.100.7:5555"]
        )

        // Updating a single device field patches only that field, preserving core h264 & extended fields.
        mergeState.devices = [migPhone]
        mergeState.selectedDeviceId = migPhone.id
        mergeState.targetFps = 90
        let afterFpsPatch = try requireCoreClient(profilePath: mergeFile.path).getPrefs()
        let patchedProfile = try XCTUnwrap(afterFpsPatch.profiles["R3CR1234MIG"])
        XCTAssertEqual(patchedProfile.mirrorFps, 90)
        XCTAssertEqual(patchedProfile.mirrorVideoCodec, "h264")
        XCTAssertEqual(patchedProfile.mirrorWindowZoom, 1.5)
        XCTAssertEqual(patchedProfile.mirrorDirectHidMode, true)
        XCTAssertEqual(patchedProfile.mirrorWindowMuted, true)
        XCTAssertEqual(patchedProfile.mirrorWindowVolume, 0.4)
    }
}

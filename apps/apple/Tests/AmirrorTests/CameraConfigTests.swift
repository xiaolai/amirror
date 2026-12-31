import AmirrorCoreFFI
@testable import AmirrorMac
import AppKit
import XCTest

final class CameraConfigTests: XCTestCase {
    func testCameraLaunchConfigValidationAndSerialization() {
        let back = CameraLaunchConfig(facing: .back, size: "1280x720", fps: 30, torch: true, zoom: 1.5)
        XCTAssertTrue(back.isValid())
        let backFields = back.toSessionConfigFields()
        XCTAssertEqual(backFields["video_source"] as? String, "camera")
        XCTAssertEqual(backFields["camera_facing"] as? String, "back")
        XCTAssertEqual(backFields["camera_size"] as? String, "1280x720")
        XCTAssertEqual(backFields["camera_fps"] as? Int, 30)
        XCTAssertEqual(backFields["camera_torch"] as? Bool, true)
        XCTAssertEqual(backFields["camera_zoom"] as? Float, 1.5)

        // Front camera automatically clears torch on normalization and rejects raw torch=true.
        var front = CameraLaunchConfig(facing: .front, size: "4208x3072", fps: 60, torch: true)
        XCTAssertFalse(front.torch)
        XCTAssertTrue(front.isValid())
        front.torch = true
        XCTAssertFalse(front.isValid())
        XCTAssertEqual(front.normalized.torch, false)

        // Strict camera_size, fps, and zoom bounds.
        XCTAssertTrue(CameraLaunchConfig.isValidCameraSize("4000x3000"))
        for bad in ["", "0x720", "1280x0", "1280X720", "1280x720;id", "9000x100"] {
            XCTAssertFalse(CameraLaunchConfig.isValidCameraSize(bad), "expected reject for \(bad)")
        }
        XCTAssertFalse(CameraLaunchConfig(facing: .back, size: "bad").isValid())
        XCTAssertFalse(CameraLaunchConfig(facing: .back, fps: 0).isValid())
        XCTAssertFalse(CameraLaunchConfig(facing: .back, fps: 241).isValid())
        XCTAssertFalse(CameraLaunchConfig(facing: .back, zoom: 0).isValid())
        XCTAssertFalse(CameraLaunchConfig(facing: .back, zoom: .nan).isValid())
    }

    @MainActor
    func testBuildSessionConfigJSONForCameraForcesSafeDefaults() throws {
        let suite = "amirror.camera.cfg.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(defaults: defaults)
        state.audioEnabled = true
        state.keepScreenAwake = true
        state.powerOffOnClose = true
        state.autoReconnect = true

        let cam = CameraLaunchConfig(facing: .back, size: "1280x720", fps: 30, torch: true)
        let data = try state.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "PIXEL10A",
            serverJarPath: "/tmp/scrcpy-server",
            displayId: 2,
            startApp: "com.example.ignored",
            newDisplay: VirtualDisplayConfig(width: 720, height: 1280, dpi: 320, flexDisplay: true),
            cameraConfig: cam,
            clipboardAgentAvailable: true
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["video_source"] as? String, "camera")
        XCTAssertEqual(obj["camera_facing"] as? String, "back")
        XCTAssertEqual(obj["camera_size"] as? String, "1280x720")
        XCTAssertEqual(obj["camera_fps"] as? Int, 30)
        XCTAssertEqual(obj["camera_torch"] as? Bool, true)
        XCTAssertEqual(obj["audio_enabled"] as? Bool, false)
        XCTAssertEqual(obj["clipboard_autosync"] as? Bool, false)
        XCTAssertEqual(obj["stay_awake"] as? Bool, false)
        XCTAssertEqual(obj["power_off_on_close"] as? Bool, false)
        XCTAssertEqual(obj["auto_reconnect"] as? Bool, false)
        XCTAssertEqual(obj["max_size"] as? Int, 0)
        XCTAssertNil(obj["start_app"])
        XCTAssertNil(obj["new_display"])
    }

    @MainActor
    func testOpenPhoneCameraMenuShortcutAndCameraModeEnabling() {
        XCTAssertEqual(MenuCommandCatalog.title(.openPhoneCamera), "Open Phone Camera")
        XCTAssertEqual(
            MenuCommandCatalog.shortcut(.openPhoneCamera),
            MenuShortcut(key: "v", modifiers: [.command, .shift])
        )

        let main = NSMenu(title: "Main")
        main.addItem(NSMenuItem(title: "File", action: nil, keyEquivalent: ""))
        main.addItem(NSMenuItem(title: "Window", action: nil, keyEquivalent: ""))
        MenuBarRepair.apply(
            to: main,
            hasActiveMirror: true,
            hasOnlineSelection: true,
            isRecording: false,
            isCameraMode: true
        )
        let deviceMenu = main.items.first { $0.title == MenuCommandCatalog.deviceMenu }?.submenu
        XCTAssertNotNil(deviceMenu)
        let enabled: (MenuCommandID) -> Bool? = { id in
            deviceMenu?.items.first { ($0.representedObject as? String) == id.rawValue }?.isEnabled
        }
        XCTAssertEqual(enabled(.openPhoneCamera), true)
        XCTAssertEqual(enabled(.toggleRecording), true)
        XCTAssertEqual(enabled(.screenshot), true)
        XCTAssertEqual(enabled(.copyScreenshot), true)
        XCTAssertEqual(enabled(.sendText), false)
        XCTAssertEqual(enabled(.back), false)
        XCTAssertEqual(enabled(.home), false)
        XCTAssertEqual(enabled(.screenOff), false)
        XCTAssertEqual(enabled(.rotate), false)
        XCTAssertEqual(enabled(.getClipboard), false)
    }

    @MainActor
    func testOpenCameraTargetNeverFallsThroughToOtherDevice() {
        let devA = AndroidDeviceRow(id: "A", serial: "A", displayName: "Pixel A", transportLabel: "Offline", online: false, resolution: "offline")
        let devB = AndroidDeviceRow(id: "B", serial: "B", displayName: "Pixel B", transportLabel: "USB", online: true, resolution: "Auto")

        XCTAssertEqual(
            AppState.resolveOpenCameraTarget(
                isHubKey: false,
                focusedSerial: "A",
                hubSelectedSerial: "B",
                devices: [devA, devB]
            ),
            .disconnected(name: "Pixel A")
        )
        XCTAssertEqual(
            AppState.resolveOpenCameraTarget(
                isHubKey: true,
                focusedSerial: "B",
                hubSelectedSerial: "A",
                devices: [devA, devB]
            ),
            .disconnected(name: "Pixel A")
        )
        XCTAssertEqual(
            AppState.resolveOpenCameraTarget(
                isHubKey: true,
                focusedSerial: nil,
                hubSelectedSerial: nil,
                devices: [devB]
            ),
            .none
        )
        XCTAssertEqual(
            AppState.resolveOpenCameraTarget(
                isHubKey: false,
                focusedSerial: "B",
                hubSelectedSerial: "A",
                devices: [devA, devB]
            ),
            .device(devB)
        )
    }

    @MainActor
    func testCameraIsolationInAppStateClipboardTrayRecordingAndPendingToken() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let suite = "amirror.camera.iso.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(coreClient: client, defaults: defaults, clipboardAgentBundled: true)
        state.clipboardSyncMode = "textOnly"
        let devA = AndroidDeviceRow(id: "A", serial: "A", displayName: "Pixel A", transportLabel: "USB", online: true, resolution: "Auto")
        let devB = AndroidDeviceRow(id: "B", serial: "B", displayName: "Pixel B", transportLabel: "USB", online: true, resolution: "Auto")
        state.devices = [devA, devB]
        state.selectedDeviceId = "A"

        let camWin = MirrorWindowController(
            title: "Pixel A — Camera",
            deviceSerial: "A",
            client: client,
            mirrorSessionId: 777_011,
            isCameraMode: true,
            cameraConfig: CameraLaunchConfig(facing: .back)
        )
        defer { camWin.stopAndDrain(waitForTeardown: true) }
        camWin.setSessionConnectedForTesting(true)
        camWin.setRecordingForTesting(true)
        state.mirrorWindows[camWin.mirrorSessionId] = camWin

        // Tray recording queries must ignore camera recordings so screen-mirror rows stay unambiguous.
        XCTAssertFalse(state.isDeviceRecording(devA))
        state.toggleRecording(for: devA)
        XCTAssertTrue(camWin.isRecording, "tray toggleRecording must not stop camera recording")

        // ClipboardAgent lifecycle must ignore camera-only sessions.
        state.syncClipboardAgentLifecycleForModeChange()
        XCTAssertFalse(state.clipboardAgentAvailable)
        XCTAssertEqual(state.clipboardAgentStatus, .bundledIdle)

        // Tray camera tap must not retarget selectedDeviceId while a device sheet is open.
        state.activeSheet = .files
        state.handleMenuBarCameraTap(devB)
        XCTAssertEqual(state.selectedDeviceId, "A")
        state.activeSheet = nil

        // Closing a camera window must not clear a pending screen-mirror launch token.
        let screenToken = UUID()
        state.pendingStartTokens["A"] = screenToken
        let camCloseWin = MirrorWindowController(
            title: "Pixel A — Camera 2",
            deviceSerial: "A",
            client: client,
            mirrorSessionId: 777_012,
            isCameraMode: true
        )
        state.mirrorWindows[camCloseWin.mirrorSessionId] = camCloseWin
        // Invoke real production close path: closing a camera window must preserve screen-mirror token
        // and stop any ClipboardAgent state when no non-camera mirror window remains.
        state.clipboardAgentStates["A"] = .active
        state.handleMirrorWindowClosed(camCloseWin.mirrorSessionId)
        XCTAssertEqual(state.pendingStartTokens["A"], screenToken)
        XCTAssertNil(state.clipboardAgentStates["A"], "camera-only session must not keep ClipboardAgent alive")
        camCloseWin.stopAndDrain(waitForTeardown: true)

        // Calling showOrStartCameraMirroring on a disconnected camera window attempts restart (not dead focus).
        camWin.setSessionConnectedForTesting(false)
        state.statusMessage = ""
        state.showOrStartCameraMirroring(devA)
        XCTAssertFalse(state.statusMessage.isEmpty, "disconnected camera window must trigger restart attempt")
    }

    @MainActor
    func testSerializedCameraRestartPreservesRecordingToastAndWatchdogPrecision() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let win = MirrorWindowController(
            title: "Pixel 10a — Camera (Back)",
            deviceSerial: "PIXEL10A",
            client: client,
            mirrorSessionId: 777_020,
            isCameraMode: true,
            cameraConfig: CameraLaunchConfig(facing: .back, torch: false)
        )
        defer { win.stopAndDrain(waitForTeardown: true) }

        final class FlightTracker: @unchecked Sendable {
            private let lock = NSLock()
            var inFlight = 0
            var maxInFlight = 0
            func enter() {
                lock.lock()
                inFlight += 1
                maxInFlight = max(maxInFlight, inFlight)
                lock.unlock()
            }
            func leave() {
                lock.lock()
                inFlight -= 1
                lock.unlock()
            }
        }
        let tracker = FlightTracker()
        var startedFacings: [String] = []
        var completions: [@Sendable (Int32) -> Void] = []
        win.startSessionOverrideForTesting = { data, finish in
            tracker.enter()
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let facing = obj["camera_facing"] as? String {
                startedFacings.append(facing)
            }
            completions.append { rc in
                tracker.leave()
                finish(rc)
            }
        }
        win.onCameraRestartConfig = { cfg in
            try? JSONSerialization.data(withJSONObject: cfg.toSessionConfigFields())
        }

        // Fire 3 rapid requests while #1 is still in flight -> must serialize & coalesce to latest.
        win.flipCamera() // front (starts #1)
        XCTAssertTrue(win.isCameraRestarting)
        XCTAssertEqual(win.flipCameraToolbarItemForTesting()?.isEnabled, false)
        XCTAssertEqual(win.torchToolbarItemForTesting()?.isEnabled, false)
        win.flipCamera() // back (queued)
        win.flipCamera() // front (replaces queued)
        XCTAssertEqual(tracker.maxInFlight, 1)
        XCTAssertEqual(startedFacings, ["front"])

        // Superseded recording finalization toast must still surface without clobbering active state.
        var toasts: [String] = []
        win.onStatusMessage = { toasts.append($0) }
        win.setRecordingForTesting(true, url: URL(fileURLWithPath: "/tmp/new-rec.mp4"))
        win.handleSessionStatusForTesting(
            event: AmirrorCoreClient.StatusEvent.recordingSaved.rawValue,
            message: "/tmp/old-rec.mp4",
            isSupersededGeneration: true
        )
        XCTAssertEqual(toasts.last, "Saved recording: old-rec.mp4")
        XCTAssertTrue(win.isRecording, "superseded toast must not clear newer active recording")
        win.setRecordingForTesting(false, url: nil)

        // Complete #1 -> queued latest ("front") starts, then completes cleanly.
        let exp = expectation(description: "restarts settle")
        completions.removeFirst()(0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            XCTAssertEqual(tracker.maxInFlight, 1)
            XCTAssertEqual(startedFacings, ["front", "front"])
            completions.removeFirst()(0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                XCTAssertFalse(win.isCameraRestarting)
                XCTAssertEqual(win.cameraConfig.facing, .front)
                exp.fulfill()
            }
        }
        wait(for: [exp], timeout: 2.0)

        // Flex resize watchdog: no-op resize does not arm; stale dimensions do not cancel target.
        let flex = MirrorWindowController(
            title: "Flex",
            deviceSerial: "PIXEL10A",
            client: client,
            mirrorSessionId: 777_021
        )
        defer { flex.stopAndDrain(waitForTeardown: true) }
        flex.isFlexDisplay = true
        flex.setSessionConnectedForTesting(true)
        flex.updateNativeSize(CGSize(width: 720, height: 1280))
        flex.sendFlexResizeDisplay(contentSize: CGSize(width: 720, height: 1280), backingScale: 1)
        XCTAssertNil(flex.pendingFlexResizeTargetForTesting(), "no-op resize must not arm watchdog")

        flex.sendFlexResizeDisplay(contentSize: CGSize(width: 900, height: 1600), backingScale: 1)
        XCTAssertEqual(flex.pendingFlexResizeTargetForTesting(), CGSize(width: 900, height: 1600))
        let staleMeta = VideoPacketMeta(
            sessionId: 777_021, ptsUs: 1000, frameSeq: 1,
            width: 800, height: 1400, cropLeft: 0, cropTop: 0, cropRight: 0, cropBottom: 0,
            codec: 0, flags: 0, colorSpace: VideoColorSpaceTag()
        )
        flex.submitEncodedPacket(meta: staleMeta, data: Data())
        XCTAssertEqual(flex.pendingFlexResizeTargetForTesting(), CGSize(width: 900, height: 1600), "stale size must not cancel newer target watchdog")
        let targetMeta = VideoPacketMeta(
            sessionId: 777_021, ptsUs: 2000, frameSeq: 2,
            width: 900, height: 1600, cropLeft: 0, cropTop: 0, cropRight: 0, cropBottom: 0,
            codec: 0, flags: 0, colorSpace: VideoColorSpaceTag()
        )
        flex.submitEncodedPacket(meta: targetMeta, data: Data())
        XCTAssertNil(flex.pendingFlexResizeTargetForTesting(), "matching target dimensions must clear watchdog")
    }

    @MainActor
    func testCameraMirrorWindowToolbarFlipTorchAndInputLock() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let win = MirrorWindowController(
            title: "Pixel 10a — Camera (Back)",
            deviceSerial: "PIXEL10A",
            client: client,
            mirrorSessionId: 777_001,
            isCameraMode: true,
            cameraConfig: CameraLaunchConfig(facing: .back, torch: true)
        )
        defer { win.stopAndDrain(waitForTeardown: true) }

        XCTAssertTrue(win.isCameraMode)
        XCTAssertFalse(win.videoViewForTesting().inputForwardingEnabled)
        XCTAssertEqual(win.setScreenPower(on: false), -3)

        let bar = try XCTUnwrap(win.window?.toolbar)
        XCTAssertEqual(
            win.toolbarDefaultItemIdentifiers(bar).map(\.rawValue),
            [
                NSToolbarItem.Identifier.flexibleSpace.rawValue,
                "camera.flip",
                "camera.torch",
                "mirror.record",
                "camera.snapshot",
                "mirror.pin",
            ]
        )

        let torch = try XCTUnwrap(win.torchToolbarItemForTesting())
        let flip = try XCTUnwrap(win.flipCameraToolbarItemForTesting())
        let snap = try XCTUnwrap(win.snapshotToolbarItemForTesting())
        XCTAssertTrue(torch.isEnabled)
        XCTAssertTrue(flip.isEnabled)
        XCTAssertFalse(snap.isEnabled)

        var seenConfigs: [CameraLaunchConfig] = []
        win.onCameraConfigChanged = { seenConfigs.append($0) }
        win.flipCamera()
        XCTAssertEqual(win.cameraConfig.facing, .front)
        XCTAssertFalse(win.cameraConfig.torch)
        XCTAssertFalse(torch.isEnabled)
        XCTAssertEqual(seenConfigs.last?.facing, .front)

        win.toggleCameraTorch()
        XCTAssertFalse(win.cameraConfig.torch, "torch toggle on front camera must stay off")

        win.flipCamera()
        XCTAssertEqual(win.cameraConfig.facing, .back)
        XCTAssertTrue(torch.isEnabled)
        win.toggleCameraTorch()
        XCTAssertTrue(win.cameraConfig.torch)

        var lastStatus = ""
        win.onStatusMessage = { lastStatus = $0 }
        XCTAssertNil(win.captureSnapshotPNG())
        XCTAssertFalse(win.saveSnapshot())
        XCTAssertEqual(lastStatus, "No camera frame available yet")

        win.setSessionConnectedForTesting(true)
        XCTAssertTrue(snap.isEnabled)

        // Snapshot filename collision handling.
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        let first = MirrorWindowController.nextCameraSnapshotFilename(date: fixedDate)
        let second = MirrorWindowController.nextCameraSnapshotFilename(date: fixedDate) { $0 == first }
        XCTAssertTrue(first.hasPrefix("aMirror-Camera-"))
        XCTAssertTrue(first.hasSuffix(".png"))
        XCTAssertTrue(second.hasSuffix("-2.png"))
    }
}

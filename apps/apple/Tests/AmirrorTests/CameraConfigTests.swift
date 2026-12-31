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
        XCTAssertEqual(enabled(.back), false)
        XCTAssertEqual(enabled(.home), false)
        XCTAssertEqual(enabled(.screenOff), false)
        XCTAssertEqual(enabled(.rotate), false)
        XCTAssertEqual(enabled(.getClipboard), false)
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

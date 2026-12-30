import AmirrorCoreFFI
@testable import AmirrorMac
import AppKit
import CAmirrorCore
import Carbon.HIToolbox
import CoreVideo
import XCTest

final class AmirrorMacTests: XCTestCase {
    func testAbiConstantsMatchHeaders() {
        XCTAssertEqual(SPINA_KERNEL_ABI_VERSION, 1)
        XCTAssertEqual(AMIRROR_MEDIA_ABI_VERSION, 1)
        XCTAssertEqual(SpinaDefaults.maxClipboardBytes, 262_130)
        XCTAssertTrue(SpinaKernelBridge.verifyAbiVersion(1))
    }

    func testMenuCommandsPreserveReconnectOnCommandR() {
        let reconnect = MenuCommandCatalog.shortcut(.reconnectDevice)
        let rotate = MenuCommandCatalog.shortcut(.rotate)
        XCTAssertEqual(reconnect?.key, "r")
        XCTAssertEqual(reconnect?.modifiers, [.command])
        XCTAssertEqual(rotate?.key, "r")
        XCTAssertEqual(rotate?.modifiers, [.command, .shift])
    }

    func testMirrorCursorPolicyOnlyShowsIBeamDuringMarkedText() {
        XCTAssertEqual(MirrorCursorPolicy.pointer(showingMarkedText: false), .arrow)
        XCTAssertEqual(MirrorCursorPolicy.pointer(showingMarkedText: true), .iBeam)
    }

    func testVideoDecoderPreferredPixelFormatMatchesColorRange() {
        XCTAssertEqual(
            VideoDecoder.preferredPixelFormat(fullRange: true),
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        )
        XCTAssertEqual(
            VideoDecoder.preferredPixelFormat(fullRange: false),
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        )
    }

    func testKeyMapMapsDarwinToHidAndAndroidKeycodes() {
        XCTAssertEqual(KeyMap.hidUsage(forMacKeyCode: UInt16(kVK_ANSI_A)), 0x04)
        XCTAssertEqual(KeyMap.androidKeyCode(forMacKeyCode: UInt16(kVK_ANSI_A)), 29)
        XCTAssertEqual(KeyMap.hidUsage(forMacKeyCode: UInt16(kVK_Return)), 0x28)
        XCTAssertEqual(KeyMap.androidKeyCode(forMacKeyCode: UInt16(kVK_Return)), 66)
        XCTAssertEqual(KeyMap.androidKeyCode(forMacKeyCode: UInt16(kVK_Delete)), 67)
        XCTAssertEqual(KeyMap.androidKeyCode(forMacKeyCode: UInt16(kVK_Escape)), 111)
        XCTAssertEqual(KeyMap.androidKeyCode(forMacKeyCode: UInt16(kVK_LeftArrow)), 21)
        XCTAssertEqual(KeyMap.androidKeyCode(forMacKeyCode: UInt16(kVK_CapsLock)), 115)
        XCTAssertNil(KeyMap.androidKeyCode(forMacKeyCode: 0xFFFF))

        XCTAssertEqual(KeyMap.hidModifierMask(from: [.command], mapCommandToControl: true), 0x01)
        XCTAssertEqual(KeyMap.hidModifierMask(from: [.shift, .option], mapCommandToControl: true), 0x06)
        XCTAssertEqual(KeyMap.androidMetaState(from: [.command], mapCommandToControl: true), 0x1000)

        var state = HidKeyboardState()
        state.modifiers = 0x01
        state.press(0x04)
        state.press(0x05)
        XCTAssertEqual(state.toReportBytes(), [0x01, 0, 0x04, 0x05, 0, 0, 0, 0])
        state.release(0x04)
        XCTAssertEqual(state.toReportBytes(), [0x01, 0, 0, 0x05, 0, 0, 0, 0])
        state.clear()
        XCTAssertEqual(state.toReportBytes(), [0, 0, 0, 0, 0, 0, 0, 0])
    }

    @MainActor
    func testMetalVideoViewTextInputClientHandlesMarkedAndCjkCommit() {
        let view = MetalVideoView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        var committed: [String] = []
        view.onTextCommit = { committed.append($0) }

        XCTAssertFalse(view.hasMarkedText())
        view.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertEqual(view.markedRange(), NSRange(location: 0, length: 5))

        view.insertText("你好世界", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(committed, ["你好世界"])
    }

    func testAdbDeviceListParserParsesUsbWifiAndOffline() {
        let raw = """
        List of devices attached
        R5CW123456A\tdevice usb:1-1 product:dm3q model:SM_S918B device:dm3q transport_id:1
        192.0.2.10:5555\tdevice product:husky model:Pixel_8_Pro device:husky transport_id:2
        OFFLINE01\tunauthorized transport_id:3
        """
        let rows = AdbDeviceListParser.parse(raw)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[0].displayName, "SM S918B")
        XCTAssertEqual(rows[0].transportLabel, "USB")
        XCTAssertTrue(rows[0].online)
        XCTAssertEqual(rows[1].displayName, "Pixel 8 Pro")
        XCTAssertEqual(rows[1].transportLabel, "Wi-Fi")
        XCTAssertFalse(rows[2].online)
    }

    @MainActor
    func testAppStatePersistsSettingsAndBuildsSessionConfig() throws {
        let suite = "local.adbmirror.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(coreClient: nil, defaults: defaults)
        state.videoQuality = "HighDetail"
        state.targetFps = 120
        state.audioEnabled = false
        state.autoReconnect = false
        state.keepScreenAwake = false
        state.keepRunningInTray = false

        let reloaded = AppState(coreClient: nil, defaults: defaults)
        XCTAssertEqual(reloaded.videoQuality, "HighDetail")
        XCTAssertEqual(reloaded.targetFps, 120)
        XCTAssertFalse(reloaded.audioEnabled)
        XCTAssertFalse(reloaded.autoReconnect)
        XCTAssertFalse(reloaded.keepScreenAwake)
        XCTAssertFalse(reloaded.keepRunningInTray)

        let cfgData = try reloaded.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "SER123",
            serverJarPath: "/tmp/scrcpy-server.jar"
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgData) as? [String: Any])
        XCTAssertEqual(obj["max_size"] as? Int, 2560)
        XCTAssertEqual(obj["video_bit_rate"] as? Int, 16_000_000)
        XCTAssertEqual(obj["max_fps"] as? Int, 120)
        XCTAssertEqual(obj["audio_enabled"] as? Bool, false)
    }

    func testMirrorWindowZoomFullMatrixAndLowResFit() {
        XCTAssertEqual(MirrorWindowZoom.steps, [0.25, 0.33, 0.50, 0.67, 0.75, 1.00, 1.25, 1.50, 2.00])
        XCTAssertEqual(MirrorWindowZoom.minimumShortSide, 180)
        XCTAssertEqual(MirrorWindowZoom.minimumStepDeltaPoints, 16)
        XCTAssertEqual(MirrorWindowZoom.zoomIn(from: 1.0), 1.25)
        XCTAssertEqual(MirrorWindowZoom.zoomOut(from: 1.0), 0.75)
        XCTAssertEqual(MirrorWindowZoom.zoomIn(from: 2.0), 2.0)
        XCTAssertEqual(MirrorWindowZoom.zoomOut(from: 0.25), 0.25)

        // Retina 1080x2400 @ 2x on MacBook Pro (1512x900 visible, 38pt chrome)
        let phone1080 = CGSize(width: 1080, height: 2400)
        let mbpVisible = CGRect(x: 0, y: 0, width: 1512, height: 900)
        let mbpChrome = CGSize(width: 0, height: 38)
        let fitPhone = MirrorWindowZoom.plan(
            nativePixels: phone1080,
            backingScale: 2,
            chrome: mbpChrome,
            frame: CGRect(x: 100, y: 0, width: 388, height: 900),
            visible: mbpVisible,
            currentContent: CGSize(width: 388, height: 862),
            action: .fit
        )
        XCTAssertNotNil(fitPhone)
        XCTAssertNil(fitPhone?.rememberedFactor)
        guard let fit = fitPhone else { return }
        XCTAssertFalse(MirrorWindowZoom.canZoomIn(
            nativePixels: phone1080, backingScale: 2, chrome: mbpChrome,
            visible: mbpVisible, currentContent: fit.content
        ))
        XCTAssertTrue(MirrorWindowZoom.canZoomOut(
            nativePixels: phone1080, backingScale: 2, chrome: mbpChrome,
            visible: mbpVisible, currentContent: fit.content
        ))

        var cursor = fit.content
        var cursorFrame = fit.frame
        var shrinkSteps = 0
        while MirrorWindowZoom.canZoomOut(
            nativePixels: phone1080, backingScale: 2, chrome: mbpChrome,
            visible: mbpVisible, currentContent: cursor
        ) {
            guard let next = MirrorWindowZoom.plan(
                nativePixels: phone1080, backingScale: 2, chrome: mbpChrome,
                frame: cursorFrame, visible: mbpVisible, currentContent: cursor, action: .zoomOut
            ) else {
                return XCTFail("expected zoomOut plan")
            }
            XCTAssertLessThan(next.content.height, cursor.height - 15)
            cursor = next.content
            cursorFrame = next.frame
            shrinkSteps += 1
            XCTAssertLessThan(shrinkSteps, 12)
        }
        XCTAssertEqual(cursor.width, 180, accuracy: 0.6)
        XCTAssertEqual(cursor.height, 400, accuracy: 0.6)

        // Low-bandwidth 460x1024 @ 2x on 2560x1400 enlarges past 2x up to screen fit.
        let lowRes = CGSize(width: 460, height: 1024)
        let bigVisible = CGRect(x: 0, y: 0, width: 2560, height: 1400)
        let at2x = CGSize(width: 460, height: 1024)
        XCTAssertTrue(MirrorWindowZoom.canZoomIn(
            nativePixels: lowRes, backingScale: 2, chrome: mbpChrome,
            visible: bigVisible, currentContent: at2x
        ))
        let grown = MirrorWindowZoom.plan(
            nativePixels: lowRes, backingScale: 2, chrome: mbpChrome,
            frame: CGRect(x: 100, y: 100, width: 460, height: 1062),
            visible: bigVisible, currentContent: at2x, action: .zoomIn
        )
        XCTAssertGreaterThan(grown?.content.height ?? 0, at2x.height)
        XCTAssertLessThanOrEqual(grown?.frame.maxY ?? 9999, bigVisible.maxY + 0.5)

        // Drag-resize bounds clamping + toolbar min width floor
        let tooSmall = MirrorWindowZoom.constrainFrameSize(
            CGSize(width: 80, height: 220), nativePixels: phone1080,
            chrome: mbpChrome, visible: mbpVisible
        )
        XCTAssertEqual(tooSmall.width - mbpChrome.width, 180, accuracy: 0.6)
        let minWithToolbar = MirrorWindowZoom.constrainFrameSize(
            CGSize(width: 150, height: 350), nativePixels: phone1080,
            chrome: mbpChrome, visible: mbpVisible, minimumContentWidth: 220
        )
        XCTAssertEqual(minWithToolbar.width - mbpChrome.width, 220, accuracy: 0.6)

        // Keyboard zoom shortcuts
        XCTAssertEqual(MirrorWindowZoom.shortcutAction(key: "=", command: true, shift: false, option: false, control: false), .zoomIn)
        XCTAssertEqual(MirrorWindowZoom.shortcutAction(key: "-", command: true, shift: false, option: false, control: false), .zoomOut)
        XCTAssertEqual(MirrorWindowZoom.shortcutAction(key: "0", command: true, shift: false, option: false, control: false), .actualSize)
        XCTAssertNil(MirrorWindowZoom.shortcutAction(key: "=", command: true, shift: false, option: true, control: false))
    }

    @MainActor
    func testMenuBarRepairRemovesFormatMenu() {
        let main = NSMenu(title: "Main")
        main.addItem(NSMenuItem(title: "File", action: nil, keyEquivalent: ""))
        main.addItem(NSMenuItem(title: "Format", action: nil, keyEquivalent: ""))
        main.addItem(NSMenuItem(title: "Window", action: nil, keyEquivalent: ""))
        MenuBarRepair.apply(to: main, hasActiveMirror: false)
        XCTAssertFalse(main.items.contains { $0.title == "Format" })
        XCTAssertNotNil(main.items.first { $0.title == "View" })
        XCTAssertNotNil(main.items.first { $0.title == "Device" })
    }

    func testLiveCoreLibraryLoadsWhenConfigured() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        XCTAssertEqual(client.kernelAbiVersion, 1)
        XCTAssertEqual(client.mediaAbiVersion, 1)
        XCTAssertGreaterThan(client.sessionId, 0)
        var pcm = [Float](repeating: 1.0, count: 8)
        let frames = client.readAudioFrames(into: &pcm, frameCount: 4)
        XCTAssertEqual(frames, 0)
        XCTAssertEqual(pcm, [Float](repeating: 0.0, count: 8))
        // No active session yet -> returns ERR_NOT_FOUND (-4) cleanly
        XCTAssertEqual(client.sessionKeyboardMode(), -4)
        XCTAssertEqual(client.notifyFrameDecoded(), -4)
    }
}

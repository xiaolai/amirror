import AmirrorCoreFFI
@testable import AmirrorMac
import AppKit
import CAmirrorCore
import Carbon.HIToolbox
import CoreVideo
import SpinaGenerated
import XCTest

final class AmirrorMacTests: XCTestCase {
    func testAbiConstantsMatchHeaders() {
        XCTAssertEqual(SPINA_KERNEL_ABI_VERSION, 1)
        XCTAssertEqual(AMIRROR_MEDIA_ABI_VERSION, 1)
        XCTAssertEqual(UInt32(SPINA_KERNEL_ABI_VERSION), SpinaKernelBridge.expectedAbiVersion)
        XCTAssertEqual(SpinaDefaults.maxClipboardBytes, 262_130)
        XCTAssertTrue(SpinaKernelBridge.verifyAbiVersion(1))
        XCTAssertFalse(SpinaKernelBridge.verifyAbiVersion(0))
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
        XCTAssertEqual(KeyMap.androidMetaState(from: [.shift], mapCommandToControl: true), 0x41)
        XCTAssertEqual(KeyMap.androidMetaState(from: [.option], mapCommandToControl: true), 0x12)
        XCTAssertEqual(KeyMap.androidMetaState(from: [.control], mapCommandToControl: true), 0x3000)
        XCTAssertEqual(KeyMap.androidMetaState(from: [.command], mapCommandToControl: true), 0x3000)
        XCTAssertEqual(KeyMap.androidMetaState(from: [.shift, .option, .command], mapCommandToControl: true), 0x3053)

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

    func testAdbDeviceListParserParsesUsbWifiAndOffline() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let raw = """
        List of devices attached
        R5CW123456A\tdevice usb:1-1 product:dm3q model:SM_S918B device:dm3q transport_id:1
        192.0.2.10:5555\tdevice product:husky model:Pixel_8_Pro device:husky transport_id:2
        OFFLINE01\tunauthorized transport_id:3
        NOPERM01\tno permissions usb:1-2 transport_id:4
        """
        let rows = try AdbDeviceListParser.parse(raw, client: client)
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows[0].displayName, "SM S918B")
        XCTAssertEqual(rows[0].transportLabel, "USB")
        XCTAssertTrue(rows[0].online)
        XCTAssertEqual(rows[1].displayName, "Pixel 8 Pro")
        XCTAssertEqual(rows[1].transportLabel, "Wi-Fi")
        XCTAssertFalse(rows[2].online)
        XCTAssertFalse(rows[3].online)
        XCTAssertEqual(rows[3].resolution, "no permissions")
    }

    @MainActor
    func testAppStatePersistsSettingsAndBuildsSessionConfig() throws {
        let suite = "local.adbmirror.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let profileFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("amirror-appstate-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: profileFile) }
        let state = AppState(coreClient: try AmirrorCoreClient(profilePath: profileFile.path), defaults: defaults)
        state.videoQuality = "HighDetail"
        state.targetFps = 120
        state.audioEnabled = false
        state.autoReconnect = false
        state.keepScreenAwake = false
        state.keepRunningInTray = false

        let reloaded = AppState(coreClient: try AmirrorCoreClient(profilePath: profileFile.path), defaults: defaults)
        XCTAssertEqual(reloaded.videoQuality, "HighDetail")
        XCTAssertEqual(reloaded.targetFps, 120)
        XCTAssertFalse(reloaded.audioEnabled)
        XCTAssertFalse(reloaded.autoReconnect)
        XCTAssertFalse(reloaded.keepScreenAwake)
        XCTAssertFalse(reloaded.keepRunningInTray)
        XCTAssertNil(defaults.object(forKey: "appKeepRunningInTray"))

        let cfgData = try reloaded.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "SER123",
            serverJarPath: "/tmp/scrcpy-server.jar",
            clipboardAgentAvailable: true
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgData) as? [String: Any])
        XCTAssertEqual(obj["max_size"] as? Int, 2560)
        XCTAssertEqual(obj["video_bit_rate"] as? Int, 16_000_000)
        XCTAssertEqual(obj["max_fps"] as? Int, 120)
        XCTAssertEqual(obj["audio_enabled"] as? Bool, false)
        XCTAssertEqual(obj["clipboard_autosync"] as? Bool, true)

        // Phase 3B (#3732): text_and_images normalizes to textAndImages; stock scrcpy keeps
        // clipboard_autosync privacy-safe (false) when ClipboardAgent is absent.
        defaults.set("text_and_images", forKey: "mirrorClipboardSyncMode")
        let migrated = AppState(coreClient: nil, defaults: defaults)
        XCTAssertEqual(migrated.clipboardSyncMode, "textAndImages")
        let noAgentCfg = try migrated.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "SER123",
            serverJarPath: "/tmp/scrcpy-server.jar",
            clipboardAgentAvailable: false
        )
        let noAgentObj = try XCTUnwrap(JSONSerialization.jsonObject(with: noAgentCfg) as? [String: Any])
        XCTAssertEqual(noAgentObj["clipboard_autosync"] as? Bool, false)
        migrated.clipboardSyncMode = "off"
        let offCfg = try migrated.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "SER123",
            serverJarPath: "/tmp/scrcpy-server.jar",
            clipboardAgentAvailable: true
        )
        let offObj = try XCTUnwrap(JSONSerialization.jsonObject(with: offCfg) as? [String: Any])
        XCTAssertEqual(offObj["clipboard_autosync"] as? Bool, false)
    }

    @MainActor
    func testServerJarCandidatesPrefersPackagedScrcpyPathAndScreenshotsStayUnique() {
        let resURL = URL(fileURLWithPath: "/Applications/aMirror.app/Contents/Resources")
        let cands = AppState.serverJarCandidates(bundleResourceURL: resURL, env: [:], cwd: "/tmp/repo")
        XCTAssertEqual(cands.first, "/Applications/aMirror.app/Contents/Resources/scrcpy/scrcpy-server")

        let override = AppState.serverJarCandidates(
            bundleResourceURL: resURL,
            env: ["AMIRROR_SCRCPY_SERVER_JAR": "/custom/scrcpy-server"],
            cwd: "/tmp/repo"
        )
        XCTAssertEqual(override.first, "/custom/scrcpy-server")

        let sameDate = Date(timeIntervalSince1970: 1_767_000_000)
        let f1 = AppState.nextScreenshotFilename(date: sameDate)
        let f2 = AppState.nextScreenshotFilename(date: sameDate)
        XCTAssertNotEqual(f1, f2)
        XCTAssertTrue(f1.hasSuffix(".png") && f2.hasSuffix(".png"))
    }

    func testZoomInAtFitNeverShrinks() throws {
        let client = try AmirrorCoreClient()
        let phone = CGSize(width: 1080, height: 2400)
        let visible = CGRect(x: 0, y: 0, width: 1512, height: 900)
        let chrome = CGSize(width: 0, height: 38)
        let fit = MirrorWindowZoom.plan(
            nativePixels: phone, backingScale: 2, chrome: chrome,
            frame: CGRect(x: 100, y: 0, width: 388, height: 900),
            visible: visible, currentContent: CGSize(width: 388, height: 862), action: .fit,
            client: client
        )
        XCTAssertNotNil(fit)
        guard let atFit = fit else { return }
        let zoomInAgain = MirrorWindowZoom.plan(
            nativePixels: phone, backingScale: 2, chrome: chrome,
            frame: atFit.frame, visible: visible, currentContent: atFit.content, action: .zoomIn,
            client: client
        )
        XCTAssertEqual(zoomInAgain?.content.width ?? 0, atFit.content.width, accuracy: 0.5)
        XCTAssertEqual(zoomInAgain?.content.height ?? 0, atFit.content.height, accuracy: 0.5)
    }

    func testMirrorWindowZoomFullMatrixAndLowResFit() throws {
        let client = try AmirrorCoreClient()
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
            action: .fit,
            client: client
        )
        XCTAssertNotNil(fitPhone)
        XCTAssertNil(fitPhone?.rememberedFactor)
        guard let fit = fitPhone else { return }
        XCTAssertFalse(MirrorWindowZoom.canZoomIn(
            nativePixels: phone1080, backingScale: 2, chrome: mbpChrome,
            visible: mbpVisible, currentContent: fit.content, client: client
        ))
        XCTAssertTrue(MirrorWindowZoom.canZoomOut(
            nativePixels: phone1080, backingScale: 2, chrome: mbpChrome,
            visible: mbpVisible, currentContent: fit.content, client: client
        ))

        var cursor = fit.content
        var cursorFrame = fit.frame
        var shrinkSteps = 0
        while MirrorWindowZoom.canZoomOut(
            nativePixels: phone1080, backingScale: 2, chrome: mbpChrome,
            visible: mbpVisible, currentContent: cursor, client: client
        ) {
            guard let next = MirrorWindowZoom.plan(
                nativePixels: phone1080, backingScale: 2, chrome: mbpChrome,
                frame: cursorFrame, visible: mbpVisible, currentContent: cursor, action: .zoomOut,
                client: client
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
            visible: bigVisible, currentContent: at2x, client: client
        ))
        let grown = MirrorWindowZoom.plan(
            nativePixels: lowRes, backingScale: 2, chrome: mbpChrome,
            frame: CGRect(x: 100, y: 100, width: 460, height: 1062),
            visible: bigVisible, currentContent: at2x, action: .zoomIn,
            client: client
        )
        XCTAssertGreaterThan(grown?.content.height ?? 0, at2x.height)
        XCTAssertLessThanOrEqual(grown?.frame.maxY ?? 9999, bigVisible.maxY + 0.5)

        // Drag-resize bounds clamping + toolbar min width floor
        let tooSmall = MirrorWindowZoom.constrainFrameSize(
            CGSize(width: 80, height: 220), nativePixels: phone1080,
            chrome: mbpChrome, visible: mbpVisible, client: client
        )
        XCTAssertEqual(tooSmall.width - mbpChrome.width, 180, accuracy: 0.6)
        let minWithToolbar = MirrorWindowZoom.constrainFrameSize(
            CGSize(width: 150, height: 350), nativePixels: phone1080,
            chrome: mbpChrome, visible: mbpVisible, minimumContentWidth: 220, client: client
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
        XCTAssertNotNil(main.items.first { $0.title == "View" || $0.title == MenuCommandCatalog.viewMenu })
        XCTAssertNotNil(main.items.first { $0.title == MenuCommandCatalog.deviceMenu })
    }

    @MainActor
    func testMenuBarRepairDeduplicatesViewMenuAndRetainsCommands() {
        let main = NSMenu(title: "Main")
        main.addItem(NSMenuItem(title: "File", action: nil, keyEquivalent: ""))
        let nativeViewItem = NSMenuItem(title: MenuCommandCatalog.viewMenu, action: nil, keyEquivalent: "")
        let nativeViewMenu = NSMenu(title: MenuCommandCatalog.viewMenu)
        nativeViewMenu.addItem(NSMenuItem(title: "Show Toolbar", action: nil, keyEquivalent: ""))
        nativeViewItem.submenu = nativeViewMenu
        main.addItem(nativeViewItem)
        let dupViewItem = NSMenuItem(title: MenuCommandCatalog.viewMenu, action: nil, keyEquivalent: "")
        let dupViewMenu = NSMenu(title: MenuCommandCatalog.viewMenu)
        dupViewMenu.addItem(NSMenuItem(title: MenuCommandCatalog.title(.zoomIn), action: nil, keyEquivalent: ""))
        dupViewItem.submenu = dupViewMenu
        main.addItem(dupViewItem)
        main.addItem(NSMenuItem(title: "", action: nil, keyEquivalent: ""))
        main.items.last?.submenu = NSMenu(title: MenuCommandCatalog.viewMenu)
        main.addItem(NSMenuItem(title: "Window", action: nil, keyEquivalent: ""))

        MenuBarRepair.apply(to: main, hasActiveMirror: true)

        let viewMenus = main.items.filter {
            $0.title == MenuCommandCatalog.viewMenu || $0.submenu?.title == MenuCommandCatalog.viewMenu
        }
        XCTAssertEqual(viewMenus.count, 1)
        let titles = viewMenus.first?.submenu?.items.map(\.title) ?? []
        for cmd in MenuBarRepair.viewCommands {
            XCTAssertTrue(titles.contains(MenuCommandCatalog.title(cmd)), "Missing \(cmd)")
        }
        XCTAssertTrue(titles.contains("Show Toolbar"))
    }

    @MainActor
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

        // Unique monotonic child mirror sessions + foldable display parser C-ABI
        let s1 = client.allocMirrorSession()
        let s2 = client.allocMirrorSession()
        XCTAssertGreaterThan(s1, client.sessionId)
        XCTAssertGreaterThan(s2, s1)
        XCTAssertEqual(client.releaseMirrorSession(s1), 0)
        XCTAssertEqual(client.releaseMirrorSession(s2), 0)

        let foldDumpsys = """
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:135"}
            mIsCliDisplay=false
          DisplayDeviceInfo{"Built-in Screen": uniqueId="local:246"}
            mIsCliDisplay=true
            mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, state OFF, type INTERNAL, uniqueId "local:135"}
            mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 7, state OFF, type INTERNAL, uniqueId "local:246"}
        Committed state: DeviceState{identifier=11, name='CLOSED_HALL'}
        """
        XCTAssertEqual(client.parseActiveDisplay(from: foldDumpsys), 7)
    }

    func testFocusedMirrorRouterHandlesABRefocusAndClose() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"] else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        _ = try client.sessionFocus(action: "register", sessionId: 10, serial: "SER_A", displayId: 0)
        let regB = try client.sessionFocus(action: "register", sessionId: 20, serial: "SER_B", displayId: 0)
        XCTAssertEqual(regB.focusedSessionId, 20)
        XCTAssertEqual(regB.activeSerial, "SER_B")

        let focusA = try client.sessionFocus(action: "focus", sessionId: 10)
        XCTAssertEqual(focusA.focusedSessionId, 10)
        XCTAssertEqual(focusA.activeSerial, "SER_A")

        let closeA = try client.sessionFocus(action: "close", sessionId: 10, serial: "SER_B", keyWindowSessionId: 20)
        XCTAssertEqual(closeA.focusedSessionId, 20)
        XCTAssertEqual(closeA.activeSerial, "SER_B")
        XCTAssertEqual(closeA.sessionIds, [20])
    }

    @MainActor
    func testLegacyClipboardOffPreferencePreservedOnUpgrade() throws {
        let suite = "local.adbmirror.legacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("off", forKey: "amirror.defaults.clipboardSyncMode")
        let upgraded = AppState(coreClient: nil, defaults: defaults)
        XCTAssertEqual(upgraded.clipboardSyncMode, "off")
        let cfg = try upgraded.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "DEV1",
            serverJarPath: "/tmp/scrcpy-server"
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: cfg) as? [String: Any])
        XCTAssertEqual(obj["clipboard_autosync"] as? Bool, false)

        // Exact legacy MirrorProfile schema under `mirror.profile.phone/<hardware>` (Devices.swift).
        let modeOffProfile = try JSONSerialization.data(withJSONObject: ["clipboardMode": "off"])
        defaults.set(modeOffProfile, forKey: "mirror.profile.phone/HW_OFF_1")
        XCTAssertEqual(
            AppState.resolveInitialClipboardSyncMode(
                defaults: defaults,
                deviceId: "192.0.2.10:5555",
                hardwareId: "HW_OFF_1"
            ),
            "off"
        )
        let cfgOff = try upgraded.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "192.0.2.10:5555",
            serverJarPath: "/tmp/scrcpy-server",
            hardwareId: "HW_OFF_1"
        )
        let objOff = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgOff) as? [String: Any])
        XCTAssertEqual(objOff["clipboard_autosync"] as? Bool, false)

        let syncFalseProfile = try JSONSerialization.data(withJSONObject: ["syncClipboard": false])
        defaults.set(syncFalseProfile, forKey: "mirror.profile.phone/HW_BOOL_OFF")
        XCTAssertEqual(
            AppState.resolveInitialClipboardSyncMode(defaults: defaults, deviceId: "DEV2", hardwareId: "HW_BOOL_OFF"),
            "off"
        )
        defaults.removeObject(forKey: "mirrorClipboardSyncMode")
        let syncTrueProfile = try JSONSerialization.data(withJSONObject: ["syncClipboard": true])
        defaults.set(syncTrueProfile, forKey: "mirror.profile.phone/HW_BOOL_ON")
        XCTAssertEqual(
            AppState.resolveInitialClipboardSyncMode(defaults: defaults, deviceId: "DEV3", hardwareId: "HW_BOOL_ON"),
            "textOnly"
        )
        let imgProfile = try JSONSerialization.data(withJSONObject: ["clipboardMode": "textAndImages"])
        defaults.set(imgProfile, forKey: "mirror.profile.phone/HW_IMG")
        XCTAssertEqual(
            AppState.resolveInitialClipboardSyncMode(defaults: defaults, deviceId: "DEV4", hardwareId: "HW_IMG"),
            "textAndImages"
        )

        // Wireless endpoint/ and emulator/ per-device opt-outs stay "off" without global key masking.
        defaults.removeObject(forKey: "mirrorClipboardSyncMode")
        defaults.removeObject(forKey: "amirror.defaults.clipboardSyncMode")
        defaults.set(try JSONSerialization.data(withJSONObject: ["clipboardMode": "off"]), forKey: "mirror.profile.endpoint/192.0.2.5:5555")
        XCTAssertEqual(AppState.resolveInitialClipboardSyncMode(defaults: defaults, deviceId: "192.0.2.5:5555"), "off")
        defaults.set(try JSONSerialization.data(withJSONObject: ["syncClipboard": false]), forKey: "mirror.profile.emulator/emulator-5554")
        XCTAssertEqual(AppState.resolveInitialClipboardSyncMode(defaults: defaults, deviceId: "emulator-5554"), "off")

        // Explicit current Settings "off" overrides an enabled legacy per-device profile.
        defaults.set(try JSONSerialization.data(withJSONObject: ["clipboardMode": "textOnly"]), forKey: "mirror.profile.phone/HW_ON")
        defaults.set("off", forKey: "mirrorClipboardSyncMode")
        XCTAssertEqual(AppState.resolveInitialClipboardSyncMode(defaults: defaults, deviceId: "DEV5", hardwareId: "HW_ON"), "off")
    }

    func testZoomOutAtMinSizeNeverEnlarges() throws {
        let client = try AmirrorCoreClient()
        let wide = CGSize(width: 1920, height: 864)
        let visible = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let chrome = CGSize(width: 0, height: 38)
        let minSize = CGSize(width: 400, height: 180)
        let frame = CGRect(x: 100, y: 100, width: 400, height: 218)
        let plan = MirrorWindowZoom.plan(
            nativePixels: wide,
            backingScale: 1,
            chrome: chrome,
            frame: frame,
            visible: visible,
            currentContent: minSize,
            action: .zoomOut,
            client: client
        )
        XCTAssertNotNil(plan)
        XCTAssertLessThanOrEqual(plan?.content.width ?? 9999, minSize.width + 0.5)
        XCTAssertLessThanOrEqual(plan?.content.height ?? 9999, minSize.height + 0.5)
    }

    func testZoomStepEnforcesMinimum16ptDelta() throws {
        let client = try AmirrorCoreClient()
        // Tiny screen where 0.67 -> 0.75 would only grow by ~10pt must skip to a >=16pt step or Fit.
        let phone = CGSize(width: 1080, height: 2400)
        let visible = CGRect(x: 0, y: 0, width: 1200, height: 900)
        let chrome = CGSize(width: 0, height: 38)
        let start = CGSize(width: 240, height: 533)
        let plan = MirrorWindowZoom.plan(
            nativePixels: phone,
            backingScale: 4,
            chrome: chrome,
            frame: CGRect(x: 0, y: 0, width: start.width, height: start.height + 38),
            visible: visible,
            currentContent: start,
            action: .zoomIn,
            client: client
        )
        XCTAssertNotNil(plan)
        if let p = plan {
            XCTAssertGreaterThanOrEqual(p.content.height - start.height, MirrorWindowZoom.minimumStepDeltaPoints - 0.5)
        }
    }

    func testDisplayCaptureTargetsPhysicalDisplayAndRejectsTruncatedPng() throws {
        let client = try AmirrorCoreClient()
        let bad = try client.dispatchJSON([
            "op": AmirrorDispatchOp.displayCapturePng,
            "adb_path": "/usr/bin/false",
            "serial": "BAD;SERIAL",
            "logical_display_id": 0,
        ])
        let badObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: bad) as? [String: Any])
        XCTAssertEqual(badObj["ok"] as? Bool, false)

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("amirror-cap-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let argsLog = dir.appendingPathComponent("args.log")
        let fakeAdb = dir.appendingPathComponent("fake-adb")
        let validPng = dir.appendingPathComponent("valid.png")
        let truncPng = dir.appendingPathComponent("trunc.png")
        // Minimal valid 8-byte PNG signature + empty IEND chunk.
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let iend = Data([0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82])
        try (pngHeader + iend).write(to: validPng)
        try pngHeader.write(to: truncPng)
        let script = """
        #!/bin/sh
        echo "$@" >> "\(argsLog.path)"
        if echo "$*" | grep -q "dumpsys display"; then
          echo 'mBaseDisplayInfo=DisplayInfo{"Built-in", displayId 0, type INTERNAL, uniqueId="local:1111"}'
          echo 'mBaseDisplayInfo=DisplayInfo{"Cover", displayId 2, type INTERNAL, uniqueId="local:2222"}'
          exit 0
        fi
        if echo "$*" | grep -q "screencap"; then
          if [ -f "\(dir.path)/mode_trunc" ]; then
            cat "\(truncPng.path)"
          else
            cat "\(validPng.path)"
          fi
          exit 0
        fi
        exit 1
        """
        try Data(script.utf8).write(to: fakeAdb)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAdb.path)

        let okRaw = try client.dispatchJSON([
            "op": AmirrorDispatchOp.displayCapturePng,
            "adb_path": fakeAdb.path,
            "serial": "EMU1",
            "logical_display_id": 2,
        ])
        let okObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: okRaw) as? [String: Any])
        XCTAssertEqual(okObj["ok"] as? Bool, true)
        XCTAssertEqual(okObj["physical_display_id"] as? String, "2222")
        let logged = try String(contentsOf: argsLog, encoding: .utf8)
        XCTAssertTrue(logged.contains("screencap -p -d 2222"), "Expected physical display target in args: \(logged)")

        try Data().write(to: dir.appendingPathComponent("mode_trunc"))
        let truncRaw = try client.dispatchJSON([
            "op": AmirrorDispatchOp.displayCapturePng,
            "adb_path": fakeAdb.path,
            "serial": "EMU1",
            "logical_display_id": 2,
        ])
        let truncObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: truncRaw) as? [String: Any])
        XCTAssertEqual(truncObj["ok"] as? Bool, false)
    }
}

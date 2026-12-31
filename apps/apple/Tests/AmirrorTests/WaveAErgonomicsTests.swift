import AmirrorCoreFFI
@testable import AmirrorMac
import AppKit
import Foundation
import XCTest

@MainActor
private final class MockDraggingInfo: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    let draggingDestinationWindow: NSWindow? = nil
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingLocation: NSPoint = .zero
    let draggedImageLocation: NSPoint = .zero
    let draggedImage: NSImage? = nil
    let draggingSource: Any? = nil
    let draggingSequenceNumber: Int = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    var springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(pasteboard: NSPasteboard) {
        self.draggingPasteboard = pasteboard
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions,
        for view: NSView?,
        classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
    func resetSpringLoading() {}
}

final class WaveAErgonomicsTests: XCTestCase {
    func testRecordingFilenameFormattingCollisionAndLabelStripping() {
        let fixed = Date(timeIntervalSince1970: 1_767_177_000)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = fmt.string(from: fixed)

        let first = MirrorWindowController.nextRecordingFilename(date: fixed) { _ in false }
        XCTAssertEqual(first, "aMirror-Recording-\(stamp).mp4")

        let existing: Set<String> = [
            "aMirror-Recording-\(stamp).mp4",
            "aMirror-Recording-\(stamp)-2.mp4",
        ]
        let third = MirrorWindowController.nextRecordingFilename(date: fixed) { existing.contains($0) }
        XCTAssertEqual(third, "aMirror-Recording-\(stamp)-3.mp4")

        XCTAssertEqual(
            MirrorWindowController.displayRecordingLabel(from: "/Users/test/Desktop/aMirror-Recording-1.mp4"),
            "aMirror-Recording-1.mp4"
        )
        XCTAssertEqual(
            MirrorWindowController.displayRecordingLabel(from: "/Users/test/Desktop/aMirror-Recording-1.mp4 (stopped on config change)"),
            "aMirror-Recording-1.mp4 (stopped on config change)"
        )
    }

    @MainActor
    func testRecordingFailClosedToolbarStateAndStatusClearing() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        let controller = MirrorWindowController(
            title: "Record Test",
            deviceSerial: "SER_REC",
            displayId: 0,
            client: client,
            mirrorSessionId: sid
        )
        defer {
            controller.window?.orderOut(nil)
            _ = client.releaseMirrorSession(sid)
        }

        var statuses: [String] = []
        controller.onStatusMessage = { statuses.append($0) }
        var stateChanges = 0
        controller.onSessionStateChanged = { stateChanges += 1 }

        // Force toolbar creation so recordToolbarItem is populated.
        let bar = try XCTUnwrap(controller.window?.toolbar)
        let recordItem = try XCTUnwrap(
            controller.toolbar(bar, itemForItemIdentifier: NSToolbarItem.Identifier("mirror.record"), willBeInsertedIntoToolbar: true)
        )
        XCTAssertFalse(recordItem.isEnabled)
        XCTAssertEqual(recordItem.image?.accessibilityDescription, "Record Screen")

        // Fail closed when disconnected.
        XCTAssertFalse(controller.startRecording(to: URL(fileURLWithPath: "/tmp/unused-rec.mp4")))
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(statuses.last, "Connect a mirror session before recording")

        // Fail closed in cast mode.
        controller.enterCastMode(title: "Cast Test")
        XCTAssertFalse(recordItem.isEnabled)
        XCTAssertFalse(controller.startRecording(to: URL(fileURLWithPath: "/tmp/unused-rec.mp4")))
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(statuses.last, "Screen recording is unavailable in Helper Cast mode")

        // Connected non-cast enables toolbar button.
        controller.exitCastMode()
        controller.setSessionConnectedForTesting(true)
        XCTAssertTrue(recordItem.isEnabled)

        // Simulate active recording -> stop icon, red non-template image, state notification, tooltip.
        let before = stateChanges
        let fakeURL = URL(fileURLWithPath: "/tmp/amirror-wavea-nonexistent-\(UUID().uuidString).mp4")
        controller.setRecordingForTesting(true, url: fakeURL)
        XCTAssertTrue(controller.isRecording)
        XCTAssertGreaterThan(stateChanges, before)
        XCTAssertEqual(recordItem.label, "Stop")
        XCTAssertEqual(recordItem.toolTip, "Stop Recording")
        XCTAssertEqual(recordItem.image?.accessibilityDescription, "Stop Recording")
        XCTAssertEqual(recordItem.image?.isTemplate, false)

        // Status events clear isRecording and report outcome filename.
        controller.handleSessionStatusForTesting(
            event: AmirrorCoreClient.StatusEvent.recordingSaved.rawValue,
            message: "/Users/test/Desktop/demo.mp4"
        )
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(statuses.last, "Saved recording: demo.mp4")

        controller.setRecordingForTesting(true, url: fakeURL)
        controller.handleSessionStatusForTesting(
            event: AmirrorCoreClient.StatusEvent.recordingPartial.rawValue,
            message: "/Users/test/Desktop/partial.mp4 (stopped on config change)"
        )
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(statuses.last, "Saved partial recording: partial.mp4 (stopped on config change)")

        controller.setRecordingForTesting(true, url: fakeURL)
        controller.handleSessionStatusForTesting(
            event: AmirrorCoreClient.StatusEvent.recordingCorrupt.rawValue,
            message: "empty recording"
        )
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(statuses.last, "Recording error: empty recording")

        // stopAndDrain clears active recording before tearing down session (no dangling isRecording).
        controller.setRecordingForTesting(true, url: fakeURL)
        controller.stopAndDrain(waitForTeardown: true)
        XCTAssertFalse(controller.isRecording)
    }

    @MainActor
    func testVideoCodecAutoScreenOffAndPowerOffOnClosePersistAndBuildConfig() throws {
        let suite = "local.adbmirror.wavea.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(coreClient: nil, defaults: defaults)
        XCTAssertEqual(state.videoCodec, "h264")
        XCTAssertFalse(state.autoTurnScreenOff)
        XCTAssertFalse(state.powerOffOnClose)

        state.videoCodec = "HEVC"
        XCTAssertEqual(state.videoCodec, "h265")
        state.videoCodec = "vp9"
        XCTAssertEqual(state.videoCodec, "h264")
        state.videoCodec = "h265"
        state.autoTurnScreenOff = true
        state.powerOffOnClose = true

        let reloaded = AppState(coreClient: nil, defaults: defaults)
        XCTAssertEqual(reloaded.videoCodec, "h265")
        XCTAssertTrue(reloaded.autoTurnScreenOff)
        XCTAssertTrue(reloaded.powerOffOnClose)

        let cfgData = try reloaded.buildSessionConfigJSON(
            adbPath: "/usr/bin/adb",
            serial: "SER_WAVE_A",
            serverJarPath: "/tmp/scrcpy-server"
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgData) as? [String: Any])
        XCTAssertEqual(obj["video_codec"] as? String, "h265")
        XCTAssertEqual(obj["power_off_on_close"] as? Bool, true)
    }

    func testVideoDecoderExtractsHevcVpsSpsPpsAndIgnoresTruncatedNalus() {
        let vps = Data([0x40, 0x01, 0xAA, 0xBB]) // (0x40 >> 1) & 0x3F == 32
        let sps = Data([0x42, 0x01, 0xCC, 0xDD]) // 33
        let pps = Data([0x44, 0x01, 0xEE, 0xFF]) // 34
        let badShort = Data([0x40]) // only 1 byte — must be ignored

        var annexB = Data([0, 0, 0, 1])
        annexB.append(vps)
        annexB.append(contentsOf: [0, 0, 1])
        annexB.append(sps)
        annexB.append(contentsOf: [0, 0, 0, 1])
        annexB.append(pps)
        annexB.append(contentsOf: [0, 0, 0, 1])
        annexB.append(badShort)

        let extracted = VideoDecoder.extractConfigParameterSets(from: annexB, isHevc: true)
        XCTAssertEqual(extracted.vps, vps)
        XCTAssertEqual(extracted.sps, sps)
        XCTAssertEqual(extracted.pps, pps)

        var badOnly = Data([0, 0, 0, 1])
        badOnly.append(badShort)
        let badExtracted = VideoDecoder.extractConfigParameterSets(from: badOnly, isHevc: true)
        XCTAssertNil(badExtracted.vps)
        XCTAssertNil(badExtracted.sps)
        XCTAssertNil(badExtracted.pps)
    }

    @MainActor
    func testMetalVideoViewRightClickBackMiddleClickHomeAndDropHighlight() throws {
        let view = MetalVideoView(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        var actions: [UInt32] = []
        view.onNavAction = { actions.append($0) }

        let cgRight = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .rightMouseDown,
            mouseCursorPosition: .zero,
            mouseButton: .right
        ))
        let rightEvt = try XCTUnwrap(NSEvent(cgEvent: cgRight))
        view.rightMouseDown(with: rightEvt)

        let cgMiddle = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDown,
            mouseCursorPosition: .zero,
            mouseButton: .center
        ))
        let midEvt = try XCTUnwrap(NSEvent(cgEvent: cgMiddle))
        view.otherMouseDown(with: midEvt)

        let extraBtn = try XCTUnwrap(CGMouseButton(rawValue: 3))
        let cgExtra = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDown,
            mouseCursorPosition: .zero,
            mouseButton: extraBtn
        ))
        let extraEvt = try XCTUnwrap(NSEvent(cgEvent: cgExtra))
        view.otherMouseDown(with: extraEvt)

        XCTAssertEqual(actions, [0, 1])

        // Drag-and-drop highlight lifecycle and callback.
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let fileURL = URL(fileURLWithPath: "/tmp/sample.apk")
        pb.writeObjects([fileURL as NSURL])
        let dragInfo = MockDraggingInfo(pasteboard: pb)
        var dropped: [[URL]] = []
        view.onFilesDropped = { dropped.append($0) }

        XCTAssertFalse(view.isDropHighlightVisibleForTesting())
        XCTAssertEqual(view.draggingEntered(dragInfo), .copy)
        XCTAssertTrue(view.isDropHighlightVisibleForTesting())
        view.draggingExited(dragInfo)
        XCTAssertFalse(view.isDropHighlightVisibleForTesting())
        XCTAssertEqual(view.draggingUpdated(dragInfo), .copy)
        XCTAssertTrue(view.isDropHighlightVisibleForTesting())
        XCTAssertTrue(view.performDragOperation(dragInfo))
        XCTAssertFalse(view.isDropHighlightVisibleForTesting())
        XCTAssertEqual(dropped, [[fileURL]])
    }

    @MainActor
    func testMenuCommandsHaveZeroDuplicateShortcutsAndRepairIncludesAllNewCommands() {
        var seen: [MenuShortcut: MenuCommandID] = [:]
        for cmd in MenuCommandID.allCases {
            guard let sc = MenuCommandCatalog.shortcut(cmd) else { continue }
            XCTAssertNil(
                seen[sc],
                "Duplicate shortcut \(sc) between \(String(describing: seen[sc])) and \(cmd)"
            )
            seen[sc] = cmd
        }

        let main = NSMenu(title: "Main")
        main.addItem(NSMenuItem(title: "File", action: nil, keyEquivalent: ""))
        main.addItem(NSMenuItem(title: "Window", action: nil, keyEquivalent: ""))
        MenuBarRepair.apply(to: main, hasActiveMirror: false, hasOnlineSelection: true, isRecording: false)

        let deviceMenu = main.items.first { $0.title == MenuCommandCatalog.deviceMenu }?.submenu
        XCTAssertNotNil(deviceMenu)
        let required: [MenuCommandID] = [
            .expandNotifications, .collapsePanels,
            .volumeUp, .volumeDown, .volumeMute, .powerLock,
            .copyScreenshot, .toggleRecording,
        ]
        for id in required {
            let item = deviceMenu?.items.first { ($0.representedObject as? String) == id.rawValue }
            XCTAssertNotNil(item, "Missing menu item for \(id)")
            if id == .copyScreenshot {
                XCTAssertEqual(item?.isEnabled, true)
            } else {
                XCTAssertEqual(item?.isEnabled, false)
            }
        }

        MenuBarRepair.apply(to: main, hasActiveMirror: true, hasOnlineSelection: true, isRecording: true)
        let recItem = deviceMenu?.items.first { ($0.representedObject as? String) == MenuCommandID.toggleRecording.rawValue }
        XCTAssertEqual(recItem?.isEnabled, true)
        XCTAssertEqual(recItem?.state, .on)

        // Stale partial menu must rebuild canonically without duplicates while preserving custom extras.
        let staleMain = NSMenu(title: "Main")
        let staleDeviceItem = NSMenuItem(title: MenuCommandCatalog.deviceMenu, action: nil, keyEquivalent: "")
        let staleDevice = NSMenu(title: MenuCommandCatalog.deviceMenu)
        staleDevice.addItem(NSMenuItem(title: MenuCommandCatalog.title(.back), action: nil, keyEquivalent: ""))
        staleDevice.addItem(NSMenuItem(title: "Send Image Clipboard", action: nil, keyEquivalent: ""))
        staleDeviceItem.submenu = staleDevice
        staleMain.addItem(staleDeviceItem)
        MenuBarRepair.apply(to: staleMain, hasActiveMirror: true, hasOnlineSelection: true, isRecording: false)
        let backCount = staleDevice.items.filter { $0.title == MenuCommandCatalog.title(.back) }.count
        XCTAssertEqual(backCount, 1)
        XCTAssertTrue(staleDevice.items.contains { $0.title == "Send Image Clipboard" })
        XCTAssertEqual(staleDevice.items.filter { ($0.representedObject as? String) == MenuCommandID.toggleRecording.rawValue }.count, 1)
    }

    @MainActor
    func testHardwareKeycodeClickDispatchesAtomicAction2AndBlocksInCastMode() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        let controller = MirrorWindowController(
            title: "Keys Test",
            deviceSerial: "SER_KEYS",
            displayId: 0,
            client: client,
            mirrorSessionId: sid
        )
        defer {
            controller.window?.orderOut(nil)
            _ = client.releaseMirrorSession(sid)
        }

        let exp = expectation(description: "atomic keycode click dispatched")
        exp.expectedFulfillmentCount = 4
        final class KeyBox: @unchecked Sendable {
            let lock = NSLock()
            var items: [(action: UInt32, keycode: Int32)] = []
        }
        let box = KeyBox()
        controller.onKeycodeDispatchForTesting = { action, keycode, _, _ in
            box.lock.lock()
            box.items.append((action, keycode))
            box.lock.unlock()
            exp.fulfill()
        }

        controller.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodeVolumeUp)
        controller.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodeVolumeDown)
        controller.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodeVolumeMute)
        controller.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodePower)
        wait(for: [exp], timeout: 5.0)

        box.lock.lock()
        let got = box.items
        box.lock.unlock()
        XCTAssertEqual(got.map(\.action), [2, 2, 2, 2])
        XCTAssertEqual(got.map(\.keycode), [24, 25, 164, 26])

        var status = ""
        controller.onStatusMessage = { status = $0 }
        controller.enterCastMode(title: "Cast")
        controller.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodeVolumeUp)
        XCTAssertEqual(status, "Hardware keys are unavailable in Helper Cast mode")
    }

    @MainActor
    func testFirstDecodedFrameHookFiresOncePerConnectAndRespectsCastMode() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        let controller = MirrorWindowController(
            title: "ScreenOff Test",
            deviceSerial: "SER_AUTO_OFF",
            displayId: 0,
            client: client,
            mirrorSessionId: sid
        )
        defer {
            controller.window?.orderOut(nil)
            _ = client.releaseMirrorSession(sid)
        }

        var fires = 0
        controller.onFirstDecodedFrame = { _ in fires += 1 }
        controller.triggerFirstDecodedFrameForTesting()
        controller.triggerFirstDecodedFrameForTesting()
        XCTAssertEqual(fires, 1)

        // Simulating reconnect resets first-frame latch.
        controller.resetFirstFrameForTesting()
        controller.triggerFirstDecodedFrameForTesting()
        XCTAssertEqual(fires, 2)

        // Cast mode suppresses first-frame auto screen-off hook.
        controller.resetFirstFrameForTesting()
        controller.enterCastMode(title: "Cast")
        controller.triggerFirstDecodedFrameForTesting()
        XCTAssertEqual(fires, 2)
    }

    func testMirrorDropHelperClassifiesSanitizesAndQuotesMediaScanSafely() {
        let apk = URL(fileURLWithPath: "/tmp/App-Release.APK")
        let photo = URL(fileURLWithPath: "/tmp/照片 2026.png")
        let folder = URL(fileURLWithPath: "/tmp/some-dir")
        let web = URL(string: "https://example.com/file.png")!

        let actions = MirrorDropHelper.classify(
            urls: [apk, photo, folder, web],
            isDirectory: { $0 == folder }
        )
        XCTAssertEqual(actions.count, 4)
        XCTAssertEqual(actions[0], .installApk(apk))
        XCTAssertEqual(actions[1], .pushFile(photo, remoteName: "照片 2026.png"))
        if case .reject = actions[2] {} else { XCTFail("Expected directory rejection") }
        if case .reject = actions[3] {} else { XCTFail("Expected non-file URL rejection") }

        XCTAssertEqual(MirrorDropHelper.sanitizeRemoteFilename("..hidden/sub\\..bad\u{00}name.txt"), "_bad_name.txt")
        XCTAssertEqual(MirrorDropHelper.sanitizeRemoteFilename("..."), "dropped-file")
        XCTAssertEqual(MirrorDropHelper.sanitizeRemoteFilename("  .env  "), "env")
        let longName = String(repeating: "a", count: 240) + ".png"
        let sanitizedLong = MirrorDropHelper.sanitizeRemoteFilename(longName)
        XCTAssertLessThanOrEqual(sanitizedLong.utf8.count, 200)
        XCTAssertTrue(sanitizedLong.hasSuffix(".png"))

        let tricky = "/sdcard/Download/bob's $(id);rm -rf / #1?.png"
        let args = MirrorDropHelper.mediaScanArgs(serial: "SER1", remotePath: tricky)
        XCTAssertEqual(args.first, "-s")
        XCTAssertEqual(args[1], "SER1")
        XCTAssertEqual(args[2], "shell")
        let quotedUri = args.last ?? ""
        XCTAssertTrue(quotedUri.hasPrefix("'file:///sdcard/Download/bob%27s%20%24%28id%29%3Brm%20-rf%20/%20%231%3F.png'"))
        XCTAssertFalse(quotedUri.contains("$("))
        XCTAssertFalse(quotedUri.contains(";"))
    }

    @MainActor
    func testWriteScreenshotToPasteboardTagsOriginAndRejectsInvalidPng() throws {
        let validPng = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP438AAAAQBAYDFKhhdAAAAAElFTkSuQmCC"))
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        XCTAssertFalse(AppState.writeScreenshotToPasteboard(Data("bad".utf8), pasteboard: pb))
        XCTAssertTrue(AppState.writeScreenshotToPasteboard(validPng, pasteboard: pb))
        XCTAssertEqual(pb.data(forType: .png), validPng)
        XCTAssertEqual(pb.data(forType: ClipboardAgentBridge.originPasteboardType), Data("screenshot".utf8))
    }
}

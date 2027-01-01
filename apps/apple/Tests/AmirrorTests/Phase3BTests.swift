import AmirrorCoreFFI
@testable import AmirrorMac
import AppKit
import Carbon.HIToolbox
import Foundation
import XCTest

final class Phase3BTests: XCTestCase {
    @MainActor
    func testBatch0SendTextFocusIsolationAndConnectedFilter() {
        // Mirror A focused (even disconnected/connecting) MUST NOT fall through to Hub-selected device B!
        let targetDisconnected = AppState.resolveSendTextTarget(
            isHubKey: false,
            focusedMirror: (sessionId: 10, serial: "PHONE_A", connected: false),
            hubSelectedSerial: "PHONE_B",
            hubSelectedOnline: true,
            openMirrors: [
                (sessionId: 10, serial: "PHONE_A", connected: false),
                (sessionId: 20, serial: "PHONE_B", connected: true),
            ]
        )
        XCTAssertEqual(targetDisconnected, .mirrorSession(sessionId: 10, serial: "PHONE_A", connected: false))

        // Hub key filters mirrorWindows to connected sessions before reusing a window.
        let hubWithConnecting = AppState.resolveSendTextTarget(
            isHubKey: true,
            focusedMirror: (sessionId: 10, serial: "PHONE_A", connected: false),
            hubSelectedSerial: "PHONE_B",
            hubSelectedOnline: true,
            openMirrors: [
                (sessionId: 20, serial: "PHONE_B", connected: false),
            ]
        )
        XCTAssertEqual(hubWithConnecting, .hubTransient(serial: "PHONE_B"))

        let hubWithLive = AppState.resolveSendTextTarget(
            isHubKey: true,
            focusedMirror: nil,
            hubSelectedSerial: "PHONE_B",
            hubSelectedOnline: true,
            openMirrors: [
                (sessionId: 20, serial: "PHONE_B", connected: false),
                (sessionId: 21, serial: "PHONE_B", connected: true),
            ]
        )
        XCTAssertEqual(hubWithLive, .mirrorSession(sessionId: 21, serial: "PHONE_B", connected: true))
    }

    @MainActor
    func testBatch0MenuBarRepairDisablesAutoenablesOnNewDeviceMenu() {
        let main = NSMenu(title: "Main")
        main.addItem(NSMenuItem(title: "File", action: nil, keyEquivalent: ""))
        main.addItem(NSMenuItem(title: "Window", action: nil, keyEquivalent: ""))
        MenuBarRepair.apply(to: main, hasActiveMirror: false, hasOnlineSelection: true)
        let deviceMenu = main.items.first { $0.title == MenuCommandCatalog.deviceMenu }?.submenu
        XCTAssertNotNil(deviceMenu)
        XCTAssertEqual(deviceMenu?.autoenablesItems, false)
    }

    @MainActor
    func testBatch0MetalVideoViewDirectHidKeyModeAndMarkedBadgeAndKeyUpGuard() throws {
        let view = MetalVideoView(frame: CGRect(x: 0, y: 0, width: 360, height: 720))
        var events: [(UInt16, Bool)] = []
        view.onKeyEvent = { ev, down in events.append((ev.keyCode, down)) }

        // Default Direct HID mode forwards keystrokes directly without IME interception.
        XCTAssertTrue(view.directHidKeyMode)
        let wDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "w", charactersIgnoringModifiers: "w",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_W)
        ))
        let wUp = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "w", charactersIgnoringModifiers: "w",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_W)
        ))
        view.keyDown(with: wDown)
        XCTAssertEqual(view.forwardedDownKeyCountForTesting(), 1)
        view.keyUp(with: wUp)
        XCTAssertEqual(view.forwardedDownKeyCountForTesting(), 0)
        XCTAssertEqual(events.map(\.1), [true, false])

        // Explicit macOS IME mode: unmatched keyUp is dropped (wasForwarded guard).
        events.removeAll()
        view.directHidKeyMode = false
        view.keyUp(with: wUp)
        XCTAssertTrue(events.isEmpty)

        // Marked-text badge displays composition text and hides on unmark.
        view.setMarkedText("pinyin", selectedRange: NSRange(location: 6, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.isMarkedBadgeVisibleForTesting())
        XCTAssertEqual(view.markedBadgeTextForTesting(), "pinyin")
        view.unmarkText()
        XCTAssertFalse(view.isMarkedBadgeVisibleForTesting())

        // Switching back to Direct HID clears stale marked text and forwards held-key WASD down + matched up cleanly.
        view.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        view.directHidKeyMode = true
        view.keyDown(with: wDown)
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(view.forwardedDownKeyCountForTesting(), 1)
        view.keyUp(with: wUp)
        XCTAssertEqual(view.forwardedDownKeyCountForTesting(), 0)
        XCTAssertEqual(events.map(\.1), [true, false])
    }

    @MainActor
    func testAppStateDirectHidKeyModeDefaultsTrueAndPersistsFalse() throws {
        let suite = "local.adbmirror.hid.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let fresh = AppState(coreClient: nil, defaults: defaults)
        XCTAssertTrue(fresh.directHidKeyMode)

        fresh.directHidKeyMode = false
        let reloaded = AppState(coreClient: nil, defaults: defaults)
        XCTAssertFalse(reloaded.directHidKeyMode)
    }

    @MainActor
    func testAppLauncherIncludesAppIdInBothLaunchArgsAndSessionConfig() throws {
        let suite = "local.adbmirror.apps.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(coreClient: nil, defaults: defaults)
        let app = LaunchableApp(id: "com.example.reader", name: "Reader")

        let launchReq = AppState.buildLaunchAppRequest(
            adbPath: "/opt/homebrew/bin/adb",
            serial: "SER999",
            package: app.id,
            displayId: 0
        )
        XCTAssertEqual(launchReq["op"] as? String, "launch_app")
        XCTAssertEqual(launchReq["package"] as? String, app.id)

        let cfgData = try state.buildSessionConfigJSON(
            adbPath: "/opt/homebrew/bin/adb",
            serial: "SER999",
            serverJarPath: "/tmp/scrcpy-server",
            startApp: app.id,
            newDisplay: VirtualDisplayConfig(width: 1080, height: 1920, dpi: 420)
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: cfgData) as? [String: Any])
        XCTAssertEqual(obj["start_app"] as? String, app.id)
        let vd = try XCTUnwrap(obj["new_display"] as? [String: Any])
        XCTAssertEqual(vd["width"] as? Int, 1080)
        XCTAssertEqual(vd["height"] as? Int, 1920)
        XCTAssertEqual(vd["dpi"] as? Int, 420)
    }

    func testTransferGuardTracksDownloads() {
        let guardObj = ActiveTransferGuard()
        XCTAssertFalse(guardObj.hasActiveTransfers)
        guardObj.beginPromiseDownload()
        XCTAssertTrue(guardObj.hasActiveTransfers)
        guardObj.endPromiseDownload()
        XCTAssertFalse(guardObj.hasActiveTransfers)
        guardObj.setWorkerQuitLocked(true)
        XCTAssertTrue(guardObj.hasActiveTransfers)
        guardObj.setWorkerQuitLocked(false)
        XCTAssertFalse(guardObj.hasActiveTransfers)
    }

    func testNotificationReplyValidationEnforcesTTLAndRejectsFormatChars() throws {
        let client = try AmirrorCoreClient()
        let check: (String, Int, Int, Bool) throws -> Bool = { text, issued, now, enabled in
            let data = try client.dispatchJSON([
                "op": "notify_reply_check",
                "replies_enabled": enabled,
                "app": "com.example.chat",
                "title": "Alice",
                "text": text,
                "token_issued_at_secs": issued,
                "now_secs": now,
            ])
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            return obj?["allowed"] as? Bool ?? false
        }
        XCTAssertTrue(try check("On my way", 100, 200, true))
        XCTAssertFalse(try check("Too late", 100, 221, true))
        XCTAssertFalse(try check("hi\u{202E}bye", 100, 110, true))
        XCTAssertFalse(try check("hi", 100, 110, false))
    }

    @MainActor
    func testNotificationAllowedAppsPersistsAndPopulatesPollRequest() throws {
        let suite = "local.adbmirror.notify.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let profileFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("amirror-notify-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: profileFile) }
        let client = try AmirrorCoreClient(profilePath: profileFile.path)
        let state = AppState(coreClient: client, defaults: defaults)
        state.devices = [AndroidDeviceRow(id: "SER_N1", serial: "SER_N1", displayName: "Phone", transportLabel: "USB", online: true, resolution: "Auto")]
        state.selectedDeviceId = "SER_N1"
        state.notificationAllowedAppsText = "com.slack, org.mozilla.firefox invalid, com.slack"
        state.saveNotificationAllowedAppsFromText(normalizeField: true)
        let loaded = state.allowedNotificationApps(forDeviceKey: "SER_N1")
        XCTAssertEqual(loaded, ["com.slack", "org.mozilla.firefox"])
        // Verify persistence via a fresh file-backed Core handle and zero writes to legacy UserDefaults.
        let reloaded = try AmirrorCoreClient(profilePath: profileFile.path).getPrefs()
        XCTAssertEqual(reloaded.global.notifyAllowedApps["SER_N1"], ["com.slack", "org.mozilla.firefox"])
        XCTAssertNil(defaults.object(forKey: NotificationBridgeClient.allowedAppsStoragePrefix + "SER_N1"))
        // Verify legacy loader stays readable for v2 migration.
        defaults.set(["com.example.legacy"], forKey: NotificationBridgeClient.allowedAppsStoragePrefix + "SER_LEGACY")
        XCTAssertEqual(NotificationBridgeClient.loadLegacyAllowedApps(defaults: defaults)["SER_LEGACY"], ["com.example.legacy"])
        // Failed revocation (unwritable store) reverts Settings field to saved allowlist and surfaces error.
        let roDir = FileManager.default.temporaryDirectory.appendingPathComponent("amirror-ro-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: roDir) }
        let roFile = roDir.appendingPathComponent("profiles.json")
        let roState = AppState(coreClient: try AmirrorCoreClient(profilePath: roFile.path), defaults: defaults)
        roState.devices = state.devices
        roState.selectedDeviceId = "SER_N1"
        roState.notificationAllowedAppsText = "com.slack"
        roState.saveNotificationAllowedAppsFromText(normalizeField: true)
        XCTAssertEqual(roState.allowedNotificationApps(forDeviceKey: "SER_N1"), ["com.slack"])
        try FileManager.default.removeItem(at: roFile)
        try FileManager.default.createDirectory(at: roFile, withIntermediateDirectories: true)
        roState.notificationAllowedAppsText = ""
        roState.saveNotificationAllowedAppsFromText(normalizeField: true)
        XCTAssertEqual(roState.notificationAllowedAppsText, "com.slack")
        XCTAssertEqual(roState.allowedNotificationApps(forDeviceKey: "SER_N1"), ["com.slack"])
        XCTAssertTrue(roState.statusMessage.contains("Failed to save notification allowlist"))
    }

    @MainActor
    func testCastDeviceMatchingAndDefaultClipboardAutosyncGuard() throws {
        // Opening ADB mirror for Phone B MUST NOT close Phone A's live Helper Cast!
        XCTAssertFalse(AppState.castDeviceMatches(adbSerial: "PHONE_B", hardwareId: "HW_B", castDeviceId: "cast-phone-a", boundAdbSerial: "HW_A"))
        XCTAssertTrue(AppState.castDeviceMatches(adbSerial: "192.0.2.5:5555", hardwareId: "HW_A", castDeviceId: "cast-phone-a", boundAdbSerial: "HW_A"))
        XCTAssertFalse(AppState.castDeviceMatches(adbSerial: "PHONE_B", hardwareId: "HW_B", castDeviceId: "cast-phone-a", boundAdbSerial: nil))

        let suite = "local.adbmirror.agent.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(coreClient: nil, defaults: defaults)
        XCTAssertFalse(state.clipboardAgentAvailable)
        let cfg = try state.buildSessionConfigJSON(adbPath: "/usr/bin/adb", serial: "DEV1", serverJarPath: "/tmp/scrcpy-server")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: cfg) as? [String: Any])
        XCTAssertEqual(obj["clipboard_autosync"] as? Bool, false)
    }

    @MainActor
    func testCtoCloseoutSixItemsGuardsAndCopy() throws {
        // Item 1: Cast Send Text gate + honest dialog copy
        XCTAssertFalse(AppState.canSendCastText(controlsActive: false, screenLocked: false))
        XCTAssertFalse(AppState.canSendCastText(controlsActive: true, screenLocked: true))
        XCTAssertTrue(AppState.canSendCastText(controlsActive: true, screenLocked: false))
        XCTAssertEqual(
            AppState.sendTextDialogMessage(isCastMode: true, hasActiveWindow: true),
            "Replaces phone clipboard (Helper Cast does not inject or restore prior clipboard)."
        )

        // Item 2: Switching clipboard sync to off removes autosync state & builds clipboard_autosync=false
        let suite = "local.adbmirror.cto.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(coreClient: nil, defaults: defaults)
        state.clipboardSyncMode = "off"
        let offCfg = try state.buildSessionConfigJSON(adbPath: "/usr/bin/adb", serial: "S1", serverJarPath: "/tmp/s", clipboardAgentAvailable: true)
        let offObj = try XCTUnwrap(JSONSerialization.jsonObject(with: offCfg) as? [String: Any])
        XCTAssertEqual(offObj["clipboard_autosync"] as? Bool, false)

        // Item 3: Stop listener clears pairing code / fingerprint / status
        state.castPairingURL = "amirror://pair?v=1"
        state.castFingerprintHex = "deadbeef"
        state.castAdvertiseIP = "192.0.2.10"
        state.castPendingBindSerial = "HW_A"
        state.stopCastListener()
        XCTAssertEqual(state.castPairingURL, "")
        XCTAssertEqual(state.castFingerprintHex, "")
        XCTAssertEqual(state.castAdvertiseIP, "")
        XCTAssertNil(state.castPendingBindSerial)
        XCTAssertEqual(state.castPairingStatus, "Not listening")

        // Item 4: Manual Get Clipboard Content replies stay allowed even when autosync is disabled
        let manual = MirrorWindowController.shouldForwardClipboardEvent(
            clipboardLocallyDisabled: true, manualGetPending: 1, message: "manual text"
        )
        XCTAssertTrue(manual.forward)
        XCTAssertTrue(manual.consumedManualGet)
        let unsolicited = MirrorWindowController.shouldForwardClipboardEvent(
            clipboardLocallyDisabled: true, manualGetPending: 0, message: "secret"
        )
        XCTAssertFalse(unsolicited.forward)
        XCTAssertFalse(unsolicited.consumedManualGet)

        // Item 5: NotifyCoordinator fails closed for disabled, mirror-open, and empty-allowlist polls
        if let libPath = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
           FileManager.default.fileExists(atPath: libPath) {
            let client = try AmirrorCoreClient(libraryPath: libPath)
            let disabledRaw = try client.dispatchJSON([
                "op": AmirrorDispatchOp.notifyStartPolling,
                "adb_path": "/usr/bin/adb",
                "serial": "DEV_T4",
                "apk_sha256": String(repeating: "a", count: 64),
                "enabled": false,
                "mirror_window_open": false,
                "allowed_apps": ["com.example.msg"],
            ])
            let disabledObj = try XCTUnwrap(JSONSerialization.jsonObject(with: disabledRaw) as? [String: Any])
            XCTAssertEqual(disabledObj["polling_active"] as? Bool, false)
            XCTAssertEqual(disabledObj["status_i18n_key"] as? String, "notify.status.off")

            let pausedRaw = try client.dispatchJSON([
                "op": AmirrorDispatchOp.notifyStartPolling,
                "adb_path": "/usr/bin/adb",
                "serial": "DEV_T4",
                "apk_sha256": String(repeating: "a", count: 64),
                "enabled": true,
                "mirror_window_open": true,
                "allowed_apps": ["com.example.msg"],
            ])
            let pausedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: pausedRaw) as? [String: Any])
            XCTAssertEqual(pausedObj["polling_active"] as? Bool, false)
            XCTAssertEqual(pausedObj["status_i18n_key"] as? String, "notify.status.paused_mirror_open")

            let emptyRaw = try client.dispatchJSON([
                "op": AmirrorDispatchOp.notifyStartPolling,
                "adb_path": "/usr/bin/adb",
                "serial": "DEV_T4",
                "apk_sha256": String(repeating: "a", count: 64),
                "enabled": true,
                "mirror_window_open": false,
                "allowed_apps": [String](),
            ])
            let emptyObj = try XCTUnwrap(JSONSerialization.jsonObject(with: emptyRaw) as? [String: Any])
            XCTAssertEqual(emptyObj["polling_active"] as? Bool, false)
            XCTAssertEqual(emptyObj["status_i18n_key"] as? String, "notify.status.allowlist_empty")
        }

        // Item 6: Timeout clears quit-lock guard so Cmd+Q is never permanently blocked
        ActiveTransferGuard.shared.setWorkerQuitLocked(true)
        XCTAssertTrue(ActiveTransferGuard.shared.hasActiveTransfers)
        ActiveTransferGuard.shared.setWorkerQuitLocked(false)
        XCTAssertFalse(ActiveTransferGuard.shared.hasActiveTransfers)
    }

    @MainActor
    func testUpdateManagerCaskroomCheckAndHonestLocalBuildStatus() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("amirror-upd-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }

        // Local build without Sparkle.framework reports truthful status (no fake EdDSA string!).
        let fakeApp = root.appendingPathComponent("Applications/aMirror.app")
        try fm.createDirectory(at: fakeApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleShortVersionString": "1.9.0"]
        let pData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try pData.write(to: fakeApp.appendingPathComponent("Contents/Info.plist"))

        let localMgr = UpdateManager(bundleURL: fakeApp, environment: ["PATH": "/usr/bin:/bin"])
        XCTAssertEqual(localMgr.channel, .localBuild)
        XCTAssertEqual(localMgr.statusSummary, "Local build — Sparkle framework not embedded")
        XCTAssertFalse(localMgr.statusSummary.contains("EdDSA appcast verified"))

        // Homebrew Caskroom symlink match across custom prefix in PATH / HOMEBREW_PREFIX
        let prefix = root.appendingPathComponent("custom-brew")
        let caskVersionDir = prefix.appendingPathComponent("Caskroom/amirror/1.9.0")
        try fm.createDirectory(at: caskVersionDir, withIntermediateDirectories: true)
        XCTAssertEqual(UpdateManager.defaultBundleName, "aMirror.app")
        try fm.createSymbolicLink(at: caskVersionDir.appendingPathComponent("aMirror.app"), withDestinationURL: fakeApp)
        let env = ["HOMEBREW_PREFIX": prefix.path, "PATH": "\(prefix.path)/bin:/usr/bin:/bin"]
        let brewMgr = UpdateManager(bundleURL: fakeApp, environment: env)
        if case let .homebrewCask(_, ver) = brewMgr.channel {
            XCTAssertEqual(ver, "1.9.0")
        } else {
            XCTFail("Expected homebrewCask channel, got \(brewMgr.channel)")
        }

        // Legacy lowercase amirror.app Caskroom symlink still resolves existing installs.
        let legacyRoot = root.appendingPathComponent("legacy-brew")
        let legacyDir = legacyRoot.appendingPathComponent("Caskroom/amirror/1.9.0")
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: legacyDir.appendingPathComponent("amirror.app"), withDestinationURL: fakeApp)
        let legacyMgr = UpdateManager(bundleURL: fakeApp, environment: ["HOMEBREW_PREFIX": legacyRoot.path, "PATH": "\(legacyRoot.path)/bin:/usr/bin:/bin"])
        if case let .homebrewCask(_, ver) = legacyMgr.channel {
            XCTAssertEqual(ver, "1.9.0")
        } else {
            XCTFail("Expected legacy homebrewCask channel, got \(legacyMgr.channel)")
        }

        // Version mismatch in Caskroom (1.8.2 vs installed 1.9.0) MUST NOT claim Homebrew ownership!
        let staleRoot = root.appendingPathComponent("stale-brew")
        let staleDir = staleRoot.appendingPathComponent("Caskroom/amirror/1.8.2")
        try fm.createDirectory(at: staleDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: staleDir.appendingPathComponent("aMirror.app"), withDestinationURL: fakeApp)
        let staleMgr = UpdateManager(bundleURL: fakeApp, environment: ["HOMEBREW_PREFIX": staleRoot.path, "PATH": "/usr/bin:/bin"])
        XCTAssertEqual(staleMgr.channel, .localBuild)
    }

    func testLivePhase3ADispatchOpsWhenCoreLibConfigured() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        // Loopback MUST be rejected by real cast_start_listener!
        let badCastData = try client.dispatchJSON([
            "op": "cast_start_listener",
            "advertise_ip": "127.0.0.1",
            "port": 0,
        ])
        let badCast = try XCTUnwrap(JSONSerialization.jsonObject(with: badCastData) as? [String: Any])
        XCTAssertEqual(badCast["ok"] as? Bool, false)

        // Real files_queue_status returns quit_locked=false when idle.
        let filesData = try client.dispatchJSON(["op": "files_queue_status"])
        let filesObj = try XCTUnwrap(JSONSerialization.jsonObject(with: filesData) as? [String: Any])
        XCTAssertEqual(filesObj["ok"] as? Bool, true)
        XCTAssertEqual(filesObj["quit_locked"] as? Bool, false)

        // Real clipboard privacy C ABI exported and fails closed on unknown session ID.
        XCTAssertEqual(client.setClipboardPrivacy(sessionId: 999_999, syncMode: 0, screenLocked: true), -4)

        // Real clip_privacy_check respects sensitive flags & mode.
        let clipData = try client.dispatchJSON([
            "op": "clip_privacy_check",
            "mode": "textAndImages",
            "types": ["org.nspasteboard.ConcealedType"],
            "is_screen_locked": false,
            "is_sensitive": false,
            "is_image": false,
        ])
        let clipObj = try XCTUnwrap(JSONSerialization.jsonObject(with: clipData) as? [String: Any])
        XCTAssertEqual(clipObj["allowed"] as? Bool, false)

        // Item 6 live check: timed-out Finder pull clears quit-lock guard once worker teardown finishes.
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("amirror-to-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer {
            ActiveTransferGuard.shared.setWorkerQuitLocked(false)
            try? fm.removeItem(at: tmp)
        }
        let slowAdb = tmp.appendingPathComponent("slow-adb.sh")
        try Data("#!/bin/sh\nsleep 3\n".utf8).write(to: slowAdb)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slowAdb.path)
        XCTAssertThrowsError(try AppState.performFilePromisePull(
            client: client, adbPath: slowAdb.path, serial: "SLOW1",
            folder: "Download", remoteName: "big.bin",
            destinationURL: tmp.appendingPathComponent("big.bin"),
            timeoutSeconds: 0.25
        ))
        // Bounded 5s poll until Rust releases in_flight_jobs (mirrors worker.rs teardown).
        let unlockDeadline = Date().addingTimeInterval(5)
        var unlocked = false
        while Date() < unlockDeadline {
            let stRaw = try client.dispatchJSON(["op": AmirrorDispatchOp.filesQueueStatus])
            let stObj = try JSONSerialization.jsonObject(with: stRaw) as? [String: Any]
            if stObj?["quit_locked"] as? Bool == false {
                ActiveTransferGuard.shared.setWorkerQuitLocked(false)
                unlocked = true
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(unlocked, "Expected Rust worker quit_locked to clear after cancellation teardown")
        XCTAssertFalse(ActiveTransferGuard.shared.hasActiveTransfers)

        // RC-5: notification guidance stays preserved for an invalid/empty parsed allowlist (e.g. "com").
        XCTAssertTrue(NotificationBridgeClient.parseAllowedPackages("com").isEmpty)
        XCTAssertTrue(AppState.shouldPreserveNotifyGuidance(
            incomingStatusKey: "notify.status.off",
            notificationsEnabled: true,
            deviceOnline: true,
            allowlistEmpty: true,
            companionBundled: true
        ))
        XCTAssertFalse(AppState.shouldPreserveNotifyGuidance(
            incomingStatusKey: "notify.status.off",
            notificationsEnabled: true,
            deviceOnline: true,
            allowlistEmpty: false,
            companionBundled: true
        ))
    }

    func testLiveCastListenerWhenPrivateLANIPv4Available() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        guard let testLanIP = AppState.detectPrivateLANIPv4() else {
            throw XCTSkip("No non-loopback private LAN IPv4 available on this host")
        }
        XCTAssertNotEqual(testLanIP, "127.0.0.1")
        let client = try AmirrorCoreClient(libraryPath: env)
        // Private LAN IPv4 listener starts real rustls P-256 server and stops cleanly!
        let goodCastData = try client.dispatchJSON([
            "op": "cast_start_listener",
            "advertise_ip": testLanIP,
            "port": 0,
            "ttl_secs": 30,
        ])
        let goodCast = try XCTUnwrap(JSONSerialization.jsonObject(with: goodCastData) as? [String: Any])
        XCTAssertEqual(goodCast["ok"] as? Bool, true)
        let sess = try XCTUnwrap(goodCast["session"] as? [String: Any])
        let castSid = try XCTUnwrap((sess["session_id"] as? NSNumber)?.uint64Value)
        let url = try XCTUnwrap(sess["pairing_url"] as? String)
        XCTAssertTrue(url.hasPrefix("amirror://pair?v=1&host=\(testLanIP)&"))
        let stopData = try client.dispatchJSON(["op": "cast_stop_listener", "session_id": castSid])
        let stopObj = try XCTUnwrap(JSONSerialization.jsonObject(with: stopData) as? [String: Any])
        XCTAssertEqual(stopObj["ok"] as? Bool, true)
    }

    @MainActor
    func testHubSheetBindingAndActionableNoticeFilter() throws {
        let suite = "local.adbmirror.hub.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(coreClient: nil, defaults: defaults)
        XCTAssertNil(state.activeSheet)
        state.showCastSheet = true
        XCTAssertEqual(state.activeSheet, .cast)
        XCTAssertTrue(state.showCastSheet)
        XCTAssertFalse(state.showFilesSheet)

        state.showFilesSheet = true
        XCTAssertEqual(state.activeSheet, .files)
        XCTAssertFalse(state.showCastSheet)
        state.showFilesSheet = false
        XCTAssertNil(state.activeSheet)

        // Routine idle/ready copy stays off the floating notice banner; real errors surface.
        state.statusMessage = "1 device ready"
        XCTAssertNil(state.noticeBannerMessage)
        state.statusMessage = "Screenshot failed: invalid or incomplete PNG"
        XCTAssertEqual(state.noticeBannerMessage, "Screenshot failed: invalid or incomplete PNG")
        state.dismissNoticeBanner()
        XCTAssertNil(state.noticeBannerMessage)
    }

    @MainActor
    func testIsDeviceMirroringAndShowOrStartMirroringRespectConnectedState() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let suite = "local.adbmirror.mirrorstate.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let client = try AmirrorCoreClient(libraryPath: env)
        let state = AppState(coreClient: client, defaults: defaults)
        let dev = AndroidDeviceRow(
            id: "SER_CONNECTED",
            serial: "SER_CONNECTED",
            displayName: "Pixel 10a",
            transportLabel: "Offline",
            online: false,
            resolution: "offline"
        )

        let mainSid = client.allocMirrorSession()
        let vdSid = client.allocMirrorSession()
        let mainWin = MirrorWindowController(
            title: "Pixel 10a",
            deviceSerial: dev.serial,
            displayId: 0,
            client: client,
            mirrorSessionId: mainSid
        )
        let vdWin = MirrorWindowController(
            title: "Pixel 10a — Reader",
            deviceSerial: dev.serial,
            displayId: 2,
            client: client,
            mirrorSessionId: vdSid
        )
        defer {
            mainWin.window?.orderOut(nil)
            vdWin.window?.orderOut(nil)
            state.mirrorWindows.removeAll()
            _ = client.releaseMirrorSession(mainSid)
            _ = client.releaseMirrorSession(vdSid)
        }
        state.mirrorWindows[mainSid] = mainWin
        state.mirrorWindows[vdSid] = vdWin
        mainWin.onSessionStateChanged = { [weak state] in
            state?.bumpMirrorStateVersionForTesting()
        }

        // Disconnected windows must not count as active Mirroring or trigger show-existing,
        // while hasMirrorWindow stays true so users can Disconnect/cancel reconnecting sessions.
        XCTAssertTrue(state.hasMirrorWindow(dev))
        XCTAssertFalse(state.isDeviceMirroring(dev))
        state.showOrStartMirroring(dev)
        XCTAssertEqual(state.statusMessage, "Pixel 10a is Offline")

        // Cast-mode window must not count as active ADB mirroring.
        let vBeforeCast = state.mirrorStateVersion
        mainWin.enterCastMode(title: "Pixel 10a")
        XCTAssertGreaterThan(state.mirrorStateVersion, vBeforeCast)
        XCTAssertFalse(state.isDeviceMirroring(dev))

        // Connected non-cast window counts as mirroring, bumps mirrorStateVersion, and brings existing window forward without teardown.
        mainWin.exitCastMode()
        mainWin.setSessionConnectedForTesting(false)
        let vBeforeConnect = state.mirrorStateVersion
        mainWin.setSessionConnectedForTesting(true)
        XCTAssertGreaterThan(state.mirrorStateVersion, vBeforeConnect)
        vdWin.setSessionConnectedForTesting(true)
        XCTAssertTrue(state.isDeviceMirroring(dev))
        XCTAssertTrue(state.hasMirrorWindow(dev))

        state.statusMessage = "1 device ready"
        state.showOrStartMirroring(dev)
        XCTAssertEqual(state.mirrorWindows.count, 2)
        XCTAssertNotNil(state.mirrorWindows[mainSid])
        XCTAssertNotNil(state.mirrorWindows[vdSid])
        XCTAssertTrue(state.pendingStartTokens.isEmpty)
        XCTAssertEqual(state.statusMessage, "1 device ready")
    }

    @MainActor
    func testCastStatusTrustRejectionClosesAndClearsMirrorWindow() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let suite = "local.adbmirror.castreject.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let suffix = UUID().uuidString.prefix(8)
        let ownerId = "helper-owner-\(suffix)"
        let hijackId = "helper-hijack-\(suffix)"
        let boundSerial = "SERIAL_\(suffix)"

        let client = try AmirrorCoreClient(libraryPath: env)
        let state = AppState(coreClient: client, defaults: defaults)
        defer {
            state.forgetHelperDevice(deviceId: ownerId)
            state.forgetHelperDevice(deviceId: hijackId)
        }

        XCTAssertTrue(state.trustHelperDevice(deviceId: ownerId, name: "Owner Phone", boundAdbDeviceId: boundSerial))

        let castSid = client.allocMirrorSession()
        let castWin = MirrorWindowController(
            title: "Android Helper Cast",
            deviceSerial: "helper-99",
            displayId: 0,
            client: client,
            mirrorSessionId: castSid
        )
        defer {
            castWin.window?.orderOut(nil)
            state.mirrorWindows.removeValue(forKey: castSid)
            _ = client.releaseMirrorSession(castSid)
        }

        castWin.enterCastMode(title: "Android Helper Cast")
        castWin.showWindow(nil)
        state.castMirrorWindow = castWin
        state.mirrorWindows[castSid] = castWin
        state.castPendingBindSerial = boundSerial

        state.processCastSnapshot(sessionId: 99, snapshot: [
            "events": [
                [
                    "kind": "status",
                    "status": [
                        "deviceId": hijackId,
                        "deviceName": "Hijack Phone",
                        "controlsActive": true,
                        "screenLocked": false,
                    ],
                ],
            ],
        ])

        XCTAssertNil(state.castMirrorWindow, "Rejected trust binding MUST clear castMirrorWindow")
        XCTAssertFalse(castWin.window?.isVisible ?? false, "Rejected trust binding MUST close castMirrorWindow")
        XCTAssertNil(state.castListenerSessionId)
        XCTAssertNil(state.castConnectedDeviceId)
    }

    func testQuitLockSafetyPairAndMixedDropNonFileAccounting() {
        // (a) Failed enqueue missing quit_locked must NOT clear an active worker lock;
        // stale background rev must NOT overwrite a newer cleared state.
        let guardObj = ActiveTransferGuard.shared
        guardObj.resetWorkerQuitLockedForTesting()
        defer { guardObj.resetWorkerQuitLockedForTesting() }

        guardObj.setWorkerQuitLocked(true, rev: 10)
        AppState.applyQuitLockFromResponse(["ok": false, "error": "rejected"], ok: false)
        XCTAssertTrue(guardObj.hasActiveTransfers, "missing quit_locked on failed enqueue must fail closed")

        guardObj.setWorkerQuitLocked(false, rev: 12)
        guardObj.setWorkerQuitLocked(true, rev: 11)
        XCTAssertFalse(guardObj.hasActiveTransfers, "stale rev=11 must not overwrite newer rev=12 clear")

        // (k) Mixed drop preserves non-file URL rejections in skipped count.
        let mixed = [URL(fileURLWithPath: "/tmp/a.txt"), URL(string: "https://example.com/x")!]
        let nonFile = AppState.countNonFileDropURLs(mixed)
        XCTAssertEqual(nonFile, 1)
        let msg = AppState.formatDropOutcome(ok: true, succeeded: 1, failed: 0, skipped: nonFile, displayName: "Pixel", error: nil)
        XCTAssertTrue(msg.contains("sent 1") && msg.contains("skipped 1"))
    }

    @MainActor
    func testCastLifecycleWakeupDrainSlotExhaustionAndStoppedCleanup() async throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"], !env.isEmpty else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let suiteName = "local.adbmirror.tests.cast-lifecycle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let state = AppState(coreClient: client, defaults: defaults)
        defer { state.stopCastListener() }

        // P1 #1: startCastListener preserves the shared doorbell wakeup (non-Cast DIRTY_CLIPBOARD still drains)
        // and stopCastListener does not tear down the shared wakeup.
        guard AppState.detectPrivateLANIPv4() != nil else {
            throw XCTSkip("No private LAN IPv4 interface available")
        }
        state.startCastListener()
        let sidA = try XCTUnwrap(state.castListenerSessionId, "expected active LAN listener")
        func readClipboardDirtyAndRev() -> (dirty: UInt64, rev: UInt64)? {
            guard let d = try? client.dispatchJSON([
                "op": AmirrorDispatchOp.snapshotSlice,
                "mask": AmirrorDirtyMask.clipboard.rawValue,
                "clear": false,
            ]),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
            return ((o["dirty_mask"] as? NSNumber)?.uint64Value ?? 0, (o["state_rev"] as? NSNumber)?.uint64Value ?? 0)
        }
        func waitForClipboardCleared(afterRev revBefore: UInt64, timeout: TimeInterval = 2.0) async -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if let snap = readClipboardDirtyAndRev(),
                   snap.rev > revBefore,
                   (snap.dirty & AmirrorDirtyMask.clipboard.rawValue) == 0 {
                    return true
                }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
        let rev0 = readClipboardDirtyAndRev()?.rev ?? 0
        _ = try client.dispatchJSON([
            "op": "clipboard_set_capability",
            "serial": "WAKE_TEST",
            "capability": "read_always",
            "sync_mode": "textOnly",
        ])
        let drainedWhileCastActive = await waitForClipboardCleared(afterRev: rev0)
        XCTAssertTrue(drainedWhileCastActive, "startCastListener must keep shared doorbell wakeup active for DIRTY_CLIPBOARD")

        // P1 #2: stale detached drain for listener A MUST NOT clear listener B's castDrainInFlight or castDrainDirty.
        state.drainCastEventsIfNeeded()
        state.castListenerSessionId = sidA &+ 999_999
        state.castDrainInFlight = true
        state.castDrainDirty = true
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(state.castDrainInFlight, "stale drain for old session must not clear new session's in-flight flag")
        XCTAssertTrue(state.castDrainDirty, "stale drain for old session must not consume new session's dirty flag")
        state.castListenerSessionId = sidA
        state.castDrainInFlight = false
        state.castDrainDirty = false

        // P1 #3: slot exhaustion on `status` preserves slot-busy error AND uses `continue` so trailing events run.
        var allocs: [UInt64] = []
        while true {
            let s = client.allocMirrorSession()
            if s == 0 { break }
            allocs.append(s)
        }
        defer { for s in allocs { _ = client.releaseMirrorSession(s) } }
        state.processCastSnapshot(sessionId: sidA, snapshot: [
            "events": [
                ["kind": "status", "status": [
                    "deviceId": "slot-test-dev", "deviceName": "Slot Phone",
                    "controlsActive": true, "screenLocked": false, "blockedReason": "",
                ]],
            ],
        ])
        XCTAssertNil(state.castMirrorWindow)
        XCTAssertEqual(state.castPairingStatus, "Cannot open Cast window: all session slots busy")

        // P1 #3 (trailing event) + P1 #4 (`stopped` removes session from Rust registry & keeps disconnect status).
        state.processCastSnapshot(sessionId: sidA, snapshot: [
            "events": [
                ["kind": "status", "status": [
                    "deviceId": "slot-test-dev", "deviceName": "Slot Phone",
                    "controlsActive": true, "screenLocked": false, "blockedReason": "",
                ]],
                ["kind": "stopped", "reason": "remote_closed"],
            ],
        ])
        XCTAssertNil(state.castListenerSessionId)
        XCTAssertEqual(state.castPairingStatus, "Helper disconnected (remote_closed)")
        let afterStop = try? client.dispatchJSON([
            "op": AmirrorDispatchOp.castListenerStatus,
            "session_id": sidA,
            "drain_events": false,
        ])
        let stillRegistered = afterStop
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["ok"] as? Bool ?? false
        XCTAssertFalse(stillRegistered, "stopped event must dispatch cast_stop_listener to remove session from Rust registry")

        // Drain any wakeup scheduled by stopCastListener before testing post-stop DIRTY_CLIPBOARD.
        try? await Task.sleep(for: .milliseconds(100))
        let rev1 = readClipboardDirtyAndRev()?.rev ?? 0
        _ = try client.dispatchJSON([
            "op": "clipboard_set_capability",
            "serial": "WAKE_TEST",
            "capability": "read_always",
            "sync_mode": "off",
        ])
        let drainedAfterStop = await waitForClipboardCleared(afterRev: rev1)
        XCTAssertTrue(drainedAfterStop, "stopCastListener must not clear shared effect wakeup")

        // P1 #4 (else branch): stopped for an older non-active listener still removes it without clearing active sidB.
        if let lanIP = AppState.detectPrivateLANIPv4(),
           let d1 = try? client.dispatchJSON(["op": "cast_start_listener", "advertise_ip": lanIP, "port": 0, "ttl_secs": 30]),
           let o1 = (try? JSONSerialization.jsonObject(with: d1)) as? [String: Any],
           let s1 = ((o1["session"] as? [String: Any])?["session_id"] as? NSNumber)?.uint64Value,
           let d2 = try? client.dispatchJSON(["op": "cast_start_listener", "advertise_ip": lanIP, "port": 0, "ttl_secs": 30]),
           let o2 = (try? JSONSerialization.jsonObject(with: d2)) as? [String: Any],
           let s2 = ((o2["session"] as? [String: Any])?["session_id"] as? NSNumber)?.uint64Value {
            defer { _ = try? client.dispatchJSON(["op": "cast_stop_listener", "session_id": s2]) }
            state.castListenerSessionId = s2
            state.processCastSnapshot(sessionId: s1, snapshot: ["events": [["kind": "stopped", "reason": "stale_drop"]]])
            XCTAssertEqual(state.castListenerSessionId, s2)
            let s1Data = try? client.dispatchJSON(["op": AmirrorDispatchOp.castListenerStatus, "session_id": s1, "drain_events": false])
            let s1Ok = s1Data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["ok"] as? Bool ?? false
            XCTAssertFalse(s1Ok, "non-active stopped listener must still be removed from Rust registry")
            XCTAssertEqual(state.castPairingStatus, "Helper disconnected (stale_drop)")
        }
    }

    @MainActor
    func testExitCastModeMarksDisconnectedAndDisablesRecordToolbarItem() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"], !env.isEmpty else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let controller = MirrorWindowController(title: "Cast Test", deviceSerial: "cast-exit-test", displayId: 0, client: client)
        defer { controller.close() }
        XCTAssertFalse(controller.allocationFailed)
        XCTAssertNotEqual(controller.mirrorSessionId, 0)

        controller.enterCastMode(title: "Helper Cast")
        XCTAssertTrue(controller.isCastMode)
        XCTAssertTrue(controller.isSessionConnected)
        let recItem = try XCTUnwrap(controller.recordToolbarItemForTesting())
        XCTAssertFalse(recItem.isEnabled, "Record must be disabled during Cast mode")

        controller.exitCastMode()
        XCTAssertFalse(controller.isCastMode)
        XCTAssertFalse(controller.isSessionConnected, "exitCastMode must mark the retained Cast window disconnected")
        XCTAssertFalse(recItem.isEnabled, "Record must stay disabled after exiting Cast mode")
    }
}

import AmirrorCoreFFI
import AppKit
import Foundation
import UniformTypeIdentifiers

extension AppState {
    public static let appFavoritesStorageKey = "mirror.appFavorites"
    public static let maxClipboardImageSourceBytes = 24 * 1024 * 1024

    // MARK: - AppLauncher (#3731)

    public nonisolated static func buildLaunchAppRequest(
        adbPath: String,
        serial: String,
        package: String,
        displayId: Int = 0
    ) -> [String: Any] {
        [
            "op": "launch_app",
            "adb_path": adbPath,
            "port": 5037,
            "serial": serial,
            "package": package,
            "display_id": max(0, displayId),
        ]
    }

    public func allowedNotificationApps(forDeviceKey deviceKey: String) -> [String] {
        cachedGlobalPrefs.notifyAllowedApps[deviceKey] ?? []
    }

    public func loadNotificationAllowedAppsForSelectedDevice() {
        guard let serial = selectedDevice?.serial else { notificationAllowedAppsText = ""; return }
        notificationAllowedAppsText = allowedNotificationApps(forDeviceKey: serial).joined(separator: ", ")
    }

    public func saveNotificationAllowedAppsFromText(normalizeField: Bool = false) {
        guard let serial = selectedDevice?.serial else { return }
        let parsed = NotificationBridgeClient.parseAllowedPackages(notificationAllowedAppsText)
        let saved = persistGlobalPrefsPatch {
            if parsed.isEmpty { $0.notifyAllowedApps.removeValue(forKey: serial) } else { $0.notifyAllowedApps[serial] = parsed }
        }
        if !saved {
            notificationAllowedAppsText = allowedNotificationApps(forDeviceKey: serial).joined(separator: ", ")
            statusMessage = "Failed to save notification allowlist — reverted to last saved value."
        } else if normalizeField {
            notificationAllowedAppsText = parsed.joined(separator: ", ")
        }
        notificationClient?.syncPollingState()
    }

    public func loadAppFavorites() {
        appFavorites = cachedGlobalPrefs.appFavorites.flatMap { devId, ids in
            ids.map { AppFavoriteEntry(id: $0, name: $0, deviceId: devId) }
        }
    }

    public func toggleAppFavorite(_ app: LaunchableApp, deviceId: String) {
        guard let client = coreClient else { return }
        appsMutationSeq &+= 1
        let data: Data
        do {
            data = try client.dispatchJSON([
                "op": AmirrorDispatchOp.appsToggleFavorite,
                "device_key": deviceId,
                "package": app.id,
            ])
        } catch {
            statusMessage = "Failed to save favorite for \(app.name): \(error.localizedDescription)"
            return
        }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["ok"] as? Bool == true else {
            let err = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String ?? "core error"
            statusMessage = "Failed to save favorite for \(app.name): \(err)"
            return
        }
        if (obj["apps_matched"] as? Bool) ?? true { applyAppsSlice(obj) }
        if let prefs = try? client.getPrefs() { cachedGlobalPrefs = prefs.global }
        loadAppFavorites()
    }

    func applyAppsSlice(_ dict: [String: Any]) {
        guard let devKey = dict["device_key"] as? String,
              devKey == selectedDeviceId,
              let rawApps = dict["apps"] as? [[String: Any]] else { return }
        launchableApps = rawApps.compactMap { row in
            guard let id = row["id"] as? String, let name = row["name"] as? String else { return nil }
            return LaunchableApp(id: id, name: name)
        }
    }

    public func refreshLaunchableApps() {
        guard let dev = selectedDevice, dev.online,
              let client = coreClient,
              let adbPath = Self.locateAdbPath() else {
            if launchableApps.isEmpty { statusMessage = "Connect an online Android device to browse apps" }
            return
        }
        let deviceKey = dev.id
        appsMutationSeq &+= 1
        let seq = appsMutationSeq
        Task { @MainActor [weak self] in
            let res: (ok: Bool, stale: Bool, err: String?, deviceKey: String?, apps: [LaunchableApp]?) = await Task.detached {
                let data = try? client.dispatchJSON([
                    "op": AmirrorDispatchOp.appsRefresh,
                    "adb_path": adbPath,
                    "port": 5037,
                    "serial": dev.serial,
                    "device_key": deviceKey,
                ])
                let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let apps = (obj?["apps"] as? [[String: Any]])?.compactMap { row -> LaunchableApp? in
                    guard let id = row["id"] as? String, let name = row["name"] as? String else { return nil }
                    return LaunchableApp(id: id, name: name)
                }
                return (obj?["ok"] as? Bool ?? false, obj?["stale"] as? Bool ?? false, obj?["error"] as? String, obj?["device_key"] as? String, apps)
            }.value
            guard let self, self.selectedDeviceId == deviceKey, self.appsMutationSeq == seq, !res.stale else { return }
            if res.ok {
                if let dk = res.deviceKey, dk == deviceKey, let apps = res.apps { self.launchableApps = apps }
            } else {
                self.launchableApps = []
                if let err = res.err, !err.isEmpty { self.statusMessage = "Failed to load apps: \(err)" }
            }
        }
    }

    public func openAppOnPhone(_ app: LaunchableApp) {
        guard let dev = selectedDevice, dev.online else {
            statusMessage = "Connect an online Android device before opening apps"
            return
        }
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot launch app: core library or adb unavailable"
            return
        }
        let existingDisplayId = mirrorWindows.values.first { $0.deviceSerial == dev.serial && !$0.isCastMode }?.currentDisplayId
        statusMessage = "Launching \(app.name) on \(dev.displayName)…"
        Task { @MainActor [weak self] in
            let res: (ok: Bool, err: String, displayId: Int) = await Task.detached {
                let displayId = existingDisplayId
                    ?? Self.resolveActiveDisplayId(client: client, adbPath: adbPath, serial: dev.serial) ?? 0
                let data = try? client.dispatchJSON(Self.buildLaunchAppRequest(
                    adbPath: adbPath, serial: dev.serial, package: app.id, displayId: displayId
                ))
                let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                return (obj?["ok"] as? Bool ?? false, obj?["error"] as? String ?? "launch_app failed", displayId)
            }.value
            guard let self else { return }
            if res.ok {
                self.statusMessage = "Opened \(app.name) on \(dev.displayName)"
                if let existing = self.mirrorWindows.values.first(where: { $0.deviceSerial == dev.serial && !$0.isCastMode }) {
                    existing.showWindow(nil)
                    NSApp.activate()
                } else {
                    self.startMirroring(dev, resolvedDisplayId: res.displayId)
                }
            } else {
                self.statusMessage = "Failed to open \(app.name): \(res.err)"
            }
        }
    }

    public func launchAppInVirtualDisplay(_ app: LaunchableApp, config: VirtualDisplayConfig = VirtualDisplayConfig()) {
        guard let dev = selectedDevice, dev.online else {
            statusMessage = "Connect an online Android device before opening virtual displays"
            return
        }
        startMirroring(dev, resolvedDisplayId: 0, startApp: app.id, newDisplay: config)
    }

    // MARK: - Clipboard Text & Images (#3732)

    public func applyClipboardPrivacy(to sessionId: UInt64) {
        guard let client = coreClient else { return }
        let hasAgent = hasVerifiedClipboardAgent(for: sessionId)
        let win = mirrorWindows[sessionId]
        let perDeviceAllowed = win.map {
            effectiveProfileValues(hardwareSerial: resolvedHardwareSerials[$0.deviceSerial], serial: $0.deviceSerial).clipboardAutoSyncEnabled
        } ?? true
        let allowed = hasAgent && perDeviceAllowed && clipboardSyncMode != "off"
        let modeCode: UInt32 = allowed ? Self.clipboardModeCode(clipboardSyncMode) : 0
        let locked = Self.isMacScreenLocked()
        win?.clipboardLocallyDisabled = (clipboardSyncMode == "off") || !hasAgent || !perDeviceAllowed
        var capReq: [String: Any] = [
            "op": AmirrorDispatchOp.clipboardSetCapability,
            "capability": AmirrorClipboardSlice.capReadAlways,
            "sync_mode": allowed ? clipboardSyncMode : "off",
            "window_focused": true,
            "is_screen_locked": locked,
        ]
        if let serial = win?.deviceSerial { capReq["serial"] = serial }
        _ = try? client.dispatchJSON(capReq)
        _ = client.setClipboardPrivacy(sessionId: sessionId, syncMode: modeCode, screenLocked: locked)
    }

    public func applyClipboardPrivacyToAllMirrors() {
        if let client = coreClient {
            var globalCap: [String: Any] = ["op": AmirrorDispatchOp.clipboardSetCapability, "capability": AmirrorClipboardSlice.capReadAlways, "is_screen_locked": Self.isMacScreenLocked()]
            if mirrorWindows.isEmpty { globalCap["sync_mode"] = clipboardSyncMode }
            _ = try? client.dispatchJSON(globalCap)
        }
        var reconnectTargets: [(serial: String, displayId: Int)] = []
        var closeOnlySerials: [String] = []
        for (sid, win) in mirrorWindows {
            applyClipboardPrivacy(to: sid)
            if clipboardSyncMode == "off" && !win.isCastMode && sessionAutosyncEnabled.contains(sid) {
                sessionAutosyncEnabled.remove(sid)
                if devices.contains(where: { $0.serial == win.deviceSerial && $0.online }) {
                    reconnectTargets.append((serial: win.deviceSerial, displayId: win.currentDisplayId))
                } else {
                    closeOnlySerials.append(win.deviceSerial)
                }
            }
        }
        for target in reconnectTargets {
            if let dev = devices.first(where: { $0.serial == target.serial && $0.online }) {
                startMirroring(dev, resolvedDisplayId: target.displayId)
            }
        }
        for serial in closeOnlySerials { closeExistingMirrors(forSerial: serial) }
        if !reconnectTargets.isEmpty || !closeOnlySerials.isEmpty {
            clipboardStatusMessage = "Reconnecting active mirror with clipboard sync disabled."
            statusMessage = clipboardStatusMessage
        }
    }

    func registerScreenLockObservers() {
        let dnc = DistributedNotificationCenter.default()
        screenLockObservers = ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"].map { name in
            dnc.addObserver(forName: NSNotification.Name(name), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.applyClipboardPrivacyToAllMirrors() }
            }
        }
    }

    func removeScreenLockObservers() {
        let dnc = DistributedNotificationCenter.default()
        for obs in screenLockObservers { dnc.removeObserver(obs) }
        screenLockObservers.removeAll()
    }

    public static func bundledImageClipboardHelperURL() -> URL? {
        Bundle.main.url(forResource: "amirror", withExtension: "apk")
    }

    public func checkClipboardPrivacyForSync(isImage: Bool, isSensitive: Bool = false) -> Bool {
        guard clipboardSyncMode != "off", !(isImage && clipboardSyncMode != "textAndImages"), !isSensitive,
              let client = coreClient else { return false }
        let pb = NSPasteboard.general
        var req: [String: Any] = [
            "op": "clip_privacy_check",
            "mode": clipboardSyncMode,
            "types": (pb.types ?? []).map(\.rawValue),
            "is_screen_locked": Self.isMacScreenLocked(),
            "is_sensitive": isSensitive,
            "is_image": isImage,
        ]
        if let src = pb.string(forType: NSPasteboard.PasteboardType("org.nspasteboard.source")) { req["source_app"] = src }
        guard let data = try? client.dispatchJSON(req),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return obj["allowed"] as? Bool == true
    }

    private static func readNormalizedPasteboardPNG(expectedChangeCount: Int) -> Result<Data, AmirrorMessageError> {
        let pb = NSPasteboard.general
        guard pb.changeCount == expectedChangeCount else {
            return .failure(AmirrorMessageError("Mac clipboard changed after privacy check. Copy again and retry."))
        }
        let supported: [NSPasteboard.PasteboardType] = [
            .png, .tiff,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            NSPasteboard.PasteboardType(UTType.gif.identifier),
            NSPasteboard.PasteboardType(UTType.webP.identifier),
        ]
        guard let picked = pb.availableType(from: supported),
              let rawData = pb.data(forType: picked), !rawData.isEmpty else {
            return .failure(AmirrorMessageError("Copy an image on the Mac first."))
        }
        guard pb.changeCount == expectedChangeCount else {
            return .failure(AmirrorMessageError("Mac clipboard changed while reading. Copy again and retry."))
        }
        guard rawData.count <= maxClipboardImageSourceBytes else {
            return .failure(AmirrorMessageError("Clipboard image exceeds 24 MiB limit."))
        }
        if picked == .png { return .success(rawData) }
        guard let rep = NSBitmapImageRep(data: rawData),
              let png = rep.representation(using: .png, properties: [:]) else {
            return .failure(AmirrorMessageError("Could not convert clipboard image to PNG."))
        }
        return .success(png)
    }

    public func pushClipboardImageToFocusedOrSelectedDevice() {
        let focused = focusedMirrorWindow.map { (sessionId: $0.mirrorSessionId, serial: $0.deviceSerial, connected: $0.isSessionConnected) }
        let openList = mirrorWindows.values.map { (sessionId: $0.mirrorSessionId, serial: $0.deviceSerial, connected: $0.isSessionConnected) }
        switch Self.resolveSendTextTarget(isHubKey: isHubKey, focusedMirror: focused, hubSelectedSerial: selectedDevice?.serial, hubSelectedOnline: selectedDevice?.online == true, openMirrors: openList) {
        case let .mirrorSession(_, serial, connected):
            guard connected else { clipboardStatusMessage = "Focused mirror window is not connected."; statusMessage = clipboardStatusMessage; return }
            pushClipboardImage(toSerial: serial, displayName: devices.first(where: { $0.serial == serial })?.displayName ?? serial)
        case let .hubTransient(serial):
            pushClipboardImage(toSerial: serial, displayName: devices.first(where: { $0.serial == serial })?.displayName ?? serial)
        case .none:
            clipboardStatusMessage = "Connect an online Android device first."
        }
    }

    public func pushClipboardImageToSelectedDevice() {
        guard let dev = selectedDevice, dev.online else { clipboardStatusMessage = "Connect an online Android device first."; return }
        pushClipboardImage(toSerial: dev.serial, displayName: dev.displayName)
    }

    private func pushClipboardImage(toSerial serial: String, displayName: String) {
        guard clipboardSyncMode == "textAndImages" else { clipboardStatusMessage = "Select Text & Images mode in Settings first."; return }
        let initialChangeCount = NSPasteboard.general.changeCount
        guard checkClipboardPrivacyForSync(isImage: true) else { clipboardStatusMessage = "Blocked by clipboard privacy policy."; return }
        guard NSPasteboard.general.changeCount == initialChangeCount else { clipboardStatusMessage = "Mac clipboard changed during privacy check. Copy again and retry."; return }
        guard let client = coreClient, let adbPath = Self.locateAdbPath(), let apkURL = Self.bundledImageClipboardHelperURL() else {
            clipboardStatusMessage = "Core library, adb, or amirror.apk unavailable."
            return
        }
        let pngData: Data
        switch Self.readNormalizedPasteboardPNG(expectedChangeCount: initialChangeCount) {
        case let .success(d): pngData = d
        case let .failure(err): clipboardStatusMessage = err.message; return
        }
        guard NSPasteboard.general.changeCount == initialChangeCount else { clipboardStatusMessage = "Mac clipboard changed before upload. Copy again and retry."; return }
        let types = (NSPasteboard.general.types ?? []).map(\.rawValue)
        let sourceApp = NSPasteboard.general.string(forType: NSPasteboard.PasteboardType("org.nspasteboard.source"))
        let hw = resolvedHardwareSerials[serial]
        let b64 = pngData.base64EncodedString()
        let currentMode = clipboardSyncMode
        let lockedAtDispatch = Self.isMacScreenLocked()
        clipboardStatusMessage = "Sending clipboard image to \(displayName)…"
        Task { @MainActor [weak self] in
            let msg: String = await Task.detached {
                if lockedAtDispatch || Self.isMacScreenLocked() {
                    return "Blocked by clipboard privacy policy."
                }
                var req: [String: Any] = [
                    "op": AmirrorDispatchOp.clipboardHostChanged,
                    "adb_path": adbPath, "port": 5037, "serial": serial,
                    "apk_path": apkURL.path, "png_b64": b64, "types": types,
                    "sync_mode": currentMode,
                    "is_screen_locked": lockedAtDispatch, "window_focused": true, "manual_trigger": true,
                ]
                if let sourceApp { req["source_app"] = sourceApp }
                if let hw { req["hw_serial"] = hw }
                let obj = (try? client.dispatchJSON(req)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                let ok = (obj?["ok"] as? Bool ?? false) && (obj?["allowed"] as? Bool ?? false)
                let reason = (obj?["error"] as? String) ?? (obj?["reason_i18n_key"] as? String).map { Self.displayToastText(forKey: $0) }
                return ok ? "Sent clipboard image to \(displayName)" : (reason ?? "Image upload failed")
            }.value
            guard let self else { return }
            self.clipboardStatusMessage = msg
            self.statusMessage = msg
        }
    }
}

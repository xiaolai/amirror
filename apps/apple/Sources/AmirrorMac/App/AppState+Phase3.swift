import AmirrorCoreFFI
import AppKit
import CryptoKit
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
        guard let serial = selectedDevice?.serial else {
            notificationAllowedAppsText = ""
            return
        }
        notificationAllowedAppsText = allowedNotificationApps(forDeviceKey: serial).joined(separator: ", ")
    }

    public func saveNotificationAllowedAppsFromText(normalizeField: Bool = false) {
        guard let serial = selectedDevice?.serial else { return }
        let parsed = NotificationBridgeClient.parseAllowedPackages(notificationAllowedAppsText)
        var nextMap = cachedGlobalPrefs.notifyAllowedApps
        if parsed.isEmpty {
            nextMap.removeValue(forKey: serial)
        } else {
            nextMap[serial] = parsed
        }
        persistGlobalPrefsPatch { $0.notifyAllowedApps = nextMap }
        if normalizeField {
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
        if let idx = appFavorites.firstIndex(where: { $0.id == app.id && $0.deviceId == deviceId }) {
            appFavorites.remove(at: idx)
        } else {
            appFavorites.append(AppFavoriteEntry(id: app.id, name: app.name, deviceId: deviceId))
        }
        var favMap = cachedGlobalPrefs.appFavorites
        let ids = appFavorites.filter { $0.deviceId == deviceId }.map(\.id)
        if ids.isEmpty { favMap.removeValue(forKey: deviceId) } else { favMap[deviceId] = ids }
        persistGlobalPrefsPatch { $0.appFavorites = favMap }
        sortLaunchableApps(deviceId: deviceId)
    }

    private func sortLaunchableApps(deviceId: String?) {
        let favIds = Set(appFavorites.filter { $0.deviceId == deviceId }.map(\.id))
        launchableApps.sort { lhs, rhs in
            let lf = favIds.contains(lhs.id)
            let rf = favIds.contains(rhs.id)
            if lf != rf { return lf }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    public func refreshLaunchableApps() {
        guard let dev = selectedDevice, dev.online,
              let client = coreClient,
              let adbPath = Self.locateAdbPath() else {
            if launchableApps.isEmpty {
                statusMessage = "Connect an online Android device to browse apps"
            }
            return
        }
        Task.detached { [weak self] in
            let res = try? client.adbExec(
                adbPath: adbPath,
                args: [
                    "-s", dev.serial, "shell", "cmd", "package", "query-activities",
                    "--brief", "-a", "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER",
                ],
                timeoutMs: 8_000,
                maxBytes: 1024 * 1024
            )
            var pkgs = Set<String>()
            if let res, res.ok, res.status == 0 {
                let text = String(decoding: res.stdout, as: UTF8.self)
                for raw in text.split(whereSeparator: \.isNewline) {
                    let line = raw.trimmingCharacters(in: .whitespaces)
                    guard let slash = line.firstIndex(of: "/") else { continue }
                    let pkg = String(line[..<slash])
                    if pkg.contains("."), !pkg.contains(" ") { pkgs.insert(pkg) }
                }
            }
            if pkgs.isEmpty {
                let pm = try? client.adbExec(
                    adbPath: adbPath,
                    args: ["-s", dev.serial, "shell", "pm", "list", "packages", "-3"],
                    timeoutMs: 8_000,
                    maxBytes: 512 * 1024
                )
                if let pm, pm.ok, pm.status == 0 {
                    for raw in String(decoding: pm.stdout, as: UTF8.self).split(whereSeparator: \.isNewline) {
                        let line = raw.trimmingCharacters(in: .whitespaces)
                        if line.hasPrefix("package:") {
                            let pkg = String(line.dropFirst("package:".count))
                            if !pkg.isEmpty { pkgs.insert(pkg) }
                        }
                    }
                }
            }
            let apps = pkgs.map { pkg in
                let tail = pkg.split(separator: ".").last.map(String.init) ?? pkg
                let display = tail.prefix(1).uppercased() + tail.dropFirst()
                return LaunchableApp(id: pkg, name: display)
            }
            await MainActor.run {
                guard let self else { return }
                self.launchableApps = apps
                self.sortLaunchableApps(deviceId: dev.id)
            }
        }
    }

    /// Calls real 3A `launch_app` FFI (`am start`) and opens or focuses the mirror window.
    public func openAppOnPhone(_ app: LaunchableApp) {
        guard let dev = selectedDevice, dev.online else {
            statusMessage = "Connect an online Android device before opening apps"
            return
        }
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot launch app: core library or adb unavailable"
            return
        }
        let existingMirror = mirrorWindows.values.first { $0.deviceSerial == dev.serial && !$0.isCastMode }
        statusMessage = "Launching \(app.name) on \(dev.displayName)…"
        Task.detached { [weak self] in
            let displayId = existingMirror?.currentDisplayId
                ?? Self.resolveActiveDisplayId(client: client, adbPath: adbPath, serial: dev.serial)
                ?? 0
            let req = Self.buildLaunchAppRequest(
                adbPath: adbPath,
                serial: dev.serial,
                package: app.id,
                displayId: displayId
            )
            let data = try? client.dispatchJSON(req)
            let obj = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            let err = obj?["error"] as? String ?? "launch_app failed"
            await MainActor.run {
                guard let self else { return }
                if ok {
                    self.statusMessage = "Opened \(app.name) on \(dev.displayName)"
                    if let existing = self.mirrorWindows.values.first(where: { $0.deviceSerial == dev.serial && !$0.isCastMode }) {
                        existing.showWindow(nil)
                        NSApp.activate()
                    } else {
                        self.startMirroring(dev, resolvedDisplayId: displayId)
                    }
                } else {
                    self.statusMessage = "Failed to open \(app.name): \(err)"
                }
            }
        }
    }

    /// Opens an Android app in its own virtual display mirror window (`start_app` + `new_display`).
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
        let perDeviceAllowed: Bool
        if let serial = win?.deviceSerial {
            perDeviceAllowed = effectiveProfileValues(
                hardwareSerial: resolvedHardwareSerials[serial],
                serial: serial
            ).clipboardAutoSyncEnabled
        } else {
            perDeviceAllowed = true
        }
        let allowed = hasAgent && perDeviceAllowed && clipboardSyncMode != "off"
        let modeCode: UInt32 = allowed ? Self.clipboardModeCode(clipboardSyncMode) : 0
        let locked = Self.isMacScreenLocked()
        if let win {
            win.clipboardLocallyDisabled = (clipboardSyncMode == "off") || !hasAgent || !perDeviceAllowed
        }
        _ = client.setClipboardPrivacy(sessionId: sessionId, syncMode: modeCode, screenLocked: locked)
    }

    public func applyClipboardPrivacyToAllMirrors() {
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
        for serial in closeOnlySerials {
            closeExistingMirrors(forSerial: serial)
        }
        if !reconnectTargets.isEmpty || !closeOnlySerials.isEmpty {
            clipboardStatusMessage = "Reconnecting active mirror with clipboard sync disabled."
            statusMessage = clipboardStatusMessage
        }
    }

    func registerScreenLockObservers() {
        let dnc = DistributedNotificationCenter.default()
        let locked = dnc.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyClipboardPrivacyToAllMirrors() }
        }
        let unlocked = dnc.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyClipboardPrivacyToAllMirrors() }
        }
        screenLockObservers = [locked, unlocked]
    }

    func removeScreenLockObservers() {
        let dnc = DistributedNotificationCenter.default()
        for obs in screenLockObservers { dnc.removeObserver(obs) }
        screenLockObservers.removeAll()
    }

    public static func bundledImageClipboardHelperURL() -> URL? {
        Bundle.main.url(forResource: "ImageClipboardHelper", withExtension: "apk")
    }

    public func checkClipboardPrivacyForSync(isImage: Bool, isSensitive: Bool = false) -> Bool {
        guard clipboardSyncMode != "off" else { return false }
        if isImage && clipboardSyncMode != "textAndImages" { return false }
        if isSensitive { return false }
        let pb = NSPasteboard.general
        let types = (pb.types ?? []).map(\.rawValue)
        let sourceApp = pb.string(forType: NSPasteboard.PasteboardType("org.nspasteboard.source"))
        let locked = Self.isMacScreenLocked()
        guard let client = coreClient else { return false }
        var req: [String: Any] = [
            "op": "clip_privacy_check",
            "mode": clipboardSyncMode,
            "types": types,
            "is_screen_locked": locked,
            "is_sensitive": isSensitive,
            "is_image": isImage,
        ]
        if let sourceApp { req["source_app"] = sourceApp }
        guard let data = try? client.dispatchJSON(req),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return false
        }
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
              let rawData = pb.data(forType: picked),
              !rawData.isEmpty else {
            return .failure(AmirrorMessageError("Copy an image on the Mac first."))
        }
        guard pb.changeCount == expectedChangeCount else {
            return .failure(AmirrorMessageError("Mac clipboard changed while reading. Copy again and retry."))
        }
        guard rawData.count <= maxClipboardImageSourceBytes else {
            return .failure(AmirrorMessageError("Clipboard image exceeds 24 MiB limit."))
        }
        if picked == .png {
            return .success(rawData)
        }
        guard let rep = NSBitmapImageRep(data: rawData),
              let png = rep.representation(using: .png, properties: [:]) else {
            return .failure(AmirrorMessageError("Could not convert clipboard image to PNG."))
        }
        return .success(png)
    }

    /// Resolves focused mirror window first (never sending A's clipboard image to Hub-selected B).
    public func pushClipboardImageToFocusedOrSelectedDevice() {
        let focused = focusedMirrorWindow.map {
            (sessionId: $0.mirrorSessionId, serial: $0.deviceSerial, connected: $0.isSessionConnected)
        }
        let openList = mirrorWindows.values.map {
            (sessionId: $0.mirrorSessionId, serial: $0.deviceSerial, connected: $0.isSessionConnected)
        }
        let target = Self.resolveSendTextTarget(
            isHubKey: isHubKey,
            focusedMirror: focused,
            hubSelectedSerial: selectedDevice?.serial,
            hubSelectedOnline: selectedDevice?.online == true,
            openMirrors: openList
        )
        let targetSerial: String
        let targetDisplay: String
        switch target {
        case let .mirrorSession(_, serial, connected):
            guard connected else {
                clipboardStatusMessage = "Focused mirror window is not connected."
                statusMessage = clipboardStatusMessage
                return
            }
            targetSerial = serial
            targetDisplay = devices.first(where: { $0.serial == serial })?.displayName ?? serial
        case let .hubTransient(serial):
            targetSerial = serial
            targetDisplay = devices.first(where: { $0.serial == serial })?.displayName ?? serial
        case .none:
            clipboardStatusMessage = "Connect an online Android device first."
            return
        }
        pushClipboardImage(toSerial: targetSerial, displayName: targetDisplay)
    }

    /// Uploads the current Mac clipboard image to Android via 3A `clip_push_image` (`UploadProvider`).
    public func pushClipboardImageToSelectedDevice() {
        guard let dev = selectedDevice, dev.online else {
            clipboardStatusMessage = "Connect an online Android device first."
            return
        }
        pushClipboardImage(toSerial: dev.serial, displayName: dev.displayName)
    }

    private func pushClipboardImage(toSerial serial: String, displayName: String) {
        guard clipboardSyncMode == "textAndImages" else {
            clipboardStatusMessage = "Select Text & Images mode in Settings first."
            return
        }
        // Snapshot changeCount BEFORE privacy inspection to close the TOCTOU window.
        let initialChangeCount = NSPasteboard.general.changeCount
        guard checkClipboardPrivacyForSync(isImage: true) else {
            clipboardStatusMessage = "Blocked by clipboard privacy policy."
            return
        }
        guard NSPasteboard.general.changeCount == initialChangeCount else {
            clipboardStatusMessage = "Mac clipboard changed during privacy check. Copy again and retry."
            return
        }
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            clipboardStatusMessage = "Core library or adb unavailable."
            return
        }
        guard let apkURL = Self.bundledImageClipboardHelperURL(),
              let apkData = try? Data(contentsOf: apkURL) else {
            clipboardStatusMessage = "ImageClipboardHelper.apk is not bundled in this build."
            return
        }
        let pngData: Data
        switch Self.readNormalizedPasteboardPNG(expectedChangeCount: initialChangeCount) {
        case let .success(d): pngData = d
        case let .failure(err):
            clipboardStatusMessage = err.message
            return
        }
        guard NSPasteboard.general.changeCount == initialChangeCount else {
            clipboardStatusMessage = "Mac clipboard changed before upload. Copy again and retry."
            return
        }
        let apkSha = SHA256.hash(data: apkData).map { String(format: "%02x", $0) }.joined()
        let b64 = pngData.base64EncodedString()
        clipboardStatusMessage = "Sending clipboard image to \(displayName)…"
        let hw = resolvedHardwareSerials[serial]
        Task.detached { [weak self] in
            // Validate PNG structure via 3A Rust validator before invoking ADB.
            guard let vData = try? client.dispatchJSON(["op": "clip_image_validate", "png_b64": b64]),
                  let vObj = (try? JSONSerialization.jsonObject(with: vData)) as? [String: Any],
                  vObj["ok"] as? Bool == true else {
                await MainActor.run { self?.clipboardStatusMessage = "Invalid PNG clipboard payload." }
                return
            }
            var req: [String: Any] = [
                "op": "clip_push_image",
                "adb_path": adbPath,
                "port": 5037,
                "serial": serial,
                "apk_sha256": apkSha,
                "png_b64": b64,
            ]
            if let hw { req["hw_serial"] = hw }
            let resp = try? client.dispatchJSON(req)
            let obj = resp.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let ok = obj?["ok"] as? Bool ?? false
            let err = obj?["error"] as? String ?? "UploadProvider error"
            await MainActor.run {
                guard let self else { return }
                self.clipboardStatusMessage = ok
                    ? "Sent clipboard image to \(displayName)"
                    : "Image clipboard failed: \(err)"
                self.statusMessage = self.clipboardStatusMessage
            }
        }
    }
}

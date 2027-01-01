import AmirrorCoreFFI
import AppKit
import Foundation
import SpinaGenerated

extension AppState {
    // MARK: - Per-Device Settings Profiles (`ro.serialno`)

    public struct EffectiveDeviceSettings: Equatable, Sendable {
        public let videoQuality: String
        public let videoCodec: String
        public let targetFps: Int
        public let audioEnabled: Bool
        public let audioSource: String
        public let autoTurnScreenOff: Bool
        public let powerOffOnClose: Bool
        public let directHidKeyMode: Bool
        public let clipboardAutoSyncEnabled: Bool
    }

    public var activeDeviceProfileKey: String? {
        guard let device = selectedDevice else { return nil }
        return WirelessAdbHelper.profileKey(
            hardwareSerial: resolvedHardwareSerials[device.serial],
            transportSerial: device.serial
        )
    }

    public var selectedDeviceProfileLabel: String {
        guard let device = selectedDevice else {
            return SpinaStrings.tr("settings_profile_defaults")
        }
        return SpinaStrings.tr("settings_profile_applying_fmt").replacingOccurrences(of: "{name}", with: device.displayName)
    }

    public var selectedDeviceHasProfileOverrides: Bool {
        guard let key = activeDeviceProfileKey else { return false }
        return cachedDeviceProfiles[key] != nil || transientProfileOverrides[key] != nil
    }

    private func profileForKey(_ key: String) -> AmirrorCoreClient.CoreDeviceProfile? {
        transientProfileOverrides[key] ?? cachedDeviceProfiles[key]
    }

    public func effectiveProfileValues(hardwareSerial: String?, serial: String) -> EffectiveDeviceSettings {
        let key = WirelessAdbHelper.profileKey(hardwareSerial: hardwareSerial, transportSerial: serial)
        let profile = profileForKey(key)
        let globalQuality = defaults.string(forKey: Keys.videoQuality) ?? SpinaDefaults.mirrorVideoQuality
        let globalCodec = Self.normalizeVideoCodec(defaults.string(forKey: Keys.videoCodec))
        let globalFps = defaults.object(forKey: Keys.targetFps) != nil
            ? defaults.integer(forKey: Keys.targetFps)
            : SpinaDefaults.mirrorFps
        let globalAudio = defaults.object(forKey: Keys.audioEnabled) != nil
            ? defaults.bool(forKey: Keys.audioEnabled)
            : SpinaDefaults.mirrorAudioEnabled
        let globalAudioSource = AudioSourcePreset.normalize(defaults.string(forKey: Keys.audioSource)).rawValue
        let globalAutoOff = defaults.bool(forKey: Keys.autoTurnScreenOff)
        let globalPowerOff = defaults.bool(forKey: Keys.powerOffOnClose)
        let globalDirectHid = defaults.object(forKey: Keys.directHidKeyMode) != nil
            ? defaults.bool(forKey: Keys.directHidKeyMode)
            : true
        let clipAutoSync: Bool
        if let profile {
            clipAutoSync = Self.normalizeClipboardMode(profile.mirrorClipboardSyncMode) != "off"
        } else {
            clipAutoSync = true
        }
        return EffectiveDeviceSettings(
            videoQuality: profile?.mirrorVideoQuality ?? globalQuality,
            videoCodec: Self.normalizeVideoCodec(profile?.mirrorVideoCodec ?? globalCodec),
            targetFps: profile?.mirrorFps ?? globalFps,
            audioEnabled: profile?.mirrorAudioEnabled ?? globalAudio,
            audioSource: AudioSourcePreset.normalize(profile?.mirrorAudioSource ?? globalAudioSource).rawValue,
            autoTurnScreenOff: profile?.mirrorAutoScreenOff ?? globalAutoOff,
            powerOffOnClose: profile?.mirrorPowerOffOnClose ?? globalPowerOff,
            directHidKeyMode: profile?.mirrorDirectHidMode ?? globalDirectHid,
            clipboardAutoSyncEnabled: clipAutoSync
        )
    }

    public func loadEffectiveSettingsForSelectedDevice() {
        isLoadingDeviceProfile = true
        defer { isLoadingDeviceProfile = false }
        guard let device = selectedDevice else {
            videoQuality = defaults.string(forKey: Keys.videoQuality) ?? SpinaDefaults.mirrorVideoQuality
            videoCodec = Self.normalizeVideoCodec(defaults.string(forKey: Keys.videoCodec))
            targetFps = defaults.object(forKey: Keys.targetFps) != nil
                ? defaults.integer(forKey: Keys.targetFps)
                : SpinaDefaults.mirrorFps
            audioEnabled = defaults.object(forKey: Keys.audioEnabled) != nil
                ? defaults.bool(forKey: Keys.audioEnabled)
                : SpinaDefaults.mirrorAudioEnabled
            audioSourcePreset = AudioSourcePreset.normalize(defaults.string(forKey: Keys.audioSource)).rawValue
            autoTurnScreenOff = defaults.bool(forKey: Keys.autoTurnScreenOff)
            powerOffOnClose = defaults.bool(forKey: Keys.powerOffOnClose)
            directHidKeyMode = defaults.object(forKey: Keys.directHidKeyMode) != nil
                ? defaults.bool(forKey: Keys.directHidKeyMode)
                : true
            deviceClipboardAutoSyncEnabled = true
            return
        }
        let eff = effectiveProfileValues(
            hardwareSerial: resolvedHardwareSerials[device.serial],
            serial: device.serial
        )
        videoQuality = eff.videoQuality
        videoCodec = eff.videoCodec
        targetFps = eff.targetFps
        audioEnabled = eff.audioEnabled
        audioSourcePreset = eff.audioSource
        autoTurnScreenOff = eff.autoTurnScreenOff
        powerOffOnClose = eff.powerOffOnClose
        directHidKeyMode = eff.directHidKeyMode
        deviceClipboardAutoSyncEnabled = eff.clipboardAutoSyncEnabled
    }

    public nonisolated static func matchingMirrorSessionIds(
        forProfileKey targetKey: String,
        windows: [(sessionId: UInt64, serial: String, isCastMode: Bool)],
        hardwareSerials: [String: String]
    ) -> [UInt64] {
        windows.compactMap { win in
            guard !win.isCastMode else { return nil }
            let winKey = WirelessAdbHelper.profileKey(
                hardwareSerial: hardwareSerials[win.serial],
                transportSerial: win.serial
            )
            return winKey == targetKey ? win.sessionId : nil
        }
    }

    // MARK: - ProfileStore v2 Single-Writer Bridge & One-Time Legacy Migration

    func explicitAudioSourceOverride(hardwareSerial: String?, serial: String) -> String? {
        let key = WirelessAdbHelper.profileKey(hardwareSerial: hardwareSerial, transportSerial: serial)
        for raw in [profileForKey(key)?.mirrorAudioSource, defaults.string(forKey: Keys.audioSource)].compactMap({ $0 }) where !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return AudioSourcePreset.normalize(raw).rawValue
        }
        return nil
    }

    func defaultCoreDeviceProfile() -> AmirrorCoreClient.CoreDeviceProfile {
        AmirrorCoreClient.CoreDeviceProfile(
            mirrorVideoQuality: defaults.string(forKey: Keys.videoQuality) ?? SpinaDefaults.mirrorVideoQuality,
            mirrorFps: defaults.object(forKey: Keys.targetFps) != nil ? defaults.integer(forKey: Keys.targetFps) : SpinaDefaults.mirrorFps,
            mirrorAudioEnabled: defaults.object(forKey: Keys.audioEnabled) != nil ? defaults.bool(forKey: Keys.audioEnabled) : SpinaDefaults.mirrorAudioEnabled,
            mirrorDisplayId: SpinaDefaults.mirrorDisplayId,
            mirrorAutoReconnect: defaults.object(forKey: Keys.autoReconnect) != nil ? defaults.bool(forKey: Keys.autoReconnect) : SpinaDefaults.mirrorAutoReconnect,
            mirrorClipboardSyncMode: "textOnly",
            mirrorKeepPhoneScreenAwake: defaults.object(forKey: Keys.keepScreenAwake) != nil ? defaults.bool(forKey: Keys.keepScreenAwake) : SpinaDefaults.mirrorKeepPhoneScreenAwake,
            mirrorVideoCodec: Self.normalizeVideoCodec(defaults.string(forKey: Keys.videoCodec)),
            mirrorAudioSource: defaults.string(forKey: Keys.audioSource).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : AudioSourcePreset.normalize($0).rawValue },
            mirrorDirectHidMode: defaults.object(forKey: Keys.directHidKeyMode) != nil ? defaults.bool(forKey: Keys.directHidKeyMode) : true,
            mirrorAutoScreenOff: defaults.bool(forKey: Keys.autoTurnScreenOff),
            mirrorPowerOffOnClose: defaults.bool(forKey: Keys.powerOffOnClose)
        )
    }

    func updateDeviceProfile(forKey key: String, patchCore: (inout AmirrorCoreClient.CoreDeviceProfile) -> Void) {
        var patched = profileForKey(key) ?? defaultCoreDeviceProfile()
        patchCore(&patched)
        if let client = coreClient, let res = try? client.setPrefs(serial: key, profile: patched), res.ok {
            cachedDeviceProfiles[key] = res.profile ?? patched
            transientProfileOverrides.removeValue(forKey: key)
        } else {
            // Transient ip:port keys are rejected by Core ro.serialno validation; hold strictly in memory for the session.
            transientProfileOverrides[key] = patched
        }
    }

    func hydrateFromCorePrefs(_ snapGlobal: AmirrorCoreClient.CoreGlobalPrefs, profiles: [String: AmirrorCoreClient.CoreDeviceProfile]? = nil) {
        cachedGlobalPrefs = snapGlobal
        if let profiles { cachedDeviceProfiles = profiles }
        lastWifiAdbEndpoint = snapGlobal.lastWifiAdbEndpoint
        wirelessEndpoints = snapGlobal.savedWifiEndpoints.map {
            SavedWirelessEndpoint(alias: $0.alias, hostPort: $0.endpoint, hardwareSerial: $0.hardwareSerial)
        }
        isLoadingDeviceProfile = true
        if let n = snapGlobal.notificationsEnabled { notificationsEnabled = n }
        if let nr = snapGlobal.notificationRepliesEnabled { notificationRepliesEnabled = nr }
        if let tg = snapGlobal.trackpadGesturesEnabled { trackpadGesturesEnabled = tg }
        if let tray = snapGlobal.keepRunningInTray {
            keepRunningInTray = tray
            AppDelegateState.shared.keepRunningInTray = tray
        }
        isLoadingDeviceProfile = false
    }

    @discardableResult
    func persistGlobalPrefsPatch(_ mutate: (inout AmirrorCoreClient.CoreGlobalPrefs) -> Void) -> Bool {
        var next = (try? coreClient?.getPrefs().global) ?? cachedGlobalPrefs
        mutate(&next)
        guard let client = coreClient else { cachedGlobalPrefs = next; return true }
        if let res = try? client.setPrefs(global: next), res.ok, let committed = res.global { cachedGlobalPrefs = committed; return true }
        statusMessage = "Failed to save preferences."
        return false
    }

    /// One-time additive migration from legacy `UserDefaults` (read-only!) into Rust `ProfileStore` v2.
    func migrateUserDefaultsToProfileStoreIfNeeded() {
        guard let client = coreClient else { return }
        let fileExists = client.profilePath.map { FileManager.default.fileExists(atPath: $0) } ?? true
        if client.profilePath != nil && defaults.bool(forKey: Keys.profileStoreMigratedKey) && fileExists {
            if let snap = try? client.getPrefs() {
                hydrateFromCorePrefs(snap.global, profiles: snap.profiles)
            }
            return
        }
        let legacyEndpoints = WirelessAdbHelper.loadLegacyEndpoints(from: defaults).map {
            AmirrorSavedWifiEndpoint(alias: $0.alias, endpoint: $0.hostPort, hardwareSerial: $0.hardwareSerial)
        }
        var legacyFavs: [String: [String]] = [:]
        if let data = defaults.data(forKey: Self.appFavoritesStorageKey),
           let decoded = try? JSONDecoder().decode([AppFavoriteEntry].self, from: data) {
            for fav in decoded { legacyFavs[fav.deviceId, default: []].append(fav.id) }
        }
        let legacyGlobal = AmirrorCoreClient.CoreGlobalPrefs(
            keepRunningInTray: defaults.object(forKey: Keys.keepRunningInTray) != nil ? defaults.bool(forKey: Keys.keepRunningInTray) : nil,
            savedWifiEndpoints: legacyEndpoints,
            notifyAllowedApps: NotificationBridgeClient.loadLegacyAllowedApps(defaults: defaults),
            appFavorites: legacyFavs,
            notificationsEnabled: defaults.object(forKey: Keys.notificationsEnabled) != nil ? defaults.bool(forKey: Keys.notificationsEnabled) : nil,
            notificationRepliesEnabled: defaults.object(forKey: Keys.notificationRepliesEnabled) != nil ? defaults.bool(forKey: Keys.notificationRepliesEnabled) : nil,
            trackpadGesturesEnabled: defaults.object(forKey: Keys.trackpadGesturesEnabled) != nil ? defaults.bool(forKey: Keys.trackpadGesturesEnabled) : nil
        )
        var legacyProfiles: [String: AmirrorCoreClient.CoreDeviceProfile] = [:]
        if let data = defaults.data(forKey: WirelessAdbHelper.legacyProfilesKey),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] {
            let base = defaultCoreDeviceProfile()
            for (k, entry) in raw {
                var p = base
                if let v = entry["videoQuality"] as? String { p.mirrorVideoQuality = v }
                if let v = entry["videoCodec"] as? String { p.mirrorVideoCodec = Self.normalizeVideoCodec(v) }
                if let v = entry["targetFps"] as? Int { p.mirrorFps = v }
                if let v = entry["audioEnabled"] as? Bool { p.mirrorAudioEnabled = v }
                if let v = entry["audioSource"] as? String {
                    let preset = AudioSourcePreset.normalize(v)
                    p.mirrorAudioSource = preset.rawValue
                    p.mirrorAudioDup = preset.audioDup
                }
                if let v = entry["autoTurnScreenOff"] as? Bool { p.mirrorAutoScreenOff = v }
                if let v = entry["powerOffOnClose"] as? Bool { p.mirrorPowerOffOnClose = v }
                if let v = entry["directHidKeyMode"] as? Bool { p.mirrorDirectHidMode = v }
                if let v = entry["clipboardAutoSyncEnabled"] as? Bool {
                    p.mirrorClipboardSyncMode = v ? Self.resolveInitialClipboardSyncMode(defaults: defaults) : "off"
                }
                legacyProfiles[k] = p
            }
        }
        guard let res = try? client.migrateLegacyPrefs(global: legacyGlobal, profiles: legacyProfiles),
              res.ok, let committed = res.global else { return }
        if client.profilePath != nil {
            defaults.set(true, forKey: Keys.profileStoreMigratedKey)
        }
        let refreshed = try? client.getPrefs().profiles
        hydrateFromCorePrefs(committed, profiles: refreshed)
    }

    public func resetSelectedDeviceProfile() {
        guard let key = activeDeviceProfileKey, let serial = selectedDevice?.serial else { return }
        transientProfileOverrides.removeValue(forKey: key)
        if let client = coreClient {
            if let res = try? client.setPrefs(serial: key, deleteProfile: true), res.ok {
                cachedDeviceProfiles.removeValue(forKey: key)
            }
        } else {
            cachedDeviceProfiles.removeValue(forKey: key)
        }
        loadEffectiveSettingsForSelectedDevice()
        let windowSummaries = mirrorWindows.map {
            (sessionId: $0.key, serial: $0.value.deviceSerial, isCastMode: $0.value.isCastMode)
        }
        for sid in Self.matchingMirrorSessionIds(forProfileKey: key, windows: windowSummaries, hardwareSerials: resolvedHardwareSerials) {
            if let win = mirrorWindows[sid] {
                win.directHidKeyMode = directHidKeyMode
                applyClipboardPrivacy(to: sid)
            }
        }
        statusMessage = "Reset overrides for \(selectedDevice?.displayName ?? serial)"
    }

    public func resetAllSettings() {
        guard let client = coreClient else {
            statusMessage = "Could not reset all settings (profile store unavailable)."
            return
        }
        guard let snapshot = try? client.getPrefs(), snapshot.ok else {
            statusMessage = "Could not reset all settings (failed to read saved profiles)."
            return
        }
        let storedKeys = Array(snapshot.profiles.keys)
        var failedKeys: [String] = []
        for key in storedKeys {
            if let res = try? client.setPrefs(serial: key, deleteProfile: true), res.ok {
                cachedDeviceProfiles.removeValue(forKey: key)
            } else {
                failedKeys.append(key)
            }
        }
        guard failedKeys.isEmpty else {
            loadEffectiveSettingsForSelectedDevice()
            statusMessage = "Could not reset all settings (failed to clear saved profiles)."
            return
        }
        guard let latestSnapshot = try? client.getPrefs(), latestSnapshot.ok else {
            loadEffectiveSettingsForSelectedDevice()
            statusMessage = "Could not reset all settings (failed to read saved profiles)."
            return
        }
        var nextGlobal = latestSnapshot.global
        nextGlobal.keepRunningInTray = nil
        nextGlobal.notificationsEnabled = nil
        nextGlobal.notificationRepliesEnabled = nil
        nextGlobal.trackpadGesturesEnabled = nil
        nextGlobal.notifyAllowedApps = [:]
        guard let res = try? client.setPrefs(global: nextGlobal), res.ok, let committed = res.global else {
            loadEffectiveSettingsForSelectedDevice()
            statusMessage = "Could not reset all settings (failed to save preferences)."
            return
        }
        cachedGlobalPrefs = committed
        cachedDeviceProfiles.removeAll()
        lastWifiAdbEndpoint = committed.lastWifiAdbEndpoint
        wirelessEndpoints = committed.savedWifiEndpoints.map {
            SavedWirelessEndpoint(alias: $0.alias, hostPort: $0.endpoint, hardwareSerial: $0.hardwareSerial)
        }
        let keysToClear = [
            Keys.videoQuality, Keys.videoCodec, Keys.targetFps, Keys.audioEnabled, Keys.audioSource,
            Keys.autoReconnect, Keys.keepScreenAwake, Keys.autoTurnScreenOff, Keys.powerOffOnClose,
            Keys.clipboardSyncMode, Keys.directHidKeyMode, Keys.trackpadGesturesEnabled,
            Keys.notificationsEnabled, Keys.notificationRepliesEnabled, Keys.automaticUpdateChecks,
            Keys.dynamicDockIconEnabled, Keys.keepRunningInTray, "amirror.defaults.clipboardSyncMode",
        ]
        for key in keysToClear { defaults.removeObject(forKey: key) }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("mirror.profile.") {
            defaults.removeObject(forKey: key)
        }
        if coreClient?.profilePath != nil { defaults.set(true, forKey: Keys.profileStoreMigratedKey) }
        transientProfileOverrides.removeAll()
        isLoadingDeviceProfile = true
        autoReconnect = SpinaDefaults.mirrorAutoReconnect
        keepScreenAwake = SpinaDefaults.mirrorKeepPhoneScreenAwake
        clipboardSyncMode = "textAndImages"
        notificationsEnabled = false
        notificationRepliesEnabled = false
        notificationAllowedAppsText = ""
        trackpadGesturesEnabled = true
        keepRunningInTray = true
        AppDelegateState.shared.keepRunningInTray = true
        automaticUpdateChecks = false
        dynamicDockIconEnabled = false
        isLoadingDeviceProfile = false
        notificationClient?.syncPollingState()
        loadEffectiveSettingsForSelectedDevice()
        for (sid, win) in mirrorWindows where !win.isCastMode {
            win.directHidKeyMode = directHidKeyMode
            applyClipboardPrivacy(to: sid)
        }
        statusMessage = "All settings reset to defaults."
    }

    // MARK: - Wireless ADB (QR Pairing, Manual Pair, USB -> Wi-Fi, Saved Endpoints)

    public var onlineUsbDevices: [AndroidDeviceRow] {
        devices.filter { $0.online && $0.transportLabel == "USB" && !$0.isEmulator }
    }

    public func saveWirelessEndpoint(alias: String, hostPort: String, hardwareSerial: String? = nil) {
        guard let client = coreClient,
              let normalized = WirelessAdbHelper.validateHostPort(hostPort, client: client) else { return }
        let label = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayAlias = label.isEmpty ? normalized : label
        var resolvedSerial = hardwareSerial
        if let idx = wirelessEndpoints.firstIndex(where: { $0.hostPort == normalized }) {
            wirelessEndpoints[idx].alias = displayAlias
            if let hardwareSerial, !hardwareSerial.isEmpty {
                wirelessEndpoints[idx].hardwareSerial = hardwareSerial
            }
            resolvedSerial = wirelessEndpoints[idx].hardwareSerial
        } else {
            wirelessEndpoints.append(
                SavedWirelessEndpoint(alias: displayAlias, hostPort: normalized, hardwareSerial: hardwareSerial)
            )
        }
        let entry = AmirrorSavedWifiEndpoint(alias: displayAlias, endpoint: normalized, hardwareSerial: resolvedSerial)
        persistGlobalPrefsPatch { global in
            if let idx = global.savedWifiEndpoints.firstIndex(where: { $0.endpoint == normalized }) {
                global.savedWifiEndpoints[idx] = entry
            } else {
                global.savedWifiEndpoints.append(entry)
            }
            global.lastWifiAdbEndpoint = lastWifiAdbEndpoint ?? global.lastWifiAdbEndpoint
        }
    }

    public func deleteWirelessEndpoint(id: UUID) {
        let removedEndpoint = wirelessEndpoints.first { $0.id == id }?.hostPort
        wirelessEndpoints.removeAll { $0.id == id }
        if let removedEndpoint {
            persistGlobalPrefsPatch { $0.savedWifiEndpoints.removeAll { $0.endpoint == removedEndpoint } }
        }
    }

    public func pairWirelessAdb(hostPort: String, code: String) async -> Result<String, AmirrorMessageError> {
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            return .failure(AmirrorMessageError("ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."))
        }
        guard let validHostPort = WirelessAdbHelper.validateHostPort(hostPort, client: client) else {
            return .failure(AmirrorMessageError("Enter a valid host:port (for example, 192.0.2.42:37123)."))
        }
        guard let validCode = WirelessAdbHelper.validatePairingCode(code, client: client) else {
            return .failure(AmirrorMessageError("Enter a valid 6-digit pairing code."))
        }
        return await Task.detached {
            do {
                let res = try client.wifiPair(
                    adbPath: adbPath,
                    endpoint: validHostPort,
                    code: validCode,
                    timeoutMs: 15_000,
                    rejectLoopback: true
                )
                if res.ok {
                    return .success("Paired with \(res.endpoint)")
                }
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(res.message)))
            } catch {
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(error.localizedDescription)))
            }
        }.value
    }

    /// QR pairing passes a 16-hex-character password strictly via stdin through Rust `adb_wifi_pair`.
    public func runAdbPair(hostPort: String, passwordOrCode: String) async -> Result<String, AmirrorMessageError> {
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            return .failure(AmirrorMessageError("ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."))
        }
        guard let validHostPort = WirelessAdbHelper.validateHostPort(hostPort, client: client) else {
            return .failure(AmirrorMessageError("Enter a valid host:port (for example, 192.0.2.42:37123)."))
        }
        return await Task.detached {
            do {
                let res = try client.wifiPair(
                    adbPath: adbPath,
                    endpoint: validHostPort,
                    code: passwordOrCode,
                    timeoutMs: 12_000,
                    allowQrPassword: true,
                    rejectLoopback: true
                )
                if res.ok {
                    return .success("Paired with \(res.endpoint)")
                }
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(res.message)))
            } catch {
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(error.localizedDescription)))
            }
        }.value
    }

    public func connectWirelessAdb(hostPort: String, saveAlias: String? = nil) async -> Result<String, AmirrorMessageError> {
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            return .failure(AmirrorMessageError("ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."))
        }
        guard let validHostPort = WirelessAdbHelper.validateHostPort(hostPort, client: client) else {
            return .failure(AmirrorMessageError("Enter a valid host:port (for example, 192.0.2.42:5555)."))
        }
        let outcome: Result<String, AmirrorMessageError> = await Task.detached {
            do {
                let res = try client.wifiConnect(
                    adbPath: adbPath,
                    endpoint: validHostPort,
                    defaultPort: 5555,
                    timeoutMs: 10_000,
                    rejectLoopback: true
                )
                if res.ok, res.status == .connected {
                    return .success(res.endpoint)
                }
                let message = res.status == .unauthorized
                    ? res.message
                    : WirelessAdbHelper.friendlyErrorMessage(res.message)
                return .failure(AmirrorMessageError(message))
            } catch {
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(error.localizedDescription)))
            }
        }.value
        if case let .success(connectedEndpoint) = outcome {
            if let alias = saveAlias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lastWifiAdbEndpoint = connectedEndpoint
                saveWirelessEndpoint(alias: alias, hostPort: connectedEndpoint)
            } else {
                lastWifiAdbEndpoint = connectedEndpoint
                persistGlobalPrefsPatch { $0.lastWifiAdbEndpoint = connectedEndpoint }
            }
            refreshDevices()
            statusMessage = "Connected to \(connectedEndpoint)"
        }
        return outcome
    }

    public func enableWirelessAdb(usbSerial: String, alias: String? = nil) async -> Result<String, AmirrorMessageError> {
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            return .failure(AmirrorMessageError("ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."))
        }
        let delaysMs = MirrorMetrics.usbTcpipRetryDelaysNanoseconds.map { $0 / 1_000_000 }
        let res: AmirrorCoreClient.DeviceEnableWifiResult
        do {
            res = try await Task.detached {
                try client.deviceEnableWifi(
                    adbPath: adbPath,
                    usbSerial: usbSerial,
                    port: 5037,
                    tcpPort: UInt16(MirrorMetrics.usbTcpipPort),
                    retryDelaysMs: delaysMs
                )
            }.value
        } catch {
            return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(error.localizedDescription)))
        }
        guard res.ok, let endpoint = res.endpoint else {
            let msg = res.status == "unauthorized"
                ? res.message
                : WirelessAdbHelper.friendlyErrorMessage(res.message)
            return .failure(AmirrorMessageError(msg))
        }
        if let alias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lastWifiAdbEndpoint = endpoint
            saveWirelessEndpoint(alias: alias, hostPort: endpoint, hardwareSerial: res.hardwareSerial)
        } else {
            lastWifiAdbEndpoint = endpoint
            persistGlobalPrefsPatch { $0.lastWifiAdbEndpoint = endpoint }
        }
        refreshDevices()
        statusMessage = "Connected to \(endpoint)"
        return .success(endpoint)
    }

    // MARK: - Device Battery HUD

    public func batteryInfo(for device: AndroidDeviceRow) -> DeviceBatteryInfo? {
        deviceBatteryInfo[device.serial]
    }

    func seedPreviewWaveBDataIfNeeded(for preview: [AndroidDeviceRow]) {
        guard Self.isPreviewDevicesEnabled else { return }
        if wirelessEndpoints.isEmpty {
            wirelessEndpoints = [
                SavedWirelessEndpoint(
                    alias: "Pixel 10a (Home Wi-Fi)",
                    hostPort: "192.0.2.42:5555",
                    hardwareSerial: "PREVIEW-PIXEL10A"
                ),
            ]
        }
        var sample: [String: DeviceBatteryInfo] = [:]
        if let first = preview.first {
            sample[first.serial] = DeviceBatteryInfo(
                level: 84,
                scale: 100,
                acPowered: false,
                usbPowered: false,
                wirelessPowered: true,
                statusCode: 2
            )
        }
        if preview.count > 1, preview[1].online {
            sample[preview[1].serial] = DeviceBatteryInfo(
                level: 62,
                scale: 100,
                acPowered: false,
                usbPowered: true,
                wirelessPowered: false,
                statusCode: 2
            )
        }
        deviceBatteryInfo = sample
    }

    // MARK: - One-Click URL Handoff (`⇧⌘U`)

    public func promptOpenUrlOnPhone() {
        let targetSerial = isHubKey
            ? (selectedDevice?.online == true ? selectedDevice?.serial : nil)
            : (focusedMirrorWindow?.deviceSerial ?? (selectedDevice?.online == true ? selectedDevice?.serial : nil))
        guard let serial = targetSerial else {
            statusMessage = "Connect an online Android device before opening a URL"
            return
        }
        let alert = NSAlert()
        alert.messageText = "Open URL on Phone"
        alert.informativeText = "Only http:// and https:// URLs are allowed."
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(
            frame: NSRect(
                x: 0,
                y: 0,
                width: AppleDesignTokens.menuBarPanelWidth,
                height: AppleDesignTokens.controlHeight
            )
        )
        field.placeholderString = "https://example.com"
        field.stringValue = UrlHandoffHelper.clipboardPrefillURL(
            from: NSPasteboard.general.string(forType: .string)
        )
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        openUrlOnPhone(rawURL: field.stringValue, serial: serial)
    }

    public func openUrlOnPhone(_ url: URL, serial: String) {
        openUrlOnPhone(rawURL: url.absoluteString, serial: serial)
    }

    public func openUrlOnPhone(rawURL: String, serial: String) {
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot open URL: adb executable unavailable."
            return
        }
        let hostHint = URLComponents(string: rawURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host ?? "URL"
        statusMessage = "Opening \(hostHint) on phone…"
        Task.detached { [weak self] in
            do {
                let res = try client.openUrlOnPhone(
                    adbPath: adbPath,
                    serial: serial,
                    url: rawURL,
                    timeoutMs: 8_000
                )
                await MainActor.run {
                    if res.ok {
                        let host = URLComponents(string: res.url)?.host ?? res.url
                        self?.statusMessage = "Opened \(host) on phone"
                    } else {
                        self?.statusMessage = "Open URL failed: \(res.message)"
                    }
                }
            } catch {
                await MainActor.run {
                    self?.statusMessage = "Open URL failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

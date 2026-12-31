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
        return DeviceProfileStore.profileKey(
            hardwareSerial: resolvedHardwareSerials[device.serial],
            transportSerial: device.serial
        )
    }

    public var selectedDeviceProfileLabel: String {
        guard let device = selectedDevice else {
            return "Defaults (no device selected)"
        }
        return "Applying to: \(device.displayName)"
    }

    public var selectedDeviceHasProfileOverrides: Bool {
        guard let key = activeDeviceProfileKey else { return false }
        return deviceProfileStore.hasOverrides(forKey: key)
    }

    public func effectiveProfileValues(hardwareSerial: String?, serial: String) -> EffectiveDeviceSettings {
        let key = DeviceProfileStore.profileKey(hardwareSerial: hardwareSerial, transportSerial: serial)
        let profile = deviceProfileStore.profile(forKey: key)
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
        return EffectiveDeviceSettings(
            videoQuality: profile?.videoQuality ?? globalQuality,
            videoCodec: Self.normalizeVideoCodec(profile?.videoCodec ?? globalCodec),
            targetFps: profile?.targetFps ?? globalFps,
            audioEnabled: profile?.audioEnabled ?? globalAudio,
            audioSource: AudioSourcePreset.normalize(profile?.audioSource ?? globalAudioSource).rawValue,
            autoTurnScreenOff: profile?.autoTurnScreenOff ?? globalAutoOff,
            powerOffOnClose: profile?.powerOffOnClose ?? globalPowerOff,
            directHidKeyMode: profile?.directHidKeyMode ?? globalDirectHid,
            clipboardAutoSyncEnabled: profile?.clipboardAutoSyncEnabled ?? true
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
            let winKey = DeviceProfileStore.profileKey(
                hardwareSerial: hardwareSerials[win.serial],
                transportSerial: win.serial
            )
            return winKey == targetKey ? win.sessionId : nil
        }
    }

    // MARK: - ProfileStore Bridge & One-Time UserDefaults Migration

    private func makeCoreDeviceProfile(from legacy: DeviceProfile) -> AmirrorCoreClient.CoreDeviceProfile {
        let globalQuality = defaults.string(forKey: Keys.videoQuality) ?? SpinaDefaults.mirrorVideoQuality
        let globalFps = defaults.object(forKey: Keys.targetFps) != nil
            ? defaults.integer(forKey: Keys.targetFps)
            : SpinaDefaults.mirrorFps
        let globalAudio = defaults.object(forKey: Keys.audioEnabled) != nil
            ? defaults.bool(forKey: Keys.audioEnabled)
            : SpinaDefaults.mirrorAudioEnabled
        let globalAutoReconnect = defaults.object(forKey: Keys.autoReconnect) != nil
            ? defaults.bool(forKey: Keys.autoReconnect)
            : SpinaDefaults.mirrorAutoReconnect
        let globalKeepAwake = defaults.object(forKey: Keys.keepScreenAwake) != nil
            ? defaults.bool(forKey: Keys.keepScreenAwake)
            : SpinaDefaults.mirrorKeepPhoneScreenAwake
        let globalClipboardMode = Self.resolveInitialClipboardSyncMode(defaults: defaults)
        let clipMode = legacy.clipboardAutoSyncEnabled == false ? "off" : globalClipboardMode
        return AmirrorCoreClient.CoreDeviceProfile(
            mirrorVideoQuality: legacy.videoQuality ?? globalQuality,
            mirrorFps: legacy.targetFps ?? globalFps,
            mirrorAudioEnabled: legacy.audioEnabled ?? globalAudio,
            mirrorDisplayId: SpinaDefaults.mirrorDisplayId,
            mirrorAutoReconnect: globalAutoReconnect,
            mirrorClipboardSyncMode: clipMode,
            mirrorKeepPhoneScreenAwake: globalKeepAwake,
            mirrorVideoCodec: legacy.videoCodec.map(Self.normalizeVideoCodec),
            mirrorAudioSource: legacy.audioSource.map { AudioSourcePreset.normalize($0).rawValue },
            mirrorAudioDup: legacy.audioSource.map { AudioSourcePreset.normalize($0).audioDup },
            mirrorDirectHidMode: legacy.directHidKeyMode,
            mirrorAutoScreenOff: legacy.autoTurnScreenOff,
            mirrorPowerOffOnClose: legacy.powerOffOnClose
        )
    }

    func updateDeviceProfile(
        forKey key: String,
        mutate: (inout DeviceProfile) -> Void,
        patchCore: (inout AmirrorCoreClient.CoreDeviceProfile) -> Void
    ) {
        deviceProfileStore.update(forKey: key, mutate)
        mirrorDeviceProfileToCore(key: key, patchCore: patchCore)
    }

    private func hydrateWirelessEndpoints(from coreEndpoints: [AmirrorCoreClient.CoreSavedWifiEndpoint]) {
        for ep in coreEndpoints where !wirelessEndpoints.contains(where: { $0.hostPort == ep.endpoint }) {
            wirelessEndpoints.append(SavedWirelessEndpoint(alias: ep.alias, hostPort: ep.endpoint))
        }
    }

    func mirrorGlobalPrefsToCore(
        keepRunningInTray updatedKeepTray: Bool? = nil,
        lastEndpoint: String? = nil,
        upsertedEndpoint: AmirrorCoreClient.CoreSavedWifiEndpoint? = nil,
        removedEndpoint: String? = nil
    ) {
        guard let client = coreClient, client.profilePath != nil else { return }
        guard let existing = try? client.getPrefs().global else { return }
        var mergedEndpoints = existing.savedWifiEndpoints
        if let removedEndpoint {
            mergedEndpoints.removeAll { $0.endpoint == removedEndpoint }
        }
        if let upsertedEndpoint {
            if let idx = mergedEndpoints.firstIndex(where: { $0.endpoint == upsertedEndpoint.endpoint }) {
                mergedEndpoints[idx] = upsertedEndpoint
            } else {
                mergedEndpoints.append(upsertedEndpoint)
            }
        }
        let nextLast = lastEndpoint ?? lastWifiAdbEndpoint ?? existing.lastWifiAdbEndpoint
        if let lastEndpoint {
            lastWifiAdbEndpoint = lastEndpoint
        } else if lastWifiAdbEndpoint == nil {
            lastWifiAdbEndpoint = existing.lastWifiAdbEndpoint
        }
        let global = AmirrorCoreClient.CoreGlobalPrefs(
            keepRunningInTray: updatedKeepTray ?? existing.keepRunningInTray,
            lastWifiAdbEndpoint: nextLast,
            savedWifiEndpoints: mergedEndpoints
        )
        _ = try? client.setPrefs(global: global)
    }

    func mirrorDeviceProfileToCore(
        key: String,
        patchCore: (inout AmirrorCoreClient.CoreDeviceProfile) -> Void
    ) {
        guard let client = coreClient, client.profilePath != nil else { return }
        guard let existingProfiles = try? client.getPrefs().profiles else { return }
        var patched = existingProfiles[key] ?? makeCoreDeviceProfile(from: DeviceProfile())
        patchCore(&patched)
        _ = try? client.setPrefs(serial: key, profile: patched)
    }

    /// One-time additive migration from `UserDefaults` into Rust `ProfileStore` (`profiles.json`).
    /// Keeps `UserDefaults` untouched as a rollback backup and marks migrated only after `prefs_set` succeeds.
    func migrateUserDefaultsToProfileStoreIfNeeded() {
        guard let client = coreClient, let path = client.profilePath else { return }
        let fileExists = FileManager.default.fileExists(atPath: path)
        let alreadyMigrated = defaults.bool(forKey: Keys.profileStoreMigratedKey)
        if alreadyMigrated && fileExists {
            if let snap = try? client.getPrefs() {
                lastWifiAdbEndpoint = snap.global.lastWifiAdbEndpoint
                hydrateWirelessEndpoints(from: snap.global.savedWifiEndpoints)
            }
            return
        }
        let existing: AmirrorCoreClient.CorePrefsSnapshot?
        if fileExists {
            guard let loaded = try? client.getPrefs() else { return }
            existing = loaded
        } else {
            existing = nil
        }

        var mergedEndpoints = existing?.global.savedWifiEndpoints ?? []
        for ep in wirelessEndpoints where !mergedEndpoints.contains(where: { $0.endpoint == ep.hostPort }) {
            mergedEndpoints.append(
                AmirrorCoreClient.CoreSavedWifiEndpoint(alias: ep.alias, endpoint: ep.hostPort)
            )
        }
        let keepTray: Bool? = existing?.global.keepRunningInTray
            ?? (defaults.object(forKey: Keys.keepRunningInTray) != nil
                ? defaults.bool(forKey: Keys.keepRunningInTray)
                : nil)
        let mergedGlobal = AmirrorCoreClient.CoreGlobalPrefs(
            keepRunningInTray: keepTray,
            lastWifiAdbEndpoint: existing?.global.lastWifiAdbEndpoint,
            savedWifiEndpoints: mergedEndpoints
        )
        do {
            let globalRes = try client.setPrefs(global: mergedGlobal)
            guard globalRes.ok else { return }
            let resolvedGlobal = globalRes.global ?? mergedGlobal
            lastWifiAdbEndpoint = resolvedGlobal.lastWifiAdbEndpoint
            hydrateWirelessEndpoints(from: resolvedGlobal.savedWifiEndpoints)

            for (key, legacy) in deviceProfileStore.allProfiles {
                if existing?.profiles[key] != nil { continue }
                let res = try client.setPrefs(serial: key, profile: makeCoreDeviceProfile(from: legacy))
                if !res.ok {
                    // Legacy entries may be keyed by transient `ip:port`; skip those without aborting migration.
                    if res.error?.contains("ro.serialno") == true {
                        continue
                    }
                    return
                }
            }
            defaults.set(true, forKey: Keys.profileStoreMigratedKey)
        } catch {
            return
        }
    }

    public func resetSelectedDeviceProfile() {
        guard let key = activeDeviceProfileKey, let serial = selectedDevice?.serial else { return }
        deviceProfileStore.removeProfile(forKey: key)
        if let client = coreClient, client.profilePath != nil, let existingProfiles = try? client.getPrefs().profiles {
            var resetProfile = makeCoreDeviceProfile(from: DeviceProfile())
            if let existing = existingProfiles[key] {
                resetProfile.mirrorWindowZoom = existing.mirrorWindowZoom
                resetProfile.mirrorWindowMuted = existing.mirrorWindowMuted
                resetProfile.mirrorWindowVolume = existing.mirrorWindowVolume
            }
            _ = try? client.setPrefs(serial: key, profile: resetProfile)
        }
        loadEffectiveSettingsForSelectedDevice()
        let windowSummaries = mirrorWindows.map {
            (sessionId: $0.key, serial: $0.value.deviceSerial, isCastMode: $0.value.isCastMode)
        }
        let matchingIds = Self.matchingMirrorSessionIds(
            forProfileKey: key,
            windows: windowSummaries,
            hardwareSerials: resolvedHardwareSerials
        )
        for sid in matchingIds {
            if let win = mirrorWindows[sid] {
                win.directHidKeyMode = directHidKeyMode
                applyClipboardPrivacy(to: sid)
            }
        }
        statusMessage = "Reset overrides for \(selectedDevice?.displayName ?? serial)"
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
        if let idx = wirelessEndpoints.firstIndex(where: { $0.hostPort == normalized }) {
            wirelessEndpoints[idx].alias = displayAlias
            if let hardwareSerial, !hardwareSerial.isEmpty {
                wirelessEndpoints[idx].hardwareSerial = hardwareSerial
            }
        } else {
            wirelessEndpoints.append(
                SavedWirelessEndpoint(alias: displayAlias, hostPort: normalized, hardwareSerial: hardwareSerial)
            )
        }
        SavedWirelessEndpointStore.save(wirelessEndpoints, to: defaults)
        mirrorGlobalPrefsToCore(
            upsertedEndpoint: AmirrorCoreClient.CoreSavedWifiEndpoint(alias: displayAlias, endpoint: normalized)
        )
    }

    public func deleteWirelessEndpoint(id: UUID) {
        let removedEndpoint = wirelessEndpoints.first { $0.id == id }?.hostPort
        wirelessEndpoints.removeAll { $0.id == id }
        SavedWirelessEndpointStore.save(wirelessEndpoints, to: defaults)
        mirrorGlobalPrefsToCore(removedEndpoint: removedEndpoint)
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
                mirrorGlobalPrefsToCore(lastEndpoint: connectedEndpoint)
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
            mirrorGlobalPrefsToCore(lastEndpoint: endpoint)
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

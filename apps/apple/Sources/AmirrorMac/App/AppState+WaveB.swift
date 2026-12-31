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

    public static func connectWithRetry(
        delaysNanoseconds: [UInt64] = MirrorMetrics.usbTcpipRetryDelaysNanoseconds,
        sleep: @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
        connect: () async -> Result<String, AmirrorMessageError>
    ) async -> Result<String, AmirrorMessageError> {
        let attempts = max(1, delaysNanoseconds.count)
        var lastError = AmirrorMessageError("Wireless ADB connection failed.")
        for idx in 0..<attempts {
            await sleep(delaysNanoseconds[idx])
            let result = await connect()
            switch result {
            case .success:
                return result
            case let .failure(err):
                lastError = err
            }
        }
        return .failure(lastError)
    }

    public func enableWirelessAdb(usbSerial: String, alias: String? = nil) async -> Result<String, AmirrorMessageError> {
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            return .failure(AmirrorMessageError("ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."))
        }
        let ipAndHw: Result<(ip: String, hwSerial: String?), AmirrorMessageError> = await Task.detached {
            do {
                let wlanRes = try client.adbExec(
                    adbPath: adbPath,
                    args: ["-s", usbSerial, "shell", "ip", "-f", "inet", "addr", "show", "wlan0"],
                    timeoutMs: 5_000,
                    maxBytes: 32 * 1024
                )
                let wlanOut = String(decoding: wlanRes.stdout, as: UTF8.self)
                var ip = WirelessAdbHelper.parseWlanIPv4(ipAddrOutput: wlanOut)
                if ip == nil {
                    let routeRes = try client.adbExec(
                        adbPath: adbPath,
                        args: ["-s", usbSerial, "shell", "ip", "route"],
                        timeoutMs: 5_000,
                        maxBytes: 32 * 1024
                    )
                    ip = WirelessAdbHelper.parseWlanIPv4(
                        ipAddrOutput: wlanOut,
                        ipRouteOutput: String(decoding: routeRes.stdout, as: UTF8.self)
                    )
                }
                guard let resolvedIP = ip else {
                    return .failure(AmirrorMessageError("Could not find a Wi-Fi IPv4 address on wlan0. Connect the phone to Wi-Fi and try again."))
                }
                let hw = Self.resolveHardwareSerial(client: client, adbPath: adbPath, serial: usbSerial)
                let tcpRes = try client.wifiTcpip(
                    adbPath: adbPath,
                    serial: usbSerial,
                    port: UInt16(MirrorMetrics.usbTcpipPort),
                    timeoutMs: 8_000
                )
                guard tcpRes.ok else {
                    return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(tcpRes.message)))
                }
                return .success((resolvedIP, hw))
            } catch {
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(error.localizedDescription)))
            }
        }.value

        switch ipAndHw {
        case let .failure(err):
            return .failure(err)
        case let .success((ip, hw)):
            let hostPort = "\(ip):\(MirrorMetrics.usbTcpipPort)"
            let connectRes = await Self.connectWithRetry {
                await connectWirelessAdb(hostPort: hostPort)
            }
            if case .success = connectRes, let alias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveWirelessEndpoint(alias: alias, hostPort: hostPort, hardwareSerial: hw)
            }
            return connectRes
        }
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

    public func startBatteryPolling() {
        guard !Self.isPreviewDevicesEnabled, batteryPollTask == nil else { return }
        batteryPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.pollBatteryLevelsOnce()
                try? await Task.sleep(for: .seconds(MirrorMetrics.batteryPollIntervalSeconds))
            }
        }
    }

    public func stopBatteryPolling() {
        batteryPollTask?.cancel()
        batteryPollTask = nil
    }

    public func pollBatteryLevelsOnce() {
        guard !Self.isPreviewDevicesEnabled,
              let client = coreClient,
              let adbPath = Self.locateAdbPath() else { return }
        let onlineSerials = devices.filter(\.online).map(\.serial)
        guard !onlineSerials.isEmpty else {
            if !deviceBatteryInfo.isEmpty { deviceBatteryInfo = [:] }
            return
        }
        Task.detached { [weak self] in
            var next: [String: DeviceBatteryInfo] = [:]
            for serial in onlineSerials {
                guard let res = try? client.adbExec(
                    adbPath: adbPath,
                    args: ["-s", serial, "shell", "dumpsys", "battery"],
                    timeoutMs: 3_000,
                    maxBytes: 32 * 1024
                ), res.ok, res.status == 0, !res.stdoutTruncated else {
                    continue
                }
                let text = String(decoding: res.stdout, as: UTF8.self)
                if let parsed = DeviceBatteryInfo.parse(dumpsysOutput: text, client: client) {
                    next[serial] = parsed
                }
            }
            await MainActor.run {
                guard let self else { return }
                if self.deviceBatteryInfo != next {
                    self.deviceBatteryInfo = next
                }
            }
        }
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

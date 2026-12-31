import AmirrorCoreFFI
import AppKit
import Foundation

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

    public func resetSelectedDeviceProfile() {
        guard let key = activeDeviceProfileKey, let serial = selectedDevice?.serial else { return }
        deviceProfileStore.removeProfile(forKey: key)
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
        guard let normalized = WirelessAdbHelper.validateHostPort(hostPort) else { return }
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
    }

    public func deleteWirelessEndpoint(id: UUID) {
        wirelessEndpoints.removeAll { $0.id == id }
        SavedWirelessEndpointStore.save(wirelessEndpoints, to: defaults)
    }

    public func pairWirelessAdb(hostPort: String, code: String) async -> Result<String, AmirrorMessageError> {
        guard let validHostPort = WirelessAdbHelper.validateHostPort(hostPort) else {
            return .failure(AmirrorMessageError("Enter a valid host:port (for example, 192.0.2.42:37123)."))
        }
        guard let validCode = WirelessAdbHelper.validatePairingCode(code) else {
            return .failure(AmirrorMessageError("Enter a valid 6-digit pairing code."))
        }
        return await runAdbPair(hostPort: validHostPort, passwordOrCode: validCode)
    }

    public func runAdbPair(hostPort: String, passwordOrCode: String) async -> Result<String, AmirrorMessageError> {
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            return .failure(AmirrorMessageError("ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."))
        }
        return await Task.detached {
            do {
                let res = try client.adbExec(
                    adbPath: adbPath,
                    args: ["pair", hostPort, passwordOrCode],
                    timeoutMs: 12_000,
                    maxBytes: 64 * 1024
                )
                let combined = (String(decoding: res.stdout, as: UTF8.self) + "\n" + String(decoding: res.stderr, as: UTF8.self))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if res.ok, res.status == 0, combined.localizedCaseInsensitiveContains("successfully paired") {
                    return .success("Paired with \(hostPort)")
                }
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(res.error ?? combined)))
            } catch {
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(error.localizedDescription)))
            }
        }.value
    }

    public func connectWirelessAdb(hostPort: String, saveAlias: String? = nil) async -> Result<String, AmirrorMessageError> {
        guard let validHostPort = WirelessAdbHelper.validateHostPort(hostPort) else {
            return .failure(AmirrorMessageError("Enter a valid host:port (for example, 192.0.2.42:5555)."))
        }
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            return .failure(AmirrorMessageError("ADB executable could not be found. Check aMirror's bundled tools or reinstall the app."))
        }
        let outcome: Result<String, AmirrorMessageError> = await Task.detached {
            do {
                let res = try client.adbExec(
                    adbPath: adbPath,
                    args: ["connect", validHostPort],
                    timeoutMs: 10_000,
                    maxBytes: 64 * 1024
                )
                let combined = (String(decoding: res.stdout, as: UTF8.self) + "\n" + String(decoding: res.stderr, as: UTF8.self))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = combined.lowercased()
                if res.ok, res.status == 0,
                   (lower.contains("connected to ") || lower.contains("already connected to ")) && !lower.contains("failed") && !lower.contains("cannot") {
                    return .success(validHostPort)
                }
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(res.error ?? combined)))
            } catch {
                return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(error.localizedDescription)))
            }
        }.value
        if case .success = outcome {
            if let alias = saveAlias, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                saveWirelessEndpoint(alias: alias, hostPort: validHostPort)
            }
            refreshDevices()
            statusMessage = "Connected to \(validHostPort)"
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
                let tcpRes = try client.adbExec(
                    adbPath: adbPath,
                    args: ["-s", usbSerial, "tcpip", String(MirrorMetrics.usbTcpipPort)],
                    timeoutMs: 8_000,
                    maxBytes: 16 * 1024
                )
                guard tcpRes.ok, tcpRes.status == 0 else {
                    let err = String(decoding: tcpRes.stderr, as: UTF8.self)
                    return .failure(AmirrorMessageError(WirelessAdbHelper.friendlyErrorMessage(tcpRes.error ?? err)))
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
                if let parsed = DeviceBatteryInfo.parse(dumpsysOutput: text) {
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
        let raw = field.stringValue
        guard let url = UrlHandoffHelper.validate(raw) else {
            statusMessage = "Invalid URL: only http:// and https:// links with a host are allowed."
            return
        }
        openUrlOnPhone(url, serial: serial)
    }

    public func openUrlOnPhone(_ url: URL, serial: String) {
        guard let validated = UrlHandoffHelper.validate(url.absoluteString) else {
            statusMessage = "Invalid URL: only http:// and https:// links with a host are allowed."
            return
        }
        guard let client = coreClient, let adbPath = Self.locateAdbPath() else {
            statusMessage = "Cannot open URL: adb executable unavailable."
            return
        }
        let args = UrlHandoffHelper.buildAdbArgs(serial: serial, url: validated)
        statusMessage = "Opening \(validated.host ?? "URL") on phone…"
        Task.detached { [weak self] in
            do {
                let res = try client.adbExec(
                    adbPath: adbPath,
                    args: args,
                    timeoutMs: 8_000,
                    maxBytes: 32 * 1024
                )
                let stderr = String(decoding: res.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run {
                    if res.ok, res.status == 0 {
                        self?.statusMessage = "Opened \(validated.host ?? validated.absoluteString) on phone"
                    } else {
                        self?.statusMessage = "Open URL failed: \(res.error ?? (stderr.isEmpty ? "exit \(res.status ?? -1)" : stderr))"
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

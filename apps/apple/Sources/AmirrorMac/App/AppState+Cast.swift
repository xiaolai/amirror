import AmirrorCoreFFI
import AppKit
import CAmirrorCore
import CryptoKit
import Darwin
import Foundation

extension AppState {
    public static let trustedCastStorageKey = "amirror.trustedHelperDevices.v1"

    /// Discovers non-loopback private LAN IPv4 addresses via `getifaddrs` (never returns `127.0.0.1`).
    /// Prefers `en*` RFC1918 addresses, then other private RFC1918, then link-local/CGNAT.
    public nonisolated static func detectPrivateLANIPv4() -> String? {
        var listPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&listPtr) == 0, let head = listPtr else { return nil }
        defer { freeifaddrs(head) }

        var candidates: [(iface: String, ip: String, priority: Int)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let ptr = cursor {
            let info = ptr.pointee
            cursor = info.ifa_next
            let flags = Int32(info.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  (flags & IFF_RUNNING) != 0,
                  let addrPtr = info.ifa_addr,
                  addrPtr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            var sin = sockaddr_in()
            memcpy(&sin, addrPtr, MemoryLayout<sockaddr_in>.size)
            let bytes = withUnsafeBytes(of: sin.sin_addr.s_addr) { Array($0) }
            guard bytes.count == 4 else { continue }
            let (a, b) = (bytes[0], bytes[1])
            let isRFC1918 = (a == 10) || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b))
            let isLinkOrCGNAT = (a == 169 && b == 254) || (a == 100 && (64...127).contains(b))
            guard isRFC1918 || isLinkOrCGNAT else { continue }
            let iface = String(cString: info.ifa_name)
            let isEn = iface.hasPrefix("en")
            let prio = isEn && isRFC1918 ? 0 : (isRFC1918 ? 1 : (isEn ? 2 : 3))
            let ipStr = "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
            if !candidates.contains(where: { $0.ip == ipStr }) {
                candidates.append((iface: iface, ip: ipStr, priority: prio))
            }
        }
        return candidates.sorted {
            $0.priority == $1.priority
                ? $0.ip.localizedStandardCompare($1.ip) == .orderedAscending
                : $0.priority < $1.priority
        }.first?.ip
    }

    public func loadPersistedTrustedCastDevices() {
        guard let data = defaults.data(forKey: Self.trustedCastStorageKey),
              let decoded = try? JSONDecoder().decode([TrustedCastEntry].self, from: data) else {
            return
        }
        trustedCastDevices = decoded
    }

    func seedTrustedCastDevicesIntoKernel() {
        guard let client = coreClient, !trustedCastDevices.isEmpty else { return }
        let pairs: [[String]] = trustedCastDevices.compactMap { entry in
            guard let target = entry.boundAdbDeviceId, !target.isEmpty else { return nil }
            return [entry.deviceId, target]
        }
        guard !pairs.isEmpty else { return }
        _ = try? client.dispatchJSON([
            "op": "cast_trust_seed",
            "bindings": pairs,
        ])
    }

    public func trustHelperDevice(deviceId: String, name: String, boundAdbDeviceId: String? = nil) -> Bool {
        if let client = coreClient {
            var payload: [String: Any] = [
                "op": "cast_trust_validate",
                "device_id": deviceId,
            ]
            if let boundAdbDeviceId, !boundAdbDeviceId.isEmpty {
                payload["expected_target"] = boundAdbDeviceId
            }
            if let data = try? client.dispatchJSON(payload),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               obj["ok"] as? Bool != true {
                castPairingStatus = "Rejected Helper trust binding: \(obj["outcome"] as? String ?? "mismatch")"
                return false
            }
        }
        if let idx = trustedCastDevices.firstIndex(where: { $0.deviceId == deviceId }) {
            trustedCastDevices[idx].name = name
            if let b = boundAdbDeviceId { trustedCastDevices[idx].boundAdbDeviceId = b }
        } else {
            trustedCastDevices.append(TrustedCastEntry(deviceId: deviceId, name: name, boundAdbDeviceId: boundAdbDeviceId))
        }
        if let encoded = try? JSONEncoder().encode(trustedCastDevices) {
            defaults.set(encoded, forKey: Self.trustedCastStorageKey)
        }
        return true
    }

    public func forgetHelperDevice(deviceId: String) {
        trustedCastDevices.removeAll { $0.deviceId == deviceId }
        if let encoded = try? JSONEncoder().encode(trustedCastDevices) {
            defaults.set(encoded, forKey: Self.trustedCastStorageKey)
        }
        _ = try? coreClient?.dispatchJSON([
            "op": "cast_trust_forget",
            "device_id": deviceId,
        ])
    }

    public func startCastListener() {
        stopCastListener()
        guard let client = coreClient else {
            castPairingStatus = "Core library unavailable"
            return
        }
        guard let lanIP = Self.detectPrivateLANIPv4() else {
            castPairingStatus = "No private LAN IPv4 address found (refusing 127.0.0.1)"
            return
        }
        castAdvertiseIP = lanIP
        if let dev = selectedDevice, dev.online {
            castPendingBindSerial = resolvedHardwareSerials[dev.serial] ?? dev.serial
        } else {
            castPendingBindSerial = nil
        }
        guard let data = try? client.dispatchJSON([
            "op": "cast_start_listener",
            "advertise_ip": lanIP,
            "port": 0,
            "ttl_secs": 120,
        ]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["ok"] as? Bool == true,
              let sess = obj["session"] as? [String: Any],
              let sidNum = sess["session_id"] as? NSNumber else {
            castPairingStatus = "Failed to start TLS Helper listener"
            return
        }
        let sid = sidNum.uint64Value
        castListenerSessionId = sid
        castPairingURL = sess["pairing_url"] as? String ?? ""
        castFingerprintHex = sess["pin_hex"] as? String ?? ""
        castListenerPort = UInt16((sess["port"] as? NSNumber)?.intValue ?? 0)
        castPairingStatus = "Listening on \(lanIP):\(castListenerPort) (TLS P-256 pinned)"
        startCastPolling(sessionId: sid)
    }

    public func stopCastListener() {
        castPollTask?.cancel()
        castPollTask = nil
        if let sid = castListenerSessionId, let client = coreClient {
            _ = try? client.dispatchJSON([
                "op": "cast_stop_listener",
                "session_id": sid,
            ])
        }
        castListenerSessionId = nil
        castConnectedDeviceId = nil
        castBoundSerial = nil
        castPendingBindSerial = nil
        castHandoffTargetSerial = nil
        castPairingURL = ""
        castFingerprintHex = ""
        castAdvertiseIP = ""
        castListenerPort = 0
        castVideoMode = "Idle"
        castPairingStatus = "Not listening"
    }

    public func matchesActiveCastDevice(serial: String, hardwareId: String? = nil) -> Bool {
        guard castListenerSessionId != nil, castMirrorWindow != nil else { return false }
        return Self.castDeviceMatches(
            adbSerial: serial,
            hardwareId: hardwareId,
            castDeviceId: castConnectedDeviceId,
            boundAdbSerial: castBoundSerial
        )
    }

    public nonisolated static func castDeviceMatches(
        adbSerial: String,
        hardwareId: String?,
        castDeviceId: String?,
        boundAdbSerial: String?
    ) -> Bool {
        guard !adbSerial.isEmpty else { return false }
        if let bound = boundAdbSerial, !bound.isEmpty {
            if adbSerial == bound || hardwareId == bound { return true }
        }
        if let devId = castDeviceId, !devId.isEmpty {
            if adbSerial == devId || hardwareId == devId { return true }
        }
        return false
    }

    public func sendCastClipboardText(_ text: String) {
        guard let sid = castListenerSessionId, let client = coreClient else {
            statusMessage = "Helper cast listener is not connected"
            return
        }
        Task.detached { [weak self] in
            let data = try? client.dispatchJSON([
                "op": "cast_send_clipboard_text",
                "session_id": sid,
                "text": text,
            ])
            let ok = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["ok"] as? Bool ?? false
            await MainActor.run {
                self?.statusMessage = ok ? "Sent text to Helper" : "Helper rejected text clipboard"
            }
        }
    }

    private func startCastPolling(sessionId: UInt64) {
        castPollTask?.cancel()
        castPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let client = self.coreClient, self.castListenerSessionId == sessionId else { return }
                let data = await Task.detached {
                    try? client.dispatchJSON([
                        "op": "cast_listener_status",
                        "session_id": sessionId,
                        "drain_events": true,
                    ])
                }.value
                if let data,
                   let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   obj["ok"] as? Bool == true,
                   let sess = obj["session"] as? [String: Any] {
                    self.processCastSnapshot(sessionId: sessionId, snapshot: sess)
                    if sess["stopped"] as? Bool == true {
                        self.castPollTask = nil
                        return
                    }
                }
                let isLive = self.castConnectedDeviceId != nil
                try? await Task.sleep(for: .milliseconds(isLive ? 33 : 120))
            }
        }
    }

    func processCastSnapshot(sessionId: UInt64, snapshot: [String: Any]) {
        if let mode = snapshot["video_mode"] as? String {
            castVideoMode = mode
        }
        let events = (snapshot["events"] as? [[String: Any]]) ?? []
        for ev in events {
            guard let kind = ev["kind"] as? String else { continue }
            switch kind {
            case "connected":
                castPairingStatus = "Helper connected — awaiting status"
                let key = "cast-\(sessionId)"
                castHandoffKey = key
                stepCastHandoff(event: "helper_connected", adbReady: false, helperLive: true)
                openCastMirrorWindowIfNeeded(castSessionId: sessionId)
            case "status":
                guard let st = ev["status"] as? [String: Any] else { continue }
                let devId = st["deviceId"] as? String ?? ""
                let devName = st["deviceName"] as? String ?? "Android Helper"
                let controls = st["controlsActive"] as? Bool ?? false
                let locked = st["screenLocked"] as? Bool ?? false
                let reason = st["blockedReason"] as? String ?? ""
                if !devId.isEmpty {
                    let existingTarget = trustedCastDevices.first(where: { $0.deviceId == devId })?.boundAdbDeviceId
                    let bindTarget = existingTarget ?? castPendingBindSerial
                    guard trustHelperDevice(deviceId: devId, name: devName, boundAdbDeviceId: bindTarget) else {
                        castMirrorWindow?.exitCastMode()
                        castMirrorWindow?.close()
                        castMirrorWindow = nil
                        stopCastListener()
                        return
                    }
                    castConnectedDeviceId = devId
                    castBoundSerial = bindTarget
                    castPendingBindSerial = nil
                }
                castMirrorWindow?.updateCastStatus(controlsActive: controls, screenLocked: locked, blockedReason: reason)
                castMirrorWindow?.window?.title = devName
                castPairingStatus = controls ? "Connected (JPEG-25fps control active)" : "Connected (view-only)"
            case "video_frame":
                guard let b64 = ev["payload"] as? String,
                      let payload = Data(base64Encoded: b64) else { continue }
                let win = openCastMirrorWindowIfNeeded(castSessionId: sessionId)
                let width = (ev["width"] as? NSNumber)?.intValue ?? 0
                let height = (ev["height"] as? NSNumber)?.intValue ?? 0
                var flags: UInt8 = 0
                if ev["is_config"] as? Bool == true { flags |= UInt8(AMIRROR_VIDEO_FLAG_CONFIG.rawValue) }
                if ev["is_keyframe"] as? Bool == true { flags |= UInt8(AMIRROR_VIDEO_FLAG_KEYFRAME.rawValue) }
                let meta = VideoPacketMeta(
                    sessionId: sessionId,
                    ptsUs: UInt64(Date().timeIntervalSince1970 * 1_000_000),
                    frameSeq: (snapshot["frame_count"] as? NSNumber)?.uint64Value ?? 0,
                    width: width,
                    height: height,
                    cropLeft: 0, cropTop: 0, cropRight: 0, cropBottom: 0,
                    codec: UInt8(AMIRROR_CODEC_H264.rawValue),
                    flags: flags,
                    colorSpace: VideoColorSpaceTag(matrix: .bt709, fullRange: false)
                )
                win?.submitEncodedPacket(meta: meta, data: payload)
            case "jpeg_frame":
                guard let b64 = ev["payload"] as? String,
                      let payload = Data(base64Encoded: b64) else { continue }
                let win = openCastMirrorWindowIfNeeded(castSessionId: sessionId)
                win?.presentCastJpeg(payload)
            case "clipboard":
                deliverCastClipboardEvent(ev)
            case "stopped":
                let reason = ev["reason"] as? String ?? "stopped"
                castPairingStatus = "Helper disconnected (\(reason))"
                stepCastHandoff(event: "helper_lost", adbReady: !mirrorWindows.isEmpty, helperLive: false)
                castConnectedDeviceId = nil
                castMirrorWindow?.exitCastMode()
            default:
                break
            }
        }
    }

    @discardableResult
    private func openCastMirrorWindowIfNeeded(castSessionId: UInt64) -> MirrorWindowController? {
        if let existing = castMirrorWindow {
            return existing
        }
        guard let client = coreClient else { return nil }
        let controller = MirrorWindowController(
            title: "Android Helper Cast",
            deviceSerial: castConnectedDeviceId ?? "helper-\(castSessionId)",
            displayId: 0,
            client: client
        )
        guard !controller.allocationFailed, controller.mirrorSessionId != 0 else {
            castPairingStatus = "Cannot open Cast window: all session slots busy"
            return nil
        }
        controller.enterCastMode(title: "Android Helper Cast")
        controller.onStatusMessage = { [weak self] msg in
            self?.statusMessage = msg
        }
        controller.onCastClipboardText = { [weak self] text in
            self?.sendCastClipboardText(text)
        }
        controller.onCastGesture = { [weak self] action, x0, y0, x1, y1 in
            self?.sendCastGesture(castSessionId: castSessionId, action: action, x0: x0, y0: y0, x1: x1, y1: y1)
        }
        controller.onBecomeKey = { [weak self] sid in
            guard let self else { return }
            if let res = try? self.coreClient?.sessionFocus(action: "focus", sessionId: sid) {
                self.focusedSessionId = res.focusedSessionId
                self.activeMirrorSerial = res.activeSerial
            }
            self.syncMenuBar()
        }
        controller.onClose = { [weak self] sid in
            guard let self else { return }
            self.mirrorWindows.removeValue(forKey: sid)
            if let res = try? self.coreClient?.sessionFocus(action: "close", sessionId: sid) {
                self.focusedSessionId = res.focusedSessionId
                self.activeMirrorSerial = res.activeSerial
            }
            if self.castMirrorWindow?.mirrorSessionId == sid {
                self.castMirrorWindow = nil
                self.stopCastListener()
            }
            self.syncMenuBar()
            self.notificationClient?.syncPollingState()
            self.onWindowVisibilityChanged?()
        }
        castMirrorWindow = controller
        mirrorWindows[controller.mirrorSessionId] = controller
        if let res = try? coreClient?.sessionFocus(action: "register", sessionId: controller.mirrorSessionId, serial: controller.deviceSerial, kind: "cast", displayId: 0) {
            focusedSessionId = res.focusedSessionId
            activeMirrorSerial = res.activeSerial
        }
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        controller.showWindow(nil)
        NSApp.activate()
        onWindowVisibilityChanged?()
        return controller
    }

    private func sendCastGesture(castSessionId: UInt64, action: UInt8, x0: UInt32, y0: UInt32, x1: UInt32, y1: UInt32) {
        guard let client = coreClient else { return }
        Task.detached {
            _ = try? client.dispatchJSON([
                "op": "cast_send_gesture",
                "session_id": castSessionId,
                "action": Int(action),
                "x0": Int(x0),
                "y0": Int(y0),
                "x1": Int(x1),
                "y1": Int(y1),
            ])
        }
    }

    private func deliverCastClipboardEvent(_ ev: [String: Any]) {
        guard clipboardSyncMode != "off", !Self.isMacScreenLocked() else { return }
        let clipKind = (ev["clip_kind"] as? NSNumber)?.intValue ?? 0
        let pb = NSPasteboard.general
        let originType = NSPasteboard.PasteboardType("app.amirror.clipboard.origin")
        if clipKind == 1, let text = ev["text"] as? String, !text.isEmpty {
            pb.clearContents()
            pb.setString(text, forType: .string)
            pb.setString("helper", forType: originType)
            statusMessage = "Received clipboard text from Helper"
        } else if clipKind == 2,
                  clipboardSyncMode == "textAndImages",
                  let b64 = ev["payload"] as? String,
                  let imgData = Data(base64Encoded: b64) {
            if let client = coreClient,
               let vData = try? client.dispatchJSON(["op": "clip_image_validate", "png_b64": b64]),
               let vObj = (try? JSONSerialization.jsonObject(with: vData)) as? [String: Any],
               vObj["ok"] as? Bool != true {
                return
            }
            pb.clearContents()
            pb.setData(imgData, forType: .png)
            pb.setString("helper", forType: originType)
            statusMessage = "Received clipboard image from Helper"
        }
    }

    func stepCastHandoff(
        event: String,
        adbReady: Bool,
        helperLive: Bool,
        targetSerial: String? = nil,
        hardwareId: String? = nil
    ) {
        guard let client = coreClient else { return }
        if event == "adb_first_frame" || event == "adb_begin_probe" {
            guard let targetSerial, matchesActiveCastDevice(serial: targetSerial, hardwareId: hardwareId) else {
                return
            }
        }
        let key = castHandoffKey ?? "default"
        guard let data = try? client.dispatchJSON([
            "op": "cast_handoff_step",
            "session_key": key,
            "adb_ready": adbReady,
            "helper_live": helperLive,
            "event": event,
        ]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["ok"] as? Bool == true else {
            return
        }
        let resetMods = obj["reset_modifiers"] as? Bool ?? false
        let keepLive = obj["keep_helper_live"] as? Bool ?? true
        if resetMods {
            for win in mirrorWindows.values { win.releaseAllHeldKeys() }
        }
        if !keepLive && event == "adb_first_frame",
           let targetSerial,
           matchesActiveCastDevice(serial: targetSerial, hardwareId: hardwareId) {
            castPairingStatus = "Handed off seamlessly to ADB mirror"
            castMirrorWindow?.exitCastMode()
            castMirrorWindow?.close()
            castMirrorWindow = nil
            stopCastListener()
        }
    }
}

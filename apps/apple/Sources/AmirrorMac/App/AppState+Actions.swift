import AmirrorCoreFFI
import AppKit
import Foundation

extension AppState {
    public static func resolveSendTextTarget(
        isHubKey: Bool,
        focusedMirror: (sessionId: UInt64, serial: String, connected: Bool)?,
        hubSelectedSerial: String?,
        hubSelectedOnline: Bool,
        openMirrors: [(sessionId: UInt64, serial: String, connected: Bool)]
    ) -> SendTextTarget {
        if !isHubKey, let focused = focusedMirror {
            // Never fall through to Hub-selected device B when mirror window A is focused,
            // even while A is connecting or disconnected.
            return .mirrorSession(sessionId: focused.sessionId, serial: focused.serial, connected: focused.connected)
        }
        if let serial = hubSelectedSerial {
            if let live = openMirrors.first(where: { $0.serial == serial && $0.connected }) {
                return .mirrorSession(sessionId: live.sessionId, serial: live.serial, connected: true)
            }
            if hubSelectedOnline {
                return .hubTransient(serial: serial)
            }
        }
        return .none
    }

    public func syncMenuBar() {
        guard let menu = NSApp?.mainMenu else { return }
        MenuBarRepair.apply(
            to: menu,
            hasActiveMirror: !mirrorWindows.isEmpty,
            hasOnlineSelection: selectedDevice?.online == true,
            isRecording: focusedMirrorWindow?.isRecording == true,
            isWindowMuted: focusedMirrorWindow?.isAudioMuted == true,
            isCameraMode: Self.isCameraMenuMode(
                isHubKey: isHubKey,
                focusedWindowIsCamera: focusedMirrorWindow?.isCameraMode == true
            )
        )
    }

    public static func isCameraMenuMode(isHubKey: Bool, focusedWindowIsCamera: Bool) -> Bool {
        !isHubKey && focusedWindowIsCamera
    }

    nonisolated static func fetchValidatedScreenshotPNG(
        client: AmirrorCoreClient,
        adbPath: String,
        serial: String,
        openDisplay: Int?
    ) throws -> Data {
        let logicalDisplay = openDisplay ?? Self.resolveActiveDisplayId(
            client: client, adbPath: adbPath, serial: serial
        ) ?? 0
        let data = try client.dispatchJSON([
            "op": AmirrorDispatchOp.displayCapturePng,
            "adb_path": adbPath,
            "port": 5037,
            "serial": serial,
            "logical_display_id": max(0, logicalDisplay),
        ])
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["ok"] as? Bool == true,
              let b64 = obj["png_b64"] as? String,
              let png = Data(base64Encoded: b64) else {
            let err = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw AmirrorMessageError("Screenshot failed: \(err ?? "invalid or incomplete PNG")")
        }
        return png
    }

    @discardableResult
    public static func writeScreenshotToPasteboard(
        _ pngData: Data,
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        let sig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let iend: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
        guard pngData.count >= sig.count + iend.count,
              pngData.prefix(sig.count).elementsEqual(sig),
              pngData.suffix(iend.count).elementsEqual(iend) else { return false }
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        if let image = NSImage(data: pngData), let tiff = image.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        item.setData(Data("screenshot".utf8), forType: ClipboardAgentBridge.originPasteboardType)
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    func captureScreenshot() {
        performScreenshotCapture(saveToDesktop: true)
    }

    func copyScreenshotToClipboard() {
        performScreenshotCapture(saveToDesktop: false)
    }

    private func performScreenshotCapture(saveToDesktop: Bool) {
        if !isHubKey, let camWin = focusedMirrorWindow, camWin.isCameraMode {
            if saveToDesktop {
                _ = camWin.saveSnapshot()
            } else {
                _ = camWin.copySnapshotToClipboard()
            }
            return
        }
        let targetSerial = isHubKey
            ? (selectedDevice?.serial ?? activeMirrorSerial)
            : (focusedMirrorWindow?.deviceSerial ?? activeMirrorSerial ?? selectedDevice?.serial)
        guard let client = coreClient,
              let serial = targetSerial,
              let adbPath = Self.locateAdbPath() else {
            statusMessage = "No active device for screenshot"
            return
        }
        let openDisplay: Int? = (focusedMirrorWindow?.deviceSerial == serial && !isHubKey)
            ? focusedMirrorWindow?.currentDisplayId
            : nil
        let filename = saveToDesktop ? Self.nextScreenshotFilename() : ""
        statusMessage = "Capturing screenshot…"
        enum ScreenshotOutcome: Sendable { case saved(String), image(Data), error(String) }
        Task { @MainActor [weak self] in
            let outcome: ScreenshotOutcome = await Task.detached {
                do {
                    let pngData = try Self.fetchValidatedScreenshotPNG(
                        client: client, adbPath: adbPath, serial: serial, openDisplay: openDisplay
                    )
                    if saveToDesktop {
                        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                            ?? FileManager.default.temporaryDirectory
                        let outURL = desktop.appendingPathComponent(filename)
                        try pngData.write(to: outURL)
                        return .saved(outURL.lastPathComponent)
                    }
                    return .image(pngData)
                } catch let err as AmirrorMessageError {
                    return .error(err.message)
                } catch {
                    return .error("Screenshot failed: \(error.localizedDescription)")
                }
            }.value
            guard let self else { return }
            switch outcome {
            case let .saved(name): self.statusMessage = "Saved \(name)"
            case let .image(pngData):
                self.statusMessage = Self.writeScreenshotToPasteboard(pngData)
                    ? "Copied screenshot to clipboard"
                    : "Screenshot failed: could not write clipboard"
            case let .error(msg): self.statusMessage = msg
            }
        }
    }

    public static func canSendCastText(controlsActive: Bool, screenLocked: Bool) -> Bool {
        controlsActive && !screenLocked
    }

    public static func sendTextDialogMessage(isCastMode: Bool, hasActiveWindow: Bool) -> String {
        if isCastMode {
            return "Replaces phone clipboard (Helper Cast does not inject or restore prior clipboard)."
        }
        return hasActiveWindow
            ? "ASCII types directly; Unicode/CJK preserves your clipboard (or warns if unreadable)."
            : "Sends text via a transient scrcpy control connection."
    }

    public enum OpenCameraTarget: Equatable, Sendable {
        case device(AndroidDeviceRow)
        case disconnected(name: String)
        case none
    }

    public static func resolveOpenCameraTarget(
        isHubKey: Bool,
        focusedSerial: String?,
        hubSelectedSerial: String?,
        devices: [AndroidDeviceRow]
    ) -> OpenCameraTarget {
        if !isHubKey, let serial = focusedSerial {
            guard let dev = devices.first(where: { $0.serial == serial }) else {
                return .disconnected(name: serial)
            }
            return dev.online ? .device(dev) : .disconnected(name: dev.displayName)
        }
        if let serial = hubSelectedSerial {
            guard let dev = devices.first(where: { $0.serial == serial }) else {
                return .disconnected(name: serial)
            }
            return dev.online ? .device(dev) : .disconnected(name: dev.displayName)
        }
        return .none
    }

    func promptSendText() {
        if !isHubKey, let fw = focusedMirrorWindow, fw.isCameraMode {
            statusMessage = "Send Text is unavailable in Phone Camera mode"
            return
        }
        let focused = focusedMirrorWindow.flatMap { win -> (sessionId: UInt64, serial: String, connected: Bool)? in
            guard !win.isCameraMode else { return nil }
            return (sessionId: win.mirrorSessionId, serial: win.deviceSerial, connected: win.isSessionConnected)
        }
        // Exclude Helper Cast and Phone Camera windows from Hub-key text-injection reuse.
        let openList = mirrorWindows.values.filter { !$0.isCastMode && !$0.isCameraMode }.map {
            (sessionId: $0.mirrorSessionId, serial: $0.deviceSerial, connected: $0.isSessionConnected)
        }
        let target = Self.resolveSendTextTarget(
            isHubKey: isHubKey,
            focusedMirror: focused,
            hubSelectedSerial: selectedDevice?.serial,
            hubSelectedOnline: selectedDevice?.online == true,
            openMirrors: openList
        )
        let activeWindow: MirrorWindowController?
        switch target {
        case let .mirrorSession(sid, _, connected):
            guard connected, let win = mirrorWindows[sid] else {
                statusMessage = "Focused mirror window is not connected"
                return
            }
            if win.isCastMode && !Self.canSendCastText(controlsActive: win.castControlsActive, screenLocked: win.castScreenLocked) {
                statusMessage = win.castScreenLocked
                    ? "Phone is locked. Unlock your Android device to resume remote controls."
                    : "Helper controls are off. Enable remote controls in the aMirror Android app before sharing."
                return
            }
            activeWindow = win
        case .hubTransient:
            activeWindow = nil
        case .none:
            statusMessage = "Connect an Android device before sending text"
            return
        }
        let alert = NSAlert()
        alert.messageText = "Send Text to Device"
        alert.informativeText = Self.sendTextDialogMessage(
            isCastMode: activeWindow?.isCastMode == true,
            hasActiveWindow: activeWindow != nil
        )
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: AppleDesignTokens.menuBarPanelWidth, height: AppleDesignTokens.controlHeight))
        field.placeholderString = "Text to send"
        alert.accessoryView = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let text = field.stringValue
        guard !text.isEmpty else { return }
        if let activeWindow {
            if activeWindow.isCastMode {
                guard Self.canSendCastText(controlsActive: activeWindow.castControlsActive, screenLocked: activeWindow.castScreenLocked) else {
                    statusMessage = activeWindow.castScreenLocked
                        ? "Phone is locked. Unlock your Android device to resume remote controls."
                        : "Helper controls are off. Enable remote controls in the aMirror Android app before sharing."
                    return
                }
                sendCastClipboardText(text)
            } else {
                activeWindow.injectText(text)
            }
            return
        }
        guard case let .hubTransient(serial) = target,
              let client = coreClient,
              let adbPath = Self.locateAdbPath(),
              let jarPath = Self.locateServerJarPath() else {
            statusMessage = "Cannot send text: adb or bundled scrcpy-server unavailable"
            return
        }
        statusMessage = "Sending text to \(selectedDevice?.displayName ?? serial)…"
        Task { @MainActor [weak self] in
            let msg: String = await Task.detached {
                do {
                    let data = try client.dispatchJSON([
                        "op": "send_clipboard_text",
                        "adb_path": adbPath,
                        "port": 5037,
                        "serial": serial,
                        "server_jar_path": jarPath,
                        "text": text,
                        "paste": true,
                    ])
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    let ok = obj?["ok"] as? Bool ?? false
                    let err = obj?["error"] as? String ?? "send failed"
                    return ok ? "Sent text to \(serial)" : "Send text failed: \(err)"
                } catch {
                    return "Send text failed: \(error.localizedDescription)"
                }
            }.value
            self?.statusMessage = msg
        }
    }

    public func handleMenuCommand(_ id: MenuCommandID) {
        let targetMirror: MirrorWindowController? = isHubKey ? nil : focusedMirrorWindow
        switch id {
        case .reconnectDevice:
            let preferred = isHubKey ? (selectedDevice?.serial ?? activeMirrorSerial) : (activeMirrorSerial ?? selectedDevice?.serial)
            if let serial = preferred, let dev = devices.first(where: { $0.serial == serial }) {
                if dev.online { startMirroring(dev) }
                else { statusMessage = "\(dev.displayName) is \(dev.transportLabel)"; refreshDevices() }
            } else {
                refreshDevices()
            }
        case .disconnectDevice:
            if isHubKey, let serial = selectedDevice?.serial {
                closeExistingMirrors(forSerial: serial)
            } else if let win = targetMirror {
                pendingStartTokens.removeValue(forKey: win.deviceSerial)
                win.close()
            } else if let serial = selectedDevice?.serial ?? activeMirrorSerial {
                pendingStartTokens.removeValue(forKey: serial)
            }
        case .connectWireless:
            activeSheet = .wireless
            openHubWindow()
        case .zoomIn: targetMirror?.applyZoom(.zoomIn)
        case .zoomOut: targetMirror?.applyZoom(.zoomOut)
        case .actualSize: targetMirror?.applyZoom(.actualSize)
        case .fitWindow: targetMirror?.applyZoom(.fit)
        case .alwaysOnTop: targetMirror?.togglePin()
        case .back: targetMirror?.sendDisplayAction(0)
        case .home: targetMirror?.sendDisplayAction(1)
        case .appSwitcher: targetMirror?.sendDisplayAction(2)
        case .expandNotifications: targetMirror?.sendDisplayAction(3)
        case .collapsePanels: targetMirror?.sendDisplayAction(4)
        case .volumeUp: targetMirror?.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodeVolumeUp)
        case .volumeDown: targetMirror?.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodeVolumeDown)
        case .volumeMute: targetMirror?.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodeVolumeMute)
        case .toggleWindowMute:
            _ = targetMirror?.toggleAudioMute()
            syncMenuBar()
        case .powerLock: targetMirror?.sendAndroidKeycodeClick(MirrorMetrics.controlKeycodePower)
        case .rotate: targetMirror?.sendDisplayAction(5)
        case .screenOff: _ = targetMirror?.setScreenPower(on: false)
        case .screenOn: _ = targetMirror?.setScreenPower(on: true)
        case .screenshot: captureScreenshot()
        case .copyScreenshot: copyScreenshotToClipboard()
        case .toggleRecording: _ = targetMirror?.toggleRecording()
        case .openPhoneCamera:
            let target = Self.resolveOpenCameraTarget(
                isHubKey: isHubKey,
                focusedSerial: focusedMirrorWindow?.deviceSerial,
                hubSelectedSerial: selectedDevice?.serial,
                devices: devices
            )
            switch target {
            case let .device(dev):
                showOrStartCameraMirroring(dev)
            case let .disconnected(name):
                statusMessage = "\(name) is disconnected — cannot open Phone Camera"
            case .none:
                statusMessage = "Select a connected Android device before opening Phone Camera"
            }
        case .sendText: promptSendText()
        case .openUrlOnPhone: promptOpenUrlOnPhone()
        case .getClipboard:
            if let win = targetMirror, !win.isCastMode { _ = win.requestClipboardGet() }
        }
    }
}

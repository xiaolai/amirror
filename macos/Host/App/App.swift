import Accessibility
import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let sessions = MirrorSessions()
    lazy var castSession = CastSession(sessions: sessions)
    let notificationBridge = NotificationBridge()

    lazy var catalog = DeviceCatalog(sessions: sessions)
    lazy var updates = AppUpdates(
        canRelaunch: { [weak self] in
            guard let self else { return false }
            return !self.stoppingForQuit && !self.confirmingQuit
                && !self.sessions.hasRecordingActivity && !FileTransferActivity.isBusy
        },
        terminateForUpdate: { [weak self] in self?.quitForUpdate() ?? false },
        canUseHomebrew: { [weak self] in self?.canUseHomebrewUpdate == true },
        terminateForHomebrew: { [weak self] in self?.quitForUpdate(reopening: $0) ?? false }
    )
    private var deviceTracker: ADBDeviceTracker?
    private var reconcileTask: Task<Void, Never>?
    private var confirmingQuit = false
    private var isSystemPoweringOff = false
    private var requestedUpdateQuit = false
    private var updateRelaunchURL: URL?
    private var stoppingForQuit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(systemWillPowerOff(_:)),
            name: NSWorkspace.willPowerOffNotification, object: nil)
        sessions.viewerProcessesChanged = { [weak self] in self?.updateDockVisibility() }
        AndroidAppLauncher.shared.viewerProcessesChanged = { [weak self] in self?.updateDockVisibility() }
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose),
                                               name: NSWindow.willCloseNotification, object: nil)
        updateDockVisibility()
        notificationBridge.openApp = { [weak self] app, device in
            guard let self else { return }
            try await AndroidAppLauncher.shared.launch(LaunchableApp(id: app.id, name: app.name), on: device,
                                                       separateWindow: false, sessions: self.sessions)
        }
        notificationBridge.attach(sessions: sessions) { [weak self] in
            guard let self else { return [] }
            await self.catalog.refresh()
            return self.catalog.scanError == nil ? self.catalog.devices : []
        }
        ClipboardShortcut.shared.devices = { [weak self] in self?.catalog.devices ?? [] }
        ClipboardShortcut.shared.report = { [weak self] message in
            self?.catalog.clipboardIssue = message
            AccessibilityNotification.Announcement(message).post()
        }
        ClipboardShortcut.shared.restore()
        UniversalClipboardHub.shared.start()
        catalog.onDevicesUpdated = { devices in
            UniversalClipboardHub.shared.syncDevices(devices)
        }
        sessions.onProfileConfigured = { [weak self] _ in
            guard let self else { return }
            UniversalClipboardHub.shared.syncDevices(self.catalog.devices)
        }
        sessions.onScreenshotRequested = { [weak self] device, display in
            self?.saveScreenshotFromToolbar(device: device, display: display)
        }
        sessions.onClipboardRequested = { [weak self] device, action in
            self?.performToolbarClipboardAction(device: device, action: action)
        }
        castSession.onClipboardConnected = { id, name, send in
            UniversalClipboardHub.shared.attachHelper(deviceID: id, deviceName: name, send: send)
        }
        castSession.onClipboardDisconnected = { id in
            UniversalClipboardHub.shared.detachHelper(deviceID: id)
        }
        castSession.onClipboardReceived = { packet, id, name in
            UniversalClipboardHub.shared.receiveHelperClipboard(packet, from: id, deviceName: name)
        }
        updates.start()
        sessions.beginMenuFocusTracking()
        MenuBarActions.shared.perform = { [weak self] id in
            self?.performRepairedMenuCommand(id)
        }
        NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let main = NSApp.mainMenu else { return }
                MenuBarRepair.apply(to: main, mirror: self.sessions.menuMirrorSnapshot())
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSMenu.didAddItemNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let main = NSApp.mainMenu else { return }
                MenuBarRepair.apply(to: main, mirror: self.sessions.menuMirrorSnapshot())
            }
        }

        // Event-driven `adb track-devices` for instant USB hotplug and near-zero idle CPU.
        let tracker = ADBDeviceTracker { [weak self] in
            await self?.refreshDevicesAndBridges()
        }
        deviceTracker = tracker
        tracker.start()

        // Initial scan + low-frequency reconciliation fallback (30s) for wireless/multi-server edge cases.
        reconcileTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshDevicesAndBridges()
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    private func refreshDevicesAndBridges() async {
        await catalog.refresh()
        notificationBridge.updateDevices(catalog.scanError == nil ? catalog.devices : [])
    }

    private func saveScreenshotFromToolbar(device: MirrorDevice, display: Int) {
        Task { @MainActor in
            let panel = NSSavePanel()
            panel.canCreateDirectories = true
            panel.allowedContentTypes = [.png]
            panel.prompt = "Save"
            let name = device.name.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
            let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
            panel.nameFieldStringValue = "\(name) \(stamp).png"
            let hostWindow = NSApp.keyWindow ?? NSApp.mainWindow
            let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
                if let hostWindow, hostWindow.isVisible, hostWindow.attachedSheet == nil {
                    panel.beginSheetModal(for: hostWindow) { continuation.resume(returning: $0) }
                } else {
                    panel.begin { continuation.resume(returning: $0) }
                }
            }
            guard response == .OK, let url = panel.url else { return }
            do {
                try await MirrorCapture.screenshot(device, display: display, to: url)
            } catch {
                sessions.report("Couldn’t save screenshot. \(error.localizedDescription)", for: device)
            }
        }
    }

    private func performToolbarClipboardAction(device: MirrorDevice, action: ViewerController.ClipboardAction) {
        Task { @MainActor in
            switch action {
            case .copyMacText:
                guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
                    sessions.report("Copy text on your Mac first.", for: device)
                    return
                }
                do {
                    try await PhoneClipboard.send(text, to: device, paste: false)
                } catch {
                    sessions.report(error.localizedDescription, for: device)
                }
            case .pasteMacText:
                guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
                    sessions.report("Copy text on your Mac first.", for: device)
                    return
                }
                do {
                    try await PhoneClipboard.send(text, to: device, paste: true)
                } catch {
                    sessions.report(error.localizedDescription, for: device)
                }
            case .copyMacImage:
                let target = ImageClipboard.Target(
                    adbPath: DeviceDiscovery.adbPath,
                    serial: device.serial,
                    port: device.port,
                    hardwareSerial: device.hardwareSerial
                )
                do {
                    try await ImageClipboard.copy(to: target)
                } catch {
                    sessions.report(error.localizedDescription, for: device)
                }
            case .getPhoneClipboard:
                do {
                    let feedback = try await PhoneClipboard.copyToMacPasteboard(from: device)
                    sessions.notifyClipboard(feedback, for: device)
                } catch {
                    sessions.report("Couldn’t get clipboard content. \(error.localizedDescription)", for: device)
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        let keepRunning = AppTerminationPreferences.keepRunningInMenuBarWhenWindowsClose()
        let hasActiveWork = castSession.active || !sessions.active.isEmpty || !sessions.waitingDevices.isEmpty
            || sessions.hasViewerProcess || AndroidAppLauncher.shared.hasViewerProcess
            || sessions.hasRecordingActivity || FileTransferActivity.isBusy || updates.homebrewBusy
        return AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(
            keepRunningInMenuBar: keepRunning, hasActiveSessionOrWork: hasActiveWork)
    }

    @objc private func systemWillPowerOff(_ notification: Notification) {
        isSystemPoweringOff = true
        guard !stoppingForQuit else { return }
        stoppingForQuit = true
        _ = shutdown()
    }

    func applicationWillUpdate(_ notification: Notification) {
        guard let main = NSApp.mainMenu else { return }
        MenuBarRepair.apply(to: main, mirror: sessions.menuMirrorSnapshot())
    }

    func applicationDidUpdate(_ notification: Notification) {
        if let main = NSApp.mainMenu {
            MenuBarRepair.apply(to: main, mirror: sessions.menuMirrorSnapshot())
        }
        updateDockVisibility()
    }

    /// Menu items MenuBarRepair inserts when SwiftUI omitted them. SwiftUI's own
    /// items keep their actions; this covers the ones the repair had to add.
    private func performRepairedMenuCommand(_ id: MenuCommandID) {
        guard let route = MenuCommandCatalog.route(id, mirror: sessions.menuMirrorSnapshot()) else { return }
        switch route {
        case .system, .openDevices, .openHelp, .checkForUpdates, .quit:
            break
        case .reconnect:
            sessions.reconnectFocusedMirror()
        case .disconnect:
            sessions.disconnectFocusedMirror()
        case .clipboard(let action):
            sessions.sendFocusedClipboard(action)
        case .control(let raw):
            guard let control = PhoneControl(rawValue: raw) else { return }
            _ = sessions.sendFocusedControl(control)
        case .screenPower(let on):
            _ = sessions.setFocusedScreenPower(on)
        case .screenshot:
            sessions.captureFocusedMirror()
        case .resize(let mode):
            sessions.resizeFocusedMirror(mode)
        case .togglePin:
            sessions.toggleFocusedPin()
        }
    }

    @objc private func windowWillClose() {
        // AppKit posts willClose before updating the window's visibility.
        Task { @MainActor in updateDockVisibility() }
    }

    private func updateDockVisibility() {
        guard !stoppingForQuit else { return }
        let hasHostWindow = NSApp.windows.contains {
            $0.canBecomeKey && ($0.isVisible || $0.isMiniaturized)
        }
        let hasViewer = sessions.hasViewerProcess || AndroidAppLauncher.shared.hasViewerProcess
        let policy: NSApplication.ActivationPolicy = hasHostWindow || hasViewer ? .regular : .accessory
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    func closeFocusedWindow() {
        (NSApp.keyWindow ?? NSApp.mainWindow)?.performClose(nil)
    }

    func requestQuit() {
        NSApp.terminate(nil)
    }

    private var canUseHomebrewUpdate: Bool {
        !stoppingForQuit && !confirmingQuit
            && !castSession.active && sessions.active.isEmpty && sessions.waitingDevices.isEmpty
            && !sessions.hasViewerProcess && !AndroidAppLauncher.shared.hasViewerProcess
            && !sessions.hasRecordingActivity && !FileTransferActivity.isBusy
    }

    private func quitForUpdate(reopening bundle: URL? = nil) -> Bool {
        guard !stoppingForQuit else { return false }
        guard bundle == nil || canUseHomebrewUpdate else { return false }
        updateRelaunchURL = bundle
        requestedUpdateQuit = true
        defer {
            requestedUpdateQuit = false
            updateRelaunchURL = nil
        }
        NSApp.terminate(nil)
        return stoppingForQuit
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let mirrors = catalog.devices.filter { sessions.active.contains($0.id) }
        guard !mirrors.isEmpty else { return nil }
        let menu = NSMenu()
        for device in mirrors {
            let item = menu.addItem(withTitle: "Show " + catalog.menuName(for: device),
                                    action: #selector(showMirror(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.id
        }
        return menu
    }

    @objc private func showMirror(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { sessions.focus(id) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let isLogoutEvent = AppTerminationPolicy.isSystemLogoutOrShutdownEvent(
            NSAppleEventManager.shared().currentAppleEvent)
        let decision = AppTerminationPolicy.evaluate(.init(
            stoppingForQuit: stoppingForQuit,
            confirmingQuit: confirmingQuit,
            isSystemPoweringOff: isSystemPoweringOff,
            isSystemLogoutEvent: isLogoutEvent,
            requestedUpdateQuit: requestedUpdateQuit,
            homebrewBusy: updates.homebrewBusy,
            sparkleSession: updates.sparkleSession,
            hasRecordingActivity: sessions.hasRecordingActivity,
            hasFileTransferActivity: FileTransferActivity.isBusy
        ))

        switch decision {
        case .terminateNow:
            return finishTerminationNow(sender: sender, showFailureAlerts: true)
        case .terminateNowForPowerOff:
            isSystemPoweringOff = true
            return finishTerminationNow(sender: sender, showFailureAlerts: false)
        case .terminateNowForUpdate:
            requestedUpdateQuit = false
            let updateRelaunchURL = self.updateRelaunchURL
            guard !sessions.hasRecordingActivity, FileTransferActivity.reserveForUpdate(prepare: {
                guard let bundle = updateRelaunchURL else { return true }
                // Open the verified bundle as a new instance while this instance shuts down.
                let open = Process()
                open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                open.arguments = ["-n", bundle.path]
                do {
                    try open.run()
                    return true
                } catch {
                    return false
                }
            }) else {
                return .terminateCancel
            }
            return finishTerminationNow(sender: sender, showFailureAlerts: true)
        case .alreadyConfirming:
            return .terminateLater
        case let .confirmLater(reason):
            confirmQuitLater(sender: sender, reason: reason)
            return .terminateLater
        }
    }

    private func finishTerminationNow(sender: NSApplication, showFailureAlerts: Bool) -> NSApplication.TerminateReply {
        guard !stoppingForQuit else { return .terminateNow }
        stoppingForQuit = true
        let failures = shutdown()
        if showFailureAlerts {
            presentRecordingSaveFailures(failures, sender: sender)
        }
        return .terminateNow
    }

    private func confirmQuitLater(sender: NSApplication, reason: AppTerminationPolicy.ConfirmReason) {
        confirmingQuit = true
        Task { @MainActor [weak self] in
            guard let self else {
                sender.reply(toApplicationShouldTerminate: true)
                return
            }
            defer { self.confirmingQuit = false }
            if self.isSystemPoweringOff {
                _ = self.finishTerminationNow(sender: sender, showFailureAlerts: false)
                sender.reply(toApplicationShouldTerminate: true)
                return
            }
            let confirmed: Bool
            if case .sparkleUpdate = reason {
                confirmed = self.updates.confirmQuitDuringUpdate()
            } else {
                confirmed = await self.presentQuitConfirmation(reason: reason, sender: sender)
                if confirmed && self.updates.sparkleSession && !self.isSystemPoweringOff {
                    guard self.updates.confirmQuitDuringUpdate() else {
                        sender.reply(toApplicationShouldTerminate: false)
                        return
                    }
                }
            }
            if confirmed || self.isSystemPoweringOff {
                _ = self.finishTerminationNow(sender: sender, showFailureAlerts: !self.isSystemPoweringOff)
                sender.reply(toApplicationShouldTerminate: true)
            } else {
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
    }

    private func presentQuitConfirmation(reason: AppTerminationPolicy.ConfirmReason,
                                         sender: NSApplication) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = reason.title
        alert.informativeText = reason.message
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Quit amirror")
        sender.activate()
        if let hostWindow = (sender.keyWindow ?? sender.mainWindow), hostWindow.isVisible, hostWindow.attachedSheet == nil {
            let response = await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: hostWindow) { response in
                    continuation.resume(returning: response)
                }
            }
            return response == .alertSecondButtonReturn
        }
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func presentRecordingSaveFailures(_ failures: [RecordingSaveFailure], sender: NSApplication) {
        for failure in failures {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Recording couldn’t be saved"
            let file = failure.recoveryFile
            if let file {
                alert.informativeText = "Destination: \(failure.destination.path)\n\nRecovery file: \(file.path)\n\nThe file may be incomplete."
                alert.addButton(withTitle: "Show in Finder")
                alert.addButton(withTitle: "OK")
            } else {
                alert.informativeText = "Destination: \(failure.destination.path)\n\nNo temporary recording file was found."
                alert.addButton(withTitle: "OK")
            }
            sender.activate()
            if alert.runModal() == .alertFirstButtonReturn, let file {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.willPowerOffNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        if !stoppingForQuit {
            stoppingForQuit = true
            _ = shutdown()
        }
    }

    private func shutdown() -> [RecordingSaveFailure] {
        sessions.endMenuFocusTracking()
        updates.stop()
        reconcileTask?.cancel()
        deviceTracker?.stop()
        UniversalClipboardHub.shared.shutdown()
        notificationBridge.shutdown()
        castSession.stop()
        AndroidAppLauncher.shared.stopAll()
        return sessions.stopAll()
    }
}

@main
struct AmirrorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Devices", id: "devices") {
            DevicePicker(sessions: delegate.sessions, catalog: delegate.catalog)
                .background(DeviceLibraryWindowConfiguration())
                .environment(\.castSession, delegate.castSession)
        }
        .defaultSize(width: DeviceLibraryMetrics.defaultWidth, height: DeviceLibraryMetrics.defaultHeight)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            AmirrorCommands(sessions: delegate.sessions, updates: delegate.updates, quit: delegate.requestQuit)
        }

        WindowGroup("Transfer Files", id: "transfer", for: String.self) { $deviceID in
            TransferWindow { delegate.catalog.onlineDevice(deviceID) }.id(deviceID)
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.windowHeight)

        WindowGroup("Android Apps", id: "apps", for: String.self) { $deviceID in
            if let device = delegate.catalog.onlineDevice(deviceID) {
                AppLauncherView(device: device, sessions: delegate.sessions).id(device.id)
            } else {
                ContentUnavailableView("Device disconnected", systemImage: "cable.connector")
            }
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.windowHeight)

        WindowGroup("Android Notifications", id: "notifications", for: String.self) { $deviceID in
            if let device = delegate.catalog.onlineDevice(deviceID) {
                NotificationSettings(device: device, bridge: delegate.notificationBridge)
                    .id(device)
                    .navigationTitle("Notifications — " + device.name)
            } else {
                ContentUnavailableView("Device disconnected", systemImage: "cable.connector")
            }
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.windowHeight)

        Window("Password Import Guide", id: "password-import") {
            GooglePasswordImportView()
        }
        .windowResizability(.contentSize)

        Window("Android Helper", id: "android-helper") {
            CastWindow(session: delegate.castSession, catalog: delegate.catalog)
        }
        .defaultSize(width: CastMetrics.windowWidth, height: CastMetrics.windowHeight)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)

        Window("amirror Help", id: "help") {
            MirrorHelp()
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.helpHeight)

        let hasFeedback = !delegate.sessions.issues.isEmpty || delegate.catalog.clipboardIssue != nil
        MenuBarExtra(hasFeedback ? "amirror — Device Feedback" : "amirror",
                     systemImage: "rectangle.on.rectangle") {
            let clipboard = UniversalClipboardHub.shared
            let clipboardSummary: String? = clipboard.activeDeviceCount > 0
                ? (clipboard.lastSyncSummary ?? "Universal Clipboard · \(clipboard.activeDeviceCount) active")
                : nil
            MenuBarPanel(sessions: delegate.sessions, catalog: delegate.catalog, updates: delegate.updates,
                         clipboardStatus: clipboardSummary, quit: delegate.requestQuit)
                .environment(\.castSession, delegate.castSession)
        }
        .menuBarExtraStyle(.window)

        Settings {
            let clipboard = UniversalClipboardHub.shared
            let clipboardSummary: String? = clipboard.activeDeviceCount > 0
                ? (clipboard.lastSyncSummary ?? "Universal Clipboard · \(clipboard.activeDeviceCount) active")
                : nil
            AppSettingsView(updates: delegate.updates, clipboardStatus: clipboardSummary)
        }
    }
}



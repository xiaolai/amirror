import AppKit
import SwiftUI
import Observation

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    let sessions = MirrorSessions()
    let notificationBridge = NotificationBridge()

    lazy var catalog = DeviceCatalog(sessions: sessions)
    lazy var updates = AppUpdates(
        canRelaunch: { [weak self] in
            guard let self else { return false }
            return !self.stoppingForQuit && !self.confirmingStatusMenuQuit
                && !self.sessions.hasRecordingActivity && !FileTransferActivity.isBusy
        },
        terminateForUpdate: { [weak self] in self?.quitForUpdate() ?? false }
    )
    private var polling: Task<Void, Never>?
    private var sessionAlerts: [String] = []
    private var presentingSessionAlerts = false
    private var confirmingStatusMenuQuit = false
    private var requestedQuitFromStatusMenu = false
    private var requestedUpdateQuit = false
    private var stoppingForQuit = false
    private var closeWindowMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Handle the shortcut across all scenes before SwiftUI routes it through the active scene's commands.
        closeWindowMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard let self, modifiers == .command, event.charactersIgnoringModifiers == "q" else { return event }
            if !event.isARepeat { self.closeFocusedWindow() }
            return nil
        }
        sessions.viewerProcessesChanged = { [weak self] in self?.updateDockVisibility() }
        AndroidAppLauncher.shared.viewerProcessesChanged = { [weak self] in self?.updateDockVisibility() }
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose),
                                               name: NSWindow.willCloseNotification, object: nil)
        updateDockVisibility()
        sessions.reportError = { [weak self] message in
            self?.presentSessionError(message)
        }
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
            NSSound.beep()
            self?.sessions.errorMessage = message
        }
        ClipboardShortcut.shared.restore()
        updates.start()
        polling = Task {
            while !Task.isCancelled {
                await catalog.refresh()
                notificationBridge.updateDevices(catalog.scanError == nil ? catalog.devices : [])
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    private func presentSessionError(_ message: String) {
        sessionAlerts.append(message)
        guard !presentingSessionAlerts else { return }
        presentingSessionAlerts = true
        // Defer AppKit presentation until the originating menu action or session callback returns.
        Task { @MainActor in
            defer { presentingSessionAlerts = false }
            while !sessionAlerts.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Mirror session"
                alert.informativeText = sessionAlerts.removeFirst()
                alert.addButton(withTitle: "OK")
                NSApp.activate()
                alert.runModal()
            }
            sessions.errorMessage = nil
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDidUpdate(_ notification: Notification) {
        updateDockVisibility()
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

    func quitFromStatusMenu() {
        guard !stoppingForQuit, !confirmingStatusMenuQuit else { return }
        if updates.sparkleSession {
            confirmingStatusMenuQuit = true
            defer { confirmingStatusMenuQuit = false }
            guard updates.confirmQuitDuringUpdate() else { return }
        }
        requestedQuitFromStatusMenu = true
        defer { requestedQuitFromStatusMenu = false }
        NSApp.terminate(nil)
    }

    private func quitForUpdate() -> Bool {
        guard !stoppingForQuit else { return false }
        requestedUpdateQuit = true
        defer { requestedUpdateQuit = false }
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
        guard !stoppingForQuit else { return .terminateCancel }
        if requestedUpdateQuit {
            requestedUpdateQuit = false
            guard !sessions.hasRecordingActivity, FileTransferActivity.reserveForUpdate() else {
                return .terminateCancel
            }
        } else {
            guard requestedQuitFromStatusMenu else { return .terminateCancel }
        }
        stoppingForQuit = true
        let failures = shutdown()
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
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let closeWindowMonitor { NSEvent.removeMonitor(closeWindowMonitor) }
        if !stoppingForQuit { _ = shutdown() }
    }

    private func shutdown() -> [RecordingSaveFailure] {
        updates.stop()
        polling?.cancel()
        sessions.reportError = nil
        notificationBridge.shutdown()
        AndroidAppLauncher.shared.stopAll()
        return sessions.stopAll()
    }
}

@main
struct AmirrorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Android Devices", id: "devices") {
            DevicePicker(sessions: delegate.sessions, catalog: delegate.catalog)
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.windowHeight)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("Close Window", action: delegate.closeFocusedWindow)
                    .keyboardShortcut("q")
            }
            CommandGroup(after: .windowArrangement) {
                OpenDevicesButton()
            }
        }

        WindowGroup("Transfer Files", id: "transfer", for: String.self) { $deviceID in
            TransferWindow(device: delegate.catalog.devices.first(where: { $0.id == deviceID && $0.online })).id(deviceID)
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.windowHeight)

        WindowGroup("Android Apps", id: "apps", for: String.self) { $deviceID in
            if let device = delegate.catalog.devices.first(where: { $0.id == deviceID && $0.online }) {
                AppLauncherView(device: device, sessions: delegate.sessions).id(device.id)
            } else {
                ContentUnavailableView("Device disconnected", systemImage: "cable.connector")
            }
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.windowHeight)

        WindowGroup("Android Notifications", id: "notifications", for: String.self) { $deviceID in
            if let device = delegate.catalog.devices.first(where: { $0.id == deviceID && $0.online }) {
                NotificationSettings(device: device, bridge: delegate.notificationBridge)
                    .navigationTitle("Notifications — " + device.name)
            } else {
                ContentUnavailableView("Device disconnected", systemImage: "cable.connector")
            }
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.windowHeight)

        Window("Import Passwords", id: "password-import") {
            GooglePasswordImportView()
        }
        .windowResizability(.contentSize)

        Window("amirror Help", id: "help") {
            MirrorHelp()
        }
        .defaultSize(width: MirrorMetrics.windowWidth, height: MirrorMetrics.helpHeight)
        .commands {
            CommandGroup(replacing: .help) { HelpButton() }
        }

        MenuBarExtra("amirror", systemImage: "rectangle.on.rectangle") {
            DeviceMenu(sessions: delegate.sessions, catalog: delegate.catalog, updates: delegate.updates,
                       quit: delegate.quitFromStatusMenu)
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct OpenDevicesButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Show Devices") {
            NSApp.activate()
            openWindow(id: "devices")
        }
            .keyboardShortcut("1")
    }
}

@MainActor
private struct DevicePicker: View {
    let sessions: MirrorSessions
    let catalog: DeviceCatalog
    @State private var selection: String?
    @State private var connecting = false

    var body: some View {
        VStack(spacing: 0) {
            if catalog.devices.isEmpty && sessions.waitingDevices.isEmpty {
                if !catalog.scanned {
                    ProgressView("Looking for devices…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView {
                        Label(catalog.scanError == nil ? "No devices connected" : "ADB unavailable",
                              systemImage: "cable.connector")
                    } description: {
                        Text(catalog.scanError ?? "Connect an Android phone with USB debugging enabled, or connect it through wireless ADB.")
                            .textSelection(.enabled)
                    } actions: {
                        Button("Connect a Device…") { connecting = true }
                    }
                }
            } else {
                List(selection: $selection) {
                    if !sessions.waitingDevices.isEmpty {
                        Section("Reconnecting") {
                            ForEach(sessions.waitingDevices) { device in
                                HStack {
                                    Label(device.name, systemImage: "arrow.triangle.2.circlepath")
                                    Spacer()
                                    Button("Cancel") { sessions.stop(device.id) }
                                }
                            }
                        }
                    }
                    deviceSection("Phones and tablets", catalog.devices.filter { $0.online && !$0.isEmulator })
                    deviceSection("Emulators", catalog.devices.filter { $0.online && $0.isEmulator })
                    deviceSection("Unavailable", catalog.devices.filter { !$0.online })
                }
                .listStyle(.inset)
                .onKeyPress(.return) {
                    guard let device = catalog.devices.first(where: { $0.id == selection }),
                          device.online, catalog.scanError == nil else { return .ignored }
                    if sessions.active.contains(device.id) { sessions.focus(device.id) }
                    else { sessions.start(device) }
                    return .handled
                }
                if let scanError = catalog.scanError {
                    Divider()
                    Text(scanError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(MirrorMetrics.messageInset)
                        .textSelection(.enabled)
                }
            }
        }
        .frame(minWidth: MirrorMetrics.minimumWidth, minHeight: MirrorMetrics.minimumHeight)
        .sheet(isPresented: $connecting) {
            ConnectView { Task { await catalog.refresh() } }
        }
        .toolbar {
            ToolbarItem {
                OpenPasswordImportButton()
                    .help("Import Apple passwords into your Google Account")
            }
            ToolbarItem {
                Button { connecting = true } label: { Label("Connect Device", systemImage: "plus") }
                    .help("Connect a device (⌘K)")
                    .keyboardShortcut("k")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await catalog.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: MirrorMetrics.toolbarTarget, height: MirrorMetrics.toolbarTarget)
                }
                .help("Refresh devices (⌘R)")
                .accessibilityLabel("Refresh devices")
                .keyboardShortcut("r")
                .disabled(catalog.isScanning)
            }
        }
    }

    @ViewBuilder
    private func deviceSection(_ title: String, _ devices: [MirrorDevice]) -> some View {
        if !devices.isEmpty {
            Section(title) {
                ForEach(devices, id: \.id) { device in
                    let active = sessions.active.contains(device.id)
                    HStack(spacing: MirrorMetrics.itemSpacing) {
                        Image(systemName: device.isEmulator ? "macwindow" : "smartphone")
                            .font(.title2)
                            .foregroundStyle(device.online ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                            .frame(width: MirrorMetrics.glyphWidth)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: MirrorMetrics.labelSpacing) {
                            Text(device.name).font(.headline)
                            Text(device.detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .accessibilityElement(children: .combine)
                        Spacer(minLength: MirrorMetrics.itemSpacing)
                        if active {
                            Button("Show") { sessions.focus(device.id) }
                                .accessibilityLabel("Show \(device.name) mirror window")
                            Button {
                                sessions.stop(device.id)
                            } label: {
                                Text("Stop").frame(minWidth: MirrorMetrics.actionWidth)
                            }
                            .accessibilityLabel("Stop mirroring \(device.name)")
                        } else if device.online {
                            Button {
                                selection = device.id
                                sessions.start(device)
                            } label: {
                                Text("Mirror").frame(minWidth: MirrorMetrics.actionWidth)
                            }
                            .disabled(catalog.scanError != nil)
                            .accessibilityLabel("Mirror \(device.name)")
                        }
                        if device.online {
                            DeviceActions(device: device, sessions: sessions)
                        }
                    }
                    .buttonStyle(.bordered)
                    .padding(.vertical, MirrorMetrics.rowInset)
                    .contentShape(Rectangle())
                    .tag(device.id)
                }
            }
        }
    }

}

@MainActor @Observable
private final class DeviceCatalog {
    var devices: [MirrorDevice] = []
    var scanned = false
    var isScanning = false
    var scanError: String?
    private let sessions: MirrorSessions

    init(sessions: MirrorSessions) { self.sessions = sessions }

    func menuName(for device: MirrorDevice) -> String {
        let duplicate = devices.contains { $0.online && $0.name == device.name && $0.id != device.id }
        return duplicate ? "\(device.name) · \(device.detail)" : device.name
    }

    func refresh() async {
        guard !isScanning else { return }
        isScanning = true
        defer {
            scanned = true
            isScanning = false
        }
        do {
            let updated = try await DeviceDiscovery.scan()
            guard !Task.isCancelled else { return }
            devices = updated
            sessions.sync(updated)
            scanError = nil
        } catch {
            if !Task.isCancelled { scanError = error.localizedDescription }
        }
    }
}

@MainActor
private struct DeviceMenu: View {
    let sessions: MirrorSessions
    let catalog: DeviceCatalog
    let updates: AppUpdates
    let quit: () -> Void

    var body: some View {
        let available = catalog.devices.filter(\.online)
        if let error = catalog.scanError {
            Text(error)
        } else if available.isEmpty {
            Text(catalog.scanned ? "No devices connected" : "Looking for devices…")
        } else {
            ForEach(available, id: \.id) { device in
                let active = sessions.active.contains(device.id)
                let name = catalog.menuName(for: device)
                Button {
                    if active { sessions.focus(device.id) } else { sessions.start(device) }
                } label: {
                    Label(active ? "Show \(name)" : "Mirror \(name)",
                          systemImage: device.isEmulator ? "macwindow" : "smartphone")
                }
                AppLauncherMenu(device: device, sessions: sessions)
            }
        }
        Divider()
        OpenDevicesButton()
        UpdateMenu(updates: updates)
        Divider()
        Button("Quit amirror", action: quit)
    }
}

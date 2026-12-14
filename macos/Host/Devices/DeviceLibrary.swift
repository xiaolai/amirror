import AppKit
import SwiftUI

struct DevicePicker: View {
    let sessions: MirrorSessions
    let catalog: DeviceCatalog
    @State private var selection: String?
    @State private var connecting = false

    private var orderedDevices: [MirrorDevice] {
        let waiting = sessions.waitingDevices
        let reconnecting = Set(waiting.map(\.id))
        let discovered = catalog.devices
        let waitingRows = waiting.map { previous in discovered.first { $0.id == previous.id } ?? previous }
        return waitingRows + discovered.filter { !reconnecting.contains($0.id) }
    }

    var body: some View {
        Group {
            if catalog.devices.isEmpty && sessions.waitingDevices.isEmpty &&
                sessions.issues.isEmpty && catalog.clipboardIssue == nil {
                emptyLibrary
            } else {
                deviceList
            }
        }
        .frame(minWidth: DeviceLibraryMetrics.minimumWidth, maxWidth: .infinity,
               minHeight: DeviceLibraryMetrics.minimumHeight, maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if let notice = sessions.clipboardNotice {
                HStack(spacing: AppleDesignTokens.space8) {
                    Image(systemName: "doc.on.clipboard")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(notice.message)
                        .font(.callout)
                        .lineLimit(2)
                    Button("Dismiss") { sessions.dismissClipboardNotice() }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
                .padding(.horizontal, AppleDesignTokens.space12)
                .padding(.vertical, AppleDesignTokens.space8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(.separator.opacity(0.5)))
                .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                .padding(.bottom, AppleDesignTokens.space12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: sessions.clipboardNotice)
        .sheet(isPresented: $connecting) {
            ConnectView(catalog: catalog, sessions: sessions) { Task { await catalog.refresh() } }
        }
        .onChange(of: catalog.presentConnectSheet) { _, requested in
            if requested {
                catalog.presentConnectSheet = false
                connecting = true
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Connect Phone…", systemImage: "plus") { connecting = true }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut("k")
                    .accessibilityLabel("Connect Phone")
                    .help("Connect a phone (⌘K)")
                Menu("Device Commands", systemImage: "ellipsis") {
                    Button("Refresh Devices", systemImage: "arrow.clockwise") {
                        Task { await catalog.refresh() }
                    }
                    .disabled(catalog.isScanning)
                    OpenCastButton()
                    OpenPasswordImportButton()
                        .help("Import Apple passwords into your Google Account")
                    Divider()
                    SettingsLink {
                        Label("Settings…", systemImage: "gearshape")
                    }
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .accessibilityLabel("Device Commands")
                .help("Device commands")
            }
        }
    }

    @ViewBuilder
    private var emptyLibrary: some View {
        if !catalog.scanned {
            ProgressView("Looking for devices…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label(catalog.scanError == nil ? "No Devices Connected" : "ADB Unavailable",
                      systemImage: "cable.connector")
            } description: {
                if let scanError = catalog.scanError {
                    Text(scanError).textSelection(.enabled)
                } else {
                    Text("Plug in a phone over USB or scan the live QR code with amirror Helper.")
                }
            } actions: {
                AdaptiveGlassContainer {
                    Button("Connect Phone…") { connecting = true }
                        .adaptiveGlassButton(prominent: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var deviceList: some View {
        let devices = orderedDevices
        let reconnecting = sessions.reconnecting
        let deviceSet = Set(devices.map(\.id))
        let disconnectedIssues = sessions.issues.filter { !deviceSet.contains($0.device.id) }
        let phones = devices.filter { !$0.isEmulator }
        let emulators = devices.filter(\.isEmulator)

        return List(selection: $selection) {
            if !phones.isEmpty {
                Section("Phones and Tablets") {
                    ForEach(phones) { device in
                        deviceRow(device, reconnecting: reconnecting.contains(device.id))
                            .tag(device.id)
                    }
                }
            }

            if !emulators.isEmpty {
                Section("Emulators") {
                    ForEach(emulators) { device in
                        deviceRow(device, reconnecting: reconnecting.contains(device.id))
                            .tag(device.id)
                    }
                }
            }

            if !disconnectedIssues.isEmpty || catalog.clipboardIssue != nil || catalog.scanError != nil {
                Section("Feedback") {
                    ForEach(disconnectedIssues) { issue in
                        deviceIssueRow(issue, showName: true)
                    }
                    if let message = catalog.clipboardIssue {
                        feedbackRow(message, dismiss: { catalog.clipboardIssue = nil })
                    }
                    if let scanError = catalog.scanError {
                        Label {
                            Text(scanError).textSelection(.enabled)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                        }
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.inset)
        .onChange(of: devices.map(\.id), initial: true) { _, ids in
            if let selection, ids.contains(selection) { return }
            selection = ids.first
        }
        .onKeyPress(.return, phases: .down) { press in
            let modifiers: EventModifiers = [.shift, .control, .option, .command]
            guard press.modifiers.isDisjoint(with: modifiers),
                  let device = devices.first(where: { $0.id == selection }),
                  !reconnecting.contains(device.id), canShowMirror(device) else { return .ignored }
            sessions.showOrStart(device)
            return .handled
        }
    }

    private func deviceRow(_ device: MirrorDevice, reconnecting: Bool) -> some View {
        let active = sessions.active.contains(device.id)
        let recording = sessions.recording.contains(device.id)
        let issues = sessions.issues.filter { $0.device.id == device.id }
        let symbol = device.isEmulator ? "macwindow" : "smartphone"
        let dotColor: Color = if recording {
            .red
        } else if reconnecting {
            .orange
        } else if active || device.online {
            .green
        } else {
            .secondary
        }
        let statusText: String = if recording {
            "Recording"
        } else if reconnecting {
            "Reconnecting…"
        } else if active {
            "Mirroring"
        } else {
            device.detail
        }

        return VStack(alignment: .leading, spacing: AppleDesignTokens.space6) {
            HStack(spacing: AppleDesignTokens.space10) {
                Image(systemName: symbol)
                    .font(.title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(device.online && !reconnecting ? .primary : .secondary)
                    .frame(width: AppleDesignTokens.rowIconSize, height: AppleDesignTokens.rowIconSize)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                    Text(device.name)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                        .help(device.name)
                    HStack(spacing: AppleDesignTokens.space6) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: AppleDesignTokens.statusDotSize, height: AppleDesignTokens.statusDotSize)
                            .accessibilityHidden(true)
                        Text(statusText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if reconnecting {
                    HStack(spacing: AppleDesignTokens.space6) {
                        Button("Retry") { sessions.retryReconnect(device.id) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Button("Cancel", role: .cancel) { sessions.stop(device.id) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                } else if active || device.online {
                    HStack(spacing: AppleDesignTokens.space6) {
                        if active {
                            Button("Show") {
                                selection = device.id
                                sessions.showOrStart(device)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!canShowMirror(device))
                        } else {
                            Button("Mirror") {
                                selection = device.id
                                sessions.showOrStart(device)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(!canShowMirror(device))
                        }
                        DeviceActions(device: device, sessions: sessions,
                                      connected: device.online && catalog.scanError == nil)
                    }
                }
            }
            ForEach(issues) { issue in
                deviceIssueRow(issue, showName: false)
            }
        }
        .padding(.vertical, AppleDesignTokens.rowVerticalPadding)
    }

    private func deviceIssueRow(_ issue: MirrorIssue, showName: Bool) -> some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
            if showName { Text(issue.device.name).font(.headline) }
            feedbackRow(issue.message, dismiss: { sessions.dismissIssue(issue.id) })
            if let file = issue.recoveryFile {
                Button("Show Recovery File in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func feedbackRow(_ message: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: AppleDesignTokens.space6) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Dismiss", action: dismiss)
                .buttonStyle(.borderless)
                .controlSize(.small)
        }
    }

    private func canShowMirror(_ device: MirrorDevice) -> Bool {
        sessions.active.contains(device.id) || (device.online && catalog.scanError == nil)
    }
}

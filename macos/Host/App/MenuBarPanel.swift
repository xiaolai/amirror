import AppKit
import SwiftUI

@MainActor
struct MenuBarPanel: View {
    let sessions: MirrorSessions
    let catalog: DeviceCatalog
    let updates: AppUpdates
    var clipboardStatus: String? = nil
    let quit: () -> Void
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppTerminationPreferences.keepRunningInMenuBarKey) private var keepRunningInMenuBar = false

    private var onlineDevices: [MirrorDevice] { catalog.devices.filter(\.online) }
    private var reconnectingDevices: [MirrorDevice] { sessions.waitingDevices }

    var body: some View {
        VStack(alignment: .leading, spacing: MirrorMetrics.menuBarSpacing) {
            headerSection
            Divider()
            devicesSection

            if let clipboardStatus {
                HStack(spacing: MirrorMetrics.menuBarRowSpacing) {
                    Image(systemName: "doc.on.clipboard")
                        .foregroundStyle(.secondary)
                    Text(clipboardStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, MirrorMetrics.menuBarRowPadding)
            }

            if !sessions.issues.isEmpty || catalog.clipboardIssue != nil {
                Divider()
                issuesSection
            }

            Divider()
            footerSection
        }
        .padding(MirrorMetrics.menuBarPadding)
        .frame(width: MirrorMetrics.menuBarWidth)
    }

    private var headerSection: some View {
        HStack(spacing: MirrorMetrics.menuBarRowSpacing) {
            Label("amirror", systemImage: "rectangle.on.rectangle")
                .font(.headline)
            Spacer()
            Text(statusSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                Task { await catalog.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .disabled(catalog.isScanning)
            .help("Refresh devices")
            .accessibilityLabel("Refresh devices")
        }
    }

    private var statusSummary: String {
        if !sessions.active.isEmpty {
            return "\(sessions.active.count) mirroring"
        }
        if !reconnectingDevices.isEmpty {
            return "Reconnecting…"
        }
        if onlineDevices.isEmpty {
            return catalog.scanned ? "No devices" : "Scanning…"
        }
        return "\(onlineDevices.count) ready"
    }

    @ViewBuilder
    private var devicesSection: some View {
        if let error = catalog.scanError {
            VStack(alignment: .leading, spacing: MirrorMetrics.menuBarRowSpacing) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry Scan") {
                    Task { await catalog.refresh() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } else if onlineDevices.isEmpty && reconnectingDevices.isEmpty {
            VStack(alignment: .leading, spacing: MirrorMetrics.menuBarRowSpacing) {
                Text(catalog.scanned ? "No phones connected yet." : "Looking for connected phones…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Connect Phone…", systemImage: "qrcode.viewfinder") {
                    openConnectPhone()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: MirrorMetrics.menuBarRowSpacing) {
                ForEach(reconnectingDevices) { device in
                    deviceRow(device, reconnecting: true)
                }
                ForEach(onlineDevices.filter { !sessions.reconnecting.contains($0.id) }) { device in
                    deviceRow(device, reconnecting: false)
                }
            }
        }
    }

    private func deviceRow(_ device: MirrorDevice, reconnecting: Bool) -> some View {
        let active = sessions.active.contains(device.id)
        let recording = sessions.recording.contains(device.id)
        let name = catalog.menuName(for: device)
        let subtitle: String = if reconnecting {
            "Reconnecting…"
        } else if recording {
            "Recording"
        } else if active {
            "Mirroring"
        } else {
            device.detail
        }

        return HStack(spacing: MirrorMetrics.menuBarRowSpacing) {
            Image(systemName: device.isEmulator ? "macwindow" : "smartphone")
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(reconnecting ? Color.secondary : Color.accentColor)
            VStack(alignment: .leading) {
                Text(name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if reconnecting {
                Button("Retry") { sessions.retryReconnect(device.id) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("Cancel", role: .cancel) { sessions.stop(device.id) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else if active {
                Button("Show") {
                    sessions.showOrStart(device)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Button("Mirror") {
                    sessions.showOrStart(device)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.vertical, MirrorMetrics.labelSpacing)
    }

    private var issuesSection: some View {
        VStack(alignment: .leading, spacing: MirrorMetrics.menuBarRowSpacing) {
            ForEach(sessions.issues) { issue in
                VStack(alignment: .leading, spacing: MirrorMetrics.labelSpacing) {
                    HStack(alignment: .top, spacing: MirrorMetrics.menuBarRowSpacing) {
                        Label("\(issue.device.name): \(issue.message)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Dismiss") { sessions.dismissIssue(issue.id) }
                            .buttonStyle(.borderless)
                            .controlSize(.mini)
                    }
                    if let file = issue.recoveryFile {
                        Button("Show Recovery File in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([file])
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
            if let clipboardIssue = catalog.clipboardIssue {
                HStack(alignment: .top, spacing: MirrorMetrics.menuBarRowSpacing) {
                    Label(clipboardIssue, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss") { catalog.clipboardIssue = nil }
                        .buttonStyle(.borderless)
                        .controlSize(.mini)
                }
            }
        }
    }

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: MirrorMetrics.menuBarRowSpacing) {
            HStack(spacing: MirrorMetrics.menuBarRowSpacing) {
                Button("Connect Phone…", systemImage: "plus") { openConnectPhone() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Devices", systemImage: "macwindow") {
                    NSApp.activate()
                    openWindow(id: "devices")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                SettingsLink {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Settings (⌘,)")
                .accessibilityLabel("Settings")
                Spacer()
            }

            if let title = updates.homebrewMenuTitle {
                Button(title, action: updates.showAvailableRelease)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else if let release = updates.release {
                Button("Version \(release.version) Available…", action: updates.showAvailableRelease)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else if updates.updateWaitingForRelaunch {
                Button("Resume Update…", action: updates.resumeUpdate)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            Toggle("Keep Running in Menu Bar", isOn: $keepRunningInMenuBar)
                .font(.callout)

            HStack {
                Button("Check for Updates…", action: updates.checkManually)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                Spacer()
                Button("Quit amirror", action: quit)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
        }
    }

    private func openConnectPhone() {
        NSApp.activate()
        catalog.presentConnectSheet = true
        openWindow(id: "devices")
    }
}

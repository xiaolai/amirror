import SwiftUI

struct MenuBarPanelView: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space12) {
            HStack {
                Text("aMirror")
                    .font(.headline)
                Spacer()
                let readyCount = state.devices.filter(\.online).count
                Text(readyCount == 0 ? "Idle" : "\(readyCount) ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if state.devices.isEmpty {
                Text(state.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    ForEach(state.devices) { device in
                        deviceRow(device)
                    }
                    if state.statusMessage.localizedCaseInsensitiveContains("fail")
                        || state.statusMessage.localizedCaseInsensitiveContains("cannot")
                        || state.statusMessage.localizedCaseInsensitiveContains("unavailable")
                        || state.statusMessage.localizedCaseInsensitiveContains("error") {
                        Text(state.statusMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            if !state.updateStatusSummary.isEmpty {
                Text(state.updateStatusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                HStack(spacing: AppleDesignTokens.space8) {
                    Button("Open Hub") {
                        state.openHubWindow()
                    }
                    .adaptiveGlassButton()

                    Button("\(SpinaStrings.tr("action_pair_helper"))…") {
                        state.activeSheet = .cast
                        state.openHubWindow()
                    }
                    .adaptiveGlassButton()

                    Button {
                        state.activeSheet = .wireless
                        state.openHubWindow()
                    } label: {
                        Image(systemName: "wifi")
                            .frame(
                                width: AppleDesignTokens.iconButtonTarget,
                                height: AppleDesignTokens.iconButtonTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Connect via Wi-Fi (⇧⌘W)")
                    .accessibilityLabel("Connect Wi-Fi")

                    Spacer(minLength: 0)

                    Button {
                        state.refreshDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .frame(
                                width: AppleDesignTokens.iconButtonTarget,
                                height: AppleDesignTokens.iconButtonTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh devices")
                    .accessibilityLabel(SpinaStrings.tr("action_refresh"))
                }

                HStack(spacing: AppleDesignTokens.space8) {
                    Button {
                        state.openSettingsWindow()
                    } label: {
                        Image(systemName: "gearshape")
                            .frame(
                                width: AppleDesignTokens.iconButtonTarget,
                                height: AppleDesignTokens.iconButtonTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("\(SpinaStrings.tr("nav_settings"))… (⌘,)")
                    .accessibilityLabel(SpinaStrings.tr("nav_settings"))

                    Button {
                        state.checkForUpdates()
                    } label: {
                        Image(systemName: "arrow.down.circle")
                            .frame(
                                width: AppleDesignTokens.iconButtonTarget,
                                height: AppleDesignTokens.iconButtonTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Check for Updates…")
                    .accessibilityLabel("Check for Updates")

                    Spacer(minLength: 0)

                    Button {
                        NSApp.terminate(nil)
                    } label: {
                        Image(systemName: "power")
                            .foregroundStyle(Color.red)
                            .frame(
                                width: AppleDesignTokens.iconButtonTarget,
                                height: AppleDesignTokens.iconButtonTarget
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help("Quit aMirror (⌘Q)")
                    .accessibilityLabel("Quit aMirror")
                }
            }
        }
        .padding(AppleDesignTokens.space12)
        .frame(width: AppleDesignTokens.menuBarPanelWidth)
    }

    private func deviceRow(_ device: AndroidDeviceRow) -> some View {
        let isActive = state.isDeviceMirroring(device)
        let isRecording = state.isDeviceRecording(device)
        let symbol = device.isEmulator ? "macwindow" : "smartphone"
        let dotColor: Color = if isRecording {
            .red
        } else if isActive || device.online {
            .green
        } else {
            .secondary
        }
        let statusText: String = if isRecording {
            "Recording"
        } else if isActive {
            "Mirroring"
        } else {
            device.transportLabel
        }

        return HStack(spacing: AppleDesignTokens.space4) {
            Button {
                state.handleMenuBarMirrorTap(device)
            } label: {
                HStack(spacing: AppleDesignTokens.space8) {
                    Image(systemName: symbol)
                        .foregroundStyle(device.online || isActive ? Color.accentColor : Color.secondary)
                        .accessibilityHidden(true)
                    Text(device.displayName)
                        .lineLimit(1)
                    Spacer(minLength: AppleDesignTokens.space8)
                    HStack(spacing: AppleDesignTokens.space4) {
                        if isRecording || isActive {
                            Circle()
                                .fill(dotColor)
                                .frame(
                                    width: AppleDesignTokens.statusDotSize,
                                    height: AppleDesignTokens.statusDotSize
                                )
                                .accessibilityHidden(true)
                        }
                        Text(statusText)
                            .font(.caption)
                            .foregroundStyle(isRecording ? .red : (isActive ? .green : .secondary))
                        if let battery = state.batteryInfo(for: device) {
                            HStack(spacing: AppleDesignTokens.batteryBadgeSpacing) {
                                Image(systemName: battery.symbolName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                                Text("\(battery.percentage)%")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(battery.accessibilitySummary)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!device.online && !isActive)

            if device.online {
                Button {
                    state.handleMenuBarCameraTap(device)
                } label: {
                    Image(systemName: "video")
                        .foregroundStyle(Color.secondary)
                        .frame(
                            width: AppleDesignTokens.iconButtonTarget,
                            height: AppleDesignTokens.iconButtonTarget
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help("\(SpinaStrings.tr("action_open_camera")) (⇧⌘V)")
                .accessibilityLabel("\(SpinaStrings.tr("action_open_camera")) for \(device.displayName)")
            }

            if isActive {
                Button {
                    state.toggleRecording(for: device)
                } label: {
                    Image(systemName: isRecording ? "stop.circle.fill" : "record.circle")
                        .foregroundStyle(isRecording ? Color.red : Color.secondary)
                        .frame(
                            width: AppleDesignTokens.iconButtonTarget,
                            height: AppleDesignTokens.iconButtonTarget
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(isRecording ? "Stop Recording" : "Record Screen")
                .accessibilityLabel(isRecording ? "Stop Recording \(device.displayName)" : "Record \(device.displayName)")
            }
        }
    }
}

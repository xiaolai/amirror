import SwiftUI

struct HubWindowView: View {
    @Bindable var state: AppState

    var body: some View {
        NavigationSplitView {
            List(state.devices, selection: $state.selectedDeviceId) { device in
                HStack(spacing: AppleDesignTokens.space12) {
                    Circle()
                        .fill(device.online ? Color.green : Color.secondary)
                        .frame(
                            width: AppleDesignTokens.statusDotSize,
                            height: AppleDesignTokens.statusDotSize
                        )
                    VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                        Text(device.displayName)
                            .font(.headline)
                        Text(device.transportLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, AppleDesignTokens.space4)
                .tag(device.id)
            }
            .overlay {
                if state.devices.isEmpty {
                    VStack(spacing: AppleDesignTokens.space8) {
                        Image(systemName: "cable.connector")
                            .foregroundStyle(.secondary)
                        Text("No Devices")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(AppleDesignTokens.space16)
                }
            }
            .navigationSplitViewColumnWidth(
                min: AppleDesignTokens.sidebarMinWidth,
                ideal: AppleDesignTokens.sidebarIdealWidth,
                max: AppleDesignTokens.sidebarMaxWidth
            )
            .navigationTitle("Devices")
        } detail: {
            if let device = state.selectedDevice {
                VStack(spacing: AppleDesignTokens.space16) {
                    Image(systemName: "smartphone")
                        .font(.system(size: AppleDesignTokens.heroIconSize))
                        .foregroundStyle(.tint)
                    Text(device.displayName)
                        .font(.title2)
                    Text("\(device.transportLabel) • \(device.resolution)")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    HStack(spacing: AppleDesignTokens.space10) {
                        Button {
                            state.startMirroring(device)
                        } label: {
                            Label("Start Mirroring", systemImage: "rectangle.on.rectangle")
                        }
                        .adaptiveGlassButton(prominent: true)
                        .disabled(!device.online)
                        Button {
                            state.showCastSheet = true
                        } label: {
                            Label("Pair Helper", systemImage: "qrcode")
                        }
                        .adaptiveGlassButton()
                        Button {
                            state.showFilesSheet = true
                        } label: {
                            Label("Files", systemImage: "folder")
                        }
                        .adaptiveGlassButton()
                        Button {
                            state.showAppsSheet = true
                        } label: {
                            Label("Apps", systemImage: "square.grid.2x2")
                        }
                        .adaptiveGlassButton()
                    }
                    Text(state.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(AppleDesignTokens.space24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppleDesignTokens.windowBackground)
            } else {
                ContentUnavailableView {
                    Label("No Device Selected", systemImage: "rectangle.on.rectangle")
                } description: {
                    Text(state.statusMessage)
                } actions: {
                    HStack(spacing: AppleDesignTokens.space10) {
                        Button("Refresh") {
                            state.refreshDevices()
                        }
                        .adaptiveGlassButton()
                        Button("Pair Helper") {
                            state.showCastSheet = true
                        }
                        .adaptiveGlassButton()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppleDesignTokens.windowBackground)
            }
        }
        .inspector(isPresented: $state.showInspector) {
            DeviceInspectorView(state: state)
                .inspectorColumnWidth(
                    min: AppleDesignTokens.inspectorMinWidth,
                    ideal: AppleDesignTokens.inspectorIdealWidth,
                    max: AppleDesignTokens.inspectorMaxWidth
                )
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    state.refreshDevices()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    state.showInspector.toggle()
                } label: {
                    Label("Inspector", systemImage: "sidebar.right")
                }
            }
        }
        .sheet(isPresented: $state.showCastSheet) {
            CastPairingSheet(state: state)
        }
        .sheet(isPresented: $state.showFilesSheet) {
            FilesTransferSheet(state: state)
        }
        .sheet(isPresented: $state.showAppsSheet) {
            AppLauncherSheet(state: state)
        }
        .frame(
            minWidth: AppleDesignTokens.hubMinWidth,
            idealWidth: AppleDesignTokens.hubIdealWidth,
            minHeight: AppleDesignTokens.hubMinHeight,
            idealHeight: AppleDesignTokens.hubIdealHeight
        )
    }
}

private struct DeviceInspectorView: View {
    @Bindable var state: AppState

    var body: some View {
        Form {
            Section("Runtime") {
                LabeledContent("Engine", value: state.coreStatus)
                LabeledContent("Video Quality", value: state.videoQuality)
                LabeledContent("Frame Rate", value: "\(state.targetFps) fps")
                    .monospacedDigit()
                LabeledContent("Audio", value: state.audioEnabled ? "Enabled" : "Off")
                LabeledContent("Input Mode", value: state.directHidKeyMode ? "Direct HID" : "IME")
                LabeledContent("Clipboard", value: clipboardLabel)
                if !state.clipboardAgentAvailable && state.clipboardSyncMode != "off" {
                    Text("ClipboardAgent absent: stock scrcpy auto-sync paused for privacy.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                LabeledContent("Notifications", value: state.notificationsEnabled ? "On" : "Off")
                LabeledContent("Updates", value: updateShortLabel)
                    .help(state.updateStatusSummary)
            }
            if let device = state.selectedDevice {
                Section("Selected Device") {
                    LabeledContent("Serial", value: device.serial)
                    LabeledContent("Connection", value: device.transportLabel)
                    LabeledContent("Resolution", value: device.resolution)
                        .monospacedDigit()
                }
            }
        }
        .formStyle(.grouped)
    }

    private var clipboardLabel: String {
        switch state.clipboardSyncMode {
        case "textOnly": "Text Only"
        case "textAndImages": "Text & Images"
        default: "Off"
        }
    }

    private var updateShortLabel: String {
        switch state.updateManager.channel {
        case .homebrewCask: "Homebrew Cask"
        case .sparkleEmbedded: "Sparkle Active"
        case .localBuild: "Local (No Sparkle)"
        }
    }
}

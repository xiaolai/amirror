import SwiftUI

struct HubWindowView: View {
    @Bindable var state: AppState

    var body: some View {
        Group {
            if state.devices.isEmpty {
                emptyLibrary
            } else {
                deviceList
            }
        }
        .frame(
            minWidth: AppleDesignTokens.hubMinWidth,
            idealWidth: AppleDesignTokens.hubIdealWidth,
            maxWidth: .infinity,
            minHeight: AppleDesignTokens.hubMinHeight,
            idealHeight: AppleDesignTokens.hubIdealHeight,
            maxHeight: .infinity
        )
        .overlay(alignment: .bottom) {
            if let notice = activeNoticeBanner {
                HStack(spacing: AppleDesignTokens.space8) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(notice)
                        .font(.callout)
                        .lineLimit(2)
                    Button("Dismiss") {
                        state.dismissNoticeBanner()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                .padding(.horizontal, AppleDesignTokens.space12)
                .padding(.vertical, AppleDesignTokens.space8)
                .adaptiveGlass(in: Capsule())
                .padding(.horizontal, AppleDesignTokens.space16)
                .padding(.bottom, AppleDesignTokens.space12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Pair Helper…", systemImage: "plus") {
                    state.activeSheet = .cast
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("k", modifiers: .command)
                .help("Pair Android Helper (⌘K)")
                .accessibilityLabel("Pair Helper")

                Button("Refresh", systemImage: "arrow.clockwise") {
                    state.refreshDevices()
                }
                .labelStyle(.iconOnly)
                .help("Refresh devices")
                .accessibilityLabel("Refresh")

                Menu("Commands", systemImage: "ellipsis") {
                    Button("Files…", systemImage: "folder") {
                        state.activeSheet = .files
                    }
                    .keyboardShortcut("f", modifiers: [.command, .shift])

                    Button("Apps…", systemImage: "square.grid.2x2") {
                        state.activeSheet = .apps
                    }
                    .keyboardShortcut("a", modifiers: [.command, .shift])

                    Section {
                        Button("Check for Updates…", systemImage: "arrow.down.circle") {
                            state.checkForUpdates()
                        }
                        SettingsLink {
                            Label("Settings…", systemImage: "gearshape")
                        }
                    }
                }
                .labelStyle(.iconOnly)
                .menuIndicator(.hidden)
                .help("Device & App Commands")
                .accessibilityLabel("Commands")
            }
        }
        .sheet(item: $state.activeSheet) { sheet in
            Group {
                switch sheet {
                case .cast:
                    CastPairingSheet(state: state)
                case .files:
                    FilesTransferSheet(state: state)
                case .apps:
                    AppLauncherSheet(state: state)
                }
            }
            .frame(
                minWidth: AppleDesignTokens.sheetMinWidth,
                idealWidth: AppleDesignTokens.sheetIdealWidth,
                minHeight: AppleDesignTokens.sheetMinHeight,
                idealHeight: AppleDesignTokens.sheetIdealHeight
            )
        }
    }

    private var activeNoticeBanner: String? {
        guard let notice = state.noticeBannerMessage, !notice.isEmpty else { return nil }
        if state.devices.isEmpty && notice == state.scanErrorMessage {
            return nil
        }
        return notice
    }

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label(
                state.scanErrorMessage == nil ? "No Devices Connected" : "ADB Unavailable",
                systemImage: "cable.connector"
            )
        } description: {
            Text(state.statusMessage)
                .textSelection(.enabled)
        } actions: {
            AdaptiveGlassContainer {
                HStack(spacing: AppleDesignTokens.space10) {
                    Button("Pair Helper…") {
                        state.activeSheet = .cast
                    }
                    .adaptiveGlassButton(prominent: true)

                    Button("Refresh") {
                        state.refreshDevices()
                    }
                    .adaptiveGlassButton()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var deviceList: some View {
        let phones = state.devices.filter { !$0.isEmulator }
        let emulators = state.devices.filter(\.isEmulator)

        return List(selection: $state.selectedDeviceId) {
            if emulators.isEmpty {
                ForEach(state.devices) { device in
                    deviceRow(device)
                        .tag(device.id)
                }
            } else {
                if !phones.isEmpty {
                    Section("Phones and Tablets") {
                        ForEach(phones) { device in
                            deviceRow(device)
                                .tag(device.id)
                        }
                    }
                }
                Section("Emulators") {
                    ForEach(emulators) { device in
                        deviceRow(device)
                            .tag(device.id)
                    }
                }
            }
        }
        .listStyle(.inset)
        .onKeyPress(.return, phases: .down) { press in
            let modifiers: EventModifiers = [.shift, .control, .option, .command]
            guard press.modifiers.isDisjoint(with: modifiers),
                  let device = state.selectedDevice,
                  device.online || state.isDeviceMirroring(device) else {
                return .ignored
            }
            state.showOrStartMirroring(device)
            return .handled
        }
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
        } else if device.online {
            device.transportLabel
        } else {
            device.transportLabel
        }

        return HStack(spacing: AppleDesignTokens.space10) {
            Image(systemName: symbol)
                .font(.title3)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(device.online ? Color.accentColor : Color.secondary)
                .frame(width: AppleDesignTokens.rowIconSize, height: AppleDesignTokens.rowIconSize)
                .background(
                    RoundedRectangle(cornerRadius: AppleDesignTokens.radiusSmall, style: .continuous)
                        .fill((device.online ? Color.accentColor : Color.secondary).opacity(AppleDesignTokens.rowIconTintOpacity))
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                Text(device.displayName)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .help(device.displayName)
                HStack(spacing: AppleDesignTokens.space6) {
                    Circle()
                        .fill(dotColor)
                        .frame(
                            width: AppleDesignTokens.statusDotSize,
                            height: AppleDesignTokens.statusDotSize
                        )
                        .accessibilityHidden(true)
                    Text(statusText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: AppleDesignTokens.space6) {
                if isActive || device.online {
                    Button(isActive ? "Show" : "Mirror") {
                        state.selectedDeviceId = device.id
                        state.showOrStartMirroring(device)
                    }
                    .adaptiveGlassButton(prominent: !isActive)
                    .controlSize(.small)
                }

                Menu {
                    deviceActionMenuItems(for: device, isActive: isActive)
                } label: {
                    Label("Device actions", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                        .frame(
                            width: AppleDesignTokens.iconButtonTarget,
                            height: AppleDesignTokens.iconButtonTarget
                        )
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Device actions")
                .accessibilityLabel("Device actions")
            }
        }
        .padding(.vertical, AppleDesignTokens.rowVerticalPadding)
    }

    @ViewBuilder
    private func deviceActionMenuItems(for device: AndroidDeviceRow, isActive: Bool) -> some View {
        Button("Files…", systemImage: "folder") {
            state.selectedDeviceId = device.id
            state.activeSheet = .files
        }
        .disabled(!device.online)

        Button("Apps…", systemImage: "square.grid.2x2") {
            state.selectedDeviceId = device.id
            state.activeSheet = .apps
        }
        .disabled(!device.online)

        Section {
            Button("Send Text…", systemImage: "text.cursor") {
                state.selectedDeviceId = device.id
                state.promptSendText()
            }
            .disabled(!device.online)

            Button("Get Clipboard Content", systemImage: "doc.on.clipboard") {
                state.selectedDeviceId = device.id
                state.requestClipboardGet(for: device)
            }
            .disabled(!isActive)

            Button("Send Image Clipboard", systemImage: "photo.on.rectangle") {
                state.selectedDeviceId = device.id
                state.pushClipboardImageToSelectedDevice()
            }
            .disabled(!device.online || state.clipboardSyncMode != "textAndImages")

            Button("Screenshot", systemImage: "camera") {
                state.selectedDeviceId = device.id
                state.captureScreenshot()
            }
            .disabled(!device.online)
        }

        Section {
            Button("Reconnect", systemImage: "arrow.clockwise") {
                state.selectedDeviceId = device.id
                if device.online {
                    state.startMirroring(device)
                } else {
                    state.refreshDevices()
                }
            }

            Button("Disconnect", systemImage: "xmark.circle") {
                state.closeExistingMirrors(forSerial: device.serial)
            }
            .disabled(!state.hasMirrorWindow(device))
        }
    }
}

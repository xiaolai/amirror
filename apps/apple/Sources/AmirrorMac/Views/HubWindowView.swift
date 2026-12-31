import SwiftUI

struct HubWindowView: View {
    @Bindable var state: AppState

    private var deviceGridColumns: [GridItem] {
        [
            GridItem(
                .adaptive(
                    minimum: AppleDesignTokens.hubCardMinWidth,
                    maximum: AppleDesignTokens.hubCardMaxWidth
                ),
                spacing: AppleDesignTokens.space12
            ),
        ]
    }

    var body: some View {
        Group {
            if state.devices.isEmpty {
                emptyLibrary
            } else {
                deviceGrid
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
                Button("Connect Wi-Fi", systemImage: "wifi") {
                    state.activeSheet = .wireless
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .help("Connect via Wi-Fi (⇧⌘W)")
                .accessibilityLabel("Connect Wi-Fi")

                Button("\(SpinaStrings.tr("action_pair_helper"))…", systemImage: "plus") {
                    state.activeSheet = .cast
                }
                .labelStyle(.iconOnly)
                .keyboardShortcut("k", modifiers: .command)
                .help("Pair Android Helper (⌘K)")
                .accessibilityLabel(SpinaStrings.tr("action_pair_helper"))

                Button(SpinaStrings.tr("action_refresh"), systemImage: "arrow.clockwise") {
                    state.refreshDevices()
                }
                .labelStyle(.iconOnly)
                .help("Refresh devices")
                .accessibilityLabel(SpinaStrings.tr("action_refresh"))

                Menu("Commands", systemImage: "ellipsis") {
                    Button("Connect Wi-Fi…", systemImage: "wifi") {
                        state.activeSheet = .wireless
                    }
                    .keyboardShortcut("w", modifiers: [.command, .shift])

                    Button("Open URL on Phone…", systemImage: "safari") {
                        state.promptOpenUrlOnPhone()
                    }
                    .keyboardShortcut("u", modifiers: [.command, .shift])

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
                        Button("Settings…", systemImage: "gearshape") {
                            state.openSettingsWindow()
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
            switch sheet {
            case .cast:
                CastPairingSheet(state: state)
                    .frame(
                        minWidth: AppleDesignTokens.sheetMinWidth,
                        idealWidth: AppleDesignTokens.sheetIdealWidth,
                        minHeight: AppleDesignTokens.sheetMinHeight,
                        idealHeight: AppleDesignTokens.sheetIdealHeight
                    )
            case .wireless:
                WirelessAdbSheet(state: state)
                    .frame(
                        minWidth: AppleDesignTokens.wirelessSheetMinWidth,
                        idealWidth: AppleDesignTokens.wirelessSheetIdealWidth,
                        minHeight: AppleDesignTokens.wirelessSheetMinHeight,
                        idealHeight: AppleDesignTokens.wirelessSheetIdealHeight
                    )
            case .files:
                FilesTransferSheet(state: state)
                    .frame(
                        minWidth: AppleDesignTokens.sheetMinWidth,
                        idealWidth: AppleDesignTokens.sheetIdealWidth,
                        minHeight: AppleDesignTokens.sheetMinHeight,
                        idealHeight: AppleDesignTokens.sheetIdealHeight
                    )
            case .apps:
                AppLauncherSheet(state: state)
                    .frame(
                        minWidth: AppleDesignTokens.sheetMinWidth,
                        idealWidth: AppleDesignTokens.sheetIdealWidth,
                        minHeight: AppleDesignTokens.sheetMinHeight,
                        idealHeight: AppleDesignTokens.sheetIdealHeight
                    )
            }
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
                    Button("\(SpinaStrings.tr("action_pair_helper"))…") {
                        state.activeSheet = .cast
                    }
                    .adaptiveGlassButton(prominent: true)

                    Button("Connect Wi-Fi…") {
                        state.activeSheet = .wireless
                    }
                    .adaptiveGlassButton()

                    Button(SpinaStrings.tr("action_refresh")) {
                        state.refreshDevices()
                    }
                    .adaptiveGlassButton()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var orderedDevices: [AndroidDeviceRow] {
        let phones = state.devices.filter { !$0.isEmulator }
        let emulators = state.devices.filter(\.isEmulator)
        return emulators.isEmpty ? state.devices : (phones + emulators)
    }

    private var deviceGrid: some View {
        let phones = state.devices.filter { !$0.isEmulator }
        let emulators = state.devices.filter(\.isEmulator)

        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: AppleDesignTokens.space16) {
                    if emulators.isEmpty {
                        LazyVGrid(columns: deviceGridColumns, spacing: AppleDesignTokens.space12) {
                            ForEach(state.devices) { device in
                                deviceCard(device)
                                    .id(device.id)
                            }
                        }
                    } else {
                        if !phones.isEmpty {
                            sectionHeader("Phones and Tablets")
                            LazyVGrid(columns: deviceGridColumns, spacing: AppleDesignTokens.space12) {
                                ForEach(phones) { device in
                                    deviceCard(device)
                                        .id(device.id)
                                }
                            }
                        }
                        sectionHeader("Emulators")
                        LazyVGrid(columns: deviceGridColumns, spacing: AppleDesignTokens.space12) {
                            ForEach(emulators) { device in
                                deviceCard(device)
                                    .id(device.id)
                            }
                        }
                    }
                }
                .padding(AppleDesignTokens.space16)
            }
            .background(AppleDesignTokens.windowBackground)
            .focusable()
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: .down) { press in
                let modifiers: EventModifiers = [.shift, .control, .option, .command]
                guard press.modifiers.isDisjoint(with: modifiers), !orderedDevices.isEmpty else {
                    return .ignored
                }
                let direction: HubGridDirection = switch press.key {
                case .leftArrow: .left
                case .rightArrow: .right
                case .upArrow: .up
                case .downArrow: .down
                default: .right
                }
                if let next = LaunchRoutingPolicy.nextSelectedDeviceId(
                    current: state.selectedDeviceId,
                    devices: orderedDevices,
                    direction: direction
                ) {
                    state.selectedDeviceId = next
                    proxy.scrollTo(next, anchor: .center)
                }
                return .handled
            }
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
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.secondary)
            .padding(.horizontal, AppleDesignTokens.space4)
    }

    private func deviceCard(_ device: AndroidDeviceRow) -> some View {
        let isActive = state.isDeviceMirroring(device)
        let isRecording = state.isDeviceRecording(device)
        let isSelected = state.selectedDeviceId == device.id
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

        return VStack(alignment: .leading, spacing: AppleDesignTokens.space12) {
            HStack(spacing: AppleDesignTokens.space10) {
                Image(systemName: symbol)
                    .font(.title3)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(device.online || isActive ? Color.accentColor : Color.secondary)
                    .frame(width: AppleDesignTokens.rowIconSize, height: AppleDesignTokens.rowIconSize)
                    .background(
                        RoundedRectangle(cornerRadius: AppleDesignTokens.radiusSmall, style: .continuous)
                            .fill((device.online || isActive ? Color.accentColor : Color.secondary).opacity(AppleDesignTokens.rowIconTintOpacity))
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
                        if let battery = state.batteryInfo(for: device) {
                            HStack(spacing: AppleDesignTokens.batteryBadgeSpacing) {
                                Image(systemName: battery.symbolName)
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
                .frame(maxWidth: .infinity, alignment: .leading)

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

            HStack(spacing: AppleDesignTokens.space8) {
                Text(device.serial)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: AppleDesignTokens.space8)

                if isActive || device.online {
                    HStack(spacing: AppleDesignTokens.space8) {
                        if device.online {
                            Button {
                                state.selectedDeviceId = device.id
                                state.showOrStartCameraMirroring(device)
                            } label: {
                                Label("Camera", systemImage: "video")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help("Open Phone Camera (⇧⌘V)")
                            .accessibilityLabel("Open Phone Camera for \(device.displayName)")
                        }

                        Button(isActive ? "Show" : "Mirror") {
                            state.selectedDeviceId = device.id
                            state.showOrStartMirroring(device)
                        }
                        .adaptiveGlassButton(prominent: !isActive)
                        .controlSize(.small)
                    }
                }
            }
            .frame(minHeight: AppleDesignTokens.controlHeight)
        }
        .padding(AppleDesignTokens.hubCardPadding)
        .background(
            RoundedRectangle(cornerRadius: AppleDesignTokens.radiusMedium, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(AppleDesignTokens.rowIconTintOpacity) : AppleDesignTokens.controlBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: AppleDesignTokens.radiusMedium, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.accentColor : AppleDesignTokens.separatorColor,
                    lineWidth: AppleDesignTokens.cardBorderWidth
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: AppleDesignTokens.radiusMedium, style: .continuous))
        .onTapGesture(count: 2) {
            state.selectedDeviceId = device.id
            if device.online || isActive {
                state.showOrStartMirroring(device)
            }
        }
        .onTapGesture(count: 1) {
            state.selectedDeviceId = device.id
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(device.displayName), \(statusText)")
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

        Button(SpinaStrings.tr("action_open_camera"), systemImage: "video") {
            state.selectedDeviceId = device.id
            state.showOrStartCameraMirroring(device)
        }
        .disabled(!device.online)

        Section {
            Button("\(SpinaStrings.tr("action_send_text"))…", systemImage: "text.cursor") {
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
            Button(SpinaStrings.tr("action_reconnect"), systemImage: "arrow.clockwise") {
                state.selectedDeviceId = device.id
                if device.online {
                    state.startMirroring(device)
                } else {
                    state.refreshDevices()
                }
            }

            Button(SpinaStrings.tr("action_disconnect"), systemImage: "xmark.circle") {
                state.closeExistingMirrors(forSerial: device.serial)
            }
            .disabled(!state.hasMirrorWindow(device))
        }
    }
}

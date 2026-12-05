import SwiftUI

struct DevicePicker: View {
    let sessions: MirrorSessions
    let catalog: DeviceCatalog
    @State private var selection: String?
    @State private var connecting = false

    var body: some View {
        Group {
            if catalog.devices.isEmpty && sessions.waitingDevices.isEmpty {
                emptyLibrary
            } else {
                library
            }
        }
        .frame(minWidth: DeviceLibraryMetrics.minimumWidth, minHeight: DeviceLibraryMetrics.minimumHeight)
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $connecting) {
            ConnectView { Task { await catalog.refresh() } }
        }
        .toolbar {
            ToolbarItem {
                OpenPasswordImportButton()
                    .labelStyle(.iconOnly)
                    .accessibilityLabel("Import passwords")
                    .help("Import Apple passwords into your Google Account")
            }
            ToolbarItem {
                connectButton(help: "Connect a device (⌘K)")
                    .keyboardShortcut("k")
            }
            ToolbarItem(placement: .primaryAction) {
                actionButton("Refresh devices", symbol: "arrow.clockwise", help: "Refresh devices (⌘R)") {
                    Task { await catalog.refresh() }
                }
                .keyboardShortcut("r")
                .disabled(catalog.isScanning)
            }
        }
    }

    @ViewBuilder
    private var emptyLibrary: some View {
        if !catalog.scanned {
            ProgressView("Looking for devices…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { geometry in
                ScrollView {
                    ContentUnavailableView {
                        Label(catalog.scanError == nil ? "No devices connected" : "ADB unavailable",
                              systemImage: "cable.connector")
                    } description: {
                        if let scanError = catalog.scanError {
                            Text(scanError).textSelection(.enabled)
                        } else {
                            Text("Connect an Android phone with USB debugging enabled, or connect it through wireless ADB.")
                        }
                    } actions: {
                        connectButton(help: "Connect an Android device")
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
        }
    }

    private var library: some View {
        let waiting = sessions.waitingDevices
        let reconnecting = Set(waiting.map(\.id))
        let discovered = catalog.devices
        let waitingCards = waiting.map { previous in discovered.first { $0.id == previous.id } ?? previous }
        let devices = waitingCards + discovered.filter { !reconnecting.contains($0.id) }

        return List(selection: $selection) {
            deviceSection("Phones and tablets", devices.filter { !$0.isEmulator }, reconnecting: reconnecting)
            deviceSection("Emulators", devices.filter(\.isEmulator), reconnecting: reconnecting)
            if let scanError = catalog.scanError {
                Label {
                    Text(scanError).textSelection(.enabled)
                } icon: {
                    Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(DeviceLibraryMetrics.cardInset)
                .listRowSeparator(.hidden)
                .selectionDisabled()
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .onKeyPress(.return) {
            guard let device = discovered.first(where: { $0.id == selection }),
                  device.online, !reconnecting.contains(device.id), catalog.scanError == nil else { return .ignored }
            showMirror(device)
            return .handled
        }
    }

    @ViewBuilder
    private func deviceSection(_ title: LocalizedStringKey, _ devices: [MirrorDevice], reconnecting: Set<String>) -> some View {
        if !devices.isEmpty {
            Section {
                ForEach(devices) { device in
                    deviceCard(device, reconnecting: reconnecting.contains(device.id))
                        .listRowInsets(DeviceLibraryMetrics.rowInsets)
                        .listRowSeparator(.hidden)
                        .tag(device.id)
                }
            } header: {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            .listSectionSeparator(.hidden)
        }
    }

    private func deviceCard(_ device: MirrorDevice, reconnecting: Bool) -> some View {
        let active = sessions.active.contains(device.id)
        let recording = sessions.recording.contains(device.id)
        let shape = RoundedRectangle(cornerRadius: DeviceLibraryMetrics.cardRadius)

        return HStack(spacing: DeviceLibraryMetrics.cardSpacing) {
            Image(systemName: device.isEmulator ? "macwindow" : "smartphone")
                .font(.title2)
                .foregroundStyle(device.online && !reconnecting ? .secondary : .tertiary)
                .frame(width: DeviceLibraryMetrics.deviceGlyphWidth)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DeviceLibraryMetrics.labelSpacing) {
                Text(device.name)
                    .font(.headline)
                    .lineLimit(2)
                    .help(device.name)
                if !reconnecting || !device.online {
                    Text(device.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if reconnecting {
                    Text("Reconnecting…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if active {
                    Text(recording ? "Recording" : "Mirroring")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)

            if reconnecting {
                actionButton("Cancel reconnecting to \(device.name)", symbol: "xmark") {
                    sessions.stop(device.id)
                }
                .buttonStyle(.bordered)
            } else {
                if active || device.online {
                    actionButton(active ? "Show \(device.name) mirror window" : "Mirror \(device.name)",
                                 symbol: active ? "macwindow" : "rectangle.on.rectangle") {
                        selection = device.id
                        showMirror(device)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!active && catalog.scanError != nil)
                }
                if active || device.online {
                    DeviceActions(device: device, sessions: sessions)
                }
            }
        }
        .padding(DeviceLibraryMetrics.cardInset)
        .background(Color(nsColor: .controlBackgroundColor), in: shape)
        .overlay {
            if selection == device.id {
                shape.strokeBorder(.tint)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private func connectButton(help: LocalizedStringKey) -> some View {
        actionButton("Connect Device", symbol: "plus", help: help) { connecting = true }
    }

    private func actionButton(_ title: LocalizedStringKey, symbol: String, help: LocalizedStringKey? = nil,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: DeviceLibraryMetrics.actionTarget, height: DeviceLibraryMetrics.actionTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .help(help ?? title)
    }

    private func showMirror(_ device: MirrorDevice) {
        if sessions.active.contains(device.id) { sessions.focus(device.id) }
        else { sessions.start(device) }
    }
}

import SwiftUI

struct DevicePicker: View {
    let sessions: MirrorSessions
    let catalog: DeviceCatalog
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.pixelLength) private var pixelLength
    @FocusState private var libraryFocused: Bool
    @State private var selection: String?
    @State private var initializedLibraryFocus = false
    @State private var connecting = false

    var body: some View {
        Group {
            if catalog.devices.isEmpty && sessions.waitingDevices.isEmpty &&
                sessions.issues.isEmpty && catalog.clipboardIssue == nil {
                emptyLibrary
            } else {
                library
            }
        }
        .frame(minWidth: DeviceLibraryMetrics.minimumWidth, maxWidth: .infinity,
               minHeight: DeviceLibraryMetrics.minimumHeight, maxHeight: .infinity)
        .background { DeviceLibraryMetrics.surfaceColor }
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
                Button("Connect Device…", systemImage: "plus") { connecting = true }
                    .labelStyle(.iconOnly)
                    .keyboardShortcut("k")
                    .accessibilityLabel("Connect Device")
                    .help("Connect a device (⌘K)")
                Menu("Device Commands", systemImage: "ellipsis") {
                    Button("Refresh Devices", systemImage: "arrow.clockwise") {
                        Task { await catalog.refresh() }
                    }
                    .keyboardShortcut("r")
                    .disabled(catalog.isScanning)
                    .help("Refresh devices (⌘R)")
                    OpenCastButton()
                    OpenPasswordImportButton()
                        .help("Import Apple passwords into your Google Account")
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
            GeometryReader { geometry in
                ScrollView {
                    ContentUnavailableView {
                        Label(catalog.scanError == nil ? "No devices connected" : "ADB unavailable",
                              systemImage: "cable.connector")
                    } description: {
                        if let scanError = catalog.scanError {
                            Text(scanError).textSelection(.enabled)
                        } else {
                            Text("Connect an Android phone with amirror Helper, USB debugging, or wireless ADB.")
                        }
                    } actions: {
                        Button("Connect Phone…") { connecting = true }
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
        let deviceSet = Set(devices.map(\.id))
        let disconnectedIssues = sessions.issues.filter { !deviceSet.contains($0.device.id) }
        let phones = devices.filter { !$0.isEmulator }
        let emulators = devices.filter(\.isEmulator)
        let deviceIDs = phones.map(\.id) + emulators.map(\.id)
        // AppKit can attach numeric-keypad and function flags to plain arrow keys.
        let shortcutModifiers: EventModifiers = [.shift, .control, .option, .command]

        return ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: DeviceLibraryMetrics.rowSpacing) {
                    if !phones.isEmpty { deviceHeading("Phones and tablets") }
                    ForEach(phones) { device in
                        deviceCard(device, reconnecting: reconnecting.contains(device.id))
                    }
                    if !emulators.isEmpty {
                        deviceHeading("Emulators")
                            .padding(.top, phones.isEmpty ? 0 : DeviceLibraryMetrics.sectionSpacing)
                    }
                    ForEach(emulators) { device in
                        deviceCard(device, reconnecting: reconnecting.contains(device.id))
                    }
                    ForEach(disconnectedIssues) { issue in
                        deviceIssue(issue, showName: true)
                    }
                    if let message = catalog.clipboardIssue {
                        feedback(message, dismiss: { catalog.clipboardIssue = nil })
                    }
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
                    }
                }
                .padding(DeviceLibraryMetrics.canvasInset)
                // Give card selection its own focus target inside the native scroll view.
                .focusable(interactions: .edit)
                .focused($libraryFocused)
                .focusEffectDisabled()
                .onKeyPress(keys: [.upArrow, .downArrow], phases: [.down, .repeat]) { press in
                    guard libraryFocused, press.modifiers.isDisjoint(with: shortcutModifiers),
                          !deviceIDs.isEmpty else { return .ignored }
                    let forward = press.key == .downArrow
                    if let selection, let current = deviceIDs.firstIndex(of: selection) {
                        let next = current + (forward ? 1 : -1)
                        if deviceIDs.indices.contains(next) { self.selection = deviceIDs[next] }
                    } else {
                        selection = forward ? deviceIDs.first : deviceIDs.last
                    }
                    return .handled
                }
                .onKeyPress(.return, phases: .down) { press in
                    guard libraryFocused, press.modifiers.isDisjoint(with: shortcutModifiers),
                          let device = devices.first(where: { $0.id == selection }),
                          !reconnecting.contains(device.id), canShowMirror(device) else { return .ignored }
                    sessions.showOrStart(device)
                    return .handled
                }
            }
            .scrollContentBackground(.hidden)
            .defaultFocus($libraryFocused, true)
            .task(id: deviceIDs.isEmpty) {
                guard !initializedLibraryFocus, !deviceIDs.isEmpty else { return }
                // The list is inserted after asynchronous discovery, after the window’s initial focus pass.
                await Task.yield()
                guard !Task.isCancelled else { return }
                libraryFocused = true
                initializedLibraryFocus = true
            }
            .onChange(of: deviceIDs, initial: true) {
                if let selection, deviceIDs.contains(selection) { return }
                selection = deviceIDs.first
            }
            .onChange(of: selection) {
                if let selection { scroll.scrollTo(selection) }
            }
        }
    }

    private func deviceHeading(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, alignment: .center)
            .accessibilityAddTraits(.isHeader)
    }

    private func deviceCard(_ device: MirrorDevice, reconnecting: Bool) -> some View {
        let active = sessions.active.contains(device.id)
        let recording = sessions.recording.contains(device.id)
        let shape = RoundedRectangle(cornerRadius: DeviceLibraryMetrics.cardRadius)
        let selected = selection == device.id
        let focused = selected && libraryFocused && appearsActive
        let borderColor = catalog.cardBorders[device.id]?.color ?? Color.secondary
        // Keep idle borders at least one pixel wide and reduce opacity to preserve their weight.
        let idleBorderWidth = max(DeviceLibraryMetrics.cardStroke, pixelLength)
        let borderWidth = focused ? DeviceLibraryMetrics.focusedCardStroke : idleBorderWidth
        let borderOpacity = focused ? 1 : Double(DeviceLibraryMetrics.cardStroke / idleBorderWidth)
        let issues = sessions.issues.filter { $0.device.id == device.id }
        let deviceSymbol = device.isEmulator ? "macwindow" : "smartphone"

        return VStack(alignment: .leading, spacing: DeviceLibraryMetrics.cardSpacing) {
            HStack(spacing: DeviceLibraryMetrics.cardSpacing) {
                Image(systemName: selected ? "checkmark.circle.fill" : deviceSymbol)
                    .font(.title3.weight(.medium))
                    .foregroundStyle(device.online && !reconnecting ? Color.accentColor : Color.secondary)
                    .frame(width: DeviceLibraryMetrics.glyphTarget, height: DeviceLibraryMetrics.glyphTarget)
                    .background(Color.accentColor.opacity(DeviceLibraryMetrics.glyphTint),
                                in: RoundedRectangle(cornerRadius: DeviceLibraryMetrics.glyphRadius))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: DeviceLibraryMetrics.labelSpacing) {
                    Text(device.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                        .help(device.name)
                    if !reconnecting || !device.online {
                        Text(device.detail)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    if reconnecting {
                        Text("Reconnecting…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else if active {
                        Text(recording ? "Recording" : "Mirroring")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityAction(named: Text("Select Device")) { selectDevice(device.id) }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)

                if reconnecting {
                    actionButton("Cancel reconnecting to \(device.name)", symbol: "xmark") {
                        sessions.stop(device.id)
                    }
                    .buttonStyle(.bordered)
                } else if active || device.online {
                    HStack(spacing: DeviceLibraryMetrics.actionSpacing) {
                        actionButton(active ? "Show \(device.name) mirror window" : "Mirror \(device.name)",
                                     symbol: active ? "macwindow" : "rectangle.on.rectangle") {
                            selection = device.id
                            sessions.showOrStart(device)
                        }
                        .buttonStyle(.bordered)
                        .tint(.accentColor)
                        .disabled(!canShowMirror(device))
                        DeviceActions(device: device, sessions: sessions, connected: device.online && catalog.scanError == nil)
                    }
                    .fixedSize()
                }
            }
            ForEach(issues) { issue in
                deviceIssue(issue, showName: false)
            }
        }
        .padding(DeviceLibraryMetrics.cardInset)
        .background {
            shape.fill(DeviceLibraryMetrics.surfaceColor)
                .shadow(color: .black.opacity(DeviceLibraryMetrics.cardShadowOpacity),
                        radius: DeviceLibraryMetrics.cardShadowRadius, y: DeviceLibraryMetrics.cardShadowOffset)
        }
        .overlay {
            shape.strokeBorder(borderColor.opacity(borderOpacity), lineWidth: borderWidth)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .contentShape(shape)
        .onTapGesture { selectDevice(device.id) }
        .id(device.id)
    }

    private func deviceIssue(_ issue: MirrorIssue, showName: Bool) -> some View {
        VStack(alignment: .leading, spacing: DeviceLibraryMetrics.labelSpacing) {
            if showName { Text(issue.device.name).font(.headline) }
            feedback(issue.message, dismiss: { sessions.dismissIssue(issue.id) })
            if let file = issue.recoveryFile {
                Button("Show Recovery File in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func feedback(_ message: String, dismiss: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: DeviceLibraryMetrics.labelSpacing) {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            actionButton("Dismiss Feedback", symbol: "xmark", action: dismiss)
                .buttonStyle(.borderless)
        }
    }

    private func selectDevice(_ id: String) {
        selection = id
        libraryFocused = true
    }

    private func actionButton(_ title: LocalizedStringKey, symbol: String,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .labelStyle(.iconOnly)
                .frame(width: DeviceLibraryMetrics.actionTarget, height: DeviceLibraryMetrics.actionTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .help(title)
    }

    private func canShowMirror(_ device: MirrorDevice) -> Bool {
        sessions.active.contains(device.id) || (device.online && catalog.scanError == nil)
    }
}

private extension DeviceCardHue {
    var color: Color {
        let systemColor: NSColor = switch self {
        case .blue: .systemBlue
        case .teal: .systemTeal
        case .green: .systemGreen
        case .orange: .systemOrange
        case .pink: .systemPink
        case .purple: .systemPurple
        }
        return Color(nsColor: systemColor)
    }
}

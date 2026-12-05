import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DeviceActions: View {
    let device: MirrorDevice
    let sessions: MirrorSessions
    @Environment(\.openWindow) private var openWindow
    @State private var showingImage = false
    @State private var showingSendText = false
    @State private var showingSettings = false
    @State private var takingScreenshot = false

    var body: some View {
        Menu {
            if sessions.active.contains(device.id) {
                Button("Stop Mirroring", systemImage: "stop.circle") { sessions.stop(device.id) }
            }
            if device.online {
                Button("Save Screenshot…", systemImage: "camera") { saveScreenshot() }
                    .disabled(!device.online || takingScreenshot)
                if sessions.recording.contains(device.id) {
                    Button("Stop Recording", systemImage: "stop.circle") { sessions.change(device, movie: nil) }
                } else {
                    Button("Record Screen…", systemImage: "record.circle") {
                        if let url = destination(.mpeg4Movie, action: "Record") { sessions.change(device, movie: url) }
                    }
                    .disabled(!device.online)
                }
                Button("Send Text…", systemImage: "text.bubble") { showingSendText = true }
                    .disabled(!device.online)
                AppLauncherMenu(device: device, sessions: sessions)
                Button("Copy Mac Image…", systemImage: "photo") { showingImage = true }
                Button("Android Notifications…", systemImage: "bell") { openWindow(id: "notifications", value: device.id) }
                Toggle("Use ⌃⌥⌘V to Copy Mac Text to This Device", isOn: Binding(
                    get: { ClipboardShortcut.shared.deviceID == device.id },
                    set: { ClipboardShortcut.shared.choose($0 ? device.id : nil) }))
                DeviceFilesActions(device: device, sessions: sessions)
                OpenPasswordImportButton()
                Divider()
                Button("Mirror Settings…", systemImage: "slider.horizontal.3") { showingSettings = true }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
                .frame(width: DeviceLibraryMetrics.actionTarget, height: DeviceLibraryMetrics.actionTarget)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More actions for \(device.name)")
        .help("More actions for \(device.name)")
        .sheet(isPresented: $showingImage) { ClipboardImageView(device: device) }
        .sheet(isPresented: $showingSendText) { SendTextView(device: device) }
        .sheet(isPresented: $showingSettings) { MirrorSettings(device: device, sessions: sessions) }
    }

    private func destination(_ type: UTType, action: String) -> URL? {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [type]
        panel.prompt = action
        let name = device.name.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
        let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(name) \(stamp).\(type.preferredFilenameExtension ?? "")"
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func saveScreenshot() {
        guard let url = destination(.png, action: "Save") else { return }
        takingScreenshot = true
        Task {
            defer { takingScreenshot = false }
            let display = await sessions.screenshotDisplay(device)
            do { try await MirrorCapture.screenshot(device, display: display, to: url) }
            catch { sessions.errorMessage = "Couldn’t save screenshot. \(error.localizedDescription)" }
        }
    }
}

private struct MirrorSettings: View {
    let device: MirrorDevice
    let sessions: MirrorSessions
    @Environment(\.dismiss) private var dismiss
    @State private var profile: MirrorProfile
    @State private var displays: [AndroidDisplay] = []
    @State private var displayIssue: String?

    init(device: MirrorDevice, sessions: MirrorSessions) {
        self.device = device
        self.sessions = sessions
        _profile = State(initialValue: MirrorProfile.read(device.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MirrorMetrics.itemSpacing) {
            Text("Mirror Settings").font(.title2.bold())
            Text(device.name).foregroundStyle(.secondary)
            Form {
                Picker("Device frame", selection: $profile.preferredFrame) {
                    ForEach(DeviceFrameStyle.allCases, id: \.self) { style in
                        Text(style.title).tag(style)
                    }
                }
                Picker("Display", selection: $profile.display) {
                    Text("Follow active screen").tag(-1)
                    if !displays.contains(where: { $0.id == 0 }) { Text("Default display").tag(0) }
                    if profile.display > 0, !displays.contains(where: { $0.id == profile.display }) {
                        Text("Display \(profile.display) · unavailable").tag(profile.display)
                    }
                    ForEach(displays) { display in Text(display.title).tag(display.id) }
                }
                if let displayIssue { Text(displayIssue).font(.callout).foregroundStyle(.secondary) }
                Picker("Video quality", selection: $profile.quality) {
                    ForEach(VideoQuality.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Frame rate limit", selection: $profile.fps) {
                    ForEach([15, 30, 60, 90, 120], id: \.self) { Text("\($0) fps").tag($0) }
                }
                Toggle("Sync text clipboard with this Mac", isOn: $profile.sharedClipboard)
                    .disabled(sessions.recording.contains(device.id) || AndroidAppLauncher.shared.hasOpenWindows(device.id))
                if sessions.recording.contains(device.id) || AndroidAppLauncher.shared.hasOpenWindows(device.id) {
                    Text("Close separate app windows and stop recording to change clipboard sync.").font(.callout)
                }
                Toggle("Forward device audio", isOn: $profile.audio)
                Toggle("Keep phone screen awake while mirroring", isOn: $profile.keepsPhoneScreenAwake)
                    .help("Applies the next time you open the device mirror. You can still turn off the phone screen manually.")
                Toggle("Reconnect after a connection loss", isOn: $profile.reconnect)
            }.formStyle(.grouped)
            if sessions.recording.contains(device.id) {
                Text("Changes take effect when recording stops.").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply") { sessions.configure(device, profile); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: MirrorMetrics.minimumWidth)
        .fixedSize(horizontal: false, vertical: true)
        .task {
            guard device.online else { displayIssue = "Connect this device to see its displays."; return }
            do { displays = try await MirrorCapture.displays(device) }
            catch { displayIssue = error.localizedDescription }
        }
    }
}

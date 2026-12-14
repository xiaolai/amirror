import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DeviceActions: View {
    let device: MirrorDevice
    let sessions: MirrorSessions
    let connected: Bool
    @Environment(\.openWindow) private var openWindow
    @State private var showingImage = false
    @State private var showingSendText = false
    @State private var showingSettings = false
    @State private var takingScreenshot = false
    @State private var choosingRecordingDestination = false
    @State private var fetchingClipboard = false

    var body: some View {
        Menu {
            if sessions.active.contains(device.id) {
                Button("Stop Mirroring", systemImage: "stop.circle", role: .destructive) { sessions.stop(device.id) }
            }
            OpenCastButton(device: device)
                .disabled(sessions.isPreparingOrRecording(device.id))
            if connected {
                Button("Save Screenshot…", systemImage: "camera") { saveScreenshot() }
                    .disabled(takingScreenshot)
                if sessions.recording.contains(device.id) {
                    Button("Stop Recording", systemImage: "stop.circle", role: .destructive) { sessions.change(device, movie: nil) }
                } else {
                    Button("Record Screen…", systemImage: "record.circle") { recordScreen() }
                        .disabled(choosingRecordingDestination || !sessions.canStartRecording(device.id))
                }
                Button("Send Text…", systemImage: "text.bubble") { showingSendText = true }
                AppLauncherMenu(device: device, sessions: sessions)
                Button("Copy Mac Image…", systemImage: "photo") { showingImage = true }
                Button("Android Notifications…", systemImage: "bell") { openWindow(id: "notifications", value: device.id) }
                Button("Get Clipboard Content", systemImage: "doc.on.clipboard") { getClipboardContent() }
                    .disabled(fetchingClipboard)
                Toggle("Use ⌃⌥⌘V to Copy Mac Text to This Device", isOn: Binding(
                    get: { ClipboardShortcut.shared.deviceID == device.id },
                    set: { ClipboardShortcut.shared.choose($0 ? device.id : nil) }))
                DeviceFilesActions(device: device, sessions: sessions)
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

    private func destination(_ type: UTType, action: String) async -> URL? {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [type]
        panel.prompt = action
        let name = device.name.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
        let stamp = Date().ISO8601Format().replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(name) \(stamp).\(type.preferredFilenameExtension ?? "")"
        let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            if let window, window.isVisible, window.attachedSheet == nil {
                panel.beginSheetModal(for: window) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        return response == .OK ? panel.url : nil
    }

    private func recordScreen() {
        choosingRecordingDestination = true
        Task {
            defer { choosingRecordingDestination = false }
            guard let url = await destination(.mpeg4Movie, action: "Record"),
                  sessions.canStartRecording(device.id) else { return }
            sessions.change(device, movie: url)
        }
    }

    private func saveScreenshot() {
        takingScreenshot = true
        Task {
            defer { takingScreenshot = false }
            guard let url = await destination(.png, action: "Save") else { return }
            let display = await sessions.screenshotDisplay(device)
            do { try await MirrorCapture.screenshot(device, display: display, to: url) }
            catch { sessions.report("Couldn’t save screenshot. \(error.localizedDescription)", for: device) }
        }
    }

    private func getClipboardContent() {
        fetchingClipboard = true
        Task {
            defer { fetchingClipboard = false }
            do {
                let feedback = try await PhoneClipboard.copyToMacPasteboard(from: device)
                sessions.notifyClipboard(feedback, for: device)
            } catch {
                sessions.report("Couldn’t get clipboard content. \(error.localizedDescription)", for: device)
            }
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
    @State private var applyIssue: String?

    private var saved: MirrorProfile { MirrorProfile.read(device.id) }
    private var recording: Bool { sessions.isPreparingOrRecording(device.id) }
    private var clipboardLocked: Bool { recording || AndroidAppLauncher.shared.hasOpenWindows(device.id) }
    private var restartsViewer: Bool { profile.requiresViewerRestart(from: saved) && sessions.isMirroringADB(device.id) && !recording }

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
                Picker("Clipboard sync", selection: $profile.clipboardSyncMode) {
                    ForEach(ClipboardSyncMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .accessibilityLabel("Clipboard sync")
                .disabled(clipboardLocked)
                if clipboardLocked {
                    Text("Close separate app windows and stop recording to change clipboard sync.").font(.callout)
                }
                Toggle("Forward device audio", isOn: $profile.audio)
                    .accessibilityLabel("Forward device audio")
                Toggle("Keep phone screen awake while mirroring", isOn: $profile.keepsPhoneScreenAwake)
                    .accessibilityLabel("Keep phone screen awake while mirroring")
                    .help("Applies the next time you open the device mirror. You can still turn off the phone screen manually.")
                Toggle("Reconnect after a connection loss", isOn: $profile.reconnect)
                    .accessibilityLabel("Reconnect after a connection loss")
            }.formStyle(.grouped)
            if restartsViewer {
                Text("The ADB connection will restart in this mirror window.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if recording && profile.requiresViewerRestart(from: saved) {
                Text("Video and frame changes take effect when recording ends.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let applyIssue {
                Label(applyIssue, systemImage: "exclamationmark.triangle").font(.callout)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(restartsViewer ? "Apply and Reconnect" : "Apply") { apply() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: MirrorMetrics.settingsMinimumWidth, idealWidth: MirrorMetrics.settingsIdealWidth,
               minHeight: MirrorMetrics.settingsMinimumHeight, idealHeight: MirrorMetrics.settingsIdealHeight)
        .task {
            guard device.online else { displayIssue = "Connect this device to see its displays."; return }
            do { displays = try await MirrorCapture.displays(device) }
            catch { displayIssue = error.localizedDescription }
        }
    }

    private func apply() {
        guard !clipboardLocked || saved.clipboardSyncMode == profile.clipboardSyncMode else {
            applyIssue = "Close separate app windows and stop recording before applying the clipboard change."
            return
        }
        sessions.configure(device, profile)
        dismiss()
    }
}

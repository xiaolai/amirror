import SwiftUI

enum GlobalMirrorDefaults {
    static let qualityKey = "amirror.defaults.videoQuality"
    static let fpsKey = "amirror.defaults.fps"
    static let audioKey = "amirror.defaults.audio"
    static let reconnectKey = "amirror.defaults.reconnect"
    static let clipboardModeKey = "amirror.defaults.clipboardSyncMode"

    static func defaultProfile(defaults: UserDefaults = .standard) -> MirrorProfile {
        var profile = MirrorProfile()
        if let rawQuality = defaults.string(forKey: qualityKey),
           let quality = VideoQuality(rawValue: rawQuality) {
            profile.quality = quality
        }
        let fps = defaults.integer(forKey: fpsKey)
        if [15, 30, 60, 90, 120].contains(fps) {
            profile.fps = fps
        }
        if defaults.object(forKey: audioKey) != nil {
            profile.audio = defaults.bool(forKey: audioKey)
        }
        if defaults.object(forKey: reconnectKey) != nil {
            profile.reconnect = defaults.bool(forKey: reconnectKey)
        }
        if let rawClip = defaults.string(forKey: clipboardModeKey),
           let mode = ClipboardSyncMode(rawValue: rawClip) {
            profile.clipboardSyncMode = mode
        }
        return profile
    }
}

@MainActor
struct AppSettingsView: View {
    let updates: AppUpdates
    let clipboardStatus: String?
    @AppStorage(AppTerminationPreferences.keepRunningInMenuBarKey) private var keepRunningInMenuBar = false
    @AppStorage(GlobalMirrorDefaults.qualityKey) private var defaultQuality = VideoQuality.balanced.rawValue
    @AppStorage(GlobalMirrorDefaults.fpsKey) private var defaultFPS = 60
    @AppStorage(GlobalMirrorDefaults.audioKey) private var defaultAudio = true
    @AppStorage(GlobalMirrorDefaults.reconnectKey) private var defaultReconnect = true
    @AppStorage(GlobalMirrorDefaults.clipboardModeKey) private var defaultClipboardMode = ClipboardSyncMode.textAndImages.rawValue
    @State private var trustedDevices: [TrustedHelperDevice] = CastTrustStore.devices()

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }

            clipboardTab
                .tabItem { Label("Clipboard", systemImage: "doc.on.clipboard") }

            trustedTab
                .tabItem { Label("Trusted Phones", systemImage: "checkmark.shield") }
        }
        .frame(width: AppleDesignTokens.settingsWidth, height: AppleDesignTokens.settingsHeight)
        .onAppear { trustedDevices = CastTrustStore.devices() }
    }

    private var generalTab: some View {
        Form {
            Section("Application") {
                Toggle("Keep running in menu bar when windows close", isOn: $keepRunningInMenuBar)
                Toggle("Check for updates daily", isOn: Binding(
                    get: { updates.automaticChecks },
                    set: { updates.setAutomaticChecks($0) }
                ))
            }

            Section("New Device Defaults") {
                Picker("Video quality", selection: $defaultQuality) {
                    ForEach(VideoQuality.allCases) { quality in
                        Text(quality.rawValue).tag(quality.rawValue)
                    }
                }
                Picker("Frame rate limit", selection: $defaultFPS) {
                    ForEach([15, 30, 60, 90, 120], id: \.self) { rate in
                        Text("\(rate) fps").tag(rate)
                    }
                }
                Toggle("Forward device audio", isOn: $defaultAudio)
                Toggle("Reconnect automatically after connection loss", isOn: $defaultReconnect)
            }
        }
        .formStyle(.grouped)
    }

    private var clipboardTab: some View {
        Form {
            Section("Universal Clipboard") {
                Picker("Default sync mode", selection: $defaultClipboardMode) {
                    ForEach(ClipboardSyncMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                if let clipboardStatus {
                    LabeledContent("Status", value: clipboardStatus)
                } else {
                    LabeledContent("Status", value: "Waiting for a connected phone")
                }
            }

            Section("Privacy Protection") {
                Text("Concealed password-manager clips, transient items, sensitive Android clips, and locked-screen changes are never synced.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    private var trustedTab: some View {
        Form {
            if trustedDevices.isEmpty {
                ContentUnavailableView(
                    "No Trusted Helper Phones",
                    systemImage: "checkmark.shield",
                    description: Text("Phones paired through amirror Helper appear here so they stay bound to their own mirror window.")
                )
            } else {
                Section("Paired amirror Helper Phones") {
                    ForEach(trustedDevices) { device in
                        HStack(spacing: AppleDesignTokens.space10) {
                            Image(systemName: "smartphone")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                                Text(device.name)
                                    .font(.body.weight(.medium))
                                Text(device.lastSeen, style: .relative)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Forget", role: .destructive) {
                                CastTrustStore.forget(deviceID: device.deviceID)
                                trustedDevices = CastTrustStore.devices()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

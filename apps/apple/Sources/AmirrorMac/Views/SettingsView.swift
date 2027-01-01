import SwiftUI

struct SettingsView: View {
    @Bindable var state: AppState
    @State private var showResetConfirm = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: AppleDesignTokens.space8) {
                    Image(systemName: state.selectedDevice == nil ? "slider.horizontal.3" : "smartphone")
                        .font(.system(size: AppleDesignTokens.profileHeaderIconSize))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(state.selectedDeviceProfileLabel)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if state.selectedDeviceHasProfileOverrides {
                        Button("Reset Device Overrides") {
                            state.resetSelectedDeviceProfile()
                        }
                        .controlSize(.small)
                    }
                }
            }
            Section("Mirroring") {
                Picker("Video Quality", selection: $state.videoQuality) {
                    Text("Low Latency").tag("LowLatency")
                    Text("Balanced").tag("Balanced")
                    Text("High Detail").tag("HighDetail")
                }
                Picker("Video Codec", selection: $state.videoCodec) {
                    Text("H.264 (Compatible)").tag("h264")
                    Text("H.265 (HEVC)").tag("h265")
                }
                Picker("Frame Rate", selection: $state.targetFps) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                    Text("120 fps").tag(120)
                }
                Toggle("Stream Android Audio", isOn: $state.audioEnabled)
                VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                    Picker("Audio Source", selection: $state.audioSourcePreset) {
                        ForEach(AudioSourcePreset.allCases) { preset in
                            Text(preset.title).tag(preset.rawValue)
                        }
                    }
                    .disabled(!state.audioEnabled)
                    Text("Playback avoids Android's separate remote_submix volume on Android 13+. Dup also keeps audio on the phone speaker.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Auto-Reconnect", isOn: $state.autoReconnect)
                Toggle("Keep Phone Screen Awake", isOn: $state.keepScreenAwake)
                Toggle("Turn Phone Screen Off While Mirroring", isOn: $state.autoTurnScreenOff)
                Toggle("Turn Phone Screen Off on Disconnect", isOn: $state.powerOffOnClose)
                VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                    Picker("Keyboard Input", selection: $state.directHidKeyMode) {
                        Text("Direct Hardware Keyboard (Recommended)").tag(true)
                        Text("macOS IME (Text & Paste)").tag(false)
                    }
                    Text("Direct mode sends keystrokes straight to Android's keyboard/IME with zero delay; switch to macOS IME to compose Chinese on Mac.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $state.trackpadGesturesEnabled) {
                    Text("Trackpad Gestures")
                    Text("Pinch & rotate, 2-finger double-tap, 3-finger or ⌥+2-finger swipe (Back, Home, Recents, Shade).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Clipboard") {
                Picker("Sync Mode", selection: $state.clipboardSyncMode) {
                    Text("Off").tag("off")
                    Text("Text Only").tag("textOnly")
                    Text("Text & Images").tag("textAndImages")
                }
                if state.selectedDevice != nil {
                    Toggle("Auto-Receive Clipboard on This Device", isOn: $state.deviceClipboardAutoSyncEnabled)
                        .disabled(state.clipboardSyncMode == "off")
                }
                switch state.clipboardAgentStatus {
                case .active:
                    Label(
                        "ClipboardAgent active — IS_SENSITIVE filtering enabled.",
                        systemImage: "checkmark.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                case .starting:
                    Text("Starting ClipboardAgent on device…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .bundledIdle:
                    Text("ClipboardAgent bundled — starts automatically when mirroring a device.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case let .unavailable(reason):
                    Label(
                        "ClipboardAgent unavailable — \(reason)",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
                HStack {
                    if !state.clipboardStatusMessage.isEmpty {
                        Text(state.clipboardStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Mac → Android image upload uses the aMirror Android app when installed.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Send Image") {
                        state.pushClipboardImageToSelectedDevice()
                    }
                    .disabled(state.clipboardSyncMode != "textAndImages" || state.selectedDevice?.online != true)
                }
            }
            Section("Notifications") {
                Toggle("Show Alerts While Mirror Is Closed", isOn: $state.notificationsEnabled)
                Toggle("Allow Inline Replies", isOn: $state.notificationRepliesEnabled)
                    .disabled(!state.notificationsEnabled)
                VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                    Text("Allowed Packages (comma-separated)")
                        .foregroundStyle(
                            (!state.notificationsEnabled || state.selectedDevice == nil)
                                ? .secondary
                                : .primary
                        )
                    TextField(
                        "Allowed Packages (comma-separated)",
                        text: $state.notificationAllowedAppsText,
                        prompt: Text("e.g. com.slack, org.mozilla.firefox")
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: .infinity)
                    .disabled(!state.notificationsEnabled || state.selectedDevice == nil)
                    .onSubmit { state.saveNotificationAllowedAppsFromText(normalizeField: true) }
                    .onChange(of: state.notificationAllowedAppsText) { _, _ in
                        state.saveNotificationAllowedAppsFromText(normalizeField: false)
                    }
                }
                Text(state.notificationStatusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Updates & General") {
                Toggle(isOn: $state.automaticUpdateChecks) {
                    Text("Check for Updates Daily")
                    if !state.updateManager.supportsAutomaticChecks {
                        Text("Automatic daily checks require embedded Sparkle updater.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!state.updateManager.supportsAutomaticChecks)
                HStack(spacing: AppleDesignTokens.space8) {
                    Text(state.updateStatusSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Check Now") {
                        state.checkForUpdates()
                    }
                }
                Toggle("Keep Running in Menu Bar", isOn: $state.keepRunningInTray)
                Toggle(isOn: $state.dynamicDockIconEnabled) {
                    Text("Mirror Desktop Wallpaper in Dock Icon")
                    Text("Updates while running with a Dock icon; falls back on protected Aerial wallpapers.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Engine", value: state.coreStatus)
                HStack {
                    Spacer()
                    Button("Reset All Settings…", role: .destructive) {
                        showResetConfirm = true
                    }
                }
            }
        }
        .alert("Reset All Settings?", isPresented: $showResetConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Reset Settings", role: .destructive) {
                state.resetAllSettings()
            }
        } message: {
            Text("Resets video, audio, keyboard, clipboard, notification, and general preferences plus per-device overrides to defaults. Saved Wi-Fi endpoints and trusted Helpers are kept.")
        }
        .formStyle(.grouped)
        .frame(
            minWidth: AppleDesignTokens.settingsWidth,
            idealWidth: AppleDesignTokens.settingsWidth,
            maxWidth: AppleDesignTokens.settingsWidth,
            minHeight: AppleDesignTokens.settingsMinHeight,
            idealHeight: AppleDesignTokens.settingsHeight,
            maxHeight: AppleDesignTokens.settingsMaxHeight
        )
    }
}

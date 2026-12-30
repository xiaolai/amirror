import SwiftUI

struct SettingsView: View {
    @Bindable var state: AppState

    var body: some View {
        Form {
            Section("Mirroring") {
                Picker("Video Quality", selection: $state.videoQuality) {
                    Text("Low Latency").tag("LowLatency")
                    Text("Balanced").tag("Balanced")
                    Text("High Detail").tag("HighDetail")
                }
                Picker("Frame Rate", selection: $state.targetFps) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                    Text("120 fps").tag(120)
                }
                Toggle("Stream Android Audio", isOn: $state.audioEnabled)
                Toggle("Auto-Reconnect", isOn: $state.autoReconnect)
                Toggle("Keep Phone Screen Awake", isOn: $state.keepScreenAwake)
            }
            Section("Clipboard") {
                Picker("Sync Mode", selection: $state.clipboardSyncMode) {
                    Text("Off").tag("off")
                    Text("Text Only").tag("textOnly")
                    Text("Text and Images").tag("textAndImages")
                }
            }
            Section("General") {
                Toggle("Keep Running in Menu Bar", isOn: $state.keepRunningInTray)
            }
        }
        .formStyle(.grouped)
        .frame(
            minWidth: AppleDesignTokens.settingsWidth,
            idealWidth: AppleDesignTokens.settingsWidth,
            minHeight: AppleDesignTokens.settingsHeight,
            idealHeight: AppleDesignTokens.settingsHeight
        )
        .padding(AppleDesignTokens.space16)
    }
}

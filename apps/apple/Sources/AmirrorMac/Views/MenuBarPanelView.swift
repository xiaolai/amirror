import SwiftUI

struct MenuBarPanelView: View {
    @Bindable var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space12) {
            HStack {
                Text("aMirror")
                    .font(.headline)
                Spacer()
                let readyCount = state.devices.filter(\.online).count
                Text(readyCount == 0 ? "Idle" : "\(readyCount) ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if state.devices.isEmpty {
                Text(state.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    ForEach(state.devices) { device in
                        Button {
                            state.startMirroring(device)
                        } label: {
                            HStack {
                                Image(systemName: "smartphone")
                                Text(device.displayName)
                                Spacer()
                                Text(device.transportLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(!device.online)
                    }
                    if state.statusMessage.localizedCaseInsensitiveContains("fail")
                        || state.statusMessage.localizedCaseInsensitiveContains("cannot")
                        || state.statusMessage.localizedCaseInsensitiveContains("unavailable")
                        || state.statusMessage.localizedCaseInsensitiveContains("error") {
                        Text(state.statusMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            if !state.updateStatusSummary.isEmpty {
                Text(state.updateStatusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack {
                Button("Open Hub") {
                    openWindow(id: "hub")
                    NSApp.activate()
                }
                .adaptiveGlassButton()
                Spacer()
                Button("Updates") {
                    state.checkForUpdates()
                }
                .buttonStyle(.borderless)
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(AppleDesignTokens.space12)
        .frame(width: AppleDesignTokens.menuBarPanelWidth)
    }
}

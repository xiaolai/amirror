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
                Text(state.devices.isEmpty ? "Idle" : "\(state.devices.count) ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Divider()
            if state.devices.isEmpty {
                Text(state.statusMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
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
            }
            Divider()
            HStack {
                Button("Open Hub") {
                    openWindow(id: "hub")
                    NSApp.activate()
                }
                .adaptiveGlassButton()
                Spacer()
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

import SwiftUI

struct AppLauncherSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selectedPackage: String?

    private var filtered: [LaunchableApp] {
        state.launchableApps.filter {
            query.isEmpty
                || $0.name.localizedCaseInsensitiveContains(query)
                || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    private var favoriteIDs: Set<String> {
        Set(state.appFavorites.filter { $0.deviceId == state.selectedDevice?.id }.map(\.id))
    }

    private var selectedApp: LaunchableApp? {
        filtered.first { $0.id == selectedPackage }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppleDesignTokens.space12) {
            HStack {
                Text("Apps")
                    .font(.title3)
                Spacer()
                Text("Virtual Display Ready")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField("Search name or package ID", text: $query)
                .textFieldStyle(.roundedBorder)
            List(filtered, selection: $selectedPackage) { app in
                HStack(spacing: AppleDesignTokens.space10) {
                    VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                        Text(app.name)
                            .font(.body)
                        Text(app.id)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    let isFav = favoriteIDs.contains(app.id)
                    Button {
                        if let dev = state.selectedDevice {
                            state.toggleAppFavorite(app, deviceId: dev.id)
                        }
                    } label: {
                        Image(systemName: isFav ? "star.fill" : "star")
                            .foregroundStyle(isFav ? Color.yellow : Color.secondary)
                            .frame(width: AppleDesignTokens.iconButtonTarget, height: AppleDesignTokens.iconButtonTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .help(isFav ? "Remove from Favorites" : "Add to Favorites")
                    .accessibilityLabel(isFav ? "Remove favorite" : "Favorite")
                }
                .padding(.vertical, AppleDesignTokens.space4)
                .tag(app.id)
            }
            .overlay {
                if filtered.isEmpty {
                    ContentUnavailableView("No Matching Apps", systemImage: "square.grid.2x2")
                }
            }
            HStack {
                Button(SpinaStrings.tr("action_refresh")) {
                    state.refreshLaunchableApps()
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Open on Phone") {
                    if let app = selectedApp {
                        state.openAppOnPhone(app)
                    }
                    dismiss()
                }
                .disabled(selectedApp == nil || state.selectedDevice?.online != true)
                Button("Virtual Display") {
                    if let app = selectedApp {
                        state.launchAppInVirtualDisplay(app)
                    }
                    dismiss()
                }
                .adaptiveGlassButton(prominent: true)
                .disabled(selectedApp == nil || state.selectedDevice?.online != true)
            }
        }
        .padding(AppleDesignTokens.space20)
        .frame(
            minWidth: AppleDesignTokens.sheetMinWidth,
            idealWidth: AppleDesignTokens.sheetIdealWidth,
            minHeight: AppleDesignTokens.sheetMinHeight,
            idealHeight: AppleDesignTokens.sheetIdealHeight
        )
        .task(id: state.selectedDevice?.id) {
            state.refreshLaunchableApps()
        }
    }
}

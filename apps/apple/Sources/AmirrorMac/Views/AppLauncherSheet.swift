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
                Text(SpinaStrings.tr("nav_apps"))
                    .font(.title3)
                Spacer()
                Text(SpinaStrings.tr("apps_virtual_display_ready"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            TextField(SpinaStrings.tr("apps_search_placeholder"), text: $query)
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
                    .help(SpinaStrings.tr(isFav ? "apps_remove_favorite" : "apps_add_favorite"))
                    .accessibilityLabel(SpinaStrings.tr(isFav ? "apps_remove_favorite" : "apps_favorites"))
                }
                .padding(.vertical, AppleDesignTokens.space4)
                .tag(app.id)
            }
            .overlay {
                if filtered.isEmpty {
                    ContentUnavailableView(SpinaStrings.tr("apps_no_matching"), systemImage: "square.grid.2x2")
                }
            }
            HStack {
                Button(SpinaStrings.tr("action_refresh")) {
                    state.refreshLaunchableApps()
                }
                Spacer()
                Button(SpinaStrings.tr("common_cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(SpinaStrings.tr("apps_open_on_phone")) {
                    if let app = selectedApp {
                        state.openAppOnPhone(app)
                    }
                    dismiss()
                }
                .disabled(selectedApp == nil || state.selectedDevice?.online != true)
                Button(SpinaStrings.tr("apps_virtual_display")) {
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

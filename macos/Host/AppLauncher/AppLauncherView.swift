import SwiftUI

struct AppLauncherMenu: View {
    let device: MirrorDevice
    let sessions: MirrorSessions
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            Button("Browse Apps…") {
                NSApp.activate()
                openWindow(id: "apps", value: device.id)
            }
            if let favorites = AndroidAppLauncher.shared.favorites[device.id], !favorites.isEmpty {
                Divider()
                ForEach(favorites) { app in
                    Button(app.name) {
                        Task {
                            do { try await AndroidAppLauncher.shared.launch(app, on: device, separateWindow: false, sessions: sessions) }
                            catch { sessions.report(error.localizedDescription, for: device) }
                        }
                    }
                }
            }
        } label: {
            Label("Apps on \(device.name)", systemImage: "square.grid.2x2")
        }
        .disabled(!device.online)
    }
}

struct AppLauncherView: View {
    let device: MirrorDevice
    let sessions: MirrorSessions
    @State private var apps: [LaunchableApp] = []
    @State private var query = ""
    @State private var selection: String?
    @State private var loading = false
    @State private var launching = false
    @State private var issue: String?

    private var selected: LaunchableApp? { apps.first { $0.id == selection } }
    private var favorites: Set<String> { Set((AndroidAppLauncher.shared.favorites[device.id] ?? []).map(\.id)) }

    var body: some View {
        VStack(spacing: 0) {
            let filtered = apps.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query) }
            List(selection: $selection) {
                appRows("Favorites", filtered.filter { favorites.contains($0.id) })
                appRows("Apps", filtered.filter { !favorites.contains($0.id) })
            }
            .overlay {
                if loading && apps.isEmpty { ProgressView("Reading apps…") }
                else if !loading && filtered.isEmpty && issue == nil {
                    ContentUnavailableView(query.isEmpty ? "No launchable apps" : "No matching apps", systemImage: "square.grid.2x2")
                }
            }
            .searchable(text: $query, prompt: "Name or package")
            .onChange(of: query) { if !filtered.contains(where: { $0.id == selection }) { selection = nil } }
            Divider()
            HStack {
                if launching { ProgressView("Opening app…").controlSize(.small) }
                if let issue { Text(issue).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                Spacer()
                Group {
                    Button("Open on Phone") { launch(false) }.keyboardShortcut(.defaultAction)
                    Button("Separate Window") { launch(true) }
                }
                .disabled(selected == nil || launching)
            }
            .padding(MirrorMetrics.messageInset)
        }
        .navigationTitle("Apps — \(device.name)")
        .frame(minWidth: MirrorMetrics.minimumWidth, minHeight: MirrorMetrics.minimumHeight)
        .toolbar {
            Button { Task { await refresh() } } label: { Label("Refresh apps", systemImage: "arrow.clockwise") }
                .disabled(loading)
        }
        .task(id: device.serial) { await refresh() }
    }

    @ViewBuilder private func appRows(_ title: String, _ rows: [LaunchableApp]) -> some View {
        if !rows.isEmpty {
            Section(title) {
                ForEach(rows) { app in
                    HStack {
                        VStack(alignment: .leading, spacing: MirrorMetrics.labelSpacing) {
                            Text(app.name)
                            Text(app.id).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        let saved = favorites.contains(app.id)
                        Button { AndroidAppLauncher.shared.toggle(app, deviceID: device.id) } label: {
                            Image(systemName: saved ? "star.fill" : "star")
                                .frame(width: MirrorMetrics.iconButtonTarget, height: MirrorMetrics.iconButtonTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(saved ? "Remove \(app.name) from favorites" : "Favorite \(app.name)")
                        .help(saved ? "Remove from Favorites" : "Add to Favorites")
                    }
                    .contentShape(Rectangle())
                    .tag(app.id)
                }
            }
        }
    }

    private func refresh() async {
        loading = true
        issue = nil
        defer { loading = false }
        do {
            let listed = try await AppLaunchTools.list(device)
            guard !Task.isCancelled else { return }
            AndroidAppLauncher.shared.reconcileFavorites(with: listed, deviceID: device.id)
            apps = listed
            if selected == nil { selection = nil }
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }

    private func launch(_ separate: Bool) {
        guard let app = selected, !launching else { return }
        launching = true
        issue = nil
        Task {
            defer { launching = false }
            do { try await AndroidAppLauncher.shared.launch(app, on: device, separateWindow: separate, sessions: sessions) }
            catch { issue = error.localizedDescription }
        }
    }
}

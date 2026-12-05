import SwiftUI

@MainActor
struct NotificationSettings: View {
    let device: MirrorDevice
    let bridge: NotificationBridge
    @State private var catalog: NotificationCatalog?
    @State private var busy = false
    @State private var error: String?
    @State private var confirmInstall = false

    var body: some View {
        Form {
            Section("Notifications on this Mac") {
                Toggle("Show alerts while the mirror is closed", isOn: enableBinding)
                    .disabled(busy || (!bridge.policy(for: device).enabled && catalog == nil))
                Text("Alerts appear while this device is connected through authorized ADB. Open the alert to view it on the device.")
                    .foregroundStyle(.secondary)
                if let status = bridge.status(for: device) {
                    Text(status.rawValue).foregroundStyle(.secondary)
                }
            }
            Section("Android companion") {
                if let catalog {
                    LabeledContent("Android notification access", value: catalog.access ? "Allowed" : "Off")
                    Button("Open Android Notification Access Settings") {
                        perform(failure: "Couldn’t open notification access settings on the selected device.") {
                            try await NotificationTransport.openAndroidSettings(device, instance: catalog.instance)
                        }
                    }
                    Text("On Android, select amirror Notifications and choose whether to allow access.")
                        .foregroundStyle(.secondary)
                } else {
                    Button("Install Bundled Companion on \(device.name)…") { confirmInstall = true }
                        .disabled(!device.online)
                }
                Button("Refresh Android Status") { perform { await refresh() } }
                    .disabled(!device.online)
            }
            if let catalog, bridge.policy(for: device).instance == catalog.instance {
                Section("Allowed apps") {
                    Text("Choose which installed apps can show alerts on this Mac.")
                        .foregroundStyle(.secondary)
                    if catalog.apps.isEmpty { Text("No launcher apps found.").foregroundStyle(.secondary) }
                    ForEach(catalog.apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { app in
                        Toggle(isOn: Binding(
                            get: { bridge.policy(for: device).apps.contains(app.id) },
                            set: { bridge.setAllowed($0, app: app, for: device, catalog: catalog) }
                        )) {
                            Text(app.name.isEmpty ? app.id : app.name)
                            Text(app.id).foregroundStyle(.secondary)
                        }
                    }
                }
                Section("Replies") {
                    Toggle("Share conversation titles and allow replies", isOn: Binding(
                        get: { bridge.policy(for: device).replies },
                        set: { bridge.setReplies($0, for: device, catalog: catalog) }
                    ))
                    Text("Choosing Reply shows the conversation title in a temporary window so you can confirm where your reply will go. Reply is unavailable when Android doesn’t supply a conversation title.")
                        .foregroundStyle(.secondary)
                    if bridge.replyDidFail(for: device) {
                        Text("Android did not confirm the last reply. Check the conversation on the device.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if busy { ProgressView().controlSize(.small) }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .task(id: device) {
            catalog = nil
            await refresh()
        }
        .onChange(of: bridge.status(for: device)) { _, status in
            if status == .installRequired { catalog = nil }
        }
        .confirmationDialog("Install amirror Notifications on \(device.name)?",
                            isPresented: $confirmInstall, titleVisibility: .visible) {
            Button("Install Companion") {
                perform {
                    try await NotificationTransport.install(device)
                    await refresh()
                }
            }
        } message: {
            Text("After installation, you can review notification access in Android Settings.")
        }
        .alert("Android Notifications", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private var enableBinding: Binding<Bool> {
        Binding(get: { bridge.policy(for: device).enabled }, set: { enabled in
            perform {
                if !(await bridge.setEnabled(enabled, for: device, catalog: catalog)) {
                    error = "Check amirror’s permission in macOS System Settings and refresh the Android companion status."
                }
            }
        })
    }

    private func refresh() async {
        let updated = try? await NotificationTransport.catalog(device)
        guard !Task.isCancelled else { return }
        catalog = updated
    }

    private func perform(failure: String? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch let failure as NotificationTransport.Failure {
                if case .installRequired = failure { catalog = nil }
                self.error = failure.localizedDescription
            }
            catch { self.error = failure ?? "Couldn’t contact the notification companion." }
        }
    }
}

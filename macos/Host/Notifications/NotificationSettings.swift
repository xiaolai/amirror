import AppKit
import SwiftUI

@MainActor
struct NotificationSettings: View {
    let device: MirrorDevice
    let bridge: NotificationBridge
    @State private var catalog: NotificationCatalog?
    @State private var activity: String?
    @State private var error: String?
    @State private var installRequired = false
    @State private var confirmInstall = false

    var body: some View {
        Form {
            Section("Notifications on this Mac") {
                Toggle("Show alerts while the mirror is closed", isOn: enableBinding)
                    .disabled(!bridge.policy(for: device).enabled && catalog == nil)
                Text("Alerts appear while this device is connected through authorized ADB. Open the alert to view it on the device.")
                    .foregroundStyle(.secondary)
                if let status = bridge.status(for: device) {
                    Text(status.rawValue).foregroundStyle(.secondary)
                }
                if let catalog, bridge.policy(for: device).enabled,
                   bridge.policy(for: device).instance != catalog.instance {
                    Text("The companion installation changed. Turn alerts off and back on to approve this installation.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Android companion") {
                if let catalog {
                    LabeledContent("Android notification access", value: accessStatus(catalog))
                    Button("Open Android Notification Access Settings") {
                        perform("Opening Android Settings…") {
                            try await NotificationTransport.openAndroidSettings(device, instance: catalog.instance)
                        }
                    }
                    if !catalog.access {
                        Text("Allow access for amirror Notifications on Android. If Android marks access as restricted, check the companion’s App info settings. Return here or select Refresh Android Status to check again.")
                            .foregroundStyle(.secondary)
                    } else if catalog.ready == false {
                        Text("Android has granted access and is connecting the notification listener.")
                            .foregroundStyle(.secondary)
                    }
                } else if installRequired {
                    Button("Install Bundled Companion on \(device.name)…") { confirmInstall = true }
                }
                Button("Refresh Android Status") { Task { await refresh() } }
                if let activity { ProgressView(activity).controlSize(.small) }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                }
            }
            if let catalog, bridge.policy(for: device).instance == catalog.instance {
                Section("Allowed apps") {
                    allowedApps(catalog)
                }
                Section("Replies") {
                    Toggle("Share conversation titles and allow replies", isOn: Binding(
                        get: { bridge.policy(for: device).replies },
                        set: { bridge.setReplies($0, for: device, catalog: catalog) }
                    ))
                    Text("Choosing Reply shows the conversation title so you can confirm where your reply will go. Reply is available when Android supplies a conversation title.")
                        .foregroundStyle(.secondary)
                    if bridge.replyDidFail(for: device) {
                        Text("Android did not confirm the last reply. Check the conversation on the device.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(activity != nil)
        .task { await refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
        .onChange(of: bridge.status(for: device)) { _, status in
            if status == .installRequired {
                catalog = nil
                installRequired = true
            }
        }
        .confirmationDialog("Install amirror Notifications on \(device.name)?",
                            isPresented: $confirmInstall, titleVisibility: .visible) {
            Button("Install Companion") {
                perform("Installing Android companion…") {
                    try await NotificationTransport.install(device)
                    try await loadCatalog()
                }
            }
        } message: {
            Text("After installation, you can review notification access in Android Settings.")
        }
    }

    @ViewBuilder
    private func allowedApps(_ catalog: NotificationCatalog) -> some View {
        let selected = bridge.policy(for: device).apps
        Text("Choose which installed apps can show alerts on this Mac. You can allow up to \(NotificationTransport.maxSources) apps.")
            .foregroundStyle(.secondary)
        if catalog.apps.isEmpty { Text("No launcher apps found.").foregroundStyle(.secondary) }
        if catalog.apps.contains(where: { !selected.contains($0.id) && !NotificationTransport.fitsSourceLimit(selected.union([$0.id])) }) {
            Text("The list is full. Turn off an allowed app before adding another.").foregroundStyle(.secondary)
        }
        ForEach(catalog.apps.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }) { app in
            Toggle(isOn: Binding(
                get: { bridge.policy(for: device).apps.contains(app.id) },
                set: { bridge.setAllowed($0, app: app, for: device, catalog: catalog) }
            )) {
                Text(app.displayName)
                if !app.name.isEmpty { Text(app.id).foregroundStyle(.secondary) }
            }
            .disabled(!selected.contains(app.id) && !NotificationTransport.fitsSourceLimit(selected.union([app.id])))
        }
    }

    private func accessStatus(_ catalog: NotificationCatalog) -> String {
        guard catalog.access else { return "Off" }
        return catalog.ready == false ? "Allowed, connecting" : "Allowed"
    }

    private var enableBinding: Binding<Bool> {
        Binding(get: { bridge.policy(for: device).enabled }, set: { enabled in
            perform("Updating notification preferences…") {
                if !(await bridge.setEnabled(enabled, for: device, catalog: catalog)) {
                    error = "Check amirror’s permission in macOS System Settings and refresh the Android companion status."
                }
            }
        })
    }

    private func loadCatalog() async throws {
        do {
            let updated = try await NotificationTransport.catalog(device)
            try Task.checkCancellation()
            catalog = updated
            installRequired = false
            bridge.retry(for: device, catalog: updated)
        } catch {
            if !Task.isCancelled {
                catalog = nil
                installRequired = false
            }
            throw error
        }
    }

    private func refresh() async {
        await run("Checking Android notification access…") { try await loadCatalog() }
    }

    private func perform(_ label: String, _ operation: @escaping @MainActor () async throws -> Void) {
        Task { @MainActor in await run(label, operation) }
    }

    private func run(_ label: String, _ operation: @MainActor () async throws -> Void) async {
        guard activity == nil else { return }
        activity = label
        error = nil
        defer { activity = nil }
        do {
            try await operation()
        } catch NotificationTransport.Failure.installRequired {
            catalog = nil
            installRequired = true
            error = NotificationTransport.Failure.installRequired.localizedDescription
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
}

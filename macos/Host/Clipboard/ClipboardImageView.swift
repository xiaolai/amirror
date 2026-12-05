import SwiftUI

struct ClipboardImageView: View {
    let device: MirrorDevice
    @Environment(\.dismiss) private var dismiss
    @State private var setup: Setup?
    @State private var activity: String?
    @State private var message: String?
    @State private var error: String?

    private enum Setup {
        case ready, installRequired
    }

    private var target: ImageClipboard.Target {
        let prefix = "phone/"
        let hardware = device.id.hasPrefix(prefix) ? String(device.id.dropFirst(prefix.count)) : nil
        return .init(adbPath: DeviceDiscovery.adbPath, serial: device.serial, port: device.port,
                     hardwareSerial: hardware)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MirrorMetrics.itemSpacing) {
            Text("Copy Mac Image to \(device.name)").font(.title2.bold())
            if setup == .ready {
                Text("Copy an image on your Mac, then send it to this phone. Paste into an Android app that accepts images.")
            } else if setup == .installRequired {
                Text("Install the bundled amirror Image Clipboard helper on this device to copy images.")
            }
            if let message { Label(message, systemImage: "checkmark.circle") }
            if let error { Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
            if let activity { ProgressView(activity).controlSize(.small) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                if setup == .ready {
                    Button("Refresh Status") { Task { await refresh() } }
                    Button("Copy Image to Phone") {
                        perform("Copying image to Android…") {
                            try await ImageClipboard.copy(to: target)
                            message = "Copied. Paste the image on the phone."
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                } else if setup == .installRequired {
                    Button("Install Image Helper") {
                        perform("Installing image helper…") {
                            try await ImageClipboard.installHelper(on: target)
                            setup = .ready
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("Refresh Status") { Task { await refresh() } }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .disabled(activity != nil)
        }
        .padding(MirrorMetrics.messageInset)
        .frame(minWidth: MirrorMetrics.minimumWidth, idealWidth: MirrorMetrics.minimumWidth)
        .interactiveDismissDisabled(activity != nil)
        .task { await refresh() }
    }

    private func refresh() async {
        guard activity == nil else { return }
        activity = "Checking Android image clipboard…"
        defer { activity = nil }
        setup = nil
        error = nil
        message = nil
        do {
            let available = try await ImageClipboard.helperAvailable(on: target)
            guard !Task.isCancelled else { return }
            setup = available ? .ready : .installRequired
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    private func perform(_ label: String, operation: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        activity = label
        error = nil
        message = nil
        Task { @MainActor in
            defer { activity = nil }
            do { try await operation() }
            catch { self.error = error.localizedDescription }
        }
    }
}

import SwiftUI

struct ClipboardImageView: View {
    let device: MirrorDevice
    @Environment(\.dismiss) private var dismiss
    @State private var ready = false
    @State private var busy = false
    @State private var message: String?
    @State private var error: String?

    private var target: ImageClipboard.Target {
        let prefix = "phone/"
        let hardware = device.id.hasPrefix(prefix) ? String(device.id.dropFirst(prefix.count)) : nil
        return .init(adbPath: DeviceDiscovery.adbPath, serial: device.serial, port: device.port,
                     hardwareSerial: hardware)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: MirrorMetrics.itemSpacing) {
            Text("Copy Mac Image to \(device.name)").font(.title2.bold())
            Text(ready ? "Copy an image on your Mac, then send it to this phone. Paste into an Android app that accepts images." :
                    "Image paste requires the optional amirror Image Clipboard helper on this device.")
            if let message { Label(message, systemImage: "checkmark.circle") }
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(ready ? "Copy Image to Phone" : "Install Image Helper") {
                    busy = true
                    message = nil
                    error = nil
                    Task {
                        defer { busy = false }
                        do {
                            if ready {
                                try await ImageClipboard.copy(to: target)
                                message = "Copied. Paste the image on the phone."
                            } else {
                                try await ImageClipboard.installHelper(on: target)
                                ready = true
                            }
                        } catch {
                            self.error = error.localizedDescription
                            ready = (try? await ImageClipboard.helperAvailable(on: target)) == true
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(MirrorMetrics.messageInset)
        .frame(width: MirrorMetrics.minimumWidth)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .task {
            busy = true
            defer { busy = false }
            ready = (try? await ImageClipboard.helperAvailable(on: target)) == true
        }
    }
}

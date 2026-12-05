import SwiftUI

struct SendTextView: View {
    let device: MirrorDevice
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var draft = ""
    @State private var paste = false
    @State private var sending = false
    @State private var result: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: MirrorMetrics.itemSpacing) {
            Text("Send Text to \(device.name)").font(.title2.bold())
            TextEditor(text: $draft)
                .font(.body)
                .border(.separator)
                .focused($editing)
                .accessibilityLabel("Text to send")
                .disabled(sending)
            Toggle("Also paste into the focused Android field", isOn: $paste)
                .disabled(sending)
            if draft.utf8.count > PhoneClipboard.maxBytes {
                Text("Text exceeds the \(PhoneClipboard.maxBytes.formatted())-byte clipboard limit.")
                    .foregroundStyle(.red).font(.callout)
            } else if let failure {
                Text(verbatim: failure).foregroundStyle(.red).font(.callout)
            } else if let result {
                Label(result, systemImage: "checkmark.circle").font(.callout)
            }
            HStack {
                Spacer()
                if sending { ProgressView().controlSize(.small).accessibilityLabel("Sending text") }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(sending)
                Button(paste ? "Copy and Paste" : "Copy to Phone") { send() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.isEmpty || draft.utf8.count > PhoneClipboard.maxBytes || sending || !device.online)
            }
        }
        .padding(MirrorMetrics.messageInset)
        .frame(minWidth: MirrorMetrics.minimumWidth, idealWidth: MirrorMetrics.windowWidth,
               minHeight: MirrorMetrics.minimumHeight, idealHeight: MirrorMetrics.windowHeight)
        .interactiveDismissDisabled(sending)
        .onAppear { editing = true }
        .onChange(of: draft) { result = nil; failure = nil }
        .onChange(of: paste) { result = nil; failure = nil }
    }

    private func send() {
        guard !sending else { return }
        sending = true
        result = nil
        failure = nil
        Task {
            defer { sending = false }
            do {
                try await PhoneClipboard.send(draft, to: device, paste: paste)
                result = paste ? "Copied to the phone clipboard and requested a paste." : "Copied to the phone clipboard."
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

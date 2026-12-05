import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class NotificationReplyDraft {
    enum Phase {
        case editing, sending, expired, unconfirmed
    }

    var text = ""
    var phase = Phase.editing
    var validationError: String?
}

struct NotificationReplyView: View {
    let deviceName: String
    let appName: String
    let recipient: NotificationReplyRecipient
    @Bindable var draft: NotificationReplyDraft
    let close: () -> Void
    let send: () -> Void

    @FocusState private var editing: Bool
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: NotificationReplyMetrics.spacing) {
            Text(deviceName).font(.headline)
            Text(appName).foregroundStyle(.secondary)
            Text(recipient.title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
            TextField("Reply", text: $draft.text)
                .focused($editing)
                .disabled(draft.phase == .sending)
                .onChange(of: draft.text) { _, _ in copied = false }
            if draft.text.utf8.count > NotificationReplyLimits.bytes {
                Text("Shorten this reply to \(NotificationReplyLimits.bytes.formatted()) bytes UTF-8. Some characters use more than one byte.")
                    .foregroundStyle(.secondary)
            }
            if let error = draft.validationError, draft.phase == .editing {
                Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            if draft.phase == .expired {
                Label("This notification can no longer receive replies. You can copy your draft to the conversation on Android.",
                      systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            } else if draft.phase == .unconfirmed {
                Label("Android didn’t confirm the reply. Check the conversation on the device before sending again.",
                      systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            } else if draft.phase == .sending {
                ProgressView("Sending reply to Android…").controlSize(.small)
            }
            HStack {
                Spacer()
                Button(draft.phase == .expired || draft.phase == .unconfirmed ? "Close" : "Cancel", action: close)
                    .keyboardShortcut(.cancelAction)
                    .disabled(draft.phase == .sending)
                if draft.phase == .expired || draft.phase == .unconfirmed {
                    Button(copied ? "Draft Copied" : "Copy Draft") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(draft.text, forType: .string)
                    }
                    .disabled(draft.text.isEmpty)
                } else {
                    Button("Send", action: send)
                        .keyboardShortcut(.defaultAction)
                        .disabled(draft.phase != .editing || !NotificationReplyLimits.accepts(draft.text))
                }
            }
        }
        .padding(NotificationReplyMetrics.inset)
        .frame(minWidth: NotificationReplyMetrics.width, idealWidth: NotificationReplyMetrics.width)
        .onAppear { editing = true }
    }
}

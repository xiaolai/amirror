import SwiftUI

private enum NotificationReplyMetrics {
    static let inset: CGFloat = 20
    static let spacing: CGFloat = 12
    static let width: CGFloat = 420
}

struct NotificationReplyView: View {
    let deviceName: String
    let recipient: NotificationReplyRecipient
    let cancel: () -> Void
    let send: (String) -> Void

    @State private var text = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: NotificationReplyMetrics.spacing) {
            Text(deviceName).font(.headline)
            Text(recipient.app).foregroundStyle(.secondary)
            Text(recipient.title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
            TextField("Reply", text: $text).focused($editing)
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Send") { send(text) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || text.utf8.count > 4096)
            }
        }
        .padding(NotificationReplyMetrics.inset)
        .frame(width: NotificationReplyMetrics.width)
        .onAppear { editing = true }
        .onDisappear { text = "" }
    }
}

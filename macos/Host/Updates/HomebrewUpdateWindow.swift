import SwiftUI

private enum HomebrewUpdateMetrics {
    static let width: CGFloat = 420
    static let margin: CGFloat = 20
    static let spacing: CGFloat = 16
    static let buttonSpacing: CGFloat = 8
}

struct HomebrewUpdateView: View {
    unowned let updates: AppUpdates

    var body: some View {
        if let release = updates.homebrewRelease {
            VStack(alignment: .leading, spacing: HomebrewUpdateMetrics.spacing) {
                Text("amirror \(release.version)")
                    .font(.title2)
                    .accessibilityAddTraits(.isHeader)
                status
                if let message = updates.homebrewMessage {
                    Label(message, systemImage: "info.circle")
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: HomebrewUpdateMetrics.buttonSpacing) {
                    Link("Release Notes", destination: release.notesURL)
                    Spacer()
                    Button(updates.homebrewBusy ? "Close" : "Later", action: updates.closeHomebrewUpdate)
                        .keyboardShortcut(.cancelAction)
                    primaryAction
                }
            }
            .padding(HomebrewUpdateMetrics.margin)
            .frame(width: HomebrewUpdateMetrics.width)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var status: some View {
        switch updates.homebrewState {
        case .available:
            Text("An update is available. Install it with Homebrew.")
        case .installing:
            ProgressView("Installing with Homebrew…")
        case .failed(let message):
            VStack(alignment: .leading, spacing: HomebrewUpdateMetrics.buttonSpacing) {
                Label("Update couldn’t be installed", systemImage: "exclamationmark.triangle")
                    .font(.headline)
                Text(message)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .installed:
            Label("Update installed. Relaunch amirror to use it.", systemImage: "checkmark.circle")
        case .verifying:
            ProgressView("Verifying the installed update…")
        }
    }

    @ViewBuilder private var primaryAction: some View {
        switch updates.homebrewState {
        case .available:
            Button("Install Update", action: updates.installHomebrewUpdate)
                .keyboardShortcut(.defaultAction)
                .disabled(updates.checking)
        case .failed:
            Button(updates.checking ? "Checking…" : "Retry", action: updates.retryHomebrewUpdate)
                .keyboardShortcut(.defaultAction)
                .disabled(updates.checking)
        case .installed:
            Button("Relaunch", action: updates.relaunchHomebrewUpdate)
                .keyboardShortcut(.defaultAction)
        case .installing, .verifying:
            EmptyView()
        }
    }
}

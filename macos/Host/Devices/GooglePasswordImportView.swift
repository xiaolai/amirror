import AppKit
import SwiftUI

struct OpenPasswordImportButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Password Import Guide…", systemImage: "key") { openWindow(id: "password-import") }
    }
}

struct GooglePasswordImportView: View {
    var body: some View {
        Form {
            Section("Export from Apple") {
                if let passwords = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Passwords") {
                    Text("In Passwords, choose File → Export All Passwords to File, or export only selected accounts.")
                    Button("Open Apple Passwords") {
                        NSWorkspace.shared.openApplication(at: passwords, configuration: .init())
                    }
                } else {
                    Text("In Safari, open Settings → Passwords. Use the More menu to export your passwords as a CSV file.")
                }
            }
            Section("Import to your Google Account") {
                Text("Sign in with the Google Account you use on Android. In Google Password Manager settings, choose Import and select the exported CSV.")
                Link("Open Google Password Manager", destination: URL(string: "https://passwords.google.com/settings")!)
            }
            Text("Your imported passwords will be available on Android through Google Password Manager. Future changes in Apple Passwords require another import. Once the import succeeds, delete the plaintext CSV and empty the Trash.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: MirrorMetrics.windowWidth, height: MirrorMetrics.windowHeight)
    }
}

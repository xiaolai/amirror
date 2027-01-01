import AppKit
import SwiftUI

enum AmirrorHelpLinks {
    static let userGuideURL = URL(string: "https://github.com/xiaolai/amirror/blob/main/docs/guide.md")!
}

struct HelpTroubleshootingView: View {
    @Bindable var state: AppState

    private let tips: [(String, String)] = [
        ("USB cable not detected", "Use a data-capable USB cable (many cables are charge-only). Unlock the phone and enable Developer options → USB debugging."),
        ("Device shows Unauthorized", "Unlock your Android device, tap Allow USB debugging (optionally Always allow), then refresh."),
        ("Wireless ADB or Tailscale", "Keep both devices on the same private Wi-Fi (guest networks isolate clients) or Tailscale, and allow local network access when macOS prompts."),
        ("Android 13+ restricted settings", "For optional Helper remote controls: open App Info → ⋮ → Allow restricted settings, then turn on aMirror remote controls in Accessibility."),
    ]

    private let shortcuts: [(String, String)] = [
        ("⌘K", "Pair Android Helper (Wi-Fi Cast)"),
        ("⇧⌘W", "Connect Wi-Fi ADB"),
        ("⇧⌘A / ⇧⌘F", "Apps / Transfer Files"),
        ("⌘R / ⇧⌘R", "Reconnect / Rotate Device"),
        ("⌘[ / ⇧⌘H / ⇧⌘O", "Back / Home / Recents"),
        ("⇧⌘S / ⇧⌘C / ⇧⌘E", "Screenshot / Copy / Record MP4"),
        ("⇧⌘V", "Open Phone Camera"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppleDesignTokens.space16) {
                Text("Troubleshooting & Shortcuts")
                    .font(.title2)
                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    Text("Quick Fixes")
                        .font(.headline)
                    ForEach(tips, id: \.0) { title, body in
                        VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                            Text(title).font(.subheadline.weight(.semibold))
                            Text(body).font(.callout).foregroundStyle(.secondary)
                        }
                        .padding(AppleDesignTokens.space12)
                        .background(AppleDesignTokens.controlBackground)
                        .clipShape(RoundedRectangle(cornerRadius: AppleDesignTokens.radiusMedium))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    Text("Keyboard Shortcuts")
                        .font(.headline)
                    ForEach(shortcuts, id: \.0) { keys, action in
                        HStack {
                            Text(keys).font(.callout.monospaced()).frame(width: AppleDesignTokens.wirelessHostFieldWidth, alignment: .leading)
                            Text(action).font(.callout).foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                }
                HStack(spacing: AppleDesignTokens.space8) {
                    Button("Open User Guide") {
                        NSWorkspace.shared.open(AmirrorHelpLinks.userGuideURL)
                    }
                    Button("Export Diagnostics…") {
                        DiagnosticsExporter.exportWithSavePanel(state: state)
                    }
                    Spacer()
                }
            }
            .padding(AppleDesignTokens.space20)
        }
        .frame(
            minWidth: AppleDesignTokens.sheetMinWidth,
            idealWidth: AppleDesignTokens.sheetIdealWidth,
            minHeight: AppleDesignTokens.sheetMinHeight,
            idealHeight: AppleDesignTokens.settingsHeight
        )
    }
}

@MainActor
final class HelpWindowController: NSWindowController {
    init(state: AppState) {
        let host = NSHostingView(rootView: HelpTroubleshootingView(state: state))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: AppleDesignTokens.sheetIdealWidth, height: AppleDesignTokens.sheetIdealHeight),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Troubleshooting & Shortcuts"
        window.contentView = host
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func showAndActivate() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

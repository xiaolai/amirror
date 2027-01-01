import AppKit
import SwiftUI

enum AmirrorHelpLinks {
    static let userGuideURL = URL(string: "https://github.com/xiaolai/amirror/blob/main/docs/guide.md")!
}

struct HelpTroubleshootingView: View {
    @Bindable var state: AppState

    private var tips: [(String, String)] {
        [
            (SpinaStrings.tr("help_usb_title"), SpinaStrings.tr("help_usb_body")),
            (SpinaStrings.tr("help_unauth_title"), SpinaStrings.tr("help_unauth_body")),
            (SpinaStrings.tr("help_wifi_title"), SpinaStrings.tr("help_wifi_body")),
            (SpinaStrings.tr("help_android13_title"), SpinaStrings.tr("help_android13_body")),
        ]
    }

    private var shortcuts: [(String, String)] {
        [
            ("⌘K", SpinaStrings.tr("action_pair_helper")),
            ("⇧⌘W", SpinaStrings.tr("wifi_title")),
            ("⇧⌘A / ⇧⌘F", "\(SpinaStrings.tr("nav_apps")) / \(SpinaStrings.tr("action_transfer_files"))"),
            ("⌘R / ⇧⌘R", "\(SpinaStrings.tr("action_reconnect")) / \(SpinaStrings.tr("mirror_rotate_device"))"),
            ("⌘[ / ⇧⌘H / ⇧⌘O", "\(SpinaStrings.tr("mirror_back")) / \(SpinaStrings.tr("mirror_home")) / \(SpinaStrings.tr("mirror_recents"))"),
            ("⇧⌘S / ⇧⌘C / ⇧⌘E", "\(SpinaStrings.tr("mirror_screenshot")) / \(SpinaStrings.tr("mirror_copy_shot")) / \(SpinaStrings.tr("mirror_record"))"),
            ("⇧⌘V", SpinaStrings.tr("action_open_camera")),
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppleDesignTokens.space16) {
                Text(SpinaStrings.tr("help_title"))
                    .font(.title2)
                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    Text(SpinaStrings.tr("help_quick_fixes"))
                        .font(.headline)
                    ForEach(tips, id: \.0) { title, body in
                        VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                            Text(title).font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(body).font(.callout).foregroundStyle(.secondary)
                        }
                        .padding(AppleDesignTokens.space12)
                        .background(AppleDesignTokens.controlBackground)
                        .clipShape(RoundedRectangle(cornerRadius: AppleDesignTokens.radiusMedium))
                    }
                }
                VStack(alignment: .leading, spacing: AppleDesignTokens.space8) {
                    Text(SpinaStrings.tr("help_shortcuts"))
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
                    Button(SpinaStrings.tr("menu_open_user_guide")) {
                        NSWorkspace.shared.open(AmirrorHelpLinks.userGuideURL)
                    }
                    Button(SpinaStrings.tr("menu_export_diagnostics")) {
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
        window.title = SpinaStrings.tr("help_title")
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

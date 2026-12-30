import AppKit
import SwiftUI

@MainActor
final class HubWindowController: NSWindowController, NSWindowDelegate {
    var onVisibilityChange: ((NSWindow?) -> Void)?
    private var hasCentered = false

    init(state: AppState) {
        let contentRect = NSRect(
            x: 0,
            y: 0,
            width: AppleDesignTokens.hubIdealWidth,
            height: AppleDesignTokens.hubIdealHeight
        )
        let hostingController = NSHostingController(rootView: HubWindowView(state: state))
        // faber-allow: chrome-native Native unified-toolbar NSWindow host for zero-flash tray-first Hub on macOS 14-27
        let window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "aMirror"
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.contentViewController = hostingController
        window.setContentSize(contentRect.size)
        window.minSize = NSSize(
            width: AppleDesignTokens.hubMinWidth,
            height: AppleDesignTokens.hubMinHeight
        )
        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showAndActivate() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        if !hasCentered {
            window?.center()
            hasCentered = true
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        onVisibilityChange?(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onVisibilityChange?(notification.object as? NSWindow ?? window)
    }
}

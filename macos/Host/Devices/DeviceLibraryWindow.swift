import AppKit
import SwiftUI

struct DeviceLibraryWindowConfiguration: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowObserver { WindowObserver() }
    func updateNSView(_ nsView: WindowObserver, context: Context) {}

    final class WindowObserver: NSView {
        private static let migratedFrameKey = "DeviceLibraryDidMigrateCompactFrame"

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            window.titlebarSeparatorStyle = .none
            NotificationCenter.default.addObserver(self, selector: #selector(windowBecameKey(_:)),
                                                   name: NSWindow.didBecomeKeyNotification, object: window)
            if window.isKeyWindow { windowBecameKey() }
        }

        @objc private func windowBecameKey(_ notification: Notification? = nil) {
            // Let SwiftUI finish ordering the window and restoring its frame first.
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.migrateFrameIfNeeded(window)
            }
        }

        private func migrateFrameIfNeeded(_ window: NSWindow) {
            let defaults = UserDefaults.standard
            guard !defaults.bool(forKey: Self.migratedFrameKey) else { return }
            defaults.set(true, forKey: Self.migratedFrameKey)

            // Only migrate a frame matching the old default. Leave custom and full-screen frames alone.
            let frame = window.frame
            let contentHeight = window.contentLayoutRect.height
            let tolerance = DeviceLibraryMetrics.legacySizeTolerance
            guard !window.isZoomed, !window.styleMask.contains(.fullScreen),
                  abs(frame.width - MirrorMetrics.windowWidth) <= tolerance,
                  abs(contentHeight - MirrorMetrics.windowHeight) <= tolerance
                    || abs(window.contentRect(forFrameRect: frame).height - MirrorMetrics.windowHeight) <= tolerance,
                  let screen = (window.screen ?? NSScreen.main)?.visibleFrame else { return }

            let width = min(DeviceLibraryMetrics.defaultWidth, screen.width)
            let height = min(DeviceLibraryMetrics.defaultHeight + frame.height - contentHeight, screen.height)
            let x = min(max(frame.midX - width / 2, screen.minX), screen.maxX - width)
            let y = min(max(frame.maxY - height, screen.minY), screen.maxY - height)
            window.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        }
    }
}

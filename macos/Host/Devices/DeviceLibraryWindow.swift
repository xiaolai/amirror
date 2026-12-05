import AppKit
import SwiftUI

struct DeviceLibraryWindowConfiguration: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowObserver { WindowObserver() }
    func updateNSView(_ nsView: WindowObserver, context: Context) {}

    final class WindowObserver: NSView {
        // The earlier migration recorded completion even for wide frames it skipped.
        private static let migratedFrameKey = "DeviceLibraryDidMigrateWideFrame"

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            window.titlebarSeparatorStyle = .none
            window.setAccessibilityTitle(String(localized: "Android Devices"))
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
            // Make the decision on the restored frame once, before any later manual resizing.
            defaults.set(true, forKey: Self.migratedFrameKey)

            guard !window.isZoomed, !window.styleMask.contains(.fullScreen),
                  let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame,
                  let frame = DeviceLibraryWindowConfiguration.compactFrame(
                    for: window.frame, contentSize: window.contentLayoutRect.size, within: visibleFrame
                  ) else { return }
            window.setFrame(frame, display: true)
        }
    }

    static func compactFrame(for frame: NSRect, contentSize: NSSize, within visibleFrame: NSRect) -> NSRect? {
        guard contentSize.width >= DeviceLibraryMetrics.wideFrameMigrationMinimumWidth else { return nil }

        let frameChromeHeight = frame.height - contentSize.height
        let width = min(DeviceLibraryMetrics.defaultWidth, visibleFrame.width)
        let height = min(DeviceLibraryMetrics.defaultHeight + frameChromeHeight, visibleFrame.height)
        let x = min(max(frame.minX, visibleFrame.minX), visibleFrame.maxX - width)
        let y = min(max(frame.maxY - height, visibleFrame.minY), visibleFrame.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }
}

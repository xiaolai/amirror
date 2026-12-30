import AppKit

/// The mirror surface is not a text field: show `.iBeam` strictly during active IME composition.
public enum MirrorCursorPolicy {
    public enum Pointer: Equatable, Sendable {
        case arrow
        case iBeam
    }

    public static let trackingOptions: NSTrackingArea.Options = [
        .inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
    ]

    public static func pointer(showingMarkedText: Bool) -> Pointer {
        showingMarkedText ? .iBeam : .arrow
    }

    public static func cursor(showingMarkedText: Bool) -> NSCursor {
        switch pointer(showingMarkedText: showingMarkedText) {
        case .arrow: .arrow
        case .iBeam: .iBeam
        }
    }
}

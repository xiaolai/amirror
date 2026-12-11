import AppKit

/// The mirror surface is not a text field. AppKit's I-beam stays up only while
/// marked text (an actual composition) is on screen.
enum MirrorCursorPolicy {
    /// Which pointer the mirror should show. Kept separate from `NSCursor` so a
    /// headless test can see the choice. AppKit's arrow and I-beam are one object there.
    enum Pointer: Equatable {
        case arrow
        case iBeam
    }

    static let trackingOptions: NSTrackingArea.Options = [
        .inVisibleRect, .activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate,
    ]

    static func pointer(showingMarkedText: Bool) -> Pointer {
        showingMarkedText ? .iBeam : .arrow
    }

    static func cursor(showingMarkedText: Bool) -> NSCursor {
        switch pointer(showingMarkedText: showingMarkedText) {
        case .arrow: .arrow
        case .iBeam: .iBeam
        }
    }

    static func drawsInsertionPoint(showingMarkedText: Bool) -> Bool {
        showingMarkedText
    }
}

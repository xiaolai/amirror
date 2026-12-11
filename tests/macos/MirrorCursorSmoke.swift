import AppKit

@main
struct MirrorCursorSmoke {
    static func main() {
        // Non-input mirror surface is an arrow. The I-beam exists only while
        // marked text (a real composition) is on screen. Headless AppKit uses
        // one NSCursor object for both, so the choice is asserted on Pointer.
        precondition(MirrorCursorPolicy.pointer(showingMarkedText: false) == .arrow)
        precondition(MirrorCursorPolicy.pointer(showingMarkedText: true) == .iBeam)
        precondition(MirrorCursorPolicy.cursor(showingMarkedText: false) === NSCursor.arrow)
        precondition(MirrorCursorPolicy.cursor(showingMarkedText: true) === NSCursor.iBeam)
        precondition(!MirrorCursorPolicy.drawsInsertionPoint(showingMarkedText: false))
        precondition(MirrorCursorPolicy.drawsInsertionPoint(showingMarkedText: true))

        let options = MirrorCursorPolicy.trackingOptions
        precondition(options.contains(.cursorUpdate))
        precondition(options.contains(.mouseEnteredAndExited))
        precondition(options.contains(.mouseMoved))
        precondition(options.contains(.inVisibleRect))
        precondition(options.contains(.activeInKeyWindow))

        print("Mirror cursor stays an arrow over non-input areas and an I-beam only while composing.")
    }
}

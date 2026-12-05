import SwiftUI

enum DeviceLibraryMetrics {
    static let defaultWidth: CGFloat = 360
    static let defaultHeight: CGFloat = 610
    static let minimumWidth: CGFloat = 320
    static let minimumHeight: CGFloat = 360
    // Midway between the compact width (360) and the legacy default (600).
    static let wideFrameMigrationMinimumWidth: CGFloat = 480
    static let canvasInset: CGFloat = 20
    static let surfaceColor = Color(nsColor: .textBackgroundColor)
    static let sectionSpacing: CGFloat = 12
    static let rowSpacing: CGFloat = 10
    static let cardInset: CGFloat = 14
    static let cardSpacing: CGFloat = 10
    static let labelSpacing: CGFloat = 4
    static let cardRadius: CGFloat = 16
    static let cardShadowOpacity = 0.18
    static let cardShadowRadius: CGFloat = 4
    static let cardShadowOffset: CGFloat = 2
    static let cardStroke: CGFloat = 0.5
    static let focusColor = Color(nsColor: .keyboardFocusIndicatorColor)
    static let focusStroke: CGFloat = 2
    static let focusInset: CGFloat = 3
    static let actionSpacing: CGFloat = 4
    static let actionTarget: CGFloat = 28
    static let glyphTarget: CGFloat = 40
    static let glyphRadius: CGFloat = 10
    static let glyphTint = 0.10
}

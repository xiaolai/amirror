import SwiftUI

enum AppleDesignTokens {
    // 4pt micro-grid spacing
    static let space4: CGFloat = 4
    static let space6: CGFloat = 6
    static let space8: CGFloat = 8
    static let space10: CGFloat = 10
    static let space12: CGFloat = 12
    static let space16: CGFloat = 16
    static let space20: CGFloat = 20

    // Corner radii
    static let radiusSmall: CGFloat = 8
    static let radiusMedium: CGFloat = 12
    static let radiusLarge: CGFloat = 16
    static let radiusPill: CGFloat = 14
    static let videoCornerRadius: CGFloat = 12

    // Control and list row geometry
    static let statusDotSize: CGFloat = 8
    static let controlHeight: CGFloat = 28
    static let rowIconSize: CGFloat = 32
    static let rowIconTintOpacity: Double = 0.12
    static let rowVerticalPadding: CGFloat = 6
    static let glassSpacing: CGFloat = 8

    // Settings scene dimensions
    static let settingsWidth: CGFloat = 500
    static let settingsHeight: CGFloat = 400

    // Semantic adaptive surfaces
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    static let controlBackground = Color(nsColor: .controlBackgroundColor)
    static let separatorColor = Color(nsColor: .separatorColor)
    static let hairlineStroke: CGFloat = 0.5
}

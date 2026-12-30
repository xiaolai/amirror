import SwiftUI

enum AppleDesignTokens {
    // 4pt micro-grid spacing sourced from Spina AmirrorTokens
    static let space4: CGFloat = AmirrorTokens.Space.xs
    static let space6: CGFloat = 6
    static let space8: CGFloat = AmirrorTokens.Space.sm
    static let space10: CGFloat = 10
    static let space12: CGFloat = AmirrorTokens.Space.md
    static let space16: CGFloat = AmirrorTokens.Space.lg
    static let space20: CGFloat = AmirrorTokens.Space.xl
    static let space24: CGFloat = AmirrorTokens.Space.xxl

    // Corner radii
    static let radiusSmall: CGFloat = AmirrorTokens.Radius.sm
    static let radiusMedium: CGFloat = AmirrorTokens.Radius.md
    static let radiusLarge: CGFloat = AmirrorTokens.Radius.lg
    static let radiusPill: CGFloat = AmirrorTokens.Radius.pill

    // Control and chrome geometry
    static let statusDotSize: CGFloat = 8
    static let controlHeight: CGFloat = 28
    static let iconButtonTarget: CGFloat = 28
    static let rowIconSize: CGFloat = 32
    static let rowIconTintOpacity: Double = 0.12
    static let glassSpacing: CGFloat = AmirrorTokens.Space.sm
    static let hairlineStroke: CGFloat = 0.5
    static let heroIconSize: CGFloat = 44
    static let qrCodeSize: CGFloat = 180
    static let qrCodePadding: CGFloat = 12
    static let progressBarWidth: CGFloat = 110
    static let badgeHorizontalPadding: CGFloat = 10
    static let badgeVerticalPadding: CGFloat = 4
    static let badgeBottomInset: CGFloat = 16
    static let badgeOpacity: Double = 0.92
    static let sizeColumnMinWidth: CGFloat = 68

    // Window and panel sizing
    static let hubMinWidth: CGFloat = 860
    static let hubIdealWidth: CGFloat = 1080
    static let hubMinHeight: CGFloat = 560
    static let hubIdealHeight: CGFloat = 680
    static let sidebarMinWidth: CGFloat = 220
    static let sidebarIdealWidth: CGFloat = 240
    static let sidebarMaxWidth: CGFloat = 300
    static let inspectorMinWidth: CGFloat = 240
    static let inspectorIdealWidth: CGFloat = 270
    static let inspectorMaxWidth: CGFloat = 340
    static let sheetMinWidth: CGFloat = 560
    static let sheetIdealWidth: CGFloat = 680
    static let sheetMinHeight: CGFloat = 440
    static let sheetIdealHeight: CGFloat = 520
    static let settingsWidth: CGFloat = 580
    static let settingsHeight: CGFloat = 820
    static let menuBarPanelWidth: CGFloat = 280

    // Semantic adaptive surfaces
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    static let controlBackground = Color(nsColor: .controlBackgroundColor)
    static let separatorColor = Color(nsColor: .separatorColor)
}

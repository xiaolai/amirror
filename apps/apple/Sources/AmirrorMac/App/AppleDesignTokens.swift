import SpinaGenerated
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
    static let menuBarIconSize: CGFloat = 20
    static let controlHeight: CGFloat = 28
    static let iconButtonTarget: CGFloat = 28
    static let rowIconSize: CGFloat = 32
    static let rowIconTintOpacity: Double = 0.12
    static let glassSpacing: CGFloat = AmirrorTokens.Space.sm
    static let hairlineStroke: CGFloat = 0.5
    static let cardBorderWidth: CGFloat = 1
    static let dropBorderWidth: CGFloat = 3
    static let dropOverlayOpacity: Double = 0.08
    static let heroIconSize: CGFloat = 44
    static let qrCodeSize: CGFloat = 148
    static let qrCodePadding: CGFloat = 10
    static let progressBarWidth: CGFloat = 110
    static let badgeHorizontalPadding: CGFloat = 10
    static let badgeVerticalPadding: CGFloat = 4
    static let badgeBottomInset: CGFloat = 16
    static let badgeOpacity: Double = 0.92
    static let sizeColumnMinWidth: CGFloat = 68
    static let wirelessSheetMinWidth: CGFloat = 620
    static let wirelessSheetIdealWidth: CGFloat = 660
    static let wirelessSheetMinHeight: CGFloat = 520
    static let wirelessSheetIdealHeight: CGFloat = 540
    static let wirelessAliasFieldWidth: CGFloat = 140
    static let wirelessHostFieldWidth: CGFloat = 180
    static let wirelessCodeFieldWidth: CGFloat = 110
    static let batteryBadgeSpacing: CGFloat = 4
    static let profileHeaderIconSize: CGFloat = 14
    static let volumeSliderWidth: CGFloat = 96

    // Window and panel sizing
    static let hubMinWidth: CGFloat = 520
    static let hubIdealWidth: CGFloat = 600
    static let hubMinHeight: CGFloat = 260
    static let hubIdealHeight: CGFloat = 320
    static let hubCardMinWidth: CGFloat = 240
    static let hubCardMaxWidth: CGFloat = 340
    static let hubCardPadding: CGFloat = 14
    static let rowVerticalPadding: CGFloat = 6
    static let sheetMinWidth: CGFloat = 560
    static let sheetIdealWidth: CGFloat = 680
    static let sheetMinHeight: CGFloat = 380
    static let sheetIdealHeight: CGFloat = 420
    static let settingsWidth: CGFloat = 580
    static let settingsMinHeight: CGFloat = 520
    static let settingsHeight: CGFloat = 700
    static let settingsMaxHeight: CGFloat = 1040
    static let menuBarPanelWidth: CGFloat = 320

    // Semantic adaptive surfaces
    static let windowBackground = Color(nsColor: .windowBackgroundColor)
    static let controlBackground = Color(nsColor: .controlBackgroundColor)
    static let separatorColor = Color(nsColor: .separatorColor)
}

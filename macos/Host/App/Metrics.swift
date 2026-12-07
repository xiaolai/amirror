import CoreGraphics

enum MirrorMetrics {
    static let windowWidth: CGFloat = 600
    static let helpHeight: CGFloat = 430
    static let windowHeight: CGFloat = 400
    static let minimumWidth: CGFloat = 490
    static let minimumHeight: CGFloat = 285
    static let itemSpacing: CGFloat = 12
    static let labelSpacing: CGFloat = 3
    static let iconButtonTarget: CGFloat = 28
    static let initialVideoSize = CGSize(width: 460, height: 700)
    static let videoScreenMargin: CGFloat = 12
    static let gestureDragThreshold: CGFloat = 4
    // Follow scrcpy’s get_preferred_display_bounds() for an initial folded mirror.
    static let foldedScreenMargin: CGFloat = 48
    static let settingsMinimumWidth: CGFloat = 400
    static let settingsIdealWidth: CGFloat = 490
    static let settingsMinimumHeight: CGFloat = 360
    static let settingsIdealHeight: CGFloat = 520
    static let messageInset: CGFloat = 14
    static let transitionBackdropAlpha: CGFloat = 0.78
    static let hudCornerRadius: CGFloat = 16
    static let hudPadding: CGFloat = 16
    static let hudSpacing: CGFloat = 10
    static let hudButtonSpacing: CGFloat = 8
    static let hudMaxWidth: CGFloat = 260
    static let hudOuterMargin: CGFloat = 14
    static let videoCornerRadius: CGFloat = 12
    static let badgePaddingHorizontal: CGFloat = 10
    static let badgePaddingVertical: CGFloat = 6
    static let badgeSpacing: CGFloat = 6
    static let badgeInset: CGFloat = 10
    static let badgeCornerRadius: CGFloat = 14
    static let menuBarWidth: CGFloat = 330
    static let menuBarPadding: CGFloat = 14
    static let menuBarSpacing: CGFloat = 10
    static let menuBarRowSpacing: CGFloat = 8
    static let menuBarRowRadius: CGFloat = 8
    static let menuBarRowPadding: CGFloat = 8
}

import AppKit

enum ChromeMetrics {
    static let textPanelSize = CGSize(width: 300, height: 52)
    static let railWidth: CGFloat = 9
    static let flatRailWidth: CGFloat = 7
    static let sideReach: CGFloat = 12
    static let bottom: CGFloat = 12
    static let top: CGFloat = 9
    static let phoneRadius: CGFloat = 19
    static let tabletRadius: CGFloat = 13
    static let foldRadius: CGFloat = 16
    static let coverRadius: CGFloat = 24
    static let railButtonWidth: CGFloat = 4
    static let railButtonHeight: CGFloat = 28
    static let railButtonGap: CGFloat = 5
    static let bevel: CGFloat = 1.5
    static let hingeWidth: CGFloat = 3
    static let slotWidth: CGFloat = 28
    static let slotHeight: CGFloat = 1.5
    static let controlTopFraction: CGFloat = 0.23
    // Keep the side buttons along the top half of even a short landscape frame.
    static let railButtonHeightFraction: CGFloat = 1 / 8
    static let powerButtonOffsetFraction: CGFloat = 1 / 2
    static let maximumCornerRadiusFraction: CGFloat = 1 / 3
    static let bannerCornerRadius: CGFloat = 12
    static let bannerPadding: CGFloat = 12
    static let bannerSpacing: CGFloat = 6
    static let bannerInset: CGFloat = 12
    static let bannerMaxWidth: CGFloat = 340
    static let bannerAutoDismissSeconds: TimeInterval = 6
}

// The colors depict a physical handset and are independent of the system appearance.
@MainActor
enum ChassisPalette {
    static let lip = NSColor(white: 0.105, alpha: 1)
    static let lipHighlight = NSColor(white: 0.23, alpha: 1)
    static let receiver = NSColor(white: 0.045, alpha: 1)
    static let outline = NSColor(white: 0.65, alpha: 0.8)
    static let hinge = NSColor(white: 0.50, alpha: 1)
    static let shellGradient = NSGradient(colors: [NSColor(white: 0.21, alpha: 1), .init(white: 0.55, alpha: 1),
                                                    .init(white: 0.20, alpha: 1), .init(white: 0.10, alpha: 1)])
    static let shellGradientAngle: CGFloat = -70
    static let buttonGradient = NSGradient(colors: [NSColor(white: 0.55, alpha: 1), .init(white: 0.22, alpha: 1)])
}

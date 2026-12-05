import SwiftUI

enum DeviceLibraryMetrics {
    static let defaultWidth: CGFloat = 360
    static let defaultHeight: CGFloat = 610
    static let minimumWidth: CGFloat = 320
    static let minimumHeight: CGFloat = 360
    // Midway between the compact width (360) and the legacy default (600).
    static let wideFrameMigrationMinimumWidth: CGFloat = 480
    static let cardInset: CGFloat = 12
    static let cardSpacing: CGFloat = 8
    static let labelSpacing: CGFloat = 4
    static let cardRadius: CGFloat = 12
    static let actionTarget: CGFloat = 28
    static let deviceGlyphWidth: CGFloat = 24
    static let rowInsets = EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16)
}

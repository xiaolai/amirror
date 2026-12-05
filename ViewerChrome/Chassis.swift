import AppKit
import SwiftUI

enum DeviceSilhouette: String {
    case phone, pixel, tablet, flip, book

    init(model: String) {
        let s = model.lowercased()
        if s.contains("razr") || s.contains("flip") || s.contains("xt2655") || s.contains("sm-f7") { self = .flip }
        else if s.contains("fold") || s.contains("sm-f9") || s.contains("magic v") || s.contains("mate x") { self = .book }
        else if s.contains("tablet") || s.contains("sm-x") || s.contains(" tab") || s.contains(" pad") { self = .tablet }
        else if s.contains("pixel") { self = .pixel }
        else { self = .phone }
    }

    var rail: CGFloat { self == .pixel || self == .tablet ? ChromeMetrics.flatRailWidth : ChromeMetrics.railWidth }
    func radius(_ posture: PhonePosture) -> CGFloat {
        if posture == .folded { return ChromeMetrics.coverRadius }
        switch self {
        case .flip, .book: return ChromeMetrics.foldRadius
        case .tablet: return ChromeMetrics.tabletRadius
        default: return ChromeMetrics.phoneRadius
        }
    }
}

// A titlebar accessory hosted in SwiftUI inherits the toolbar control height on
// newer macOS versions. Give the acoustic slot its physical height explicitly.
final class ReceiverLip: NSView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: ChromeMetrics.top)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.105, alpha: 1).setFill()
        bounds.fill()
        NSColor(white: 0.23, alpha: 1).setFill()
        NSRect(x: 0, y: bounds.maxY - 0.5, width: bounds.width, height: 0.5).fill()
        let slot = NSRect(x: bounds.midX - ChromeMetrics.slotWidth / 2,
                          y: bounds.midY - ChromeMetrics.slotHeight / 2,
                          width: ChromeMetrics.slotWidth, height: ChromeMetrics.slotHeight)
        NSColor(white: 0.045, alpha: 1).setFill()
        NSBezierPath(roundedRect: slot, xRadius: slot.height / 2, yRadius: slot.height / 2).fill()
    }
}

// A separate, non-key child leaves every pixel and input coordinate in SDL's content view intact.
final class ChassisPanel: NSPanel {
    override var canBecomeMain: Bool { false }
    override var canBecomeKey: Bool { false }
}

@MainActor
final class ChassisView: NSView {
    let silhouette: DeviceSilhouette
    var posture = PhonePosture.unknown { didSet { needsDisplay = true } }
    var send: ((PhoneControl) -> Void)?
    private var keys: [NSButton] = []

    init(silhouette: DeviceSilhouette) {
        self.silhouette = silhouette
        super.init(frame: .zero)
        for (label, action) in [("Volume Up", PhoneControl.volumeUp), ("Volume Down", .volumeDown), ("Power", .power)] {
            let key = NSButton(title: label, target: nil, action: nil)
            key.isBordered = false
            key.title = ""
            key.setAccessibilityLabel(label)
            key.toolTip = label
            key.setButtonType(.momentaryPushIn)
            key.target = self
            key.action = #selector(press(_:))
            key.refusesFirstResponder = true
            keys.append(key)
            addSubview(key)
            actions.append(action)
        }
    }

    private var actions: [PhoneControl] = []
    required init?(coder: NSCoder) { nil }

    @objc private func press(_ sender: NSButton) {
        if let i = keys.firstIndex(of: sender) { send?(actions[i]) }
    }

    override func layout() {
        super.layout()
        let m = ChromeMetrics.self
        let h = min(m.railButtonHeight, bounds.height / 8)
        let top = bounds.height * (1 - m.controlTopFraction)
        for (i, key) in keys.enumerated() {
            let shift = CGFloat(i) * (h + m.railButtonGap) + (i == 2 ? h / 2 : 0)
            key.frame = NSRect(x: bounds.maxX - m.sideReach - silhouette.rail, y: top - h - shift,
                               width: m.sideReach + silhouette.rail, height: h)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let m = ChromeMetrics.self
        let shell = bounds.insetBy(dx: m.sideReach, dy: 0).insetBy(dx: 0.5, dy: 0.5)
        let radius = min(silhouette.radius(posture), shell.height / 3)
        let outline = NSBezierPath(roundedRect: shell, xRadius: radius, yRadius: radius)
        NSGradient(colors: [.init(white: 0.21, alpha: 1), .init(white: 0.55, alpha: 1),
                            .init(white: 0.20, alpha: 1), .init(white: 0.10, alpha: 1)])?
            .draw(in: outline, angle: -70)
        NSColor(white: 0.65, alpha: 0.8).setStroke()
        outline.lineWidth = 1
        outline.stroke()
        let lip = NSBezierPath(roundedRect: shell.insetBy(dx: m.bevel, dy: m.bevel),
                               xRadius: max(1, radius - m.bevel), yRadius: max(1, radius - m.bevel))
        NSColor(white: 0.105, alpha: 1).setFill()
        lip.fill()

        if silhouette == .flip && posture != .folded {
            for x in [shell.minX, shell.maxX - silhouette.rail] {
                let hinge = NSRect(x: x, y: shell.midY, width: silhouette.rail, height: m.hingeWidth)
                NSColor(white: 0.50, alpha: 1).setFill()
                hinge.fill()
            }
        } else if silhouette == .book && posture != .folded {
            NSColor(white: 0.50, alpha: 1).setFill()
            NSRect(x: shell.midX - m.hingeWidth / 2, y: shell.minY, width: m.hingeWidth, height: m.bottom).fill()
        }

        for key in keys {
            let button = NSRect(x: shell.maxX - 1, y: key.frame.minY, width: m.railButtonWidth, height: key.frame.height)
            let path = NSBezierPath(roundedRect: button, xRadius: m.bevel, yRadius: m.bevel)
            NSGradient(colors: [.init(white: 0.55, alpha: 1), .init(white: 0.22, alpha: 1)])?
                .draw(in: path, angle: 0)
        }
    }
}

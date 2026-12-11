import AppKit
import SwiftUI

struct MirrorTransition {
    let title: String
    let message: String
    let detail: String?
    let showProgress: Bool
    let retryTitle: String?
    let onRetry: (() -> Void)?
    let cancelTitle: String?
    let onCancel: (() -> Void)?

    init(title: String, message: String, detail: String? = nil, showProgress: Bool = true,
         retryTitle: String? = nil, onRetry: (() -> Void)? = nil,
         cancelTitle: String? = nil, onCancel: (() -> Void)? = nil) {
        self.title = title
        self.message = message
        self.detail = detail
        self.showProgress = showProgress
        self.retryTitle = retryTitle
        self.onRetry = onRetry
        self.cancelTitle = cancelTitle
        self.onCancel = onCancel
    }

    static func connecting(onCancel: (() -> Void)? = nil) -> Self {
        Self(title: "Connecting", message: "Connecting…", showProgress: true,
             cancelTitle: onCancel != nil ? "Cancel" : nil, onCancel: onCancel)
    }

    static func reconnecting(onRetry: (() -> Void)? = nil, onCancel: (() -> Void)? = nil) -> Self {
        Self(title: "Reconnecting", message: "Reconnecting…",
             detail: "Unlock your phone if locked, or check its connection.",
             showProgress: true,
             retryTitle: onRetry != nil ? "Retry" : nil, onRetry: onRetry,
             cancelTitle: onCancel != nil ? "Cancel" : nil, onCancel: onCancel)
    }

    static func switchingDisplay(onCancel: (() -> Void)? = nil) -> Self {
        Self(title: "Switching display", message: "Switching display…", showProgress: true,
             cancelTitle: onCancel != nil ? "Cancel" : nil, onCancel: onCancel)
    }

    static func switchingConnection(onCancel: (() -> Void)? = nil) -> Self {
        Self(title: "Switching connection", message: "Switching connection…", showProgress: true,
             cancelTitle: onCancel != nil ? "Cancel" : nil, onCancel: onCancel)
    }

    static func waitingForHelper(onCancel: (() -> Void)? = nil) -> Self {
        Self(title: "Waiting for Android Helper", message: "Waiting for Android Helper…",
             detail: "Approve screen sharing on your phone to resume.",
             showProgress: true,
             cancelTitle: onCancel != nil ? "Cancel" : nil, onCancel: onCancel)
    }

    static func phoneLocked(onRetry: (() -> Void)? = nil, onCancel: (() -> Void)? = nil) -> Self {
        Self(title: "Phone locked", message: "Phone locked — unlock to resume",
             detail: "Unlock your phone to continue mirroring.",
             showProgress: true,
             retryTitle: onRetry != nil ? "Retry" : nil, onRetry: onRetry,
             cancelTitle: onCancel != nil ? "Cancel" : nil, onCancel: onCancel)
    }
}

private final class MirrorVideoLayerView: NSView {
    var roundedCorners = true {
        didSet {
            layer?.cornerRadius = roundedCorners ? MirrorMetrics.videoCornerRadius : 0
            layer?.maskedCorners = roundedCorners ? [.layerMinXMinYCorner, .layerMaxXMinYCorner] : []
            layer?.masksToBounds = roundedCorners
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.cornerRadius = MirrorMetrics.videoCornerRadius
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        layer?.masksToBounds = true
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct MirrorHUDCardSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MirrorMetrics.hudCornerRadius, style: .continuous)
        if reduceTransparency {
            content.background(.regularMaterial, in: shape)
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

private struct MirrorGlassButtonModifier: ViewModifier {
    let prominent: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            if prominent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        } else if #available(macOS 26, *) {
            if prominent {
                content.buttonStyle(.glassProminent)
            } else {
                content.buttonStyle(.glass)
            }
        } else {
            if prominent {
                content.buttonStyle(.borderedProminent)
            } else {
                content.buttonStyle(.bordered)
            }
        }
    }
}

private struct MirrorGlassActionContainer<Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder let content: () -> Content

    var body: some View {
        if reduceTransparency {
            content()
        } else if #available(macOS 26, *) {
            GlassEffectContainer(spacing: MirrorMetrics.hudButtonSpacing) {
                content()
            }
        } else {
            content()
        }
    }
}

private struct MirrorTransitionHUD: View {
    let transition: MirrorTransition?

    var body: some View {
        if let transition {
            VStack(spacing: MirrorMetrics.hudSpacing) {
                if transition.showProgress {
                    ProgressView()
                        .controlSize(.regular)
                }
                Text(transition.message)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = transition.detail {
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if transition.onRetry != nil || transition.onCancel != nil {
                    MirrorGlassActionContainer {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: MirrorMetrics.hudButtonSpacing) {
                                if let onCancel = transition.onCancel {
                                    Button(role: .cancel, action: onCancel) {
                                        Text(transition.cancelTitle ?? "Cancel")
                                            .fixedSize()
                                    }
                                    .modifier(MirrorGlassButtonModifier(prominent: false))
                                }
                                if let onRetry = transition.onRetry {
                                    Button(action: onRetry) {
                                        Text(transition.retryTitle ?? "Retry")
                                            .fixedSize()
                                    }
                                    .modifier(MirrorGlassButtonModifier(prominent: true))
                                }
                            }
                            VStack(spacing: MirrorMetrics.hudButtonSpacing) {
                                if let onRetry = transition.onRetry {
                                    Button(action: onRetry) {
                                        Text(transition.retryTitle ?? "Retry")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .modifier(MirrorGlassButtonModifier(prominent: true))
                                }
                                if let onCancel = transition.onCancel {
                                    Button(role: .cancel, action: onCancel) {
                                        Text(transition.cancelTitle ?? "Cancel")
                                            .frame(maxWidth: .infinity)
                                    }
                                    .modifier(MirrorGlassButtonModifier(prominent: false))
                                }
                            }
                        }
                    }
                }
            }
            .padding(MirrorMetrics.hudPadding)
            .frame(maxWidth: MirrorMetrics.hudMaxWidth)
            .modifier(MirrorHUDCardSurface())
            .accessibilityElement(children: .contain)
            .accessibilityLabel(transition.message)
        }
    }
}

struct MirrorStatusBadge {
    let title: String
    let symbol: String
    let actionTitle: String?
    let onAction: (() -> Void)?

    init(title: String, symbol: String, actionTitle: String? = nil, onAction: (() -> Void)? = nil) {
        self.title = title
        self.symbol = symbol
        self.actionTitle = actionTitle
        self.onAction = onAction
    }
}

private struct MirrorStatusBadgeSurface: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: MirrorMetrics.badgeCornerRadius, style: .continuous)
        if reduceTransparency {
            content.background(.regularMaterial, in: shape)
        } else if #available(macOS 26, *) {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

private struct MirrorStatusBadgeView: View {
    let badge: MirrorStatusBadge?

    var body: some View {
        if let badge {
            HStack(spacing: MirrorMetrics.badgeSpacing) {
                Label(badge.title, systemImage: badge.symbol)
                    .font(.caption.weight(.medium))
                if let actionTitle = badge.actionTitle, let onAction = badge.onAction {
                    Button(actionTitle, action: onAction)
                        .modifier(MirrorGlassButtonModifier(prominent: false))
                        .controlSize(.mini)
                }
            }
            .padding(.horizontal, MirrorMetrics.badgePaddingHorizontal)
            .padding(.vertical, MirrorMetrics.badgePaddingVertical)
            .modifier(MirrorStatusBadgeSurface())
            .accessibilityElement(children: .contain)
        }
    }
}

final class MirrorDisplayView: NSView {
    private let videoView = MirrorVideoLayerView(frame: .zero)
    private let backdropView = NSVisualEffectView(frame: .zero)
    private let hudHost = NSHostingView(rootView: MirrorTransitionHUD(transition: nil))
    private let badgeHost = NSHostingView(rootView: MirrorStatusBadgeView(badge: nil))
    private var start: (gesture: CastPoint, view: CGPoint)?
    var roundedCorners: Bool {
        get { videoView.roundedCorners }
        set { videoView.roundedCorners = newValue }
    }

    var gesture: ((CastGesture, CastPoint, CastPoint) -> Void)?
    var mouse: ((NSEvent, CGPoint?) -> Void)?
    var onEscape: (() -> Void)?
    var drop: (([URL]) -> Bool)? {
        didSet {
            if drop == nil { unregisterDraggedTypes() }
            else { registerForDraggedTypes([.fileURL]) }
        }
    }

    var image: CGImage? {
        didSet {
            if image?.width != oldValue?.width || image?.height != oldValue?.height { start = nil }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoView.layer?.contents = image
            CATransaction.commit()
        }
    }

    var transition: MirrorTransition? {
        didSet {
            let active = transition != nil
            if active { start = nil }
            backdropView.isHidden = !active
            hudHost.rootView = MirrorTransitionHUD(transition: transition)
            hudHost.isHidden = !active
            badgeHost.isHidden = active || statusBadge == nil
        }
    }

    var statusBadge: MirrorStatusBadge? {
        didSet {
            badgeHost.rootView = MirrorStatusBadgeView(badge: statusBadge)
            badgeHost.isHidden = transition != nil || statusBadge == nil
        }
    }

    var viewport: NSRect? {
        guard transition == nil, let image, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        videoView.frame = bounds
        videoView.autoresizingMask = [.width, .height]
        addSubview(videoView)

        backdropView.frame = bounds
        backdropView.autoresizingMask = [.width, .height]
        backdropView.blendingMode = .withinWindow
        backdropView.material = .underWindowBackground
        backdropView.state = .active
        backdropView.alphaValue = MirrorMetrics.transitionBackdropAlpha
        backdropView.isHidden = true
        addSubview(backdropView)

        hudHost.translatesAutoresizingMaskIntoConstraints = false
        hudHost.wantsLayer = true
        hudHost.layer?.backgroundColor = NSColor.clear.cgColor
        hudHost.isHidden = true
        addSubview(hudHost)

        badgeHost.translatesAutoresizingMaskIntoConstraints = false
        badgeHost.wantsLayer = true
        badgeHost.layer?.backgroundColor = NSColor.clear.cgColor
        badgeHost.isHidden = true
        addSubview(badgeHost)

        NSLayoutConstraint.activate([
            hudHost.centerXAnchor.constraint(equalTo: centerXAnchor),
            hudHost.centerYAnchor.constraint(equalTo: centerYAnchor),
            hudHost.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: MirrorMetrics.hudOuterMargin),
            hudHost.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -MirrorMetrics.hudOuterMargin),
            hudHost.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: MirrorMetrics.hudOuterMargin),
            hudHost.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -MirrorMetrics.hudOuterMargin),
            badgeHost.topAnchor.constraint(equalTo: topAnchor, constant: MirrorMetrics.badgeInset),
            badgeHost.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -MirrorMetrics.badgeInset),
            badgeHost.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: MirrorMetrics.badgeInset),
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Android screen")
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func reset(preserveFrame: Bool = true) {
        start = nil
        gesture = nil
        mouse = nil
        drop = nil
        onEscape = nil
        statusBadge = nil
        if !preserveFrame {
            image = nil
            transition = nil
        }
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, event.charactersIgnoringModifiers == "\u{1b}" {
            if !event.isARepeat { onEscape?() }
            return
        }
        super.keyDown(with: event)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        start = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowResignedKey(_:)),
                                                   name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { start = nil }
        super.setFrameSize(newSize)
    }

    @objc private func windowResignedKey(_ notification: Notification) { start = nil }

    override func mouseDown(with event: NSEvent) {
        if mouse != nil { forward(event); return }
        let location = convert(event.locationInWindow, from: nil)
        start = point(at: location, clamp: false).map { (castPoint($0), location) }
    }

    override func mouseUp(with event: NSEvent) {
        if mouse != nil { forward(event, clamp: true); return }
        defer { start = nil }
        let location = convert(event.locationInWindow, from: nil)
        guard let start, let end = point(at: location, clamp: true) else { return }
        if hypot(location.x - start.view.x, location.y - start.view.y) < MirrorMetrics.gestureDragThreshold {
            gesture?(.tap, start.gesture, start.gesture)
        } else {
            gesture?(.drag, start.gesture, castPoint(end))
        }
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: MirrorCursorPolicy.cursor(showingMarkedText: false))
    }

    override func cursorUpdate(with event: NSEvent) {
        MirrorCursorPolicy.cursor(showingMarkedText: false).set()
    }

    override func mouseEntered(with event: NSEvent) {
        MirrorCursorPolicy.cursor(showingMarkedText: false).set()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: MirrorCursorPolicy.trackingOptions,
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) { forward(event) }
    override func mouseDragged(with event: NSEvent) { forward(event, clamp: true) }
    override func rightMouseDown(with event: NSEvent) { forward(event) }
    override func rightMouseUp(with event: NSEvent) { forward(event, clamp: true) }
    override func rightMouseDragged(with event: NSEvent) { forward(event, clamp: true) }
    override func otherMouseDown(with event: NSEvent) { forward(event) }
    override func otherMouseUp(with event: NSEvent) { forward(event, clamp: true) }
    override func otherMouseDragged(with event: NSEvent) { forward(event, clamp: true) }
    override func scrollWheel(with event: NSEvent) { forward(event) }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        drop != nil && !fileURLs(sender).isEmpty ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool { drop?(fileURLs(sender)) ?? false }

    private func fileURLs(_ sender: any NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private func forward(_ event: NSEvent, clamp: Bool = false) {
        mouse?(event, point(at: convert(event.locationInWindow, from: nil), clamp: clamp))
    }

    private func point(at location: CGPoint, clamp: Bool) -> CGPoint? {
        guard let rect = viewport, clamp || rect.contains(location) else { return nil }
        return CGPoint(x: min(1, max(0, (location.x - rect.minX) / rect.width)),
                       y: min(1, max(0, (location.y - rect.minY) / rect.height)))
    }

    private func castPoint(_ point: CGPoint) -> CastPoint {
        CastPoint(x: UInt32((point.x * CastPoint.scale).rounded()), y: UInt32((point.y * CastPoint.scale).rounded()))
    }
}

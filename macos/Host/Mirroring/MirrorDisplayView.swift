import AppKit

final class MirrorDisplayView: NSView {
    private var start: (gesture: CastPoint, view: CGPoint)?
    var gesture: ((CastGesture, CastPoint, CastPoint) -> Void)?
    var mouse: ((NSEvent, CGPoint?) -> Void)?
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
            layer?.contents = image
            CATransaction.commit()
        }
    }

    var viewport: NSRect? {
        guard let image, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Android screen")
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func reset() {
        start = nil
        gesture = nil
        mouse = nil
        drop = nil
        image = nil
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

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved],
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

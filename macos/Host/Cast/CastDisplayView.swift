import AppKit
import CoreImage.CIFilterBuiltins

enum CastPairingCode {
    static func image(_ url: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(url.utf8)
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}

enum CastMetrics {
    static let windowWidth: CGFloat = 460
    static let windowHeight: CGFloat = 700
    static let minimumWidth: CGFloat = 398
    static let minimumHeight: CGFloat = 540
    static let formWidth: CGFloat = 520
    static let margin: CGFloat = 20
    static let spacing: CGFloat = 12
    static let codeSize: CGFloat = 252
    static let codeMargin: CGFloat = 20
    static let dragThreshold: CGFloat = 4
}

final class CastDisplayView: NSView {
    private var start: (gesture: CastPoint, view: CGPoint)?
    var send: ((CastGesture, CastPoint, CastPoint) -> Void)?
    var image: CGImage? {
        didSet {
            if image?.width != oldValue?.width || image?.height != oldValue?.height { start = nil }
            layer?.contents = image
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("Android screen")
        setAccessibilityHelp("Click or drag to control the phone after enabling control in amirror Helper.")
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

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
        let location = convert(event.locationInWindow, from: nil)
        start = point(at: location, clamp: false).map { ($0, location) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { start = nil }
        let location = convert(event.locationInWindow, from: nil)
        guard let start, let end = point(at: location, clamp: true) else { return }
        if hypot(location.x - start.view.x, location.y - start.view.y) < CastMetrics.dragThreshold {
            send?(.tap, start.gesture, start.gesture)
        } else {
            send?(.drag, start.gesture, end)
        }
    }

    private func point(at location: CGPoint, clamp: Bool) -> CastPoint? {
        guard let image, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale
        let height = CGFloat(image.height) * scale
        let rect = CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
        guard clamp || rect.contains(location) else { return nil }
        let x = min(1, max(0, (location.x - rect.minX) / width))
        let y = min(1, max(0, (location.y - rect.minY) / height))
        return CastPoint(x: UInt32((x * CastPoint.scale).rounded()), y: UInt32((y * CastPoint.scale).rounded()))
    }
}

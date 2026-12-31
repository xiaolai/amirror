import AmirrorCoreFFI
import AppKit
import CoreImage
import CoreVideo
import Metal
import MetalKit

private final class RetainedCVTextures: @unchecked Sendable {
    let y: CVMetalTexture
    let uv: CVMetalTexture
    init(_ y: CVMetalTexture, _ uv: CVMetalTexture) {
        self.y = y
        self.uv = uv
    }
}

/// Demand-driven zero-copy NV12 -> RGB Metal view honoring per-frame VUI `ColorSpaceTag`
/// (`BT.601 | BT.709 | BT.2020`, limited/full range), calling `CVMetalTextureCacheFlush`
/// on every frame commit and resize, and conforming to `NSTextInputClient` for macOS CJK/IME input.
@MainActor
public final class MetalVideoView: MTKView, MTKViewDelegate, @MainActor NSTextInputClient {
    private struct ColorUniforms {
        var matrixKind: UInt32
        var fullRange: UInt32
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 pos [[position]];
        float2 uv;
    };

    struct ColorUniforms {
        uint matrixKind;
        uint fullRange;
    };

    vertex VertexOut nv12Vertex(uint vid [[vertex_id]]) {
        const float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 uvs[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.pos = float4(positions[vid], 0.0, 1.0);
        out.uv = uvs[vid];
        return out;
    }

    fragment float4 nv12Fragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> yTex [[texture(0)]],
        texture2d<float, access::sample> uvTex [[texture(1)]],
        constant ColorUniforms &u [[buffer(0)]]
    ) {
        constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
        float y = yTex.sample(s, in.uv).r;
        float2 cbcr = uvTex.sample(s, in.uv).rg - float2(128.0 / 255.0, 128.0 / 255.0);

        if (u.fullRange == 0u) {
            y = (y - (16.0 / 255.0)) * (255.0 / 219.0);
            cbcr = cbcr * (255.0 / 224.0);
        }

        float r;
        float g;
        float b;
        if (u.matrixKind == 0u) {
            // BT.601
            r = y + 1.4020 * cbcr.y;
            g = y - 0.344136 * cbcr.x - 0.714136 * cbcr.y;
            b = y + 1.7720 * cbcr.x;
        } else if (u.matrixKind == 2u) {
            // BT.2020 NCL
            r = y + 1.4746 * cbcr.y;
            g = y - 0.164553 * cbcr.x - 0.571353 * cbcr.y;
            b = y + 1.8814 * cbcr.x;
        } else {
            // BT.709
            r = y + 1.5748 * cbcr.y;
            g = y - 0.187324 * cbcr.x - 0.468124 * cbcr.y;
            b = y + 1.8556 * cbcr.x;
        }
        return float4(clamp(float3(r, g, b), 0.0, 1.0), 1.0);
    }
    """

    private let commandQueue: MTLCommandQueue?
    private let pipeline: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private let frameLock = NSLock()
    private var latestFrame: DecodedVideoFrame?
    private var showingMarkedText = false
    private var markedTextStorage = NSAttributedString()
    private var markedSelection = NSRange(location: 0, length: 0)
    private var lastAnchor = NSPoint.zero
    private var currentKeyEvent: NSEvent?
    private var locallyForwardedDownKeys = Set<UInt16>()
    private let jpegImageView = NSImageView()
    private let dropHighlightView = NSView()
    private let markedBadgeContainer = NSView()
    private let markedBadgeLabel = NSTextField(labelWithString: "")

    /// When true (default), physical key down/up events are forwarded directly over UHID/SDK
    /// with zero IME interception (matching Porthole). When false, printable keys flow through
    /// macOS IME (Pinyin/Shuangpin).
    public var directHidKeyMode: Bool = true
    public var trackpadGesturesEnabled: Bool = true
    /// Disabled in read-only Phone Camera mode (`control=false`).
    public var inputForwardingEnabled: Bool = true
    public var isSdkKeyboardMode: (() -> Bool)?
    public var onPointerEvent: ((NSEvent) -> Void)?
    public var onMagnifyEvent: ((NSEvent) -> Void)?
    public var onRotateEvent: ((NSEvent) -> Void)?
    public var onSmartMagnifyEvent: ((NSEvent) -> Void)?
    public var onThreeFingerTouches: (([(id: AnyHashable, x: Double, y: Double)]) -> Void)?
    public var onThreeFingerCancel: (() -> Void)?
    public var onOptionScrollEvent: ((NSEvent) -> Void)?
    public var onOptionScrollReset: (() -> Void)?
    public var onGesturesCancelled: (() -> Void)?
    public var onNavAction: ((UInt32) -> Void)?
    public var onFilesDropped: (([URL]) -> Void)?
    public var onKeyEvent: ((NSEvent, Bool) -> Void)?
    public var onFlagsChangedEvent: ((NSEvent) -> Void)?
    public var onTextCommit: ((String) -> Void)?
    public var onMarkedTextChanged: ((String?) -> Void)?
    public var onFocusLost: (() -> Void)?

    public func isDropHighlightVisibleForTesting() -> Bool {
        !dropHighlightView.isHidden
    }

    public func forwardedDownKeyCountForTesting() -> Int {
        locallyForwardedDownKeys.count
    }

    public func isMarkedBadgeVisibleForTesting() -> Bool {
        !markedBadgeContainer.isHidden
    }

    public func markedBadgeTextForTesting() -> String {
        markedBadgeLabel.stringValue
    }

    public init(frame: CGRect) {
        let gpu = MTLCreateSystemDefaultDevice()
        self.commandQueue = gpu?.makeCommandQueue()
        if let gpu,
           let lib = try? gpu.makeLibrary(source: Self.shaderSource, options: nil),
           let vf = lib.makeFunction(name: "nv12Vertex"),
           let ff = lib.makeFunction(name: "nv12Fragment") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vf
            desc.fragmentFunction = ff
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipeline = try? gpu.makeRenderPipelineState(descriptor: desc)
        } else {
            self.pipeline = nil
        }
        super.init(frame: frame, device: gpu)
        if let gpu {
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, gpu, nil, &textureCache)
        }
        isPaused = true
        enableSetNeedsDisplay = true
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        delegate = self
        allowedTouchTypes = [.indirect]
        wantsRestingTouches = false
        lastAnchor = NSPoint(x: frame.midX, y: frame.midY)

        jpegImageView.translatesAutoresizingMaskIntoConstraints = false
        jpegImageView.imageScaling = .scaleProportionallyUpOrDown
        jpegImageView.imageAlignment = .alignCenter
        jpegImageView.isHidden = true
        addSubview(jpegImageView)

        dropHighlightView.translatesAutoresizingMaskIntoConstraints = false
        dropHighlightView.wantsLayer = true
        dropHighlightView.layer?.cornerRadius = AppleDesignTokens.radiusSmall
        dropHighlightView.layer?.borderWidth = AppleDesignTokens.dropBorderWidth
        dropHighlightView.layer?.borderColor = NSColor.controlAccentColor.cgColor
        dropHighlightView.layer?.backgroundColor = NSColor.controlAccentColor
            .withAlphaComponent(AppleDesignTokens.dropOverlayOpacity).cgColor
        dropHighlightView.isHidden = true
        addSubview(dropHighlightView)

        markedBadgeContainer.translatesAutoresizingMaskIntoConstraints = false
        markedBadgeContainer.wantsLayer = true
        markedBadgeContainer.layer?.backgroundColor = NSColor.windowBackgroundColor
            .withAlphaComponent(AppleDesignTokens.badgeOpacity).cgColor
        markedBadgeContainer.layer?.cornerRadius = AppleDesignTokens.radiusSmall
        markedBadgeContainer.layer?.borderWidth = AppleDesignTokens.hairlineStroke
        markedBadgeContainer.layer?.borderColor = NSColor.separatorColor.cgColor
        markedBadgeContainer.isHidden = true

        markedBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        markedBadgeLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        markedBadgeLabel.textColor = .labelColor
        markedBadgeLabel.lineBreakMode = .byTruncatingMiddle
        markedBadgeContainer.addSubview(markedBadgeLabel)
        addSubview(markedBadgeContainer)

        NSLayoutConstraint.activate([
            jpegImageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            jpegImageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            jpegImageView.topAnchor.constraint(equalTo: topAnchor),
            jpegImageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            dropHighlightView.leadingAnchor.constraint(equalTo: leadingAnchor),
            dropHighlightView.trailingAnchor.constraint(equalTo: trailingAnchor),
            dropHighlightView.topAnchor.constraint(equalTo: topAnchor),
            dropHighlightView.bottomAnchor.constraint(equalTo: bottomAnchor),
            markedBadgeLabel.leadingAnchor.constraint(equalTo: markedBadgeContainer.leadingAnchor, constant: AppleDesignTokens.badgeHorizontalPadding),
            markedBadgeLabel.trailingAnchor.constraint(equalTo: markedBadgeContainer.trailingAnchor, constant: -AppleDesignTokens.badgeHorizontalPadding),
            markedBadgeLabel.topAnchor.constraint(equalTo: markedBadgeContainer.topAnchor, constant: AppleDesignTokens.badgeVerticalPadding),
            markedBadgeLabel.bottomAnchor.constraint(equalTo: markedBadgeContainer.bottomAnchor, constant: -AppleDesignTokens.badgeVerticalPadding),
            markedBadgeContainer.centerXAnchor.constraint(equalTo: centerXAnchor),
            markedBadgeContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -AppleDesignTokens.badgeBottomInset),
            markedBadgeContainer.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -AppleDesignTokens.space24),
        ])
        registerForDraggedTypes([.fileURL, .URL])
    }

    public required init(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public func present(frame: DecodedVideoFrame) {
        jpegImageView.isHidden = true
        jpegImageView.image = nil
        frameLock.lock()
        latestFrame = frame
        frameLock.unlock()
        setNeedsDisplay(bounds)
    }

    @discardableResult
    public func presentJpeg(_ data: Data) -> CGSize? {
        guard let image = NSImage(data: data), image.size.width > 1, image.size.height > 1 else {
            return nil
        }
        jpegImageView.image = image
        jpegImageView.isHidden = false
        return image.size
    }

    public func clearPresentation() {
        jpegImageView.isHidden = true
        jpegImageView.image = nil
        frameLock.lock()
        latestFrame = nil
        frameLock.unlock()
        setNeedsDisplay(bounds)
    }

    /// Encodes the latest decoded NV12 `CVPixelBuffer` frame to PNG (used by Phone Camera Snapshot).
    public func captureSnapshotPNG() -> Data? {
        frameLock.lock()
        let pb = latestFrame?.pixelBuffer
        frameLock.unlock()
        guard let pb else { return nil }
        let ciImage = CIImage(cvPixelBuffer: pb)
        let context = CIContext(options: nil)
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else {
            return nil
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }

    public func setMarkedTextActive(_ active: Bool) {
        showingMarkedText = active
        if !active {
            markedBadgeContainer.isHidden = true
            markedBadgeLabel.stringValue = ""
        } else {
            let text = markedTextStorage.string
            markedBadgeLabel.stringValue = text
            markedBadgeContainer.isHidden = text.isEmpty
            markedBadgeContainer.layer?.backgroundColor = NSColor.windowBackgroundColor
                .withAlphaComponent(AppleDesignTokens.badgeOpacity).cgColor
        }
        window?.invalidateCursorRects(for: self)
    }

    public override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: MirrorCursorPolicy.cursor(showingMarkedText: showingMarkedText))
    }

    public override func resignFirstResponder() -> Bool {
        if hasMarkedText() {
            unmarkText()
        }
        locallyForwardedDownKeys.removeAll()
        onFocusLost?()
        return super.resignFirstResponder()
    }

    public override func keyDown(with event: NSEvent) {
        guard inputForwardingEnabled else {
            super.keyDown(with: event)
            return
        }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        if directHidKeyMode {
            // Direct HID mode forwards held keys (e.g. WASD) without IME interception.
            if hasMarkedText() { unmarkText() }
            locallyForwardedDownKeys.insert(event.keyCode)
            onKeyEvent?(event, true)
            return
        }
        // Always route unmodified printable keys through interpretKeyEvents first so macOS IME
        // (Pinyin/Shuangpin) works on UHID-capable devices as well as SDK fallback.
        if !hasMarkedText() && (!mods.isEmpty || KeyMap.isSpecialNavigationOrControlKey(event.keyCode)) {
            locallyForwardedDownKeys.insert(event.keyCode)
            onKeyEvent?(event, true)
            return
        }
        currentKeyEvent = event
        interpretKeyEvents([event])
        currentKeyEvent = nil
    }

    public override func keyUp(with event: NSEvent) {
        guard inputForwardingEnabled else {
            super.keyUp(with: event)
            return
        }
        let wasForwarded = locallyForwardedDownKeys.remove(event.keyCode) != nil
        guard wasForwarded else {
            // Never emit an unmatched ACTION_UP for keys consumed by macOS IME composition.
            return
        }
        onKeyEvent?(event, false)
    }

    public override func flagsChanged(with event: NSEvent) {
        guard inputForwardingEnabled else { return }
        onFlagsChangedEvent?(event)
    }

    public override func mouseDown(with event: NSEvent) {
        guard inputForwardingEnabled else {
            super.mouseDown(with: event)
            return
        }
        if let window, window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        lastAnchor = convert(event.locationInWindow, from: nil)
        onPointerEvent?(event)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard inputForwardingEnabled else { return }
        onPointerEvent?(event)
    }
    public override func mouseUp(with event: NSEvent) {
        guard inputForwardingEnabled else { return }
        onPointerEvent?(event)
    }
    public nonisolated static func shouldInterceptOptionScroll(
        trackpadGesturesEnabled: Bool,
        hasOptionModifier: Bool,
        hasPreciseScrollingDeltas: Bool
    ) -> Bool {
        trackpadGesturesEnabled && hasOptionModifier && hasPreciseScrollingDeltas
    }

    public override func scrollWheel(with event: NSEvent) {
        guard inputForwardingEnabled else { return }
        if Self.shouldInterceptOptionScroll(
            trackpadGesturesEnabled: trackpadGesturesEnabled,
            hasOptionModifier: event.modifierFlags.contains(.option),
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas
        ) {
            // Consume Option+trackpad swipe so Android never receives stray scroll input;
            // discrete mouse wheels (hasPreciseScrollingDeltas == false) keep scrolling normally.
            guard event.momentumPhase.isEmpty else { return }
            onOptionScrollEvent?(event)
            return
        }
        onOptionScrollReset?()
        onPointerEvent?(event)
    }

    public override func magnify(with event: NSEvent) {
        guard inputForwardingEnabled, trackpadGesturesEnabled else {
            onGesturesCancelled?()
            return
        }
        onMagnifyEvent?(event)
    }

    public override func rotate(with event: NSEvent) {
        guard inputForwardingEnabled, trackpadGesturesEnabled else {
            onGesturesCancelled?()
            return
        }
        onRotateEvent?(event)
    }

    public override func smartMagnify(with event: NSEvent) {
        guard inputForwardingEnabled, trackpadGesturesEnabled else { return }
        onSmartMagnifyEvent?(event)
    }

    public override func touchesBegan(with event: NSEvent) {
        forwardIndirectTouches(event)
    }

    public override func touchesMoved(with event: NSEvent) {
        forwardIndirectTouches(event)
    }

    public override func touchesEnded(with event: NSEvent) {
        forwardIndirectTouches(event)
    }

    public override func touchesCancelled(with event: NSEvent) {
        onThreeFingerCancel?()
    }

    private func forwardIndirectTouches(_ event: NSEvent) {
        guard inputForwardingEnabled, trackpadGesturesEnabled else {
            onThreeFingerCancel?()
            return
        }
        let touching = event.touches(matching: .touching, in: self)
        let samples = touching.map { touch in
            (
                id: Self.touchKey(for: touch),
                x: Double(touch.normalizedPosition.x),
                y: Double(touch.normalizedPosition.y)
            )
        }
        onThreeFingerTouches?(samples)
    }

    private static func touchKey(for touch: NSTouch) -> AnyHashable {
        if let obj = touch.identity as? NSObject {
            return AnyHashable(obj)
        }
        return AnyHashable(ObjectIdentifier(touch.identity as AnyObject))
    }

    public override func rightMouseDown(with event: NSEvent) {
        guard inputForwardingEnabled else {
            super.rightMouseDown(with: event)
            return
        }
        if let window, window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        onNavAction?(0)
    }

    public override func otherMouseDown(with event: NSEvent) {
        guard inputForwardingEnabled, event.buttonNumber == 2 else {
            super.otherMouseDown(with: event)
            return
        }
        if let window, window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        onNavAction?(1)
    }

    // MARK: - NSDraggingDestination

    private func setDropHighlightVisible(_ visible: Bool) {
        if visible {
            dropHighlightView.layer?.borderColor = NSColor.controlAccentColor.cgColor
            dropHighlightView.layer?.backgroundColor = NSColor.controlAccentColor
                .withAlphaComponent(AppleDesignTokens.dropOverlayOpacity).cgColor
        }
        dropHighlightView.isHidden = !visible
    }

    private func hasDropURLs(_ pasteboard: NSPasteboard) -> Bool {
        guard let types = pasteboard.types else { return false }
        return types.contains(.fileURL) || types.contains(.URL)
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard inputForwardingEnabled, hasDropURLs(sender.draggingPasteboard) else {
            setDropHighlightVisible(false)
            return []
        }
        setDropHighlightVisible(true)
        return .copy
    }

    public override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard inputForwardingEnabled, hasDropURLs(sender.draggingPasteboard) else {
            setDropHighlightVisible(false)
            return []
        }
        setDropHighlightVisible(true)
        return .copy
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        setDropHighlightVisible(false)
    }

    public override func draggingEnded(_ sender: NSDraggingInfo) {
        setDropHighlightVisible(false)
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        setDropHighlightVisible(false)
        guard inputForwardingEnabled else { return false }
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]) ?? []
        guard !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }

    @objc public func paste(_ sender: Any?) {
        guard inputForwardingEnabled else { return }
        if let str = NSPasteboard.general.string(forType: .string), !str.isEmpty {
            onTextCommit?(str)
        }
    }

    // MARK: - NSTextInputClient

    public func hasMarkedText() -> Bool {
        markedTextStorage.length > 0
    }

    public func markedRange() -> NSRange {
        hasMarkedText()
            ? NSRange(location: 0, length: markedTextStorage.length)
            : NSRange(location: NSNotFound, length: 0)
    }

    public func selectedRange() -> NSRange {
        markedSelection
    }

    public func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if let attr = string as? NSAttributedString {
            markedTextStorage = attr
        } else if let str = string as? String {
            markedTextStorage = NSAttributedString(string: str)
        } else {
            markedTextStorage = NSAttributedString()
        }
        markedSelection = selectedRange
        let text = markedTextStorage.string
        setMarkedTextActive(markedTextStorage.length > 0)
        onMarkedTextChanged?(text.isEmpty ? nil : text)
        inputContext?.invalidateCharacterCoordinates()
    }

    public func unmarkText() {
        markedTextStorage = NSAttributedString()
        markedSelection = NSRange(location: 0, length: 0)
        setMarkedTextActive(false)
        onMarkedTextChanged?(nil)
        inputContext?.invalidateCharacterCoordinates()
    }

    public func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        [.underlineStyle, .foregroundColor, .backgroundColor]
    }

    public func attributedSubstring(
        forProposedRange range: NSRange,
        actualRange: NSRangePointer?
    ) -> NSAttributedString? {
        guard hasMarkedText() else { return nil }
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: markedTextStorage.length))
        actualRange?.pointee = clamped
        return markedTextStorage.attributedSubstring(from: clamped)
    }

    public func insertText(_ string: Any, replacementRange: NSRange) {
        let text: String
        if let attr = string as? NSAttributedString {
            text = attr.string
        } else if let str = string as? String {
            text = str
        } else {
            text = ""
        }
        unmarkText()
        if !text.isEmpty {
            onTextCommit?(text)
        }
    }

    public func characterIndex(for point: NSPoint) -> Int {
        NSNotFound
    }

    public func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        actualRange?.pointee = range
        let localRect = NSRect(x: lastAnchor.x, y: lastAnchor.y, width: 1, height: NSFont.systemFontSize)
        guard let window else { return localRect }
        return window.convertToScreen(convert(localRect, to: nil))
    }

    public override func doCommand(by selector: Selector) {
        if let ev = currentKeyEvent {
            locallyForwardedDownKeys.insert(ev.keyCode)
            onKeyEvent?(ev, true)
        }
    }

    // MARK: - Metal

    public func flushTextureCache() {
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        flushTextureCache()
    }

    public func draw(in view: MTKView) {
        frameLock.lock()
        let frame = latestFrame
        frameLock.unlock()
        guard let queue = commandQueue,
              let pipeline,
              let cache = textureCache,
              let rpd = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        if let frame {
            let pb = frame.pixelBuffer
            var yCV: CVMetalTexture?
            var uvCV: CVMetalTexture?
            let w = CVPixelBufferGetWidthOfPlane(pb, 0)
            let h = CVPixelBufferGetHeightOfPlane(pb, 0)
            let cw = CVPixelBufferGetWidthOfPlane(pb, 1)
            let ch = CVPixelBufferGetHeightOfPlane(pb, 1)

            let s0 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pb, nil, .r8Unorm, w, h, 0, &yCV
            )
            let s1 = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault, cache, pb, nil, .rg8Unorm, cw, ch, 1, &uvCV
            )
            if s0 == kCVReturnSuccess, s1 == kCVReturnSuccess,
               let yBox = yCV, let uvBox = uvCV,
               let yTex = CVMetalTextureGetTexture(yBox),
               let uvTex = CVMetalTextureGetTexture(uvBox) {
                var uniforms = ColorUniforms(
                    matrixKind: UInt32(frame.colorSpace.matrix.rawValue),
                    fullRange: frame.colorSpace.fullRange ? 1 : 0
                )
                enc.setRenderPipelineState(pipeline)
                enc.setFragmentTexture(yTex, index: 0)
                enc.setFragmentTexture(uvTex, index: 1)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<ColorUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                // Keep CVMetalTexture wrappers alive until GPU command buffer finishes sampling them.
                let retained = RetainedCVTextures(yBox, uvBox)
                cmd.addCompletedHandler { _ in
                    withExtendedLifetime(retained) {}
                }
            }
        }
        enc.endEncoding()
        cmd.present(drawable)
        cmd.commit()
        flushTextureCache()
    }
}

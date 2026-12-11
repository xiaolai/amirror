import CoreGraphics

/// Fixed zoom steps for a mirror window. Sizes stay on the phone's aspect ratio,
/// then clamp to a readable minimum and the screen's visible frame.
enum MirrorWindowZoom {
    /// Fractions of the phone's native resolution, smallest to largest.
    static let steps: [CGFloat] = [0.25, 0.33, 0.50, 0.67, 0.75, 1.00, 1.25, 1.50, 2.00]

    /// Short side of the video, in points. The screen's visible frame wins when it is smaller.
    static let minimumShortSide: CGFloat = 180

    enum Action: Equatable {
        case zoomIn
        case zoomOut
        case actualSize
        case fit
        case factor(CGFloat)
    }

    struct Plan: Equatable {
        var frame: CGRect
        var content: CGSize
        /// Step to store for the device. Fit clears the memory.
        var rememberedFactor: CGFloat?
    }

    /// Next step strictly above `current`, or the largest step when already there.
    static func zoomIn(from current: CGFloat) -> CGFloat {
        steps.first { $0 > current + 0.005 } ?? steps[steps.count - 1]
    }

    /// Next step strictly below `current`, or the smallest step when already there.
    static func zoomOut(from current: CGFloat) -> CGFloat {
        steps.last { $0 < current - 0.005 } ?? steps[0]
    }

    static func plan(nativePixels: CGSize, backingScale: CGFloat, chrome: CGSize,
                     frame: CGRect, visible: CGRect, currentContent: CGSize,
                     action: Action) -> Plan? {
        guard nativePixels.width > 1, nativePixels.height > 1, visible.width > 1, visible.height > 1 else { return nil }
        let scale = backingScale > 0 ? backingScale : 1
        let aspect = nativePixels.width / nativePixels.height
        let nativePoints = CGSize(width: nativePixels.width / scale, height: nativePixels.height / scale)
        let currentFactor = currentContent.width > 1 ? currentContent.width / nativePoints.width : 1
        let requested: CGFloat?
        let bumpMinimum: Bool
        switch action {
        case .zoomIn:
            requested = zoomIn(from: currentFactor)
            bumpMinimum = true
        case .zoomOut:
            requested = zoomOut(from: currentFactor)
            bumpMinimum = true
        case .actualSize:
            requested = 1
            bumpMinimum = true
        case .fit:
            requested = nil
            bumpMinimum = false
        case .factor(let factor):
            guard factor.isFinite, factor > 0 else { return nil }
            requested = min(steps[steps.count - 1], max(steps[0], factor))
            bumpMinimum = true
        }

        let maxContent = CGSize(
            width: max(1, visible.width - max(0, chrome.width)),
            height: max(1, visible.height - max(0, chrome.height))
        )
        var content: CGSize
        if let requested {
            content = CGSize(width: nativePoints.width * requested, height: nativePoints.height * requested)
            if bumpMinimum {
                let short = min(content.width, content.height)
                if short > 0, short < minimumShortSide {
                    let bump = minimumShortSide / short
                    content = CGSize(width: content.width * bump, height: content.height * bump)
                }
            }
        } else {
            let fitScale = min(maxContent.width / nativePoints.width, maxContent.height / nativePoints.height)
            content = CGSize(width: nativePoints.width * fitScale, height: nativePoints.height * fitScale)
        }
        let fitted = min(1, maxContent.width / content.width, maxContent.height / content.height)
        content = CGSize(width: content.width * fitted, height: content.height * fitted)
        content = snapped(content, aspect: aspect, limit: maxContent)

        let size = CGSize(width: content.width + max(0, chrome.width), height: content.height + max(0, chrome.height))
        var origin = CGPoint(x: frame.minX, y: frame.maxY - size.height)
        if origin.x < visible.minX { origin.x = visible.minX }
        if origin.y < visible.minY { origin.y = visible.minY }
        if origin.x + size.width > visible.maxX { origin.x = visible.maxX - size.width }
        if origin.y + size.height > visible.maxY { origin.y = visible.maxY - size.height }
        if origin.x < visible.minX { origin.x = visible.minX }
        if origin.y < visible.minY { origin.y = visible.minY }

        return Plan(
            frame: CGRect(origin: origin, size: size),
            content: content,
            rememberedFactor: requested
        )
    }

    /// One rounding of the width, then the height from the phone's aspect, staying inside `max`.
    private static func snapped(_ content: CGSize, aspect: CGFloat, limit: CGSize) -> CGSize {
        var width = Swift.max(1, content.width.rounded())
        var height = Swift.max(1, (width / aspect).rounded())
        if height > limit.height {
            height = Swift.max(1, limit.height.rounded(.down))
            width = Swift.max(1, (height * aspect).rounded())
        }
        if width > limit.width {
            width = Swift.max(1, limit.width.rounded(.down))
            height = Swift.max(1, (width / aspect).rounded())
        }
        return CGSize(width: width, height: height)
    }
}

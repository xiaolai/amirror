import CoreGraphics

/// Fixed 9-step mirror window zoom math matching `amirror-proto::geometry` and v1.8.2 invariants.
public enum MirrorWindowZoom {
    public static let steps: [CGFloat] = [0.25, 0.33, 0.50, 0.67, 0.75, 1.00, 1.25, 1.50, 2.00]
    public static let minimumShortSide: CGFloat = MirrorMetrics.minimumShortSide
    public static let minimumStepDeltaPoints: CGFloat = MirrorMetrics.minimumStepDeltaPoints
    public static let boundaryTolerancePoints: CGFloat = MirrorMetrics.boundaryTolerancePoints

    public enum Action: Equatable, Sendable {
        case zoomIn
        case zoomOut
        case actualSize
        case fit
        case factor(CGFloat)
    }

    public struct Bounds: Equatable, Sendable {
        public var minContent: CGSize
        public var maxContent: CGSize
    }

    public struct Plan: Equatable, Sendable {
        public var frame: CGRect
        public var content: CGSize
        public var rememberedFactor: CGFloat?
    }

    public static func zoomIn(from current: CGFloat) -> CGFloat {
        steps.first { $0 > current + 0.005 } ?? steps[steps.count - 1]
    }

    public static func zoomOut(from current: CGFloat) -> CGFloat {
        steps.last { $0 < current - 0.005 } ?? steps[0]
    }

    public static func bounds(
        nativePixels: CGSize,
        chrome: CGSize,
        visible: CGRect,
        minimumContentWidth: CGFloat = 0
    ) -> Bounds? {
        guard nativePixels.width > 1, nativePixels.height > 1, visible.width > 1, visible.height > 1 else {
            return nil
        }
        let aspect = nativePixels.width / nativePixels.height
        let available = CGSize(
            width: max(1, visible.width - max(0, chrome.width)),
            height: max(1, visible.height - max(0, chrome.height))
        )
        let fitScale = min(available.width / nativePixels.width, available.height / nativePixels.height)
        let maxContent = snapped(
            CGSize(width: nativePixels.width * fitScale, height: nativePixels.height * fitScale),
            aspect: aspect,
            limit: available
        )
        let shortMin = aspect >= 1
            ? CGSize(width: minimumShortSide * aspect, height: minimumShortSide)
            : CGSize(width: minimumShortSide, height: minimumShortSide / aspect)
        let floorWidth = max(shortMin.width, max(0, minimumContentWidth))
        let rawMin = CGSize(width: floorWidth, height: floorWidth / aspect)
        let minContent: CGSize = (rawMin.width > maxContent.width || rawMin.height > maxContent.height)
            ? maxContent
            : snapped(rawMin, aspect: aspect, limit: maxContent)
        return Bounds(minContent: minContent, maxContent: maxContent)
    }

    public static func plan(
        nativePixels: CGSize,
        backingScale: CGFloat,
        chrome: CGSize,
        frame: CGRect,
        visible: CGRect,
        currentContent: CGSize,
        action: Action,
        minimumContentWidth: CGFloat = 0
    ) -> Plan? {
        guard let limits = bounds(
            nativePixels: nativePixels,
            chrome: chrome,
            visible: visible,
            minimumContentWidth: minimumContentWidth
        ) else {
            return nil
        }
        let scale = max(1, backingScale)
        let aspect = nativePixels.width / nativePixels.height
        let currentFactor = max(0.01, (currentContent.width * scale) / nativePixels.width)
        let targetFactor: CGFloat
        let remembered: CGFloat?
        switch action {
        case .zoomIn:
            targetFactor = zoomIn(from: currentFactor)
            remembered = targetFactor
        case .zoomOut:
            targetFactor = zoomOut(from: currentFactor)
            remembered = targetFactor
        case .actualSize:
            targetFactor = 1.0
            remembered = 1.0
        case .fit:
            targetFactor = (limits.maxContent.width * scale) / nativePixels.width
            remembered = nil
        case let .factor(f):
            targetFactor = max(steps[0], min(steps[steps.count - 1], f))
            remembered = targetFactor
        }

        let desired = CGSize(
            width: (nativePixels.width * targetFactor) / scale,
            height: (nativePixels.height * targetFactor) / scale
        )
        let clamped = snapped(
            CGSize(
                width: max(limits.minContent.width, min(limits.maxContent.width, desired.width)),
                height: max(limits.minContent.height, min(limits.maxContent.height, desired.height))
            ),
            aspect: aspect,
            limit: limits.maxContent
        )
        let curLong = max(currentContent.width, currentContent.height)
        let candLong = max(clamped.width, clamped.height)
        if action == .zoomIn, candLong - curLong < minimumStepDeltaPoints,
           abs(candLong - max(limits.maxContent.width, limits.maxContent.height)) > boundaryTolerancePoints {
            return nil
        }
        let winW = clamped.width + max(0, chrome.width)
        let winH = clamped.height + max(0, chrome.height)
        // Anchor top-left corner and clamp inside visibleFrame.
        let topY = frame.maxY
        let rawX = frame.minX
        let rawY = topY - winH
        let clampedX = max(visible.minX, min(rawX, visible.maxX - winW))
        let clampedY = max(visible.minY, min(rawY, visible.maxY - winH))
        return Plan(
            frame: CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: winW.rounded(), height: winH.rounded()),
            content: clamped,
            rememberedFactor: remembered
        )
    }

    private static func snapped(_ size: CGSize, aspect: CGFloat, limit: CGSize) -> CGSize {
        var w = min(limit.width, max(1, size.width)).rounded()
        var h = (w / aspect).rounded()
        if h > limit.height {
            h = limit.height.rounded(.down)
            w = (h * aspect).rounded(.down)
        }
        return CGSize(width: max(1, w), height: max(1, h))
    }
}

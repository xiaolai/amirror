import CoreGraphics

/// Fixed zoom steps for a mirror window. Sizes stay on the phone's aspect ratio,
/// then clamp to a readable minimum and the screen's visible frame.
enum MirrorWindowZoom {
    /// Fractions of the phone's native resolution, smallest to largest.
    static let steps: [CGFloat] = [0.25, 0.33, 0.50, 0.67, 0.75, 1.00, 1.25, 1.50, 2.00]

    /// Short side of the video, in points. The screen's visible frame wins when it is smaller.
    static let minimumShortSide: CGFloat = 180

    /// Minimum visible long-side change (in points) before stepping to the next preset size.
    static let minimumStepDeltaPoints: CGFloat = 16

    /// Tolerance (in points) when comparing current content size against min/max bounds.
    static let boundaryTolerancePoints: CGFloat = 1.5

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

    struct Bounds: Equatable {
        var minContent: CGSize
        var maxContent: CGSize
    }

    /// Next step strictly above `current`, or the largest step when already there.
    static func zoomIn(from current: CGFloat) -> CGFloat {
        steps.first { $0 > current + 0.005 } ?? steps[steps.count - 1]
    }

    /// Next step strictly below `current`, or the smallest step when already there.
    static func zoomOut(from current: CGFloat) -> CGFloat {
        steps.last { $0 < current - 0.005 } ?? steps[0]
    }

    static func shortcutAction(key: String?, command: Bool, shift: Bool, option: Bool, control: Bool) -> Action? {
        guard command, !option, !control, let normalized = key?.lowercased(), normalized.count == 1 else {
            return nil
        }
        switch normalized {
        case "=", "+":
            return .zoomIn
        case "-":
            return shift ? nil : .zoomOut
        case "0":
            return shift ? nil : .actualSize
        default:
            return nil
        }
    }

    static func bounds(nativePixels: CGSize, chrome: CGSize, visible: CGRect,
                       minimumContentWidth: CGFloat = 0) -> Bounds? {
        guard nativePixels.width > 1, nativePixels.height > 1, visible.width > 1, visible.height > 1 else { return nil }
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
        let minContent: CGSize
        if rawMin.width > maxContent.width || rawMin.height > maxContent.height {
            minContent = maxContent
        } else {
            minContent = snapped(rawMin, aspect: aspect, limit: maxContent)
        }
        return Bounds(minContent: minContent, maxContent: maxContent)
    }

    static func canZoomIn(nativePixels: CGSize, backingScale: CGFloat, chrome: CGSize,
                          visible: CGRect, currentContent: CGSize,
                          minimumContentWidth: CGFloat = 0) -> Bool {
        guard let planned = plan(
            nativePixels: nativePixels, backingScale: backingScale, chrome: chrome,
            frame: CGRect(origin: visible.origin, size: currentContent), visible: visible,
            currentContent: currentContent, action: .zoomIn,
            minimumContentWidth: minimumContentWidth
        ) else { return false }
        return planned.content.width > currentContent.width + boundaryTolerancePoints
            || planned.content.height > currentContent.height + boundaryTolerancePoints
    }

    static func canZoomOut(nativePixels: CGSize, backingScale: CGFloat, chrome: CGSize,
                           visible: CGRect, currentContent: CGSize,
                           minimumContentWidth: CGFloat = 0) -> Bool {
        guard let planned = plan(
            nativePixels: nativePixels, backingScale: backingScale, chrome: chrome,
            frame: CGRect(origin: visible.origin, size: currentContent), visible: visible,
            currentContent: currentContent, action: .zoomOut,
            minimumContentWidth: minimumContentWidth
        ) else { return false }
        return planned.content.width < currentContent.width - boundaryTolerancePoints
            || planned.content.height < currentContent.height - boundaryTolerancePoints
    }

    static func constrainFrameSize(_ proposedFrame: CGSize, nativePixels: CGSize,
                                   chrome: CGSize, visible: CGRect,
                                   minimumContentWidth: CGFloat = 0) -> CGSize {
        guard let limits = bounds(nativePixels: nativePixels, chrome: chrome, visible: visible,
                                  minimumContentWidth: minimumContentWidth) else {
            return proposedFrame
        }
        let chromeW = max(0, chrome.width)
        let chromeH = max(0, chrome.height)
        let aspect = nativePixels.width / nativePixels.height
        let proposedW = max(1, proposedFrame.width - chromeW)
        let proposedH = max(1, proposedFrame.height - chromeH)
        let candidate = aspect >= 1
            ? CGSize(width: proposedW, height: proposedW / aspect)
            : CGSize(width: proposedH * aspect, height: proposedH)
        let enforced: CGSize
        if candidate.width <= limits.minContent.width || candidate.height <= limits.minContent.height {
            enforced = limits.minContent
        } else if candidate.width >= limits.maxContent.width || candidate.height >= limits.maxContent.height {
            enforced = limits.maxContent
        } else {
            enforced = snapped(candidate, aspect: aspect, limit: limits.maxContent)
        }
        return CGSize(width: enforced.width + chromeW, height: enforced.height + chromeH)
    }

    static func plan(nativePixels: CGSize, backingScale: CGFloat, chrome: CGSize,
                     frame: CGRect, visible: CGRect, currentContent: CGSize,
                     action: Action, minimumContentWidth: CGFloat = 0) -> Plan? {
        guard let limits = bounds(nativePixels: nativePixels, chrome: chrome, visible: visible,
                                  minimumContentWidth: minimumContentWidth) else { return nil }
        let scale = backingScale > 0 ? backingScale : 1
        let aspect = nativePixels.width / nativePixels.height
        let nativePoints = CGSize(width: nativePixels.width / scale, height: nativePixels.height / scale)
        let currentFactor = currentContent.width > 1 ? currentContent.width / nativePoints.width : 1
        let maxContent = limits.maxContent

        func contentForFactor(_ factor: CGFloat, bumpMinimum: Bool) -> CGSize {
            var content = CGSize(width: nativePoints.width * factor, height: nativePoints.height * factor)
            if bumpMinimum {
                if content.width < limits.minContent.width || content.height < limits.minContent.height {
                    content = limits.minContent
                }
            }
            let fitted = min(1, maxContent.width / content.width, maxContent.height / content.height)
            content = CGSize(width: content.width * fitted, height: content.height * fitted)
            return snapped(content, aspect: aspect, limit: maxContent)
        }

        let currentLong = max(currentContent.width, currentContent.height)
        let requested: CGFloat?
        let content: CGSize

        switch action {
        case .zoomIn:
            var chosenFactor = zoomIn(from: currentFactor)
            var chosenContent = contentForFactor(chosenFactor, bumpMinimum: true)
            for step in steps where step > currentFactor + 0.005 {
                let candidate = contentForFactor(step, bumpMinimum: true)
                let candidateLong = max(candidate.width, candidate.height)
                let atMax = candidate.width >= maxContent.width - boundaryTolerancePoints
                    && candidate.height >= maxContent.height - boundaryTolerancePoints
                if candidateLong >= currentLong + minimumStepDeltaPoints || atMax {
                    chosenFactor = step
                    chosenContent = candidate
                    break
                }
                chosenFactor = step
                chosenContent = candidate
            }
            // If presets top out below screen max (e.g. Low-bandwidth stream on a large display), allow growing to fit.
            if chosenContent.width <= currentContent.width + boundaryTolerancePoints,
               chosenContent.height <= currentContent.height + boundaryTolerancePoints,
               maxContent.width > currentContent.width + boundaryTolerancePoints
               || maxContent.height > currentContent.height + boundaryTolerancePoints {
                chosenContent = maxContent
                chosenFactor = maxContent.width / nativePoints.width
            }
            requested = chosenFactor
            content = chosenContent

        case .zoomOut:
            var chosenFactor = zoomOut(from: currentFactor)
            var chosenContent = contentForFactor(chosenFactor, bumpMinimum: true)
            for step in steps.reversed() where step < currentFactor - 0.005 {
                let candidate = contentForFactor(step, bumpMinimum: true)
                let candidateLong = max(candidate.width, candidate.height)
                let atMin = candidate.width <= limits.minContent.width + boundaryTolerancePoints
                    && candidate.height <= limits.minContent.height + boundaryTolerancePoints
                if candidateLong <= currentLong - minimumStepDeltaPoints || atMin {
                    chosenFactor = step
                    chosenContent = candidate
                    break
                }
                chosenFactor = step
                chosenContent = candidate
            }
            // If presets bottom out above minimumShortSide (e.g. unfolded tablet), allow shrinking to minimumShortSide.
            if chosenContent.width >= currentContent.width - boundaryTolerancePoints,
               chosenContent.height >= currentContent.height - boundaryTolerancePoints,
               currentContent.width > limits.minContent.width + boundaryTolerancePoints
               || currentContent.height > limits.minContent.height + boundaryTolerancePoints {
                chosenContent = limits.minContent
                chosenFactor = limits.minContent.width / nativePoints.width
            }
            requested = chosenFactor
            content = chosenContent

        case .actualSize:
            requested = 1
            content = contentForFactor(1, bumpMinimum: true)

        case .fit:
            requested = nil
            content = maxContent

        case .factor(let factor):
            guard factor.isFinite, factor > 0 else { return nil }
            requested = factor
            content = contentForFactor(factor, bumpMinimum: true)
        }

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

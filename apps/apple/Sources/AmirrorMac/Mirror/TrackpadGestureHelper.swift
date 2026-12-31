import AmirrorCoreFFI
import Foundation

/// Thin AppKit-free wrappers delegating swipe dominance math strictly to Rust `InputEngine`.
public enum TrackpadGestureHelper {
    public static let actionBack: UInt32 = 0
    public static let actionHome: UInt32 = 1
    public static let actionRecents: UInt32 = 2
    public static let actionExpandNotifications: UInt32 = 3

    public static let threeFingerThreshold: Double = 0.12
    public static let optionScrollThresholdPoints: Double = 48.0
    public static let axisDominanceRatio: Double = 1.5
    public static let doubleTapDelayNanoseconds: UInt64 = 60_000_000

    public static func clampNormalizedPoint(x: Double, y: Double) -> (x: Double, y: Double) {
        (x.isFinite ? max(0.0, min(1.0, x)) : 0.5, y.isFinite ? max(0.0, min(1.0, y)) : 0.5)
    }

    public static func dominantSwipeAction(
        dx: Double,
        dy: Double,
        threshold: Double,
        dominanceRatio: Double = axisDominanceRatio,
        client: AmirrorCoreClient
    ) -> UInt32? {
        client.inputSwipeAction(dx: dx, dy: dy, threshold: threshold, dominanceRatio: dominanceRatio)
    }
}

/// Pure state machine tracking normalized 3-finger indirect trackpad touches (`y` increases upward).
public struct ThreeFingerSwipeTracker {
    public let threshold: Double
    public let dominanceRatio: Double
    private let client: AmirrorCoreClient

    private var activeIds: Set<AnyHashable> = []
    private var startCentroid: (x: Double, y: Double)?
    private var fired = false

    public init(
        client: AmirrorCoreClient,
        threshold: Double = TrackpadGestureHelper.threeFingerThreshold,
        dominanceRatio: Double = TrackpadGestureHelper.axisDominanceRatio
    ) {
        self.client = client
        self.threshold = threshold
        self.dominanceRatio = dominanceRatio
    }

    public var isTracking: Bool { startCentroid != nil }

    public mutating func reset() {
        activeIds.removeAll()
        startCentroid = nil
        fired = false
    }

    public mutating func update(touches: [(id: AnyHashable, x: Double, y: Double)]) -> UInt32? {
        guard touches.count == 3, touches.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            reset(); return nil
        }
        let ids = Set(touches.map(\.id))
        guard ids.count == 3 else { reset(); return nil }
        let cx = touches.reduce(0.0) { $0 + $1.x } / 3.0
        let cy = touches.reduce(0.0) { $0 + $1.y } / 3.0
        guard let start = startCentroid, activeIds == ids else {
            activeIds = ids; startCentroid = (cx, cy); fired = false; return nil
        }
        guard !fired, let action = TrackpadGestureHelper.dominantSwipeAction(
            dx: cx - start.x, dy: cy - start.y, threshold: threshold, dominanceRatio: dominanceRatio, client: client
        ) else { return nil }
        fired = true
        return action
    }
}

/// Zero-conflict fallback tracker for `⌥` + 2-finger trackpad swipes.
public struct OptionScrollSwipeTracker {
    public let thresholdPoints: Double
    public let dominanceRatio: Double
    private let client: AmirrorCoreClient

    private var accumulatedDx: Double = 0
    private var accumulatedDy: Double = 0
    private var fired = false

    public init(
        client: AmirrorCoreClient,
        thresholdPoints: Double = TrackpadGestureHelper.optionScrollThresholdPoints,
        dominanceRatio: Double = TrackpadGestureHelper.axisDominanceRatio
    ) {
        self.client = client
        self.thresholdPoints = thresholdPoints
        self.dominanceRatio = dominanceRatio
    }

    public mutating func reset() {
        accumulatedDx = 0; accumulatedDy = 0; fired = false
    }

    public mutating func consume(
        deltaX: Double,
        deltaY: Double,
        isDirectionInvertedFromDevice: Bool,
        isMomentum: Bool,
        isBegan: Bool = false,
        isEndedOrCancelled: Bool = false
    ) -> UInt32? {
        if isMomentum { return nil }
        if isEndedOrCancelled { reset(); return nil }
        if isBegan { reset() }
        guard !fired, deltaX.isFinite, deltaY.isFinite else { return nil }
        let factor: Double = isDirectionInvertedFromDevice ? -1.0 : 1.0
        accumulatedDx += -(deltaX * factor)
        accumulatedDy += deltaY * factor
        guard let action = TrackpadGestureHelper.dominantSwipeAction(
            dx: accumulatedDx, dy: accumulatedDy, threshold: thresholdPoints, dominanceRatio: dominanceRatio, client: client
        ) else { return nil }
        fired = true
        return action
    }
}

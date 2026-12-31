import AmirrorCoreFFI
@testable import AmirrorMac
import Foundation
import XCTest

final class TrackpadGestureHelperTests: XCTestCase {
    private func requireCoreClient() throws -> AmirrorCoreClient {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        return try AmirrorCoreClient(libraryPath: env)
    }

    func testCombinedPinchAndRotateSharesPointersAndAngleMath() throws {
        var helper = PinchGestureHelper(client: try requireCoreClient())
        // Begin pinch at center (0.5, 0.5)
        let down = helper.begin(anchorX: 0.5, anchorY: 0.5, source: .magnify)
        XCTAssertEqual(down.map(\.pointerId), [1, 2])
        XCTAssertEqual(down.map(\.action), [0, 0])
        XCTAssertEqual(helper.angleRadians, 0.0, accuracy: 0.0001)

        // Starting rotate while pinch is already active must NOT emit duplicate ACTION_DOWN.
        let rotateBegan = helper.begin(anchorX: 0.5, anchorY: 0.5, source: .rotate)
        XCTAssertTrue(rotateBegan.isEmpty)

        // +90° CCW in AppKit maps to -90° in Y-down screen space:
        // first = (0.5, 0.5 + r), second = (0.5, 0.5 - r).
        let rot90 = helper.rotate(degrees: 90.0)
        XCTAssertEqual(rot90.map(\.pointerId), [1, 2])
        XCTAssertEqual(rot90.map(\.action), [2, 2])
        XCTAssertEqual(rot90[0].x, 0.5, accuracy: 0.0001)
        XCTAssertEqual(rot90[0].y, 0.5 + helper.halfSpan, accuracy: 0.0001)
        XCTAssertEqual(rot90[1].x, 0.5, accuracy: 0.0001)
        XCTAssertEqual(rot90[1].y, 0.5 - helper.halfSpan, accuracy: 0.0001)

        // Magnify while rotated preserves angle and expands along rotated axis.
        let zoom = helper.change(magnification: 0.5)
        XCTAssertEqual(zoom[0].x, 0.5, accuracy: 0.0001)
        XCTAssertEqual(zoom[0].y, 0.5 + helper.halfSpan, accuracy: 0.0001)
        XCTAssertEqual(zoom[1].y, 0.5 - helper.halfSpan, accuracy: 0.0001)

        // Ending only magnify keeps gesture alive until rotate also ends.
        XCTAssertTrue(helper.end(source: .magnify).isEmpty)
        XCTAssertTrue(helper.isActive)

        let ups = helper.end(source: .rotate)
        XCTAssertEqual(ups.map(\.pointerId), [2, 1])
        XCTAssertEqual(ups.map(\.action), [1, 1])
        XCTAssertFalse(helper.isActive)
        XCTAssertEqual(helper.angleRadians, 0.0, accuracy: 0.0001)
    }

    func testRotateCanStartGestureWithoutPriorMagnifyAndClampsEdges() throws {
        var helper = PinchGestureHelper(client: try requireCoreClient())
        let events = helper.rotate(degrees: -90.0, anchorX: 0.5, anchorY: 0.02)
        // First 2 are ACTION_DOWN at initial angle 0; next 2 are ACTION_MOVE rotated CW (+90° Y-down).
        XCTAssertEqual(events.count, 4)
        XCTAssertEqual(events[0].action, 0)
        XCTAssertEqual(events[1].action, 0)
        XCTAssertEqual(events[2].action, 2)
        XCTAssertEqual(events[3].action, 2)
        XCTAssertEqual(events[2].y, 0.0, accuracy: 0.0001) // clamped from 0.02 - 0.12
        XCTAssertEqual(events[3].y, 0.14, accuracy: 0.0001) // 0.02 + 0.12
        XCTAssertTrue(helper.isActive)

        let forceUp = helper.end()
        XCTAssertEqual(forceUp.map(\.pointerId), [2, 1])
        XCTAssertEqual(forceUp.map(\.action), [1, 1])
        XCTAssertEqual(helper.angleRadians, 0.0, accuracy: 0.0001)
    }

    func testAspectRatioPreservingPinchRotateOnPortrait1080x2400() throws {
        let w = 1080.0
        let h = 2400.0
        func pixelDistance(_ pts: [PinchGestureHelper.PointerPoint]) -> Double {
            let dx = (pts[1].x - pts[0].x) * w
            let dy = (pts[1].y - pts[0].y) * h
            return hypot(dx, dy)
        }

        var helper = PinchGestureHelper(client: try requireCoreClient())
        let start = helper.begin(anchorX: 0.5, anchorY: 0.5, source: .magnify, displayWidth: w, displayHeight: h)
        let d0 = pixelDistance(start)
        XCTAssertEqual(d0, 2.0 * MirrorMetrics.pinchInitialHalfSpan * min(w, h), accuracy: 0.01)

        let rot45 = helper.rotate(degrees: 45.0)
        XCTAssertEqual(pixelDistance(rot45), d0, accuracy: 0.01)

        let rot90 = helper.rotate(degrees: 45.0)
        XCTAssertEqual(pixelDistance(rot90), d0, accuracy: 0.01)
        // Pure vertical separation along Y-axis should be ~259.2px, NOT 576px (2.22x zoom).
        XCTAssertEqual(abs(rot90[0].y - rot90[1].y) * h, d0, accuracy: 0.01)
        XCTAssertEqual(abs(rot90[0].x - rot90[1].x) * w, 0.0, accuracy: 0.01)
    }

    func testOptionScrollInterceptRequiresPreciseTrackpadDeltas() {
        XCTAssertTrue(
            MetalVideoView.shouldInterceptOptionScroll(
                trackpadGesturesEnabled: true,
                hasOptionModifier: true,
                hasPreciseScrollingDeltas: true
            )
        )
        // Discrete mouse wheels keep scrolling Android normally even with Option held.
        XCTAssertFalse(
            MetalVideoView.shouldInterceptOptionScroll(
                trackpadGesturesEnabled: true,
                hasOptionModifier: true,
                hasPreciseScrollingDeltas: false
            )
        )
        XCTAssertFalse(
            MetalVideoView.shouldInterceptOptionScroll(
                trackpadGesturesEnabled: false,
                hasOptionModifier: true,
                hasPreciseScrollingDeltas: true
            )
        )
        XCTAssertFalse(
            MetalVideoView.shouldInterceptOptionScroll(
                trackpadGesturesEnabled: true,
                hasOptionModifier: false,
                hasPreciseScrollingDeltas: true
            )
        )
    }

    func testThreeFingerSwipeAllDirectionsDominanceLatchAndResets() throws {
        let client = try requireCoreClient()
        func fingers(dx: Double, dy: Double) -> [(id: AnyHashable, x: Double, y: Double)] {
            [
                (AnyHashable("a"), 0.4 + dx, 0.5 + dy),
                (AnyHashable("b"), 0.5 + dx, 0.5 + dy),
                (AnyHashable("c"), 0.6 + dx, 0.5 + dy),
            ]
        }

        // Up -> Home (1)
        var t1 = ThreeFingerSwipeTracker(client: client)
        XCTAssertNil(t1.update(touches: fingers(dx: 0, dy: 0)))
        XCTAssertNil(t1.update(touches: fingers(dx: 0, dy: 0.08))) // below 0.12
        XCTAssertEqual(t1.update(touches: fingers(dx: 0, dy: 0.15)), TrackpadGestureHelper.actionHome)
        // Single-fire latch
        XCTAssertNil(t1.update(touches: fingers(dx: 0, dy: 0.30)))
        // Finger count != 3 resets cleanly
        XCTAssertNil(t1.update(touches: Array(fingers(dx: 0, dy: 0.30).prefix(2))))
        XCTAssertFalse(t1.isTracking)

        // Down -> Expand Notification Shade (3)
        var t2 = ThreeFingerSwipeTracker(client: client)
        XCTAssertNil(t2.update(touches: fingers(dx: 0, dy: 0)))
        XCTAssertEqual(t2.update(touches: fingers(dx: 0, dy: -0.15)), TrackpadGestureHelper.actionExpandNotifications)

        // Right -> Back (0)
        var t3 = ThreeFingerSwipeTracker(client: client)
        XCTAssertNil(t3.update(touches: fingers(dx: 0, dy: 0)))
        XCTAssertEqual(t3.update(touches: fingers(dx: 0.15, dy: 0)), TrackpadGestureHelper.actionBack)

        // Left -> Recents (2)
        var t4 = ThreeFingerSwipeTracker(client: client)
        XCTAssertNil(t4.update(touches: fingers(dx: 0, dy: 0)))
        XCTAssertEqual(t4.update(touches: fingers(dx: -0.15, dy: 0)), TrackpadGestureHelper.actionRecents)

        // Ambiguous diagonal (< 1.5x dominance) rejected
        var t5 = ThreeFingerSwipeTracker(client: client)
        XCTAssertNil(t5.update(touches: fingers(dx: 0, dy: 0)))
        XCTAssertNil(t5.update(touches: fingers(dx: 0.12, dy: 0.10)))
        // Reset clears tracking
        t5.reset()
        XCTAssertFalse(t5.isTracking)
        // 4 fingers ignored/resets
        var four = fingers(dx: 0, dy: 0)
        four.append((AnyHashable("d"), 0.7, 0.5))
        XCTAssertNil(t5.update(touches: four))
        XCTAssertFalse(t5.isTracking)
    }

    func testOptionScrollSwipeNaturalAndNonNaturalMomentumAndLatch() throws {
        let client = try requireCoreClient()
        // Natural scrolling ON (isDirectionInvertedFromDevice == true):
        // Swipe UP -> scrollingDeltaY < 0 -> Home (1)
        var natural = OptionScrollSwipeTracker(client: client)
        XCTAssertNil(natural.consume(deltaX: 0, deltaY: -20, isDirectionInvertedFromDevice: true, isMomentum: false, isBegan: true))
        // Momentum ignored even with huge delta
        XCTAssertNil(natural.consume(deltaX: 0, deltaY: -100, isDirectionInvertedFromDevice: true, isMomentum: true))
        XCTAssertEqual(
            natural.consume(deltaX: 0, deltaY: -30, isDirectionInvertedFromDevice: true, isMomentum: false),
            TrackpadGestureHelper.actionHome
        )
        // Single-fire latch
        XCTAssertNil(natural.consume(deltaX: 0, deltaY: -60, isDirectionInvertedFromDevice: true, isMomentum: false))
        // Ended resets cleanly
        XCTAssertNil(natural.consume(deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: true, isMomentum: false, isEndedOrCancelled: true))
        // Swipe DOWN -> scrollingDeltaY > 0 -> Shade (3)
        XCTAssertEqual(
            natural.consume(deltaX: 0, deltaY: 50, isDirectionInvertedFromDevice: true, isMomentum: false),
            TrackpadGestureHelper.actionExpandNotifications
        )
        natural.reset()
        // Swipe RIGHT -> scrollingDeltaX > 0 -> Back (0)
        XCTAssertEqual(
            natural.consume(deltaX: 50, deltaY: 0, isDirectionInvertedFromDevice: true, isMomentum: false),
            TrackpadGestureHelper.actionBack
        )
        natural.reset()
        // Swipe LEFT -> scrollingDeltaX < 0 -> Recents (2)
        XCTAssertEqual(
            natural.consume(deltaX: -50, deltaY: 0, isDirectionInvertedFromDevice: true, isMomentum: false),
            TrackpadGestureHelper.actionRecents
        )

        // Natural scrolling OFF (isDirectionInvertedFromDevice == false):
        var classic = OptionScrollSwipeTracker(client: client)
        // Swipe UP -> scrollingDeltaY > 0 -> Home (1)
        XCTAssertEqual(
            classic.consume(deltaX: 0, deltaY: 50, isDirectionInvertedFromDevice: false, isMomentum: false),
            TrackpadGestureHelper.actionHome
        )
        classic.reset()
        // Swipe DOWN -> scrollingDeltaY < 0 -> Shade (3)
        XCTAssertEqual(
            classic.consume(deltaX: 0, deltaY: -50, isDirectionInvertedFromDevice: false, isMomentum: false),
            TrackpadGestureHelper.actionExpandNotifications
        )
        classic.reset()
        // Swipe RIGHT -> scrollingDeltaX < 0 -> Back (0)
        XCTAssertEqual(
            classic.consume(deltaX: -50, deltaY: 0, isDirectionInvertedFromDevice: false, isMomentum: false),
            TrackpadGestureHelper.actionBack
        )
        classic.reset()
        // Swipe LEFT -> scrollingDeltaX > 0 -> Recents (2)
        XCTAssertEqual(
            classic.consume(deltaX: 50, deltaY: 0, isDirectionInvertedFromDevice: false, isMomentum: false),
            TrackpadGestureHelper.actionRecents
        )
        classic.reset()
        // Diagonal rejected
        XCTAssertNil(classic.consume(deltaX: 40, deltaY: 40, isDirectionInvertedFromDevice: false, isMomentum: false))
    }

    func testDoubleTapClampNormalizedPoint() {
        let clampedLow = TrackpadGestureHelper.clampNormalizedPoint(x: -0.2, y: -1.0)
        XCTAssertEqual(clampedLow.x, 0.0)
        XCTAssertEqual(clampedLow.y, 0.0)
        let clampedHigh = TrackpadGestureHelper.clampNormalizedPoint(x: 1.5, y: 2.0)
        XCTAssertEqual(clampedHigh.x, 1.0)
        XCTAssertEqual(clampedHigh.y, 1.0)
        let clampedNaN = TrackpadGestureHelper.clampNormalizedPoint(x: .nan, y: .infinity)
        XCTAssertEqual(clampedNaN.x, 0.5)
        XCTAssertEqual(clampedNaN.y, 0.5)
    }

    @MainActor
    func testTrackpadGesturesSettingPersistencePropagationAndGating() throws {
        let suite = "local.adbmirror.gestures3969.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(coreClient: nil, defaults: defaults)
        XCTAssertTrue(state.trackpadGesturesEnabled)

        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            state.trackpadGesturesEnabled = false
            XCTAssertEqual(defaults.bool(forKey: AppState.Keys.trackpadGesturesEnabled), false)
            let reloaded = AppState(coreClient: nil, defaults: defaults)
            XCTAssertFalse(reloaded.trackpadGesturesEnabled)
            return
        }

        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        let controller = MirrorWindowController(
            title: "Gesture Test",
            deviceSerial: "SER_GESTURE",
            displayId: 0,
            client: client,
            mirrorSessionId: sid
        )
        defer {
            controller.window?.orderOut(nil)
            _ = client.releaseMirrorSession(sid)
        }
        let view = controller.videoViewForTesting()
        XCTAssertEqual(view.allowedTouchTypes, [.indirect])
        XCTAssertFalse(view.wantsRestingTouches)

        state.mirrorWindows[sid] = controller
        state.trackpadGesturesEnabled = false
        XCTAssertFalse(controller.trackpadGesturesEnabled)
        XCTAssertFalse(view.trackpadGesturesEnabled)
        XCTAssertFalse(defaults.bool(forKey: AppState.Keys.trackpadGesturesEnabled))

        // Disabled toggle blocks double-tap dispatch even when connected.
        final class TapLog: @unchecked Sendable {
            let lock = NSLock()
            var events: [(pointerId: UInt64, action: UInt32, x: Double, y: Double)] = []
            var targetCount: Int?
            var onReachTarget: (@Sendable () -> Void)?

            func append(pointerId: UInt64, action: UInt32, x: Double, y: Double) {
                var fire: (@Sendable () -> Void)?
                lock.lock()
                events.append((pointerId, action, x, y))
                if let targetCount, events.count == targetCount {
                    fire = onReachTarget
                    onReachTarget = nil
                }
                lock.unlock()
                fire?()
            }

            func snapshot() -> [(pointerId: UInt64, action: UInt32, x: Double, y: Double)] {
                lock.lock()
                defer { lock.unlock() }
                return events
            }
        }
        let tapLog = TapLog()
        controller.setSessionConnectedForTesting(true)
        controller.onMultiTouchDispatchForTesting = { pid, action, _, _, x, y, _ in
            tapLog.append(pointerId: pid, action: action, x: x, y: y)
        }
        controller.dispatchDoubleTap(at: (x: 1.5, y: -0.2))
        Thread.sleep(forTimeInterval: 0.08)
        XCTAssertTrue(tapLog.snapshot().isEmpty)

        // Re-enabling propagates live and allows double-tap using finger pointer ID (not mouse).
        state.trackpadGesturesEnabled = true
        XCTAssertTrue(controller.trackpadGesturesEnabled)
        XCTAssertTrue(view.trackpadGesturesEnabled)
        let exp = expectation(description: "double tap emits 4 finger pointer events")
        tapLog.lock.lock()
        tapLog.targetCount = 4
        tapLog.onReachTarget = { exp.fulfill() }
        tapLog.lock.unlock()
        controller.dispatchDoubleTap(at: (x: 1.5, y: -0.2))
        wait(for: [exp], timeout: 1.0)
        let recorded = tapLog.snapshot()
        XCTAssertEqual(recorded.map(\.action), [0, 1, 0, 1])
        XCTAssertEqual(recorded.map(\.pointerId), Array(repeating: MirrorMetrics.pinchPointerIdFirst, count: 4))
        XCTAssertTrue(recorded.allSatisfy { $0.x == 1.0 && $0.y == 0.0 })

        state.mirrorWindows.removeValue(forKey: sid)
    }
}

import AmirrorCoreFFI
@testable import AmirrorMac
import AppKit
import Foundation
import XCTest

final class ClipboardAndFocusTests: XCTestCase {
    @MainActor
    func testMetalVideoViewAcceptsFirstMouseAndRestoresFirstResponderOnMouseDown() throws {
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 640),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 640))
        let videoView = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 640))
        let otherField = NSTextField(frame: NSRect(x: 10, y: 10, width: 120, height: 24))
        host.addSubview(videoView)
        host.addSubview(otherField)
        win.contentView = host
        win.makeFirstResponder(otherField)

        XCTAssertTrue(videoView.acceptsFirstMouse(for: nil))
        XCTAssertFalse(win.firstResponder === videoView)

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: NSPoint(x: 160, y: 320),
            modifierFlags: [],
            timestamp: 0,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        var pointerSawVideoFocused = false
        videoView.onPointerEvent = { _ in
            pointerSawVideoFocused = (win.firstResponder === videoView)
        }
        videoView.mouseDown(with: down)

        XCTAssertTrue(win.firstResponder === videoView)
        XCTAssertTrue(pointerSawVideoFocused)
    }

    @MainActor
    func testMirrorWindowControllerRestoresFocusOnBecomeKeyAndTriggersUnicodeHook() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        let controller = MirrorWindowController(
            title: "Focus Test",
            deviceSerial: "SER_FOCUS",
            displayId: 0,
            client: client,
            mirrorSessionId: sid
        )
        defer {
            controller.window?.orderOut(nil)
            _ = client.releaseMirrorSession(sid)
        }

        let win = try XCTUnwrap(controller.window)
        let videoView = controller.videoViewForTesting()
        let otherField = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        win.contentView?.addSubview(otherField)
        XCTAssertTrue(win.makeFirstResponder(otherField))
        XCTAssertFalse(win.firstResponder === videoView)

        controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: win))
        XCTAssertTrue(win.firstResponder === videoView)

        var suppressed: [String] = []
        controller.onBeforeUnicodePaste = { suppressed.append($0) }
        controller.injectText("hello")
        controller.injectText("你好世界")
        let longAscii = String(repeating: "a", count: 301)
        controller.injectText(longAscii)
        XCTAssertEqual(suppressed, ["你好世界", longAscii])
    }

    @MainActor
    func testMirrorWindowControllerForwardsPointerAndScrollEventsWithoutException() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let sid = client.allocMirrorSession()
        let controller = MirrorWindowController(
            title: "Pointer Test",
            deviceSerial: "SER_PTR",
            displayId: 0,
            client: client,
            mirrorSessionId: sid
        )
        defer {
            controller.window?.orderOut(nil)
            _ = client.releaseMirrorSession(sid)
        }

        let win = try XCTUnwrap(controller.window)
        let videoView = controller.videoViewForTesting()
        let pt = NSPoint(x: videoView.bounds.midX, y: videoView.bounds.midY)
        let winPt = videoView.convert(pt, to: nil)

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var events: [(kind: UInt32, action: UInt32, w: Int32, h: Int32, x: Double, y: Double, rc: Int32)] = []
        }
        let box = Box()
        let done = expectation(description: "pointer and scroll events reach amirror_send_input")
        done.expectedFulfillmentCount = 4
        controller.onPointerDispatchForTesting = { kind, action, w, h, x, y, rc in
            box.lock.lock()
            box.events.append((kind, action, w, h, x, y, rc))
            box.lock.unlock()
            done.fulfill()
        }
        let statusExp = expectation(description: "non-zero sendInput rc surfaced")
        let statusLock = NSLock()
        var sawStatus = false
        controller.onStatusMessage = { msg in
            statusLock.lock()
            let first = !sawStatus
            sawStatus = true
            statusLock.unlock()
            if first {
                XCTAssertTrue(msg.contains("-4"), "unexpected status message: \(msg)")
                statusExp.fulfill()
            }
        }

        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: winPt,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let drag = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged,
            location: NSPoint(x: winPt.x + 12, y: winPt.y - 8),
            modifierFlags: [],
            timestamp: 0.01,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: winPt.x + 12, y: winPt.y - 8),
            modifierFlags: [],
            timestamp: 0.02,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 0
        ))
        let cgScroll = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: 10,
            wheel2: -4,
            wheel3: 0
        ))
        let scroll = try XCTUnwrap(NSEvent(cgEvent: cgScroll))

        // Exercise the real MetalVideoView -> MirrorWindowController.forwardPointer chain (no stub).
        videoView.mouseDown(with: down)
        videoView.mouseDragged(with: drag)
        videoView.mouseUp(with: up)
        videoView.scrollWheel(with: scroll)

        wait(for: [done, statusExp], timeout: 5.0)
        box.lock.lock()
        let got = box.events
        box.lock.unlock()

        XCTAssertEqual(got.count, 4)
        XCTAssertEqual(got[0].kind, 0)
        XCTAssertEqual(got[0].action, 0)
        XCTAssertGreaterThan(got[0].w, 0)
        XCTAssertGreaterThan(got[0].h, 0)
        XCTAssertEqual(got[0].x, 0.5, accuracy: 0.01)
        XCTAssertEqual(got[0].y, 0.5, accuracy: 0.01)
        XCTAssertEqual(got[0].rc, -4)

        XCTAssertEqual(got[1].kind, 0)
        XCTAssertEqual(got[1].action, 2)
        XCTAssertEqual(got[1].rc, -4)

        XCTAssertEqual(got[2].kind, 0)
        XCTAssertEqual(got[2].action, 1)
        XCTAssertEqual(got[2].rc, -4)

        XCTAssertEqual(got[3].kind, 1)
        XCTAssertEqual(got[3].action, 0)
        XCTAssertEqual(got[3].rc, -4)
    }

    func testClipboardWireCodecRoundTripsAndValidatesBounds() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let textPayload = Data("你好，ClipboardAgent!".utf8)
        let pngPayload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        let ackPayload = Data([1])

        let encodedText = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeText, payload: textPayload, client: client)
        let encodedPng = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeImagePng, payload: pngPayload, client: client)
        let encodedAck = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeAck, payload: ackPayload, client: client)
        let encodedPing = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typePing, client: client)

        XCTAssertEqual(encodedPing, Data([5, 0, 0, 0, 0]))
        XCTAssertEqual(encodedAck, Data([4, 0, 0, 0, 1, 1]))

        var stream = Data()
        stream.append(encodedText)
        stream.append(encodedPng)
        stream.append(encodedAck)
        stream.append(encodedPing)

        var cursor = stream.startIndex
        let (f1, c1) = try ClipboardWireCodec.decode(Data(stream[cursor...]), client: client)
        cursor += c1
        let (f2, c2) = try ClipboardWireCodec.decode(Data(stream[cursor...]), client: client)
        cursor += c2
        let (f3, c3) = try ClipboardWireCodec.decode(Data(stream[cursor...]), client: client)
        cursor += c3
        let (f4, c4) = try ClipboardWireCodec.decode(Data(stream[cursor...]), client: client)
        cursor += c4
        XCTAssertEqual(cursor, stream.endIndex)
        XCTAssertEqual(f1, ClipboardWireFrame(type: ClipboardWireCodec.typeText, payload: textPayload))
        XCTAssertEqual(f1.text, "你好，ClipboardAgent!")
        XCTAssertEqual(f2, ClipboardWireFrame(type: ClipboardWireCodec.typeImagePng, payload: pngPayload))
        XCTAssertEqual(f3, ClipboardWireFrame(type: ClipboardWireCodec.typeAck, payload: ackPayload))
        XCTAssertEqual(f4, ClipboardWireFrame(type: ClipboardWireCodec.typePing, payload: Data()))

        // Direct AmirrorCoreClient typed wrapper assertions (text + ack_ok).
        let decText = try client.clipWireDecode(bytes: encodedText)
        XCTAssertTrue(decText.ok)
        XCTAssertEqual(decText.text, "你好，ClipboardAgent!")
        let decAck = try client.clipWireDecode(bytes: encodedAck)
        XCTAssertTrue(decAck.ok)
        XCTAssertEqual(decAck.ackOk, true)

        // Reject invalid types, non-PNG payloads, and out-of-bounds lengths via Rust core.
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: 99, payload: Data([1]), client: client))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeText, payload: Data(), client: client))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(
            type: ClipboardWireCodec.typeText,
            payload: Data(count: ClipboardWireCodec.maxTextBytes + 1),
            client: client
        ))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeImagePng, payload: Data(), client: client))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeImagePng, payload: Data("not a png".utf8), client: client))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeUriClip, payload: Data(), client: client))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(
            type: ClipboardWireCodec.typeUriClip,
            payload: Data(count: ClipboardWireCodec.maxUriBytes + 1),
            client: client
        ))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeAck, payload: Data(), client: client))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typePing, payload: Data([1]), client: client))

        // Reject corrupted high-bit length header.
        XCTAssertThrowsError(try ClipboardWireCodec.decode(
            Data([ClipboardWireCodec.typeText, 0xFF, 0xFF, 0xFF, 0xFF]),
            client: client
        ))

        // PNG magic validation via Rust core.
        XCTAssertTrue(ClipboardWireCodec.isValidPng(pngPayload, client: client))
        XCTAssertFalse(ClipboardWireCodec.isValidPng(Data("not a png".utf8), client: client))
    }

    @MainActor
    func testClipboardAgentBridgeSuppressionAndIncomingPrivacy() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        let bridge = ClipboardAgentBridge(coreClient: client, isTestEnvironment: true)
        var accepted = true
        var locked = false
        bridge.isScreenLocked = { locked }
        bridge.shouldAcceptIncoming = { _ in accepted }

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        // Transient Unicode IME paste echo suppressed within TTL, allowed after expiry.
        bridge.suppressIncomingText("你好世界", duration: 2.5, now: t0)
        var received: [String] = []
        XCTAssertFalse(bridge.evaluateIncomingText(Data("你好世界".utf8), now: t0.addingTimeInterval(0.5)) {
            received.append($0)
        })
        XCTAssertTrue(bridge.evaluateIncomingText(Data("其他文本".utf8), now: t0.addingTimeInterval(0.5)) {
            received.append($0)
        })
        XCTAssertTrue(bridge.evaluateIncomingText(Data("你好世界".utf8), now: t0.addingTimeInterval(3.0)) {
            received.append($0)
        })
        XCTAssertEqual(received, ["其他文本", "你好世界"])

        // Locked screen and mode == off block incoming text and PNG.
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01])
        locked = true
        XCTAssertFalse(bridge.evaluateIncomingText(Data("secret".utf8), now: t0) { _ in XCTFail("should drop") })
        XCTAssertFalse(bridge.evaluateIncomingPng(png, now: t0) { _ in XCTFail("should drop") })
        locked = false
        accepted = false
        XCTAssertFalse(bridge.evaluateIncomingText(Data("off-mode".utf8), now: t0) { _ in XCTFail("should drop") })
        XCTAssertFalse(bridge.evaluateIncomingPng(png, now: t0) { _ in XCTFail("should drop") })
        accepted = true
        var receivedPng: [Data] = []
        XCTAssertTrue(bridge.evaluateIncomingPng(png, now: t0) { receivedPng.append($0) })
        XCTAssertEqual(receivedPng, [png])

        // Invalid PNG magic dropped even when allowed.
        XCTAssertFalse(bridge.evaluateIncomingPng(Data("bad-image".utf8), now: t0) { _ in XCTFail("should drop") })

        // Env override lookup for amirror-clipboard-agent.jar
        let fm = FileManager.default
        let tmpJar = fm.temporaryDirectory.appendingPathComponent("test-clip-\(UUID().uuidString).jar")
        try Data([0x50, 0x4B]).write(to: tmpJar)
        defer { try? fm.removeItem(at: tmpJar) }
        XCTAssertEqual(
            ClipboardAgentBridge.locateClipboardAgentJarPath(
                env: ["AMIRROR_CLIPBOARD_AGENT_JAR": tmpJar.path],
                cwd: "/nonexistent"
            ),
            tmpJar.path
        )
    }

    @MainActor
    func testAppStateClipboardAgentStatusTransitions() throws {
        let suite = "local.adbmirror.clipstatus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let missingState = AppState(coreClient: nil, defaults: defaults, clipboardAgentBundled: false)
        XCTAssertFalse(missingState.clipboardAgentBundled)
        XCTAssertFalse(missingState.clipboardAgentAvailable)
        XCTAssertEqual(missingState.clipboardAgentStatus, .unavailable("Bundled amirror-clipboard-agent.jar missing"))

        let bundledState = AppState(coreClient: nil, defaults: defaults, clipboardAgentBundled: true)
        XCTAssertTrue(bundledState.clipboardAgentBundled)
        XCTAssertFalse(bundledState.clipboardAgentAvailable)
        XCTAssertEqual(bundledState.clipboardAgentStatus, .bundledIdle)

        bundledState.handleClipboardAgentStateChange(serial: "DEV1", status: .starting)
        XCTAssertFalse(bundledState.clipboardAgentAvailable)
        XCTAssertEqual(bundledState.clipboardAgentStatus, .starting)

        bundledState.handleClipboardAgentStateChange(serial: "DEV1", status: .active)
        XCTAssertTrue(bundledState.clipboardAgentAvailable)
        XCTAssertEqual(bundledState.clipboardAgentStatus, .active)

        bundledState.handleClipboardAgentStateChange(serial: "DEV1", status: .unavailable("ping timeout"))
        XCTAssertFalse(bundledState.clipboardAgentAvailable)
        XCTAssertEqual(bundledState.clipboardAgentStatus, .unavailable("ping timeout"))

        bundledState.handleClipboardAgentStateChange(serial: "DEV1", status: .active)
        XCTAssertTrue(bundledState.clipboardAgentAvailable)
        bundledState.clipboardSyncMode = "off"
        XCTAssertFalse(bundledState.clipboardAgentAvailable)
        XCTAssertEqual(bundledState.clipboardAgentStatus, .bundledIdle)
    }

    @MainActor
    func testClipAgentRustOpsAndBridgeLifecycleFailClosed() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)

        let st = try client.clipAgentStatus(serial: "NON_EXISTENT")
        XCTAssertTrue(st.ok)
        XCTAssertEqual(st.active, false)
        XCTAssertNil(st.status)

        let stopped = try client.clipAgentStop(serial: "NON_EXISTENT")
        XCTAssertTrue(stopped.ok)
        XCTAssertEqual(stopped.stoppedCount, 0)
        XCTAssertEqual(stopped.stale, false)

        // Stale expected_gen / expected_epoch rejected atomically via AmirrorCoreClient.
        let staleGenStop = try client.clipAgentStop(serial: "NON_EXISTENT", expectedGen: 999_999)
        XCTAssertTrue(staleGenStop.ok)
        XCTAssertEqual(staleGenStop.stoppedCount, 0)
        XCTAssertEqual(staleGenStop.stale, true)

        let staleEpochStop = try client.clipAgentStop(expectedEpoch: 999_999)
        XCTAssertTrue(staleEpochStop.ok)
        XCTAssertEqual(staleEpochStop.stoppedCount, 0)
        XCTAssertEqual(staleEpochStop.stale, true)

        // ClipAgentStartResult decodes optional gen & epoch cleanly.
        let decodedStart = try JSONDecoder().decode(
            AmirrorCoreClient.ClipAgentStartResult.self,
            from: Data(#"{"ok":true,"gen":42,"epoch":3}"#.utf8)
        )
        XCTAssertTrue(decodedStart.ok)
        XCTAssertEqual(decodedStart.gen, 42)
        XCTAssertEqual(decodedStart.epoch, 3)

        let sendRes = try client.clipAgentSendText(serial: "NON_EXISTENT", text: "hi")
        XCTAssertFalse(sendRes.ok)

        let pollRes = try client.clipAgentPoll(serial: "NON_EXISTENT", maxItems: 8)
        XCTAssertFalse(pollRes.ok)

        let bridge = ClipboardAgentBridge(coreClient: client, isTestEnvironment: true)
        bridge.stop(serial: "NON_EXISTENT")
        bridge.stopAll()
        XCTAssertEqual(bridge.activeSessionCountForTesting(), 0)
        XCTAssertFalse(bridge.isActive(serial: "NON_EXISTENT"))

        // (a) Redundant stop(serial:) must preserve the already-queued Rust cleanup token.
        let gate = AgentLifecycleGate()
        let startA = gate.beginStart(serial: "A")
        let stopA = try XCTUnwrap(gate.markStopped(serial: "A", forceRustStop: true))
        XCTAssertFalse(gate.isRunCurrent(serial: "A", gen: startA))
        XCTAssertNil(gate.markStopped(serial: "A", forceRustStop: false))
        XCTAssertNil(gate.markStopped(serial: "A", forceRustStop: true))
        XCTAssertTrue(gate.isStopCurrent(serial: "A", gen: stopA))
        gate.finishStop(serial: "A", gen: stopA)

        // (b) stopAll() queued before beginStart("A") must NOT kill the newly started "A",
        // while still stopping previously running "B".
        _ = gate.beginStart(serial: "A")
        _ = gate.beginStart(serial: "B")
        let (globalGen, serialStops) = gate.markStoppedAll(activeSerials: ["A", "B"])
        let stopMap = Dictionary(uniqueKeysWithValues: serialStops.map { ($0.serial, $0.gen) })
        let oldStopA = try XCTUnwrap(stopMap["A"])
        let oldStopB = try XCTUnwrap(stopMap["B"])
        let newStartA = gate.beginStart(serial: "A")
        XCTAssertFalse(gate.isGlobalStopCurrent(globalGen))
        XCTAssertTrue(gate.isRunCurrent(serial: "A", gen: newStartA))
        XCTAssertFalse(gate.isStopCurrent(serial: "A", gen: oldStopA))
        XCTAssertTrue(gate.isStopCurrent(serial: "B", gen: oldStopB))

        // (c) Final queued events in an inactive poll response (ok:true, active:false) drain before teardown.
        var timeline: [String] = []
        bridge.isScreenLocked = { false }
        bridge.shouldAcceptIncoming = { _ in true }
        let drainGen = bridge.seedActiveSessionForTesting(
            serial: "SER_DRAIN",
            onStateChange: { status in
                if case .unavailable = status {
                    timeline.append("state:unavailable")
                }
            },
            onReceiveText: { text in
                timeline.append("event:\(text)")
            }
        )
        bridge.handlePollResult(
            .success(AmirrorCoreClient.ClipAgentPollResult(
                ok: true,
                events: [.text("final-clip")],
                active: false,
                droppedEvents: 0,
                error: "EOF"
            )),
            serial: "SER_DRAIN",
            generation: drainGen
        )
        XCTAssertEqual(timeline, ["event:final-clip", "state:unavailable"])
        XCTAssertFalse(bridge.hasSession(serial: "SER_DRAIN"))

        // (d) stop()/stopAll() while a start is pending (rustGen == nil) must NEVER emit an
        // unconditional Rust stop; active sessions with rustGen only stop their own generation.
        var dispatchedStops: [(serial: String, expectedGen: UInt64?)] = []
        bridge.stopDispatchOverrideForTesting = { serial, expectedGen in
            dispatchedStops.append((serial: serial, expectedGen: expectedGen))
        }
        _ = bridge.seedActiveSessionForTesting(serial: "PENDING_1", rustGen: nil, onStateChange: { _ in })
        bridge.stop(serial: "PENDING_1")
        XCTAssertTrue(dispatchedStops.isEmpty)
        _ = bridge.seedActiveSessionForTesting(serial: "PENDING_2", rustGen: nil, onStateChange: { _ in })
        _ = bridge.seedActiveSessionForTesting(serial: "ACTIVE_42", rustGen: 42, onStateChange: { _ in })
        bridge.stopAll()
        XCTAssertEqual(dispatchedStops.count, 1)
        XCTAssertEqual(dispatchedStops[0].serial, "ACTIVE_42")
        XCTAssertEqual(dispatchedStops[0].expectedGen, 42)

        // (e) Stopping a pending replacement over an active session inherits and stops the prior rustGen.
        dispatchedStops.removeAll()
        _ = bridge.seedActiveSessionForTesting(serial: "REPLACE_ME", rustGen: 77, onStateChange: { _ in })
        _ = bridge.beginPendingReplacementForTesting(serial: "REPLACE_ME", allowImages: true, onStateChange: { _ in })
        bridge.stop(serial: "REPLACE_ME")
        XCTAssertEqual(dispatchedStops.count, 1)
        XCTAssertEqual(dispatchedStops[0].serial, "REPLACE_ME")
        XCTAssertEqual(dispatchedStops[0].expectedGen, 77)

        dispatchedStops.removeAll()
        _ = bridge.seedActiveSessionForTesting(serial: "REPLACE_ALL", rustGen: 88, onStateChange: { _ in })
        _ = bridge.beginPendingReplacementForTesting(serial: "REPLACE_ALL", allowImages: true, onStateChange: { _ in })
        bridge.stopAll()
        XCTAssertEqual(dispatchedStops.count, 1)
        XCTAssertEqual(dispatchedStops[0].serial, "REPLACE_ALL")
        XCTAssertEqual(dispatchedStops[0].expectedGen, 88)
    }
}

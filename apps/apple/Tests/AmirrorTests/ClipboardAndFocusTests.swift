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
        let textPayload = Data("你好，ClipboardAgent!".utf8)
        let pngPayload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01])
        let ackPayload = Data([1])

        let encodedText = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeText, payload: textPayload)
        let encodedPng = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeImagePng, payload: pngPayload)
        let encodedAck = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeAck, payload: ackPayload)
        let encodedPing = try ClipboardWireCodec.encode(type: ClipboardWireCodec.typePing)

        XCTAssertEqual(encodedPing, Data([5, 0, 0, 0, 0]))
        XCTAssertEqual(encodedAck, Data([4, 0, 0, 0, 1, 1]))

        let pipe = Pipe()
        pipe.fileHandleForWriting.write(encodedText)
        pipe.fileHandleForWriting.write(encodedPng)
        pipe.fileHandleForWriting.write(encodedAck)
        pipe.fileHandleForWriting.write(encodedPing)
        try pipe.fileHandleForWriting.close()

        let f1 = try ClipboardWireCodec.readFrame(from: pipe.fileHandleForReading)
        let f2 = try ClipboardWireCodec.readFrame(from: pipe.fileHandleForReading)
        let f3 = try ClipboardWireCodec.readFrame(from: pipe.fileHandleForReading)
        let f4 = try ClipboardWireCodec.readFrame(from: pipe.fileHandleForReading)
        XCTAssertEqual(f1, ClipboardWireFrame(type: ClipboardWireCodec.typeText, payload: textPayload))
        XCTAssertEqual(f1.text, "你好，ClipboardAgent!")
        XCTAssertEqual(f2, ClipboardWireFrame(type: ClipboardWireCodec.typeImagePng, payload: pngPayload))
        XCTAssertEqual(f3, ClipboardWireFrame(type: ClipboardWireCodec.typeAck, payload: ackPayload))
        XCTAssertEqual(f4, ClipboardWireFrame(type: ClipboardWireCodec.typePing, payload: Data()))

        // Reject invalid types and out-of-bounds lengths.
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: 99, payload: Data([1])))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeText, payload: Data()))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(
            type: ClipboardWireCodec.typeText,
            payload: Data(count: ClipboardWireCodec.maxTextBytes + 1)
        ))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeImagePng, payload: Data()))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeUriClip, payload: Data()))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(
            type: ClipboardWireCodec.typeUriClip,
            payload: Data(count: ClipboardWireCodec.maxUriBytes + 1)
        ))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typeAck, payload: Data()))
        XCTAssertThrowsError(try ClipboardWireCodec.encode(type: ClipboardWireCodec.typePing, payload: Data([1])))

        // Reject corrupted high-bit length header.
        let badPipe = Pipe()
        badPipe.fileHandleForWriting.write(Data([ClipboardWireCodec.typeText, 0xFF, 0xFF, 0xFF, 0xFF]))
        try badPipe.fileHandleForWriting.close()
        XCTAssertThrowsError(try ClipboardWireCodec.readFrame(from: badPipe.fileHandleForReading))

        // PNG magic validation
        XCTAssertTrue(ClipboardWireCodec.isValidPng(pngPayload))
        XCTAssertFalse(ClipboardWireCodec.isValidPng(Data("not a png".utf8)))
    }

    @MainActor
    func testClipboardAgentBridgeSuppressionAndIncomingPrivacy() throws {
        let bridge = ClipboardAgentBridge(isTestEnvironment: true)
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

    func testBridgeSessionSingleOwnershipPreventsDoubleCloseAndStaleWrites() {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        let sockFd = fds[0]
        let peerFd = fds[1]
        defer { Darwin.close(peerFd) }

        let session = BridgeSessionState(
            serial: "SER_FD",
            adbPath: "/usr/bin/adb",
            socketName: "amirror_clip_test0001",
            allowImages: false,
            generation: UUID()
        )
        XCTAssertTrue(session.setSocketFd(sockFd))
        XCTAssertTrue(session.acquireReadLoopFd(sockFd))

        // Stopping while the read loop holds a ref shuts down the socket without closing prematurely.
        let extracted = session.markStoppedAndExtract()
        XCTAssertEqual(extracted.fd, sockFd)
        XCTAssertFalse(extracted.shouldCloseFd)
        session.closeOwnedFd(extracted.fd, closeNow: extracted.shouldCloseFd)
        XCTAssertNotEqual(fcntl(sockFd, F_GETFD), -1, "fd MUST remain open until read loop releases its ref")

        // Stale generation clear and writes after stop are safe no-ops.
        session.clearSocketFdIfMatching(sockFd)
        session.enqueueWrite(Data([5, 0, 0, 0, 0]))

        // Releasing the read loop ref closes sockFd strictly once on writeQueue.
        session.releaseReadLoopFd(sockFd)
        session.writeQueue.sync {}
        XCTAssertEqual(fcntl(sockFd, F_GETFD), -1, "sockFd MUST be closed once after final ref release")

        // Duplicate clear after final close must not touch a newly allocated fd reusing the number.
        let replacement = Darwin.dup(peerFd)
        XCTAssertGreaterThanOrEqual(replacement, 0)
        defer { Darwin.close(replacement) }
        session.clearSocketFdIfMatching(sockFd)
        session.enqueueWrite(Data([5, 0, 0, 0, 0]))
        session.writeQueue.sync {}
        XCTAssertNotEqual(fcntl(replacement, F_GETFD), -1, "unrelated replacement fd MUST stay open")

        // Calling setSocketFd on an already-stopped session closes the passed fd once and returns false.
        let lateFd = Darwin.dup(peerFd)
        XCTAssertGreaterThanOrEqual(lateFd, 0)
        XCTAssertFalse(session.setSocketFd(lateFd))
        XCTAssertEqual(fcntl(lateFd, F_GETFD), -1)
    }
}

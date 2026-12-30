import AmirrorCoreFFI
@testable import AmirrorMac
import AppKit
import CAmirrorCore
import XCTest

final class AmirrorMacTests: XCTestCase {
    func testAbiConstantsMatchHeaders() {
        XCTAssertEqual(SPINA_KERNEL_ABI_VERSION, 1)
        XCTAssertEqual(AMIRROR_MEDIA_ABI_VERSION, 1)
        XCTAssertEqual(SpinaDefaults.maxClipboardBytes, 262_130)
        XCTAssertTrue(SpinaKernelBridge.verifyAbiVersion(1))
    }

    func testMenuCommandsPreserveReconnectOnCommandR() {
        let reconnect = MenuCommandCatalog.shortcut(.reconnectDevice)
        let rotate = MenuCommandCatalog.shortcut(.rotate)
        XCTAssertEqual(reconnect?.key, "r")
        XCTAssertEqual(reconnect?.modifiers, [.command])
        XCTAssertEqual(rotate?.key, "r")
        XCTAssertEqual(rotate?.modifiers, [.command, .shift])
    }

    func testMirrorCursorPolicyOnlyShowsIBeamDuringMarkedText() {
        XCTAssertEqual(MirrorCursorPolicy.pointer(showingMarkedText: false), .arrow)
        XCTAssertEqual(MirrorCursorPolicy.pointer(showingMarkedText: true), .iBeam)
    }

    func testMirrorWindowZoomStepsAndFloors() {
        XCTAssertEqual(MirrorWindowZoom.steps, [0.25, 0.33, 0.50, 0.67, 0.75, 1.00, 1.25, 1.50, 2.00])
        XCTAssertEqual(MirrorWindowZoom.minimumShortSide, 180)
        XCTAssertEqual(MirrorWindowZoom.minimumStepDeltaPoints, 16)
        XCTAssertEqual(MirrorWindowZoom.zoomIn(from: 1.0), 1.25)
        XCTAssertEqual(MirrorWindowZoom.zoomOut(from: 1.0), 0.75)

        let planned = MirrorWindowZoom.plan(
            nativePixels: CGSize(width: 1080, height: 2400),
            backingScale: 2,
            chrome: CGSize(width: 0, height: 28),
            frame: CGRect(x: 100, y: 100, width: 400, height: 800),
            visible: CGRect(x: 0, y: 0, width: 1512, height: 900),
            currentContent: CGSize(width: 360, height: 800),
            action: .fit
        )
        XCTAssertNotNil(planned)
        XCTAssertNil(planned?.rememberedFactor)
        XCTAssertLessThanOrEqual(planned?.frame.maxY ?? 9999, 900)
    }

    @MainActor
    func testMenuBarRepairRemovesFormatMenu() {
        let main = NSMenu(title: "Main")
        main.addItem(NSMenuItem(title: "File", action: nil, keyEquivalent: ""))
        main.addItem(NSMenuItem(title: "Format", action: nil, keyEquivalent: ""))
        main.addItem(NSMenuItem(title: "Window", action: nil, keyEquivalent: ""))
        MenuBarRepair.apply(to: main, hasActiveMirror: false)
        XCTAssertFalse(main.items.contains { $0.title == "Format" })
        XCTAssertNotNil(main.items.first { $0.title == "View" })
        XCTAssertNotNil(main.items.first { $0.title == "Device" })
    }

    func testLiveCoreLibraryLoadsWhenConfigured() throws {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        let client = try AmirrorCoreClient(libraryPath: env)
        XCTAssertEqual(client.kernelAbiVersion, 1)
        XCTAssertEqual(client.mediaAbiVersion, 1)
        XCTAssertGreaterThan(client.sessionId, 0)
        var pcm = [Float](repeating: 1.0, count: 8)
        let frames = client.readAudioFrames(into: &pcm, frameCount: 4)
        XCTAssertEqual(frames, 0)
        XCTAssertEqual(pcm, [Float](repeating: 0.0, count: 8))
    }
}

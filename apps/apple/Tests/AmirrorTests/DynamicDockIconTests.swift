import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AmirrorMac

final class DynamicDockIconTests: XCTestCase {
    private func makeSolidImage(
        width: Int,
        height: Int,
        red: UInt8,
        green: UInt8,
        blue: UInt8,
        alpha: UInt8 = 255
    ) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let ptr = ctx.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for i in stride(from: 0, to: width * height * 4, by: 4) {
            ptr[i] = red
            ptr[i + 1] = green
            ptr[i + 2] = blue
            ptr[i + 3] = alpha
        }
        return ctx.makeImage()!
    }

    private func makeTriStripeImage(width: Int, height: Int, vertical: Bool) -> CGImage {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let ptr = ctx.data!.bindMemory(to: UInt8.self, capacity: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let coord = vertical ? y : x
                let limit = vertical ? height : width
                if coord < limit / 4 {
                    ptr[offset] = 255; ptr[offset + 1] = 0; ptr[offset + 2] = 0; ptr[offset + 3] = 255
                } else if coord >= (limit * 3) / 4 {
                    ptr[offset] = 0; ptr[offset + 1] = 0; ptr[offset + 2] = 255; ptr[offset + 3] = 255
                } else {
                    ptr[offset] = 0; ptr[offset + 1] = 255; ptr[offset + 2] = 0; ptr[offset + 3] = 255
                }
            }
        }
        return ctx.makeImage()!
    }

    private func pixelRGBA(of image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2], pixel[3])
    }

    private func alphaBounds(of image: CGImage, threshold: UInt8) -> (minX: Int, minY: Int, maxX: Int, maxY: Int)? {
        let width = image.width
        let height = image.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1
        for y in 0..<height {
            for x in 0..<width {
                let alpha = bytes[(y * width + x) * 4 + 3]
                if alpha > threshold {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return (minX, minY, maxX, maxY)
    }

    private func loadResourceOverlay(named name: String) throws -> CGImage {
        let testFile = URL(fileURLWithPath: #filePath)
        let appleDir = testFile
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let overlayURL = appleDir
            .appendingPathComponent("Resources/DynamicIcon")
            .appendingPathComponent("\(name).png")
        let img = DynamicDockIconCompositor.loadOverlayImage(from: overlayURL)
        return try XCTUnwrap(img, "Missing overlay at \(overlayURL.path)")
    }

    func testCenterSquareCropGeometryAndCenteredPixels() throws {
        let landscape = makeTriStripeImage(width: 400, height: 200, vertical: false)
        let croppedLandscape = try XCTUnwrap(DynamicDockIconCompositor.centerSquareCrop(of: landscape))
        XCTAssertEqual(croppedLandscape.width, 200)
        XCTAssertEqual(croppedLandscape.height, 200)
        for sampleX in [5, 100, 194] {
            let lp = pixelRGBA(of: croppedLandscape, x: sampleX, y: 100)
            XCTAssertGreaterThan(lp.g, 200)
            XCTAssertLessThan(lp.r, 20)
            XCTAssertLessThan(lp.b, 20)
        }

        let portrait = makeTriStripeImage(width: 200, height: 400, vertical: true)
        let croppedPortrait = try XCTUnwrap(DynamicDockIconCompositor.centerSquareCrop(of: portrait))
        XCTAssertEqual(croppedPortrait.width, 200)
        XCTAssertEqual(croppedPortrait.height, 200)
        for sampleY in [5, 100, 194] {
            let pp = pixelRGBA(of: croppedPortrait, x: 100, y: sampleY)
            XCTAssertGreaterThan(pp.g, 200)
            XCTAssertLessThan(pp.r, 20)
            XCTAssertLessThan(pp.b, 20)
        }

        let square = makeSolidImage(width: 300, height: 300, red: 42, green: 99, blue: 210)
        let croppedSquare = try XCTUnwrap(DynamicDockIconCompositor.centerSquareCrop(of: square))
        XCTAssertEqual(croppedSquare.width, 300)
        XCTAssertEqual(croppedSquare.height, 300)
    }

    func testComposeDockIconSquircleBoundsAndTransparency() throws {
        let droid = try loadResourceOverlay(named: "layer2-droid")
        let cable = try loadResourceOverlay(named: "layer3-cable-flat")
        let redWallpaper = makeSolidImage(width: 800, height: 400, red: 220, green: 40, blue: 40)
        let blueWallpaper = makeSolidImage(width: 800, height: 400, red: 30, green: 70, blue: 230)

        let composedRed = try XCTUnwrap(DynamicDockIconCompositor.composeDockIcon(
            wallpaper: redWallpaper,
            droidOverlay: droid,
            cableOverlay: cable,
            canvasSize: 512
        ))
        let composedBlue = try XCTUnwrap(DynamicDockIconCompositor.composeDockIcon(
            wallpaper: blueWallpaper,
            droidOverlay: droid,
            cableOverlay: cable,
            canvasSize: 512
        ))

        XCTAssertEqual(composedRed.width, 512)
        XCTAssertEqual(composedRed.height, 512)
        XCTAssertEqual(pixelRGBA(of: composedRed, x: 0, y: 0).a, 0)

        let bounds = try XCTUnwrap(alphaBounds(of: composedRed, threshold: 128))
        let boundsWidth = bounds.maxX - bounds.minX + 1
        let boundsHeight = bounds.maxY - bounds.minY + 1
        XCTAssertEqual(boundsWidth, 412, accuracy: 3)
        XCTAssertEqual(boundsHeight, 412, accuracy: 3)

        // Confirm wallpaper colors show in the upper-left glass area and upper-right clear area.
        let redUpperRight = pixelRGBA(of: composedRed, x: 350, y: 140)
        let blueUpperRight = pixelRGBA(of: composedBlue, x: 350, y: 140)
        XCTAssertGreaterThan(redUpperRight.r, redUpperRight.b)
        XCTAssertGreaterThan(blueUpperRight.b, blueUpperRight.r)

        // Confirm diagonal glass split: at x=260, y=100 sits left of the diagonal (veiled)
        // while y=200 sits right of the diagonal (unveiled); both are above the Bugdroid.
        let redTopMid = pixelRGBA(of: composedRed, x: 260, y: 100)
        let redLowerMid = pixelRGBA(of: composedRed, x: 260, y: 200)
        XCTAssertGreaterThan(Int(redTopMid.g) + Int(redTopMid.b), Int(redLowerMid.g) + Int(redLowerMid.b))
        // Confirm the left veiled pane still reflects the underlying wallpaper hue.
        let redLeftPane = pixelRGBA(of: composedRed, x: 120, y: 140)
        let blueLeftPane = pixelRGBA(of: composedBlue, x: 120, y: 140)
        XCTAssertGreaterThan(redLeftPane.r, redLeftPane.b)
        XCTAssertGreaterThan(blueLeftPane.b, blueLeftPane.r)
        XCTAssertGreaterThan(Int(redLeftPane.g) + Int(redLeftPane.b), Int(redUpperRight.g) + Int(redUpperRight.b))
    }

    @MainActor
    func testDynamicDockIconPreferenceDefaultsOffAndPersists() {
        let suite = "local.adbmirror.tests.dynamic-icon.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = AppState(defaults: defaults)
        XCTAssertFalse(first.dynamicDockIconEnabled)
        XCTAssertFalse(defaults.bool(forKey: DynamicDockIconController.defaultsKey))

        first.dynamicDockIconEnabled = true
        XCTAssertTrue(defaults.bool(forKey: DynamicDockIconController.defaultsKey))
        first.shutdownAllSessions()

        let second = AppState(defaults: defaults)
        XCTAssertTrue(second.dynamicDockIconEnabled)

        second.dynamicDockIconEnabled = false
        XCTAssertFalse(defaults.bool(forKey: DynamicDockIconController.defaultsKey))
        second.shutdownAllSessions()

        let third = AppState(defaults: defaults)
        XCTAssertFalse(third.dynamicDockIconEnabled)
        third.shutdownAllSessions()
    }

    @MainActor
    func testControllerResetsIconWhenDisabled() {
        let suite = "local.adbmirror.tests.dynamic-icon-reset.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var applied: [NSImage?] = []
        let controller = DynamicDockIconController(
            defaults: defaults,
            isRunningInTests: true,
            applyIcon: { applied.append($0) }
        )
        controller.setEnabled(false)
        XCTAssertEqual(applied.count, 1)
        XCTAssertNil(applied[0])
    }

    func testUnreadableAndCorruptURLsReturnNilSafely() throws {
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("amirror-missing-\(UUID().uuidString).png")
        XCTAssertNil(DynamicDockIconCompositor.loadWallpaperImage(from: missingURL))

        let corruptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("amirror-corrupt-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: corruptURL) }
        try Data("not a valid image payload".utf8).write(to: corruptURL)
        XCTAssertNil(DynamicDockIconCompositor.loadWallpaperImage(from: corruptURL))

        let dirURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("amirror-dir-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dirURL) }
        XCTAssertNil(DynamicDockIconCompositor.loadWallpaperImage(from: dirURL))
    }
}

import AVFoundation
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

private final class WallpaperFrameResultBox: @unchecked Sendable {
    var image: CGImage?
}

public enum DynamicDockIconCompositor {
    public static let defaultCanvasSize = 512
    private static let baseCanvas: CGFloat = 1024.0
    private static let squircleBoxRatio: CGFloat = 824.0 / 1024.0
    private static let splitTopX: CGFloat = 615.0 / 1024.0
    private static let splitBottomX: CGFloat = 225.0 / 1024.0
    private static let hairlineOffsetX: CGFloat = 2.0 / 1024.0
    private static let shadowOffsetYRatio: CGFloat = -8.0 / 1024.0
    private static let shadowBlurRatio: CGFloat = 18.0 / 1024.0
    private static let shadowAlpha: CGFloat = 0.28
    private static let leftVeilAlpha: CGFloat = 0.09
    private static let paneFadeTopAlpha: CGFloat = 0.07
    private static let paneFadeEndYRatio: CGFloat = 0.38
    private static let dividerShadowAlpha: CGFloat = 0.14
    private static let dividerSpecularAlpha: CGFloat = 0.22
    private static let maxDecodePixels: CGFloat = 1024.0
    private static let videoDecodeTimeoutSeconds: Double = 5.0

    /// Crops the largest centered square (`min(w, h) × min(w, h)`).
    public nonisolated static func centerSquareCrop(of image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let side = min(width, height)
        if width == height {
            return image
        }
        let originX = (width - side) / 2
        let originY = (height - side) / 2
        return image.cropping(to: CGRect(x: originX, y: originY, width: side, height: side))
    }

    /// Reads frame 0 from a static/HEIC image or readable video wallpaper without Screen Recording permission.
    public nonisolated static func loadWallpaperImage(from url: URL) -> CGImage? {
        guard url.isFileURL else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return nil
        }

        if let image = loadStaticImage(from: url) {
            return image
        }

        let contentType = UTType(filenameExtension: url.pathExtension)
        if let contentType, contentType.conforms(to: .movie) || contentType.conforms(to: .video) {
            return loadVideoFrame(from: url)
        }
        return nil
    }

    /// Loads an overlay PNG from `Contents/Resources/DynamicIcon/`.
    public nonisolated static func loadOverlayImage(from url: URL) -> CGImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }
        let imageOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateImageAtIndex(source, 0, imageOptions as CFDictionary)
    }

    /// Composites a square-cropped wallpaper with the signature diagonal glass split, Bugdroid, and flat USB cable.
    public nonisolated static func composeDockIcon(
        wallpaper: CGImage,
        droidOverlay: CGImage,
        cableOverlay: CGImage,
        canvasSize: Int = defaultCanvasSize
    ) -> CGImage? {
        guard canvasSize > 0, let croppedWallpaper = centerSquareCrop(of: wallpaper) else {
            return nil
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: canvasSize,
            height: canvasSize,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .high

        let canvas = CGFloat(canvasSize)
        let boxSize = canvas * squircleBoxRatio
        let boxOrigin = (canvas - boxSize) / 2.0
        let boxRect = CGRect(x: boxOrigin, y: boxOrigin, width: boxSize, height: boxSize)
        let squircle = innerSquirclePath(in: boxRect)

        // Cast a subtle Dock shadow behind the continuous squircle plate.
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: canvas * shadowOffsetYRatio),
            blur: canvas * shadowBlurRatio,
            color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: shadowAlpha)
        )
        context.addPath(squircle)
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1))
        context.fillPath()
        context.restoreGState()

        // Clip wallpaper + signature diagonal frosted glass split to the exact inner cable centerline.
        context.saveGState()
        context.addPath(squircle)
        context.clip()
        context.draw(croppedWallpaper, in: boxRect)
        drawGlassSplit(in: context, boxRect: boxRect, colorSpace: colorSpace)
        context.restoreGState()

        // Layer 2 (Bugdroid) beneath Layer 3 (flat white cable perimeter + USB-C plug).
        context.draw(droidOverlay, in: boxRect)
        context.draw(cableOverlay, in: boxRect)

        return context.makeImage()
    }

    private nonisolated static func loadStaticImage(from url: URL) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            return nil
        }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let pixelWidth = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let pixelHeight = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1

        if max(pixelWidth, pixelHeight) > Double(maxDecodePixels) || orientation != 1 {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxDecodePixels),
                kCGImageSourceShouldCacheImmediately: true,
            ]
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
                return thumbnail
            }
        }

        let imageOptions: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateImageAtIndex(source, 0, imageOptions as CFDictionary)
    }

    private nonisolated static func loadVideoFrame(from url: URL) -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxDecodePixels, height: maxDecodePixels)

        let semaphore = DispatchSemaphore(value: 0)
        let resultBox = WallpaperFrameResultBox()
        generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
            resultBox.image = image
            semaphore.signal()
        }
        let waitResult = semaphore.wait(timeout: .now() + videoDecodeTimeoutSeconds)
        if waitResult == .timedOut {
            generator.cancelAllCGImageGeneration()
            return nil
        }
        return resultBox.image
    }

    private nonisolated static func drawGlassSplit(
        in context: CGContext,
        boxRect: CGRect,
        colorSpace: CGColorSpace
    ) {
        let topSplitX = boxRect.minX + boxRect.width * splitTopX
        let bottomSplitX = boxRect.minX + boxRect.width * splitBottomX
        let hairlineOffset = boxRect.width * hairlineOffsetX
        let lineWidth = max(1.0, (2.0 / baseCanvas) * boxRect.width)

        let leftPane = CGMutablePath()
        leftPane.move(to: CGPoint(x: boxRect.minX, y: boxRect.maxY))
        leftPane.addLine(to: CGPoint(x: topSplitX, y: boxRect.maxY))
        leftPane.addLine(to: CGPoint(x: bottomSplitX, y: boxRect.minY))
        leftPane.addLine(to: CGPoint(x: boxRect.minX, y: boxRect.minY))
        leftPane.closeSubpath()

        context.saveGState()
        context.addPath(leftPane)
        context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: leftVeilAlpha))
        context.fillPath()

        if let gradient = CGGradient(
            colorsSpace: colorSpace,
            colors: [
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: paneFadeTopAlpha),
                CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0),
            ] as CFArray,
            locations: [0, 1]
        ) {
            context.addPath(leftPane)
            context.clip()
            context.drawLinearGradient(
                gradient,
                start: CGPoint(x: boxRect.minX, y: boxRect.maxY),
                end: CGPoint(x: boxRect.maxX, y: boxRect.maxY - boxRect.height * paneFadeEndYRatio),
                options: [.drawsAfterEndLocation]
            )
        }
        context.restoreGState()

        context.saveGState()
        context.setLineWidth(lineWidth)
        context.setStrokeColor(CGColor(srgbRed: 8.0 / 255.0, green: 16.0 / 255.0, blue: 38.0 / 255.0, alpha: dividerShadowAlpha))
        context.move(to: CGPoint(x: topSplitX + hairlineOffset, y: boxRect.maxY))
        context.addLine(to: CGPoint(x: bottomSplitX + hairlineOffset, y: boxRect.minY))
        context.strokePath()

        context.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: dividerSpecularAlpha))
        context.move(to: CGPoint(x: topSplitX, y: boxRect.maxY))
        context.addLine(to: CGPoint(x: bottomSplitX, y: boxRect.minY))
        context.strokePath()
        context.restoreGState()
    }

    /// Exact `23..1001` cubic-bezier squircle matching `layer1-bg-glass-dark.svg` and `layer2-droid.svg`.
    private nonisolated static func innerSquirclePath(in rect: CGRect) -> CGPath {
        let scale = rect.width / baseCanvas
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * scale, y: rect.minY + y * scale)
        }

        let path = CGMutablePath()
        path.move(to: pt(1001, 512))
        path.addLine(to: pt(1001, 676.923))
        path.addCurve(to: pt(985.119, 867.123), control1: pt(1001, 770.239), control2: pt(1001, 816.898))
        path.addCurve(to: pt(867.123, 985.119), control1: pt(965.159, 921.961), control2: pt(921.961, 965.159))
        path.addCurve(to: pt(676.923, 1001), control1: pt(816.898, 1001), control2: pt(770.239, 1001))
        path.addLine(to: pt(347.077, 1001))
        path.addCurve(to: pt(156.877, 985.119), control1: pt(253.761, 1001), control2: pt(207.102, 1001))
        path.addCurve(to: pt(38.881, 867.123), control1: pt(102.039, 965.159), control2: pt(58.841, 921.961))
        path.addCurve(to: pt(23, 676.923), control1: pt(23, 816.898), control2: pt(23, 770.239))
        path.addLine(to: pt(23, 347.077))
        path.addCurve(to: pt(38.881, 156.877), control1: pt(23, 253.761), control2: pt(23, 207.102))
        path.addCurve(to: pt(156.877, 38.881), control1: pt(58.841, 102.039), control2: pt(102.039, 58.841))
        path.addCurve(to: pt(347.077, 23), control1: pt(207.102, 23), control2: pt(253.761, 23))
        path.addLine(to: pt(676.923, 23))
        path.addCurve(to: pt(867.123, 38.881), control1: pt(770.239, 23), control2: pt(816.898, 23))
        path.addCurve(to: pt(985.119, 156.877), control1: pt(921.961, 58.841), control2: pt(965.159, 102.039))
        path.addCurve(to: pt(1001, 347.077), control1: pt(1001, 207.102), control2: pt(1001, 253.761))
        path.closeSubpath()
        return path
    }
}

@MainActor
public final class DynamicDockIconController {
    public nonisolated static let defaultsKey = "amirror.dynamicDockIconEnabled"

    private let defaults: UserDefaults
    private let bundle: Bundle
    private let isRunningInTests: Bool
    private let usesCustomApplyHandler: Bool
    private let applyIcon: (NSImage?) -> Void
    private let workspaceCenter: NotificationCenter
    private let appCenter: NotificationCenter
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var refreshGeneration: UInt64 = 0
    private var lastActivationPolicy: NSApplication.ActivationPolicy = .accessory
    private var lastRenderedWallpaperKey: String?
    public private(set) var isEnabled: Bool

    public init(
        defaults: UserDefaults,
        bundle: Bundle = .main,
        isRunningInTests: Bool = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        appCenter: NotificationCenter = .default,
        applyIcon: ((NSImage?) -> Void)? = nil
    ) {
        self.defaults = defaults
        self.bundle = bundle
        self.isRunningInTests = isRunningInTests
        self.usesCustomApplyHandler = (applyIcon != nil)
        self.workspaceCenter = workspaceCenter
        self.appCenter = appCenter
        self.applyIcon = applyIcon ?? { image in
            guard !isRunningInTests, let app = NSApp else { return }
            app.applicationIconImage = image
        }
        self.isEnabled = defaults.bool(forKey: Self.defaultsKey)
    }

    public func startObserving() {
        guard observers.isEmpty else { return }
        let spaceObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled, self.lastActivationPolicy == .regular else { return }
                self.refreshIcon()
            }
        }
        let screenObserver = appCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled, self.lastActivationPolicy == .regular else { return }
                self.refreshIcon()
            }
        }
        let activeObserver = appCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled, self.lastActivationPolicy == .regular else { return }
                self.refreshIcon()
            }
        }
        let wallpaperObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.desktop.change"),
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled, self.lastActivationPolicy == .regular else { return }
                self.refreshIcon(force: true)
            }
        }
        observers = [
            (workspaceCenter, spaceObserver),
            (appCenter, screenObserver),
            (appCenter, activeObserver),
            (DistributedNotificationCenter.default(), wallpaperObserver),
        ]
        if isEnabled {
            refreshIcon(force: true)
        }
    }

    public func stopObserving() {
        for (center, observer) in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
    }

    public func handleActivationPolicyChange(to policy: NSApplication.ActivationPolicy) {
        let shouldRefresh = (policy == .regular && lastActivationPolicy != .regular && isEnabled)
        lastActivationPolicy = policy
        if shouldRefresh {
            refreshIcon()
        }
    }

    public func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        defaults.set(enabled, forKey: Self.defaultsKey)
        if enabled {
            refreshIcon(force: true)
        } else {
            resetIcon()
        }
    }

    public func resetIcon() {
        refreshGeneration &+= 1
        lastRenderedWallpaperKey = nil
        if isRunningInTests && !usesCustomApplyHandler {
            return
        }
        applyIcon(nil)
    }

    public func refreshIcon(force: Bool = false) {
        guard isEnabled else {
            resetIcon()
            return
        }
        if isRunningInTests && !usesCustomApplyHandler {
            return
        }
        guard let screen = NSScreen.main ?? NSScreen.screens.first,
              let wallpaperURL = NSWorkspace.shared.desktopImageURL(for: screen),
              let droidURL = bundle.url(forResource: "layer2-droid", withExtension: "png", subdirectory: "DynamicIcon"),
              let cableURL = bundle.url(forResource: "layer3-cable-flat", withExtension: "png", subdirectory: "DynamicIcon") else {
            resetIcon()
            return
        }

        let mtime = (try? FileManager.default.attributesOfItem(atPath: wallpaperURL.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? 0
        let wallpaperKey = "\(wallpaperURL.path)#\(mtime)"
        if !force && wallpaperKey == lastRenderedWallpaperKey {
            return
        }

        refreshGeneration &+= 1
        let generation = refreshGeneration

        Task.detached(priority: .utility) { [weak self] in
            let composed: CGImage?
            if let wallpaper = DynamicDockIconCompositor.loadWallpaperImage(from: wallpaperURL),
               let droid = DynamicDockIconCompositor.loadOverlayImage(from: droidURL),
               let cable = DynamicDockIconCompositor.loadOverlayImage(from: cableURL) {
                composed = DynamicDockIconCompositor.composeDockIcon(
                    wallpaper: wallpaper,
                    droidOverlay: droid,
                    cableOverlay: cable,
                    canvasSize: DynamicDockIconCompositor.defaultCanvasSize
                )
            } else {
                composed = nil
            }

            await MainActor.run {
                guard let self,
                      self.refreshGeneration == generation,
                      self.isEnabled else {
                    return
                }
                if let composed {
                    self.lastRenderedWallpaperKey = wallpaperKey
                    let size = NSSize(
                        width: DynamicDockIconCompositor.defaultCanvasSize,
                        height: DynamicDockIconCompositor.defaultCanvasSize
                    )
                    self.applyIcon(NSImage(cgImage: composed, size: size))
                } else {
                    self.lastRenderedWallpaperKey = nil
                    self.applyIcon(nil)
                }
            }
        }
    }
}

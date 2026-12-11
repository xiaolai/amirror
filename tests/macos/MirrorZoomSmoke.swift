import CoreGraphics
import Foundation

@main
struct MirrorZoomSmoke {
    static func main() {
        precondition(MirrorWindowZoom.steps == [0.25, 0.33, 0.50, 0.67, 0.75, 1, 1.25, 1.50, 2])
        precondition(MirrorWindowZoom.zoomIn(from: 1) == 1.25)
        precondition(MirrorWindowZoom.zoomOut(from: 1) == 0.75)
        precondition(MirrorWindowZoom.zoomIn(from: 2) == 2)
        precondition(MirrorWindowZoom.zoomOut(from: 0.25) == 0.25)
        precondition(MirrorWindowZoom.zoomIn(from: 1.1) == 1.25)
        precondition(MirrorWindowZoom.zoomOut(from: 1.1) == 1)
        precondition(MirrorWindowZoom.zoomIn(from: 0.33) == 0.50)
        precondition(MirrorWindowZoom.zoomOut(from: 0.67) == 0.50)

        let native = CGSize(width: 400, height: 800)
        let visible = CGRect(x: 0, y: 0, width: 2000, height: 1400)
        let frame = CGRect(x: 120, y: 200, width: 300, height: 640)
        let chrome = CGSize(width: 0, height: 28)

        let actual = plan(native: native, scale: 2, chrome: chrome, frame: frame, visible: visible,
                          content: CGSize(width: 160, height: 320), action: .actualSize)
        precondition(actual.rememberedFactor == 1)
        almost(actual.content, CGSize(width: 200, height: 400))
        almostRatio(actual.content, native)
        precondition(actual.frame.minX == 120, "top-left x \(actual.frame)")
        precondition(abs(actual.frame.maxY - frame.maxY) < 0.5, "top edge \(actual.frame)")
        inside(actual.frame, visible)

        let zoomed = plan(native: native, scale: 2, chrome: chrome, frame: actual.frame, visible: visible,
                          content: actual.content, action: .zoomIn)
        precondition(zoomed.rememberedFactor == 1.25)
        almost(zoomed.content, CGSize(width: 250, height: 500))
        almostRatio(zoomed.content, native)
        precondition(zoomed.frame.minX == 120, "zoom keeps the left edge")
        inside(zoomed.frame, visible)

        let back = plan(native: native, scale: 2, chrome: chrome, frame: zoomed.frame, visible: visible,
                        content: zoomed.content, action: .zoomOut)
        precondition(back.rememberedFactor == 1)
        almost(back.content, CGSize(width: 200, height: 400))

        let phone = CGSize(width: 1000, height: 2000)
        let tiny = plan(native: phone, scale: 2, chrome: chrome, frame: frame, visible: visible,
                        content: CGSize(width: 500, height: 1000), action: .factor(0.25))
        precondition(tiny.rememberedFactor == 0.25)
        // 25% of 500×1000 is 125×250. The short side lifts to 180 and the height follows.
        almost(tiny.content, CGSize(width: 180, height: 360))
        almostRatio(tiny.content, phone)

        let smallScreen = CGRect(x: 10, y: 20, width: 800, height: 600)
        let clamped = plan(native: native, scale: 2, chrome: chrome, frame: CGRect(x: 700, y: 400, width: 200, height: 400),
                           visible: smallScreen, content: CGSize(width: 200, height: 400), action: .factor(2))
        precondition(clamped.rememberedFactor == 2)
        precondition(clamped.content.height <= 600 - 28 + 0.5)
        precondition(clamped.content.width <= 800 + 0.5)
        almostRatio(clamped.content, native)
        inside(clamped.frame, smallScreen)
        precondition(clamped.frame.maxX <= smallScreen.maxX + 0.5)
        precondition(clamped.frame.minX >= smallScreen.minX - 0.5)

        let fitted = plan(native: native, scale: 2, chrome: chrome, frame: frame, visible: smallScreen,
                          content: actual.content, action: .fit)
        precondition(fitted.rememberedFactor == nil)
        almostRatio(fitted.content, native)
        inside(fitted.frame, smallScreen)
        precondition(fitted.content.height >= clamped.content.height - 1)

        precondition(MirrorWindowZoom.plan(
            nativePixels: .zero, backingScale: 2, chrome: .zero, frame: frame,
            visible: visible, currentContent: .zero, action: .actualSize
        ) == nil)
    }

    private static func plan(native: CGSize, scale: CGFloat, chrome: CGSize, frame: CGRect,
                             visible: CGRect, content: CGSize, action: MirrorWindowZoom.Action) -> MirrorWindowZoom.Plan {
        guard let plan = MirrorWindowZoom.plan(
            nativePixels: native, backingScale: scale, chrome: chrome, frame: frame,
            visible: visible, currentContent: content, action: action
        ) else { preconditionFailure("missing plan") }
        return plan
    }

    private static func almost(_ got: CGSize, _ want: CGSize) {
        precondition(abs(got.width - want.width) < 0.51 && abs(got.height - want.height) < 0.51,
                     "size \(got) != \(want)")
    }

    private static func almostRatio(_ content: CGSize, _ native: CGSize) {
        let got = content.width / content.height
        let want = native.width / native.height
        precondition(abs(got - want) < 0.02, "aspect \(got) != \(want)")
    }

    private static func inside(_ frame: CGRect, _ visible: CGRect) {
        precondition(frame.minX >= visible.minX - 0.5 && frame.minY >= visible.minY - 0.5
                     && frame.maxX <= visible.maxX + 0.5 && frame.maxY <= visible.maxY + 0.5,
                     "frame \(frame) leaves \(visible)")
    }
}

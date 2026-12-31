import AmirrorCoreFFI
import CoreGraphics
import Foundation

/// Thin Swift wrapper delegating fixed 9-step mirror window zoom math strictly to
/// Rust `amirror-core::coordinators::input` (`input_zoom_plan`).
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

    public static func shortcutAction(
        key: String?,
        command: Bool,
        shift: Bool,
        option: Bool,
        control: Bool
    ) -> Action? {
        guard command, !option, !control, let normalized = key?.lowercased(), normalized.count == 1 else {
            return nil
        }
        switch normalized {
        case "=", "+": return .zoomIn
        case "-": return shift ? nil : .zoomOut
        case "0": return shift ? nil : .actualSize
        default: return nil
        }
    }

    public static func bounds(
        nativePixels: CGSize,
        chrome: CGSize,
        visible: CGRect,
        minimumContentWidth: CGFloat = 0,
        client: AmirrorCoreClient
    ) -> Bounds? {
        guard let data = try? client.dispatchJSON([
            "op": AmirrorDispatchOp.inputZoomPlan,
            "mode": "bounds",
            "native": sizeDict(nativePixels),
            "chrome": sizeDict(chrome),
            "visible": rectDict(visible),
            "minimum_content_width": Double(minimumContentWidth),
        ]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["ok"] as? Bool == true,
              let b = obj["bounds"] as? [String: Any],
              let minC = decodeSize(b["min_content"]),
              let maxC = decodeSize(b["max_content"]) else {
            return nil
        }
        return Bounds(minContent: minC, maxContent: maxC)
    }

    public static func canZoomIn(
        nativePixels: CGSize,
        backingScale: CGFloat,
        chrome: CGSize,
        visible: CGRect,
        currentContent: CGSize,
        minimumContentWidth: CGFloat = 0,
        client: AmirrorCoreClient
    ) -> Bool {
        queryCanZoom(mode: "can_zoom_in", nativePixels: nativePixels, backingScale: backingScale, chrome: chrome, visible: visible, currentContent: currentContent, minimumContentWidth: minimumContentWidth, client: client)
    }

    public static func canZoomOut(
        nativePixels: CGSize,
        backingScale: CGFloat,
        chrome: CGSize,
        visible: CGRect,
        currentContent: CGSize,
        minimumContentWidth: CGFloat = 0,
        client: AmirrorCoreClient
    ) -> Bool {
        queryCanZoom(mode: "can_zoom_out", nativePixels: nativePixels, backingScale: backingScale, chrome: chrome, visible: visible, currentContent: currentContent, minimumContentWidth: minimumContentWidth, client: client)
    }

    public static func constrainFrameSize(
        _ proposedFrame: CGSize,
        nativePixels: CGSize,
        chrome: CGSize,
        visible: CGRect,
        minimumContentWidth: CGFloat = 0,
        client: AmirrorCoreClient
    ) -> CGSize {
        guard let data = try? client.dispatchJSON([
            "op": AmirrorDispatchOp.inputZoomPlan,
            "mode": "constrain",
            "proposed": sizeDict(proposedFrame),
            "native": sizeDict(nativePixels),
            "chrome": sizeDict(chrome),
            "visible": rectDict(visible),
            "minimum_content_width": Double(minimumContentWidth),
        ]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["ok"] as? Bool == true,
              let size = decodeSize(obj["frame"]) else {
            return proposedFrame
        }
        return size
    }

    public static func plan(
        nativePixels: CGSize,
        backingScale: CGFloat,
        chrome: CGSize,
        frame: CGRect,
        visible: CGRect,
        currentContent: CGSize,
        action: Action,
        minimumContentWidth: CGFloat = 0,
        client: AmirrorCoreClient
    ) -> Plan? {
        var req: [String: Any] = [
            "op": AmirrorDispatchOp.inputZoomPlan,
            "mode": "plan",
            "native": sizeDict(nativePixels),
            "backing_scale": Double(backingScale),
            "chrome": sizeDict(chrome),
            "frame": rectDict(frame),
            "visible": rectDict(visible),
            "current_content": sizeDict(currentContent),
            "minimum_content_width": Double(minimumContentWidth),
        ]
        switch action {
        case .zoomIn: req["action"] = "zoom_in"
        case .zoomOut: req["action"] = "zoom_out"
        case .actualSize: req["action"] = "actual_size"
        case .fit: req["action"] = "fit"
        case let .factor(value):
            guard value.isFinite, value > 0 else { return nil }
            req["action"] = "factor"
            req["factor"] = Double(value)
        }
        guard let data = try? client.dispatchJSON(req),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["ok"] as? Bool == true,
              let p = obj["plan"] as? [String: Any],
              let outFrame = decodeRect(p["frame"]),
              let outContent = decodeSize(p["content"]) else {
            return nil
        }
        let remembered = (p["remembered_factor"] as? NSNumber).map { CGFloat($0.doubleValue) }
        return Plan(frame: outFrame, content: outContent, rememberedFactor: remembered)
    }

    private static func queryCanZoom(
        mode: String,
        nativePixels: CGSize,
        backingScale: CGFloat,
        chrome: CGSize,
        visible: CGRect,
        currentContent: CGSize,
        minimumContentWidth: CGFloat,
        client: AmirrorCoreClient
    ) -> Bool {
        guard let data = try? client.dispatchJSON([
            "op": AmirrorDispatchOp.inputZoomPlan,
            "mode": mode,
            "native": sizeDict(nativePixels),
            "backing_scale": Double(backingScale),
            "chrome": sizeDict(chrome),
            "visible": rectDict(visible),
            "current_content": sizeDict(currentContent),
            "minimum_content_width": Double(minimumContentWidth),
        ]),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return false
        }
        return obj["allowed"] as? Bool == true
    }

    private static func sizeDict(_ s: CGSize) -> [String: Double] {
        ["width": Double(s.width), "height": Double(s.height)]
    }

    private static func rectDict(_ r: CGRect) -> [String: Double] {
        ["x": Double(r.origin.x), "y": Double(r.origin.y), "width": Double(r.width), "height": Double(r.height)]
    }

    private static func decodeSize(_ raw: Any?) -> CGSize? {
        guard let d = raw as? [String: Any],
              let w = (d["width"] as? NSNumber)?.doubleValue,
              let h = (d["height"] as? NSNumber)?.doubleValue else { return nil }
        return CGSize(width: w, height: h)
    }

    private static func decodeRect(_ raw: Any?) -> CGRect? {
        guard let d = raw as? [String: Any],
              let x = (d["x"] as? NSNumber)?.doubleValue,
              let y = (d["y"] as? NSNumber)?.doubleValue,
              let w = (d["width"] as? NSNumber)?.doubleValue,
              let h = (d["height"] as? NSNumber)?.doubleValue else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

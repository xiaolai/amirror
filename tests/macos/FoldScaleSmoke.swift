import Foundation

@main
struct FoldScaleSmoke {
    static func main() throws {
        let snapshot = """
        DisplayDeviceInfo{"Built-in Screen": uniqueId="local:123", 1224 x 2992, modeId 1, density 480, 464.02386 x 463.3951 dpi, type INTERNAL, state OFF}
          mIsCliDisplay=false
        DisplayDeviceInfo{"Built-in Screen": uniqueId="local:456", 1080 x 1272, modeId 12, density 360, 422.03076 x 419.5948 dpi, type INTERNAL, state ON}
          mIsCliDisplay=true
        DisplayDeviceInfo{"scrcpy": uniqueId="virtual:scrcpy", 1080 x 1272, density 480, 440 x 440 dpi, type VIRTUAL, state ON}
          mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, real 1224 x 2992, uniqueId "local:123", type INTERNAL, state OFF}
          mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 7, real 1080 x 1272, uniqueId "local:456", type INTERNAL, state ON}
          mBaseDisplayInfo=DisplayInfo{"scrcpy", displayId 8, real 1080 x 1272, uniqueId "virtual:scrcpy", type VIRTUAL, state ON}
        """
        let open = FoldMirrorGeometry.parse(snapshot, display: 0)!
        let closed = FoldMirrorGeometry.parse(snapshot, display: 7)!
        let usable = CGSize(width: 1400, height: 900)
        let innerWidth = Double(open.windowWidth(available: usable, savedScale: nil)!)
        let coverWidth = Double(closed.windowWidth(available: usable, savedScale: nil)!)
        let coverHeight = coverWidth * 1272 / 1080
        precondition(abs(coverWidth / innerWidth - 0.97015) < 0.003 && abs(coverHeight / usable.height - 0.4695) < 0.005)
        precondition(FoldMirrorGeometry.parse(snapshot, display: 8) == nil)
        precondition(FoldMirrorGeometry.parse(snapshot.replacingOccurrences(of: "mIsCliDisplay=true", with: ""), display: 7) == nil)
        let userScale = 260 / open.inner.inches.width
        let resized = closed.windowWidth(available: usable, savedScale: userScale)!
        precondition(resized == 252 && open.windowWidth(available: usable, savedScale: userScale) == 260)
        let rotated = snapshot + "\n mOverrideDisplayInfo=DisplayInfo{displayId 7, real 1272 x 1080, rotation 1}"
        let landscape = FoldMirrorGeometry.parse(rotated, display: 7)!
        precondition(landscape.current.inches.width == closed.current.inches.height)
        precondition(landscape.windowWidth(available: usable, savedScale: userScale)! > resized)
        precondition(closed.windowWidth(available: CGSize(width: 0, height: 0), savedScale: nil) == nil)
        print("Fold size, shared user resize scale, rotated cover, and unsupported-device fallback passed.")
        if CommandLine.arguments.contains("--stdin") {
            let live = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            guard let a = FoldMirrorGeometry.parse(live, display: 0),
                  let b = FoldMirrorGeometry.parse(live, display: 1) else { throw CocoaError(.fileReadCorruptFile) }
            print("Live panel ratios width", b.current.inches.width / a.current.inches.width,
                  "height", b.current.inches.height / a.current.inches.height)
        }
    }
}

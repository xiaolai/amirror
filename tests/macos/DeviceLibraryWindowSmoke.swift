import Foundation

@main
struct DeviceLibraryWindowSmoke {
    static func main() {
        let visibleFrame = CGRect(x: 0, y: 24, width: 1440, height: 876)
        let titlebarHeight: CGFloat = 28

        func compactFrame(for frame: CGRect, within screen: CGRect = visibleFrame) -> CGRect? {
            DeviceLibraryWindowConfiguration.compactFrame(
                for: frame,
                contentSize: CGSize(width: frame.width, height: frame.height - titlebarHeight),
                within: screen
            )
        }

        let legacyDefault = CGRect(x: 180, y: 300, width: 600, height: 428)
        precondition(compactFrame(for: legacyDefault) == CGRect(x: 180, y: 90, width: 360, height: 638))

        let resized = CGRect(x: 180, y: 150, width: 700, height: 650)
        precondition(compactFrame(for: resized) == CGRect(x: 180, y: 162, width: 360, height: 638))

        let widePortrait = CGRect(x: 180, y: 24, width: 500, height: 800)
        precondition(compactFrame(for: widePortrait) == CGRect(x: 180, y: 186, width: 360, height: 638))

        let compact = CGRect(x: 180, y: 150, width: 360, height: 638)
        let narrowCustom = CGRect(x: 180, y: 150, width: 450, height: 700)
        precondition(compactFrame(for: compact) == nil)
        precondition(compactFrame(for: narrowCustom) == nil)

        let smallScreen = CGRect(x: -1000, y: 24, width: 660, height: 600)
        let partlyOffscreen = CGRect(x: -625, y: 80, width: 700, height: 650)
        precondition(compactFrame(for: partlyOffscreen, within: smallScreen)
                     == CGRect(x: -700, y: 24, width: 360, height: 600))

        print("Device Library migrates wide frames, preserves compact frames, and keeps the result onscreen.")
    }
}

import Foundation

public enum MirrorMetrics {
    public static let initialVideoWidth: CGFloat = 420
    public static let initialVideoHeight: CGFloat = 900
    public static let minimumShortSide: CGFloat = 180
    public static let minimumStepDeltaPoints: CGFloat = 16
    public static let boundaryTolerancePoints: CGFloat = 1.5
    public static let defaultToolbarMinWidth: CGFloat = 400
    public static let defaultDisplayFps: Int = 60
    public static let controlKeycodeBack: Int32 = 4
    public static let controlKeycodeHome: Int32 = 3
    public static let controlKeycodeRecents: Int32 = 187
    public static let controlKeycodeVolumeUp: Int32 = 24
    public static let controlKeycodeVolumeDown: Int32 = 25
    public static let controlKeycodeVolumeMute: Int32 = 164
    public static let controlKeycodePower: Int32 = 26
    public static let controlKeycodeCapsLock: Int32 = 115
    public static let defaultBitrate: UInt32 = 8_000_000
    public static let defaultMaxSize: UInt32 = 1920
    public static let videoSampleRate: Double = 48_000
    public static let audioChannelCount: UInt32 = 2
}

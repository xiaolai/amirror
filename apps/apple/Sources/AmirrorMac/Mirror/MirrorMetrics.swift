import Foundation

public enum MirrorMetrics {
    public static let initialVideoWidth: CGFloat = 420
    public static let initialVideoHeight: CGFloat = 900
    public static let cameraInitialWidth: CGFloat = 640
    public static let cameraInitialHeight: CGFloat = 360
    public static let minimumShortSide: CGFloat = 180
    public static let minimumStepDeltaPoints: CGFloat = 16
    public static let boundaryTolerancePoints: CGFloat = 1.5
    public static let defaultToolbarMinWidth: CGFloat = 400
    public static let defaultDisplayFps: Int = 60
    public static let flexResizeWatchdogSeconds: TimeInterval = 3.0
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
    public static let audioMinGain: Float = 0.0
    public static let audioMaxGain: Float = 1.0
    public static let pinchPointerIdFirst: UInt64 = 1
    public static let pinchPointerIdSecond: UInt64 = 2
    public static let pinchInitialHalfSpan: Double = 0.12
    public static let pinchMinHalfSpan: Double = 0.02
    public static let pinchMaxHalfSpan: Double = 0.48
    public static let flexResizeActionCode: UInt32 = 6
    public static let flexResizeDebounceSeconds: TimeInterval = 0.2
    public static let flexResizeMinSide: Int = 320
    public static let flexResizeMaxSide: Int = 4096
    public static let batteryPollIntervalSeconds: UInt64 = 30
    public static let usbTcpipPort: Int = 5555
    public static let usbTcpipSettleNanoseconds: UInt64 = 650_000_000
    public static let usbTcpipRetryDelaysNanoseconds: [UInt64] = [
        1_000_000_000,
        1_500_000_000,
        2_000_000_000,
    ]
}

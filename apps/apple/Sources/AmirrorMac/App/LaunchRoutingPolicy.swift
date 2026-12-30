import Foundation

public enum LaunchRouteDecision: Equatable, Sendable {
    case stayInTray
    case mirrorDevice(AndroidDeviceRow)
    case showHub
}

public enum LaunchRoutingPolicy {
    public static func decide(devices: [AndroidDeviceRow], initialViewEnv: String?) -> LaunchRouteDecision {
        if let route = initialViewEnv, !route.isEmpty {
            return route == "mirror_cast" ? .stayInTray : .showHub
        }
        let connectable = devices.filter(\.online)
        switch connectable.count {
        case 0:
            return .stayInTray
        case 1:
            return .mirrorDevice(connectable[0])
        default:
            return .showHub
        }
    }

    public static func decideReopen(devices: [AndroidDeviceRow]) -> LaunchRouteDecision {
        let connectable = devices.filter(\.online)
        if connectable.count == 1 {
            return .mirrorDevice(connectable[0])
        }
        return .showHub
    }
}

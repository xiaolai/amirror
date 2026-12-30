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

    public static func nextSelectedDeviceId(
        current: String?,
        devices: [AndroidDeviceRow],
        direction: HubGridDirection
    ) -> String? {
        guard let first = devices.first else { return nil }
        guard let current, let index = devices.firstIndex(where: { $0.id == current }) else {
            return first.id
        }
        let nextIndex: Int = switch direction {
        case .left, .up:
            max(0, index - 1)
        case .right, .down:
            min(devices.count - 1, index + 1)
        }
        return devices[nextIndex].id
    }
}

public enum HubGridDirection: Equatable, Sendable {
    case left
    case right
    case up
    case down
}

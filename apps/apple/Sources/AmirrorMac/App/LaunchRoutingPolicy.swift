import Foundation

public enum LaunchRouteDecision: Equatable, Sendable {
    case stayInTray
    case mirrorDevice(AndroidDeviceRow)
    case showHub
}

public enum LaunchRoutingPolicy {
    public static func distinctConnectableDevices(
        _ devices: [AndroidDeviceRow],
        hardwareSerials: [String: String] = [:]
    ) -> [AndroidDeviceRow] {
        var result: [AndroidDeviceRow] = []
        var indexByKey: [String: Int] = [:]
        for device in devices where device.online {
            let rawHw = hardwareSerials[device.serial]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key = rawHw.isEmpty ? device.serial : rawHw
            if let existingIndex = indexByKey[key] {
                if !isUsbTransport(result[existingIndex]) && isUsbTransport(device) {
                    result[existingIndex] = device
                }
            } else {
                indexByKey[key] = result.count
                result.append(device)
            }
        }
        return result
    }

    public static func decide(
        devices: [AndroidDeviceRow],
        initialViewEnv: String?,
        hardwareSerials: [String: String] = [:]
    ) -> LaunchRouteDecision {
        if let route = initialViewEnv, !route.isEmpty {
            return route == "mirror_cast" ? .stayInTray : .showHub
        }
        let connectable = distinctConnectableDevices(devices, hardwareSerials: hardwareSerials)
        switch connectable.count {
        case 0:
            return .stayInTray
        case 1:
            return .mirrorDevice(connectable[0])
        default:
            return .showHub
        }
    }

    public static func decideReopen(
        devices: [AndroidDeviceRow],
        hardwareSerials: [String: String] = [:]
    ) -> LaunchRouteDecision {
        let connectable = distinctConnectableDevices(devices, hardwareSerials: hardwareSerials)
        if connectable.count == 1 {
            return .mirrorDevice(connectable[0])
        }
        return .showHub
    }

    private static func isUsbTransport(_ device: AndroidDeviceRow) -> Bool {
        device.transportLabel == "USB"
            || (!device.serial.contains(":") && !device.serial.contains("_adb-tls-connect"))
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

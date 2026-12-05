import Foundation

enum DeviceCardHue: String, CaseIterable {
    case blue, teal, green, orange, pink, purple
}

struct DeviceCardBorders {
    private static let defaultsKey = "DeviceCardBorderHues"
    private let defaults: UserDefaults
    private var hues: [String: DeviceCardHue]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hues = defaults.dictionary(forKey: Self.defaultsKey)?.compactMapValues { value in
            (value as? String).flatMap(DeviceCardHue.init(rawValue:))
        } ?? [:]
    }

    subscript(deviceID: String) -> DeviceCardHue? { hues[deviceID] }

    mutating func assign<R: RandomNumberGenerator>(to deviceIDs: [String], using random: inout R) {
        let newIDs = Set(deviceIDs).filter { hues[$0] == nil }.sorted()
        guard !newIDs.isEmpty else { return }

        // Keep absent devices in the counts so their hues remain reserved when they return.
        let palette = DeviceCardHue.allCases
        var usage = Dictionary(uniqueKeysWithValues: palette.map { ($0, 0) })
        for hue in hues.values { usage[hue, default: 0] += 1 }
        for id in newIDs {
            let leastUsed = usage.values.min() ?? 0
            let candidates = palette.filter { usage[$0, default: 0] == leastUsed }
            guard let hue = candidates.randomElement(using: &random) else { continue }
            hues[id] = hue
            usage[hue, default: 0] += 1
        }
        defaults.set(hues.mapValues(\.rawValue), forKey: Self.defaultsKey)
    }
}

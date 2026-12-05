import Foundation

@main
struct DeviceCardBordersSmoke {
    private struct SeededRandom: RandomNumberGenerator {
        private var state: UInt64 = 1

        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return state
        }
    }

    static func main() {
        let suite = "DeviceCardBordersSmoke.\(UUID().uuidString)"
        let reversedSuite = suite + ".reversed"
        let defaults = UserDefaults(suiteName: suite)!
        let reversedDefaults = UserDefaults(suiteName: reversedSuite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            reversedDefaults.removePersistentDomain(forName: reversedSuite)
        }

        let phone = "phone/fixture"
        let offline = "emulator/emulator-5554"
        let firstScan = [phone, offline]
        let paletteSize = DeviceCardHue.allCases.count
        let otherIDs = (0..<(paletteSize * 3 - firstScan.count)).map { "phone/fixture-\($0)" }
        let unusedIDs = Array(otherIDs.prefix(paletteSize - firstScan.count))
        let firstCycle = firstScan + unusedIDs
        var random = SeededRandom()
        var borders = DeviceCardBorders(defaults: defaults)
        var reversed = DeviceCardBorders(defaults: reversedDefaults)
        var reversedRandom = SeededRandom()

        borders.assign(to: firstScan + [phone], using: &random)
        reversed.assign(to: Array(firstScan.reversed()), using: &reversedRandom)
        let initialHues = firstScan.compactMap { borders[$0] }
        precondition(Set(initialHues).count == firstScan.count)
        precondition(firstScan.compactMap { reversed[$0] } == initialHues)

        // Relaunch with both known devices absent and reserve their colors for their return.
        borders = DeviceCardBorders(defaults: UserDefaults(suiteName: suite)!)
        borders.assign(to: unusedIDs, using: &random)
        let distinctHues = firstCycle.compactMap { borders[$0] }
        precondition(Set(distinctHues) == Set(DeviceCardHue.allCases))

        // Reconnect in a different order with the same canonical IDs.
        borders.assign(to: Array(firstCycle.reversed()), using: &random)
        precondition(firstCycle.compactMap { borders[$0] } == distinctHues)
        precondition(firstScan.compactMap { borders[$0] } == initialHues)

        // Exhaust the palette twice more, adding discoveries independently of the current scan.
        let overflow = otherIDs.dropFirst(unusedIDs.count)
        var counts = Dictionary(grouping: distinctHues, by: { $0 }).mapValues(\.count)
        for id in overflow {
            borders.assign(to: [id], using: &random)
            counts[borders[id]!, default: 0] += 1
            precondition(counts.values.max()! - counts.values.min()! <= 1)
        }
        precondition(counts.values.allSatisfy { $0 == 3 })
        let allIDs = firstScan + otherIDs
        let reloaded = DeviceCardBorders(defaults: UserDefaults(suiteName: suite)!)
        precondition(allIDs.allSatisfy { reloaded[$0] != nil && reloaded[$0] == borders[$0] })

        print("Device card hues are distinct, order-independent, persistent, and balanced after exhaustion.")
    }
}

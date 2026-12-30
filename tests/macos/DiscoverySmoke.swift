import Foundation

@main
struct DiscoverySmoke {
    static func main() async throws {
        if CommandLine.arguments.contains("--fixture") {
            try await checkWirelessIdentity()
            print("Wireless identity regression checks passed.")
            return
        }
        let devices = try await DeviceDiscovery.scan()
        precondition(Set(devices.map(\.id)).count == devices.count)
        for device in devices {
            precondition(!device.serial.isEmpty && !device.name.isEmpty)
            if device.isEmulator { precondition(device.detail.contains(device.serial)) }
            // Print only the transport kind and availability; identifiers remain private.
            print(device.isEmulator ? "Emulator" : "Physical device", device.online ? "online" : "unavailable")
        }
        print("Discovered \(devices.count) unique device entries.")
    }

    private static func checkWirelessIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let adb = directory.appendingPathComponent("adb")
        let state = directory.appendingPathComponent("state")
        let script = #"""
        #!/bin/sh
        state="${0%/*}/state"
        read -r epoch probe id usb < "$state"
        if [ "$3" = devices ]; then
            if [ "$id" != missing ]; then
                printf 'fixture:5555 device model:Pixel transport_id:%s\n' "$id"
            fi
            if [ "$usb" = usb ]; then
                printf 'phone-a device usb:fixture model:Pixel transport_id:1\n'
            fi
            exit 0
        fi
        if [ "$6" = 1 ]; then
            hardware=phone-a
        else
            case "$probe" in
                fail) exit 1 ;;
                malformed) printf 'truncated\0'; exit 0 ;;
            esac
            hardware="$probe"
        fi
        printf '%s\0' 'Pixel' "$hardware" Google Google Pixel '' '' '' '' '' '' '' '' '' '' ''
        while IFS= read -r marker; do
            read -r current_epoch probe id < "$state"
            [ "$epoch" = "$current_epoch" ] || exit 1
            printf '\n'
        done
        """#
        // Keep the fixture shell independent of shell initialization and installed ADB.
        try Data(script.utf8).write(to: adb)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        let start = ContinuousClock.now
        func scan(_ scenario: String, seconds: Int64) async throws -> [MirrorDevice] {
            try ("\(scenario)\n").write(to: state, atomically: true, encoding: .utf8)
            return try await DeviceDiscovery.scan(adb: adb, ports: [5037],
                                                  now: start.advanced(by: .seconds(seconds)))
        }

        let first = try await scan("1 phone-a 7 usb", seconds: 0)
        precondition(first.map(\.id) == ["phone/phone-a"] && first[0].detail == "USB + Wireless")
        let failedRefresh = try await scan("1 fail 7 usb", seconds: 91)
        precondition(failedRefresh == first)
        let malformedRefresh = try await scan("1 malformed 7", seconds: 92)
        precondition(malformedRefresh.map(\.id) == first.map(\.id) && malformedRefresh[0].detail == "Wireless")

        // The same serial, model, server port and transport ID can refer to a new peer.
        let reused = try await scan("2 fail 7", seconds: 93)
        precondition(reused.map(\.id) == ["endpoint/fixture:5555"])
        let replacement = try await scan("2 phone-b 7", seconds: 94)
        precondition(replacement.map(\.id) == ["phone/phone-b"])
        let freshButReused = try await scan("3 fail 7", seconds: 95)
        precondition(freshButReused == reused)

        let connected = try await scan("3 phone-c 7", seconds: 96)
        precondition(connected.map(\.id) == ["phone/phone-c"])
        let newTransport = try await scan("3 fail 8", seconds: 97)
        precondition(newTransport == reused)
        let reconnected = try await scan("3 phone-c 8", seconds: 98)
        precondition(reconnected == connected)
        let missing = try await scan("3 fail missing", seconds: 99)
        precondition(missing.isEmpty)
        let reappeared = try await scan("3 fail 8", seconds: 100)
        precondition(reappeared == reused)

        // Storyboard S2: active/pinned Wi-Fi link must NOT be hijacked by idle USB attach.
        let activeWifi = try await DeviceDiscovery.scan(
            adb: adb, ports: [5037], now: start.advanced(by: .seconds(101)),
            activeTransportSerials: ["fixture:5555"]
        )
        // Update state to phone-a + usb first so both transports share identity phone/phone-a.
        try ("1 phone-a 7 usb\n").write(to: state, atomically: true, encoding: .utf8)
        let activeWifiBoth = try await DeviceDiscovery.scan(
            adb: adb, ports: [5037], now: start.advanced(by: .seconds(102)),
            activeTransportSerials: ["fixture:5555"]
        )
        precondition(activeWifiBoth.count == 1 && activeWifiBoth[0].serial == "fixture:5555",
                     "active Wi-Fi was hijacked by idle USB: \(activeWifiBoth)")
        let idleBoth = try await DeviceDiscovery.scan(
            adb: adb, ports: [5037], now: start.advanced(by: .seconds(103))
        )
        precondition(idleBoth.count == 1 && idleBoth[0].serial == "phone-a",
                     "idle USB did not win over idle Wi-Fi: \(idleBoth)")
        // Mid-scan race: scan starts while idle, Wi-Fi begins mirroring before commit.
        try ("1 phone-a 7 usb\n").write(to: state, atomically: true, encoding: .utf8)
        let midScan = try await DeviceDiscovery.scanSnapshot(
            adb: adb, ports: [5037], now: start.advanced(by: .seconds(104))
        )
        let committedActive = midScan.resolve(activeTransportSerials: ["fixture:5555"], pinnedTransportSerials: [])
        precondition(committedActive.count == 1 && committedActive[0].serial == "fixture:5555",
                     "mid-scan Wi-Fi mirror was overwritten by USB on commit: \(committedActive)")
        _ = activeWifi
    }
}

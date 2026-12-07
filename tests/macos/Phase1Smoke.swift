import AppKit
import Foundation
import Network

@main
struct Phase1Smoke {
    @MainActor
    static func main() {
        // 1. CastAddress smart LAN auto-selection prefers en* RFC1918 over CGNAT/link-local.
        let tunnel = CastAddress(interface: "utun4", address: IPv4Address(Data([100, 64, 12, 3]))!)
        let linkLocal = CastAddress(interface: "en0", address: IPv4Address(Data([169, 254, 1, 2]))!)
        let wifiLAN = CastAddress(interface: "en0", address: IPv4Address(Data([192, 168, 1, 42]))!)
        let bridgeLAN = CastAddress(interface: "bridge100", address: IPv4Address(Data([192, 168, 64, 1]))!)
        precondition(CastAddress.preferred(from: [tunnel, linkLocal, bridgeLAN, wifiLAN]) == wifiLAN)
        precondition(CastAddress.preferred(from: [tunnel, linkLocal, bridgeLAN]) == bridgeLAN)

        // 2. Persistent CastTrustStore prevents Phone B from hijacking Phone A's mirror window.
        let suiteName = "amirror.phase1.trust.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let phoneA = String(repeating: "a", count: 64)
        let phoneB = String(repeating: "b", count: 64)
        precondition(CastTrustStore.validateAndTrust(
            deviceID: phoneA, name: "Pixel 10a", targetADBDeviceID: "phone/SER_A", defaults: defaults) == .allowed)
        // Phone B targeting Phone A's ADB window MUST be rejected!
        if case .rejectedMismatch(let existing) = CastTrustStore.validateAndTrust(
            deviceID: phoneB, name: "Razr 70", targetADBDeviceID: "phone/SER_A", defaults: defaults) {
            precondition(existing == "Pixel 10a")
        } else {
            preconditionFailure("Expected cross-device hijack rejection for Phone B -> Window A")
        }
        // Phone A targeting a DIFFERENT ADB window B MUST be rejected!
        if case .rejectedMismatch = CastTrustStore.validateAndTrust(
            deviceID: phoneA, name: "Pixel 10a", targetADBDeviceID: "phone/SER_B", defaults: defaults) {
            // Expected
        } else {
            preconditionFailure("Expected cross-device mismatch rejection for Phone A -> Window B")
        }
        // Phone A re-pairing for its own Window A succeeds; Phone B pairing for a new window succeeds!
        precondition(CastTrustStore.validateAndTrust(
            deviceID: phoneA, name: "Pixel 10a", targetADBDeviceID: "phone/SER_A", defaults: defaults) == .allowed)
        precondition(CastTrustStore.validateAndTrust(
            deviceID: phoneB, name: "Razr 70", targetADBDeviceID: nil, defaults: defaults) == .allowed)
        precondition(CastTrustStore.devices(defaults: defaults).count == 2)
        CastTrustStore.forget(deviceID: phoneB, defaults: defaults)
        precondition(CastTrustStore.devices(defaults: defaults).map(\.deviceID) == [phoneA])

        // 3. CastCapabilities decodes framed "AMS\x01" JSON packets and rejects raw JPEG bytes.
        let json = """
        {"controlsActive":false,"blockedReason":"accessibility_disabled","deviceId":"\(phoneA)","deviceName":"Pixel 10a","frameSeq":17,"screenLocked":true}
        """
        var packet = Data(CastCapabilities.packetMagic)
        packet.append(contentsOf: json.utf8)
        let decoded = CastCapabilities.decodePacket(packet)
        precondition(decoded != nil)
        precondition(decoded?.controlsActive == false)
        precondition(decoded?.blockedReason == "accessibility_disabled")
        precondition(decoded?.deviceId == phoneA)
        precondition(decoded?.deviceName == "Pixel 10a")
        precondition(decoded?.frameSeq == 17)
        precondition(decoded?.screenLocked == true)
        precondition(CastCapabilities.decodePacket(Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])) == nil)

        // 4. MirrorTextRouting separates clipboard-free ASCII from clipboard-preserving CJK/Unicode.
        precondition(MirrorTextRouting.isDirectASCII("Hello, World! 123"))
        precondition(!MirrorTextRouting.isDirectASCII("你好世界"))
        precondition(!MirrorTextRouting.isDirectASCII("Line1\nLine2"))
        precondition(!MirrorTextRouting.isDirectASCII(""))
        precondition(!MirrorTextRouting.isDirectASCII(String(repeating: "a", count: 301)))
        precondition(String(decoding: MirrorTextRouting.encodeIMEFrame(for: "abc"), as: UTF8.self) == "Aabc")
        precondition(String(decoding: MirrorTextRouting.encodeIMEFrame(for: "中文"), as: UTF8.self) == "P中文")

        // 5. MirrorDevice wireless and hardwareSerial identity helpers.
        let wireless = MirrorDevice(id: "phone/HW123", name: "Phone", detail: "Wireless",
                                    serial: "192.0.2.10:37000", port: 5037, online: true, isEmulator: false)
        let usb = MirrorDevice(id: "phone/HW123", name: "Phone", detail: "USB",
                               serial: "HW123", port: 5037, online: true, isEmulator: false)
        precondition(wireless.isWireless && !usb.isWireless)
        precondition(wireless.hardwareSerial == "HW123" && usb.hardwareSerial == "HW123")

        print("Phase 1 subnet selection, CastTrustStore anti-hijack, CastCapabilities codec, MirrorTextRouting, and MirrorDevice identity passed.")
    }
}

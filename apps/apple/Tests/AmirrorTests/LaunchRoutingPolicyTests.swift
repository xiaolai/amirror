@testable import AmirrorMac
import Foundation
import XCTest

final class LaunchRoutingPolicyTests: XCTestCase {
    private let pixel = AndroidDeviceRow(
        id: "192.0.2.42:5555",
        serial: "192.0.2.42:5555",
        displayName: "Pixel 10a",
        transportLabel: "Wi-Fi",
        online: true,
        resolution: "Auto"
    )
    private let galaxy = AndroidDeviceRow(
        id: "R5CY100001A",
        serial: "R5CY100001A",
        displayName: "Galaxy S25",
        transportLabel: "USB",
        online: true,
        resolution: "Auto"
    )
    private let offlineDevice = AndroidDeviceRow(
        id: "OFFLINE01",
        serial: "OFFLINE01",
        displayName: "Old Phone",
        transportLabel: "Offline",
        online: false,
        resolution: "offline"
    )
    private let unauthorizedDevice = AndroidDeviceRow(
        id: "UNAUTH01",
        serial: "UNAUTH01",
        displayName: "Locked Phone",
        transportLabel: "Unauthorized",
        online: false,
        resolution: "unauthorized"
    )

    func testDecideZeroDevicesStaysInTray() {
        XCTAssertEqual(LaunchRoutingPolicy.decide(devices: [], initialViewEnv: nil), .stayInTray)
        XCTAssertEqual(LaunchRoutingPolicy.decide(devices: [], initialViewEnv: ""), .stayInTray)
    }

    func testDecideOnlyOfflineOrUnauthorizedStaysInTray() {
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [offlineDevice, unauthorizedDevice], initialViewEnv: nil),
            .stayInTray
        )
    }

    func testDecideOneOnlineDeviceMirrorsDirectly() {
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [pixel], initialViewEnv: nil),
            .mirrorDevice(pixel)
        )
    }

    func testDecideOneOnlineAndOneOfflineMirrorsOnlineDevice() {
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [offlineDevice, pixel, unauthorizedDevice], initialViewEnv: nil),
            .mirrorDevice(pixel)
        )
    }

    func testDecideTwoOrMoreOnlineDevicesShowsHub() {
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [pixel, galaxy], initialViewEnv: nil),
            .showHub
        )
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [pixel, offlineDevice, galaxy], initialViewEnv: nil),
            .showHub
        )
    }

    func testDecideInitialViewEnvOverrides() {
        for route in ["hub_no_inspector", "apps", "files", "cast"] {
            XCTAssertEqual(LaunchRoutingPolicy.decide(devices: [], initialViewEnv: route), .showHub)
            XCTAssertEqual(LaunchRoutingPolicy.decide(devices: [pixel], initialViewEnv: route), .showHub)
        }
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [pixel, galaxy], initialViewEnv: "mirror_cast"),
            .stayInTray
        )
    }

    func testDecideReopenAlwaysGivesFeedback() {
        XCTAssertEqual(LaunchRoutingPolicy.decideReopen(devices: []), .showHub)
        XCTAssertEqual(LaunchRoutingPolicy.decideReopen(devices: [offlineDevice, unauthorizedDevice]), .showHub)
        XCTAssertEqual(LaunchRoutingPolicy.decideReopen(devices: [pixel]), .mirrorDevice(pixel))
        XCTAssertEqual(LaunchRoutingPolicy.decideReopen(devices: [offlineDevice, pixel]), .mirrorDevice(pixel))
        XCTAssertEqual(LaunchRoutingPolicy.decideReopen(devices: [pixel, galaxy]), .showHub)
    }

    @MainActor
    func testPreviewDevicesModesAndKeepRunningInTrayDefault() throws {
        let one = AppState.previewDevices(mode: "1")
        XCTAssertEqual(one.filter(\.online).count, 1)
        XCTAssertEqual(one.first(where: \.online)?.displayName, "Pixel 10a")

        let two = AppState.previewDevices(mode: "2")
        XCTAssertEqual(two.count, 2)
        XCTAssertTrue(two.allSatisfy(\.online))
        XCTAssertEqual(two.map(\.displayName), ["Pixel 10a", "Galaxy S25"])
        XCTAssertEqual(two.map(\.transportLabel), ["Wi-Fi", "USB"])

        let suite = "local.adbmirror.test.launch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(coreClient: nil, defaults: defaults)
        XCTAssertTrue(state.keepRunningInTray)
    }
}

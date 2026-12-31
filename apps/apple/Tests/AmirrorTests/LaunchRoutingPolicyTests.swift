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
    private let tablet = AndroidDeviceRow(
        id: "TABLET01",
        serial: "TABLET01",
        displayName: "Pixel Tablet",
        transportLabel: "Wi-Fi",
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
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [pixel, galaxy, tablet], initialViewEnv: nil),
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
        XCTAssertEqual(LaunchRoutingPolicy.decideReopen(devices: [pixel, galaxy, tablet]), .showHub)
    }

    func testDeduplicatesSamePhoneUsbAndWifiPreferringUsb() {
        let pixelUsb = AndroidDeviceRow(
            id: "PIXELUSB01",
            serial: "PIXELUSB01",
            displayName: "Pixel 10a",
            transportLabel: "USB",
            online: true,
            resolution: "Auto"
        )
        let hwMap = [
            pixelUsb.serial: "HW-PIXEL-10A",
            pixel.serial: "HW-PIXEL-10A",
            galaxy.serial: "HW-GALAXY-S25",
        ]

        // USB-first order
        XCTAssertEqual(
            LaunchRoutingPolicy.distinctConnectableDevices([pixelUsb, pixel], hardwareSerials: hwMap),
            [pixelUsb]
        )
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [pixelUsb, pixel], initialViewEnv: nil, hardwareSerials: hwMap),
            .mirrorDevice(pixelUsb)
        )
        XCTAssertEqual(
            LaunchRoutingPolicy.decideReopen(devices: [pixelUsb, pixel], hardwareSerials: hwMap),
            .mirrorDevice(pixelUsb)
        )

        // Wi-Fi-first order still prefers USB
        XCTAssertEqual(
            LaunchRoutingPolicy.distinctConnectableDevices([pixel, pixelUsb], hardwareSerials: hwMap),
            [pixelUsb]
        )
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [pixel, pixelUsb], initialViewEnv: nil, hardwareSerials: hwMap),
            .mirrorDevice(pixelUsb)
        )
        XCTAssertEqual(
            LaunchRoutingPolicy.decideReopen(devices: [pixel, pixelUsb], hardwareSerials: hwMap),
            .mirrorDevice(pixelUsb)
        )

        // Two distinct physical phones still open Hub
        XCTAssertEqual(
            LaunchRoutingPolicy.decide(devices: [pixel, pixelUsb, galaxy], initialViewEnv: nil, hardwareSerials: hwMap),
            .showHub
        )
        XCTAssertEqual(
            LaunchRoutingPolicy.decideReopen(devices: [pixel, pixelUsb, galaxy], hardwareSerials: hwMap),
            .showHub
        )
    }

    func testNextSelectedDeviceIdKeyboardNavigationAndClamping() {
        let list = [pixel, galaxy, tablet]
        XCTAssertNil(LaunchRoutingPolicy.nextSelectedDeviceId(current: nil, devices: [], direction: .right))
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: nil, devices: list, direction: .right), pixel.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: "missing", devices: list, direction: .down), pixel.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: pixel.id, devices: list, direction: .left), pixel.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: pixel.id, devices: list, direction: .up), pixel.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: pixel.id, devices: list, direction: .right), galaxy.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: galaxy.id, devices: list, direction: .down), tablet.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: tablet.id, devices: list, direction: .right), tablet.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: tablet.id, devices: list, direction: .down), tablet.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: tablet.id, devices: list, direction: .left), galaxy.id)
        XCTAssertEqual(LaunchRoutingPolicy.nextSelectedDeviceId(current: galaxy.id, devices: list, direction: .up), pixel.id)
    }

    @MainActor
    func testTransientScanFailureDoesNotConsumeLaunchRoutingAndRecovers() throws {
        let suite = "local.adbmirror.test.retry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let oneDeviceState = AppState(coreClient: nil, defaults: defaults)
        XCTAssertNil(oneDeviceState.consumeLaunchRoute(scanSucceeded: false, initialViewEnv: nil))
        oneDeviceState.devices = [pixel]
        XCTAssertEqual(
            oneDeviceState.consumeLaunchRoute(scanSucceeded: true, initialViewEnv: nil),
            .mirrorDevice(pixel)
        )
        oneDeviceState.devices = [pixel, galaxy]
        XCTAssertNil(oneDeviceState.consumeLaunchRoute(scanSucceeded: true, initialViewEnv: nil))

        let hubState = AppState(coreClient: nil, defaults: defaults)
        XCTAssertNil(hubState.consumeLaunchRoute(scanSucceeded: false, initialViewEnv: nil))
        hubState.devices = [pixel, galaxy]
        XCTAssertEqual(
            hubState.consumeLaunchRoute(scanSucceeded: true, initialViewEnv: nil),
            .showHub
        )

        let overrideState = AppState(coreClient: nil, defaults: defaults)
        XCTAssertEqual(
            overrideState.consumeLaunchRoute(scanSucceeded: false, initialViewEnv: "apps"),
            .showHub
        )
        XCTAssertNil(overrideState.consumeLaunchRoute(scanSucceeded: true, initialViewEnv: nil))
    }

    @MainActor
    func testTrayMirrorTapRetargetsSelectionOnlyWhenNoSheetIsOpen() throws {
        XCTAssertTrue(AppState.shouldRetargetSelectionForTrayAction(activeSheet: nil))
        XCTAssertFalse(AppState.shouldRetargetSelectionForTrayAction(activeSheet: .files))
        XCTAssertFalse(AppState.shouldRetargetSelectionForTrayAction(activeSheet: .apps))
        XCTAssertFalse(AppState.shouldRetargetSelectionForTrayAction(activeSheet: .cast))

        let suite = "local.adbmirror.test.tray.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(coreClient: nil, defaults: defaults)
        state.selectedDeviceId = pixel.id

        for sheet: ActiveHubSheet in [.files, .apps, .cast, .wireless] {
            state.activeSheet = sheet
            state.handleMenuBarMirrorTap(offlineDevice)
            XCTAssertEqual(state.selectedDeviceId, pixel.id)
        }

        state.activeSheet = nil
        state.handleMenuBarMirrorTap(offlineDevice)
        XCTAssertEqual(state.selectedDeviceId, offlineDevice.id)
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

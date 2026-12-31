@testable import AmirrorMac
import AmirrorCoreFFI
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

    private func makeCoreClient() throws -> AmirrorCoreClient {
        guard let env = ProcessInfo.processInfo.environment["AMIRROR_CORE_LIB"],
              FileManager.default.fileExists(atPath: env) else {
            throw XCTSkip("AMIRROR_CORE_LIB not set")
        }
        return try AmirrorCoreClient(libraryPath: env)
    }

    private func snapRow(_ row: AndroidDeviceRow, hw: String? = nil) throws -> AmirrorDeviceSnapshotRow {
        let isWifi = row.transportLabel == "Wi-Fi" || row.serial.contains(":")
        let dict: [String: Any] = [
            "serial": row.serial,
            "state": row.online ? "device" : row.resolution,
            "online": row.online,
            "unauthorized": false,
            "display_name": row.displayName,
            "is_wifi": isWifi,
            "is_emulator": row.isEmulator,
            "transport_label": row.transportLabel,
            "resolution": row.resolution,
            "hardware_serial": hw as Any,
        ].compactMapValues { $0 is NSNull ? nil : $0 }
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(AmirrorDeviceSnapshotRow.self, from: data)
    }

    func testCoreLaunchRouteAndUsbOverWifiDedup() throws {
        let client = try makeCoreClient()
        let pixelUsb = AndroidDeviceRow(
            id: "PIXELUSB01",
            serial: "PIXELUSB01",
            displayName: "Pixel 10a",
            transportLabel: "USB",
            online: true,
            resolution: "Auto"
        )
        let rWifi = try snapRow(pixel, hw: "HW-PIXEL")
        let rUsb = try snapRow(pixelUsb, hw: "HW-PIXEL")
        let rGalaxy = try snapRow(galaxy, hw: "HW-GALAXY")
        let rOffline = try snapRow(offlineDevice)

        XCTAssertEqual(try client.evaluateLaunchRoute(devices: []).kind, AmirrorLaunchRoute.stayInTray)
        XCTAssertEqual(try client.evaluateLaunchRoute(devices: [rOffline]).kind, AmirrorLaunchRoute.stayInTray)

        let one = try client.evaluateLaunchRoute(devices: [rWifi, rUsb])
        XCTAssertEqual(one.kind, AmirrorLaunchRoute.mirrorDevice)
        XCTAssertEqual(one.serial, pixelUsb.serial)
        XCTAssertEqual(one.distinctCount, 1)

        let suppressed = try client.evaluateLaunchRoute(suppressAutoMirror: true, devices: [rUsb])
        XCTAssertEqual(suppressed.kind, AmirrorLaunchRoute.showHub)
        XCTAssertTrue(suppressed.suppressed)

        let two = try client.evaluateLaunchRoute(devices: [rWifi, rUsb, rGalaxy])
        XCTAssertEqual(two.kind, AmirrorLaunchRoute.showHub)
        XCTAssertEqual(two.distinctCount, 2)

        XCTAssertEqual(try client.evaluateLaunchRoute(initialView: "files", devices: [rUsb]).kind, AmirrorLaunchRoute.showHub)
        XCTAssertEqual(try client.evaluateLaunchRoute(initialView: "mirror_cast", devices: [rUsb, rGalaxy]).kind, AmirrorLaunchRoute.stayInTray)
        XCTAssertEqual(try client.evaluateLaunchRoute(isReopen: true, devices: []).kind, AmirrorLaunchRoute.showHub)
        XCTAssertEqual(try client.evaluateLaunchRoute(isReopen: true, devices: [rWifi, rUsb]).serial, pixelUsb.serial)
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

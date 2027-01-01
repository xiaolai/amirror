import XCTest
@testable import AmirrorMac

final class DiagnosticsAndResetTests: XCTestCase {
    func testRedactScrubsIpsSerialsTokensPathsAndPairingUrls() {
        let raw = "pair=amirror://pair?v=1&host=203.0.113.42&port=9999&pin=abcdef0123456789abcdef0123456789&token=fedcba9876543210fedcba9876543210 user=/Users/alice/Desktop serial=R3CR0001XYZ ipv6=fe80::1ff:fe23:4567:890a ip=198.51.100.5:5555"
        let clean = DiagnosticsExporter.redact(raw, knownSerials: ["R3CR0001XYZ"])
        XCTAssertFalse(clean.contains("203.0.113.42"))
        XCTAssertFalse(clean.contains("198.51.100.5"))
        XCTAssertFalse(clean.contains("abcdef0123456789"))
        XCTAssertFalse(clean.contains("fedcba9876543210"))
        XCTAssertFalse(clean.contains("/Users/alice"))
        XCTAssertFalse(clean.contains("R3CR0001XYZ"))
        XCTAssertFalse(clean.contains("fe80"))
        XCTAssertTrue(clean.contains("amirror://pair?<redacted>"))
        XCTAssertTrue(clean.contains("<serial>"))
        XCTAssertTrue(clean.contains("~"))
    }

    @MainActor
    func testBuildReportRedactsDeviceSerialsAndLogs() {
        let suite = UserDefaults(suiteName: "DiagnosticsAndResetTests.\(UUID().uuidString)")!
        let state = AppState(defaults: suite, profilePath: nil)
        state.devices = [
            AndroidDeviceRow(
                id: "203.0.113.99:5555",
                serial: "203.0.113.99:5555",
                displayName: "Test Phone",
                transportLabel: "Wi-Fi",
                online: true,
                resolution: "1080x2400"
            ),
        ]
        let report = DiagnosticsExporter.buildReport(
            state: state,
            recentLogs: ["Connected to 203.0.113.99:5555 token=deadbeef1234"]
        )
        XCTAssertTrue(report.contains("aMirror Diagnostics (Redacted)"))
        XCTAssertTrue(report.contains("Devices: total=1 online=1"))
        XCTAssertFalse(report.contains("203.0.113.99"))
        XCTAssertFalse(report.contains("deadbeef1234"))
    }

    @MainActor
    func testResetAllSettingsRestoresDefaultsAndPreservesSavedEndpoints() throws {
        let suiteName = "DiagnosticsAndResetTests.reset.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("amirror-rst-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let profilePath = tempDir.appendingPathComponent("profiles.json").path
        suite.set("off", forKey: "amirror.defaults.clipboardSyncMode")
        let state = AppState(defaults: suite, profilePath: profilePath)
        state.saveWirelessEndpoint(alias: "Desk", hostPort: "203.0.113.20:5555")
        state.autoReconnect = false
        state.keepScreenAwake = true
        state.notificationsEnabled = true
        state.notificationAllowedAppsText = "com.example.chat"
        state.dynamicDockIconEnabled = true
        state.keepRunningInTray = false
        state.resetAllSettings()
        XCTAssertFalse(state.notificationsEnabled)
        XCTAssertEqual(state.notificationAllowedAppsText, "")
        XCTAssertFalse(state.dynamicDockIconEnabled)
        XCTAssertTrue(state.keepRunningInTray)
        XCTAssertEqual(state.clipboardSyncMode, "textAndImages")
        XCTAssertNil(suite.string(forKey: "amirror.defaults.clipboardSyncMode"))
        let reloaded = AppState(defaults: suite, profilePath: profilePath)
        XCTAssertTrue(reloaded.wirelessEndpoints.contains { $0.alias == "Desk" && $0.hostPort == "203.0.113.20:5555" })
    }
}

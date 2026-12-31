import XCTest
@testable import AmirrorMac

final class SpinaStringsTests: XCTestCase {
    func testLoadsGeneratedXcstringsForEnglishAndSimplifiedChinese() {
        XCTAssertEqual(SpinaStrings.tr("action_open_camera", locale: "en"), "Open Phone Camera")
        XCTAssertEqual(SpinaStrings.tr("action_refresh", locale: "en"), "Refresh")
        XCTAssertEqual(SpinaStrings.tr("action_send_text", locale: "en"), "Send Text")
        XCTAssertEqual(SpinaStrings.tr("action_transfer_files", locale: "en"), "Transfer Files")
        XCTAssertEqual(SpinaStrings.tr("action_pair_helper", locale: "en"), "Pair Helper")
        XCTAssertEqual(SpinaStrings.tr("action_wifi_adb", locale: "en"), "Wi-Fi ADB")
        XCTAssertEqual(SpinaStrings.tr("action_open_camera", locale: "zh-Hans"), "打开手机相机")
        XCTAssertEqual(SpinaStrings.tr("action_refresh", locale: "zh-Hans"), "刷新")
        XCTAssertEqual(SpinaStrings.tr("action_transfer_files", locale: "zh-Hans"), "传输文件")
        XCTAssertEqual(SpinaStrings.tr("missing_key_fallback", locale: "en"), "missing_key_fallback")
    }

    func testResolvesPreferredLanguagesAutomaticallyWithoutLproj() {
        XCTAssertEqual(
            SpinaStrings.tr("action_open_camera", locale: nil, preferredLanguages: ["zh-Hans-CN", "en-US"]),
            "打开手机相机"
        )
        XCTAssertEqual(
            SpinaStrings.tr("action_refresh", locale: nil, preferredLanguages: ["zh-Hans-CN", "en-US"]),
            "刷新"
        )
        XCTAssertEqual(
            SpinaStrings.tr("action_open_camera", locale: nil, preferredLanguages: ["en-US"]),
            "Open Phone Camera"
        )
        XCTAssertEqual(
            SpinaStrings.tr("action_refresh", locale: nil, preferredLanguages: ["en-US"]),
            "Refresh"
        )
    }
}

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
            SpinaStrings.tr("settings_window_title", locale: nil, preferredLanguages: ["zh-Hans"]),
            "aMirror 设置"
        )
        XCTAssertEqual(
            SpinaStrings.tr("cast_new_code", locale: nil, preferredLanguages: ["zh-Hans"]),
            "生成新配对码"
        )
        XCTAssertEqual(
            SpinaStrings.tr("wifi_qr_pairing", locale: nil, preferredLanguages: ["zh-Hans"]),
            "二维码配对"
        )
        XCTAssertEqual(
            SpinaStrings.tr("mirror_mute", locale: nil, preferredLanguages: ["zh-Hans"]),
            "静音"
        )
        XCTAssertEqual(
            SpinaStrings.tr("apps_search_placeholder", locale: nil, preferredLanguages: ["zh-Hans"]),
            "搜索应用…"
        )
        XCTAssertEqual(
            SpinaStrings.tr("files_upload", locale: nil, preferredLanguages: ["zh-Hans"]),
            "上传"
        )
        XCTAssertEqual(
            SpinaStrings.tr("help_title", locale: nil, preferredLanguages: ["zh-Hans"]),
            "故障排查与快捷键"
        )
        XCTAssertTrue(SpinaStrings.tr("settings_keyboard_hint", locale: "zh-Hans").contains("CJK"))
        XCTAssertTrue(SpinaStrings.tr("mirror_send_text_subtitle", locale: "zh-Hans").contains("CJK"))
        XCTAssertTrue(SpinaStrings.tr("mirror_camera_for_device_fmt", locale: "zh-Hans").contains("{name}"))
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

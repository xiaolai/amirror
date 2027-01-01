#include "backend.hpp"
#include "device_model.hpp"
#include "ffmpeg_decode.h"
#include "input_map.hpp"
#include "spina_tokens.generated.hpp"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QImage>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSet>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QtTest/QtTest>
#include <rhi/qshader.h>

namespace {

QString writeFakeAdbScript(const QTemporaryDir& dir, const QString& name, const QString& body) {
    const QString path = dir.filePath(name);
    QFile f(path);
    if (!f.open(QIODevice::WriteOnly | QIODevice::Truncate)) {
        return {};
    }
    f.write("#!/bin/sh\n");
    f.write(body.toUtf8());
    f.write("\n");
    f.close();
    f.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner |
                     QFileDevice::ReadGroup | QFileDevice::ExeGroup |
                     QFileDevice::ReadOther | QFileDevice::ExeOther);
    return path;
}

}  // namespace

class TestAmirrorKde final : public QObject {
    Q_OBJECT

private slots:
    void parsesAdbDevicesAndBatteryOutput() {
        amirror::kde::AmirrorBackend backend(/*demoMode=*/true);
        const QString sample = QStringLiteral(
            "List of devices attached\n"
            "4B190DLHN00214\tdevice usb:1-1 model:Pixel_10a transport_id:4\n"
            "203.0.113.10:5555\tdevice model:Galaxy_S25_Ultra transport_id:7\n"
            "emulator-5554\tdevice model:sdk_gphone64 transport_id:8\n"
            "NOPE12345\tno permissions (missing udev rules?) usb:1-2 transport_id:10\n"
            "ZY22K98MNP\toffline transport_id:9\n"
        );
        const auto rows = backend.parseAdbDevicesViaCore(sample);
        QCOMPARE(rows.size(), 5);
        QCOMPARE(rows[0].displayName, QStringLiteral("Pixel 10a"));
        QCOMPARE(rows[0].transportLabel, QStringLiteral("USB"));
        QCOMPARE(rows[0].resolution, QStringLiteral("Auto"));
        QCOMPARE(rows[0].hardwareSerial, QStringLiteral("4B190DLHN00214"));
        QVERIFY(rows[0].online);
        QCOMPARE(rows[1].transportLabel, QStringLiteral("Wi-Fi"));
        QVERIFY(rows[1].hardwareSerial.isEmpty());
        QVERIFY(rows[1].online);
        QCOMPARE(rows[2].transportLabel, QStringLiteral("Emulator"));
        QVERIFY(rows[2].online);
        QVERIFY(!rows[3].online);
        QCOMPARE(rows[3].transportLabel, QStringLiteral("No Permissions"));
        QCOMPARE(rows[3].resolution, QStringLiteral("no permissions"));
        QVERIFY(!rows[4].online);
        QCOMPARE(rows[4].transportLabel, QStringLiteral("Offline"));

        const auto bat = backend.parseBatteryViaCore(
            QStringLiteral("  USB powered: true\n  status: 2\n  level: 84\n")
        );
        QVERIFY(bat.valid);
        QCOMPARE(bat.level, 84);
        QVERIFY(bat.charging);
        QCOMPARE(bat.label(), QStringLiteral("84% • Charging"));

        const auto batBad = backend.parseBatteryViaCore(QStringLiteral("  level: 199\n"));
        QVERIFY(!batBad.valid);

        // Charge-limited plugged-in phone (status=4 NOT_CHARGING, USB powered=true) must NOT report Charging.
        const auto batNotCharging = backend.parseBatteryViaCore(
            QStringLiteral("  USB powered: true\n  status: 4\n  level: 80\n")
        );
        QVERIFY(batNotCharging.valid);
        QCOMPARE(batNotCharging.level, 80);
        QVERIFY(!batNotCharging.charging);

        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString fakeAdb = writeFakeAdbScript(
            dir,
            QStringLiteral("fake_adb"),
            QStringLiteral("printf 'List of devices attached\\n4B190DLHN00214\\tdevice model:Pixel_10a transport_id:1\\n'")
        );
        QVERIFY(!fakeAdb.isEmpty());
        QVector<amirror::kde::DeviceEntry> listed;
        QString err;
        QVERIFY2(backend.listAdbDevicesViaCore(fakeAdb, 5000, false, false, &listed, &err), qPrintable(err));
        QCOMPARE(listed.size(), 1);
        QCOMPARE(listed[0].serial, QStringLiteral("4B190DLHN00214"));
        QCOMPARE(listed[0].displayName, QStringLiteral("Pixel 10a"));

        QString outText;
        QString errText;
        QVERIFY(!amirror::kde::AmirrorBackend::parseAdbExecResponse(
            QByteArrayLiteral(R"({"ok":true,"status":1,"stdout_b64":"","stderr_b64":"YWRiIGZhaWxlZA=="})"),
            &outText,
            &errText
        ));
        QVERIFY(!errText.isEmpty());
        QVERIFY(!amirror::kde::AmirrorBackend::parseAdbExecResponse(
            QByteArrayLiteral(R"({"ok":true,"status":null,"stdout_b64":""})"),
            &outText,
            &errText
        ));
        QVERIFY(amirror::kde::AmirrorBackend::parseAdbExecResponse(
            QByteArrayLiteral(R"({"ok":true,"status":0,"stdout_b64":"T0s="})"),
            &outText,
            &errText
        ));
        QCOMPARE(outText, QStringLiteral("OK"));
    }

    void realFfmpegH264AnnexbDecodeAndCodecReset() {
        Q_INIT_RESOURCE(amirror_video_shaders);
        QFile vertFile(QStringLiteral(":/app/amirror/shaders/shaders/video.vert.qsb"));
        QFile fragFile(QStringLiteral(":/app/amirror/shaders/shaders/video.frag.qsb"));
        QVERIFY2(vertFile.open(QIODevice::ReadOnly), "Missing embedded video.vert.qsb");
        QVERIFY2(fragFile.open(QIODevice::ReadOnly), "Missing embedded video.frag.qsb");
        QVERIFY2(QShader::fromSerialized(vertFile.readAll()).isValid(), "video.vert.qsb failed QShader deserialization");
        QVERIFY2(QShader::fromSerialized(fragFile.readAll()).isValid(), "video.frag.qsb failed QShader deserialization");
#if AMIRROR_HAVE_FFMPEG
        QVERIFY(amirror_ff_available() != 0);
        const QString dataDir = QString::fromUtf8(AMIRROR_TEST_DATA_DIR);

        QFile fH264(QDir(dataDir).filePath(QStringLiteral("test_frame_64x64.h264")));
        QVERIFY2(fH264.open(QIODevice::ReadOnly), "Failed to open H.264 fixture");
        const QByteArray h264 = fH264.readAll();
        QVERIFY(!h264.isEmpty());

        QFile fHevc(QDir(dataDir).filePath(QStringLiteral("test_frame_64x64.hevc")));
        QVERIFY2(fHevc.open(QIODevice::ReadOnly), "Failed to open HEVC fixture");
        const QByteArray hevc = fHevc.readAll();
        QVERIFY(!hevc.isEmpty());

        amirror_ff_decoder_t* dec = amirror_ff_decoder_create(AMIRROR_FF_CODEC_H264, 1);
        QVERIFY(dec != nullptr);

        amirror_ff_frame_t frame{};
        // Empty packet safety
        QCOMPARE(amirror_ff_decoder_decode(dec, AMIRROR_FF_CODEC_H264, nullptr, 0, 0, 0, 1, &frame), 0);

        int32_t rc = amirror_ff_decoder_decode(
            dec,
            AMIRROR_FF_CODEC_H264,
            reinterpret_cast<const uint8_t*>(h264.constData()),
            static_cast<size_t>(h264.size()),
            0,
            0,
            1,
            &frame
        );
        if (rc == 0) {
            amirror_ff_frame_release_dmabuf(&frame);
            rc = amirror_ff_decoder_flush(dec, 1, &frame);
        }
        QCOMPARE(rc, 1);
        QCOMPARE(frame.width, 64u);
        QCOMPARE(frame.height, 64u);
        QCOMPARE(frame.hw_accel_active, amirror_ff_decoder_hw_accel(dec));
        const QString h264Backend = QString::fromUtf8(amirror_ff_decoder_backend_name(dec));
        QCOMPARE(h264Backend.startsWith(QStringLiteral("vaapi:")), frame.hw_accel_active != 0);
        QCOMPARE(frame.has_dmabuf, 0);
        QVERIFY(frame.bgra_data != nullptr);
        QVERIFY(frame.bgra_stride >= 64u * 4u);
        size_t nonzero = 0;
        QSet<uint8_t> distinctB;
        for (size_t i = 0; i < frame.bgra_len; ++i) {
            if (frame.bgra_data[i] != 0) nonzero++;
            if ((i % 4) == 0) distinctB.insert(frame.bgra_data[i]);
        }
        QVERIFY2(nonzero > 1000, "Expected non-zero BGRA pixel data from H.264 decode");
        QVERIFY2(distinctB.size() > 8, "Expected varied color content from H.264 decode");
        amirror_ff_frame_release_dmabuf(&frame);

        // Codec switch H.264 -> HEVC
        rc = amirror_ff_decoder_decode(
            dec,
            AMIRROR_FF_CODEC_HEVC,
            reinterpret_cast<const uint8_t*>(hevc.constData()),
            static_cast<size_t>(hevc.size()),
            33000,
            0,
            1,
            &frame
        );
        if (rc == 0) {
            amirror_ff_frame_release_dmabuf(&frame);
            rc = amirror_ff_decoder_flush(dec, 1, &frame);
        }
        QCOMPARE(rc, 1);
        QCOMPARE(frame.width, 64u);
        QCOMPARE(frame.height, 64u);
        QCOMPARE(frame.hw_accel_active, amirror_ff_decoder_hw_accel(dec));
        const QString hevcBackend = QString::fromUtf8(amirror_ff_decoder_backend_name(dec));
        QCOMPARE(hevcBackend.startsWith(QStringLiteral("vaapi:")), frame.hw_accel_active != 0);
        amirror_ff_frame_release_dmabuf(&frame);

        // Explicit reset back to H.264
        QCOMPARE(amirror_ff_decoder_reset(dec, AMIRROR_FF_CODEC_H264), 0);
        rc = amirror_ff_decoder_decode(
            dec,
            AMIRROR_FF_CODEC_H264,
            reinterpret_cast<const uint8_t*>(h264.constData()),
            static_cast<size_t>(h264.size()),
            66000,
            0,
            1,
            &frame
        );
        if (rc == 0) {
            amirror_ff_frame_release_dmabuf(&frame);
            rc = amirror_ff_decoder_flush(dec, 1, &frame);
        }
        QCOMPARE(rc, 1);
        amirror_ff_frame_release_dmabuf(&frame);
        amirror_ff_decoder_destroy(dec);
#else
        QFAIL("FFmpeg 9 decode shim must be compiled on linux_avx2");
#endif
    }

    void pointerClampingButtonsScrollAndKeymap() {
        QCOMPARE(amirror::kde::mapMouseButtonAction(Qt::LeftButton), amirror::kde::MouseButtonAction::Touch);
        QCOMPARE(amirror::kde::mapMouseButtonAction(Qt::MiddleButton), amirror::kde::MouseButtonAction::Home);
        QCOMPARE(amirror::kde::mapMouseButtonAction(Qt::RightButton), amirror::kde::MouseButtonAction::Back);
        QCOMPARE(amirror::kde::mapMouseButtonAction(Qt::ExtraButton1), amirror::kde::MouseButtonAction::Ignore);

        const QRectF fit = amirror::kde::aspectFitRect(300.0, 200.0, 100, 200);
        QVERIFY(qAbs(fit.x() - 100.0) < 0.01);
        QVERIFY(qAbs(fit.width() - 100.0) < 0.01);

        double nx = 0.0, ny = 0.0;
        QVERIFY(amirror::kde::mapPointerToNormalized(150.0, 100.0, 300.0, 200.0, 100, 200, &nx, &ny));
        QVERIFY(qAbs(nx - 0.5) < 0.01);
        QVERIFY(qAbs(ny - 0.5) < 0.01);

        QVERIFY(amirror::kde::mapPointerToNormalized(-50.0, 500.0, 300.0, 200.0, 100, 200, &nx, &ny));
        QCOMPARE(nx, 0.0);
        QCOMPARE(ny, 1.0);

        double sx = 0.0, sy = 0.0;
        amirror::kde::mapScrollDelta(240.0, -5000.0, &sx, &sy);
        QCOMPARE(sx, 2.0);
        QCOMPARE(sy, -16.0);

        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_Return), 66);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_Backspace), 67);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_Escape), 111);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_A), 29);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_5), 12);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_Exclam), 8);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_Question), 76);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_Underscore), 69);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_AsciiTilde), 68);
        QCOMPARE(amirror::kde::mapQtKeyToAndroidKeycode(Qt::Key_ParenRight), 7);
    }

    void consumesSpinaTokensAndDefaults() {
        QCOMPARE(amirror::tokens::kI18nKeyCount, 516);
        QCOMPARE(QString::fromLatin1(amirror::tokens::kLightAccent), QStringLiteral("#0066CC"));
        QCOMPARE(QString::fromLatin1(amirror::tokens::kDarkAccent), QStringLiteral("#4DA3FF"));

        amirror::kde::AmirrorBackend backend(/*demoMode=*/true);
        QCOMPARE(backend.kernelAbiVersion(), 1u);
        QCOMPARE(backend.mediaAbiVersion(), 1u);
        QCOMPARE(backend.targetFps(), 60);
        QCOMPARE(backend.videoQuality(), QStringLiteral("Balanced"));
        QCOMPARE(backend.audioEnabled(), true);
        QCOMPARE(backend.autoReconnect(), true);
        QCOMPARE(backend.clipboardSyncMode(), QStringLiteral("textAndImages"));
        QCOMPARE(backend.deviceModel()->rowCount(), 3);
#if AMIRROR_HAVE_PIPEWIRE
        QVERIFY(backend.pipeWireAvailable());
#else
        QVERIFY(!backend.pipeWireAvailable());
#endif
        QVERIFY(!backend.pipeWireRunning());
    }

    void persistenceRoundTripAndPipewireLifecycle() {
        // Hardware serial validation is enforced in Rust core (amirror_core::is_valid_hardware_serial).

        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString profileFile = dir.filePath(QStringLiteral("profiles.json"));

        {
            amirror::kde::AmirrorBackend b(/*demoMode=*/true, profileFile);
            b.setVideoQuality(QStringLiteral("High quality"));
            b.setTargetFps(120);
            b.setAudioEnabled(false);
            b.setDirectHidMode(true);
            b.setClipboardSyncMode(QStringLiteral("textOnly"));
            QVERIFY(b.saveProfileForSerial(QStringLiteral("4B190DLHN00214")));
            QVERIFY(!b.saveProfileForSerial(QStringLiteral("203.0.113.10:5555")));
            QVERIFY(!b.saveProfileForSerial(QStringLiteral("emulator-5554")));

            // PipeWire lifecycle start/stop must be safe whether daemon is active or absent.
            (void)b.startAudioHookForTest();
            b.stopAudioHookForTest();
            QVERIFY(!b.pipeWireRunning());
        }

        {
            amirror::kde::AmirrorBackend reopened(/*demoMode=*/true, profileFile);
            QVERIFY(reopened.loadProfileForSerial(QStringLiteral("4B190DLHN00214")));
            QCOMPARE(reopened.videoQuality(), QStringLiteral("High quality"));
            QCOMPARE(reopened.targetFps(), 120);
            QCOMPARE(reopened.audioEnabled(), false);
            QCOMPARE(reopened.directHidMode(), true);
            QCOMPARE(reopened.clipboardSyncMode(), QStringLiteral("textOnly"));

            // linux-prefs.json sidecar must never be recreated.
            QVERIFY(!QFileInfo::exists(dir.filePath(QStringLiteral("linux-prefs.json"))));

            // Loading a different serial lacking a mirror_direct_hid_mode entry must reset directHidMode_.
            QVERIFY(reopened.loadProfileForSerial(QStringLiteral("R3CX402ABCD")));
            QCOMPARE(reopened.directHidMode(), false);

            // Stopping a session clears any cached decoded frame.
            const QString h264Path = QDir(QString::fromUtf8(AMIRROR_TEST_DATA_DIR))
                .filePath(QStringLiteral("test_frame_64x64.h264"));
            QVERIFY(reopened.loadDemoH264(h264Path));
            QVERIFY(!reopened.latestDecodedFrame().isNull());
            reopened.stopMirroring();
            QVERIFY(reopened.latestDecodedFrame().isNull());
        }
    }

    void waylandClipboardAndKernelPrivacyFailClosed() {
        amirror::kde::AmirrorBackend backend(/*demoMode=*/true);
        QVERIFY(!backend.checkKernelClipboardPrivacyWithMeta(
            QStringLiteral("textAndImages"),
            QStringList{QStringLiteral("text/plain"), QStringLiteral("x-kde-passwordManagerHint")},
            false, false, false
        ));
        QVERIFY(!backend.checkKernelClipboardPrivacyWithMeta(
            QStringLiteral("textAndImages"),
            QStringList{QStringLiteral("application/x-nspasteboard-concealed")},
            false, false, false
        ));
        QVERIFY(backend.checkKernelClipboardPrivacyWithMeta(
            QStringLiteral("textAndImages"),
            QStringList{QStringLiteral("text/plain")},
            false, false, false
        ));

        QVERIFY(!backend.checkKernelClipboardPrivacy(QStringLiteral("textAndImages"), true, false));
        QVERIFY(backend.checkKernelClipboardPrivacy(QStringLiteral("textAndImages"), false, false));
        QCOMPARE(backend.readAudioSilenceFrames(16), 0u);

        backend.setAllTogglesOn();
        QVERIFY(backend.audioEnabled());
        QVERIFY(backend.directHidMode());
        QVERIFY(backend.keepPhoneScreenAwake());
        QVERIFY(backend.keepRunningInTray());
        QVERIFY(!backend.notificationsEnabled());
        QVERIFY(!backend.notificationRepliesEnabled());

        backend.setAudioEnabled(false);
        QVERIFY(!backend.audioEnabled());
        QVERIFY(!backend.pipeWireRunning());
    }

    void trayPreferencePersistenceAndAvailabilityGuard() {
        // Guard must fail closed whenever system tray is unavailable or Quit was requested.
        QVERIFY(!amirror::kde::AmirrorBackend::shouldHideToTrayOnClose(false, true, false));
        QVERIFY(!amirror::kde::AmirrorBackend::shouldHideToTrayOnClose(true, false, false));
        QVERIFY(!amirror::kde::AmirrorBackend::shouldHideToTrayOnClose(true, true, true));
        QVERIFY(amirror::kde::AmirrorBackend::shouldHideToTrayOnClose(true, true, false));

        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString profileFile = dir.filePath(QStringLiteral("profiles.json"));

        {
            amirror::kde::AmirrorBackend b(/*demoMode=*/true, profileFile);
            b.setKeepRunningInTray(true);
            b.setDirectHidMode(true);
            QVERIFY(b.saveProfileForSerial(QStringLiteral("4B190DLHN00214")));
        }

        {
            amirror::kde::AmirrorBackend reopened(/*demoMode=*/true, profileFile);
            QVERIFY(reopened.keepRunningInTray());
            QVERIFY(reopened.loadProfileForSerial(QStringLiteral("4B190DLHN00214")));
            QVERIFY(reopened.directHidMode());
            QVERIFY(reopened.keepRunningInTray());
            // Saving another serial must not clobber global tray preference or the first serial.
            reopened.setSelectedIndex(1);
            reopened.setDirectHidMode(false);
            QVERIFY(reopened.saveProfileForSerial(QStringLiteral("R3CX402ABCD")));
            reopened.setKeepRunningInTray(false);
        }

        {
            amirror::kde::AmirrorBackend reopened2(/*demoMode=*/true, profileFile);
            QVERIFY(!reopened2.keepRunningInTray());
            QVERIFY(reopened2.loadProfileForSerial(QStringLiteral("4B190DLHN00214")));
            QVERIFY(reopened2.directHidMode());
            QVERIFY(reopened2.loadProfileForSerial(QStringLiteral("R3CX402ABCD")));
            QVERIFY(!reopened2.directHidMode());
            QVERIFY(!QFileInfo::exists(dir.filePath(QStringLiteral("linux-prefs.json"))));
        }
    }

    void legacyLinuxPrefsMigration() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString profileFile = dir.filePath(QStringLiteral("profiles.json"));
        const QString legacyFile = dir.filePath(QStringLiteral("linux-prefs.json"));

        // Seed existing v1+R1 profiles.json with extended codec and an explicit false override on serial 2.
        {
            QFile pf(profileFile);
            QVERIFY(pf.open(QIODevice::WriteOnly));
            pf.write(QByteArrayLiteral(R"({
  "schema_version": 1,
  "global": {
    "keep_running_in_tray": null,
    "last_wifi_adb_endpoint": "192.0.2.88:5555",
    "saved_wifi_endpoints": []
  },
  "profiles": {
    "4B190DLHN00214": {
      "mirror_video_quality": "High quality",
      "mirror_fps": 120,
      "mirror_audio_enabled": true,
      "mirror_display_id": -1,
      "mirror_auto_reconnect": true,
      "mirror_clipboard_sync_mode": "textOnly",
      "mirror_keep_phone_screen_awake": false,
      "mirror_video_codec": "h265"
    },
    "R3CX402ABCD": {
      "mirror_video_quality": "Balanced",
      "mirror_fps": 60,
      "mirror_audio_enabled": true,
      "mirror_display_id": -1,
      "mirror_auto_reconnect": true,
      "mirror_clipboard_sync_mode": "textAndImages",
      "mirror_keep_phone_screen_awake": false,
      "mirror_direct_hid_mode": false
    }
  }
})"));
        }

        // Seed legacy linux-prefs.json with global tray flag, direct_hid_mode map
        // (including a legacy-only serial absent from profiles.json), and invalid ip:port key.
        {
            QFile lf(legacyFile);
            QVERIFY(lf.open(QIODevice::WriteOnly));
            lf.write(QByteArrayLiteral(R"({
  ":global": { "keep_running_in_tray": true },
  "4B190DLHN00214": { "direct_hid_mode": true },
  "R3CX402ABCD": { "direct_hid_mode": true },
  "LEGACYONLY001": { "direct_hid_mode": true },
  "192.0.2.9:5555": { "direct_hid_mode": true }
})"));
        }

        {
            amirror::kde::AmirrorBackend migrated(/*demoMode=*/true, profileFile);
            QVERIFY(!QFileInfo::exists(legacyFile));
            QVERIFY(migrated.keepRunningInTray());
            QCOMPARE(migrated.lastWifiAdbEndpoint(), QStringLiteral("192.0.2.88:5555"));

            QVERIFY(migrated.loadProfileForSerial(QStringLiteral("4B190DLHN00214")));
            QCOMPARE(migrated.targetFps(), 120);
            QCOMPARE(migrated.videoQuality(), QStringLiteral("High quality"));
            QCOMPARE(migrated.clipboardSyncMode(), QStringLiteral("textOnly"));
            QCOMPARE(migrated.directHidMode(), true);

            // Legacy-only serial absent from profiles.json must migrate direct_hid_mode=true.
            QVERIFY(migrated.loadProfileForSerial(QStringLiteral("LEGACYONLY001")));
            QCOMPARE(migrated.directHidMode(), true);

            // Existing explicit mirror_direct_hid_mode=false in profiles.json must NOT be clobbered.
            QVERIFY(migrated.loadProfileForSerial(QStringLiteral("R3CX402ABCD")));
            QCOMPARE(migrated.directHidMode(), false);

            QJsonObject globalObj;
            QJsonObject profilesObj;
            QVERIFY(migrated.prefsGetViaCore(&globalObj, &profilesObj, nullptr));
            QCOMPARE(
                profilesObj.value(QStringLiteral("4B190DLHN00214")).toObject().value(QStringLiteral("mirror_video_codec")).toString(),
                QStringLiteral("h265")
            );
            QVERIFY(!profilesObj.contains(QStringLiteral("192.0.2.9:5555")));
        }

        // Reopen fresh instance to confirm migrated legacy-only serial survived on disk.
        {
            amirror::kde::AmirrorBackend reopenedMigrated(/*demoMode=*/true, profileFile);
            QVERIFY(reopenedMigrated.loadProfileForSerial(QStringLiteral("LEGACYONLY001")));
            QCOMPARE(reopenedMigrated.directHidMode(), true);
        }

        // Corrupt legacy linux-prefs.json must NOT be deleted.
        {
            QFile lf(legacyFile);
            QVERIFY(lf.open(QIODevice::WriteOnly));
            lf.write(QByteArrayLiteral("{not valid json"));
        }
        {
            amirror::kde::AmirrorBackend reopened(/*demoMode=*/true, profileFile);
            QVERIFY(QFileInfo::exists(legacyFile));
        }
    }

    void clipboardImagePngValidationAndSafeArgs() {
        QString err;
        // Empty / null QImage rejected.
        QVERIFY(amirror::kde::AmirrorBackend::encodeImageToPng(QImage(), &err).isEmpty());
        QVERIFY(!err.isEmpty());

        // Real QImage encodes cleanly to valid PNG and passes live core clip_image_validate.
        QImage img(4, 4, QImage::Format_ARGB32);
        img.fill(QColor(220, 40, 80, 255));
        const QByteArray png = amirror::kde::AmirrorBackend::encodeImageToPng(img, &err);
        QVERIFY2(!png.isEmpty(), qPrintable(err));

        amirror::kde::AmirrorBackend backend(/*demoMode=*/true);
        QVERIFY2(backend.validateClipboardImageViaKernel(png, &err), qPrintable(err));
        QVERIFY(!backend.validateClipboardImageViaKernel(QByteArrayLiteral("not-a-png"), &err));
        QVERIFY(!backend.validateClipboardImageViaKernel(png.left(20), &err));
        QVERIFY(!backend.validateClipboardImageViaKernel(QByteArray(), &err));
    }

    void wifiAdbValidationAndOutputClassification() {
        amirror::kde::AmirrorBackend backend(/*demoMode=*/true);
        QString endpoint;
        QString err;

        QVERIFY2(backend.validateWifiEndpointViaCore(QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("192.0.2.50:5555"));
        QVERIFY2(backend.validateWifiEndpointViaCore(QStringLiteral("  192.0.2.50:5556  "), amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("192.0.2.50:5556"));
        QVERIFY2(backend.validateWifiEndpointViaCore(QStringLiteral("pixel-10a.local"), amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("pixel-10a.local:5555"));
        QVERIFY2(backend.validateWifiEndpointViaCore(QStringLiteral("[fe80::1]:37099"), 0, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("[fe80::1]:37099"));
        QVERIFY2(backend.validateWifiEndpointViaCore(QStringLiteral("[::1]"), amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("[::1]:5555"));

        const QStringList badEndpoints = {
            QString(),
            QStringLiteral("   "),
            QStringLiteral("-s"),
            QStringLiteral("--help"),
            QStringLiteral("192.0.2.50 5555"),
            QStringLiteral("192.0.2.50\n:5555"),
            QStringLiteral("192.0.2.50;id"),
            QStringLiteral("$(id)"),
            QStringLiteral("`id`"),
            QStringLiteral("192.0.2.50:0"),
            QStringLiteral("192.0.2.50:65536"),
            QStringLiteral("192.0.2.50:abc"),
            QStringLiteral("::1"),
            QStringLiteral("[]:5555"),
            QStringLiteral("[fe80::1]:0"),
            QStringLiteral("[fe80::1]junk"),
            QStringLiteral("..evil"),
        };
        for (const auto& bad : badEndpoints) {
            QVERIFY2(!backend.validateWifiEndpointViaCore(bad, amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(bad));
        }
        QVERIFY(!backend.validateWifiEndpointViaCore(QStringLiteral("192.0.2.50"), 0, &endpoint, &err));
        QVERIFY(!backend.validateWifiEndpointViaCore(QStringLiteral("[::1]"), 0, &endpoint, &err));
        QVERIFY(!backend.validateWifiEndpointViaCore(QStringLiteral("192.0.2.50"), -1, &endpoint, &err));

        QString code;
        QVERIFY2(backend.validatePairingCodeViaCore(QStringLiteral("123456"), &code, &err), qPrintable(err));
        QCOMPARE(code, QStringLiteral("123456"));
        QVERIFY2(backend.validatePairingCodeViaCore(QStringLiteral("123 456"), &code, &err), qPrintable(err));
        QCOMPARE(code, QStringLiteral("123456"));
        QVERIFY2(backend.validatePairingCodeViaCore(QStringLiteral(" 12-34 56 "), &code, &err), qPrintable(err));
        QCOMPARE(code, QStringLiteral("123456"));
        for (const auto& badCode : {QString(), QStringLiteral("12345"), QStringLiteral("1234567"), QStringLiteral("12a456"), QStringLiteral("123;56"), QStringLiteral("123_456")}) {
            QVERIFY2(!backend.validatePairingCodeViaCore(badCode, &code, &err), qPrintable(badCode));
        }

        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        amirror::kde::WifiAdbConnectStatus st = amirror::kde::WifiAdbConnectStatus::Failed;
        QString msg;

        const QString okAdb = writeFakeAdbScript(dir, QStringLiteral("adb_ok"), QStringLiteral("printf 'connected to 192.0.2.50:5555\\n'"));
        QVERIFY(backend.wifiConnectViaCore(okAdb, QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &st, &endpoint, &msg));
        QCOMPARE(st, amirror::kde::WifiAdbConnectStatus::Connected);
        QCOMPARE(endpoint, QStringLiteral("192.0.2.50:5555"));

        const QString alreadyAdb = writeFakeAdbScript(dir, QStringLiteral("adb_already"), QStringLiteral("printf 'already connected to 192.0.2.50:5555\\n'"));
        QVERIFY(backend.wifiConnectViaCore(alreadyAdb, QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &st, &endpoint, &msg));
        QCOMPARE(st, amirror::kde::WifiAdbConnectStatus::Connected);

        const QString authAdb = writeFakeAdbScript(dir, QStringLiteral("adb_auth"), QStringLiteral("printf 'failed to authenticate to 192.0.2.50:5555\\n'"));
        QVERIFY(backend.wifiConnectViaCore(authAdb, QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &st, &endpoint, &msg));
        QCOMPARE(st, amirror::kde::WifiAdbConnectStatus::Unauthorized);

        const QString authStderrAdb = writeFakeAdbScript(dir, QStringLiteral("adb_auth_stderr"), QStringLiteral("printf 'device unauthorized.\\n' >&2; exit 1"));
        QVERIFY(backend.wifiConnectViaCore(authStderrAdb, QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &st, &endpoint, &msg));
        QCOMPARE(st, amirror::kde::WifiAdbConnectStatus::Unauthorized);

        const QString refusedAdb = writeFakeAdbScript(dir, QStringLiteral("adb_refused"), QStringLiteral("printf 'cannot connect to 192.0.2.50:5555: Connection refused\\n'"));
        QVERIFY(backend.wifiConnectViaCore(refusedAdb, QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &st, &endpoint, &msg));
        QCOMPARE(st, amirror::kde::WifiAdbConnectStatus::Failed);

        const QString discAdb = writeFakeAdbScript(dir, QStringLiteral("adb_disc"), QStringLiteral("printf 'disconnected from 192.0.2.50:5555\\n'"));
        QVERIFY(backend.wifiConnectViaCore(discAdb, QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &st, &endpoint, &msg));
        QCOMPARE(st, amirror::kde::WifiAdbConnectStatus::Failed);

        const QString exit1Adb = writeFakeAdbScript(dir, QStringLiteral("adb_exit1"), QStringLiteral("printf 'connected to 192.0.2.50:5555\\n'; exit 1"));
        QVERIFY(backend.wifiConnectViaCore(exit1Adb, QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &st, &endpoint, &msg));
        QCOMPARE(st, amirror::kde::WifiAdbConnectStatus::Failed);

        // Pair passes code strictly via stdin (never argv).
        const QString pairOkAdb = writeFakeAdbScript(
            dir,
            QStringLiteral("adb_pair_ok"),
            QStringLiteral("for a in \"$@\"; do [ \"$a\" = \"123456\" ] && exit 99; done\nIFS= read -r code\n[ \"$code\" = \"123456\" ] || exit 98\nprintf 'Successfully paired to 192.0.2.50:37099\\n'")
        );
        QVERIFY2(backend.wifiPairViaCore(pairOkAdb, QStringLiteral("192.0.2.50:37099"), QStringLiteral("123 456"), &msg), qPrintable(msg));

        const QString pairBadAdb = writeFakeAdbScript(
            dir,
            QStringLiteral("adb_pair_bad"),
            QStringLiteral("IFS= read -r _\nprintf 'Failed: Wrong password or connection was dropped.\\n'")
        );
        QVERIFY(!backend.wifiPairViaCore(pairBadAdb, QStringLiteral("192.0.2.50:37099"), QStringLiteral("123456"), &msg));

        const QString pairExit1Adb = writeFakeAdbScript(
            dir,
            QStringLiteral("adb_pair_exit1"),
            QStringLiteral("IFS= read -r _\nprintf 'Successfully paired to 192.0.2.50:37099\\n'; exit 1")
        );
        QVERIFY(!backend.wifiPairViaCore(pairExit1Adb, QStringLiteral("192.0.2.50:37099"), QStringLiteral("123456"), &msg));

        // Round-trip last_wifi_adb_endpoint via production connectWirelessAdb() -> saveGlobalPrefs() -> reopen.
        const QString profileFile = dir.filePath(QStringLiteral("profiles.json"));
        const QString binDir = dir.filePath(QStringLiteral("fakebin"));
        QVERIFY(QDir().mkpath(binDir));
        const QString pathAdb = QDir(binDir).filePath(QStringLiteral("adb"));
        {
            QFile f(pathAdb);
            QVERIFY(f.open(QIODevice::WriteOnly | QIODevice::Truncate));
            f.write("#!/bin/sh\n");
            f.write("while [ $# -gt 0 ]; do case \"$1\" in -H|-P) shift 2 ;; *) break ;; esac; done\n");
            f.write("if [ \"$1\" = \"connect\" ]; then printf 'connected to 192.0.2.50:5555\\n'; exit 0; fi\n");
            f.write("printf 'List of devices attached\\n'\n");
            f.close();
            f.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner |
                             QFileDevice::ReadGroup | QFileDevice::ExeGroup |
                             QFileDevice::ReadOther | QFileDevice::ExeOther);
        }
        {
            struct PathGuard {
                QByteArray orig;
                ~PathGuard() { qputenv("PATH", orig); }
            } pathGuard{qgetenv("PATH")};
            qputenv("PATH", binDir.toUtf8() + ":" + pathGuard.orig);
            amirror::kde::AmirrorBackend b(/*demoMode=*/true, profileFile);
            QSignalSpy spy(&b, &amirror::kde::AmirrorBackend::wifiAdbConnected);
            b.connectWirelessAdb(QStringLiteral("192.0.2.50"));
            QVERIFY(spy.wait(5000));
            QCOMPARE(b.lastWifiAdbEndpoint(), QStringLiteral("192.0.2.50:5555"));
        }
        {
            amirror::kde::AmirrorBackend reopened(/*demoMode=*/true, profileFile);
            QCOMPARE(reopened.lastWifiAdbEndpoint(), QStringLiteral("192.0.2.50:5555"));
        }
    }

    void unresolvedWifiResetsAllProfileFieldsToDefaults() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const QString profileFile = dir.filePath(QStringLiteral("profiles.json"));

        amirror::kde::AmirrorBackend b(/*demoMode=*/true, profileFile);
        b.demoMode_ = false;
        b.setVideoQuality(QStringLiteral("High quality"));
        b.setTargetFps(120);
        b.setAudioEnabled(false);
        b.setAutoReconnect(false);
        b.setKeepPhoneScreenAwake(true);
        b.setDirectHidMode(true);
        b.setClipboardSyncMode(QStringLiteral("textOnly"));
        QVERIFY(b.saveProfileForSerial(QStringLiteral("4B190DLHN00214")));

        const QJsonArray devs{
            QJsonObject{
                {QStringLiteral("serial"), QStringLiteral("4B190DLHN00214")},
                {QStringLiteral("state"), QStringLiteral("device")},
                {QStringLiteral("online"), true},
                {QStringLiteral("is_wifi"), false},
                {QStringLiteral("transport_label"), QStringLiteral("USB")},
                {QStringLiteral("resolution"), QStringLiteral("Auto")},
                {QStringLiteral("display_name"), QStringLiteral("Pixel USB")},
                {QStringLiteral("hardware_serial"), QStringLiteral("4B190DLHN00214")},
            },
            QJsonObject{
                {QStringLiteral("serial"), QStringLiteral("192.0.2.99:5555")},
                {QStringLiteral("state"), QStringLiteral("device")},
                {QStringLiteral("online"), true},
                {QStringLiteral("is_wifi"), true},
                {QStringLiteral("transport_label"), QStringLiteral("Wi-Fi")},
                {QStringLiteral("resolution"), QStringLiteral("Auto")},
                {QStringLiteral("display_name"), QStringLiteral("Pixel Wi-Fi")},
                {QStringLiteral("hardware_serial"), QJsonValue::Null},
            },
        };
        b.applyDevicesSlice(QJsonObject{{QStringLiteral("devices"), devs}}, true);
        QCOMPARE(b.videoQuality(), QStringLiteral("High quality"));
        QCOMPARE(b.targetFps(), 120);
        QCOMPARE(b.audioEnabled(), false);
        QCOMPARE(b.autoReconnect(), false);
        QCOMPARE(b.keepPhoneScreenAwake(), true);
        QCOMPARE(b.directHidMode(), true);
        QCOMPARE(b.clipboardSyncMode(), QStringLiteral("textOnly"));

        b.setSelectedIndex(1);
        QCOMPARE(b.videoQuality(), b.defaultVideoQuality_);
        QCOMPARE(b.targetFps(), b.defaultTargetFps_);
        QCOMPARE(b.audioEnabled(), b.defaultAudioEnabled_);
        QCOMPARE(b.autoReconnect(), b.defaultAutoReconnect_);
        QCOMPARE(b.keepPhoneScreenAwake(), b.defaultKeepPhoneScreenAwake_);
        QCOMPARE(b.directHidMode(), false);
        QCOMPARE(b.clipboardSyncMode(), QStringLiteral("off"));

        b.setSelectedIndex(0);
        QCOMPARE(b.videoQuality(), QStringLiteral("High quality"));
        QCOMPARE(b.targetFps(), 120);
        QCOMPARE(b.audioEnabled(), false);
        QCOMPARE(b.keepPhoneScreenAwake(), true);
        QCOMPARE(b.clipboardSyncMode(), QStringLiteral("textOnly"));
    }

    void spinaI18nLookupMatchesGeneratedCatalog() {
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("action_wifi_adb", false)), QStringLiteral("Wi-Fi ADB"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("action_refresh", false)), QStringLiteral("Refresh"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("action_start_mirror", false)), QStringLiteral("Start Mirroring"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("action_refresh", true)), QStringLiteral("刷新"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("action_pair_helper", true)), QStringLiteral("配对助手"));
        QCOMPARE(
            QString::fromUtf8(amirror::i18n::lookup("wayland_clipboard_notice", false)),
            QStringLiteral("Wayland only allows clipboard sync while aMirror is focused.")
        );
        QCOMPARE(
            QString::fromUtf8(amirror::i18n::lookup("status_unauthorized_hint", false)),
            QStringLiteral("Device detected (unauthorized) — tap Allow USB debugging on your phone, then click Refresh.")
        );
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("nav_devices", true)), QStringLiteral("设备"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("nav_settings", true)), QStringLiteral("设置"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("settings_quality_low_bw", true)), QStringLiteral("低带宽"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("mirror_screenshot", true)), QStringLiteral("截屏"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("wifi_pair_device", true)), QStringLiteral("配对设备"));
        QCOMPARE(QString::fromUtf8(amirror::i18n::lookup("settings_reset_title", true)), QStringLiteral("确定重置所有设置？"));
        QVERIFY(QString::fromUtf8(amirror::i18n::lookup("help_body_summary", true)).contains(QLatin1Char('\n')));
        QVERIFY(QString::fromUtf8(amirror::i18n::lookup("help_body_summary", true)).contains(QStringLiteral("受限制的设置")));
    }

    void track1cFlexPinchAndCameraGuards() {
        amirror::kde::AmirrorBackend b(true);
        int fw = 0, fh = 0;
        QVERIFY(b.normalizeFlexDisplayViaCore(411.3, 914.7, 2.0, &fw, &fh));
        QCOMPARE(fw, 822);
        QCOMPARE(fh, 1828);

        amirror::kde::PinchTracker tracker;
        auto solver = [&b](double a, double cy, double s, double r, uint32_t w, uint32_t h, double* x1, double* y1, double* x2, double* y2) {
            return b.computePinchPointsViaCore(a, cy, s, r, w, h, x1, y1, x2, y2);
        };
        auto down = tracker.begin(0.5, 0.5, 1080, 1920, solver);
        QCOMPARE(down.size(), size_t(2));
        QCOMPARE(down[0].pointerId, amirror::kde::kPinchPtrFirst);
        QCOMPARE(down[1].pointerId, amirror::kde::kPinchPtrSecond);
        auto moved = tracker.scale(1.5, solver);
        QVERIFY((moved[1].nx - moved[0].nx) > (down[1].nx - down[0].nx));
        // Accumulate two +45deg deltas to reach +90deg and verify signed direction.
        auto rot45 = tracker.scale(1.0, solver, 0.7853981633974483);
        QVERIFY(rot45[1].ny > rot45[0].ny && rot45[1].nx > rot45[0].nx);
        auto rotated = tracker.scale(1.0, solver, 0.7853981633974483);
        QVERIFY(rotated[1].ny > rotated[0].ny);
        QVERIFY(std::abs(rotated[1].nx - rotated[0].nx) < 0.02);
        auto up = tracker.end(solver);
        QCOMPARE(up[0].pointerId, amirror::kde::kPinchPtrSecond);
        QCOMPARE(up[1].pointerId, amirror::kde::kPinchPtrFirst);

        b.cameraMode_ = true;
        b.cameraFacing_ = QStringLiteral("back");
        QVERIFY(b.canToggleTorch());
        b.flipCamera();
        QCOMPARE(b.cameraFacing(), QStringLiteral("front"));
        QVERIFY(!b.canToggleTorch());
    }

    void diagnosticsRedactionAndVersion() {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        QFile versionFile(QStringLiteral(AMIRROR_VERSION_FILE));
        QVERIFY(versionFile.open(QIODevice::ReadOnly | QIODevice::Text));
        const QString expectedVersion = QString::fromUtf8(versionFile.readAll()).trimmed();
        QVERIFY(!expectedVersion.isEmpty());
        amirror::kde::AmirrorBackend b(/*demoMode=*/true, dir.filePath(QStringLiteral("profiles.json")));
        QCOMPARE(b.appVersion(), expectedVersion);
        const QString raw = QStringLiteral("amirror://pair?v=1&host=203.0.113.42&pin=abcdef0123456789abcdef0123456789 token=secret123 /home/alice/x R3CR0001XYZ 198.51.100.5:5555");
        const QString scrubbed = amirror::kde::AmirrorBackend::redactDiagnostics(raw, {QStringLiteral("R3CR0001XYZ")});
        QVERIFY(!scrubbed.contains(QStringLiteral("203.0.113.42")));
        QVERIFY(!scrubbed.contains(QStringLiteral("198.51.100.5")));
        QVERIFY(!scrubbed.contains(QStringLiteral("secret123")));
        QVERIFY(!scrubbed.contains(QStringLiteral("/home/alice")));
        QVERIFY(!scrubbed.contains(QStringLiteral("R3CR0001XYZ")));
        QVERIFY(scrubbed.contains(QStringLiteral("amirror://pair?<redacted>")));
        QVERIFY(scrubbed.contains(QStringLiteral("<serial>")));
        const QString outPath = dir.filePath(QStringLiteral("diag.txt"));
        QVERIFY(b.exportDiagnosticsToFile(outPath));
        QFile f(outPath);
        QVERIFY(f.open(QIODevice::ReadOnly | QIODevice::Text));
        const QString report = QString::fromUtf8(f.readAll());
        QVERIFY(report.contains(QStringLiteral("App Version: %1").arg(expectedVersion)));
        QVERIFY(report.contains(QStringLiteral("Devices:")));
    }
};

QTEST_MAIN(TestAmirrorKde)
#include "tst_amirror_kde.moc"

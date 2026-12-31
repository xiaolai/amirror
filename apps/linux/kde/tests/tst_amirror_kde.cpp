#include "backend.hpp"
#include "device_model.hpp"
#include "ffmpeg_decode.h"
#include "input_map.hpp"
#include "spina_tokens.generated.hpp"

#include <QDir>
#include <QFile>
#include <QImage>
#include <QSet>
#include <QTemporaryDir>
#include <QtTest/QtTest>
#include <rhi/qshader.h>

class TestAmirrorKde final : public QObject {
    Q_OBJECT

private slots:
    void parsesAdbDevicesAndBatteryOutput() {
        const QString sample = QStringLiteral(
            "List of devices attached\n"
            "4B190DLHN00214\tdevice usb:1-1 model:Pixel_10a transport_id:4\n"
            "203.0.113.10:5555\tdevice model:Galaxy_S25_Ultra transport_id:7\n"
            "emulator-5554\tdevice model:sdk_gphone64 transport_id:8\n"
            "NOPE12345\tno permissions (missing udev rules?) usb:1-2 transport_id:10\n"
            "ZY22K98MNP\toffline transport_id:9\n"
        );
        const auto rows = amirror::kde::DeviceModel::parseAdbDevices(sample);
        QCOMPARE(rows.size(), 5);
        QCOMPARE(rows[0].displayName, QStringLiteral("Pixel 10a"));
        QCOMPARE(rows[0].transportLabel, QStringLiteral("USB"));
        QCOMPARE(rows[0].resolution, QStringLiteral("Unknown"));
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

        const auto bat = amirror::kde::parseDumpsysBattery(
            QStringLiteral("  USB powered: true\n  status: 2\n  level: 84\n")
        );
        QVERIFY(bat.valid);
        QCOMPARE(bat.level, 84);
        QVERIFY(bat.charging);
        QCOMPARE(bat.label(), QStringLiteral("84% • Charging"));

        const auto batBad = amirror::kde::parseDumpsysBattery(QStringLiteral("  level: 199\n"));
        QVERIFY(!batBad.valid);

        // Charge-limited plugged-in phone (status=4 NOT_CHARGING, USB powered=true) must NOT report Charging.
        const auto batNotCharging = amirror::kde::parseDumpsysBattery(
            QStringLiteral("  USB powered: true\n  status: 4\n  level: 80\n")
        );
        QVERIFY(batNotCharging.valid);
        QCOMPARE(batNotCharging.level, 80);
        QVERIFY(!batNotCharging.charging);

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
        QCOMPARE(amirror::tokens::kI18nKeyCount, 36);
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
        QVERIFY(amirror::kde::isValidHardwareSerial(QStringLiteral("4B190DLHN00214")));
        QVERIFY(!amirror::kde::isValidHardwareSerial(QStringLiteral("203.0.113.10:5555")));
        QVERIFY(!amirror::kde::isValidHardwareSerial(QStringLiteral("emulator-5554")));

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

            // Loading a different serial lacking a linux-prefs.json entry must reset directHidMode_.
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
        QVERIFY(!backend.evaluateClipboardPolicy(true, false, false, false, false));
        QVERIFY(backend.evaluateClipboardPolicy(true, true, false, false, false));
        QVERIFY(backend.evaluateClipboardPolicy(true, false, true, false, false));
        QVERIFY(!backend.evaluateClipboardPolicy(false, true, false, true, false));
        QVERIFY(!backend.evaluateClipboardPolicy(false, true, false, false, true));

        QVERIFY(amirror::kde::AmirrorBackend::isMimeListSensitive(
            QStringList{QStringLiteral("text/plain"), QStringLiteral("x-kde-passwordManagerHint")}
        ));
        QVERIFY(amirror::kde::AmirrorBackend::isMimeListSensitive(
            QStringList{QStringLiteral("application/x-nspasteboard-concealed")}
        ));
        QVERIFY(!amirror::kde::AmirrorBackend::isMimeListSensitive(
            QStringList{QStringLiteral("text/plain")}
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
        QVERIFY2(amirror::kde::AmirrorBackend::validatePngPayload(png, &err), qPrintable(err));

        amirror::kde::AmirrorBackend backend(/*demoMode=*/true);
        QVERIFY2(backend.validateClipboardImageViaKernel(png, &err), qPrintable(err));
        QVERIFY(!backend.validateClipboardImageViaKernel(QByteArrayLiteral("not-a-png"), &err));
        QVERIFY(!backend.validateClipboardImageViaKernel(png.left(20), &err));

        // Corrupt/oversized payloads rejected client-side.
        QVERIFY(!amirror::kde::AmirrorBackend::validatePngPayload(QByteArray(), &err));
        QVERIFY(!amirror::kde::AmirrorBackend::validatePngPayload(QByteArray(40, 'x'), &err));
        QVERIFY(!amirror::kde::AmirrorBackend::validatePngPayload(QByteArray(8 * 1024 * 1024 + 1, '\0'), &err));

        // Safe ADB serial validation blocks shell/flag injection.
        QVERIFY(amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("4B190DLHN00214")));
        QVERIFY(amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("203.0.113.10:5555")));
        QVERIFY(amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("adb-4B190DLHN00214-x._adb-tls-connect._tcp")));
        QVERIFY(!amirror::kde::AmirrorBackend::isSafeAdbSerial(QString()));
        QVERIFY(!amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("-s")));
        QVERIFY(!amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("abc; rm -rf /")));
        QVERIFY(!amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("$(id)")));
        QVERIFY(!amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("`id`")));
        QVERIFY(!amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("abc\ndef")));
        QVERIFY(!amirror::kde::AmirrorBackend::isSafeAdbSerial(QStringLiteral("../evil")));

        QVERIFY(amirror::kde::AmirrorBackend::isValidSha256Hex(QString(64, QLatin1Char('a'))));
        QVERIFY(!amirror::kde::AmirrorBackend::isValidSha256Hex(QString(64, QLatin1Char('A'))));
        QVERIFY(!amirror::kde::AmirrorBackend::isValidSha256Hex(QStringLiteral("short")));
    }

    void wifiAdbValidationAndOutputClassification() {
        QString endpoint;
        QString err;

        QVERIFY2(amirror::kde::normalizeWifiAdbEndpoint(QStringLiteral("192.0.2.50"), amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("192.0.2.50:5555"));
        QVERIFY2(amirror::kde::normalizeWifiAdbEndpoint(QStringLiteral("  192.0.2.50:5556  "), amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("192.0.2.50:5556"));
        QVERIFY2(amirror::kde::normalizeWifiAdbEndpoint(QStringLiteral("pixel-10a.local"), amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("pixel-10a.local:5555"));
        QVERIFY2(amirror::kde::normalizeWifiAdbEndpoint(QStringLiteral("[fe80::1]:37099"), 0, &endpoint, &err), qPrintable(err));
        QCOMPARE(endpoint, QStringLiteral("[fe80::1]:37099"));
        QVERIFY2(amirror::kde::normalizeWifiAdbEndpoint(QStringLiteral("[::1]"), amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(err));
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
            QVERIFY2(!amirror::kde::normalizeWifiAdbEndpoint(bad, amirror::kde::kDefaultWifiAdbPort, &endpoint, &err), qPrintable(bad));
        }
        QVERIFY(!amirror::kde::normalizeWifiAdbEndpoint(QStringLiteral("192.0.2.50"), 0, &endpoint, &err));
        QVERIFY(!amirror::kde::normalizeWifiAdbEndpoint(QStringLiteral("[::1]"), 0, &endpoint, &err));
        QVERIFY(!amirror::kde::normalizeWifiAdbEndpoint(QStringLiteral("192.0.2.50"), -1, &endpoint, &err));

        QString code;
        QVERIFY2(amirror::kde::validatePairingCode(QStringLiteral("123456"), &code, &err), qPrintable(err));
        QCOMPARE(code, QStringLiteral("123456"));
        QVERIFY2(amirror::kde::validatePairingCode(QStringLiteral("123 456"), &code, &err), qPrintable(err));
        QCOMPARE(code, QStringLiteral("123456"));
        QVERIFY2(amirror::kde::validatePairingCode(QStringLiteral(" 12-34 56 "), &code, &err), qPrintable(err));
        QCOMPARE(code, QStringLiteral("123456"));
        for (const auto& badCode : {QString(), QStringLiteral("12345"), QStringLiteral("1234567"), QStringLiteral("12a456"), QStringLiteral("123;56"), QStringLiteral("123_456")}) {
            QVERIFY2(!amirror::kde::validatePairingCode(badCode, &code, &err), qPrintable(badCode));
        }

        QCOMPARE(
            amirror::kde::classifyAdbConnectOutput(QStringLiteral("connected to 192.0.2.50:5555\n"), QString(), 0),
            amirror::kde::WifiAdbConnectStatus::Connected
        );
        QCOMPARE(
            amirror::kde::classifyAdbConnectOutput(QStringLiteral("already connected to 192.0.2.50:5555\n"), QString(), 0),
            amirror::kde::WifiAdbConnectStatus::Connected
        );
        QCOMPARE(
            amirror::kde::classifyAdbConnectOutput(QStringLiteral("failed to authenticate to 192.0.2.50:5555\n"), QString(), 0),
            amirror::kde::WifiAdbConnectStatus::Unauthorized
        );
        QCOMPARE(
            amirror::kde::classifyAdbConnectOutput(QString(), QStringLiteral("device unauthorized."), 1),
            amirror::kde::WifiAdbConnectStatus::Unauthorized
        );
        QCOMPARE(
            amirror::kde::classifyAdbConnectOutput(QStringLiteral("cannot connect to 192.0.2.50:5555: Connection refused"), QString(), 0),
            amirror::kde::WifiAdbConnectStatus::Failed
        );
        QCOMPARE(
            amirror::kde::classifyAdbConnectOutput(QStringLiteral("disconnected from 192.0.2.50:5555"), QString(), 0),
            amirror::kde::WifiAdbConnectStatus::Failed
        );
        QCOMPARE(
            amirror::kde::classifyAdbConnectOutput(QStringLiteral("connected to 192.0.2.50:5555"), QString(), 1),
            amirror::kde::WifiAdbConnectStatus::Failed
        );

        QVERIFY(amirror::kde::isAdbPairOutputSuccess(QStringLiteral("Successfully paired to 192.0.2.50:37099"), QString(), 0));
        QVERIFY(!amirror::kde::isAdbPairOutputSuccess(QStringLiteral("Failed: Wrong password or connection was dropped."), QString(), 0));
        QVERIFY(!amirror::kde::isAdbPairOutputSuccess(QStringLiteral("Successfully paired to 192.0.2.50:37099"), QString(), 1));

        bool ok = false;
        int status = -1;
        QString stdoutText;
        QString stderrText;
        QVERIFY(amirror::kde::AmirrorBackend::parseAdbExecRawResponse(
            QByteArrayLiteral(R"({"ok":true,"status":0,"stdout_b64":"Y29ubmVjdGVkIHRvIDEyNy4wLjAuMTo1NTU1Cg==","stderr_b64":""})"),
            &ok,
            &status,
            &stdoutText,
            &stderrText,
            &err
        ));
        QVERIFY(ok);
        QCOMPARE(status, 0);
        QCOMPARE(stdoutText, QStringLiteral("connected to 127.0.0.1:5555"));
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
    }
};

QTEST_MAIN(TestAmirrorKde)
#include "tst_amirror_kde.moc"

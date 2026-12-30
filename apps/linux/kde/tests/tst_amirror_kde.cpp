#include "backend.hpp"
#include "device_model.hpp"
#include "spina_tokens.generated.hpp"

#include <QtTest/QtTest>

class TestAmirrorKde final : public QObject {
    Q_OBJECT

private slots:
    void parsesAdbDevicesOutput() {
        const QString sample = QStringLiteral(
            "List of devices attached\n"
            "4B190DLHN00214\tdevice usb:1-1 model:Pixel_10a transport_id:4\n"
            "203.0.113.10:5555\tdevice model:Galaxy_S25_Ultra transport_id:7\n"
            "ZY22K98MNP\toffline transport_id:9\n"
        );
        const auto rows = amirror::kde::DeviceModel::parseAdbDevices(sample);
        QCOMPARE(rows.size(), 3);
        QCOMPARE(rows[0].displayName, QStringLiteral("Pixel 10a"));
        QCOMPARE(rows[0].transportLabel, QStringLiteral("USB"));
        QVERIFY(rows[0].online);
        QCOMPARE(rows[1].transportLabel, QStringLiteral("Wi-Fi"));
        QVERIFY(rows[1].online);
        QVERIFY(!rows[2].online);
        QCOMPARE(rows[2].transportLabel, QStringLiteral("Offline"));
    }

    void consumesSpinaTokensAndDefaults() {
        QCOMPARE(amirror::tokens::kI18nKeyCount, 26);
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
        QVERIFY(backend.pipeWireAvailable());
    }

    void waylandClipboardAndKernelPrivacyFailClosed() {
        amirror::kde::AmirrorBackend backend(/*demoMode=*/true);
        QVERIFY(!backend.evaluateClipboardPolicy(true, false, false, false, false));
        QVERIFY(backend.evaluateClipboardPolicy(true, true, false, false, false));
        QVERIFY(backend.evaluateClipboardPolicy(true, false, true, false, false));
        QVERIFY(!backend.evaluateClipboardPolicy(false, true, false, true, false));
        QVERIFY(!backend.evaluateClipboardPolicy(false, true, false, false, true));

        QVERIFY(!backend.checkKernelClipboardPrivacy(QStringLiteral("textAndImages"), true, false));
        QVERIFY(backend.checkKernelClipboardPrivacy(QStringLiteral("textAndImages"), false, false));
        QCOMPARE(backend.readAudioSilenceFrames(16), 0u);

        backend.setAllTogglesOn();
        QVERIFY(backend.notificationsEnabled());
        QVERIFY(backend.notificationRepliesEnabled());
        QVERIFY(backend.directHidMode());
        QVERIFY(backend.keepPhoneScreenAwake());
    }
};

QTEST_MAIN(TestAmirrorKde)
#include "tst_amirror_kde.moc"

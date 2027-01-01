#pragma once

#include "device_model.hpp"
#include "input_map.hpp"
#include "pipewire_audio.hpp"

#include <QImage>
#include <QJsonObject>
#include <QObject>
#include <QString>
#include <QStringList>
#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <thread>
#include <vector>

class QThread;
class TestAmirrorKde;
struct SpinaKernelHandle;
struct amirror_video_packet_t;

namespace amirror::kde {

struct KernelOwner {
    // Shared lock allows concurrent adb_exec (e.g. 60s push) without blocking profile/privacy calls;
    // exclusive lock is taken only when closing the handle in the destructor.
    std::shared_mutex opLock;
    SpinaKernelHandle* handle = nullptr;
    ~KernelOwner();
};

struct EncodedVideoPacket {
    uint64_t generation = 0;
    int codec = 0;  // 0 = H264, 1 = HEVC
    int64_t ptsUs = 0;
    bool isConfig = false;
    std::vector<uint8_t> bytes;
};

struct CallbackTag {
    class AmirrorBackend* self = nullptr;
    uint64_t generation = 0;
};

class AmirrorBackend final : public QObject {
    Q_OBJECT
    Q_PROPERTY(DeviceModel* deviceModel READ deviceModel CONSTANT)
    Q_PROPERTY(int selectedIndex READ selectedIndex WRITE setSelectedIndex NOTIFY selectedIndexChanged)
    Q_PROPERTY(QString selectedName READ selectedName NOTIFY selectedDeviceChanged)
    Q_PROPERTY(QString selectedSerial READ selectedSerial NOTIFY selectedDeviceChanged)
    Q_PROPERTY(QString selectedTransport READ selectedTransport NOTIFY selectedDeviceChanged)
    Q_PROPERTY(QString selectedResolution READ selectedResolution NOTIFY selectedDeviceChanged)
    Q_PROPERTY(bool selectedOnline READ selectedOnline NOTIFY selectedDeviceChanged)
    Q_PROPERTY(QString selectedBatteryLabel READ selectedBatteryLabel NOTIFY selectedDeviceChanged)
    Q_PROPERTY(QString statusText READ statusText NOTIFY statusTextChanged)
    Q_PROPERTY(QString decoderStatus READ decoderStatus NOTIFY decoderStatusChanged)
    Q_PROPERTY(bool mirrorActive READ mirrorActive NOTIFY mirrorActiveChanged)
    Q_PROPERTY(bool cameraMode READ cameraMode NOTIFY cameraStateChanged)
    Q_PROPERTY(QString cameraFacing READ cameraFacing NOTIFY cameraStateChanged)
    Q_PROPERTY(bool cameraTorch READ cameraTorch NOTIFY cameraStateChanged)
    Q_PROPERTY(bool canToggleTorch READ canToggleTorch NOTIFY cameraStateChanged)
    Q_PROPERTY(bool flexDisplay READ flexDisplay NOTIFY cameraStateChanged)
    Q_PROPERTY(bool isRecording READ isRecording NOTIFY recordingChanged)
    Q_PROPERTY(bool pipeWireAvailable READ pipeWireAvailable CONSTANT)
    Q_PROPERTY(bool pipeWireRunning READ pipeWireRunning NOTIFY pipeWireRunningChanged)
    Q_PROPERTY(bool darkScheme READ darkScheme WRITE setDarkScheme NOTIFY darkSchemeChanged)
    Q_PROPERTY(uint32_t kernelAbiVersion READ kernelAbiVersion CONSTANT)
    Q_PROPERTY(uint32_t mediaAbiVersion READ mediaAbiVersion CONSTANT)

    Q_PROPERTY(QString videoQuality READ videoQuality WRITE setVideoQuality NOTIFY prefsChanged)
    Q_PROPERTY(int targetFps READ targetFps WRITE setTargetFps NOTIFY prefsChanged)
    Q_PROPERTY(bool audioEnabled READ audioEnabled WRITE setAudioEnabled NOTIFY prefsChanged)
    Q_PROPERTY(bool autoReconnect READ autoReconnect WRITE setAutoReconnect NOTIFY prefsChanged)
    Q_PROPERTY(bool keepPhoneScreenAwake READ keepPhoneScreenAwake WRITE setKeepPhoneScreenAwake NOTIFY prefsChanged)
    Q_PROPERTY(bool directHidMode READ directHidMode WRITE setDirectHidMode NOTIFY prefsChanged)
    Q_PROPERTY(QString clipboardSyncMode READ clipboardSyncMode WRITE setClipboardSyncMode NOTIFY prefsChanged)
    Q_PROPERTY(QString clipboardModeLabel READ clipboardModeLabel NOTIFY prefsChanged)
    Q_PROPERTY(bool notificationsEnabled READ notificationsEnabled WRITE setNotificationsEnabled NOTIFY prefsChanged)
    Q_PROPERTY(bool notificationRepliesEnabled READ notificationRepliesEnabled WRITE setNotificationRepliesEnabled NOTIFY prefsChanged)
    Q_PROPERTY(bool keepRunningInTray READ keepRunningInTray WRITE setKeepRunningInTray NOTIFY prefsChanged)
    Q_PROPERTY(bool trayAvailable READ trayAvailable CONSTANT)

    Q_PROPERTY(QString waylandClipboardNotice READ waylandClipboardNotice CONSTANT)
    Q_PROPERTY(QString waylandShortcutsNotice READ waylandShortcutsNotice CONSTANT)
    Q_PROPERTY(QString clipboardPrivacyNote READ clipboardPrivacyNote CONSTANT)
    Q_PROPERTY(QString updatesManagedNotice READ updatesManagedNotice CONSTANT)
    Q_PROPERTY(QString appVersion READ appVersion CONSTANT)
    Q_PROPERTY(int i18nKeyCount READ i18nKeyCount CONSTANT)
    Q_PROPERTY(QString lastWifiAdbEndpoint READ lastWifiAdbEndpoint NOTIFY wifiAdbStateChanged)
    Q_PROPERTY(QString wifiAdbStatus READ wifiAdbStatus NOTIFY wifiAdbStateChanged)
    Q_PROPERTY(bool wifiAdbBusy READ wifiAdbBusy NOTIFY wifiAdbStateChanged)
    Q_PROPERTY(bool wifiAdbSuccess READ wifiAdbSuccess NOTIFY wifiAdbStateChanged)
    Q_PROPERTY(bool wifiAdbWarning READ wifiAdbWarning NOTIFY wifiAdbStateChanged)

public:
    explicit AmirrorBackend(
        bool demoMode = false,
        const QString& profilePathOverride = QString(),
        QObject* parent = nullptr
    );
    ~AmirrorBackend() override;

    DeviceModel* deviceModel() { return &deviceModel_; }
    int selectedIndex() const { return selectedIndex_; }
    void setSelectedIndex(int idx);
    void setInitialSelectIndex(int idx);

    QString selectedName() const;
    QString selectedSerial() const;
    QString selectedTransport() const;
    QString selectedResolution() const;
    bool selectedOnline() const;
    QString selectedBatteryLabel() const;
    QString statusText() const { return statusText_; }
    QString decoderStatus() const { return decoderStatus_; }
    bool mirrorActive() const { return mirrorActive_; }
    bool cameraMode() const { return cameraMode_; } bool cameraTorch() const { return cameraTorch_; } bool flexDisplay() const { return flexDisplay_; }
    bool isRecording() const { return isRecording_; }
    QString cameraFacing() const { return cameraFacing_; } bool canToggleTorch() const { return cameraMode_ && cameraFacing_ == QStringLiteral("back"); }
    bool pipeWireAvailable() const;
    bool pipeWireRunning() const;
    bool darkScheme() const { return darkScheme_; }
    void setDarkScheme(bool dark);
    uint32_t kernelAbiVersion() const { return kernelAbi_; }
    uint32_t mediaAbiVersion() const { return mediaAbi_; }

    QString videoQuality() const { return videoQuality_; }
    void setVideoQuality(const QString& q);
    int targetFps() const { return targetFps_; }
    void setTargetFps(int fps);
    bool audioEnabled() const { return audioEnabled_; }
    void setAudioEnabled(bool on);
    bool autoReconnect() const { return autoReconnect_; }
    void setAutoReconnect(bool on);
    bool keepPhoneScreenAwake() const { return keepPhoneScreenAwake_; }
    void setKeepPhoneScreenAwake(bool on);
    bool directHidMode() const { return directHidMode_; }
    void setDirectHidMode(bool on);
    QString clipboardSyncMode() const { return clipboardSyncMode_; }
    void setClipboardSyncMode(const QString& mode);
    QString clipboardModeLabel() const;
    bool notificationsEnabled() const { return notificationsEnabled_; }
    void setNotificationsEnabled(bool on);
    bool notificationRepliesEnabled() const { return notificationRepliesEnabled_; }
    void setNotificationRepliesEnabled(bool on);
    bool keepRunningInTray() const { return keepRunningInTray_; }
    void setKeepRunningInTray(bool on);
    bool trayAvailable() const;
    Q_INVOKABLE bool shouldHideToTrayOnClose(bool quitRequested) const;
    static bool shouldHideToTrayOnClose(bool keepRunningInTray, bool trayAvailable, bool quitRequested);

    QString waylandClipboardNotice() const;
    QString waylandShortcutsNotice() const;
    QString clipboardPrivacyNote() const;
    QString updatesManagedNotice() const;
    QString appVersion() const;
    Q_INVOKABLE QString buildDiagnosticsReport() const;
    Q_INVOKABLE bool exportDiagnosticsToFile(const QString& pathOrUrl);
    Q_INVOKABLE void resetAllSettings();
    static QString redactDiagnostics(const QString& input, const QStringList& knownSerials = {});
    Q_INVOKABLE QString trKey(const QString& key) const;
    int i18nKeyCount() const;
    QString lastWifiAdbEndpoint() const { return lastWifiAdbEndpoint_; }
    QString wifiAdbStatus() const { return wifiAdbStatus_; }
    bool wifiAdbBusy() const { return wifiAdbBusy_; }
    bool wifiAdbSuccess() const { return wifiAdbSuccess_; }
    bool wifiAdbWarning() const { return wifiAdbWarning_; }

    void setWindowFocused(bool focused);
    Q_INVOKABLE void onHostClipboardChanged();
    Q_INVOKABLE void refreshDevices();
    Q_INVOKABLE void connectWirelessAdb(const QString& hostInput);
    Q_INVOKABLE void pairWirelessAdb(const QString& pairEndpointInput, const QString& pairingCodeInput);
    Q_INVOKABLE void clearWifiAdbStatus();
    Q_INVOKABLE void setAllTogglesOn();
    Q_INVOKABLE QString startMirrorRequested();
    Q_INVOKABLE QString startMirrorForSerial(const QString& serialOverride);
    Q_INVOKABLE void stopMirroring();
    Q_INVOKABLE void toggleCameraMode(); Q_INVOKABLE void flipCamera(); Q_INVOKABLE void toggleCameraTorch(); Q_INVOKABLE void toggleFlexDisplay();
    Q_INVOKABLE void toggleRecording();
    Q_INVOKABLE void saveScreenshot();
    Q_INVOKABLE void copyScreenshot();
    Q_INVOKABLE void notifyStageResized(double width, double height, double dpr);
    Q_INVOKABLE void sendPinchGesture(int phase, double cx, double cy, double factor, int frameW, int frameH, double stageW = 0.0, double stageH = 0.0, double deltaRotRad = 0.0);
    bool normalizeFlexDisplayViaCore(double widthPt, double heightPt, double scale, int* outW, int* outH) const;
    bool computePinchPointsViaCore(double cx, double cy, double halfSpan, double angleRad, uint32_t vw, uint32_t vh, double* x1, double* y1, double* x2, double* y2) const;
    Q_INVOKABLE void sendText(const QString& text);
    Q_INVOKABLE void sendClipboardImage();
    Q_INVOKABLE void transferFile(const QString& localPathOrUrl);
    Q_INVOKABLE void sendPointerInput(int action, int frameW, int frameH, double nx, double ny);
    Q_INVOKABLE void sendScrollInput(int frameW, int frameH, int px, int py, double dx, double dy);
    Q_INVOKABLE void sendDisplayAction(int action);
    Q_INVOKABLE void sendKeyInput(int action, int androidKeycode, int metaState);
    Q_INVOKABLE bool loadDemoH264(const QString& path);
    Q_INVOKABLE QImage latestDecodedFrame() const;

    Q_INVOKABLE bool saveProfileForSerial(const QString& hardwareSerial);
    Q_INVOKABLE bool loadProfileForSerial(const QString& hardwareSerial);

    Q_INVOKABLE bool checkKernelClipboardPrivacy(
        const QString& mode,
        bool screenLocked,
        bool isSensitive
    ) const;
    bool checkKernelClipboardPrivacyWithMeta(
        const QString& mode,
        const QStringList& mimeTypes,
        bool screenLocked,
        bool isSensitive,
        bool isImage
    ) const;
    bool validateClipboardImageViaKernel(const QByteArray& pngBytes, QString* outError) const;
    static QByteArray encodeImageToPng(const QImage& img, QString* outError);
    static QString locateAdbExecutable();
    static QString findImageClipboardHelperApk();
    Q_INVOKABLE uint32_t readAudioSilenceFrames(uint32_t frames) const;
    Q_INVOKABLE int32_t startAudioHookForTest();
    Q_INVOKABLE void stopAudioHookForTest();

    static bool parseAdbExecResponse(const QByteArray& raw, QString* outText, QString* outError);
    QVector<DeviceEntry> parseAdbDevicesViaCore(const QString& stdoutText) const;
    bool listAdbDevicesViaCore(
        const QString& adbPath,
        int timeoutMs,
        bool enrichBattery,
        bool enrichSerial,
        QVector<DeviceEntry>* outRows,
        QString* outError
    ) const;
    BatteryStatus parseBatteryViaCore(const QString& stdoutText) const;
    bool validateWifiEndpointViaCore(
        const QString& input,
        int defaultPort,
        QString* outEndpoint,
        QString* outError
    ) const;
    bool validatePairingCodeViaCore(
        const QString& input,
        QString* outCode,
        QString* outError
    ) const;
    bool wifiConnectViaCore(
        const QString& adbPath,
        const QString& hostInput,
        int defaultPort,
        WifiAdbConnectStatus* outStatus,
        QString* outEndpoint,
        QString* outMessage
    ) const;
    bool wifiPairViaCore(
        const QString& adbPath,
        const QString& pairEndpointInput,
        const QString& pairingCodeInput,
        QString* outMessage
    ) const;
    bool prefsGetViaCore(QJsonObject* outGlobal, QJsonObject* outProfiles, QString* outError) const;
    bool prefsSetViaCore(
        const QJsonObject* globalObj,
        const QString& serial,
        const QJsonObject* profileObj,
        QString* outError
    ) const;
    static QString defaultProfilePath();
    static QString findScrcpyServerJar();

signals:
    void selectedIndexChanged();
    void selectedDeviceChanged();
    void statusTextChanged();
    void decoderStatusChanged();
    void mirrorActiveChanged();
    void cameraStateChanged();
    void recordingChanged();
    void pipeWireRunningChanged();
    void darkSchemeChanged();
    void prefsChanged();
    void frameDecoded(const QImage& frame);
    void frameCleared();
    void sendTextSucceeded();
    void wifiAdbStateChanged();
    void wifiAdbConnected();
    void notificationRequested(const QString& message);

private:
    friend class ::TestAmirrorKde;
    static void onVideoPacketCallback(const amirror_video_packet_t* pkt, void* userData);
    static void onStatusCallback(
        uint64_t sessionId,
        uint32_t eventKind,
        int32_t code,
        const uint8_t* msgUtf8,
        size_t msgLen,
        void* userData
    );
    static void onEffectWakeupCallback(uint64_t stateRev, uint64_t dirtyMask, void* userData);

    bool openKernel(const QString& profilePath);
    void closeKernel();
    void startDeviceTracking();
    void stopDeviceTracking();
    void drainCoreSnapshotDoorbell();
    void applyDevicesSlice(const QJsonObject& slice, bool ok);
    void spawnTrackedThread(std::function<void()> worker);
    void joinAllBgThreads();
    void migrateLegacyLinuxPrefsIfNeeded();
    QJsonObject defaultProfileJson() const;
    bool saveGlobalPrefs();
    void loadGlobalPrefs();
    void persistCurrentProfile();
    void loadSelectedProfile();
    void stopMirrorThreads(bool asyncTeardown);
    QByteArray dispatchJson(const QByteArray& json) const;
    void handleStatusOnMainThread(uint64_t generation, uint32_t eventKind, int32_t code, const QString& message);
    void enqueueVideoPacket(EncodedVideoPacket pkt);
    void decodeLoop(uint64_t generation);

    DeviceModel deviceModel_;
    PipeWireAudioHook audioHook_;
    bool demoMode_ = false;
    bool coreReady_ = false;
    bool darkScheme_ = false;
    bool windowFocused_ = true;
    bool mirrorActive_ = false, cameraMode_ = false, cameraTorch_ = false, flexDisplay_ = false, isRecording_ = false;
    uint64_t lastReportedRecordingId_ = 0;
    QString cameraFacing_{QStringLiteral("back")}; uint64_t flexResizeGen_ = 0; QSize lastFrameSize_{0, 0}; QSizeF lastStageSize_{0.0, 0.0}; double lastStageDpr_ = 1.0; QSize pendingFlexResize_{0, 0}; QSize lastAppliedFlexSize_{0, 0}; PinchTracker pinchTracker_;
    bool sessionConnected_ = false;
    bool sessionStartedWithAudio_ = false;
    bool activeSessionAudioEnabled_ = false;
    bool activeSessionAutoReconnect_ = false;
    bool refreshInFlight_ = false;
    bool suppressPersist_ = false;
    bool trackingActive_ = false;
    bool applyingCoreSlice_ = false;
    std::atomic<bool> wakeupPending_{false};
    int selectedIndex_ = -1;
    int pendingInitialSelect_ = -1;
    QString profilePath_;
    QString statusText_;
    QString decoderStatus_{QStringLiteral("Decoder: FFmpeg 9 ready (VA-API / CPU fallback)")};
    QString demoH264Path_;
    QString activeSessionSerial_;
    QString activeSessionClipboardSyncMode_{QStringLiteral("off")};
    QString lastLocalClip_;
    QString lastWifiAdbEndpoint_;
    QString wifiAdbStatus_;
    bool wifiAdbBusy_ = false;
    bool wifiAdbSuccess_ = false;
    bool wifiAdbWarning_ = false;
    std::atomic<uint64_t> clipSeq_{1};

    std::shared_ptr<std::atomic<bool>> alive_ = std::make_shared<std::atomic<bool>>(true);
    QThread* activeWorker_ = nullptr;

    struct BgTask {
        std::shared_ptr<std::atomic<bool>> done;
        std::thread thread;
    };
    std::mutex bgMutex_;
    std::vector<BgTask> bgThreads_;

    std::shared_ptr<KernelOwner> kernel_;
    uint64_t sessionId_ = 0;
    uint32_t kernelAbi_ = 0;
    uint32_t mediaAbi_ = 0;

    // Off-UI-thread media pipeline
    std::atomic<uint64_t> sessionGeneration_{0};
    std::atomic<bool> sessionStopRequested_{false};
    std::unique_ptr<CallbackTag> activeCbTag_;
    std::mutex pktMutex_;
    std::condition_variable pktCv_;
    std::deque<EncodedVideoPacket> pktQueue_;
    std::mutex lifecycleMutex_;
    std::thread pendingTeardown_;
    std::thread decodeThread_;
    std::thread startThread_;
    mutable std::mutex latestFrameMutex_;
    QImage latestFrame_;
    std::atomic<bool> frameEmitPending_{false};

    QString defaultVideoQuality_ = QStringLiteral("Balanced");
    int defaultTargetFps_ = 60;
    bool defaultAudioEnabled_ = true;
    bool defaultAutoReconnect_ = true;
    bool defaultKeepPhoneScreenAwake_ = false;
    QString defaultClipboardSyncMode_ = QStringLiteral("textAndImages");

    QString videoQuality_ = QStringLiteral("Balanced");
    int targetFps_ = 60;
    bool audioEnabled_ = true;
    bool autoReconnect_ = true;
    bool keepPhoneScreenAwake_ = false;
    bool directHidMode_ = false;
    QString clipboardSyncMode_ = QStringLiteral("textAndImages");
    bool notificationsEnabled_ = false;
    bool notificationRepliesEnabled_ = false;
    bool keepRunningInTray_ = false;
};

}  // namespace amirror::kde

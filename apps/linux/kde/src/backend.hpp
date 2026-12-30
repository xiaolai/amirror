#pragma once

#include "device_model.hpp"
#include "pipewire_audio.hpp"

#include <QObject>
#include <QString>
#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>

class QThread;
struct SpinaKernelHandle;

namespace amirror::kde {

struct KernelOwner {
    std::mutex opLock;
    SpinaKernelHandle* handle = nullptr;
    ~KernelOwner();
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
    Q_PROPERTY(QString statusText READ statusText NOTIFY statusTextChanged)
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
    Q_PROPERTY(bool notificationsEnabled READ notificationsEnabled WRITE setNotificationsEnabled NOTIFY prefsChanged)
    Q_PROPERTY(bool notificationRepliesEnabled READ notificationRepliesEnabled WRITE setNotificationRepliesEnabled NOTIFY prefsChanged)
    Q_PROPERTY(bool keepRunningInTray READ keepRunningInTray WRITE setKeepRunningInTray NOTIFY prefsChanged)

    Q_PROPERTY(QString waylandClipboardNotice READ waylandClipboardNotice CONSTANT)
    Q_PROPERTY(QString waylandShortcutsNotice READ waylandShortcutsNotice CONSTANT)
    Q_PROPERTY(QString clipboardPrivacyNote READ clipboardPrivacyNote CONSTANT)
    Q_PROPERTY(QString updatesManagedNotice READ updatesManagedNotice CONSTANT)
    Q_PROPERTY(int i18nKeyCount READ i18nKeyCount CONSTANT)

public:
    explicit AmirrorBackend(bool demoMode = false, QObject* parent = nullptr);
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
    QString statusText() const { return statusText_; }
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
    bool notificationsEnabled() const { return notificationsEnabled_; }
    void setNotificationsEnabled(bool on);
    bool notificationRepliesEnabled() const { return notificationRepliesEnabled_; }
    void setNotificationRepliesEnabled(bool on);
    bool keepRunningInTray() const { return keepRunningInTray_; }
    void setKeepRunningInTray(bool on);

    QString waylandClipboardNotice() const;
    QString waylandShortcutsNotice() const;
    QString clipboardPrivacyNote() const;
    QString updatesManagedNotice() const;
    int i18nKeyCount() const;

    Q_INVOKABLE void refreshDevices();
    Q_INVOKABLE void setAllTogglesOn();
    Q_INVOKABLE QString startMirrorRequested();
    Q_INVOKABLE bool evaluateClipboardPolicy(
        bool isWayland,
        bool windowFocused,
        bool manualTrigger,
        bool screenLocked,
        bool isSensitive
    ) const;
    Q_INVOKABLE bool checkKernelClipboardPrivacy(
        const QString& mode,
        bool screenLocked,
        bool isSensitive
    ) const;
    Q_INVOKABLE uint32_t readAudioSilenceFrames(uint32_t frames) const;
    static bool parseAdbExecResponse(const QByteArray& raw, QString* outText, QString* outError);

signals:
    void selectedIndexChanged();
    void selectedDeviceChanged();
    void statusTextChanged();
    void pipeWireRunningChanged();
    void darkSchemeChanged();
    void prefsChanged();
    void notificationRequested(const QString& message);

private:
    bool openKernel();
    void closeKernel();
    QByteArray dispatchJson(const QByteArray& json) const;

    DeviceModel deviceModel_;
    PipeWireAudioHook audioHook_;
    bool demoMode_ = false;
    bool coreReady_ = false;
    bool darkScheme_ = false;
    bool refreshInFlight_ = false;
    int selectedIndex_ = -1;
    int pendingInitialSelect_ = -1;
    QString statusText_;
    std::shared_ptr<std::atomic<bool>> alive_ = std::make_shared<std::atomic<bool>>(true);
    QThread* activeWorker_ = nullptr;

    std::shared_ptr<KernelOwner> kernel_;
    uint64_t sessionId_ = 0;
    uint32_t kernelAbi_ = 0;
    uint32_t mediaAbi_ = 0;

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

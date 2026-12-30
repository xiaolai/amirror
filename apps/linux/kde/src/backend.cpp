#include "backend.hpp"

#include "amirror_media.h"
#include "spina_kernel.h"
#include "spina_tokens.generated.hpp"

#include <QByteArray>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QPointer>
#include <QThread>
#include <vector>

namespace amirror::kde {

namespace {

QByteArray takeBuf(SpinaBuf buf) {
    QByteArray out;
    if (buf.ptr && buf.len > 0) {
        out = QByteArray(reinterpret_cast<const char*>(buf.ptr), static_cast<qsizetype>(buf.len));
    }
    spina_buf_free(buf);
    return out;
}

QByteArray dispatchWithOwner(const std::shared_ptr<KernelOwner>& owner, const QByteArray& json) {
    if (!owner) {
        return {};
    }
    std::lock_guard<std::mutex> guard(owner->opLock);
    if (!owner->handle) {
        return {};
    }
    SpinaBuf out{};
    const int32_t rc = spina_kernel_dispatch(
        owner->handle,
        reinterpret_cast<const uint8_t*>(json.constData()),
        static_cast<size_t>(json.size()),
        &out
    );
    const QByteArray payload = takeBuf(out);
    if (rc != 0) {
        return {};
    }
    return payload;
}

}  // namespace

KernelOwner::~KernelOwner() {
    std::lock_guard<std::mutex> guard(opLock);
    if (handle) {
        spina_kernel_close(handle);
        handle = nullptr;
    }
}

AmirrorBackend::AmirrorBackend(bool demoMode, QObject* parent)
    : QObject(parent), demoMode_(demoMode) {
    coreReady_ = openKernel();
    if (!coreReady_) {
        statusText_ = QStringLiteral("Core kernel failed to initialize");
    }
    refreshDevices();
}

AmirrorBackend::~AmirrorBackend() {
    alive_->store(false, std::memory_order_release);
    if (activeWorker_) {
        activeWorker_->wait();
        delete activeWorker_;
        activeWorker_ = nullptr;
    }
    audioHook_.stop();
    closeKernel();
}

bool AmirrorBackend::openKernel() {
    kernelAbi_ = spina_kernel_abi_version();
    mediaAbi_ = amirror_media_abi_version();
    if (kernelAbi_ != SPINA_KERNEL_ABI_VERSION || mediaAbi_ != AMIRROR_MEDIA_ABI_VERSION) {
        return false;
    }
    SpinaKernelHandle* raw = nullptr;
    SpinaBuf out{};
    const int32_t rc = spina_kernel_open(nullptr, 0, &raw, &out);
    const QByteArray payload = takeBuf(out);
    if (rc != 0 || !raw) {
        return false;
    }
    auto owner = std::make_shared<KernelOwner>();
    owner->handle = raw;
    kernel_ = std::move(owner);
    const auto doc = QJsonDocument::fromJson(payload);
    if (!doc.isObject()) {
        return false;
    }
    const auto obj = doc.object();
    sessionId_ = static_cast<uint64_t>(obj.value(QStringLiteral("session_id")).toDouble(0));
    const auto defs = obj.value(QStringLiteral("defaults")).toObject();
    if (defs.contains(QStringLiteral("mirror_video_quality"))) {
        videoQuality_ = defs.value(QStringLiteral("mirror_video_quality")).toString(videoQuality_);
    }
    if (defs.contains(QStringLiteral("mirror_fps"))) {
        targetFps_ = defs.value(QStringLiteral("mirror_fps")).toInt(targetFps_);
    }
    if (defs.contains(QStringLiteral("mirror_audio_enabled"))) {
        audioEnabled_ = defs.value(QStringLiteral("mirror_audio_enabled")).toBool(audioEnabled_);
    }
    if (defs.contains(QStringLiteral("mirror_auto_reconnect"))) {
        autoReconnect_ = defs.value(QStringLiteral("mirror_auto_reconnect")).toBool(autoReconnect_);
    }
    if (defs.contains(QStringLiteral("mirror_keep_phone_screen_awake"))) {
        keepPhoneScreenAwake_ = defs.value(QStringLiteral("mirror_keep_phone_screen_awake")).toBool(keepPhoneScreenAwake_);
    }
    if (defs.contains(QStringLiteral("mirror_clipboard_sync_mode"))) {
        clipboardSyncMode_ = defs.value(QStringLiteral("mirror_clipboard_sync_mode")).toString(clipboardSyncMode_);
    }
    if (defs.contains(QStringLiteral("app_keep_running_in_tray"))) {
        keepRunningInTray_ = defs.value(QStringLiteral("app_keep_running_in_tray")).toBool(keepRunningInTray_);
    }
    return true;
}

void AmirrorBackend::closeKernel() {
    kernel_.reset();
}

QByteArray AmirrorBackend::dispatchJson(const QByteArray& json) const {
    return dispatchWithOwner(kernel_, json);
}

bool AmirrorBackend::parseAdbExecResponse(const QByteArray& raw, QString* outText, QString* outError) {
    const auto doc = QJsonDocument::fromJson(raw);
    if (!doc.isObject()) {
        if (outError) {
            *outError = QStringLiteral("invalid adb response");
        }
        return false;
    }
    const auto resp = doc.object();
    const bool ok = resp.value(QStringLiteral("ok")).toBool(false);
    const auto statusVal = resp.value(QStringLiteral("status"));
    const bool hasZeroStatus = statusVal.isDouble() && statusVal.toInt(-1) == 0;
    if (!ok || !hasZeroStatus) {
        QString err = resp.value(QStringLiteral("error")).toString();
        if (err.isEmpty()) {
            const QByteArray stderrRaw = QByteArray::fromBase64(
                resp.value(QStringLiteral("stderr_b64")).toString().toLatin1()
            );
            err = QString::fromUtf8(stderrRaw).trimmed();
        }
        if (err.isEmpty()) {
            err = statusVal.isDouble()
                ? QStringLiteral("adb exited with status %1").arg(statusVal.toInt(-1))
                : QStringLiteral("adb unavailable");
        }
        if (outError) {
            *outError = err;
        }
        return false;
    }
    const QByteArray stdoutRaw = QByteArray::fromBase64(
        resp.value(QStringLiteral("stdout_b64")).toString().toLatin1()
    );
    if (outText) {
        *outText = QString::fromUtf8(stdoutRaw);
    }
    return true;
}

void AmirrorBackend::setSelectedIndex(int idx) {
    if (idx < -1 || idx >= deviceModel_.rowCount() || idx == selectedIndex_) {
        return;
    }
    selectedIndex_ = idx;
    emit selectedIndexChanged();
    emit selectedDeviceChanged();
}

void AmirrorBackend::setInitialSelectIndex(int idx) {
    if (idx < 0) {
        return;
    }
    if (deviceModel_.rowCount() > 0) {
        setSelectedIndex(idx < deviceModel_.rowCount() ? idx : 0);
        pendingInitialSelect_ = -1;
    } else {
        pendingInitialSelect_ = idx;
    }
}

QString AmirrorBackend::selectedName() const {
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    return e ? e->displayName : QString();
}

QString AmirrorBackend::selectedSerial() const {
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    return e ? e->serial : QString();
}

QString AmirrorBackend::selectedTransport() const {
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    return e ? e->transportLabel : QString();
}

QString AmirrorBackend::selectedResolution() const {
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    return e ? e->resolution : QString();
}

bool AmirrorBackend::selectedOnline() const {
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    return e && e->online;
}

bool AmirrorBackend::pipeWireAvailable() const {
    return PipeWireAudioHook::available();
}

bool AmirrorBackend::pipeWireRunning() const {
    return audioHook_.running();
}

void AmirrorBackend::setDarkScheme(bool dark) {
    if (darkScheme_ == dark) {
        return;
    }
    darkScheme_ = dark;
    emit darkSchemeChanged();
}

void AmirrorBackend::setVideoQuality(const QString& q) {
    if (videoQuality_ == q) {
        return;
    }
    videoQuality_ = q;
    emit prefsChanged();
}

void AmirrorBackend::setTargetFps(int fps) {
    if (targetFps_ == fps) {
        return;
    }
    targetFps_ = fps;
    emit prefsChanged();
}

void AmirrorBackend::setAudioEnabled(bool on) {
    if (audioEnabled_ == on) {
        return;
    }
    audioEnabled_ = on;
    if (!on) {
        audioHook_.stop();
        emit pipeWireRunningChanged();
    }
    emit prefsChanged();
}

void AmirrorBackend::setAutoReconnect(bool on) {
    if (autoReconnect_ == on) {
        return;
    }
    autoReconnect_ = on;
    emit prefsChanged();
}

void AmirrorBackend::setKeepPhoneScreenAwake(bool on) {
    if (keepPhoneScreenAwake_ == on) {
        return;
    }
    keepPhoneScreenAwake_ = on;
    emit prefsChanged();
}

void AmirrorBackend::setDirectHidMode(bool on) {
    if (directHidMode_ == on) {
        return;
    }
    directHidMode_ = on;
    emit prefsChanged();
}

void AmirrorBackend::setClipboardSyncMode(const QString& mode) {
    if (clipboardSyncMode_ == mode) {
        return;
    }
    clipboardSyncMode_ = mode;
    emit prefsChanged();
}

void AmirrorBackend::setNotificationsEnabled(bool on) {
    if (notificationsEnabled_ == on) {
        return;
    }
    notificationsEnabled_ = on;
    emit prefsChanged();
}

void AmirrorBackend::setNotificationRepliesEnabled(bool on) {
    if (notificationRepliesEnabled_ == on) {
        return;
    }
    notificationRepliesEnabled_ = on;
    emit prefsChanged();
}

void AmirrorBackend::setKeepRunningInTray(bool on) {
    if (keepRunningInTray_ == on) {
        return;
    }
    keepRunningInTray_ = on;
    emit prefsChanged();
}

QString AmirrorBackend::waylandClipboardNotice() const {
    return QStringLiteral("Wayland only allows clipboard sync while amirror is focused.");
}

QString AmirrorBackend::waylandShortcutsNotice() const {
    return QStringLiteral("Global shortcuts require desktop portal support on Wayland.");
}

QString AmirrorBackend::clipboardPrivacyNote() const {
    return QStringLiteral("Concealed password-manager clips, transient items, sensitive Android clips, and locked-screen changes are never synced.");
}

QString AmirrorBackend::updatesManagedNotice() const {
    return QStringLiteral("Updates managed by Flatpak or your system package manager.");
}

int AmirrorBackend::i18nKeyCount() const {
    return amirror::tokens::kI18nKeyCount;
}

void AmirrorBackend::refreshDevices() {
    if (demoMode_) {
        deviceModel_.setDevices(DeviceModel::demoDevices());
        const int count = deviceModel_.rowCount();
        if (pendingInitialSelect_ >= 0 && count > 0) {
            selectedIndex_ = (pendingInitialSelect_ < count) ? pendingInitialSelect_ : 0;
            pendingInitialSelect_ = -1;
        } else if (selectedIndex_ < 0 && count > 0) {
            selectedIndex_ = 0;
        }
        statusText_ = coreReady_
            ? QStringLiteral("Core ABI v%1 ready • PipeWire %2 • Dynamic Qt6/KF6")
                  .arg(kernelAbi_)
                  .arg(pipeWireAvailable() ? QStringLiteral("linked") : QStringLiteral("unavailable"))
            : QStringLiteral("Core kernel failed to initialize");
        emit selectedIndexChanged();
        emit selectedDeviceChanged();
        emit statusTextChanged();
        return;
    }

    if (!kernel_ || refreshInFlight_) {
        return;
    }
    if (activeWorker_) {
        activeWorker_->wait();
        delete activeWorker_;
        activeWorker_ = nullptr;
    }
    refreshInFlight_ = true;
    statusText_ = QStringLiteral("Querying ADB devices asynchronously...");
    emit statusTextChanged();

    const QJsonObject cmd{
        {QStringLiteral("op"), QStringLiteral("adb_exec")},
        {QStringLiteral("adb_path"), QStringLiteral("adb")},
        {QStringLiteral("args"), QJsonArray{QStringLiteral("devices"), QStringLiteral("-l")}},
        {QStringLiteral("timeout_ms"), 4000},
    };
    const QByteArray payload = QJsonDocument(cmd).toJson(QJsonDocument::Compact);
    auto owner = kernel_;
    auto alive = alive_;

    activeWorker_ = QThread::create([this, owner, alive, payload]() {
        const QByteArray raw = dispatchWithOwner(owner, payload);
        QString stdoutText;
        QString errText;
        const bool ok = AmirrorBackend::parseAdbExecResponse(raw, &stdoutText, &errText);
        if (!alive->load(std::memory_order_acquire)) {
            return;
        }
        QMetaObject::invokeMethod(
            this,
            [this, alive, ok, stdoutText, errText]() {
                if (!alive->load(std::memory_order_acquire)) {
                    return;
                }
                refreshInFlight_ = false;
                if (!ok) {
                    deviceModel_.setDevices({});
                    selectedIndex_ = -1;
                    statusText_ = QStringLiteral("ADB refresh failed: %1").arg(errText);
                    emit selectedIndexChanged();
                    emit selectedDeviceChanged();
                    emit statusTextChanged();
                    emit notificationRequested(QStringLiteral("ADB refresh failed."));
                    return;
                }
                auto rows = DeviceModel::parseAdbDevices(stdoutText);
                const int count = static_cast<int>(rows.size());
                int nextIdx = -1;
                if (count > 0) {
                    const int preferred = (pendingInitialSelect_ >= 0) ? pendingInitialSelect_ : selectedIndex_;
                    pendingInitialSelect_ = -1;
                    nextIdx = (preferred >= 0 && preferred < count) ? preferred : 0;
                }
                deviceModel_.setDevices(std::move(rows));
                selectedIndex_ = nextIdx;
                statusText_ = QStringLiteral("%1 device(s) detected via libamirror_core").arg(count);
                emit selectedIndexChanged();
                emit selectedDeviceChanged();
                emit statusTextChanged();
                emit notificationRequested(QStringLiteral("Found %1 device(s).").arg(count));
            },
            Qt::QueuedConnection
        );
    });
    activeWorker_->start();
}

void AmirrorBackend::setAllTogglesOn() {
    audioEnabled_ = true;
    autoReconnect_ = true;
    keepPhoneScreenAwake_ = true;
    directHidMode_ = true;
    // Notifications, inline replies, and background tray remain PHASE-2 (disabled).
    emit prefsChanged();
}

QString AmirrorBackend::startMirrorRequested() {
    const QString msg = QStringLiteral("PHASE-2: live scrcpy-server streaming is not yet wired on Linux.");
    emit notificationRequested(msg);
    return msg;
}

bool AmirrorBackend::evaluateClipboardPolicy(
    bool isWayland,
    bool windowFocused,
    bool manualTrigger,
    bool screenLocked,
    bool isSensitive
) const {
    if (clipboardSyncMode_ == QStringLiteral("off")) {
        return false;
    }
    if (screenLocked || isSensitive) {
        return false;
    }
    if (manualTrigger) {
        return true;
    }
    if (isWayland && !windowFocused) {
        return false;
    }
    return true;
}

bool AmirrorBackend::checkKernelClipboardPrivacy(
    const QString& mode,
    bool screenLocked,
    bool isSensitive
) const {
    if (!kernel_) {
        return false;
    }
    const QJsonObject cmd{
        {QStringLiteral("op"), QStringLiteral("clip_privacy_check")},
        {QStringLiteral("mode"), mode},
        {QStringLiteral("types"), QJsonArray{QStringLiteral("text/plain")}},
        {QStringLiteral("is_screen_locked"), screenLocked},
        {QStringLiteral("is_sensitive"), isSensitive},
        {QStringLiteral("is_image"), false},
    };
    const auto resp = QJsonDocument::fromJson(dispatchJson(QJsonDocument(cmd).toJson(QJsonDocument::Compact))).object();
    return resp.value(QStringLiteral("allowed")).toBool(false);
}

uint32_t AmirrorBackend::readAudioSilenceFrames(uint32_t frames) const {
    if (frames == 0) {
        return 0;
    }
    std::vector<float> buf(static_cast<size_t>(frames) * 2, 0.0f);
    return amirror_audio_read(sessionId_, buf.data(), frames);
}

}  // namespace amirror::kde

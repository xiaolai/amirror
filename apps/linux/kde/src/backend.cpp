#include "backend.hpp"

#include "amirror_media.h"
#include "ffmpeg_decode.h"
#include "input_map.hpp"
#include "spina_kernel.h"
#include "spina_tokens.generated.hpp"

#include <QApplication>
#include <QByteArray>
#include <QClipboard>
#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QMetaObject>
#include <QPointer>
#include <QStandardPaths>
#include <QThread>
#include <QUrl>
#include <cstring>

namespace amirror::kde {

namespace {

constexpr size_t kMaxPacketQueue = 32;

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

uint32_t clipboardModeToU32(const QString& mode) {
    if (mode == QStringLiteral("off")) return 0;
    if (mode == QStringLiteral("textOnly")) return 1;
    return 2;
}

QImage copyDecodedBgraFrame(const amirror_ff_frame_t& ff) {
    if (ff.width == 0 || ff.height == 0 || !ff.bgra_data || ff.bgra_len == 0) {
        return {};
    }
    QImage img(static_cast<int>(ff.width), static_cast<int>(ff.height), QImage::Format_ARGB32);
    const uint32_t rowBytes = ff.width * 4u;
    for (uint32_t y = 0; y < ff.height; ++y) {
        std::memcpy(img.scanLine(static_cast<int>(y)), ff.bgra_data + static_cast<size_t>(y) * ff.bgra_stride, rowBytes);
    }
    return img;
}

bool isWaylandSession() {
    if (!qEnvironmentVariableIsEmpty("WAYLAND_DISPLAY")) {
        return true;
    }
    return qEnvironmentVariable("XDG_SESSION_TYPE").compare(QStringLiteral("wayland"), Qt::CaseInsensitive) == 0;
}

}  // namespace

KernelOwner::~KernelOwner() {
    std::lock_guard<std::mutex> guard(opLock);
    if (handle) {
        spina_kernel_close(handle);
        handle = nullptr;
    }
}

QString AmirrorBackend::defaultProfilePath() {
    const QString cfgDir = QStandardPaths::writableLocation(QStandardPaths::AppConfigLocation);
    if (!cfgDir.isEmpty()) {
        return QDir(cfgDir).filePath(QStringLiteral("profiles.json"));
    }
    return QDir::home().filePath(QStringLiteral(".config/amirror/profiles.json"));
}

QString AmirrorBackend::findScrcpyServerJar() {
    const QString envPath = qEnvironmentVariable("AMIRROR_SCRCPY_SERVER_PATH");
    if (!envPath.isEmpty() && QFileInfo::exists(envPath) && QFileInfo(envPath).isFile()) {
        return envPath;
    }
    const QString exeDir = QCoreApplication::applicationDirPath();
    const QStringList candidates = {
        QDir(exeDir).filePath(QStringLiteral("scrcpy-server")),
        QDir(exeDir).filePath(QStringLiteral("../share/amirror/scrcpy-server")),
        QStringLiteral("/usr/share/amirror/scrcpy-server"),
        QStringLiteral("/usr/local/share/amirror/scrcpy-server"),
    };
    for (const auto& path : candidates) {
        if (QFileInfo::exists(path) && QFileInfo(path).isFile()) {
            return path;
        }
    }
    return {};
}

AmirrorBackend::AmirrorBackend(bool demoMode, const QString& profilePathOverride, QObject* parent)
    : QObject(parent),
      demoMode_(demoMode),
      profilePath_(profilePathOverride.isEmpty() ? defaultProfilePath() : profilePathOverride) {
    coreReady_ = openKernel(profilePath_);
    if (!coreReady_) {
        statusText_ = QStringLiteral("Core kernel failed to initialize");
    }
    refreshDevices();
}

AmirrorBackend::~AmirrorBackend() {
    alive_->store(false, std::memory_order_release);
    stopMirrorThreads();
    if (activeWorker_) {
        activeWorker_->wait();
        delete activeWorker_;
        activeWorker_ = nullptr;
    }
    audioHook_.stop();
    if (sessionId_ > 0) {
        amirror_set_video_callback(sessionId_, nullptr, nullptr);
        amirror_set_status_callback(sessionId_, nullptr, nullptr);
    }
    closeKernel();
}

bool AmirrorBackend::openKernel(const QString& profilePath) {
    kernelAbi_ = spina_kernel_abi_version();
    mediaAbi_ = amirror_media_abi_version();
    if (kernelAbi_ != SPINA_KERNEL_ABI_VERSION || mediaAbi_ != AMIRROR_MEDIA_ABI_VERSION) {
        return false;
    }
    QByteArray cfgBytes;
    if (!profilePath.isEmpty()) {
        const QJsonObject cfg{{QStringLiteral("profile_path"), profilePath}};
        cfgBytes = QJsonDocument(cfg).toJson(QJsonDocument::Compact);
    }
    SpinaKernelHandle* raw = nullptr;
    SpinaBuf out{};
    const int32_t rc = spina_kernel_open(
        cfgBytes.isEmpty() ? nullptr : reinterpret_cast<const uint8_t*>(cfgBytes.constData()),
        static_cast<size_t>(cfgBytes.size()),
        &raw,
        &out
    );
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
    loadSelectedProfile();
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

QString AmirrorBackend::selectedBatteryLabel() const {
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e || e->batteryLevel < 0) {
        return {};
    }
    return e->batteryCharging
        ? QStringLiteral("%1% • Charging").arg(e->batteryLevel)
        : QStringLiteral("%1%").arg(e->batteryLevel);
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
    persistCurrentProfile();
    emit prefsChanged();
}

void AmirrorBackend::setTargetFps(int fps) {
    if (targetFps_ == fps) {
        return;
    }
    targetFps_ = fps;
    persistCurrentProfile();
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
    } else if (mirrorActive_ && sessionId_ > 0) {
        audioHook_.start(sessionId_);
        emit pipeWireRunningChanged();
    }
    persistCurrentProfile();
    emit prefsChanged();
}

void AmirrorBackend::setAutoReconnect(bool on) {
    if (autoReconnect_ == on) {
        return;
    }
    autoReconnect_ = on;
    persistCurrentProfile();
    emit prefsChanged();
}

void AmirrorBackend::setKeepPhoneScreenAwake(bool on) {
    if (keepPhoneScreenAwake_ == on) {
        return;
    }
    keepPhoneScreenAwake_ = on;
    persistCurrentProfile();
    emit prefsChanged();
}

void AmirrorBackend::setDirectHidMode(bool on) {
    if (directHidMode_ == on) {
        return;
    }
    directHidMode_ = on;
    persistCurrentProfile();
    emit prefsChanged();
}

void AmirrorBackend::setClipboardSyncMode(const QString& mode) {
    if (clipboardSyncMode_ == mode) {
        return;
    }
    clipboardSyncMode_ = mode;
    if (mirrorActive_ && sessionId_ > 0) {
        amirror_session_set_clipboard_privacy(sessionId_, clipboardModeToU32(mode), 0);
    }
    persistCurrentProfile();
    emit prefsChanged();
}

QString AmirrorBackend::clipboardModeLabel() const {
    if (clipboardSyncMode_ == QStringLiteral("off")) return QStringLiteral("Off");
    if (clipboardSyncMode_ == QStringLiteral("textOnly")) return QStringLiteral("Focused (Text)");
    return QStringLiteral("Focused");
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

bool AmirrorBackend::saveProfileForSerial(const QString& hardwareSerial) {
    if (!kernel_ || !isValidHardwareSerial(hardwareSerial)) {
        return false;
    }
    const QJsonObject profile{
        {QStringLiteral("mirror_video_quality"), videoQuality_},
        {QStringLiteral("mirror_fps"), targetFps_},
        {QStringLiteral("mirror_audio_enabled"), audioEnabled_},
        {QStringLiteral("mirror_display_id"), -1},
        {QStringLiteral("mirror_auto_reconnect"), autoReconnect_},
        {QStringLiteral("mirror_clipboard_sync_mode"), clipboardSyncMode_},
        {QStringLiteral("mirror_keep_phone_screen_awake"), keepPhoneScreenAwake_},
        {QStringLiteral("mirror_window_zoom"), QJsonValue::Null},
    };
    const QJsonObject cmd{
        {QStringLiteral("op"), QStringLiteral("profile_set")},
        {QStringLiteral("serial"), hardwareSerial},
        {QStringLiteral("profile"), profile},
    };
    const auto resp = QJsonDocument::fromJson(dispatchJson(QJsonDocument(cmd).toJson(QJsonDocument::Compact))).object();
    return resp.value(QStringLiteral("ok")).toBool(false);
}

bool AmirrorBackend::loadProfileForSerial(const QString& hardwareSerial) {
    if (!kernel_ || !isValidHardwareSerial(hardwareSerial)) {
        return false;
    }
    const QJsonObject cmd{
        {QStringLiteral("op"), QStringLiteral("profile_get")},
        {QStringLiteral("serial"), hardwareSerial},
    };
    const auto resp = QJsonDocument::fromJson(dispatchJson(QJsonDocument(cmd).toJson(QJsonDocument::Compact))).object();
    if (!resp.value(QStringLiteral("ok")).toBool(false)) {
        return false;
    }
    const auto prof = resp.value(QStringLiteral("profile")).toObject();
    suppressPersist_ = true;
    videoQuality_ = prof.value(QStringLiteral("mirror_video_quality")).toString(videoQuality_);
    targetFps_ = prof.value(QStringLiteral("mirror_fps")).toInt(targetFps_);
    audioEnabled_ = prof.value(QStringLiteral("mirror_audio_enabled")).toBool(audioEnabled_);
    autoReconnect_ = prof.value(QStringLiteral("mirror_auto_reconnect")).toBool(autoReconnect_);
    keepPhoneScreenAwake_ = prof.value(QStringLiteral("mirror_keep_phone_screen_awake")).toBool(keepPhoneScreenAwake_);
    clipboardSyncMode_ = prof.value(QStringLiteral("mirror_clipboard_sync_mode")).toString(clipboardSyncMode_);
    suppressPersist_ = false;
    emit prefsChanged();
    return true;
}

void AmirrorBackend::persistCurrentProfile() {
    if (suppressPersist_) {
        return;
    }
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e) {
        return;
    }
    const QString key = !e->hardwareSerial.isEmpty() ? e->hardwareSerial : e->serial;
    if (isValidHardwareSerial(key)) {
        (void)saveProfileForSerial(key);
    }
}

void AmirrorBackend::loadSelectedProfile() {
    if (demoMode_) {
        return;
    }
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e) {
        return;
    }
    const QString key = !e->hardwareSerial.isEmpty() ? e->hardwareSerial : e->serial;
    if (isValidHardwareSerial(key)) {
        (void)loadProfileForSerial(key);
    }
}

void AmirrorBackend::setWindowFocused(bool focused) {
    windowFocused_ = focused;
    if (focused) {
        onHostClipboardChanged();
    }
}

void AmirrorBackend::onHostClipboardChanged() {
    if (!mirrorActive_ || sessionId_ == 0 || !windowFocused_) {
        return;
    }
    if (!evaluateClipboardPolicy(isWaylandSession(), windowFocused_, false, false, false)) {
        return;
    }
    if (!checkKernelClipboardPrivacy(clipboardSyncMode_, false, false)) {
        return;
    }
    auto* cb = QApplication::clipboard();
    if (!cb) {
        return;
    }
    const QString text = cb->text();
    if (text.isEmpty() || text == lastLocalClip_) {
        return;
    }
    lastLocalClip_ = text;
    const QByteArray utf8 = text.toUtf8();
    const uint64_t seq = clipSeq_.fetch_add(1, std::memory_order_relaxed);
    amirror_session_set_clipboard(
        sessionId_,
        seq,
        0,
        reinterpret_cast<const uint8_t*>(utf8.constData()),
        static_cast<size_t>(utf8.size())
    );
}

void AmirrorBackend::qualityPresetParams(int* outMaxSize, int* outBitRate) const {
    if (videoQuality_ == QStringLiteral("Low bandwidth")) {
        *outMaxSize = 1280;
        *outBitRate = 4000000;
    } else if (videoQuality_ == QStringLiteral("High quality")) {
        *outMaxSize = 2560;
        *outBitRate = 16000000;
    } else if (videoQuality_ == QStringLiteral("Native resolution")) {
        *outMaxSize = 4096;
        *outBitRate = 24000000;
    } else {
        *outMaxSize = 1920;
        *outBitRate = 8000000;
    }
}

void AmirrorBackend::probeDeviceMetaAsync(const QString& serial, bool needHwSerial) {
    if (!kernel_ || serial.isEmpty()) {
        return;
    }
    auto owner = kernel_;
    auto alive = alive_;
    std::thread([this, owner, alive, serial, needHwSerial]() {
        QString hwSerial;
        if (needHwSerial) {
            const QJsonObject hwCmd{
                {QStringLiteral("op"), QStringLiteral("adb_exec")},
                {QStringLiteral("adb_path"), QStringLiteral("adb")},
                {QStringLiteral("args"), QJsonArray{QStringLiteral("-s"), serial, QStringLiteral("shell"), QStringLiteral("getprop"), QStringLiteral("ro.serialno")}},
                {QStringLiteral("timeout_ms"), 2000},
            };
            QString hwOut;
            if (AmirrorBackend::parseAdbExecResponse(
                    dispatchWithOwner(owner, QJsonDocument(hwCmd).toJson(QJsonDocument::Compact)),
                    &hwOut,
                    nullptr)) {
                const QString trimmed = hwOut.trimmed();
                if (isValidHardwareSerial(trimmed)) {
                    hwSerial = trimmed;
                }
            }
        }
        const QJsonObject batCmd{
            {QStringLiteral("op"), QStringLiteral("adb_exec")},
            {QStringLiteral("adb_path"), QStringLiteral("adb")},
            {QStringLiteral("args"), QJsonArray{QStringLiteral("-s"), serial, QStringLiteral("shell"), QStringLiteral("dumpsys"), QStringLiteral("battery")}},
            {QStringLiteral("timeout_ms"), 2500},
        };
        QString batOut;
        BatteryStatus bat{};
        if (AmirrorBackend::parseAdbExecResponse(
                dispatchWithOwner(owner, QJsonDocument(batCmd).toJson(QJsonDocument::Compact)),
                &batOut,
                nullptr)) {
            bat = parseDumpsysBattery(batOut);
        }
        if (!alive->load(std::memory_order_acquire)) {
            return;
        }
        QMetaObject::invokeMethod(
            this,
            [this, alive, serial, hwSerial, bat]() {
                if (!alive->load(std::memory_order_acquire)) {
                    return;
                }
                if (deviceModel_.updateDeviceMeta(serial, hwSerial, bat.valid ? bat.level : -1, bat.charging)) {
                    emit selectedDeviceChanged();
                }
            },
            Qt::QueuedConnection
        );
    }).detach();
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
            ? QStringLiteral("Core ABI v%1 ready • PipeWire %2 • FFmpeg %3")
                  .arg(kernelAbi_)
                  .arg(pipeWireAvailable() ? QStringLiteral("linked") : QStringLiteral("unavailable"))
                  .arg(amirror_ff_available() ? QStringLiteral("ready") : QStringLiteral("unavailable"))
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
                QVector<std::pair<QString, bool>> probes;
                for (const auto& r : rows) {
                    if (r.online) {
                        probes.push_back({r.serial, r.hardwareSerial.isEmpty()});
                    }
                }
                deviceModel_.setDevices(std::move(rows));
                selectedIndex_ = nextIdx;
                loadSelectedProfile();
                statusText_ = QStringLiteral("%1 device(s) detected via libamirror_core").arg(count);
                emit selectedIndexChanged();
                emit selectedDeviceChanged();
                emit statusTextChanged();
                emit notificationRequested(QStringLiteral("Found %1 device(s).").arg(count));
                for (const auto& p : probes) {
                    probeDeviceMetaAsync(p.first, p.second);
                }
            },
            Qt::QueuedConnection
        );
    });
    activeWorker_->start();
}

void AmirrorBackend::setAllTogglesOn() {
    suppressPersist_ = true;
    audioEnabled_ = true;
    autoReconnect_ = true;
    keepPhoneScreenAwake_ = true;
    directHidMode_ = true;
    suppressPersist_ = false;
    // Notifications, inline replies, and background tray remain PHASE-2 (disabled).
    emit prefsChanged();
}

void AmirrorBackend::onVideoPacketCallback(const amirror_video_packet_t* pkt, void* userData) {
    if (!pkt || !userData || !pkt->data || pkt->len == 0) {
        return;
    }
    auto* self = static_cast<AmirrorBackend*>(userData);
    EncodedVideoPacket copy;
    copy.codec = (pkt->codec == AMIRROR_CODEC_HEVC) ? AMIRROR_FF_CODEC_HEVC : AMIRROR_FF_CODEC_H264;
    copy.ptsUs = static_cast<int64_t>(pkt->pts_us);
    copy.isConfig = (pkt->flags & AMIRROR_VIDEO_FLAG_CONFIG) != 0;
    copy.bytes.assign(pkt->data, pkt->data + pkt->len);
    self->enqueueVideoPacket(std::move(copy));
}

void AmirrorBackend::onStatusCallback(
    uint64_t,
    uint32_t eventKind,
    int32_t code,
    const uint8_t* msgUtf8,
    size_t msgLen,
    void* userData
) {
    if (!userData) {
        return;
    }
    auto* self = static_cast<AmirrorBackend*>(userData);
    if (!self->alive_->load(std::memory_order_acquire)) {
        return;
    }
    const QString msg = (msgUtf8 && msgLen > 0)
        ? QString::fromUtf8(reinterpret_cast<const char*>(msgUtf8), static_cast<qsizetype>(msgLen))
        : QString();
    auto alive = self->alive_;
    QMetaObject::invokeMethod(
        self,
        [self, alive, eventKind, code, msg]() {
            if (!alive->load(std::memory_order_acquire)) {
                return;
            }
            self->handleStatusOnMainThread(eventKind, code, msg);
        },
        Qt::QueuedConnection
    );
}

void AmirrorBackend::enqueueVideoPacket(EncodedVideoPacket pkt) {
    {
        std::lock_guard<std::mutex> guard(pktMutex_);
        if (pktQueue_.size() >= kMaxPacketQueue && !pkt.isConfig) {
            return;
        }
        pktQueue_.push_back(std::move(pkt));
    }
    pktCv_.notify_one();
}

void AmirrorBackend::decodeLoop() {
    amirror_ff_decoder_t* dec = amirror_ff_decoder_create(AMIRROR_FF_CODEC_H264, 1);
    if (!dec) {
        auto alive = alive_;
        QMetaObject::invokeMethod(
            this,
            [this, alive]() {
                if (!alive->load(std::memory_order_acquire)) return;
                decoderStatus_ = QStringLiteral("Decoder error: FFmpeg initialization failed");
                emit decoderStatusChanged();
            },
            Qt::QueuedConnection
        );
        return;
    }
    QString lastBackend = QString::fromUtf8(amirror_ff_decoder_backend_name(dec));
    auto postBackend = [this, lastBackend]() mutable {
        auto alive = alive_;
        QMetaObject::invokeMethod(
            this,
            [this, alive, lastBackend]() {
                if (!alive->load(std::memory_order_acquire)) return;
                decoderStatus_ = QStringLiteral("Decoder: %1").arg(lastBackend);
                emit decoderStatusChanged();
            },
            Qt::QueuedConnection
        );
    };
    postBackend();

    while (!sessionStopRequested_.load(std::memory_order_acquire)) {
        EncodedVideoPacket pkt;
        {
            std::unique_lock<std::mutex> lock(pktMutex_);
            pktCv_.wait_for(lock, std::chrono::milliseconds(100), [this]() {
                return sessionStopRequested_.load(std::memory_order_acquire) || !pktQueue_.empty();
            });
            if (sessionStopRequested_.load(std::memory_order_acquire)) {
                break;
            }
            if (pktQueue_.empty()) {
                continue;
            }
            pkt = std::move(pktQueue_.front());
            pktQueue_.pop_front();
        }

        amirror_ff_frame_t frame{};
        const int32_t rc = amirror_ff_decoder_decode(
            dec,
            static_cast<amirror_ff_codec_t>(pkt.codec),
            pkt.bytes.data(),
            pkt.bytes.size(),
            pkt.ptsUs,
            pkt.isConfig ? 1 : 0,
            1,
            &frame
        );
        if (rc > 0) {
            amirror_ff_frame_release_dmabuf(&frame);
            const QString currentBackend = QString::fromUtf8(amirror_ff_decoder_backend_name(dec));
            if (currentBackend != lastBackend) {
                lastBackend = currentBackend;
                auto alive = alive_;
                QMetaObject::invokeMethod(
                    this,
                    [this, alive, currentBackend]() {
                        if (!alive->load(std::memory_order_acquire)) return;
                        decoderStatus_ = QStringLiteral("Decoder: %1").arg(currentBackend);
                        emit decoderStatusChanged();
                    },
                    Qt::QueuedConnection
                );
            }
            QImage img = copyDecodedBgraFrame(frame);
            if (!img.isNull()) {
                amirror_session_notify_frame_decoded(sessionId_);
                {
                    std::lock_guard<std::mutex> guard(latestFrameMutex_);
                    latestFrame_ = std::move(img);
                }
                if (!frameEmitPending_.exchange(true, std::memory_order_acq_rel)) {
                    auto alive = alive_;
                    QMetaObject::invokeMethod(
                        this,
                        [this, alive]() {
                            if (!alive->load(std::memory_order_acquire)) return;
                            frameEmitPending_.store(false, std::memory_order_release);
                            emit frameDecoded(latestDecodedFrame());
                        },
                        Qt::QueuedConnection
                    );
                }
            }
        } else if (rc < 0) {
            amirror_ff_frame_release_dmabuf(&frame);
            const QString err = QString::fromUtf8(amirror_ff_decoder_last_error(dec));
            auto alive = alive_;
            QMetaObject::invokeMethod(
                this,
                [this, alive, err]() {
                    if (!alive->load(std::memory_order_acquire)) return;
                    decoderStatus_ = QStringLiteral("Decoder error: %1").arg(err);
                    emit decoderStatusChanged();
                },
                Qt::QueuedConnection
            );
        } else {
            amirror_ff_frame_release_dmabuf(&frame);
        }
    }
    amirror_ff_decoder_destroy(dec);
}

void AmirrorBackend::handleStatusOnMainThread(uint32_t eventKind, int32_t, const QString& message) {
    switch (eventKind) {
        case AMIRROR_STATUS_CONNECTING:
            statusText_ = QStringLiteral("Connecting to Android device...");
            emit statusTextChanged();
            break;
        case AMIRROR_STATUS_CONNECTED:
            if (audioEnabled_ && sessionId_ > 0) {
                (void)audioHook_.start(sessionId_);
                emit pipeWireRunningChanged();
            }
            amirror_session_set_clipboard_privacy(sessionId_, clipboardModeToU32(clipboardSyncMode_), 0);
            statusText_ = QStringLiteral("Live mirroring active");
            emit statusTextChanged();
            break;
        case AMIRROR_STATUS_CLIPBOARD:
            if (evaluateClipboardPolicy(isWaylandSession(), windowFocused_, false, false, false)) {
                if (auto* cb = QApplication::clipboard()) {
                    lastLocalClip_ = message;
                    cb->setText(message);
                }
            }
            break;
        case AMIRROR_STATUS_DISCONNECTED:
        case AMIRROR_STATUS_NO_DATA:
        case AMIRROR_STATUS_UNDECODABLE:
        case AMIRROR_STATUS_TEARDOWN_ERROR: {
            if (sessionStopRequested_.load(std::memory_order_acquire)) {
                break;
            }
            const bool wasActive = mirrorActive_;
            stopMirrorThreads();
            emit pipeWireRunningChanged();
            mirrorActive_ = false;
            emit mirrorActiveChanged();
            emit frameCleared();
            statusText_ = message.isEmpty()
                ? QStringLiteral("Disconnected")
                : QStringLiteral("Session ended: %1").arg(message);
            emit statusTextChanged();
            if (wasActive) {
                emit notificationRequested(statusText_);
            }
            break;
        }
        case AMIRROR_STATUS_RECONNECTING:
            statusText_ = QStringLiteral("Reconnecting (%1)...").arg(message);
            emit statusTextChanged();
            break;
        default:
            if (!message.isEmpty()) {
                statusText_ = message;
                emit statusTextChanged();
            }
            break;
    }
}

void AmirrorBackend::stopMirrorThreads() {
    sessionStopRequested_.store(true, std::memory_order_release);
    pktCv_.notify_all();
    audioHook_.stop();
    if (sessionId_ > 0) {
        amirror_session_stop(sessionId_);
        amirror_set_video_callback(sessionId_, nullptr, nullptr);
        amirror_set_status_callback(sessionId_, nullptr, nullptr);
    }
    if (startThread_.joinable()) {
        startThread_.join();
    }
    if (decodeThread_.joinable()) {
        decodeThread_.join();
    }
    {
        std::lock_guard<std::mutex> guard(pktMutex_);
        pktQueue_.clear();
    }
    frameEmitPending_.store(false, std::memory_order_release);
}

QString AmirrorBackend::startMirrorRequested() {
    if (mirrorActive_) {
        stopMirroring();
        return QStringLiteral("Mirroring stopped");
    }
    if (!demoH264Path_.isEmpty()) {
        if (loadDemoH264(demoH264Path_)) {
            return statusText_;
        }
    }
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e || !e->online) {
        const QString msg = QStringLiteral("Select an online Android device first.");
        emit notificationRequested(msg);
        return msg;
    }
    if (!kernel_ || sessionId_ == 0) {
        const QString msg = QStringLiteral("Core kernel unavailable.");
        emit notificationRequested(msg);
        return msg;
    }
    const QString jarPath = findScrcpyServerJar();
    if (jarPath.isEmpty()) {
        const QString msg = QStringLiteral("scrcpy-server 5.0.1 jar not found — set AMIRROR_SCRCPY_SERVER_PATH.");
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
        return msg;
    }

    stopMirrorThreads();
    sessionStopRequested_.store(false, std::memory_order_release);

    int maxSize = 1920;
    int bitRate = 8000000;
    qualityPresetParams(&maxSize, &bitRate);
    // Honest wire boundary: stock scrcpy-server 5.0.1 carries no IS_SENSITIVE metadata,
    // so keep clipboard_autosync false until a verified ClipboardAgent is active.
    const QJsonObject cfg{
        {QStringLiteral("adb_path"), QStringLiteral("adb")},
        {QStringLiteral("port"), 5037},
        {QStringLiteral("serial"), e->serial},
        {QStringLiteral("server_jar_path"), jarPath},
        {QStringLiteral("video_codec"), QStringLiteral("h264")},
        {QStringLiteral("max_size"), maxSize},
        {QStringLiteral("max_fps"), qMax(1, targetFps_)},
        {QStringLiteral("video_bit_rate"), bitRate},
        {QStringLiteral("audio_enabled"), audioEnabled_},
        {QStringLiteral("clipboard_autosync"), false},
        {QStringLiteral("display_id"), 0},
        {QStringLiteral("stay_awake"), keepPhoneScreenAwake_},
        {QStringLiteral("auto_reconnect"), autoReconnect_},
    };
    const QByteArray cfgBytes = QJsonDocument(cfg).toJson(QJsonDocument::Compact);

    amirror_set_video_callback(sessionId_, &AmirrorBackend::onVideoPacketCallback, this);
    amirror_set_status_callback(sessionId_, &AmirrorBackend::onStatusCallback, this);

    decodeThread_ = std::thread([this]() { decodeLoop(); });

    const uint64_t sid = sessionId_;
    const bool audioOn = audioEnabled_;
    auto alive = alive_;
    startThread_ = std::thread([this, alive, sid, cfgBytes, audioOn]() {
        if (audioOn) {
            (void)audioHook_.start(sid);
        }
        const int32_t rc = amirror_session_start(
            sid,
            reinterpret_cast<const uint8_t*>(cfgBytes.constData()),
            static_cast<size_t>(cfgBytes.size())
        );
        if (rc != 0 && alive->load(std::memory_order_acquire)) {
            audioHook_.stop();
            QMetaObject::invokeMethod(
                this,
                [this, alive, rc]() {
                    if (!alive->load(std::memory_order_acquire)) return;
                    mirrorActive_ = false;
                    emit mirrorActiveChanged();
                    emit pipeWireRunningChanged();
                    statusText_ = QStringLiteral("Session start failed (rc=%1)").arg(rc);
                    emit statusTextChanged();
                    emit notificationRequested(statusText_);
                },
                Qt::QueuedConnection
            );
        }
    });

    mirrorActive_ = true;
    statusText_ = QStringLiteral("Starting live mirroring session...");
    emit mirrorActiveChanged();
    emit statusTextChanged();
    return statusText_;
}

void AmirrorBackend::stopMirroring() {
    stopMirrorThreads();
    mirrorActive_ = false;
    statusText_ = QStringLiteral("Mirroring stopped");
    emit mirrorActiveChanged();
    emit pipeWireRunningChanged();
    emit frameCleared();
    emit statusTextChanged();
    emit notificationRequested(QStringLiteral("Mirroring stopped."));
}

void AmirrorBackend::sendText(const QString& text) {
    if (text.isEmpty()) {
        return;
    }
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e || !e->online) {
        emit notificationRequested(QStringLiteral("Select an online device to send text."));
        return;
    }
    const QByteArray utf8 = text.toUtf8();
    if (mirrorActive_ && demoH264Path_.isEmpty() && sessionId_ > 0) {
        const int32_t rc = amirror_session_inject_text(
            sessionId_,
            reinterpret_cast<const uint8_t*>(utf8.constData()),
            static_cast<size_t>(utf8.size())
        );
        emit notificationRequested(rc == 0
            ? QStringLiteral("Sent text to Android.")
            : QStringLiteral("Send Text failed (rc=%1).").arg(rc));
        return;
    }
    const QString jarPath = findScrcpyServerJar();
    if (jarPath.isEmpty()) {
        emit notificationRequested(QStringLiteral("Start mirroring or set AMIRROR_SCRCPY_SERVER_PATH to send text."));
        return;
    }
    auto owner = kernel_;
    auto alive = alive_;
    const QString serial = e->serial;
    std::thread([this, owner, alive, serial, jarPath, text]() {
        const QJsonObject cmd{
            {QStringLiteral("op"), QStringLiteral("send_clipboard_text")},
            {QStringLiteral("adb_path"), QStringLiteral("adb")},
            {QStringLiteral("port"), 5037},
            {QStringLiteral("serial"), serial},
            {QStringLiteral("server_jar_path"), jarPath},
            {QStringLiteral("text"), text},
            {QStringLiteral("paste"), true},
        };
        const auto resp = QJsonDocument::fromJson(
            dispatchWithOwner(owner, QJsonDocument(cmd).toJson(QJsonDocument::Compact))
        ).object();
        const bool ok = resp.value(QStringLiteral("ok")).toBool(false);
        const QString err = resp.value(QStringLiteral("error")).toString(QStringLiteral("Send Text failed"));
        if (!alive->load(std::memory_order_acquire)) return;
        QMetaObject::invokeMethod(
            this,
            [this, alive, ok, err]() {
                if (!alive->load(std::memory_order_acquire)) return;
                emit notificationRequested(ok
                    ? QStringLiteral("Sent text to Android.")
                    : QStringLiteral("Send Text failed: %1").arg(err));
            },
            Qt::QueuedConnection
        );
    }).detach();
}

void AmirrorBackend::transferFile(const QString& localPathOrUrl) {
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e || !e->online) {
        emit notificationRequested(QStringLiteral("Select an online device to transfer files."));
        return;
    }
    const QUrl maybeUrl(localPathOrUrl);
    const QString localPath = maybeUrl.isLocalFile() ? maybeUrl.toLocalFile() : localPathOrUrl;
    const QFileInfo fi(localPath);
    const QString fileName = fi.fileName();
    if (!fi.exists() || !fi.isFile() || fileName.isEmpty() || fileName.contains(QLatin1Char('/')) ||
        fileName == QStringLiteral(".") || fileName == QStringLiteral("..")) {
        emit notificationRequested(QStringLiteral("Invalid local file selected."));
        return;
    }
    const QString remote = QStringLiteral("/sdcard/Download/%1").arg(fileName);
    const QString serial = e->serial;
    auto owner = kernel_;
    auto alive = alive_;
    emit notificationRequested(QStringLiteral("Transferring file via ADB..."));
    std::thread([this, owner, alive, serial, localPath, remote]() {
        const QJsonObject cmd{
            {QStringLiteral("op"), QStringLiteral("adb_exec")},
            {QStringLiteral("adb_path"), QStringLiteral("adb")},
            {QStringLiteral("args"), QJsonArray{QStringLiteral("-s"), serial, QStringLiteral("push"), localPath, remote}},
            {QStringLiteral("timeout_ms"), 60000},
        };
        QString err;
        const bool ok = AmirrorBackend::parseAdbExecResponse(
            dispatchWithOwner(owner, QJsonDocument(cmd).toJson(QJsonDocument::Compact)),
            nullptr,
            &err
        );
        if (!alive->load(std::memory_order_acquire)) return;
        QMetaObject::invokeMethod(
            this,
            [this, alive, ok, remote, err]() {
                if (!alive->load(std::memory_order_acquire)) return;
                emit notificationRequested(ok
                    ? QStringLiteral("Transferred to %1").arg(remote)
                    : QStringLiteral("Transfer failed: %1").arg(err));
            },
            Qt::QueuedConnection
        );
    }).detach();
}

void AmirrorBackend::sendPointerInput(int action, int frameW, int frameH, double nx, double ny) {
    if (sessionId_ == 0 || frameW <= 0 || frameH <= 0) {
        return;
    }
    amirror_input_event_t evt{};
    evt.session_id = sessionId_;
    evt.kind = AMIRROR_INPUT_TOUCH;
    evt.action = static_cast<uint32_t>(action);
    evt.arg0 = frameW;
    evt.arg1 = frameH;
    evt.x = nx;
    evt.y = ny;
    (void)amirror_send_input(&evt);
}

void AmirrorBackend::sendScrollInput(int frameW, int frameH, double dx, double dy) {
    if (sessionId_ == 0 || frameW <= 0 || frameH <= 0) {
        return;
    }
    amirror_input_event_t evt{};
    evt.session_id = sessionId_;
    evt.kind = AMIRROR_INPUT_SCROLL;
    evt.action = 0;
    evt.arg0 = frameW;
    evt.arg1 = frameH;
    evt.x = dx;
    evt.y = dy;
    (void)amirror_send_input(&evt);
}

void AmirrorBackend::sendDisplayAction(int action) {
    if (sessionId_ == 0) {
        return;
    }
    amirror_input_event_t evt{};
    evt.session_id = sessionId_;
    evt.kind = AMIRROR_INPUT_DISPLAY_ACTION;
    evt.action = static_cast<uint32_t>(action);
    (void)amirror_send_input(&evt);
}

void AmirrorBackend::sendKeyInput(int action, int androidKeycode, int metaState) {
    if (sessionId_ == 0) {
        return;
    }
    amirror_input_event_t evt{};
    evt.session_id = sessionId_;
    evt.kind = AMIRROR_INPUT_KEYCODE;
    evt.action = static_cast<uint32_t>(action);
    evt.arg0 = androidKeycode;
    evt.arg1 = metaState;
    (void)amirror_send_input(&evt);
}

bool AmirrorBackend::loadDemoH264(const QString& path) {
    QFile f(path);
    if (!f.open(QIODevice::ReadOnly)) {
        statusText_ = QStringLiteral("Failed to read H.264 fixture: %1").arg(path);
        emit statusTextChanged();
        return false;
    }
    const QByteArray bytes = f.readAll();
    amirror_ff_decoder_t* dec = amirror_ff_decoder_create(AMIRROR_FF_CODEC_H264, 1);
    if (!dec) {
        statusText_ = QStringLiteral("FFmpeg decoder unavailable");
        emit statusTextChanged();
        return false;
    }
    amirror_ff_frame_t frame{};
    int32_t rc = amirror_ff_decoder_decode(
        dec,
        AMIRROR_FF_CODEC_H264,
        reinterpret_cast<const uint8_t*>(bytes.constData()),
        static_cast<size_t>(bytes.size()),
        0,
        0,
        1,
        &frame
    );
    if (rc == 0) {
        amirror_ff_frame_release_dmabuf(&frame);
        rc = amirror_ff_decoder_flush(dec, 1, &frame);
    }
    const QString backend = QString::fromUtf8(amirror_ff_decoder_backend_name(dec));
    QImage img;
    if (rc > 0) {
        img = copyDecodedBgraFrame(frame);
    }
    amirror_ff_frame_release_dmabuf(&frame);
    amirror_ff_decoder_destroy(dec);

    if (img.isNull()) {
        statusText_ = QStringLiteral("Failed to decode H.264 fixture: %1").arg(path);
        emit statusTextChanged();
        return false;
    }
    demoH264Path_ = path;
    {
        std::lock_guard<std::mutex> guard(latestFrameMutex_);
        latestFrame_ = img;
    }
    mirrorActive_ = true;
    decoderStatus_ = QStringLiteral("Decoded %1×%2 H.264 via %3").arg(img.width()).arg(img.height()).arg(backend);
    statusText_ = QStringLiteral("Real H.264 frame decoded (%1×%2, %3)").arg(img.width()).arg(img.height()).arg(backend);
    emit mirrorActiveChanged();
    emit decoderStatusChanged();
    emit statusTextChanged();
    emit frameDecoded(img);
    return true;
}

QImage AmirrorBackend::latestDecodedFrame() const {
    std::lock_guard<std::mutex> guard(latestFrameMutex_);
    return latestFrame_.copy();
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

int32_t AmirrorBackend::startAudioHookForTest() {
    return audioHook_.start(sessionId_);
}

void AmirrorBackend::stopAudioHookForTest() {
    audioHook_.stop();
}

}  // namespace amirror::kde

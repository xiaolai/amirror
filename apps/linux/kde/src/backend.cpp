#include "backend.hpp"

#include "amirror_media.h"
#include "amirror_protocol.hpp"
#include "ffmpeg_decode.h"
#include "input_map.hpp"
#include "spina_kernel.h"
#include "spina_tokens.generated.hpp"

#include <QApplication>
#include <QBuffer>
#include <QByteArray>
#include <QClipboard>
#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <atomic>
#include <QHash>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocale>
#include <QMetaObject>
#include <QMimeData>
#include <QPointer>
#include <QRegularExpression>
#include <QStandardPaths>
#include <QSysInfo>
#include <QSystemTrayIcon>
#include <QThread>
#include <QTimer>
#include <QUrl>
#include <cstring>

namespace amirror::kde {

namespace {

constexpr size_t kMaxPacketQueue = 32;
std::atomic<uint64_t> gCaptureSeq{1};

QString uniqueCapturePath(const QString& dirPath, const QString& ext) {
    const QString ts = QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd-HHmmss-zzz"));
    for (;;) {
        const uint64_t seq = gCaptureSeq.fetch_add(1, std::memory_order_relaxed);
        const QString candidate = dirPath + QStringLiteral("/aMirror-%1-%2.%3").arg(ts).arg(seq).arg(ext);
        if (!QFileInfo::exists(candidate)) {
            return candidate;
        }
    }
}

QByteArray takeBuf(SpinaBuf buf) {
    QByteArray out;
    if (buf.ptr && buf.len > 0) {
        out = QByteArray(reinterpret_cast<const char*>(buf.ptr), static_cast<qsizetype>(buf.len));
    }
    spina_buf_free(buf);
    return out;
}

QByteArray dispatchWithOwner(const std::shared_ptr<KernelOwner>& owner, const QByteArray& json) {
    if (!owner) return {};
    std::shared_lock<std::shared_mutex> guard(owner->opLock);
    if (!owner->handle) return {};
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

struct RecordingOutcome {
    uint64_t lastFinalizedId = 0;
    bool active = false;
    QString message;
};

RecordingOutcome readRecordingOutcomeViaCore(const std::shared_ptr<KernelOwner>& owner, uint64_t sid) {
    RecordingOutcome out;
    if (!owner || sid == 0) return out;
    const QByteArray payload = dispatchWithOwner(owner, QJsonDocument(QJsonObject{
        {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kRecordingStatus)},
        {QStringLiteral("session_id"), static_cast<qint64>(sid)},
    }).toJson(QJsonDocument::Compact));
    const auto obj = QJsonDocument::fromJson(payload).object();
    out.lastFinalizedId = static_cast<uint64_t>(obj.value(QStringLiteral("last_finalized_id")).toDouble(0));
    out.active = obj.value(QStringLiteral("active")).toBool(false);
    const int ev = obj.value(QStringLiteral("last_event")).toInt(-1);
    const QString msg = obj.value(QStringLiteral("last_message")).toString();
    if (ev == AMIRROR_STATUS_RECORDING_SAVED || ev == AMIRROR_STATUS_RECORDING_PARTIAL || ev == AMIRROR_STATUS_RECORDING_CORRUPT) {
        const QString prefix = ev == AMIRROR_STATUS_RECORDING_SAVED
            ? QStringLiteral("Saved recording")
            : (ev == AMIRROR_STATUS_RECORDING_PARTIAL ? QStringLiteral("Partial recording") : QStringLiteral("Recording corrupt"));
        out.message = msg.isEmpty() ? prefix : QStringLiteral("%1: %2").arg(prefix, msg);
    }
    return out;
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

bool isZhLocale() {
    return QLocale::system().name().startsWith(QLatin1String("zh"), Qt::CaseInsensitive);
}

bool isWaylandSession() {
    if (!qEnvironmentVariableIsEmpty("WAYLAND_DISPLAY")) {
        return true;
    }
    return qEnvironmentVariable("XDG_SESSION_TYPE").compare(QStringLiteral("wayland"), Qt::CaseInsensitive) == 0;
}

WifiAdbConnectStatus wifiConnectStatusFromString(const QString& s) {
    if (s == QStringLiteral("connected")) {
        return WifiAdbConnectStatus::Connected;
    }
    if (s == QStringLiteral("unauthorized")) {
        return WifiAdbConnectStatus::Unauthorized;
    }
    return WifiAdbConnectStatus::Failed;
}

QJsonObject dispatchJsonObject(const std::shared_ptr<KernelOwner>& owner, const QJsonObject& cmd) {
    const QByteArray raw = dispatchWithOwner(owner, QJsonDocument(cmd).toJson(QJsonDocument::Compact));
    const auto doc = QJsonDocument::fromJson(raw);
    return doc.isObject() ? doc.object() : QJsonObject{};
}

QVector<DeviceEntry> rowsFromProtocolJson(const QJsonArray& devices) {
    QVector<DeviceEntry> out;
    out.reserve(devices.size());
    for (const auto& item : devices) {
        if (!item.isObject()) {
            continue;
        }
        const QJsonObject obj = item.toObject();
        const QString serial = obj.value(QStringLiteral("serial")).toString();
        if (serial.isEmpty()) {
            continue;
        }
        int batteryLevel = -1;
        bool batteryCharging = false;
        const auto batVal = obj.value(QStringLiteral("battery"));
        if (batVal.isObject()) {
            const auto batObj = batVal.toObject();
            const auto lvlVal = batObj.value(QStringLiteral("level"));
            if (lvlVal.isDouble()) {
                const int lvl = lvlVal.toInt(-1);
                if (lvl >= 0 && lvl <= 100) {
                    batteryLevel = lvl;
                    batteryCharging = batObj.value(QStringLiteral("charging")).toBool(false);
                }
            }
        }
        out.push_back(DeviceEntry{
            .serial = serial,
            .hardwareSerial = obj.value(QStringLiteral("hardware_serial")).toString(),
            .displayName = obj.value(QStringLiteral("display_name")).toString(serial),
            .transportLabel = obj.value(QStringLiteral("transport_label")).toString(QStringLiteral("Offline")),
            .online = obj.value(QStringLiteral("online")).toBool(false),
            .resolution = obj.value(QStringLiteral("resolution")).toString(QStringLiteral("offline")),
            .batteryLevel = batteryLevel,
            .batteryCharging = batteryCharging,
        });
    }
    return out;
}

QVector<DeviceEntry> dispatchAdbParseDevices(
    const std::shared_ptr<KernelOwner>& owner,
    const QString& stdoutText
) {
    const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{
        {QStringLiteral("op"), QStringLiteral("adb_parse_devices")},
        {QStringLiteral("stdout"), stdoutText},
    });
    if (!resp.value(QStringLiteral("ok")).toBool(false)) {
        return {};
    }
    return rowsFromProtocolJson(resp.value(QStringLiteral("devices")).toArray());
}

bool dispatchAdbDevicesList(
    const std::shared_ptr<KernelOwner>& owner,
    const QString& adbPath,
    int timeoutMs,
    bool enrichBattery,
    bool enrichSerial,
    QVector<DeviceEntry>* outRows,
    QString* outError
) {
    if (outRows) outRows->clear();
    if (outError) outError->clear();
    const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{
        {QStringLiteral("op"), QStringLiteral("adb_devices_list")},
        {QStringLiteral("adb_path"), adbPath},
        {QStringLiteral("port"), 5037},
        {QStringLiteral("timeout_ms"), timeoutMs},
        {QStringLiteral("enrich_battery"), enrichBattery},
        {QStringLiteral("enrich_serial"), enrichSerial},
    });
    if (!resp.value(QStringLiteral("ok")).toBool(false)) {
        if (outError) {
            const QString stderrText = resp.value(QStringLiteral("stderr")).toString().trimmed();
            const int exitCode = resp.value(QStringLiteral("exit_code")).toInt(-1);
            *outError = stderrText.isEmpty()
                ? QStringLiteral("adb devices exited with status %1").arg(exitCode)
                : stderrText;
        }
        return false;
    }
    if (outRows) {
        *outRows = rowsFromProtocolJson(resp.value(QStringLiteral("devices")).toArray());
    }
    return true;
}

BatteryStatus dispatchAdbParseBattery(
    const std::shared_ptr<KernelOwner>& owner,
    const QString& stdoutText
) {
    const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{
        {QStringLiteral("op"), QStringLiteral("adb_parse_battery")},
        {QStringLiteral("stdout"), stdoutText},
    });
    if (!resp.value(QStringLiteral("ok")).toBool(false)) {
        return {};
    }
    const auto lvlVal = resp.value(QStringLiteral("level"));
    if (!lvlVal.isDouble()) {
        return {};
    }
    const int lvl = lvlVal.toInt(-1);
    if (lvl < 0 || lvl > 100) {
        return {};
    }
    return BatteryStatus{true, lvl, resp.value(QStringLiteral("charging")).toBool(false)};
}

bool expectOk(const QJsonObject& resp, const char* fallback, QString* outError) {
    if (resp.value(QStringLiteral("ok")).toBool(false)) return true;
    if (outError) *outError = resp.value(QStringLiteral("error")).toString(QString::fromLatin1(fallback));
    return false;
}

bool dispatchAdbValidateWifiEndpoint(const std::shared_ptr<KernelOwner>& owner, const QString& input, int defaultPort, QString* outEndpoint, QString* outError) {
    if (outEndpoint) outEndpoint->clear();
    if (outError) outError->clear();
    const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{{QStringLiteral("op"), QStringLiteral("adb_validate_wifi_endpoint")}, {QStringLiteral("input"), input}, {QStringLiteral("default_port"), defaultPort}});
    if (!expectOk(resp, "Invalid Wi-Fi ADB endpoint.", outError)) return false;
    if (outEndpoint) *outEndpoint = resp.value(QStringLiteral("endpoint")).toString();
    return true;
}

bool dispatchAdbValidatePairingCode(const std::shared_ptr<KernelOwner>& owner, const QString& input, QString* outCode, QString* outError) {
    if (outCode) outCode->clear();
    if (outError) outError->clear();
    const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{{QStringLiteral("op"), QStringLiteral("adb_validate_pairing_code")}, {QStringLiteral("input"), input}});
    if (!expectOk(resp, "Invalid pairing code.", outError)) return false;
    if (outCode) *outCode = resp.value(QStringLiteral("code")).toString();
    return true;
}

bool dispatchAdbWifiConnect(const std::shared_ptr<KernelOwner>& owner, const QString& adbPath, const QString& endpoint, int defaultPort, WifiAdbConnectStatus* outStatus, QString* outEndpoint, QString* outMessage) {
    const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{{QStringLiteral("op"), QStringLiteral("adb_wifi_connect")}, {QStringLiteral("adb_path"), adbPath}, {QStringLiteral("port"), 5037}, {QStringLiteral("endpoint"), endpoint}, {QStringLiteral("default_port"), defaultPort}, {QStringLiteral("timeout_ms"), 10000}});
    if (resp.isEmpty()) {
        if (outStatus) *outStatus = WifiAdbConnectStatus::Failed;
        if (outEndpoint) *outEndpoint = endpoint;
        if (outMessage) *outMessage = QStringLiteral("Core library unavailable.");
        return false;
    }
    if (outStatus) *outStatus = wifiConnectStatusFromString(resp.value(QStringLiteral("status")).toString());
    if (outEndpoint) *outEndpoint = resp.value(QStringLiteral("endpoint")).toString(endpoint);
    if (outMessage) *outMessage = resp.value(QStringLiteral("message")).toString(QStringLiteral("adb connect failed."));
    return true;
}

bool dispatchAdbWifiPair(const std::shared_ptr<KernelOwner>& owner, const QString& adbPath, const QString& endpoint, const QString& code, QString* outMessage) {
    const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{{QStringLiteral("op"), QStringLiteral("adb_wifi_pair")}, {QStringLiteral("adb_path"), adbPath}, {QStringLiteral("port"), 5037}, {QStringLiteral("endpoint"), endpoint}, {QStringLiteral("code"), code}, {QStringLiteral("timeout_ms"), 15000}});
    const bool ok = resp.value(QStringLiteral("ok")).toBool(false);
    if (outMessage) *outMessage = resp.value(QStringLiteral("message")).toString(ok ? QStringLiteral("Paired with %1.").arg(endpoint) : QStringLiteral("adb pair failed."));
    return ok;
}

bool dispatchPrefsGet(const std::shared_ptr<KernelOwner>& owner, QJsonObject* outGlobal, QJsonObject* outProfiles, QString* outError) {
    if (outGlobal) *outGlobal = {};
    if (outProfiles) *outProfiles = {};
    if (outError) outError->clear();
    const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{{QStringLiteral("op"), QStringLiteral("prefs_get")}});
    if (!expectOk(resp, "prefs_get failed", outError)) return false;
    if (outGlobal) *outGlobal = resp.value(QStringLiteral("global")).toObject();
    if (outProfiles) *outProfiles = resp.value(QStringLiteral("profiles")).toObject();
    return true;
}

bool dispatchPrefsSet(const std::shared_ptr<KernelOwner>& owner, const QJsonObject* globalObj, const QString& serial, const QJsonObject* profileObj, QString* outError) {
    if (outError) outError->clear();
    QJsonObject cmd{{QStringLiteral("op"), QStringLiteral("prefs_set")}};
    if (globalObj) cmd.insert(QStringLiteral("global"), *globalObj);
    if (!serial.isEmpty() && profileObj) { cmd.insert(QStringLiteral("serial"), serial); cmd.insert(QStringLiteral("profile"), *profileObj); }
    return expectOk(dispatchJsonObject(owner, cmd), "prefs_set failed", outError);
}

}  // namespace

KernelOwner::~KernelOwner() {
    std::unique_lock<std::shared_mutex> guard(opLock);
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

QJsonObject AmirrorBackend::defaultProfileJson() const {
    return QJsonObject{
        {QStringLiteral("mirror_video_quality"), defaultVideoQuality_},
        {QStringLiteral("mirror_fps"), defaultTargetFps_},
        {QStringLiteral("mirror_audio_enabled"), defaultAudioEnabled_},
        {QStringLiteral("mirror_display_id"), -1},
        {QStringLiteral("mirror_auto_reconnect"), defaultAutoReconnect_},
        {QStringLiteral("mirror_clipboard_sync_mode"), defaultClipboardSyncMode_},
        {QStringLiteral("mirror_keep_phone_screen_awake"), defaultKeepPhoneScreenAwake_},
        {QStringLiteral("mirror_direct_hid_mode"), false},
        {QStringLiteral("mirror_window_zoom"), QJsonValue::Null},
    };
}

void AmirrorBackend::migrateLegacyLinuxPrefsIfNeeded() {
    if (!kernel_ || profilePath_.isEmpty()) return;
    const QString legacyPath = QFileInfo(profilePath_).dir().filePath(QStringLiteral("linux-prefs.json"));
    if (!QFileInfo::exists(legacyPath)) return;
    QFile rf(legacyPath);
    if (!rf.open(QIODevice::ReadOnly)) return;
    const auto doc = QJsonDocument::fromJson(rf.readAll());
    rf.close();
    if (!doc.isObject()) return;  // Leave corrupt sidecar untouched.
    const QJsonObject resp = dispatchJsonObject(kernel_, QJsonObject{
        {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kPrefsMigrateLegacy)},
        {QStringLiteral("legacy_linux"), doc.object()},
    });
    if (resp.value(QStringLiteral("ok")).toBool(false)) {
        QFile::remove(legacyPath);
    }
}

bool AmirrorBackend::saveGlobalPrefs() {
    if (!kernel_) {
        return false;
    }
    QJsonObject globalObj;
    if (!prefsGetViaCore(&globalObj, nullptr, nullptr)) {
        return false;
    }
    globalObj.insert(QStringLiteral("keep_running_in_tray"), keepRunningInTray_);
    if (!lastWifiAdbEndpoint_.isEmpty()) {
        globalObj.insert(QStringLiteral("last_wifi_adb_endpoint"), lastWifiAdbEndpoint_);
    }
    return prefsSetViaCore(&globalObj, QString(), nullptr, nullptr);
}

void AmirrorBackend::loadGlobalPrefs() {
    if (!kernel_) {
        return;
    }
    QJsonObject globalObj;
    if (!prefsGetViaCore(&globalObj, nullptr, nullptr)) {
        return;
    }
    if (globalObj.value(QStringLiteral("keep_running_in_tray")).isBool()) {
        keepRunningInTray_ = globalObj.value(QStringLiteral("keep_running_in_tray")).toBool(keepRunningInTray_);
    }
    if (globalObj.value(QStringLiteral("last_wifi_adb_endpoint")).isString()) {
        lastWifiAdbEndpoint_ = globalObj.value(QStringLiteral("last_wifi_adb_endpoint")).toString();
    }
}

QByteArray AmirrorBackend::encodeImageToPng(const QImage& img, QString* outError) {
    if (img.isNull() || img.width() <= 0 || img.height() <= 0) {
        if (outError) *outError = QStringLiteral("Copy an image to the clipboard first.");
        return {};
    }
    QByteArray bytes;
    QBuffer buf(&bytes);
    if (!buf.open(QIODevice::WriteOnly) || !img.save(&buf, "PNG")) {
        if (outError) *outError = QStringLiteral("Could not convert clipboard image to PNG.");
        return {};
    }
    buf.close();
    return bytes;
}

QString AmirrorBackend::locateAdbExecutable() {
    const QString fromPath = QStandardPaths::findExecutable(QStringLiteral("adb"));
    if (!fromPath.isEmpty()) {
        return fromPath;
    }
    QStringList candidates = {
        QStringLiteral("/usr/bin/adb"),
        QStringLiteral("/usr/local/bin/adb"),
    };
    const QString home = qEnvironmentVariable("ANDROID_HOME");
    if (!home.isEmpty()) {
        candidates.append(QDir(home).filePath(QStringLiteral("platform-tools/adb")));
    }
    const QString sdkRoot = qEnvironmentVariable("ANDROID_SDK_ROOT");
    if (!sdkRoot.isEmpty()) {
        candidates.append(QDir(sdkRoot).filePath(QStringLiteral("platform-tools/adb")));
    }
    for (const auto& path : candidates) {
        const QFileInfo fi(path);
        if (fi.exists() && fi.isFile() && fi.isExecutable()) {
            return fi.absoluteFilePath();
        }
    }
    return {};
}

QString AmirrorBackend::findImageClipboardHelperApk() {
    const auto isSafeFile = [](const QString& p) -> bool {
        if (p.isEmpty()) return false;
        for (QChar ch : p) {
            if (ch.unicode() < 0x20 || ch.unicode() == 0x7f) return false;
        }
        const QFileInfo fi(p);
        return fi.isAbsolute() && fi.exists() && fi.isFile();
    };
    for (const char* var : {"AMIRROR_APK_PATH", "AMIRROR_IMAGE_CLIPBOARD_HELPER_PATH"}) {
        const QString envPath = qEnvironmentVariable(var);
        if (isSafeFile(envPath)) return QFileInfo(envPath).absoluteFilePath();
    }
    const QString exeDir = QCoreApplication::applicationDirPath();
    const QStringList candidates = {
        QDir(exeDir).filePath(QStringLiteral("amirror.apk")),
        QDir(exeDir).filePath(QStringLiteral("../share/amirror/amirror.apk")),
        QStringLiteral("/usr/share/amirror/amirror.apk"),
        QStringLiteral("/usr/local/share/amirror/amirror.apk"),
    };
    for (const auto& path : candidates) {
        if (isSafeFile(path)) {
            return QFileInfo(path).absoluteFilePath();
        }
    }
    return {};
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
      profilePath_(profilePathOverride.isEmpty() ? defaultProfilePath() : profilePathOverride),
      decoderStatus_(trKey(QStringLiteral("decoder_ready_ffmpeg9"))) {
    coreReady_ = openKernel(profilePath_);
    if (coreReady_) {
        migrateLegacyLinuxPrefsIfNeeded();
        loadGlobalPrefs();
        if (!demoMode_) {
            startDeviceTracking();
        } else {
            refreshDevices();
        }
    } else {
        statusText_ = QStringLiteral("Core kernel failed to initialize");
        if (demoMode_) {
            refreshDevices();
        }
    }
}

AmirrorBackend::~AmirrorBackend() {
    alive_->store(false, std::memory_order_release);
    stopDeviceTracking();
    if (sessionId_ > 0) {
        amirror_set_effect_wakeup(sessionId_, nullptr, nullptr);
    }
    stopMirrorThreads(/*asyncTeardown=*/false);
    if (activeWorker_) {
        activeWorker_->wait();
        delete activeWorker_;
        activeWorker_ = nullptr;
    }
    joinAllBgThreads();
    audioHook_.stop();
    if (sessionId_ > 0) {
        amirror_set_video_callback(sessionId_, nullptr, nullptr);
        amirror_set_status_callback(sessionId_, nullptr, nullptr);
    }
    activeCbTag_.reset();
    closeKernel();
}

void AmirrorBackend::spawnTrackedThread(std::function<void()> worker) {
    // Reap only already-finished workers so in-flight uploads never block the GUI thread.
    auto done = std::make_shared<std::atomic<bool>>(false);
    std::thread tracked([fn = std::move(worker), done]() mutable {
        struct DoneGuard {
            std::shared_ptr<std::atomic<bool>> flag;
            ~DoneGuard() { flag->store(true, std::memory_order_release); }
        } guard{done};
        if (fn) {
            fn();
        }
    });
    std::vector<std::thread> finished;
    {
        std::lock_guard<std::mutex> guard(bgMutex_);
        auto it = bgThreads_.begin();
        while (it != bgThreads_.end()) {
            if (it->done->load(std::memory_order_acquire)) {
                finished.push_back(std::move(it->thread));
                it = bgThreads_.erase(it);
            } else {
                ++it;
            }
        }
        bgThreads_.push_back(BgTask{std::move(done), std::move(tracked)});
    }
    for (auto& t : finished) {
        if (t.joinable()) {
            t.join();
        }
    }
}

void AmirrorBackend::joinAllBgThreads() {
    std::vector<BgTask> pending;
    {
        std::lock_guard<std::mutex> guard(bgMutex_);
        pending = std::move(bgThreads_);
        bgThreads_.clear();
    }
    for (auto& task : pending) {
        if (task.thread.joinable()) {
            task.thread.join();
        }
    }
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
    static_assert(amirror::protocol::kSchemaVersion == 1u && amirror::protocol::dirty_mask::kAll == 0x1FFULL);
    sessionId_ = static_cast<uint64_t>(obj.value(QStringLiteral("session_id")).toDouble(0));
    const auto defs = obj.value(QStringLiteral("defaults")).toObject();
    if (defs.contains(QStringLiteral("mirror_video_quality"))) {
        defaultVideoQuality_ = defs.value(QStringLiteral("mirror_video_quality")).toString(defaultVideoQuality_);
        videoQuality_ = defaultVideoQuality_;
    }
    if (defs.contains(QStringLiteral("mirror_fps"))) {
        defaultTargetFps_ = defs.value(QStringLiteral("mirror_fps")).toInt(defaultTargetFps_);
        targetFps_ = defaultTargetFps_;
    }
    if (defs.contains(QStringLiteral("mirror_audio_enabled"))) {
        defaultAudioEnabled_ = defs.value(QStringLiteral("mirror_audio_enabled")).toBool(defaultAudioEnabled_);
        audioEnabled_ = defaultAudioEnabled_;
    }
    if (defs.contains(QStringLiteral("mirror_auto_reconnect"))) {
        defaultAutoReconnect_ = defs.value(QStringLiteral("mirror_auto_reconnect")).toBool(defaultAutoReconnect_);
        autoReconnect_ = defaultAutoReconnect_;
    }
    if (defs.contains(QStringLiteral("mirror_keep_phone_screen_awake"))) {
        defaultKeepPhoneScreenAwake_ = defs.value(QStringLiteral("mirror_keep_phone_screen_awake")).toBool(defaultKeepPhoneScreenAwake_);
        keepPhoneScreenAwake_ = defaultKeepPhoneScreenAwake_;
    }
    if (defs.contains(QStringLiteral("mirror_clipboard_sync_mode"))) {
        defaultClipboardSyncMode_ = defs.value(QStringLiteral("mirror_clipboard_sync_mode")).toString(defaultClipboardSyncMode_);
        clipboardSyncMode_ = defaultClipboardSyncMode_;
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

QVector<DeviceEntry> AmirrorBackend::parseAdbDevicesViaCore(const QString& stdoutText) const {
    return dispatchAdbParseDevices(kernel_, stdoutText);
}

bool AmirrorBackend::listAdbDevicesViaCore(
    const QString& adbPath,
    int timeoutMs,
    bool enrichBattery,
    bool enrichSerial,
    QVector<DeviceEntry>* outRows,
    QString* outError
) const {
    if (!kernel_) {
        if (outError) *outError = QStringLiteral("Core library unavailable.");
        return false;
    }
    return dispatchAdbDevicesList(kernel_, adbPath, timeoutMs, enrichBattery, enrichSerial, outRows, outError);
}

BatteryStatus AmirrorBackend::parseBatteryViaCore(const QString& stdoutText) const {
    return dispatchAdbParseBattery(kernel_, stdoutText);
}

bool AmirrorBackend::validateWifiEndpointViaCore(
    const QString& input,
    int defaultPort,
    QString* outEndpoint,
    QString* outError
) const {
    if (!kernel_) {
        if (outError) *outError = QStringLiteral("Core library unavailable.");
        return false;
    }
    return dispatchAdbValidateWifiEndpoint(kernel_, input, defaultPort, outEndpoint, outError);
}

bool AmirrorBackend::validatePairingCodeViaCore(
    const QString& input,
    QString* outCode,
    QString* outError
) const {
    if (!kernel_) {
        if (outError) *outError = QStringLiteral("Core library unavailable.");
        return false;
    }
    return dispatchAdbValidatePairingCode(kernel_, input, outCode, outError);
}

bool AmirrorBackend::wifiConnectViaCore(
    const QString& adbPath,
    const QString& hostInput,
    int defaultPort,
    WifiAdbConnectStatus* outStatus,
    QString* outEndpoint,
    QString* outMessage
) const {
    if (!kernel_) {
        if (outStatus) *outStatus = WifiAdbConnectStatus::Failed;
        if (outEndpoint) outEndpoint->clear();
        if (outMessage) *outMessage = QStringLiteral("Core library unavailable.");
        return false;
    }
    QString endpoint;
    QString valErr;
    if (!validateWifiEndpointViaCore(hostInput, defaultPort, &endpoint, &valErr)) {
        if (outStatus) *outStatus = WifiAdbConnectStatus::Failed;
        if (outEndpoint) outEndpoint->clear();
        if (outMessage) *outMessage = valErr;
        return false;
    }
    return dispatchAdbWifiConnect(kernel_, adbPath, endpoint, defaultPort, outStatus, outEndpoint, outMessage);
}

bool AmirrorBackend::wifiPairViaCore(
    const QString& adbPath,
    const QString& pairEndpointInput,
    const QString& pairingCodeInput,
    QString* outMessage
) const {
    if (!kernel_) {
        if (outMessage) *outMessage = QStringLiteral("Core library unavailable.");
        return false;
    }
    QString endpoint;
    QString code;
    QString err;
    if (!validateWifiEndpointViaCore(pairEndpointInput, 0, &endpoint, &err) ||
        !validatePairingCodeViaCore(pairingCodeInput, &code, &err)) {
        if (outMessage) *outMessage = err;
        return false;
    }
    return dispatchAdbWifiPair(kernel_, adbPath, endpoint, code, outMessage);
}

bool AmirrorBackend::prefsGetViaCore(
    QJsonObject* outGlobal,
    QJsonObject* outProfiles,
    QString* outError
) const {
    if (!kernel_) {
        if (outError) *outError = QStringLiteral("Core library unavailable.");
        return false;
    }
    return dispatchPrefsGet(kernel_, outGlobal, outProfiles, outError);
}

bool AmirrorBackend::prefsSetViaCore(
    const QJsonObject* globalObj,
    const QString& serial,
    const QJsonObject* profileObj,
    QString* outError
) const {
    if (!kernel_) {
        if (outError) *outError = QStringLiteral("Core library unavailable.");
        return false;
    }
    return dispatchPrefsSet(kernel_, globalObj, serial, profileObj, outError);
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

void AmirrorBackend::onEffectWakeupCallback(uint64_t, uint64_t, void* userData) {
    auto* self = static_cast<AmirrorBackend*>(userData);
    if (!self) return;
    // Doorbell semantics: never drop strictly on rev <= last_seen_rev.
    if (!self->wakeupPending_.exchange(true, std::memory_order_acq_rel)) {
        auto alive = self->alive_;
        QPointer<AmirrorBackend> qp(self);
        QMetaObject::invokeMethod(self, [qp, alive]() {
            if (!alive->load(std::memory_order_acquire) || !qp) return;
            qp->drainCoreSnapshotDoorbell();
        }, Qt::QueuedConnection);
    }
}

void AmirrorBackend::startDeviceTracking() {
    if (!kernel_ || trackingActive_ || demoMode_) return;
    const QString adbPath = locateAdbExecutable();
    if (adbPath.isEmpty()) { refreshDevices(); return; }
    trackingActive_ = true;
    (void)dispatchJsonObject(kernel_, QJsonObject{
        {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kClipboardSetCapability)},
        {QStringLiteral("capability"), QString::fromLatin1(isWaylandSession()
            ? amirror::protocol::ClipboardSlice::kCapReadFocusedOnly
            : amirror::protocol::ClipboardSlice::kCapReadAlways)},
        {QStringLiteral("sync_mode"), clipboardSyncMode_},
        {QStringLiteral("window_focused"), windowFocused_},
        {QStringLiteral("is_screen_locked"), false},
    });
    amirror_set_effect_wakeup(sessionId_, &AmirrorBackend::onEffectWakeupCallback, this);
    (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kDeviceStartTracking)}, {QStringLiteral("adb_path"), adbPath}, {QStringLiteral("port"), 5037}, {QStringLiteral("battery_poll_secs"), 30}});
    drainCoreSnapshotDoorbell();
}

void AmirrorBackend::stopDeviceTracking() {
    if (trackingActive_ && kernel_) {
        trackingActive_ = false;
        (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kDeviceStopTracking)}});
    }
    if (sessionId_ > 0) amirror_set_effect_wakeup(sessionId_, nullptr, nullptr);
}

void AmirrorBackend::drainCoreSnapshotDoorbell() {
    wakeupPending_.store(false, std::memory_order_release);
    if (!kernel_ || !alive_->load(std::memory_order_acquire)) return;
    constexpr qint64 kMask = static_cast<qint64>(
        amirror::protocol::dirty_mask::kDevices |
        amirror::protocol::dirty_mask::kSessions |
        amirror::protocol::dirty_mask::kPrefs |
        amirror::protocol::dirty_mask::kFiles |
        amirror::protocol::dirty_mask::kApps |
        amirror::protocol::dirty_mask::kNotify |
        amirror::protocol::dirty_mask::kClipboard
    );
    const QJsonObject resp = dispatchJsonObject(kernel_, QJsonObject{
        {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSnapshotSlice)},
        {QStringLiteral("mask"), kMask},
        {QStringLiteral("clear"), true},
    });
    if (!resp.value(QStringLiteral("ok")).toBool(false)) return;
    const QJsonObject slices = resp.value(QStringLiteral("slices")).toObject();
    const QJsonObject devSlice = slices.value(QStringLiteral("devices")).toObject();
    if (!devSlice.isEmpty()) applyDevicesSlice(devSlice, devSlice.value(QStringLiteral("scan_error")).toString().isEmpty());
    const QJsonObject globalObj = slices.value(QStringLiteral("prefs")).toObject().value(QStringLiteral("global")).toObject();
    if (!globalObj.isEmpty()) {
        if (globalObj.value(QStringLiteral("keep_running_in_tray")).isBool()) {
            keepRunningInTray_ = globalObj.value(QStringLiteral("keep_running_in_tray")).toBool(keepRunningInTray_);
        }
        if (globalObj.value(QStringLiteral("last_wifi_adb_endpoint")).isString()) {
            lastWifiAdbEndpoint_ = globalObj.value(QStringLiteral("last_wifi_adb_endpoint")).toString();
        }
    }
    auto translateToastKey = [](const QString& key, const QJsonObject& params) -> QString {
        if (key.startsWith(QStringLiteral("files.drop."))) return {};
        static const QHash<QString, QString> kMap = {
            {QStringLiteral("clipboard.image.sent"), QStringLiteral("Sent clipboard image")}, {QStringLiteral("clipboard.image.failed"), QStringLiteral("Clipboard image send failed")},
            {QStringLiteral("clipboard.error.privacy_blocked"), QStringLiteral("Blocked by clipboard privacy policy")}, {QStringLiteral("clipboard.error.invalid_png"), QStringLiteral("Invalid PNG clipboard image")},
            {QStringLiteral("notify.reply.sent"), QStringLiteral("Reply sent")}, {QStringLiteral("notify.reply.failed"), QStringLiteral("Reply failed")},
            {QStringLiteral("clipboard.text.sent"), QStringLiteral("Sent clipboard text")}, {QStringLiteral("clipboard.text.failed"), QStringLiteral("Clipboard text send failed")},
        };
        if (const auto it = kMap.constFind(key); it != kMap.constEnd()) return *it;
        if (key == QStringLiteral("files.transfer.done")) return QStringLiteral("Sent %1 item(s), skipped %2, failed %3").arg(params.value(QStringLiteral("succeeded")).toString(QStringLiteral("0")), params.value(QStringLiteral("skipped")).toString(QStringLiteral("0")), params.value(QStringLiteral("failed")).toString(QStringLiteral("0")));
        return key;
    };
    auto alive = alive_; QPointer<AmirrorBackend> self(this);
    for (int drained = 1; drained <= 32; ++drained) {
        SpinaBuf effBuf{};
        if (spina_kernel_poll_effects(kernel_->handle, 32, &effBuf) != 0 || !effBuf.ptr || effBuf.len == 0) { if (effBuf.ptr) spina_buf_free(effBuf); break; }
        const QByteArray raw(reinterpret_cast<const char*>(effBuf.ptr), static_cast<qsizetype>(effBuf.len));
        spina_buf_free(effBuf);
        const QJsonArray arr = QJsonDocument::fromJson(raw).array();
        for (const auto& item : arr) {
            const QJsonObject eff = item.toObject();
            const QString kind = eff.value(QStringLiteral("kind")).toString();
            if (kind == QStringLiteral("show_toast") || kind == QStringLiteral("show_os_notification")) {
                const QString msg = kind == QStringLiteral("show_toast") ? translateToastKey(eff.value(QStringLiteral("i18n_key")).toString(), eff.value(QStringLiteral("params")).toObject()) : eff.value(QStringLiteral("app_name")).toString();
                if (!msg.isEmpty()) QMetaObject::invokeMethod(self.data(), [self, alive, msg]() { if (alive->load(std::memory_order_acquire) && self) emit self->notificationRequested(msg); }, Qt::QueuedConnection);
            } else if (kind == QStringLiteral("write_host_clipboard")) {
                const QString text = eff.value(QStringLiteral("text")).toString();
                if (!text.isEmpty()) QMetaObject::invokeMethod(self.data(), [self, alive, text]() { if (alive->load(std::memory_order_acquire) && self) if (auto* cb = QApplication::clipboard()) { self->lastLocalClip_ = text; cb->setText(text); } }, Qt::QueuedConnection);
            }
        }
        if (arr.size() < 32) break;
        if (drained == 32 && !wakeupPending_.exchange(true, std::memory_order_acq_rel)) QMetaObject::invokeMethod(self.data(), [self, alive]() { if (alive->load(std::memory_order_acquire) && self) self->drainCoreSnapshotDoorbell(); }, Qt::QueuedConnection);
    }
}

void AmirrorBackend::applyDevicesSlice(const QJsonObject& slice, bool ok) {
    const QString scanErr = slice.value(QStringLiteral("scan_error")).toString();
    if (!ok || !scanErr.isEmpty()) {
        applyingCoreSlice_ = true;
        deviceModel_.setDevices({});
        selectedIndex_ = -1;
        applyingCoreSlice_ = false;
        statusText_ = scanErr.isEmpty() ? QStringLiteral("Device scan failed.") : scanErr;
        emit selectedIndexChanged();
        emit selectedDeviceChanged();
        emit statusTextChanged();
        return;
    }

    QString prevActiveHw;
    if (mirrorActive_ && !activeSessionSerial_.isEmpty()) {
        for (int i = 0; i < deviceModel_.rowCount(); ++i) {
            if (const auto* e = deviceModel_.entryAt(i); e && e->serial == activeSessionSerial_) { prevActiveHw = e->hardwareSerial; break; }
        }
    }
    const QString prevSelSerial = [&]() -> QString { const auto* e = deviceModel_.entryAt(selectedIndex_); return e ? e->serial : QString(); }();

    QVector<DeviceEntry> rows = rowsFromProtocolJson(slice.value(QStringLiteral("devices")).toArray());
    const int count = static_cast<int>(rows.size());
    int onlineCount = 0;
    bool hasUnauthorized = false;
    for (const auto& r : rows) {
        if (r.online) ++onlineCount;
        else if (r.transportLabel.compare(QStringLiteral("Unauthorized"), Qt::CaseInsensitive) == 0) hasUnauthorized = true;
    }

    int nextIdx = -1;
    QString syncSelSerial;
    if (count > 0) {
        if (pendingInitialSelect_ >= 0) {
            nextIdx = (pendingInitialSelect_ < count) ? pendingInitialSelect_ : 0;
            pendingInitialSelect_ = -1;
            syncSelSerial = rows[nextIdx].serial;
        } else {
            const QString sliceSel = slice.value(QStringLiteral("selected_serial")).toString();
            const QString target = !sliceSel.isEmpty() ? sliceSel : prevSelSerial;
            nextIdx = 0;
            for (int i = 0; !target.isEmpty() && i < count; ++i) {
                if (rows[i].serial == target) { nextIdx = i; break; }
            }
        }
    }

    applyingCoreSlice_ = true;
    deviceModel_.setDevices(std::move(rows));
    selectedIndex_ = nextIdx;
    applyingCoreSlice_ = false;
    if (!syncSelSerial.isEmpty() && kernel_) {
        (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kDeviceSelect)}, {QStringLiteral("serial"), syncSelSerial}});
    }
    loadSelectedProfile();

    if (mirrorActive_ && !activeSessionSerial_.isEmpty()) {
        const DeviceEntry* actDev = nullptr;
        for (int i = 0; i < deviceModel_.rowCount(); ++i) {
            if (const auto* e = deviceModel_.entryAt(i); e && e->serial == activeSessionSerial_) { actDev = e; break; }
        }
        if (actDev && !actDev->hardwareSerial.isEmpty() && actDev->hardwareSerial != prevActiveHw) {
            const auto* selDev = deviceModel_.entryAt(selectedIndex_);
            QString resolvedMode = QStringLiteral("off");
            if (selDev && selDev->serial == activeSessionSerial_) {
                resolvedMode = clipboardSyncMode_;
            } else if (kernel_) {
                QJsonObject profilesObj;
                if (prefsGetViaCore(nullptr, &profilesObj, nullptr)) {
                    resolvedMode = profilesObj.contains(actDev->hardwareSerial)
                        ? profilesObj.value(actDev->hardwareSerial).toObject().value(QStringLiteral("mirror_clipboard_sync_mode")).toString(defaultClipboardSyncMode_)
                        : defaultClipboardSyncMode_;
                }
            }
            activeSessionClipboardSyncMode_ = resolvedMode;
            if (sessionConnected_ && sessionId_ > 0) {
                amirror_session_set_clipboard_privacy(sessionId_, clipboardModeToU32(resolvedMode), 0);
            }
        }
    }

    statusText_ = (onlineCount == 0 && hasUnauthorized)
        ? trKey(QStringLiteral("status_unauthorized_hint"))
        : (onlineCount == count
            ? QStringLiteral("%1 device(s) connected").arg(onlineCount)
            : QStringLiteral("%1 online (%2 total)").arg(onlineCount).arg(count));
    emit selectedIndexChanged();
    emit selectedDeviceChanged();
    emit statusTextChanged();
}

void AmirrorBackend::setSelectedIndex(int idx) {
    if (idx < -1 || idx >= deviceModel_.rowCount() || idx == selectedIndex_) {
        return;
    }
    selectedIndex_ = idx;
    if (!applyingCoreSlice_ && kernel_) {
        const auto* e = deviceModel_.entryAt(selectedIndex_);
        QJsonObject cmd{
            {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kDeviceSelect)},
        };
        if (e) {
            cmd.insert(QStringLiteral("serial"), e->serial);
        } else {
            cmd.insert(QStringLiteral("serial"), QJsonValue::Null);
        }
        (void)dispatchJsonObject(kernel_, cmd);
    }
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
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    const bool matchesActive = mirrorActive_ && e && e->serial == activeSessionSerial_;
    if (matchesActive) {
        activeSessionAudioEnabled_ = on;
    }
    if (matchesActive && sessionId_ > 0) {
        if (kernel_) (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionSetAudio)}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}, {QStringLiteral("muted"), !on}});
        else (void)amirror_audio_set_muted(sessionId_, on ? 0 : 1);
    }
    if (!on) {
        if (matchesActive || !mirrorActive_) {
            audioHook_.stop();
            emit pipeWireRunningChanged();
        }
    } else if (matchesActive && !sessionStartedWithAudio_) {
        const QString msg = QStringLiteral("Audio takes effect on next mirror session.");
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
    } else if (matchesActive && sessionConnected_ && sessionId_ > 0) {
        (void)audioHook_.start(sessionId_);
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
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    const bool matchesActive = mirrorActive_ && e && e->serial == activeSessionSerial_;
    const bool modeChanged = (clipboardSyncMode_ != mode);
    const bool activeMismatch = matchesActive && (activeSessionClipboardSyncMode_ != mode);
    if (!modeChanged && !activeMismatch) {
        return;
    }
    clipboardSyncMode_ = mode;
    if (matchesActive) {
        activeSessionClipboardSyncMode_ = mode;
        if (sessionConnected_ && sessionId_ > 0) {
            amirror_session_set_clipboard_privacy(sessionId_, clipboardModeToU32(mode), 0);
        }
    }
    if (modeChanged) {
        persistCurrentProfile();
        emit prefsChanged();
    }
}

QString AmirrorBackend::clipboardModeLabel() const {
    if (clipboardSyncMode_ == QStringLiteral("off")) return trKey(QStringLiteral("settings_clipboard_off"));
    if (clipboardSyncMode_ == QStringLiteral("textOnly")) return trKey(QStringLiteral("settings_clipboard_text_only"));
    return trKey(QStringLiteral("settings_clipboard_text_images"));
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
    if (!suppressPersist_) {
        (void)saveGlobalPrefs();
    }
    emit prefsChanged();
}

bool AmirrorBackend::trayAvailable() const {
    return QSystemTrayIcon::isSystemTrayAvailable();
}

bool AmirrorBackend::shouldHideToTrayOnClose(bool quitRequested) const {
    return shouldHideToTrayOnClose(keepRunningInTray_, trayAvailable(), quitRequested);
}

bool AmirrorBackend::shouldHideToTrayOnClose(bool keepRunningInTray, bool trayAvailable, bool quitRequested) {
    return keepRunningInTray && trayAvailable && !quitRequested;
}

QString AmirrorBackend::trKey(const QString& key) const {
    const QByteArray utf8 = key.toUtf8();
    return QString::fromUtf8(amirror::i18n::lookup(utf8.constData(), isZhLocale()));
}

QString AmirrorBackend::waylandClipboardNotice() const {
    return QString::fromUtf8(amirror::i18n::lookup("wayland_clipboard_notice", isZhLocale()));
}

QString AmirrorBackend::waylandShortcutsNotice() const {
    return QString::fromUtf8(amirror::i18n::lookup("wayland_shortcuts_notice", isZhLocale()));
}

QString AmirrorBackend::clipboardPrivacyNote() const {
    return QString::fromUtf8(amirror::i18n::lookup("clipboard_privacy_note", isZhLocale()));
}

QString AmirrorBackend::updatesManagedNotice() const {
    return QString::fromUtf8(amirror::i18n::lookup("settings_updates_managed_notice", isZhLocale()));
}

QString AmirrorBackend::appVersion() const {
    return QStringLiteral(AMIRROR_APP_VERSION);
}

QString AmirrorBackend::redactDiagnostics(const QString& input, const QStringList& knownSerials) {
    QString text = input;
    for (const QString& s : knownSerials) {
        if (s.size() >= 4) text.replace(s, QStringLiteral("<serial>"));
    }
    text.replace(QRegularExpression(QStringLiteral("amirror://pair\\?[^\\s\"']+")), QStringLiteral("amirror://pair?<redacted>"));
    text.replace(QRegularExpression(QStringLiteral("(token|pin|secret|password|key)=[^\\s&\"']+"), QRegularExpression::CaseInsensitiveOption), QStringLiteral("\\1=<redacted>"));
    text.replace(QRegularExpression(QStringLiteral("/home/[^/\\s\"']+")), QStringLiteral("~"));
    text.replace(QRegularExpression(QStringLiteral("\\b(?:\\d{1,3}\\.){3}\\d{1,3}(?::\\d{1,5})?\\b")), QStringLiteral("<ip>"));
    text.replace(QRegularExpression(QStringLiteral("\\b[0-9a-fA-F]{24,}\\b")), QStringLiteral("<hex>"));
    return text;
}

QString AmirrorBackend::buildDiagnosticsReport() const {
    QStringList serials;
    int online = 0, unauth = 0, usb = 0, wifi = 0;
    for (int i = 0; i < deviceModel_.rowCount(); ++i) {
        const auto* e = deviceModel_.entryAt(i);
        if (!e) continue;
        serials << e->serial;
        if (!e->hardwareSerial.isEmpty()) serials << e->hardwareSerial;
        if (e->online) ++online;
        if (e->transportLabel.compare(QStringLiteral("Unauthorized"), Qt::CaseInsensitive) == 0) ++unauth;
        if (e->transportLabel == QStringLiteral("USB")) ++usb;
        if (e->transportLabel == QStringLiteral("Wi-Fi")) ++wifi;
    }
    const QString raw = QStringLiteral(
        "aMirror Diagnostics (Redacted)\nApp Version: %1\nOS: %2 (%3)\n"
        "Devices: total=%4 online=%5 unauthorized=%6 usb=%7 wifi=%8\n"
        "Session: %9\nSettings: quality=%10 fps=%11 audio=%12 clipboard=%13 direct_hid=%14 tray=%15\n"
        "Status: %16\n")
        .arg(appVersion(), QSysInfo::prettyProductName(), QSysInfo::currentCpuArchitecture())
        .arg(deviceModel_.rowCount()).arg(online).arg(unauth).arg(usb).arg(wifi)
        .arg(mirrorActive_ ? QStringLiteral("active") : QStringLiteral("idle"),
             videoQuality_, QString::number(targetFps_), audioEnabled_ ? QStringLiteral("true") : QStringLiteral("false"),
             clipboardSyncMode_, directHidMode_ ? QStringLiteral("true") : QStringLiteral("false"),
             keepRunningInTray_ ? QStringLiteral("true") : QStringLiteral("false"),
             statusText_);
    return redactDiagnostics(raw, serials);
}

bool AmirrorBackend::exportDiagnosticsToFile(const QString& pathOrUrl) {
    const QUrl url(pathOrUrl);
    const QString localPath = url.isLocalFile() ? url.toLocalFile() : pathOrUrl;
    if (localPath.isEmpty()) return false;
    QFile out(localPath);
    if (!out.open(QIODevice::WriteOnly | QIODevice::Truncate | QIODevice::Text)) {
        statusText_ = trKey(QStringLiteral("diag_export_failed"));
        emit statusTextChanged();
        emit notificationRequested(statusText_);
        return false;
    }
    const QByteArray bytes = buildDiagnosticsReport().toUtf8();
    const bool ok = (out.write(bytes) == bytes.size());
    out.close();
    statusText_ = ok ? trKey(QStringLiteral("diag_export_ok_fmt")).replace(QStringLiteral("{name}"), QFileInfo(localPath).fileName())
                     : trKey(QStringLiteral("diag_export_failed"));
    emit statusTextChanged();
    emit notificationRequested(statusText_);
    return ok;
}

void AmirrorBackend::resetAllSettings() {
    if (kernel_) {
        QJsonObject globalObj, profilesObj;
        QString err;
        if (!prefsGetViaCore(&globalObj, &profilesObj, &err)) {
            statusText_ = trKey(QStringLiteral("settings_reset_fail_read"));
            emit statusTextChanged();
            emit notificationRequested(statusText_);
            return;
        }
        for (auto it = profilesObj.constBegin(); it != profilesObj.constEnd(); ++it) {
            QJsonObject del{{QStringLiteral("op"), QStringLiteral("prefs_set")}, {QStringLiteral("serial"), it.key()}, {QStringLiteral("delete_profile"), true}};
            if (!dispatchJsonObject(kernel_, del).value(QStringLiteral("ok")).toBool(false)) {
                statusText_ = trKey(QStringLiteral("settings_reset_fail_clear"));
                emit statusTextChanged();
                emit notificationRequested(statusText_);
                return;
            }
        }
        globalObj.insert(QStringLiteral("keep_running_in_tray"), false);
        if (!prefsSetViaCore(&globalObj, QString(), nullptr, &err)) {
            statusText_ = trKey(QStringLiteral("settings_reset_fail_save"));
            emit statusTextChanged();
            emit notificationRequested(statusText_);
            return;
        }
    } else {
        statusText_ = trKey(QStringLiteral("settings_reset_fail_core"));
        emit statusTextChanged();
        emit notificationRequested(statusText_);
        return;
    }
    const auto* selDev = deviceModel_.entryAt(selectedIndex_);
    const bool selVerified = selDev && !selDev->hardwareSerial.isEmpty();
    const DeviceEntry* actDev = nullptr;
    for (int i = 0; i < deviceModel_.rowCount(); ++i) {
        if (const auto* e = deviceModel_.entryAt(i); e && e->serial == activeSessionSerial_) { actDev = e; break; }
    }
    const bool actVerified = actDev && !actDev->hardwareSerial.isEmpty();
    suppressPersist_ = true;
    videoQuality_ = defaultVideoQuality_;
    targetFps_ = defaultTargetFps_;
    audioEnabled_ = defaultAudioEnabled_;
    autoReconnect_ = defaultAutoReconnect_;
    keepPhoneScreenAwake_ = defaultKeepPhoneScreenAwake_;
    directHidMode_ = false;
    clipboardSyncMode_ = selVerified ? defaultClipboardSyncMode_ : QStringLiteral("off");
    keepRunningInTray_ = false;
    suppressPersist_ = false;
    if (mirrorActive_) {
        activeSessionAudioEnabled_ = audioEnabled_;
        activeSessionClipboardSyncMode_ = actVerified ? defaultClipboardSyncMode_ : QStringLiteral("off");
        if (sessionId_ > 0) {
            if (kernel_) (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionSetAudio)}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}, {QStringLiteral("muted"), !audioEnabled_}});
            else (void)amirror_audio_set_muted(sessionId_, audioEnabled_ ? 0 : 1);
            if (audioEnabled_ && sessionStartedWithAudio_ && sessionConnected_) {
                (void)audioHook_.start(sessionId_);
                emit pipeWireRunningChanged();
            } else if (!audioEnabled_) {
                audioHook_.stop();
                emit pipeWireRunningChanged();
            }
            if (sessionConnected_) {
                amirror_session_set_clipboard_privacy(sessionId_, clipboardModeToU32(activeSessionClipboardSyncMode_), 0);
            }
        }
    }
    statusText_ = trKey(QStringLiteral("settings_reset_done"));
    emit prefsChanged();
    emit statusTextChanged();
    emit notificationRequested(statusText_);
}

int AmirrorBackend::i18nKeyCount() const {
    return amirror::tokens::kI18nKeyCount;
}

bool AmirrorBackend::saveProfileForSerial(const QString& hardwareSerial) {
    if (!kernel_ || hardwareSerial.isEmpty()) {
        return false;
    }
    QJsonObject profilesObj;
    (void)prefsGetViaCore(nullptr, &profilesObj, nullptr);
    QJsonObject profile = profilesObj.contains(hardwareSerial)
        ? profilesObj.value(hardwareSerial).toObject()
        : defaultProfileJson();
    profile.insert(QStringLiteral("mirror_video_quality"), videoQuality_);
    profile.insert(QStringLiteral("mirror_fps"), targetFps_);
    profile.insert(QStringLiteral("mirror_audio_enabled"), audioEnabled_);
    if (!profile.contains(QStringLiteral("mirror_display_id"))) {
        profile.insert(QStringLiteral("mirror_display_id"), -1);
    }
    profile.insert(QStringLiteral("mirror_auto_reconnect"), autoReconnect_);
    profile.insert(QStringLiteral("mirror_clipboard_sync_mode"), clipboardSyncMode_);
    profile.insert(QStringLiteral("mirror_keep_phone_screen_awake"), keepPhoneScreenAwake_);
    profile.insert(QStringLiteral("mirror_direct_hid_mode"), directHidMode_);
    if (!profile.contains(QStringLiteral("mirror_window_zoom"))) {
        profile.insert(QStringLiteral("mirror_window_zoom"), QJsonValue::Null);
    }
    return prefsSetViaCore(nullptr, hardwareSerial, &profile, nullptr);
}

bool AmirrorBackend::loadProfileForSerial(const QString& hardwareSerial) {
    if (!kernel_ || hardwareSerial.isEmpty()) {
        return false;
    }
    QJsonObject profilesObj;
    if (!prefsGetViaCore(nullptr, &profilesObj, nullptr)) {
        return false;
    }
    const bool hasProfile = profilesObj.contains(hardwareSerial);
    const QJsonObject prof = hasProfile ? profilesObj.value(hardwareSerial).toObject() : defaultProfileJson();
    suppressPersist_ = true;
    videoQuality_ = prof.value(QStringLiteral("mirror_video_quality")).toString(defaultVideoQuality_);
    targetFps_ = prof.value(QStringLiteral("mirror_fps")).toInt(defaultTargetFps_);
    audioEnabled_ = prof.value(QStringLiteral("mirror_audio_enabled")).toBool(defaultAudioEnabled_);
    autoReconnect_ = prof.value(QStringLiteral("mirror_auto_reconnect")).toBool(defaultAutoReconnect_);
    keepPhoneScreenAwake_ = prof.value(QStringLiteral("mirror_keep_phone_screen_awake")).toBool(defaultKeepPhoneScreenAwake_);
    clipboardSyncMode_ = prof.value(QStringLiteral("mirror_clipboard_sync_mode")).toString(defaultClipboardSyncMode_);
    directHidMode_ = prof.value(QStringLiteral("mirror_direct_hid_mode")).toBool(false);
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
    if (!key.isEmpty()) {
        (void)saveProfileForSerial(key);
    }
}

void AmirrorBackend::loadSelectedProfile() {
    if (demoMode_) return;
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    const bool matchesActive = mirrorActive_ && e && e->serial == activeSessionSerial_;
    const QString key = e ? e->hardwareSerial : QString();
    if (key.isEmpty() || !loadProfileForSerial(key)) {
        suppressPersist_ = true;
        videoQuality_ = defaultVideoQuality_;
        targetFps_ = defaultTargetFps_;
        audioEnabled_ = defaultAudioEnabled_;
        autoReconnect_ = defaultAutoReconnect_;
        keepPhoneScreenAwake_ = defaultKeepPhoneScreenAwake_;
        clipboardSyncMode_ = QStringLiteral("off");
        directHidMode_ = false;
        suppressPersist_ = false;
        if (matchesActive) {
            activeSessionClipboardSyncMode_ = QStringLiteral("off");
            if (sessionConnected_ && sessionId_ > 0)
                amirror_session_set_clipboard_privacy(sessionId_, clipboardModeToU32(activeSessionClipboardSyncMode_), 0);
        }
        emit prefsChanged();
    }
}

void AmirrorBackend::setWindowFocused(bool focused) {
    windowFocused_ = focused;
    if (kernel_) {
        (void)dispatchJsonObject(kernel_, QJsonObject{
            {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kClipboardSetCapability)},
            {QStringLiteral("capability"), QString::fromLatin1(isWaylandSession()
                ? amirror::protocol::ClipboardSlice::kCapReadFocusedOnly
                : amirror::protocol::ClipboardSlice::kCapReadAlways)},
            {QStringLiteral("sync_mode"), activeSessionClipboardSyncMode_},
            {QStringLiteral("window_focused"), focused},
            {QStringLiteral("is_screen_locked"), false},
        });
    }
    if (focused) {
        onHostClipboardChanged();
    }
}

void AmirrorBackend::onHostClipboardChanged() {
    if (!sessionConnected_ || sessionId_ == 0 || !windowFocused_ || cameraMode_) {
        return;
    }
    // Enforce the ACTIVE SESSION's privacy policy, never the currently selected list row!
    const QString sessionMode = activeSessionClipboardSyncMode_;
    if (sessionMode == QStringLiteral("off")) {
        return;
    }
    if (isWaylandSession() && !windowFocused_) {
        return;
    }
    auto* cb = QApplication::clipboard();
    if (!cb) {
        return;
    }
    const QMimeData* mime = cb->mimeData();
    const QStringList formats = mime ? mime->formats() : QStringList{};
    bool isSensitive = false;
    if (mime && mime->hasFormat(QStringLiteral("x-kde-passwordManagerHint"))) {
        const QByteArray hint = mime->data(QStringLiteral("x-kde-passwordManagerHint")).toLower();
        if (hint.isEmpty() || hint == "secret" || hint == "true" || hint == "1") {
            isSensitive = true;
        }
    }
    const bool isImage = mime && mime->hasImage();
    if (isSensitive) {
        return;
    }
    if (!checkKernelClipboardPrivacyWithMeta(sessionMode, formats, false, isSensitive, isImage)) {
        return;
    }
    const QString text = cb->text();
    if (text.isEmpty() || text == lastLocalClip_) {
        return;
    }
    const QByteArray utf8 = text.toUtf8();
    const uint64_t seq = clipSeq_.fetch_add(1, std::memory_order_relaxed);
    const int32_t rc = amirror_session_set_clipboard(
        sessionId_,
        seq,
        0,
        reinterpret_cast<const uint8_t*>(utf8.constData()),
        static_cast<size_t>(utf8.size())
    );
    if (rc == 0) {
        lastLocalClip_ = text;
    }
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
    const QString adbPath = locateAdbExecutable();
    if (adbPath.isEmpty()) {
        deviceModel_.setDevices({});
        selectedIndex_ = -1;
        statusText_ = QStringLiteral("ADB executable could not be found. Check aMirror's bundled tools or reinstall the app.");
        emit selectedIndexChanged();
        emit selectedDeviceChanged();
        emit statusTextChanged();
        return;
    }

    refreshInFlight_ = true;
    statusText_ = QStringLiteral("Querying ADB devices asynchronously...");
    emit statusTextChanged();

    auto owner = kernel_;
    auto alive = alive_;
    QPointer<AmirrorBackend> self(this);

    activeWorker_ = QThread::create([self, owner, alive, adbPath]() {
        const QJsonObject resp = dispatchJsonObject(owner, QJsonObject{
            {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kDeviceRefresh)},
            {QStringLiteral("adb_path"), adbPath},
            {QStringLiteral("port"), 5037},
            {QStringLiteral("timeout_ms"), 4000},
            {QStringLiteral("enrich_serial"), true},
            {QStringLiteral("enrich_battery"), false},
        });
        if (!alive->load(std::memory_order_acquire) || !self) {
            return;
        }
        const bool ok = resp.value(QStringLiteral("ok")).toBool(false);
        QMetaObject::invokeMethod(
            self.data(),
            [self, alive, ok, resp]() {
                if (!alive->load(std::memory_order_acquire) || !self) {
                    return;
                }
                self->refreshInFlight_ = false;
                if (self->trackingActive_) self->drainCoreSnapshotDoorbell();
                else self->applyDevicesSlice(resp, ok);
            },
            Qt::QueuedConnection
        );
    });
    activeWorker_->start();
}

void AmirrorBackend::clearWifiAdbStatus() {
    if (wifiAdbBusy_ || (wifiAdbStatus_.isEmpty() && !wifiAdbSuccess_ && !wifiAdbWarning_)) {
        return;
    }
    wifiAdbStatus_.clear();
    wifiAdbSuccess_ = false;
    wifiAdbWarning_ = false;
    emit wifiAdbStateChanged();
}

void AmirrorBackend::connectWirelessAdb(const QString& hostInput) {
    if (wifiAdbBusy_) {
        return;
    }
    QString endpoint;
    QString validationError;
    if (!validateWifiEndpointViaCore(hostInput, kDefaultWifiAdbPort, &endpoint, &validationError)) {
        wifiAdbStatus_ = validationError;
        wifiAdbSuccess_ = false;
        wifiAdbWarning_ = false;
        emit wifiAdbStateChanged();
        return;
    }
    if (!kernel_) {
        wifiAdbStatus_ = QStringLiteral("Core library unavailable.");
        wifiAdbSuccess_ = false;
        wifiAdbWarning_ = false;
        emit wifiAdbStateChanged();
        return;
    }
    const QString adbPath = locateAdbExecutable();
    if (adbPath.isEmpty()) {
        wifiAdbStatus_ = QStringLiteral("adb was not found on PATH or standard SDK locations.");
        wifiAdbSuccess_ = false;
        wifiAdbWarning_ = false;
        emit wifiAdbStateChanged();
        return;
    }

    wifiAdbBusy_ = true;
    wifiAdbSuccess_ = false;
    wifiAdbWarning_ = false;
    wifiAdbStatus_ = QStringLiteral("Running adb connect\u2026");
    emit wifiAdbStateChanged();

    auto owner = kernel_;
    auto alive = alive_;
    QPointer<AmirrorBackend> self(this);
    spawnTrackedThread([self, owner, alive, adbPath, endpoint]() {
        WifiAdbConnectStatus kind = WifiAdbConnectStatus::Failed;
        QString resolvedEndpoint;
        QString detail;
        (void)dispatchAdbWifiConnect(
            owner,
            adbPath,
            endpoint,
            kDefaultWifiAdbPort,
            &kind,
            &resolvedEndpoint,
            &detail
        );
        if (!alive->load(std::memory_order_acquire) || !self) {
            return;
        }
        QMetaObject::invokeMethod(
            self.data(),
            [self, alive, resolvedEndpoint, kind, detail]() {
                if (!alive->load(std::memory_order_acquire) || !self) {
                    return;
                }
                self->wifiAdbBusy_ = false;
                self->lastWifiAdbEndpoint_ = resolvedEndpoint;
                (void)self->saveGlobalPrefs();
                if (kind == WifiAdbConnectStatus::Connected) {
                    self->wifiAdbSuccess_ = true;
                    self->wifiAdbWarning_ = false;
                    self->wifiAdbStatus_ = detail.isEmpty()
                        ? QStringLiteral("Connected to %1.").arg(resolvedEndpoint)
                        : detail;
                    emit self->wifiAdbStateChanged();
                    emit self->notificationRequested(self->wifiAdbStatus_);
                    self->refreshDevices();
                    emit self->wifiAdbConnected();
                } else if (kind == WifiAdbConnectStatus::Unauthorized) {
                    self->wifiAdbSuccess_ = false;
                    self->wifiAdbWarning_ = true;
                    self->wifiAdbStatus_ = detail.isEmpty()
                        ? QStringLiteral("Device requires authorization \u2014 tap Allow USB debugging on your phone, then click Connect again (or close and click Refresh).")
                        : detail;
                    emit self->wifiAdbStateChanged();
                    self->refreshDevices();
                } else {
                    self->wifiAdbSuccess_ = false;
                    self->wifiAdbWarning_ = false;
                    self->wifiAdbStatus_ = detail;
                    emit self->wifiAdbStateChanged();
                    self->refreshDevices();
                }
            },
            Qt::QueuedConnection
        );
    });
}

void AmirrorBackend::pairWirelessAdb(const QString& pairEndpointInput, const QString& pairingCodeInput) {
    if (wifiAdbBusy_) {
        return;
    }
    QString pairEndpoint;
    QString endpointError;
    if (!validateWifiEndpointViaCore(pairEndpointInput, /*defaultPort=*/0, &pairEndpoint, &endpointError)) {
        wifiAdbStatus_ = endpointError;
        wifiAdbSuccess_ = false;
        wifiAdbWarning_ = false;
        emit wifiAdbStateChanged();
        return;
    }
    QString code;
    QString codeError;
    if (!validatePairingCodeViaCore(pairingCodeInput, &code, &codeError)) {
        wifiAdbStatus_ = codeError;
        wifiAdbSuccess_ = false;
        wifiAdbWarning_ = false;
        emit wifiAdbStateChanged();
        return;
    }
    if (!kernel_) {
        wifiAdbStatus_ = QStringLiteral("Core library unavailable.");
        wifiAdbSuccess_ = false;
        wifiAdbWarning_ = false;
        emit wifiAdbStateChanged();
        return;
    }
    const QString adbPath = locateAdbExecutable();
    if (adbPath.isEmpty()) {
        wifiAdbStatus_ = QStringLiteral("adb was not found on PATH or standard SDK locations.");
        wifiAdbSuccess_ = false;
        wifiAdbWarning_ = false;
        emit wifiAdbStateChanged();
        return;
    }

    wifiAdbBusy_ = true;
    wifiAdbSuccess_ = false;
    wifiAdbWarning_ = false;
    wifiAdbStatus_ = QStringLiteral("Running adb pair\u2026");
    emit wifiAdbStateChanged();

    auto owner = kernel_;
    auto alive = alive_;
    QPointer<AmirrorBackend> self(this);
    spawnTrackedThread([self, owner, alive, adbPath, pairEndpoint, code]() {
        QString detail;
        const bool paired = dispatchAdbWifiPair(owner, adbPath, pairEndpoint, code, &detail);
        if (!alive->load(std::memory_order_acquire) || !self) {
            return;
        }
        QMetaObject::invokeMethod(
            self.data(),
            [self, alive, pairEndpoint, paired, detail]() {
                if (!alive->load(std::memory_order_acquire) || !self) {
                    return;
                }
                self->wifiAdbBusy_ = false;
                self->wifiAdbSuccess_ = paired;
                self->wifiAdbWarning_ = false;
                self->wifiAdbStatus_ = paired
                    ? QStringLiteral("%1 Enter the connect IP:port above and click Connect.")
                          .arg(detail.isEmpty() ? QStringLiteral("Paired with %1.").arg(pairEndpoint) : detail)
                    : detail;
                emit self->wifiAdbStateChanged();
            },
            Qt::QueuedConnection
        );
    });
}

void AmirrorBackend::setAllTogglesOn() {
    suppressPersist_ = true;
    audioEnabled_ = true;
    autoReconnect_ = true;
    keepPhoneScreenAwake_ = true;
    directHidMode_ = true;
    keepRunningInTray_ = true;
    suppressPersist_ = false;
    // Notifications and inline replies remain PHASE-2 (disabled).
    emit prefsChanged();
}

void AmirrorBackend::onVideoPacketCallback(const amirror_video_packet_t* pkt, void* userData) {
    if (!pkt || !userData || !pkt->data || pkt->len == 0) {
        return;
    }
    auto* tag = static_cast<CallbackTag*>(userData);
    auto* self = tag->self;
    if (!self || tag->generation != self->sessionGeneration_.load(std::memory_order_acquire)) {
        return;
    }
    EncodedVideoPacket copy;
    copy.generation = tag->generation;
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
    auto* tag = static_cast<CallbackTag*>(userData);
    auto* self = tag->self;
    if (!self || !self->alive_->load(std::memory_order_acquire)) {
        return;
    }
    const uint64_t gen = tag->generation;
    if (gen != self->sessionGeneration_.load(std::memory_order_acquire)) {
        return;
    }
    const QString msg = (msgUtf8 && msgLen > 0)
        ? QString::fromUtf8(reinterpret_cast<const char*>(msgUtf8), static_cast<qsizetype>(msgLen))
        : QString();
    auto alive = self->alive_;
    QPointer<AmirrorBackend> qself(self);
    QMetaObject::invokeMethod(
        self,
        [qself, alive, gen, eventKind, code, msg]() {
            if (!alive->load(std::memory_order_acquire) || !qself) {
                return;
            }
            qself->handleStatusOnMainThread(gen, eventKind, code, msg);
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

void AmirrorBackend::decodeLoop(uint64_t generation) {
    amirror_ff_decoder_t* dec = amirror_ff_decoder_create(AMIRROR_FF_CODEC_H264, 1);
    auto alive = alive_;
    QPointer<AmirrorBackend> self(this);
    if (!dec) {
        if (alive->load(std::memory_order_acquire) && self) {
            QMetaObject::invokeMethod(
                self.data(),
                [self, alive, generation]() {
                    if (!alive->load(std::memory_order_acquire) || !self) return;
                    if (generation != self->sessionGeneration_.load(std::memory_order_acquire)) return;
                    self->decoderStatus_ = QStringLiteral("Decoder error: FFmpeg initialization failed");
                    emit self->decoderStatusChanged();
                },
                Qt::QueuedConnection
            );
        }
        return;
    }

    QString lastBackend = QString::fromUtf8(amirror_ff_decoder_backend_name(dec));
    while (!sessionStopRequested_.load(std::memory_order_acquire) &&
           generation == sessionGeneration_.load(std::memory_order_acquire)) {
        EncodedVideoPacket pkt;
        {
            std::unique_lock<std::mutex> lock(pktMutex_);
            pktCv_.wait_for(lock, std::chrono::milliseconds(100), [this, generation]() {
                return sessionStopRequested_.load(std::memory_order_acquire) ||
                       generation != sessionGeneration_.load(std::memory_order_acquire) ||
                       !pktQueue_.empty();
            });
            if (sessionStopRequested_.load(std::memory_order_acquire) ||
                generation != sessionGeneration_.load(std::memory_order_acquire)) {
                break;
            }
            if (pktQueue_.empty()) {
                continue;
            }
            pkt = std::move(pktQueue_.front());
            pktQueue_.pop_front();
        }
        if (pkt.generation != generation) {
            continue;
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
            if (currentBackend != lastBackend && alive->load(std::memory_order_acquire) && self) {
                lastBackend = currentBackend;
                QMetaObject::invokeMethod(
                    self.data(),
                    [self, alive, generation, currentBackend]() {
                        if (!alive->load(std::memory_order_acquire) || !self) return;
                        if (generation != self->sessionGeneration_.load(std::memory_order_acquire)) return;
                        self->decoderStatus_ = QStringLiteral("Decoder: %1").arg(currentBackend);
                        emit self->decoderStatusChanged();
                    },
                    Qt::QueuedConnection
                );
            }
            QImage img = copyDecodedBgraFrame(frame);
            if (!img.isNull()) {
                amirror_session_notify_frame_decoded(sessionId_);
                {
                    std::lock_guard<std::mutex> guard(latestFrameMutex_);
                    lastFrameSize_ = img.size();
                    latestFrame_ = std::move(img);
                }
                if (!frameEmitPending_.exchange(true, std::memory_order_acq_rel) &&
                    alive->load(std::memory_order_acquire) && self) {
                    QMetaObject::invokeMethod(
                        self.data(),
                        [self, alive, generation]() {
                            if (!alive->load(std::memory_order_acquire) || !self) return;
                            self->frameEmitPending_.store(false, std::memory_order_release);
                            if (generation != self->sessionGeneration_.load(std::memory_order_acquire) ||
                                !self->mirrorActive_) {
                                return;
                            }
                            emit self->frameDecoded(self->latestDecodedFrame());
                        },
                        Qt::QueuedConnection
                    );
                }
            }
        } else if (rc < 0) {
            amirror_ff_frame_release_dmabuf(&frame);
            const QString err = QString::fromUtf8(amirror_ff_decoder_last_error(dec));
            if (alive->load(std::memory_order_acquire) && self) {
                QMetaObject::invokeMethod(
                    self.data(),
                    [self, alive, generation, err]() {
                        if (!alive->load(std::memory_order_acquire) || !self) return;
                        if (generation != self->sessionGeneration_.load(std::memory_order_acquire)) return;
                        self->decoderStatus_ = QStringLiteral("Decoder error: %1").arg(err);
                        emit self->decoderStatusChanged();
                    },
                    Qt::QueuedConnection
                );
            }
        } else {
            amirror_ff_frame_release_dmabuf(&frame);
        }
    }
    amirror_ff_decoder_destroy(dec);
}

void AmirrorBackend::handleStatusOnMainThread(uint64_t generation, uint32_t eventKind, int32_t, const QString& message) {
    if (generation != sessionGeneration_.load(std::memory_order_acquire) ||
        sessionStopRequested_.load(std::memory_order_acquire)) {
        return;
    }
    switch (eventKind) {
        case AMIRROR_STATUS_CONNECTING:
            statusText_ = QStringLiteral("Connecting to Android device...");
            emit statusTextChanged();
            break;
        case AMIRROR_STATUS_CONNECTED:
            if (kernel_ && sessionId_ > 0) (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionFocus)}, {QStringLiteral("action"), QStringLiteral("update")}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}, {QStringLiteral("status"), QStringLiteral("connected")}});
            sessionConnected_ = true;
            if (sessionStartedWithAudio_ && activeSessionAudioEnabled_ && sessionId_ > 0) {
                (void)audioHook_.start(sessionId_);
                emit pipeWireRunningChanged();
            }
            amirror_session_set_clipboard_privacy(sessionId_, clipboardModeToU32(activeSessionClipboardSyncMode_), 0);
            if (flexDisplay_ && !cameraMode_) {
                int tw = 0, th = 0;
                // Check latest normalized stage size before pendingFlexResize_ so reconnect uses newer B instead of stale A.
                if (lastStageSize_.width() > 0 && lastStageSize_.height() > 0) {
                    (void)normalizeFlexDisplayViaCore(lastStageSize_.width(), lastStageSize_.height(), lastStageDpr_ > 0 ? lastStageDpr_ : 1.0, &tw, &th);
                }
                if (tw <= 0 || th <= 0) { tw = pendingFlexResize_.width(); th = pendingFlexResize_.height(); }
                if (tw <= 0 || th <= 0) { tw = lastAppliedFlexSize_.width(); th = lastAppliedFlexSize_.height(); }
                if (tw > 0 && th > 0) {
                    amirror_input_event_t evt{}; evt.session_id = sessionId_; evt.kind = AMIRROR_INPUT_DISPLAY_ACTION;
                    evt.action = kDisplayActionResizeDisplay; evt.arg0 = tw; evt.arg1 = th;
                    if (amirror_send_input(&evt) == 0) {
                        lastAppliedFlexSize_ = QSize(tw, th);
                        pendingFlexResize_ = QSize(0, 0);
                        const uint64_t rgen = ++flexResizeGen_;
                        auto alive = alive_; QPointer<AmirrorBackend> self(this);
                        QTimer::singleShot(3000, this, [self, alive, rgen, tw, th]() {
                            if (!alive->load(std::memory_order_acquire) || !self || self->flexResizeGen_ != rgen || !self->flexDisplay_ || !self->mirrorActive_) return;
                            QSize cur; { std::lock_guard<std::mutex> guard(self->latestFrameMutex_); cur = self->lastFrameSize_; }
                            if (qAbs(cur.width() - tw) > 2 || qAbs(cur.height() - th) > 2) { amirror_input_event_t rst{}; rst.session_id = self->sessionId_; rst.kind = AMIRROR_INPUT_DISPLAY_ACTION; rst.action = kDisplayActionResetVideo; (void)amirror_send_input(&rst); }
                        });
                    } else {
                        pendingFlexResize_ = QSize(tw, th);
                    }
                }
            }
            statusText_ = QStringLiteral("Live mirroring active");
            emit statusTextChanged();
            break;
        case AMIRROR_STATUS_RECORDING_SAVED:
        case AMIRROR_STATUS_RECORDING_PARTIAL:
        case AMIRROR_STATUS_RECORDING_CORRUPT: {
            const auto out = readRecordingOutcomeViaCore(kernel_, sessionId_);
            if (out.lastFinalizedId > 0 && out.lastFinalizedId <= lastReportedRecordingId_) {
                break;
            }
            if (out.lastFinalizedId > lastReportedRecordingId_) {
                lastReportedRecordingId_ = out.lastFinalizedId;
            }
            const QString prefix = eventKind == AMIRROR_STATUS_RECORDING_SAVED
                ? QStringLiteral("Saved recording")
                : (eventKind == AMIRROR_STATUS_RECORDING_PARTIAL
                    ? QStringLiteral("Partial recording")
                    : QStringLiteral("Recording corrupt"));
            const QString text = message.isEmpty() ? prefix : QStringLiteral("%1: %2").arg(prefix, message);
            if (!out.active) {
                isRecording_ = false;
                emit recordingChanged();
                statusText_ = text;
                emit statusTextChanged();
            }
            emit notificationRequested(text);
            break;
        }
        case AMIRROR_STATUS_CLIPBOARD:
            if (sessionConnected_ && !cameraMode_ && activeSessionClipboardSyncMode_ != QStringLiteral("off") &&
                (!isWaylandSession() || windowFocused_)) {
                if (auto* cb = QApplication::clipboard()) {
                    lastLocalClip_ = message;
                    cb->setText(message);
                }
            }
            break;
        case AMIRROR_STATUS_DISCONNECTED:
        case AMIRROR_STATUS_NO_DATA: {
            audioHook_.stop();
            emit pipeWireRunningChanged();
            sessionConnected_ = false;
            {
                std::lock_guard<std::mutex> guard(latestFrameMutex_);
                latestFrame_ = QImage();
            }
            emit frameCleared();
            if (activeSessionAutoReconnect_) {
                if (kernel_ && sessionId_ > 0) (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionFocus)}, {QStringLiteral("action"), QStringLiteral("update")}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}, {QStringLiteral("status"), QStringLiteral("disconnected")}});
                // Keep core session & reconnect loop alive; Send Text routes via standalone ADB meanwhile.
                statusText_ = message.isEmpty()
                    ? QStringLiteral("Disconnected — auto-reconnect pending")
                    : QStringLiteral("%1 — auto-reconnect pending").arg(message);
                emit statusTextChanged();
                emit notificationRequested(statusText_);
            } else {
                if (kernel_ && sessionId_ > 0) (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionFocus)}, {QStringLiteral("action"), QStringLiteral("close")}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}});
                const bool wasActive = mirrorActive_;
                stopMirrorThreads(/*asyncTeardown=*/true);
                mirrorActive_ = false;
                cameraMode_ = false; cameraTorch_ = false; emit cameraStateChanged();
                activeSessionSerial_.clear();
                emit mirrorActiveChanged();
                statusText_ = message.isEmpty()
                    ? QStringLiteral("Disconnected")
                    : QStringLiteral("Session ended: %1").arg(message);
                emit statusTextChanged();
                if (wasActive) {
                    emit notificationRequested(statusText_);
                }
            }
            break;
        }
        case AMIRROR_STATUS_UNDECODABLE:
        case AMIRROR_STATUS_TEARDOWN_ERROR: {
            if (kernel_ && sessionId_ > 0) (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionFocus)}, {QStringLiteral("action"), QStringLiteral("close")}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}});
            const bool wasActive = mirrorActive_;
            stopMirrorThreads(/*asyncTeardown=*/true);
            mirrorActive_ = false;
            cameraMode_ = false; cameraTorch_ = false; emit cameraStateChanged();
            sessionConnected_ = false;
            activeSessionSerial_.clear();
            emit mirrorActiveChanged();
            emit pipeWireRunningChanged();
            emit frameCleared();
            statusText_ = message.isEmpty()
                ? QStringLiteral("Session failed")
                : QStringLiteral("Session ended: %1").arg(message);
            emit statusTextChanged();
            if (wasActive) {
                emit notificationRequested(statusText_);
            }
            break;
        }
        case AMIRROR_STATUS_RECONNECTING:
            if (kernel_ && sessionId_ > 0) (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionFocus)}, {QStringLiteral("action"), QStringLiteral("update")}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}, {QStringLiteral("status"), QStringLiteral("reconnecting")}});
            sessionConnected_ = false;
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

void AmirrorBackend::stopMirrorThreads(bool asyncTeardown) {
    std::thread prevTeardown;
    std::thread oldStart;
    std::thread oldDecode;
    std::unique_ptr<CallbackTag> oldTag;
    bool wasRecording = false;
    {
        std::lock_guard<std::mutex> lock(lifecycleMutex_);
        ++flexResizeGen_;
        pendingFlexResize_ = QSize(0, 0);
        lastAppliedFlexSize_ = QSize(0, 0);
        wasRecording = isRecording_;
        isRecording_ = false;
        lastReportedRecordingId_ = 0;
        sessionGeneration_.fetch_add(1, std::memory_order_acq_rel);
        sessionStopRequested_.store(true, std::memory_order_release);
        sessionConnected_ = false;
        sessionStartedWithAudio_ = false;
        activeSessionAudioEnabled_ = false;
        activeSessionAutoReconnect_ = false;
        activeSessionClipboardSyncMode_ = QStringLiteral("off");
        lastLocalClip_.clear();
        prevTeardown = std::move(pendingTeardown_);
        oldStart = std::move(startThread_);
        oldDecode = std::move(decodeThread_);
        oldTag = std::move(activeCbTag_);
    }
    pktCv_.notify_all();
    audioHook_.stop();
    {
        std::lock_guard<std::mutex> guard(latestFrameMutex_);
        latestFrame_ = QImage();
    }

    const uint64_t sid = sessionId_;
    auto owner = kernel_;
    if (wasRecording) {
        emit recordingChanged();
        if (sid > 0 && owner) {
            (void)amirror_session_stop_recording(sid);
            const auto out = readRecordingOutcomeViaCore(owner, sid);
            if (!out.message.isEmpty()) {
                statusText_ = out.message;
                emit statusTextChanged();
                emit notificationRequested(out.message);
            }
        }
    }

    auto teardown = [owner, sid, prev = std::move(prevTeardown), s = std::move(oldStart), d = std::move(oldDecode), t = std::move(oldTag)]() mutable {
        if (prev.joinable()) {
            prev.join();
        }
        if (sid > 0 && owner) {
            amirror_session_stop(sid);
            amirror_set_video_callback(sid, nullptr, nullptr);
            amirror_set_status_callback(sid, nullptr, nullptr);
        }
        if (s.joinable()) {
            s.join();
        }
        if (d.joinable()) {
            d.join();
        }
        t.reset();
    };

    if (asyncTeardown) {
        std::lock_guard<std::mutex> lock(lifecycleMutex_);
        pendingTeardown_ = std::thread(std::move(teardown));
    } else {
        teardown();
    }

    {
        std::lock_guard<std::mutex> guard(pktMutex_);
        pktQueue_.clear();
    }
    frameEmitPending_.store(false, std::memory_order_release);
}

QString AmirrorBackend::startMirrorRequested() {
    if (mirrorActive_) { stopMirroring(); return QStringLiteral("Mirroring stopped"); }
    return startMirrorForSerial(QString());
}
QString AmirrorBackend::startMirrorForSerial(const QString& serialOverride) {
    if (!demoH264Path_.isEmpty()) {
        if (loadDemoH264(demoH264Path_)) {
            return statusText_;
        }
    }
    const DeviceEntry* e = nullptr;
    if (!serialOverride.isEmpty()) {
        for (int i = 0; i < deviceModel_.rowCount(); ++i) {
            if (const auto* row = deviceModel_.entryAt(i); row && row->serial == serialOverride) { e = row; break; }
        }
    } else {
        e = deviceModel_.entryAt(selectedIndex_);
    }
    if (!e || !e->online) {
        cameraMode_ = false; cameraTorch_ = false; emit cameraStateChanged();
        const QString msg = QStringLiteral("Select an online Android device first.");
        emit notificationRequested(msg);
        return msg;
    }
    if (!kernel_ || sessionId_ == 0) { cameraMode_ = false; cameraTorch_ = false; emit cameraStateChanged(); const QString m = QStringLiteral("Core kernel unavailable."); emit notificationRequested(m); return m; }
    const QString jarPath = findScrcpyServerJar();
    if (jarPath.isEmpty()) { cameraMode_ = false; cameraTorch_ = false; emit cameraStateChanged(); statusText_ = QStringLiteral("scrcpy-server 5.0.1 jar not found — set AMIRROR_SCRCPY_SERVER_PATH."); emit statusTextChanged(); emit notificationRequested(statusText_); return statusText_; }
    const QString adbPath = locateAdbExecutable();
    if (adbPath.isEmpty()) { cameraMode_ = false; cameraTorch_ = false; emit cameraStateChanged(); statusText_ = QStringLiteral("adb was not found on PATH or standard SDK locations."); emit statusTextChanged(); emit notificationRequested(statusText_); return statusText_; }
    stopMirrorThreads(/*asyncTeardown=*/false); emit frameCleared();
    const uint64_t gen = sessionGeneration_.fetch_add(1, std::memory_order_acq_rel) + 1;
    sessionStopRequested_.store(false, std::memory_order_release);
    QString cfgQuality = videoQuality_, cfgClip = clipboardSyncMode_; int cfgFps = targetFps_; bool cfgAudio = audioEnabled_, cfgAwake = keepPhoneScreenAwake_, cfgRecon = autoReconnect_;
    if (!serialOverride.isEmpty()) {
        QJsonObject ps; const bool has = prefsGetViaCore(nullptr, &ps, nullptr) && !e->hardwareSerial.isEmpty() && ps.contains(e->hardwareSerial);
        const QJsonObject p = has ? ps.value(e->hardwareSerial).toObject() : defaultProfileJson();
        cfgQuality = p.value(QStringLiteral("mirror_video_quality")).toString(defaultVideoQuality_); cfgFps = p.value(QStringLiteral("mirror_fps")).toInt(defaultTargetFps_);
        cfgAudio = p.value(QStringLiteral("mirror_audio_enabled")).toBool(defaultAudioEnabled_); cfgAwake = p.value(QStringLiteral("mirror_keep_phone_screen_awake")).toBool(defaultKeepPhoneScreenAwake_);
        cfgRecon = p.value(QStringLiteral("mirror_auto_reconnect")).toBool(defaultAutoReconnect_); cfgClip = has ? p.value(QStringLiteral("mirror_clipboard_sync_mode")).toString(defaultClipboardSyncMode_) : defaultClipboardSyncMode_;
    }

    activeSessionSerial_ = e->serial;
    const bool audioOn = !cameraMode_ && cfgAudio;
    activeSessionClipboardSyncMode_ = cameraMode_ ? QStringLiteral("off") : cfgClip;
    activeSessionAutoReconnect_ = !cameraMode_ && cfgRecon;
    activeSessionAudioEnabled_ = audioOn;
    sessionStartedWithAudio_ = audioOn;
    sessionConnected_ = false;
    lastLocalClip_.clear();

    QJsonObject cfgReq{
        {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionBuildConfig)},
        {QStringLiteral("adb_path"), adbPath}, {QStringLiteral("port"), 5037},
        {QStringLiteral("serial"), e->serial}, {QStringLiteral("hardware_serial"), e->hardwareSerial},
        {QStringLiteral("server_jar_path"), jarPath}, {QStringLiteral("clipboard_agent_available"), false},
        {QStringLiteral("overrides"), QJsonObject{
            {QStringLiteral("video_quality"), cfgQuality}, {QStringLiteral("max_fps"), qMax(1, cfgFps)},
            {QStringLiteral("audio_enabled"), audioOn}, {QStringLiteral("stay_awake"), !cameraMode_ && cfgAwake},
            {QStringLiteral("auto_reconnect"), !cameraMode_ && cfgRecon},
        }},
    };
    if (cameraMode_) {
        const QString facing = cameraFacing_ == QStringLiteral("front") ? QStringLiteral("front") : QStringLiteral("back");
        cfgReq.insert(QStringLiteral("camera_config"), QJsonObject{{QStringLiteral("facing"), facing}, {QStringLiteral("torch"), facing == QStringLiteral("back") && cameraTorch_}});
    } else if (flexDisplay_) {
        int fw = 720, fh = 1280;
        const double sw = lastStageSize_.width() > 0 ? lastStageSize_.width() : 360.0;
        const double sh = lastStageSize_.height() > 0 ? lastStageSize_.height() : 640.0;
        (void)normalizeFlexDisplayViaCore(sw, sh, lastStageDpr_ > 0 ? lastStageDpr_ : 2.0, &fw, &fh);
        cfgReq.insert(QStringLiteral("new_display"), QJsonObject{{QStringLiteral("width"), fw}, {QStringLiteral("height"), fh}, {QStringLiteral("dpi"), 240}, {QStringLiteral("flex_display"), true}, {QStringLiteral("no_vd_destroy_content"), false}});
    }
    const QJsonObject buildResp = dispatchJsonObject(kernel_, cfgReq);
    if (!buildResp.value(QStringLiteral("ok")).toBool(false)) {
        cameraMode_ = false; cameraTorch_ = false; emit cameraStateChanged();
        const QString msg = buildResp.value(QStringLiteral("error")).toString(QStringLiteral("Invalid session configuration."));
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
        return msg;
    }
    const QJsonObject cfg = buildResp.value(QStringLiteral("config")).toObject();
    const QByteArray cfgBytes = QJsonDocument(cfg).toJson(QJsonDocument::Compact);
    QJsonObject regObj{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionFocus)}, {QStringLiteral("action"), QStringLiteral("register")}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}, {QStringLiteral("serial"), e->serial}, {QStringLiteral("hardware_serial"), e->hardwareSerial}, {QStringLiteral("status"), QStringLiteral("connecting")}};
    for (const char* k : {"audio_enabled", "audio_source", "audio_dup", "video_codec"}) if (cfg.contains(QLatin1String(k))) regObj.insert(QLatin1String(k), cfg.value(QLatin1String(k)));
    (void)dispatchJsonObject(kernel_, regObj);
    (void)dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionSetAudio)}, {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)}, {QStringLiteral("muted"), !audioOn}});

    activeCbTag_ = std::make_unique<CallbackTag>(CallbackTag{this, gen});
    amirror_set_video_callback(sessionId_, &AmirrorBackend::onVideoPacketCallback, activeCbTag_.get());
    amirror_set_status_callback(sessionId_, &AmirrorBackend::onStatusCallback, activeCbTag_.get());

    decodeThread_ = std::thread([this, gen]() { decodeLoop(gen); });

    const uint64_t sid = sessionId_;
    auto alive = alive_;
    QPointer<AmirrorBackend> self(this);
    startThread_ = std::thread([this, self, alive, gen, sid, cfgBytes, audioOn]() {
        if (sessionStopRequested_.load(std::memory_order_acquire) ||
            gen != sessionGeneration_.load(std::memory_order_acquire)) {
            return;
        }
        if (audioOn) {
            (void)audioHook_.start(sid);
        }
        if (sessionStopRequested_.load(std::memory_order_acquire) ||
            gen != sessionGeneration_.load(std::memory_order_acquire)) {
            audioHook_.stop();
            return;
        }
        const int32_t rc = amirror_session_start(
            sid,
            reinterpret_cast<const uint8_t*>(cfgBytes.constData()),
            static_cast<size_t>(cfgBytes.size())
        );
        if (rc == 0 && (sessionStopRequested_.load(std::memory_order_acquire) ||
                        gen != sessionGeneration_.load(std::memory_order_acquire))) {
            audioHook_.stop();
            amirror_session_stop(sid);
            return;
        }
        if (rc != 0 && alive->load(std::memory_order_acquire) && self) {
            audioHook_.stop();
            QMetaObject::invokeMethod(
                self.data(),
                [self, alive, gen, rc]() {
                    if (!alive->load(std::memory_order_acquire) || !self) return;
                    if (gen != self->sessionGeneration_.load(std::memory_order_acquire)) return;
                    if (self->kernel_ && self->sessionId_ > 0) (void)dispatchJsonObject(self->kernel_, QJsonObject{{QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionFocus)}, {QStringLiteral("action"), QStringLiteral("close")}, {QStringLiteral("session_id"), static_cast<qint64>(self->sessionId_)}});
                    self->mirrorActive_ = false;
                    self->cameraMode_ = false; self->cameraTorch_ = false; emit self->cameraStateChanged();
                    self->sessionConnected_ = false;
                    self->activeSessionSerial_.clear();
                    emit self->mirrorActiveChanged();
                    emit self->pipeWireRunningChanged();
                    self->statusText_ = QStringLiteral("Session start failed (rc=%1)").arg(rc);
                    emit self->statusTextChanged();
                    emit self->notificationRequested(self->statusText_);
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
    stopMirrorThreads(/*asyncTeardown=*/true);
    if (kernel_ && sessionId_ > 0) {
        (void)dispatchJsonObject(kernel_, QJsonObject{
            {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kSessionFocus)},
            {QStringLiteral("action"), QStringLiteral("close")},
            {QStringLiteral("session_id"), static_cast<qint64>(sessionId_)},
        });
    }
    mirrorActive_ = false;
    cameraMode_ = false; cameraTorch_ = false; emit cameraStateChanged();
    if (isRecording_) { isRecording_ = false; emit recordingChanged(); }
    activeSessionSerial_.clear();
    emit mirrorActiveChanged();
    emit pipeWireRunningChanged();
    emit frameCleared();
    statusText_ = QStringLiteral("Mirroring stopped");
    emit statusTextChanged();
    emit notificationRequested(QStringLiteral("Mirroring stopped."));
}

void AmirrorBackend::toggleCameraMode() {
    if (cameraMode_ && mirrorActive_) { stopMirroring(); return; }
    if (mirrorActive_) stopMirroring();
    flexDisplay_ = false; cameraMode_ = true; cameraFacing_ = QStringLiteral("back"); cameraTorch_ = false; emit cameraStateChanged();
    (void)startMirrorForSerial(QString());
}
void AmirrorBackend::flipCamera() {
    if (!cameraMode_) return; const QString t = activeSessionSerial_, nf = cameraFacing_ == QStringLiteral("front") ? QStringLiteral("back") : QStringLiteral("front"); const bool live = mirrorActive_;
    if (live && t.isEmpty()) return; if (live) stopMirroring(); cameraMode_ = true; cameraFacing_ = nf; cameraTorch_ = false; emit cameraStateChanged(); if (live) (void)startMirrorForSerial(t);
}
void AmirrorBackend::toggleCameraTorch() {
    if (!cameraMode_ || cameraFacing_ != QStringLiteral("back")) return; const QString t = activeSessionSerial_, f = cameraFacing_; const bool nt = !cameraTorch_, live = mirrorActive_;
    if (live && t.isEmpty()) return; if (live) stopMirroring(); cameraMode_ = true; cameraFacing_ = f; cameraTorch_ = nt; emit cameraStateChanged(); if (live) (void)startMirrorForSerial(t);
}
void AmirrorBackend::toggleFlexDisplay() {
    const QString t = activeSessionSerial_; const bool nf = !flexDisplay_, live = mirrorActive_;
    if (live && t.isEmpty()) return; if (live) stopMirroring(); cameraMode_ = false; cameraTorch_ = false; flexDisplay_ = nf; if (!nf) lastAppliedFlexSize_ = QSize(0, 0); emit cameraStateChanged(); if (live) (void)startMirrorForSerial(t);
}
void AmirrorBackend::toggleRecording() {
    if (sessionId_ == 0 || (!mirrorActive_ && !isRecording_)) {
        emit notificationRequested(QStringLiteral("Start mirroring before recording."));
        return;
    }
    if (isRecording_) {
        const int32_t rc = amirror_session_stop_recording(sessionId_);
        if (rc != 0) {
            isRecording_ = false;
            emit recordingChanged();
            emit notificationRequested(QStringLiteral("Stop recording failed (rc=%1).").arg(rc));
        } else {
            const auto out = readRecordingOutcomeViaCore(kernel_, sessionId_);
            if (out.lastFinalizedId > lastReportedRecordingId_) {
                lastReportedRecordingId_ = out.lastFinalizedId;
            }
            if (!out.active) {
                isRecording_ = false;
                emit recordingChanged();
                if (!out.message.isEmpty()) {
                    statusText_ = out.message;
                    emit statusTextChanged();
                }
            }
            if (!out.message.isEmpty()) {
                emit notificationRequested(out.message);
            }
        }
        return;
    }
    QString base = QStandardPaths::writableLocation(QStandardPaths::MoviesLocation);
    if (base.isEmpty()) base = QStandardPaths::writableLocation(QStandardPaths::DownloadLocation);
    if (base.isEmpty()) base = QDir::homePath();
    const QString dirPath = base + QStringLiteral("/aMirror");
    if (!QDir().mkpath(dirPath)) {
        emit notificationRequested(QStringLiteral("Failed to create recording folder."));
        return;
    }
    const QString filePath = uniqueCapturePath(dirPath, QStringLiteral("mp4"));
    const QByteArray utf8 = filePath.toUtf8();
    const int32_t rc = amirror_session_start_recording(sessionId_, reinterpret_cast<const uint8_t*>(utf8.constData()), static_cast<size_t>(utf8.size()));
    if (rc == 0) {
        isRecording_ = true;
        emit recordingChanged();
        statusText_ = QStringLiteral("Recording to %1").arg(filePath);
        emit statusTextChanged();
        emit notificationRequested(QStringLiteral("Recording started: %1").arg(filePath));
    } else {
        emit notificationRequested(QStringLiteral("Could not start recording (rc=%1).").arg(rc));
    }
}
void AmirrorBackend::saveScreenshot() {
    const QImage img = latestDecodedFrame();
    if (img.isNull()) {
        emit notificationRequested(QStringLiteral("No video frame available yet."));
        return;
    }
    QString base = QStandardPaths::writableLocation(QStandardPaths::PicturesLocation);
    if (base.isEmpty()) base = QStandardPaths::writableLocation(QStandardPaths::DownloadLocation);
    if (base.isEmpty()) base = QDir::homePath();
    const QString dirPath = base + QStringLiteral("/aMirror");
    if (!QDir().mkpath(dirPath)) {
        emit notificationRequested(QStringLiteral("Failed to create screenshot folder."));
        return;
    }
    const QString filePath = uniqueCapturePath(dirPath, QStringLiteral("png"));
    if (img.save(filePath, "PNG")) {
        emit notificationRequested(QStringLiteral("Saved screenshot: %1").arg(filePath));
    } else {
        emit notificationRequested(QStringLiteral("Failed to save screenshot."));
    }
}
void AmirrorBackend::copyScreenshot() {
    const QImage img = latestDecodedFrame();
    if (img.isNull()) {
        emit notificationRequested(QStringLiteral("No video frame available yet."));
        return;
    }
    if (auto* cb = QApplication::clipboard()) {
        cb->setImage(img);
        emit notificationRequested(QStringLiteral("Screenshot copied to clipboard."));
    } else {
        emit notificationRequested(QStringLiteral("Clipboard unavailable."));
    }
}
bool AmirrorBackend::normalizeFlexDisplayViaCore(double w, double h, double s, int* outW, int* outH) const {
    if (!kernel_) return false;
    const auto r = dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QStringLiteral("geometry_normalize_flex")}, {QStringLiteral("width_pt"), w}, {QStringLiteral("height_pt"), h}, {QStringLiteral("scale"), s}});
    if (!r.value(QStringLiteral("ok")).toBool(false)) return false;
    if (outW) *outW = r.value(QStringLiteral("width")).toInt(); if (outH) *outH = r.value(QStringLiteral("height")).toInt();
    return true;
}
bool AmirrorBackend::computePinchPointsViaCore(double cx, double cy, double hs, double a, uint32_t vw, uint32_t vh, double* x1, double* y1, double* x2, double* y2) const {
    if (!kernel_) return false;
    const auto r = dispatchJsonObject(kernel_, QJsonObject{{QStringLiteral("op"), QStringLiteral("geometry_pinch_points")}, {QStringLiteral("cx"), cx}, {QStringLiteral("cy"), cy}, {QStringLiteral("half_span"), hs}, {QStringLiteral("angle_rad"), a}, {QStringLiteral("video_w"), static_cast<qint64>(vw)}, {QStringLiteral("video_h"), static_cast<qint64>(vh)}});
    if (!r.value(QStringLiteral("ok")).toBool(false)) return false;
    const auto p1 = r.value(QStringLiteral("p1")).toObject(), p2 = r.value(QStringLiteral("p2")).toObject();
    if (x1) *x1 = p1.value(QStringLiteral("x")).toDouble(); if (y1) *y1 = p1.value(QStringLiteral("y")).toDouble();
    if (x2) *x2 = p2.value(QStringLiteral("x")).toDouble(); if (y2) *y2 = p2.value(QStringLiteral("y")).toDouble();
    return true;
}
void AmirrorBackend::notifyStageResized(double w, double h, double dpr) {
    if (w > 0 && h > 0) { lastStageSize_ = QSizeF(w, h); lastStageDpr_ = dpr > 0 ? dpr : 1.0; }
    if (!flexDisplay_ || cameraMode_ || !mirrorActive_ || sessionId_ == 0) return;
    const uint64_t gen = ++flexResizeGen_; auto alive = alive_; QPointer<AmirrorBackend> self(this);
    QTimer::singleShot(200, this, [self, alive, gen, w, h, dpr]() {
        if (!alive->load(std::memory_order_acquire) || !self || self->flexResizeGen_ != gen || !self->flexDisplay_ || !self->mirrorActive_) return;
        int tw = 0, th = 0; if (!self->normalizeFlexDisplayViaCore(w, h, dpr > 0 ? dpr : 1.0, &tw, &th)) return;
        if (!self->sessionConnected_) { self->pendingFlexResize_ = QSize(tw, th); return; }
        amirror_input_event_t evt{}; evt.session_id = self->sessionId_; evt.kind = AMIRROR_INPUT_DISPLAY_ACTION; evt.action = kDisplayActionResizeDisplay; evt.arg0 = tw; evt.arg1 = th;
        if (amirror_send_input(&evt) != 0) { self->pendingFlexResize_ = QSize(tw, th); return; }
        self->lastAppliedFlexSize_ = QSize(tw, th);
        self->pendingFlexResize_ = QSize(0, 0);
        QTimer::singleShot(3000, self.data(), [self, alive, gen, tw, th]() {
            if (!alive->load(std::memory_order_acquire) || !self || self->flexResizeGen_ != gen || !self->flexDisplay_ || !self->mirrorActive_) return;
            QSize cur; { std::lock_guard<std::mutex> guard(self->latestFrameMutex_); cur = self->lastFrameSize_; }
            if (qAbs(cur.width() - tw) > 2 || qAbs(cur.height() - th) > 2) { amirror_input_event_t rst{}; rst.session_id = self->sessionId_; rst.kind = AMIRROR_INPUT_DISPLAY_ACTION; rst.action = kDisplayActionResetVideo; (void)amirror_send_input(&rst); }
        });
    });
}
void AmirrorBackend::sendPinchGesture(int phase, double cx, double cy, double f, int fw, int fh, double sw, double sh, double deltaRotRad) {
    if (sessionId_ == 0 || cameraMode_ || fw <= 0 || fh <= 0) return;
    double nx = cx, ny = cy;
    if (sw > 0.0 && sh > 0.0 && !mapPointerToNormalized(cx, cy, sw, sh, fw, fh, &nx, &ny)) return;
    auto solver = [this](double a, double b, double s, double r, uint32_t w, uint32_t h, double* x1, double* y1, double* x2, double* y2) { return computePinchPointsViaCore(a, b, s, r, w, h, x1, y1, x2, y2); };
    const auto pts = phase == 0 ? pinchTracker_.begin(nx, ny, fw, fh, solver) : (phase == 1 ? pinchTracker_.scale(f, solver, deltaRotRad) : pinchTracker_.end(solver));
    for (const auto& pt : pts) {
        uint8_t pid[8]; std::memcpy(pid, &pt.pointerId, 8);
        amirror_input_event_t evt{}; evt.session_id = sessionId_; evt.kind = AMIRROR_INPUT_TOUCH; evt.action = pt.action; evt.arg0 = fw; evt.arg1 = fh; evt.x = pt.nx; evt.y = pt.ny; evt.data = pid; evt.len = 8; (void)amirror_send_input(&evt);
    }
}

void AmirrorBackend::sendText(const QString& text) {
    if (text.isEmpty() || cameraMode_) {
        return;
    }
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e || !e->online) {
        emit notificationRequested(QStringLiteral("Select an online device to send text."));
        return;
    }
    const QByteArray utf8 = text.toUtf8();
    // Only inject into the live session when connected AND selected device matches the active session!
    if (sessionConnected_ &&
        demoH264Path_.isEmpty() &&
        sessionId_ > 0 &&
        e->serial == activeSessionSerial_) {
        const int32_t rc = amirror_session_inject_text(
            sessionId_,
            reinterpret_cast<const uint8_t*>(utf8.constData()),
            static_cast<size_t>(utf8.size())
        );
        if (rc == 0) {
            emit sendTextSucceeded();
            emit notificationRequested(QStringLiteral("Sent text to Android."));
        } else {
            emit notificationRequested(QStringLiteral("Send Text failed (rc=%1).").arg(rc));
        }
        return;
    }
    const QString jarPath = findScrcpyServerJar();
    if (jarPath.isEmpty()) {
        emit notificationRequested(QStringLiteral("Start mirroring or set AMIRROR_SCRCPY_SERVER_PATH to send text."));
        return;
    }
    const QString adbPath = locateAdbExecutable();
    if (adbPath.isEmpty()) {
        emit notificationRequested(QStringLiteral("adb was not found on PATH or standard SDK locations."));
        return;
    }
    auto owner = kernel_;
    auto alive = alive_;
    QPointer<AmirrorBackend> self(this);
    const QString serial = e->serial;
    spawnTrackedThread([self, owner, alive, adbPath, serial, jarPath, text]() {
        const QJsonObject cmd{
            {QStringLiteral("op"), QStringLiteral("send_clipboard_text")},
            {QStringLiteral("adb_path"), adbPath},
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
        if (!alive->load(std::memory_order_acquire) || !self) return;
        QMetaObject::invokeMethod(
            self.data(),
            [self, alive, ok, err]() {
                if (!alive->load(std::memory_order_acquire) || !self) return;
                if (ok) {
                    emit self->sendTextSucceeded();
                    emit self->notificationRequested(QStringLiteral("Sent text to Android."));
                } else {
                    emit self->notificationRequested(QStringLiteral("Send Text failed: %1").arg(err));
                }
            },
            Qt::QueuedConnection
        );
    });
}

bool AmirrorBackend::validateClipboardImageViaKernel(const QByteArray& pngBytes, QString* outError) const {
    if (!kernel_) {
        if (outError) *outError = QStringLiteral("Core library unavailable.");
        return false;
    }
    const QJsonObject cmd{
        {QStringLiteral("op"), QStringLiteral("clip_image_validate")},
        {QStringLiteral("png_b64"), QString::fromLatin1(pngBytes.toBase64())},
    };
    const auto resp = QJsonDocument::fromJson(
        dispatchJson(QJsonDocument(cmd).toJson(QJsonDocument::Compact))
    ).object();
    if (resp.value(QStringLiteral("ok")).toBool(false)) {
        return true;
    }
    if (outError) {
        *outError = resp.value(QStringLiteral("error")).toString(QStringLiteral("Invalid PNG clipboard payload."));
    }
    return false;
}

void AmirrorBackend::sendClipboardImage() {
    if (cameraMode_) {
        emit notificationRequested(QStringLiteral("Clipboard is disabled in Phone Camera mode."));
        return;
    }
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e || !e->online) {
        const QString msg = QStringLiteral("Connect an online Android device first.");
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
        return;
    }
    if (clipboardSyncMode_ != QStringLiteral("textAndImages")) {
        const QString msg = QStringLiteral("Select Text & Images mode in Settings first.");
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
        return;
    }
    if (!kernel_) {
        const QString msg = QStringLiteral("Core library unavailable.");
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
        return;
    }
    auto* cb = QApplication::clipboard();
    if (!cb) {
        emit notificationRequested(QStringLiteral("Clipboard unavailable."));
        return;
    }
    const QMimeData* mime = cb->mimeData();
    const QStringList formats = mime ? mime->formats() : QStringList{};
    bool isSensitive = false;
    if (mime && mime->hasFormat(QStringLiteral("x-kde-passwordManagerHint"))) {
        const QByteArray hint = mime->data(QStringLiteral("x-kde-passwordManagerHint")).toLower();
        if (hint.isEmpty() || hint == "secret" || hint == "true" || hint == "1") {
            isSensitive = true;
        }
    }
    QJsonArray preTypes;
    for (const auto& t : formats) preTypes.append(t);
    if (preTypes.isEmpty()) preTypes.append(QStringLiteral("image/png"));
    // Enforce Rust pre-read clipboard privacy check BEFORE reading or PNG-encoding image bytes.
    const QJsonObject privResp = dispatchJsonObject(kernel_, QJsonObject{
        {QStringLiteral("op"), QStringLiteral("clip_privacy_check")},
        {QStringLiteral("mode"), clipboardSyncMode_},
        {QStringLiteral("types"), preTypes},
        {QStringLiteral("is_screen_locked"), false},
        {QStringLiteral("is_sensitive"), isSensitive},
        {QStringLiteral("is_image"), true},
    });
    if (!privResp.value(QStringLiteral("allowed")).toBool(false)) {
        const QString msg = trKey(QStringLiteral("clip_img_blocked"));
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
        return;
    }
    const QString adbPath = locateAdbExecutable();
    if (adbPath.isEmpty()) {
        const QString msg = trKey(QStringLiteral("clip_img_no_adb"));
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
        return;
    }
    const QString helperApk = findImageClipboardHelperApk();
    if (helperApk.isEmpty()) {
        const QString msg = trKey(QStringLiteral("clip_img_no_apk"));
        statusText_ = msg;
        emit statusTextChanged();
        emit notificationRequested(msg);
        return;
    }
    const QImage img = cb->image();
    QString err;
    const QByteArray pngBytes = encodeImageToPng(img, &err);
    if (pngBytes.isEmpty()) {
        statusText_ = err;
        emit statusTextChanged();
        emit notificationRequested(err);
        return;
    }
    const QString serial = e->serial;
    const QString hwSerial = e->hardwareSerial;
    const QString displayName = e->displayName;
    const QString pngB64 = QString::fromLatin1(pngBytes.toBase64());
    statusText_ = trKey(QStringLiteral("clip_img_sending_fmt")).replace(QStringLiteral("{name}"), displayName);
    emit statusTextChanged();
    emit notificationRequested(statusText_);

    QJsonArray typesArr;
    for (const auto& t : formats) typesArr.append(t);
    if (typesArr.isEmpty()) typesArr.append(QStringLiteral("image/png"));

    auto owner = kernel_;
    auto alive = alive_;
    QPointer<AmirrorBackend> self(this);
    const QString syncMode = clipboardSyncMode_;
    spawnTrackedThread([self, owner, alive, adbPath, helperApk, serial, hwSerial, displayName, pngB64, typesArr, isSensitive, syncMode]() {
        QJsonObject req{
            {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kClipboardHostChanged)},
            {QStringLiteral("adb_path"), adbPath},
            {QStringLiteral("port"), 5037},
            {QStringLiteral("serial"), serial},
            {QStringLiteral("apk_path"), helperApk},
            {QStringLiteral("png_b64"), pngB64},
            {QStringLiteral("types"), typesArr},
            {QStringLiteral("sync_mode"), syncMode},
            {QStringLiteral("is_sensitive"), isSensitive},
            {QStringLiteral("window_focused"), true},
            {QStringLiteral("manual_trigger"), true},
        };
        if (!hwSerial.isEmpty()) req.insert(QStringLiteral("hw_serial"), hwSerial);
        const auto pResp = QJsonDocument::fromJson(
            dispatchWithOwner(owner, QJsonDocument(req).toJson(QJsonDocument::Compact))
        ).object();
        const bool ok = pResp.value(QStringLiteral("ok")).toBool(false) &&
                        pResp.value(QStringLiteral("allowed")).toBool(false);
        const QString failMsg = pResp.value(QStringLiteral("error")).toString(
            pResp.value(QStringLiteral("reason_i18n_key")).toString(QStringLiteral("Image upload failed"))
        );

        if (!alive->load(std::memory_order_acquire) || !self) return;
        QMetaObject::invokeMethod(
            self.data(),
            [self, alive, ok, displayName, failMsg]() {
                if (!alive->load(std::memory_order_acquire) || !self) return;
                const QString msg = ok
                    ? self->trKey(QStringLiteral("clip_img_sent_fmt")).replace(QStringLiteral("{name}"), displayName)
                    : self->trKey(QStringLiteral("clip_img_failed_fmt")).replace(QStringLiteral("{reason}"), failMsg);
                self->statusText_ = msg;
                emit self->statusTextChanged();
                emit self->notificationRequested(msg);
            },
            Qt::QueuedConnection
        );
    });
}

void AmirrorBackend::transferFile(const QString& localPathOrUrl) {
    const auto* e = deviceModel_.entryAt(selectedIndex_);
    if (!e || !e->online) {
        emit notificationRequested(QStringLiteral("Select an online device to transfer files."));
        return;
    }
    const QUrl maybeUrl(localPathOrUrl);
    const QString localPath = maybeUrl.isLocalFile() ? maybeUrl.toLocalFile() : localPathOrUrl;
    const QString adbPath = locateAdbExecutable();
    if (adbPath.isEmpty()) {
        emit notificationRequested(QStringLiteral("adb was not found on PATH or standard SDK locations."));
        return;
    }
    const QString serial = e->serial;
    auto owner = kernel_;
    auto alive = alive_;
    QPointer<AmirrorBackend> self(this);
    emit notificationRequested(QStringLiteral("Transferring file via ADB..."));
    spawnTrackedThread([self, owner, alive, adbPath, serial, localPath]() {
        const QJsonObject cmd{
            {QStringLiteral("op"), QString::fromLatin1(amirror::protocol::ops::kFilesDrop)},
            {QStringLiteral("adb_path"), adbPath},
            {QStringLiteral("port"), 5037},
            {QStringLiteral("serial"), serial},
            {QStringLiteral("paths"), QJsonArray{localPath}},
            {QStringLiteral("install_apks"), false},
            {QStringLiteral("preserve_dotfiles"), true},
        };
        const auto resp = QJsonDocument::fromJson(
            dispatchWithOwner(owner, QJsonDocument(cmd).toJson(QJsonDocument::Compact))
        ).object();
        const bool ok = resp.value(QStringLiteral("ok")).toBool(false);
        const int succeeded = resp.value(QStringLiteral("succeeded")).toInt(0);
        const int skipped = resp.value(QStringLiteral("skipped")).toInt(0);
        const int failed = resp.value(QStringLiteral("failed")).toInt(0);
        QString detail = resp.value(QStringLiteral("error")).toString();
        if (detail.isEmpty()) {
            const auto results = resp.value(QStringLiteral("results")).toArray();
            if (!results.isEmpty()) detail = results.first().toObject().value(QStringLiteral("error")).toString();
        }
        if (!alive->load(std::memory_order_acquire) || !self) return;
        QMetaObject::invokeMethod(
            self.data(),
            [self, alive, ok, succeeded, skipped, failed, detail]() {
                if (!alive->load(std::memory_order_acquire) || !self) return;
                if (ok && skipped == 0 && failed == 0) {
                    emit self->notificationRequested(QStringLiteral("Transfer complete (%1 sent).").arg(succeeded));
                } else if (ok) {
                    emit self->notificationRequested(QStringLiteral("Transfer finished (%1 sent, %2 skipped).").arg(succeeded).arg(skipped));
                } else {
                    emit self->notificationRequested(detail.isEmpty()
                        ? QStringLiteral("Transfer failed (%1 failed, %2 skipped).").arg(failed).arg(skipped)
                        : QStringLiteral("Transfer failed: %1").arg(detail));
                }
            },
            Qt::QueuedConnection
        );
    });
}

void AmirrorBackend::sendPointerInput(int action, int frameW, int frameH, double nx, double ny) {
    if (sessionId_ == 0 || cameraMode_ || frameW <= 0 || frameH <= 0) {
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

void AmirrorBackend::sendScrollInput(int frameW, int frameH, int px, int py, double dx, double dy) {
    if (sessionId_ == 0 || cameraMode_ || frameW <= 0 || frameH <= 0) {
        return;
    }
    uint8_t posBytes[8];
    const int32_t rx = qBound(0, px, frameW);
    const int32_t ry = qBound(0, py, frameH);
    std::memcpy(posBytes, &rx, 4);
    std::memcpy(posBytes + 4, &ry, 4);

    amirror_input_event_t evt{};
    evt.session_id = sessionId_;
    evt.kind = AMIRROR_INPUT_SCROLL;
    evt.action = 0;
    evt.arg0 = frameW;
    evt.arg1 = frameH;
    evt.x = dx;
    evt.y = dy;
    evt.data = posBytes;
    evt.len = sizeof(posBytes);
    (void)amirror_send_input(&evt);
}

void AmirrorBackend::sendDisplayAction(int action) {
    if (sessionId_ == 0 || cameraMode_) {
        return;
    }
    amirror_input_event_t evt{};
    evt.session_id = sessionId_;
    evt.kind = AMIRROR_INPUT_DISPLAY_ACTION;
    evt.action = static_cast<uint32_t>(action);
    (void)amirror_send_input(&evt);
}

void AmirrorBackend::sendKeyInput(int action, int androidKeycode, int metaState) {
    if (sessionId_ == 0 || cameraMode_) {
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

bool AmirrorBackend::checkKernelClipboardPrivacy(
    const QString& mode,
    bool screenLocked,
    bool isSensitive
) const {
    return checkKernelClipboardPrivacyWithMeta(
        mode,
        QStringList{QStringLiteral("text/plain")},
        screenLocked,
        isSensitive,
        false
    );
}

bool AmirrorBackend::checkKernelClipboardPrivacyWithMeta(
    const QString& mode,
    const QStringList& mimeTypes,
    bool screenLocked,
    bool isSensitive,
    bool isImage
) const {
    if (!kernel_) {
        return false;
    }
    QJsonArray typesArr;
    for (const auto& t : mimeTypes) {
        typesArr.append(t);
    }
    if (typesArr.isEmpty()) {
        typesArr.append(QStringLiteral("text/plain"));
    }
    const QJsonObject cmd{
        {QStringLiteral("op"), QStringLiteral("clip_privacy_check")},
        {QStringLiteral("mode"), mode},
        {QStringLiteral("types"), typesArr},
        {QStringLiteral("is_screen_locked"), screenLocked},
        {QStringLiteral("is_sensitive"), isSensitive},
        {QStringLiteral("is_image"), isImage},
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

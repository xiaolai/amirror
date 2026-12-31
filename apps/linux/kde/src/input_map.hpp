#pragma once

#include <QRectF>
#include <QRegularExpression>
#include <QString>
#include <Qt>
#include <algorithm>
#include <cmath>

namespace amirror::kde {

enum class MouseButtonAction {
    Touch,
    Home,
    Back,
    Ignore,
};

inline MouseButtonAction mapMouseButtonAction(Qt::MouseButton btn) {
    switch (btn) {
        case Qt::LeftButton:
            return MouseButtonAction::Touch;
        case Qt::MiddleButton:
            return MouseButtonAction::Home;
        case Qt::RightButton:
            return MouseButtonAction::Back;
        default:
            return MouseButtonAction::Ignore;
    }
}

inline QRectF aspectFitRect(double viewW, double viewH, int frameW, int frameH) {
    if (viewW <= 0.0 || viewH <= 0.0) {
        return {};
    }
    if (frameW <= 0 || frameH <= 0) {
        return QRectF(0.0, 0.0, viewW, viewH);
    }
    const double scale = std::min(viewW / static_cast<double>(frameW), viewH / static_cast<double>(frameH));
    const double rw = std::max(1.0, static_cast<double>(frameW) * scale);
    const double rh = std::max(1.0, static_cast<double>(frameH) * scale);
    return QRectF((viewW - rw) * 0.5, (viewH - rh) * 0.5, rw, rh);
}

inline bool mapPointerToNormalized(
    double x,
    double y,
    double viewW,
    double viewH,
    int frameW,
    int frameH,
    double* outNx,
    double* outNy
) {
    const QRectF fit = aspectFitRect(viewW, viewH, frameW, frameH);
    if (fit.width() <= 0.0 || fit.height() <= 0.0) {
        return false;
    }
    const double nx = std::clamp((x - fit.x()) / fit.width(), 0.0, 1.0);
    const double ny = std::clamp((y - fit.y()) / fit.height(), 0.0, 1.0);
    if (outNx) *outNx = nx;
    if (outNy) *outNy = ny;
    return true;
}

inline void mapScrollDelta(double dx, double dy, double* outSx, double* outSy) {
    if (outSx) *outSx = std::clamp(dx / 120.0, -16.0, 16.0);
    if (outSy) *outSy = std::clamp(dy / 120.0, -16.0, 16.0);
}

inline int mapQtKeyToAndroidKeycode(int qtKey) {
    if (qtKey >= Qt::Key_A && qtKey <= Qt::Key_Z) {
        return 29 + (qtKey - Qt::Key_A);
    }
    if (qtKey >= Qt::Key_0 && qtKey <= Qt::Key_9) {
        return 7 + (qtKey - Qt::Key_0);
    }
    switch (qtKey) {
        case Qt::Key_Return:
        case Qt::Key_Enter:
            return 66;
        case Qt::Key_Backspace:
            return 67;
        case Qt::Key_Delete:
            return 112;
        case Qt::Key_Tab:
        case Qt::Key_Backtab:
            return 61;
        case Qt::Key_Escape:
            return 111;
        case Qt::Key_Space:
            return 62;
        case Qt::Key_Up:
            return 19;
        case Qt::Key_Down:
            return 20;
        case Qt::Key_Left:
            return 21;
        case Qt::Key_Right:
            return 22;
        case Qt::Key_Home:
            return 122;
        case Qt::Key_End:
            return 123;
        case Qt::Key_PageUp:
            return 92;
        case Qt::Key_PageDown:
            return 93;
        case Qt::Key_Minus:
        case Qt::Key_Underscore:
            return 69;
        case Qt::Key_Equal:
        case Qt::Key_Plus:
            return 70;
        case Qt::Key_BracketLeft:
        case Qt::Key_BraceLeft:
            return 71;
        case Qt::Key_BracketRight:
        case Qt::Key_BraceRight:
            return 72;
        case Qt::Key_Backslash:
        case Qt::Key_Bar:
            return 73;
        case Qt::Key_Semicolon:
        case Qt::Key_Colon:
            return 74;
        case Qt::Key_Apostrophe:
        case Qt::Key_QuoteDbl:
            return 75;
        case Qt::Key_Slash:
        case Qt::Key_Question:
            return 76;
        case Qt::Key_Comma:
        case Qt::Key_Less:
            return 55;
        case Qt::Key_Period:
        case Qt::Key_Greater:
            return 56;
        case Qt::Key_QuoteLeft:
        case Qt::Key_AsciiTilde:
            return 68;
        case Qt::Key_Exclam:
            return 8;
        case Qt::Key_At:
            return 9;
        case Qt::Key_NumberSign:
            return 10;
        case Qt::Key_Dollar:
            return 11;
        case Qt::Key_Percent:
            return 12;
        case Qt::Key_AsciiCircum:
            return 13;
        case Qt::Key_Ampersand:
            return 14;
        case Qt::Key_Asterisk:
            return 15;
        case Qt::Key_ParenLeft:
            return 16;
        case Qt::Key_ParenRight:
            return 7;
        default:
            return -1;
    }
}

inline int mapQtModifiersToAndroidMeta(Qt::KeyboardModifiers mods) {
    int meta = 0;
    if (mods & Qt::ShiftModifier) meta |= 0x01;
    if (mods & Qt::AltModifier) meta |= 0x02;
    if (mods & Qt::ControlModifier) meta |= 0x1000;
    if (mods & Qt::MetaModifier) meta |= 0x10000;
    return meta;
}

inline bool isValidHardwareSerial(const QString& serial) {
    const QString trimmed = serial.trimmed();
    if (trimmed.isEmpty() || trimmed.size() > 128) {
        return false;
    }
    const QString lower = trimmed.toLower();
    if (lower == QStringLiteral("null") ||
        lower == QStringLiteral("unknown") ||
        lower == QStringLiteral("0000000000000000")) {
        return false;
    }
    if (lower.startsWith(QStringLiteral("emulator-"))) {
        return false;
    }
    if (trimmed.contains(QLatin1Char(':')) ||
        trimmed.contains(QStringLiteral("._adb")) ||
        trimmed.contains(QLatin1Char('\0'))) {
        return false;
    }
    static const QRegularExpression kValidRe(QStringLiteral("^[A-Za-z0-9_-]+$"));
    return kValidRe.match(trimmed).hasMatch();
}

struct BatteryStatus {
    bool valid = false;
    int level = -1;
    bool charging = false;

    QString label() const {
        if (!valid || level < 0) {
            return {};
        }
        return charging
            ? QStringLiteral("%1% • Charging").arg(level)
            : QStringLiteral("%1%").arg(level);
    }
};

inline BatteryStatus parseDumpsysBattery(const QString& output) {
    int level = -1;
    bool powered = false;
    int status = 0;
    const auto lines = output.split(QLatin1Char('\n'));
    for (const auto& raw : lines) {
        const QString line = raw.trimmed();
        if (line.startsWith(QStringLiteral("level:"))) {
            bool ok = false;
            const int n = line.mid(6).trimmed().toInt(&ok);
            if (ok && n >= 0 && n <= 100) {
                level = n;
            }
        } else if (line.startsWith(QStringLiteral("AC powered:")) ||
                   line.startsWith(QStringLiteral("USB powered:")) ||
                   line.startsWith(QStringLiteral("Wireless powered:"))) {
            const int colon = line.indexOf(QLatin1Char(':'));
            if (colon >= 0 && line.mid(colon + 1).trimmed().compare(QStringLiteral("true"), Qt::CaseInsensitive) == 0) {
                powered = true;
            }
        } else if (line.startsWith(QStringLiteral("status:"))) {
            bool ok = false;
            const int s = line.mid(7).trimmed().toInt(&ok);
            if (ok) {
                status = s;
            }
        }
    }
    if (level < 0) {
        return {};
    }
    // Android BatteryManager.BATTERY_STATUS_NOT_CHARGING == 4 overrides powered=true
    // on charge-limited plugged-in phones.
    const bool charging = (status == 4) ? false : (powered || status == 2 || status == 5);
    return BatteryStatus{true, level, charging};
}

enum class WifiAdbConnectStatus {
    Connected,
    Unauthorized,
    Failed,
};

inline constexpr int kDefaultWifiAdbPort = 5555;

inline QString unauthorizedBannerMessage() {
    return QStringLiteral("Device detected (unauthorized) \u2014 tap Allow USB debugging on your phone, then click Refresh.");
}

inline bool parseWifiAdbPort(const QString& portPart, int* outPort, QString* outError) {
    if (portPart.isEmpty() || portPart.size() > 5) {
        if (outError) *outError = QStringLiteral("Port must be a number between 1 and 65535.");
        return false;
    }
    for (QChar ch : portPart) {
        if (ch.unicode() < '0' || ch.unicode() > '9') {
            if (outError) *outError = QStringLiteral("Port must contain digits only (1\u201365535).");
            return false;
        }
    }
    bool ok = false;
    const int port = portPart.toInt(&ok);
    if (!ok || port < 1 || port > 65535) {
        if (outError) *outError = QStringLiteral("Port must be between 1 and 65535.");
        return false;
    }
    if (outPort) *outPort = port;
    return true;
}

inline bool isValidWifiAdbHost(const QString& host, QString* outError) {
    if (host.isEmpty() || host.size() > 253) {
        if (outError) *outError = QStringLiteral("Enter a valid IP address or hostname.");
        return false;
    }
    if (host.startsWith(QLatin1Char('-')) || host.startsWith(QLatin1Char('.')) || host.contains(QStringLiteral(".."))) {
        if (outError) *outError = QStringLiteral("Host contains invalid leading or repeated punctuation.");
        return false;
    }
    for (QChar ch : host) {
        const ushort u = ch.unicode();
        const bool ok = (u >= 'a' && u <= 'z') || (u >= 'A' && u <= 'Z') ||
                        (u >= '0' && u <= '9') || u == '.' || u == '_' || u == '-';
        if (!ok) {
            if (outError) *outError = QStringLiteral("Host contains unsupported or unsafe characters.");
            return false;
        }
    }
    return true;
}

inline bool normalizeWifiAdbEndpoint(
    const QString& input,
    int defaultPort,
    QString* outEndpoint,
    QString* outError
) {
    if (outEndpoint) outEndpoint->clear();
    if (outError) outError->clear();

    if (defaultPort != 0 && (defaultPort < 1 || defaultPort > 65535)) {
        if (outError) *outError = QStringLiteral("Default port must be between 1 and 65535.");
        return false;
    }

    const QString trimmed = input.trimmed();
    if (trimmed.isEmpty()) {
        if (outError) {
            *outError = (defaultPort == 0)
                ? QStringLiteral("Enter the pairing IP:port shown in Wireless debugging.")
                : QStringLiteral("Enter a device IP address or hostname.");
        }
        return false;
    }
    if (trimmed.startsWith(QLatin1Char('-'))) {
        if (outError) *outError = QStringLiteral("Host must not start with '-'.");
        return false;
    }
    for (QChar ch : trimmed) {
        if (ch.isSpace() || ch.unicode() < 0x20 || ch.unicode() == 0x7f) {
            if (outError) *outError = QStringLiteral("Endpoint must not contain whitespace or control characters.");
            return false;
        }
    }

    if (trimmed.startsWith(QLatin1Char('['))) {
        const qsizetype closeIdx = trimmed.indexOf(QLatin1Char(']'));
        if (closeIdx <= 1) {
            if (outError) *outError = QStringLiteral("Invalid IPv6 endpoint format. Use [ipv6]:port.");
            return false;
        }
        const QString ipv6 = trimmed.mid(1, closeIdx - 1);
        if (ipv6.size() > 45 || !ipv6.contains(QLatin1Char(':'))) {
            if (outError) *outError = QStringLiteral("Invalid IPv6 address inside brackets.");
            return false;
        }
        for (QChar ch : ipv6) {
            const ushort u = ch.unicode();
            const bool isHex = (u >= '0' && u <= '9') || (u >= 'a' && u <= 'f') || (u >= 'A' && u <= 'F');
            if (!isHex && u != ':') {
                if (outError) *outError = QStringLiteral("Invalid IPv6 address inside brackets.");
                return false;
            }
        }
        const QString remainder = trimmed.mid(closeIdx + 1);
        if (remainder.isEmpty()) {
            if (defaultPort == 0) {
                if (outError) *outError = QStringLiteral("Enter the pairing port after the IPv6 address (e.g. [::1]:37099).");
                return false;
            }
            if (outEndpoint) *outEndpoint = QStringLiteral("[%1]:%2").arg(ipv6).arg(defaultPort);
            return true;
        }
        if (!remainder.startsWith(QLatin1Char(':'))) {
            if (outError) *outError = QStringLiteral("Invalid IPv6 endpoint format. Use [ipv6]:port.");
            return false;
        }
        int port = 0;
        if (!parseWifiAdbPort(remainder.mid(1), &port, outError)) {
            return false;
        }
        if (outEndpoint) *outEndpoint = QStringLiteral("[%1]:%2").arg(ipv6).arg(port);
        return true;
    }

    const qsizetype firstColon = trimmed.indexOf(QLatin1Char(':'));
    if (firstColon >= 0) {
        if (trimmed.indexOf(QLatin1Char(':'), firstColon + 1) >= 0) {
            if (outError) *outError = QStringLiteral("Use [ipv6]:port format for IPv6 addresses.");
            return false;
        }
        const QString host = trimmed.left(firstColon);
        const QString portPart = trimmed.mid(firstColon + 1);
        if (!isValidWifiAdbHost(host, outError)) {
            return false;
        }
        int port = 0;
        if (!parseWifiAdbPort(portPart, &port, outError)) {
            return false;
        }
        if (outEndpoint) *outEndpoint = QStringLiteral("%1:%2").arg(host).arg(port);
        return true;
    }

    if (!isValidWifiAdbHost(trimmed, outError)) {
        return false;
    }
    if (defaultPort == 0) {
        if (outError) *outError = QStringLiteral("Enter the pairing IP:port shown in Wireless debugging (port required).");
        return false;
    }
    if (outEndpoint) *outEndpoint = QStringLiteral("%1:%2").arg(trimmed).arg(defaultPort);
    return true;
}

inline bool validatePairingCode(const QString& input, QString* outCode, QString* outError) {
    if (outCode) outCode->clear();
    if (outError) outError->clear();

    const QString trimmed = input.trimmed();
    if (trimmed.isEmpty()) {
        if (outError) *outError = QStringLiteral("Enter the 6-digit Wi-Fi pairing code.");
        return false;
    }
    QString digits;
    digits.reserve(6);
    for (QChar ch : trimmed) {
        if (ch == QLatin1Char(' ') || ch == QLatin1Char('-')) {
            continue;
        }
        if (ch.unicode() < '0' || ch.unicode() > '9') {
            if (outError) *outError = QStringLiteral("Pairing code must contain exactly 6 digits (spaces or hyphens allowed).");
            return false;
        }
        if (digits.size() == 6) {
            if (outError) *outError = QStringLiteral("Pairing code must contain exactly 6 digits.");
            return false;
        }
        digits.append(ch);
    }
    if (digits.size() != 6) {
        if (outError) *outError = QStringLiteral("Pairing code must contain exactly 6 digits.");
        return false;
    }
    if (outCode) *outCode = digits;
    return true;
}

inline WifiAdbConnectStatus classifyAdbConnectOutput(
    const QString& stdoutText,
    const QString& stderrText,
    int exitCode
) {
    const QString lower = (stdoutText + QLatin1Char('\n') + stderrText).toLower();
    if (lower.contains(QStringLiteral("failed to authenticate")) ||
        lower.contains(QStringLiteral("unauthorized"))) {
        return WifiAdbConnectStatus::Unauthorized;
    }
    if (lower.contains(QStringLiteral("failed to connect")) ||
        lower.contains(QStringLiteral("cannot connect")) ||
        lower.contains(QStringLiteral("unable to connect")) ||
        lower.contains(QStringLiteral("connection refused")) ||
        lower.contains(QStringLiteral("connection timed out")) ||
        lower.contains(QStringLiteral("timed out")) ||
        lower.contains(QStringLiteral("no route to host")) ||
        lower.contains(QStringLiteral("protocol fault"))) {
        return WifiAdbConnectStatus::Failed;
    }
    if (exitCode == 0) {
        const auto lines = lower.split(QLatin1Char('\n'), Qt::SkipEmptyParts);
        for (const auto& rawLine : lines) {
            const QString line = rawLine.trimmed();
            if (line.startsWith(QStringLiteral("connected to ")) ||
                line.startsWith(QStringLiteral("already connected to "))) {
                return WifiAdbConnectStatus::Connected;
            }
        }
    }
    return WifiAdbConnectStatus::Failed;
}

inline bool isAdbPairOutputSuccess(const QString& stdoutText, const QString& stderrText, int exitCode) {
    if (exitCode != 0) {
        return false;
    }
    const QString lower = (stdoutText + QLatin1Char('\n') + stderrText).toLower();
    if (lower.contains(QStringLiteral("failed:")) ||
        lower.contains(QStringLiteral("failed to ")) ||
        lower.contains(QStringLiteral("wrong password")) ||
        lower.contains(QStringLiteral("unable to ")) ||
        lower.contains(QStringLiteral("cannot ")) ||
        lower.contains(QStringLiteral("error:")) ||
        lower.contains(QStringLiteral("protocol fault")) ||
        lower.contains(QStringLiteral("connection refused")) ||
        lower.contains(QStringLiteral("timed out"))) {
        return false;
    }
    return lower.contains(QStringLiteral("successfully paired"));
}

}  // namespace amirror::kde

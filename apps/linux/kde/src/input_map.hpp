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
            return 69;
        case Qt::Key_Equal:
            return 70;
        case Qt::Key_BracketLeft:
            return 71;
        case Qt::Key_BracketRight:
            return 72;
        case Qt::Key_Backslash:
            return 73;
        case Qt::Key_Semicolon:
            return 74;
        case Qt::Key_Apostrophe:
            return 75;
        case Qt::Key_Slash:
            return 76;
        case Qt::Key_Comma:
            return 55;
        case Qt::Key_Period:
            return 56;
        case Qt::Key_QuoteLeft:
            return 68;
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
    return BatteryStatus{true, level, powered || status == 2 || status == 5};
}

}  // namespace amirror::kde

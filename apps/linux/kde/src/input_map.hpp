#pragma once

#include <QRectF>
#include <QRegularExpression>
#include <QString>
#include <Qt>
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <vector>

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

enum class WifiAdbConnectStatus {
    Connected,
    Unauthorized,
    Failed,
};

inline constexpr int kDefaultWifiAdbPort = 5555, kDisplayActionResizeDisplay = 6, kDisplayActionResetVideo = 7;
inline constexpr uint64_t kPinchPtrFirst = 1ULL, kPinchPtrSecond = 2ULL;

struct PinchPoint { uint64_t pointerId = 0; uint32_t action = 0; double nx = 0.0, ny = 0.0; };
struct PinchTracker {
    bool active = false; double cx = 0.5, cy = 0.5, halfSpan = 0.12, angleRad = 0.0; int vw = 1, vh = 1;
    template <typename S> std::vector<PinchPoint> pair(uint32_t action, S&& solver) const {
        double x1 = 0, y1 = 0, x2 = 0, y2 = 0;
        if (!solver(cx, cy, halfSpan, angleRad, static_cast<uint32_t>(vw), static_cast<uint32_t>(vh), &x1, &y1, &x2, &y2)) return {};
        const PinchPoint a{kPinchPtrFirst, action, x1 / vw, y1 / vh}, b{kPinchPtrSecond, action, x2 / vw, y2 / vh};
        return action == 1u ? std::vector<PinchPoint>{b, a} : std::vector<PinchPoint>{a, b};
    }
    template <typename S> std::vector<PinchPoint> begin(double x, double y, int w, int h, S&& s) {
        active = true; cx = std::clamp(x, 0.0, 1.0); cy = std::clamp(y, 0.0, 1.0); halfSpan = 0.12; angleRad = 0.0; vw = std::max(1, w); vh = std::max(1, h);
        return pair(0u, s);
    }
    template <typename S> std::vector<PinchPoint> scale(double f, S&& s, double deltaRotRad = 0.0) {
        if (!active || !std::isfinite(f)) return {};
        halfSpan = std::clamp(halfSpan * std::max(0.05, f), 0.02, 0.48);
        if (std::isfinite(deltaRotRad)) angleRad += deltaRotRad;
        return pair(2u, s);
    }
    template <typename S> std::vector<PinchPoint> end(S&& s) { if (!active) return {}; auto p = pair(1u, s); active = false; return p; }
};

}  // namespace amirror::kde

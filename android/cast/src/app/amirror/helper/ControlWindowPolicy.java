package app.amirror.helper;

import java.util.ArrayList;
import java.util.List;

final class ControlWindowPolicy {
    static final int TYPE_APPLICATION = 1;
    static final int TYPE_INPUT_METHOD = 2;
    static final int TYPE_SYSTEM = 3;
    static final int TYPE_ACCESSIBILITY_OVERLAY = 4;
    static final int TYPE_OTHER = 5;

    static final class Bounds {
        final int left;
        final int top;
        final int right;
        final int bottom;

        Bounds(int left, int top, int right, int bottom) {
            this.left = left;
            this.top = top;
            this.right = right;
            this.bottom = bottom;
        }

        boolean isEmpty() {
            return left >= right || top >= bottom;
        }

        boolean contains(Bounds other) {
            return !isEmpty() && !other.isEmpty()
                    && left <= other.left && top <= other.top
                    && right >= other.right && bottom >= other.bottom;
        }

        boolean intersects(Bounds other) {
            return !isEmpty() && !other.isEmpty()
                    && left < other.right && other.left < right
                    && top < other.bottom && other.top < bottom;
        }

        Bounds union(Bounds other) {
            if (isEmpty()) {
                return other;
            }
            if (other.isEmpty()) {
                return this;
            }
            return new Bounds(
                    Math.min(left, other.left),
                    Math.min(top, other.top),
                    Math.max(right, other.right),
                    Math.max(bottom, other.bottom));
        }
    }

    static final class WindowSnapshot {
        final int type;
        final int layer;
        final boolean onDefaultDisplay;
        final boolean active;
        final boolean focused;
        final Bounds bounds;
        final boolean passiveSystemBar;
        final boolean hasWindowPixels;

        WindowSnapshot(int type, int layer, boolean onDefaultDisplay, boolean active, boolean focused,
                       Bounds bounds, boolean passiveSystemBar, boolean hasWindowPixels) {
            this.type = type;
            this.layer = layer;
            this.onDefaultDisplay = onDefaultDisplay;
            this.active = active;
            this.focused = focused;
            this.bounds = bounds;
            this.passiveSystemBar = passiveSystemBar;
            this.hasWindowPixels = hasWindowPixels;
        }
    }

    static final class Decision {
        static final Decision REJECTED = new Decision(false, -1, false, false);

        final boolean allowed;
        final int activeIndex;
        final boolean imePresent;
        final boolean touchesIme;

        Decision(boolean allowed, int activeIndex, boolean imePresent, boolean touchesIme) {
            this.allowed = allowed;
            this.activeIndex = activeIndex;
            this.imePresent = imePresent;
            this.touchesIme = touchesIme;
        }
    }

    static Decision evaluate(List<WindowSnapshot> windows, Bounds sweep, boolean isGlobalAction) {
        int activeIndex = -1;
        int fallbackAppIndex = -1;
        int fallbackAppLayer = Integer.MIN_VALUE;
        boolean imePresent = false;
        List<WindowSnapshot> imeWindows = new ArrayList<>();

        for (int i = 0; i < windows.size(); i++) {
            WindowSnapshot window = windows.get(i);
            if (!window.onDefaultDisplay) {
                continue;
            }
            if (window.type == TYPE_ACCESSIBILITY_OVERLAY) {
                return Decision.REJECTED;
            }
            if (window.type == TYPE_INPUT_METHOD) {
                imePresent = true;
                if (!window.bounds.isEmpty()) {
                    imeWindows.add(window);
                }
                continue;
            }
            if (window.type == TYPE_APPLICATION && !window.bounds.isEmpty() && window.layer >= fallbackAppLayer) {
                fallbackAppLayer = window.layer;
                fallbackAppIndex = i;
            }
            if (window.active) {
                if (activeIndex != -1 || window.type != TYPE_APPLICATION) {
                    return Decision.REJECTED;
                }
                activeIndex = i;
            }
        }

        if (activeIndex == -1) {
            if (imePresent && fallbackAppIndex != -1) {
                // Some Android OEMs mark the soft keyboard as active while typing; anchor on the top app window.
                activeIndex = fallbackAppIndex;
            } else {
                return Decision.REJECTED;
            }
        }

        WindowSnapshot active = windows.get(activeIndex);
        if (!active.focused && !imePresent) {
            return Decision.REJECTED;
        }
        if (active.bounds.isEmpty() || !active.hasWindowPixels) {
            return Decision.REJECTED;
        }

        boolean touchesIme = false;
        if (sweep != null) {
            Bounds combinedSurface = active.bounds;
            boolean insideIme = false;
            for (WindowSnapshot ime : imeWindows) {
                if (ime.bounds.intersects(sweep)) {
                    touchesIme = true;
                }
                if (ime.bounds.contains(sweep)) {
                    insideIme = true;
                }
                combinedSurface = combinedSurface.union(ime.bounds);
            }
            boolean insideAllowedSurface = active.bounds.contains(sweep) || insideIme
                    || (imePresent && combinedSurface.contains(sweep));
            if (!insideAllowedSurface) {
                return Decision.REJECTED;
            }
        }

        for (int i = 0; i < windows.size(); i++) {
            if (i == activeIndex) {
                continue;
            }
            WindowSnapshot window = windows.get(i);
            if (!window.onDefaultDisplay || window.layer < active.layer) {
                continue;
            }
            if (window.type == TYPE_INPUT_METHOD) {
                // Soft keyboards legitimately sit above the active app window and must not lock out control.
                continue;
            }
            boolean overlapsSweep = sweep != null && window.bounds.intersects(sweep);
            boolean blocksApp = window.bounds.intersects(active.bounds) && !window.passiveSystemBar;
            if (window.focused || overlapsSweep || blocksApp) {
                return Decision.REJECTED;
            }
        }

        return new Decision(true, activeIndex, imePresent, touchesIme);
    }
}

package app.amirror.helper;

import android.accessibilityservice.AccessibilityService;
import android.accessibilityservice.GestureDescription;
import android.content.Intent;
import android.graphics.Path;
import android.graphics.Rect;
import android.os.Build;
import android.os.SystemClock;
import android.view.Display;
import android.view.ViewConfiguration;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import java.util.List;

public final class ControlService extends AccessibilityService {
    private static ControlService connected;
    private Object authorization;
    private long lastWindowChange;
    private long lastAction;
    private boolean gestureInFlight;

    static boolean isAvailable() { return connected != null; }
    static Object grant() { return connected == null ? null : connected.authorization; }

    @Override protected void onServiceConnected() {
        authorization = new Object();
        connected = this;
    }

    @Override public boolean onUnbind(Intent intent) {
        disconnect();
        return super.onUnbind(intent);
    }

    @Override public void onDestroy() {
        disconnect();
        super.onDestroy();
    }

    private void disconnect() {
        if (connected == this) {
            connected = null;
        }
        authorization = null;
    }

    @Override public void onAccessibilityEvent(AccessibilityEvent event) {
        lastWindowChange = Math.max(lastWindowChange, event.getEventTime());
    }

    @Override public void onInterrupt() { }

    static void submit(Object grant, FrameSource.Frame frame, int action, int a, int b, int c, int d) {
        ControlService service = connected;
        if (service != null && service.authorization == grant) {
            service.handle(frame, action, a, b, c, d);
        }
    }

    private void handle(FrameSource.Frame frame, int action, int a, int b, int c, int d) {
        long now = SystemClock.uptimeMillis();
        if (gestureInFlight || now - lastAction < 120 || now - lastWindowChange < 160
                || frame.timestamp + 60 < lastWindowChange || !CastService.canShare(this)) {
            return;
        }
        try {
            int x0 = frame.x(a);
            int y0 = frame.y(b);
            int x1 = frame.x(c);
            int y1 = frame.y(d);
            Rect sweep = action >= 3 ? null
                    : new Rect(Math.min(x0, x1), Math.min(y0, y1), Math.max(x0, x1) + 1, Math.max(y0, y1) + 1);
            if (action == 1) {
                sweep.set(x0, y0, x0 + 1, y0 + 1);
            }
            if (!allowedWindow(frame, sweep, action == 4)) {
                return;
            }
            if (action >= 3) {
                int navigation = action == 3 ? GLOBAL_ACTION_BACK
                        : action == 4 ? GLOBAL_ACTION_HOME : GLOBAL_ACTION_RECENTS;
                lastAction = now;
                performGlobalAction(navigation);
            } else if (visiblePath(frame, x0, y0, action == 1 ? x0 : x1, action == 1 ? y0 : y1)) {
                dispatch(action, x0, y0, x1, y1);
                lastAction = now;
            }
        } catch (RuntimeException ignored) {
            // Accessibility snapshots can disappear while the foreground window changes.
        }
    }

    private boolean allowedWindow(FrameSource.Frame frame, Rect sweep, boolean helperHome) {
        List<AccessibilityWindowInfo> windows = getWindows();
        try {
            boolean isGlobalAction = sweep == null;
            List<ControlWindowPolicy.WindowSnapshot> snapshots = new java.util.ArrayList<>(windows.size());
            for (AccessibilityWindowInfo window : windows) {
                boolean defaultDisplay = onDefaultDisplay(window);
                Rect rect = new Rect();
                window.getBoundsInScreen(rect);
                ControlWindowPolicy.Bounds bounds = new ControlWindowPolicy.Bounds(
                        rect.left, rect.top, rect.right, rect.bottom);
                int mappedType = mapWindowType(window.getType());
                boolean passiveBar = window.getType() == AccessibilityWindowInfo.TYPE_SYSTEM
                        && frame.isSystemBar(rect);
                boolean hasPixels = mappedType == ControlWindowPolicy.TYPE_APPLICATION
                        && !rect.isEmpty() && frame.hasWindowPixels(rect);
                snapshots.add(new ControlWindowPolicy.WindowSnapshot(
                        mappedType, window.getLayer(), defaultDisplay, window.isActive(), window.isFocused(),
                        bounds, passiveBar, hasPixels));
            }
            ControlWindowPolicy.Bounds sweepBounds = sweep == null ? null
                    : new ControlWindowPolicy.Bounds(sweep.left, sweep.top, sweep.right, sweep.bottom);
            ControlWindowPolicy.Decision decision = ControlWindowPolicy.evaluate(
                    snapshots, sweepBounds, isGlobalAction);
            if (!decision.allowed) {
                return false;
            }
            AccessibilityWindowInfo active = windows.get(decision.activeIndex);
            AccessibilityNodeInfo root = active.getRoot();
            if (root == null) {
                return false;
            }
            try {
                CharSequence name = root.getPackageName();
                if (name == null || !allowedPackage(name.toString(), helperHome) || !root.isVisibleToUser()) {
                    return false;
                }
                if (isGlobalAction) {
                    // Global Back/Home/Recents dismisses the soft keyboard or leaves the app without touching credentials.
                    return true;
                }
                if (focusIsProtected(root)) {
                    return false;
                }
                return decision.touchesIme || windowNodesAllow(root, sweep);
            } finally {
                root.recycle();
            }
        } finally {
            for (AccessibilityWindowInfo window : windows) {
                window.recycle();
            }
        }
    }

    private static int mapWindowType(int type) {
        switch (type) {
            case AccessibilityWindowInfo.TYPE_APPLICATION:
                return ControlWindowPolicy.TYPE_APPLICATION;
            case AccessibilityWindowInfo.TYPE_INPUT_METHOD:
                return ControlWindowPolicy.TYPE_INPUT_METHOD;
            case AccessibilityWindowInfo.TYPE_SYSTEM:
                return ControlWindowPolicy.TYPE_SYSTEM;
            case AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY:
                return ControlWindowPolicy.TYPE_ACCESSIBILITY_OVERLAY;
            default:
                return ControlWindowPolicy.TYPE_OTHER;
        }
    }

    private boolean allowedPackage(String name, boolean helperHome) {
        if (getPackageName().equals(name)) {
            return helperHome;
        }
        return !name.equals("android") && !name.equals("com.android.shell")
                && !name.contains("permissioncontroller") && !name.contains("packageinstaller")
                && !name.contains("systemui") && !name.contains("keyguard")
                && !name.contains("settings") && !name.contains("credential")
                && !name.contains("securitycenter") && !name.contains("authenticator");
    }

    private static boolean onDefaultDisplay(AccessibilityWindowInfo window) {
        return Build.VERSION.SDK_INT < 30 || window.getDisplayId() == Display.DEFAULT_DISPLAY;
    }

    private static boolean focusIsProtected(AccessibilityNodeInfo root) {
        AccessibilityNodeInfo focus = root.findFocus(AccessibilityNodeInfo.FOCUS_INPUT);
        if (focus == null) {
            return false;
        }
        try {
            return protectedNode(focus);
        } finally {
            focus.recycle();
        }
    }

    private static boolean windowNodesAllow(AccessibilityNodeInfo root, Rect sweep) {
        return inspectNode(root, sweep, new int[] {384}, 0);
    }

    private static boolean inspectNode(AccessibilityNodeInfo node, Rect sweep, int[] budget, int depth) {
        if (!node.isVisibleToUser()) {
            return true;
        }
        if (sweep != null) {
            Rect area = new Rect();
            node.getBoundsInScreen(area);
            if (!Rect.intersects(area, sweep)) {
                return true;
            }
        }
        if (--budget[0] < 0 || depth > 24 || protectedNode(node)) {
            return false;
        }
        int children = node.getChildCount();
        if (children > budget[0]) {
            return false;
        }
        for (int i = 0; i < children; i++) {
            AccessibilityNodeInfo child = node.getChild(i);
            if (child == null) {
                continue;
            }
            try {
                if (!inspectNode(child, sweep, budget, depth + 1)) {
                    return false;
                }
            } finally {
                child.recycle();
            }
        }
        return true;
    }

    private static boolean protectedNode(AccessibilityNodeInfo node) {
        return node.isPassword() || Build.VERSION.SDK_INT >= 34 && node.isAccessibilityDataSensitive();
    }

    private static boolean visiblePath(FrameSource.Frame frame, int x0, int y0, int x1, int y1) {
        for (int i = 0; i <= 12; i++) {
            int x = x0 + (x1 - x0) * i / 12;
            int y = y0 + (y1 - y0) * i / 12;
            if (!frame.visibleAt(x, y)) {
                return false;
            }
        }
        return true;
    }

    private void dispatch(int action, int x0, int y0, int x1, int y1) {
        Path path = new Path();
        path.moveTo(x0, y0);
        if (action == 2) {
            path.lineTo(x1, y1);
        } else {
            // Keep the path nonempty while Android samples the touch at the same pixel.
            path.lineTo(x0 + 0.25f, y0);
        }
        GestureDescription gesture = new GestureDescription.Builder()
                .addStroke(new GestureDescription.StrokeDescription(
                        path, 0, action == 1 ? ViewConfiguration.getTapTimeout() : 280))
                .build();
        gestureInFlight = true;
        if (!dispatchGesture(gesture, new GestureResultCallback() {
            @Override public void onCompleted(GestureDescription completed) {
                gestureInFlight = false;
            }

            @Override public void onCancelled(GestureDescription cancelled) {
                gestureInFlight = false;
            }
        }, null)) {
            gestureInFlight = false;
        }
    }
}

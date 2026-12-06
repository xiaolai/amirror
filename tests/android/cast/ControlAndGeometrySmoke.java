package app.amirror.helper;

import java.util.Arrays;
import java.util.Collections;
import java.util.List;

final class ControlAndGeometrySmoke {
    public static void main(String[] args) {
        testControlWindowPolicy();
        testFrameGeometryRecovery();
        testOledBlackPixelMask();
        System.out.println("ControlWindowPolicy IME handling, FrameGeometryState rotation/fold recovery, and OLED pixel mask passed.");
    }

    private static void testControlWindowPolicy() {
        ControlWindowPolicy.Bounds fullScreen = new ControlWindowPolicy.Bounds(0, 0, 1080, 2400);
        ControlWindowPolicy.Bounds appResized = new ControlWindowPolicy.Bounds(0, 0, 1080, 1500);
        ControlWindowPolicy.Bounds imeBounds = new ControlWindowPolicy.Bounds(0, 1500, 1080, 2400);
        ControlWindowPolicy.Bounds statusBar = new ControlWindowPolicy.Bounds(0, 0, 1080, 96);

        ControlWindowPolicy.WindowSnapshot appFull = new ControlWindowPolicy.WindowSnapshot(
                ControlWindowPolicy.TYPE_APPLICATION, 1, true, true, true, fullScreen, false, true);
        ControlWindowPolicy.WindowSnapshot appAboveIme = new ControlWindowPolicy.WindowSnapshot(
                ControlWindowPolicy.TYPE_APPLICATION, 1, true, true, true, appResized, false, true);
        ControlWindowPolicy.WindowSnapshot ime = new ControlWindowPolicy.WindowSnapshot(
                ControlWindowPolicy.TYPE_INPUT_METHOD, 5, true, false, false, imeBounds, false, false);
        ControlWindowPolicy.WindowSnapshot bar = new ControlWindowPolicy.WindowSnapshot(
                ControlWindowPolicy.TYPE_SYSTEM, 10, true, false, false, statusBar, true, false);

        ControlWindowPolicy.Bounds tapInApp = new ControlWindowPolicy.Bounds(500, 500, 501, 501);
        ControlWindowPolicy.Bounds tapOnIme = new ControlWindowPolicy.Bounds(500, 1900, 501, 1901);
        ControlWindowPolicy.Bounds dragAppToIme = new ControlWindowPolicy.Bounds(500, 1200, 501, 1800);
        ControlWindowPolicy.Bounds tapStatusBar = new ControlWindowPolicy.Bounds(500, 40, 501, 41);

        // 1. Standard app + passive status bar without IME.
        ControlWindowPolicy.Decision d1 = ControlWindowPolicy.evaluate(
                Arrays.asList(appFull, bar), tapInApp, false);
        expect(d1.allowed && d1.activeIndex == 0 && !d1.imePresent && !d1.touchesIme);
        expect(!ControlWindowPolicy.evaluate(Arrays.asList(appFull, bar), tapStatusBar, false).allowed);

        // 2. adjustPan: full-screen app + IME window above it -> tap in app, tap on IME, and global nav ALL allowed!
        List<ControlWindowPolicy.WindowSnapshot> adjustPan = Arrays.asList(appFull, ime, bar);
        ControlWindowPolicy.Decision panAppTap = ControlWindowPolicy.evaluate(adjustPan, tapInApp, false);
        expect(panAppTap.allowed && panAppTap.imePresent && !panAppTap.touchesIme);
        ControlWindowPolicy.Decision panImeTap = ControlWindowPolicy.evaluate(adjustPan, tapOnIme, false);
        expect(panImeTap.allowed && panImeTap.imePresent && panImeTap.touchesIme);
        ControlWindowPolicy.Decision panBack = ControlWindowPolicy.evaluate(adjustPan, null, true);
        expect(panBack.allowed && panBack.imePresent);

        // 3. adjustResize: app shrunk above IME -> tap in app, tap on IME keys, drag across both, and global nav ALL allowed!
        List<ControlWindowPolicy.WindowSnapshot> adjustResize = Arrays.asList(appAboveIme, ime, bar);
        ControlWindowPolicy.Decision resizeAppTap = ControlWindowPolicy.evaluate(adjustResize, tapInApp, false);
        expect(resizeAppTap.allowed && resizeAppTap.imePresent && !resizeAppTap.touchesIme);
        ControlWindowPolicy.Decision resizeImeTap = ControlWindowPolicy.evaluate(adjustResize, tapOnIme, false);
        expect(resizeImeTap.allowed && resizeImeTap.imePresent && resizeImeTap.touchesIme);
        ControlWindowPolicy.Decision resizeDrag = ControlWindowPolicy.evaluate(adjustResize, dragAppToIme, false);
        expect(resizeDrag.allowed && resizeDrag.imePresent && resizeDrag.touchesIme);
        ControlWindowPolicy.Decision resizeBack = ControlWindowPolicy.evaluate(adjustResize, null, true);
        expect(resizeBack.allowed && resizeBack.imePresent);

        // 4. OEM behavior where IME takes active/focused while app remains visible underneath.
        ControlWindowPolicy.WindowSnapshot unfocusedApp = new ControlWindowPolicy.WindowSnapshot(
                ControlWindowPolicy.TYPE_APPLICATION, 1, true, false, false, appResized, false, true);
        ControlWindowPolicy.WindowSnapshot focusedIme = new ControlWindowPolicy.WindowSnapshot(
                ControlWindowPolicy.TYPE_INPUT_METHOD, 5, true, true, true, imeBounds, false, false);
        ControlWindowPolicy.Decision oemTap = ControlWindowPolicy.evaluate(
                Arrays.asList(unfocusedApp, focusedIme), tapInApp, false);
        expect(oemTap.allowed && oemTap.activeIndex == 0 && oemTap.imePresent);
        ControlWindowPolicy.Decision oemNav = ControlWindowPolicy.evaluate(
                Arrays.asList(unfocusedApp, focusedIme), null, true);
        expect(oemNav.allowed && oemNav.activeIndex == 0);

        // 5. Accessibility overlay is still rejected even when IME is present.
        ControlWindowPolicy.WindowSnapshot overlay = new ControlWindowPolicy.WindowSnapshot(
                ControlWindowPolicy.TYPE_ACCESSIBILITY_OVERLAY, 20, true, false, false,
                new ControlWindowPolicy.Bounds(0, 0, 200, 200), false, false);
        expect(!ControlWindowPolicy.evaluate(Arrays.asList(appFull, ime, overlay), tapInApp, false).allowed);
        expect(!ControlWindowPolicy.evaluate(Arrays.asList(appFull, ime, overlay), null, true).allowed);

        // 6. Non-system-bar system dialog overlapping app is still rejected.
        ControlWindowPolicy.WindowSnapshot dialog = new ControlWindowPolicy.WindowSnapshot(
                ControlWindowPolicy.TYPE_SYSTEM, 12, true, false, false,
                new ControlWindowPolicy.Bounds(100, 800, 980, 1400), false, false);
        expect(!ControlWindowPolicy.evaluate(Arrays.asList(appFull, dialog), tapInApp, false).allowed);
    }

    private static void testFrameGeometryRecovery() {
        FrameGeometryState.Geometry portrait = new FrameGeometryState.Geometry(1080, 2400, 420, 0);
        FrameGeometryState.Geometry landscape = new FrameGeometryState.Geometry(2400, 1080, 420, 1);
        FrameGeometryState.Geometry reversePortrait = new FrameGeometryState.Geometry(1080, 2400, 420, 2);
        FrameGeometryState.Geometry unfolded = new FrameGeometryState.Geometry(2160, 2400, 400, 0);

        // API 34+ path (requiresResizeConfirmation = true).
        FrameGeometryState api35 = new FrameGeometryState(true);
        api35.start(portrait);
        expect(!api35.controlsReadyForSample());
        // Initial full-display resize confirms controls.
        expect(!api35.onCapturedContentResize(1080, 2400, portrait));
        expect(api35.controlsReadyForSample());
        int v1 = api35.frameVersion();
        expect(api35.isFrameCurrent(v1, portrait, true, true, portrait));

        // 90-degree rotation: onDisplayChanged fires first, then onCapturedContentResize arrives.
        expect(api35.onDisplayChanged(landscape) == FrameGeometryState.DisplayAction.INVALIDATE_ONLY);
        expect(!api35.controlsReadyForSample());
        expect(!api35.isFrameCurrent(v1, portrait, true, true, landscape));
        expect(api35.onCapturedContentResize(2400, 1080, landscape));
        expect(api35.controlsReadyForSample());
        int v2 = api35.frameVersion();
        expect(v2 > v1);
        expect(api35.isFrameCurrent(v2, landscape, true, true, landscape));

        // Reverse order race: onCapturedContentResize arrives before DisplayManager updates.
        expect(api35.onCapturedContentResize(1080, 2400, landscape));
        expect(!api35.controlsReadyForSample());
        expect(api35.onDisplayChanged(portrait) == FrameGeometryState.DisplayAction.INVALIDATE_ONLY);
        expect(api35.controlsReadyForSample());
        int v3 = api35.frameVersion();
        expect(api35.isFrameCurrent(v3, portrait, true, true, portrait));

        // 180-degree rotation (same width/height, different rotation) recovers immediately!
        expect(api35.onDisplayChanged(reversePortrait) == FrameGeometryState.DisplayAction.INVALIDATE_ONLY);
        expect(api35.controlsReadyForSample());
        int v4 = api35.frameVersion();
        expect(!api35.isFrameCurrent(v3, portrait, true, true, reversePortrait));
        expect(api35.isFrameCurrent(v4, reversePortrait, true, true, reversePortrait));

        // Foldable unfold (size + density change) recovers automatically!
        expect(api35.onDisplayChanged(unfolded) == FrameGeometryState.DisplayAction.INVALIDATE_ONLY);
        expect(api35.onCapturedContentResize(2160, 2400, unfolded));
        expect(api35.controlsReadyForSample());
        int v5 = api35.frameVersion();
        expect(api35.isFrameCurrent(v5, unfolded, true, true, unfolded));

        // Single-app capture on API 34+ (captured content smaller than display) keeps controls disabled.
        expect(api35.onCapturedContentResize(1000, 1800, unfolded));
        expect(!api35.isFullDisplayConfirmed());
        expect(!api35.controlsReadyForSample());

        // API < 34 path (requiresResizeConfirmation = false) resizes immediately on display change.
        FrameGeometryState api33 = new FrameGeometryState(false);
        api33.start(portrait);
        expect(api33.controlsReadyForSample());
        expect(api33.onDisplayChanged(landscape) == FrameGeometryState.DisplayAction.RESIZE_VIRTUAL_DISPLAY);
        expect(api33.controlsReadyForSample());
        expect(api33.isFrameCurrent(api33.frameVersion(), landscape, true, true, landscape));
    }

    private static void testOledBlackPixelMask() {
        FrameGeometryState.Geometry phone = new FrameGeometryState.Geometry(1080, 2400, 420, 0);

        // Dark-mode OLED app: 99% pure #000000 (0xFF000000) with a tiny white text bar at top.
        FrameGeometryState.PixelMask oledDark = FrameGeometryState.PixelMask.fromSampler(
                360, 800, (x, y) -> (y >= 40 && y <= 60 && x >= 40 && x <= 200) ? 0xFFFFFFFF : 0xFF000000);
        // Tapping on pure #000000 OLED background MUST be visible (not falsely occluded!).
        expect(oledDark.visibleAt(phone, 540, 1200));
        expect(oledDark.visibleAt(phone, 100, 2000));
        expect(oledDark.hasWindowPixels(phone, 0, 0, 1080, 2400));

        // Unrendered transparent buffer (alpha == 0) is rejected.
        FrameGeometryState.PixelMask transparent = FrameGeometryState.PixelMask.fromSampler(
                360, 800, (x, y) -> 0x00000000);
        expect(!transparent.visibleAt(phone, 540, 1200));
        expect(!transparent.hasWindowPixels(phone, 0, 0, 1080, 2400));

        // 100% blacked-out FLAG_SECURE window has zero non-black UI pixels -> hasWindowPixels returns false.
        FrameGeometryState.PixelMask secureBlack = FrameGeometryState.PixelMask.fromSampler(
                360, 800, (x, y) -> 0xFF000000);
        expect(!secureBlack.hasWindowPixels(phone, 0, 0, 1080, 2400));
    }

    private static void expect(boolean condition) {
        if (!condition) {
            throw new AssertionError("Phase 0 Android assertion failed");
        }
    }
}

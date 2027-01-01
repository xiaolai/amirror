package app.amirror.helper;

import java.util.BitSet;

final class FrameGeometryState {
    static final int MASK_SIDE = 96;

    enum DisplayAction {
        NONE,
        INVALIDATE_ONLY,
        RESIZE_VIRTUAL_DISPLAY
    }

    static final class Geometry {
        final int width;
        final int height;
        final int density;
        final int rotation;

        Geometry(int width, int height, int density, int rotation) {
            this.width = width;
            this.height = height;
            this.density = density;
            this.rotation = rotation;
        }

        boolean matches(Geometry other) {
            return other != null
                    && width == other.width
                    && height == other.height
                    && density == other.density
                    && rotation == other.rotation;
        }

        boolean matchesSize(int w, int h) {
            return width == w && height == h;
        }
    }

    static final class PixelMask {
        final BitSet opaque;
        final BitSet nonBlack;

        PixelMask(BitSet opaque, BitSet nonBlack) {
            this.opaque = opaque;
            this.nonBlack = nonBlack;
        }

        static PixelMask fullScreen() {
            BitSet all = new BitSet(MASK_SIDE * MASK_SIDE);
            all.set(0, MASK_SIDE * MASK_SIDE);
            return new PixelMask(all, (BitSet) all.clone());
        }

        static PixelMask fromSampler(int sampleWidth, int sampleHeight, PixelSampler sampler) {
            BitSet opaque = new BitSet(MASK_SIDE * MASK_SIDE);
            BitSet nonBlack = new BitSet(MASK_SIDE * MASK_SIDE);
            for (int y = 0; y < MASK_SIDE; y++) {
                int py = y * sampleHeight / MASK_SIDE;
                for (int x = 0; x < MASK_SIDE; x++) {
                    int px = x * sampleWidth / MASK_SIDE;
                    int argb = sampler.pixelAt(px, py);
                    int index = y * MASK_SIDE + x;
                    // Treat any opaque rendered pixel (including pure #000000 OLED black) as visible.
                    if ((argb >>> 24) != 0) {
                        opaque.set(index);
                    }
                    if ((argb & 0x00ffffff) != 0) {
                        nonBlack.set(index);
                    }
                }
            }
            return new PixelMask(opaque, nonBlack);
        }

        boolean visibleAt(Geometry geometry, int x, int y) {
            if (x < 0 || y < 0 || x >= geometry.width || y >= geometry.height) {
                return false;
            }
            int col = Math.min(MASK_SIDE - 1, x * MASK_SIDE / geometry.width);
            int row = Math.min(MASK_SIDE - 1, y * MASK_SIDE / geometry.height);
            return opaque.get(row * MASK_SIDE + col);
        }

        boolean hasWindowPixels(Geometry geometry, int left, int top, int right, int bottom) {
            if (left >= right || top >= bottom) {
                return false;
            }
            int clampedLeft = Math.max(0, Math.min(geometry.width - 1, left));
            int clampedTop = Math.max(0, Math.min(geometry.height - 1, top));
            int clampedRight = Math.max(clampedLeft, Math.min(geometry.width - 1, right - 1));
            int clampedBottom = Math.max(clampedTop, Math.min(geometry.height - 1, bottom - 1));
            int colStart = Math.min(MASK_SIDE - 1, clampedLeft * MASK_SIDE / geometry.width);
            int colEnd = Math.min(MASK_SIDE - 1, clampedRight * MASK_SIDE / geometry.width);
            int rowStart = Math.min(MASK_SIDE - 1, clampedTop * MASK_SIDE / geometry.height);
            int rowEnd = Math.min(MASK_SIDE - 1, clampedBottom * MASK_SIDE / geometry.height);
            int opaqueCount = 0;
            int nonBlackCount = 0;
            for (int row = rowStart; row <= rowEnd; row++) {
                int base = row * MASK_SIDE;
                for (int col = colStart; col <= colEnd; col++) {
                    int idx = base + col;
                    if (opaque.get(idx)) {
                        opaqueCount++;
                    }
                    if (nonBlack.get(idx)) {
                        nonBlackCount++;
                    }
                    if (opaqueCount >= 1 && nonBlackCount >= 1) {
                        return true;
                    }
                }
            }
            return false;
        }
    }

    @FunctionalInterface
    interface PixelSampler {
        int pixelAt(int x, int y);
    }

    private final boolean requiresResizeConfirmation;
    private volatile Geometry current;
    private volatile int captureWidth;
    private volatile int captureHeight;
    private volatile boolean hasSeenResize;
    private volatile boolean fullDisplayConfirmed;
    private volatile int frameVersion;
    private volatile boolean visible = true;

    FrameGeometryState(boolean requiresResizeConfirmation) {
        this.requiresResizeConfirmation = requiresResizeConfirmation;
    }

    void start(Geometry initial) {
        current = initial;
        captureWidth = initial.width;
        captureHeight = initial.height;
        hasSeenResize = !requiresResizeConfirmation;
        fullDisplayConfirmed = !requiresResizeConfirmation;
    }

    Geometry currentGeometry() { return current; }
    int captureWidth() { return captureWidth; }
    int captureHeight() { return captureHeight; }
    int frameVersion() { return frameVersion; }
    boolean isVisible() { return visible; }
    boolean isFullDisplayConfirmed() { return fullDisplayConfirmed; }

    boolean setVisible(boolean isVisible) {
        if (visible == isVisible) {
            return false;
        }
        visible = isVisible;
        frameVersion++;
        return true;
    }

    void invalidate() {
        frameVersion++;
    }

    DisplayAction onDisplayChanged(Geometry fresh) {
        if (fresh == null || current == null) {
            return DisplayAction.NONE;
        }
        if (fresh.matches(current)) {
            if (!fullDisplayConfirmed && hasSeenResize && fresh.matchesSize(captureWidth, captureHeight)) {
                fullDisplayConfirmed = true;
                frameVersion++;
                return DisplayAction.INVALIDATE_ONLY;
            }
            return DisplayAction.NONE;
        }
        boolean sizeChanged = !fresh.matchesSize(captureWidth, captureHeight);
        boolean densityChanged = fresh.density != current.density;
        current = fresh;
        frameVersion++;
        if (!requiresResizeConfirmation) {
            captureWidth = fresh.width;
            captureHeight = fresh.height;
            fullDisplayConfirmed = true;
            return (sizeChanged || densityChanged)
                    ? DisplayAction.RESIZE_VIRTUAL_DISPLAY
                    : DisplayAction.INVALIDATE_ONLY;
        }
        if (sizeChanged) {
            // Pause controls temporarily until onCapturedContentResize delivers the matching surface size.
            fullDisplayConfirmed = false;
            return DisplayAction.INVALIDATE_ONLY;
        }
        fullDisplayConfirmed = hasSeenResize || fullDisplayConfirmed;
        return densityChanged ? DisplayAction.RESIZE_VIRTUAL_DISPLAY : DisplayAction.INVALIDATE_ONLY;
    }

    boolean onCapturedContentResize(int newWidth, int newHeight, Geometry fresh) {
        hasSeenResize = true;
        boolean sizeChanged = newWidth != captureWidth || newHeight != captureHeight;
        boolean densityChanged = current != null && fresh.density != current.density;
        boolean geometryChanged = current == null || !current.matches(fresh);
        captureWidth = newWidth;
        captureHeight = newHeight;
        current = fresh;
        boolean nextConfirmed = fresh.matchesSize(newWidth, newHeight);
        boolean confirmationChanged = nextConfirmed != fullDisplayConfirmed;
        fullDisplayConfirmed = nextConfirmed;
        if (sizeChanged || densityChanged || geometryChanged || confirmationChanged) {
            frameVersion++;
        }
        return sizeChanged || densityChanged;
    }

    Geometry syncForSample(Geometry live) {
        if (live != null && current != null && !live.matches(current)
                && live.matchesSize(captureWidth, captureHeight)) {
            current = live;
            fullDisplayConfirmed = !requiresResizeConfirmation || hasSeenResize;
        }
        return current;
    }

    boolean controlsReadyForSample() {
        Geometry geometry = current;
        return visible && fullDisplayConfirmed && geometry != null
                && geometry.matchesSize(captureWidth, captureHeight);
    }

    boolean isFrameCurrent(int version, Geometry frameGeometry, boolean hasMask, boolean controls, Geometry live) {
        if (!visible || version != frameVersion) {
            return false;
        }
        if (!controls) {
            return true;
        }
        return fullDisplayConfirmed && hasMask && live != null
                && frameGeometry != null && frameGeometry.matches(live);
    }
}

package app.amirror.helper;

import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.PixelFormat;
import android.graphics.Rect;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.Image;
import android.media.ImageReader;
import android.media.projection.MediaProjection;
import android.os.Build;
import android.os.Handler;
import android.os.SystemClock;
import android.util.DisplayMetrics;
import android.view.Display;
import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.util.BitSet;
import java.util.function.Consumer;

final class FrameSource {
    private static final int MAX_SIDE = 1280;
    private static final int MAX_JPEG_LENGTH = 8 * 1024 * 1024;
    private static final long FRAME_INTERVAL_MS = 112;
    private static final int MASK_SIDE = 96;
    private final Context context;
    private final MediaProjection projection;
    private final Handler capture;
    private final Consumer<Frame> output;
    private final Runnable stopped;
    private final DisplayManager displays;
    private final ByteArrayOutputStream jpeg = new ByteArrayOutputStream(256 * 1024);
    private final MediaProjection.Callback projectionEvents = new MediaProjection.Callback() {
        @Override public void onStop() {
            stopped.run();
        }

        @Override public void onCapturedContentResize(int width, int height) {
            if (display != null) {
                resize(width, height);
            }
        }

        @Override public void onCapturedContentVisibilityChanged(boolean isVisible) {
            if (visible != isVisible) {
                visible = isVisible;
                invalidateFrames();
            }
        }
    };
    private final DisplayManager.DisplayListener displayEvents = new DisplayManager.DisplayListener() {
        @Override public void onDisplayAdded(int id) { }

        @Override public void onDisplayRemoved(int id) {
            if (id == Display.DEFAULT_DISPLAY) {
                stopped.run();
            }
        }

        @Override public void onDisplayChanged(int id) {
            if (id == Display.DEFAULT_DISPLAY && display != null) {
                Geometry current = readDisplay();
                if (current == null) {
                    stopped.run();
                } else if (!initial.matches(current)) {
                    geometryChanged = true;
                    if (Build.VERSION.SDK_INT < 34) {
                        resize(current.width, current.height);
                    }
                }
            }
        }
    };
    private VirtualDisplay display;
    private ImageReader images;
    private Bitmap bitmap;
    private ByteBuffer packed;
    private Geometry initial;
    private int width;
    private int height;
    private long lastFrame;
    private ImageReader pendingReader;
    private final Runnable samplePending = () -> {
        ImageReader reader = pendingReader;
        pendingReader = null;
        if (reader != null) {
            sample(reader);
        }
    };
    private volatile int frameVersion;
    private volatile boolean visible = true;
    private volatile boolean geometryChanged;
    private volatile boolean fullDisplayConfirmed;

    FrameSource(Context context, MediaProjection projection, Handler capture,
            Consumer<Frame> output, Runnable stopped) {
        this.context = context;
        this.projection = projection;
        this.capture = capture;
        this.output = output;
        this.stopped = stopped;
        displays = context.getSystemService(DisplayManager.class);
    }

    void start() {
        try {
            initial = readDisplay();
            if (initial == null || !CastService.canShare(context)) {
                stopped.run();
                return;
            }
            width = initial.width;
            height = initial.height;
            fullDisplayConfirmed = Build.VERSION.SDK_INT < 34;
            setImageReader(width, height);
            projection.registerCallback(projectionEvents, capture);
            displays.registerDisplayListener(displayEvents, capture);
            display = projection.createVirtualDisplay("amirror screen", images.getWidth(), images.getHeight(),
                    initial.density, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                    images.getSurface(), null, capture);
            if (display == null) {
                stopped.run();
            }
        } catch (RuntimeException e) {
            stopped.run();
        }
    }

    private Geometry readDisplay() {
        Display active = displays == null ? null : displays.getDisplay(Display.DEFAULT_DISPLAY);
        if (active == null || active.getState() != Display.STATE_ON) {
            return null;
        }
        DisplayMetrics metrics = new DisplayMetrics();
        active.getRealMetrics(metrics);
        if (metrics.widthPixels <= 0 || metrics.heightPixels <= 0 || metrics.densityDpi <= 0) {
            return null;
        }
        return new Geometry(metrics.widthPixels, metrics.heightPixels, metrics.densityDpi, active.getRotation());
    }

    private void invalidateFrames() {
        frameVersion++;
        output.accept(null);
    }

    private void resize(int newWidth, int newHeight) {
        Geometry fresh = readDisplay();
        if (fresh == null || newWidth <= 0 || newHeight <= 0) {
            stopped.run();
            return;
        }
        fullDisplayConfirmed = newWidth == fresh.width && newHeight == fresh.height;
        if (!initial.matches(fresh) || !fullDisplayConfirmed) {
            geometryChanged = true;
        }
        if (newWidth == width && newHeight == height) {
            return;
        }
        width = newWidth;
        height = newHeight;
        invalidateFrames();
        try {
            display.setSurface(null);
            images.close();
            setImageReader(width, height);
            display.resize(images.getWidth(), images.getHeight(), fresh.density);
            display.setSurface(images.getSurface());
        } catch (RuntimeException e) {
            stopped.run();
        }
    }

    private void setImageReader(int sourceWidth, int sourceHeight) {
        double factor = Math.min(1, (double) MAX_SIDE / Math.max(sourceWidth, sourceHeight));
        int frameWidth = Math.max(1, (int) Math.round(sourceWidth * factor));
        int frameHeight = Math.max(1, (int) Math.round(sourceHeight * factor));
        if (bitmap != null) {
            bitmap.recycle();
        }
        bitmap = Bitmap.createBitmap(frameWidth, frameHeight, Bitmap.Config.ARGB_8888);
        packed = ByteBuffer.allocateDirect(frameWidth * frameHeight * 4);
        capture.removeCallbacks(samplePending);
        pendingReader = null;
        images = ImageReader.newInstance(frameWidth, frameHeight, PixelFormat.RGBA_8888, 2);
        images.setOnImageAvailableListener(this::onImage, capture);
    }

    private void onImage(ImageReader reader) {
        if (images == reader && pendingReader == null) {
            pendingReader = reader;
            long delay = Math.max(0, lastFrame + FRAME_INTERVAL_MS - SystemClock.elapsedRealtime());
            capture.postDelayed(samplePending, delay);
        }
    }

    private void sample(ImageReader reader) {
        if (images != reader) {
            return;
        }
        try (Image image = reader.acquireLatestImage()) {
            if (image == null || !visible) {
                return;
            }
            long now = SystemClock.uptimeMillis();
            if (!CastService.canShare(context)) {
                stopped.run();
                return;
            }
            lastFrame = now;
            copyImage(image);
            jpeg.reset();
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, 70, jpeg)
                    && jpeg.size() > 0 && jpeg.size() <= MAX_JPEG_LENGTH) {
                BitSet shown = !geometryChanged && fullDisplayConfirmed ? visiblePixels() : null;
                output.accept(new Frame(jpeg.toByteArray(), shown, initial, frameVersion, now));
            }
        } catch (RuntimeException e) {
            stopped.run();
        }
    }

    private void copyImage(Image image) {
        int rowBytes = 4 * bitmap.getWidth();
        Image.Plane plane = image.getPlanes()[0];
        if (plane.getPixelStride() != 4) {
            throw new IllegalStateException("Unexpected projection image format");
        }
        ByteBuffer source = plane.getBuffer();
        if (plane.getRowStride() == rowBytes) {
            bitmap.copyPixelsFromBuffer(source);
            return;
        }
        packed.clear();
        for (int row = 0; row < bitmap.getHeight(); row++) {
            int offset = row * plane.getRowStride();
            source.limit(source.capacity()).position(offset).limit(offset + rowBytes);
            packed.put(source);
        }
        packed.flip();
        bitmap.copyPixelsFromBuffer(packed);
    }

    private BitSet visiblePixels() {
        BitSet shown = new BitSet(MASK_SIDE * MASK_SIDE);
        for (int y = 0; y < MASK_SIDE; y++) {
            for (int x = 0; x < MASK_SIDE; x++) {
                int sample = bitmap.getPixel(x * bitmap.getWidth() / MASK_SIDE,
                        y * bitmap.getHeight() / MASK_SIDE);
                if ((sample & 0x00ffffff) != 0) {
                    shown.set(y * MASK_SIDE + x);
                }
            }
        }
        return shown;
    }

    boolean current(Frame frame, boolean controls) {
        if (!visible || frame.version != frameVersion) {
            return false;
        }
        if (!controls) {
            return true;
        }
        Geometry fresh = readDisplay();
        return !geometryChanged && fullDisplayConfirmed && frame.shown != null
                && fresh != null && frame.geometry.matches(fresh);
    }

    void close() {
        capture.removeCallbacks(samplePending);
        pendingReader = null;
        if (display != null) {
            display.release();
            display = null;
        }
        if (images != null) {
            images.close();
            images = null;
        }
        if (bitmap != null) {
            bitmap.recycle();
            bitmap = null;
        }
        if (displays != null) {
            displays.unregisterDisplayListener(displayEvents);
        }
        projection.unregisterCallback(projectionEvents);
        projection.stop();
    }

    private static final class Geometry {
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

        boolean matches(Geometry geometry) {
            return width == geometry.width && height == geometry.height
                    && density == geometry.density && rotation == geometry.rotation;
        }
    }

    static final class Frame {
        final byte[] jpeg;
        final long timestamp;
        private final BitSet shown;
        private final Geometry geometry;
        private final int version;

        Frame(byte[] jpeg, BitSet shown, Geometry geometry, int version, long timestamp) {
            this.jpeg = jpeg;
            this.shown = shown;
            this.geometry = geometry;
            this.version = version;
            this.timestamp = timestamp;
        }

        int x(int relative) { return relative * (geometry.width - 1) / 10_000; }
        int y(int relative) { return relative * (geometry.height - 1) / 10_000; }

        boolean visibleAt(int x, int y) {
            int col = Math.min(MASK_SIDE - 1, x * MASK_SIDE / geometry.width);
            int row = Math.min(MASK_SIDE - 1, y * MASK_SIDE / geometry.height);
            return shown.get(row * MASK_SIDE + col);
        }

        boolean isSystemBar(Rect bounds) {
            boolean horizontal = bounds.width() >= geometry.width * 3 / 4
                    && bounds.height() <= geometry.height / 8
                    && (bounds.top <= 0 || bounds.bottom >= geometry.height);
            boolean vertical = bounds.height() >= geometry.height * 3 / 4
                    && bounds.width() <= geometry.width / 8
                    && (bounds.left <= 0 || bounds.right >= geometry.width);
            return horizontal || vertical;
        }

        boolean hasWindowPixels(Rect bounds) {
            int visible = 0;
            for (int y = 0; y < 7; y++) {
                for (int x = 0; x < 7; x++) {
                    int column = bounds.left + (x + 1) * bounds.width() / 8;
                    int row = bounds.top + (y + 1) * bounds.height() / 8;
                    if (column >= 0 && column < geometry.width && row >= 0 && row < geometry.height
                            && visibleAt(column, row) && ++visible >= 4) {
                        return true;
                    }
                }
            }
            return false;
        }
    }
}

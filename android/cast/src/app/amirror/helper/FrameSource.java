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
import android.view.WindowManager;
import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.util.function.Consumer;

final class FrameSource {
    private static final int MAX_SIDE = 1280;
    private static final int MAX_JPEG_LENGTH = 8 * 1024 * 1024;
    private static final long FRAME_INTERVAL_MS = 40;
    private final Context context;
    private final MediaProjection projection;
    private final Handler capture;
    private final Consumer<Frame> output;
    private final Runnable stopped;
    private final DisplayManager displays;
    private final FrameGeometryState state = new FrameGeometryState(Build.VERSION.SDK_INT >= 34);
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
            if (state.setVisible(isVisible)) {
                output.accept(null);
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
                FrameGeometryState.Geometry fresh = readDisplay();
                if (fresh == null) {
                    // Display off / doze pauses sharing instead of tearing down the projection.
                    state.invalidate();
                    output.accept(null);
                    return;
                }
                FrameGeometryState.DisplayAction action = state.onDisplayChanged(fresh);
                if (action == FrameGeometryState.DisplayAction.RESIZE_VIRTUAL_DISPLAY) {
                    output.accept(null);
                    rebuildVirtualDisplay(state.captureWidth(), state.captureHeight(), fresh.density);
                } else if (action == FrameGeometryState.DisplayAction.INVALIDATE_ONLY) {
                    output.accept(null);
                }
            }
        }
    };
    private VirtualDisplay display;
    private ImageReader images;
    private Bitmap bitmap;
    private ByteBuffer packed;
    private long lastFrame;
    private ImageReader pendingReader;
    private final Runnable samplePending = () -> {
        ImageReader reader = pendingReader;
        pendingReader = null;
        if (reader != null) {
            sample(reader);
        }
    };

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
        startWithExistingDisplay(null);
    }

    void startWithExistingDisplay(VirtualDisplay existing) {
        try {
            FrameGeometryState.Geometry initial = readDisplay();
            if (initial == null || !CastService.canShare(context)) {
                if (existing != null) {
                    existing.release();
                }
                stopped.run();
                return;
            }
            state.start(initial);
            setImageReader(initial.width, initial.height);
            projection.registerCallback(projectionEvents, capture);
            displays.registerDisplayListener(displayEvents, capture);
            if (existing != null) {
                display = existing;
                display.resize(images.getWidth(), images.getHeight(), initial.density);
                display.setSurface(images.getSurface());
            } else {
                display = projection.createVirtualDisplay("amirror screen", images.getWidth(), images.getHeight(),
                        initial.density, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                        images.getSurface(), null, capture);
            }
            if (display == null) {
                stopped.run();
            }
        } catch (RuntimeException e) {
            stopped.run();
        }
    }

    private FrameGeometryState.Geometry readDisplay() {
        Display active = displays == null ? null : displays.getDisplay(Display.DEFAULT_DISPLAY);
        if (active == null || active.getState() != Display.STATE_ON) {
            return null;
        }
        DisplayMetrics metrics = new DisplayMetrics();
        active.getRealMetrics(metrics);
        int width = metrics.widthPixels;
        int height = metrics.heightPixels;
        int density = metrics.densityDpi;
        if (Build.VERSION.SDK_INT >= 30) {
            try {
                Context displayContext = context.createDisplayContext(active);
                WindowManager wm = displayContext.getSystemService(WindowManager.class);
                if (wm != null) {
                    Rect bounds = wm.getMaximumWindowMetrics().getBounds();
                    if (bounds.width() > 0 && bounds.height() > 0) {
                        width = bounds.width();
                        height = bounds.height();
                    }
                }
            } catch (RuntimeException ignored) {
                // Fall back to Display.getRealMetrics() when a display context is unavailable.
            }
        }
        if (width <= 0 || height <= 0 || density <= 0) {
            return null;
        }
        return new FrameGeometryState.Geometry(width, height, density, active.getRotation());
    }

    private void resize(int newWidth, int newHeight) {
        FrameGeometryState.Geometry fresh = readDisplay();
        if (fresh == null || newWidth <= 0 || newHeight <= 0) {
            stopped.run();
            return;
        }
        boolean rebuild = state.onCapturedContentResize(newWidth, newHeight, fresh);
        if (!rebuild) {
            return;
        }
        output.accept(null);
        rebuildVirtualDisplay(newWidth, newHeight, fresh.density);
    }

    private void rebuildVirtualDisplay(int newWidth, int newHeight, int density) {
        try {
            display.setSurface(null);
            images.close();
            setImageReader(newWidth, newHeight);
            display.resize(images.getWidth(), images.getHeight(), density);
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
            long delay = Math.max(0, lastFrame + FRAME_INTERVAL_MS - SystemClock.uptimeMillis());
            capture.postDelayed(samplePending, delay);
        }
    }

    private void sample(ImageReader reader) {
        if (images != reader) {
            return;
        }
        try (Image image = reader.acquireLatestImage()) {
            if (image == null || !state.isVisible()) {
                return;
            }
            long now = SystemClock.uptimeMillis();
            if (!CastService.canShare(context)) {
                return;
            }
            FrameGeometryState.Geometry live = readDisplay();
            FrameGeometryState.Geometry geometry = state.syncForSample(live);
            if (geometry == null) {
                return;
            }
            lastFrame = now;
            copyImage(image);
            jpeg.reset();
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, 70, jpeg)
                    && jpeg.size() > 0 && jpeg.size() <= MAX_JPEG_LENGTH) {
                FrameGeometryState.PixelMask mask = state.controlsReadyForSample() ? visiblePixels() : null;
                output.accept(new Frame(jpeg.toByteArray(), mask, geometry, state.frameVersion(), now));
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

    private FrameGeometryState.PixelMask visiblePixels() {
        return FrameGeometryState.PixelMask.fromSampler(
                bitmap.getWidth(), bitmap.getHeight(), bitmap::getPixel);
    }

    boolean current(Frame frame, boolean controls) {
        if (frame == null) {
            return false;
        }
        FrameGeometryState.Geometry fresh = controls ? readDisplay() : null;
        return state.isFrameCurrent(frame.version, frame.geometry, frame.mask != null, controls, fresh);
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

    static final class Frame {
        final byte[] jpeg;
        final long timestamp;
        final FrameGeometryState.Geometry geometry;
        final int version;
        private final FrameGeometryState.PixelMask mask;

        Frame(byte[] jpeg, FrameGeometryState.PixelMask mask,
              FrameGeometryState.Geometry geometry, int version, long timestamp) {
            this.jpeg = jpeg;
            this.mask = mask;
            this.geometry = geometry;
            this.version = version;
            this.timestamp = timestamp;
        }

        boolean getHasMask() { return mask != null; }

        int x(int relative) { return relative * (geometry.width - 1) / 10_000; }
        int y(int relative) { return relative * (geometry.height - 1) / 10_000; }

        boolean visibleAt(int x, int y) {
            return mask != null && mask.visibleAt(geometry, x, y);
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
            return mask != null && mask.hasWindowPixels(geometry, bounds.left, bounds.top, bounds.right, bounds.bottom);
        }
    }
}

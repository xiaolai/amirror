package app.amirror.helper;

import android.app.Activity;
import android.content.Intent;
import android.content.res.Configuration;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.ImageFormat;
import android.graphics.Paint;
import android.graphics.Path;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.hardware.display.DisplayManager;
import android.media.Image;
import android.media.ImageReader;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Size;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.TextView;
import com.google.zxing.BinaryBitmap;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.ReaderException;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;
import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.Comparator;

public final class ScannerActivity extends Activity implements SurfaceHolder.Callback {
    static final String QR = "app.amirror.helper.QR";
    static final String CAMERA_FAILED = "app.amirror.helper.CAMERA_FAILED";
    private final QRCodeReader decoder = new QRCodeReader();
    private SurfaceView preview;
    private Viewfinder viewfinder;
    private TextView instructions;
    private HandlerThread cameraThread;
    private Handler cameraHandler;
    private CameraDevice camera;
    private CameraCaptureSession capture;
    private ImageReader reader;
    private long lastScan;
    private boolean resumed;
    private volatile boolean accepted;
    private volatile int generation;
    private Size previewSize;
    private int sensorRotation;
    private int surfaceWidth;
    private int surfaceHeight;
    private Runnable startCamera;
    private DisplayManager displays;
    private final DisplayManager.DisplayListener displayListener = new DisplayManager.DisplayListener() {
        @Override public void onDisplayAdded(int id) { }
        @Override public void onDisplayRemoved(int id) { }
        @Override public void onDisplayChanged(int id) {
            if (preview.getDisplay() != null && preview.getDisplay().getDisplayId() == id) {
                fitPreview();
            }
        }
    };

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        cameraThread = new HandlerThread("amirror QR scanner");
        cameraThread.start();
        cameraHandler = new Handler(cameraThread.getLooper());
        displays = getSystemService(DisplayManager.class);
        FrameLayout safe = new FrameLayout(this);
        LinearLayout column = new LinearLayout(this);
        column.setOrientation(LinearLayout.VERTICAL);
        column.setPadding(dp(16), dp(4), dp(16), dp(12));
        LinearLayout header = new LinearLayout(this);
        header.setGravity(Gravity.CENTER_VERTICAL);
        TextView title = new TextView(this);
        title.setTextAppearance(android.R.style.TextAppearance_Material_Title);
        title.setAccessibilityHeading(true);
        title.setText(R.string.scan_title);
        header.addView(title, new LinearLayout.LayoutParams(0, -2, 1));
        header.addView(ScreenLayout.button(this, R.string.close_scanner, v -> finish()));
        column.addView(header);
        instructions = new TextView(this);
        instructions.setTextAppearance(android.R.style.TextAppearance_Material_Body1);
        instructions.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        instructions.setText(R.string.scan_instructions);
        column.addView(instructions);

        FrameLayout finder = new FrameLayout(this);
        finder.setBackgroundColor(Color.BLACK);
        preview = new SurfaceView(this);
        preview.getHolder().addCallback(this);
        preview.addOnLayoutChangeListener((v, l, t, r, b, oldL, oldT, oldR, oldB) -> fitPreview());
        finder.addView(preview, new FrameLayout.LayoutParams(-1, -1));
        viewfinder = new Viewfinder();
        finder.addView(viewfinder, new FrameLayout.LayoutParams(-1, -1));
        LinearLayout.LayoutParams cameraView = new LinearLayout.LayoutParams(-1, 0, 1);
        cameraView.topMargin = dp(12);
        column.addView(finder, cameraView);
        safe.addView(column, new FrameLayout.LayoutParams(-1, -1));
        ScreenLayout.safeArea(this, safe);
        setContentView(safe);
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        displays.registerDisplayListener(displayListener, new Handler(getMainLooper()));
        if (preview.getHolder().getSurface().isValid()) {
            open();
        }
    }

    @Override protected void onPause() {
        resumed = false;
        displays.unregisterDisplayListener(displayListener);
        close();
        super.onPause();
    }

    @Override public void onConfigurationChanged(Configuration configuration) {
        super.onConfigurationChanged(configuration);
        // A fold can change camera characteristics even when display rotation stays the same.
        if (resumed && preview.getHolder().getSurface().isValid()) {
            open();
        }
    }

    @Override protected void onDestroy() {
        preview.getHolder().removeCallback(this);
        cameraThread.quitSafely();
        super.onDestroy();
    }

    @Override public void surfaceCreated(SurfaceHolder holder) {
        if (resumed) {
            open();
        }
    }

    @Override public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        surfaceWidth = width;
        surfaceHeight = height;
        startWhenSized();
    }

    @Override public void surfaceDestroyed(SurfaceHolder holder) {
        surfaceWidth = 0;
        surfaceHeight = 0;
        close();
    }

    private int dp(int value) {
        return ScreenLayout.dp(this, value);
    }

    private void open() {
        close();
        accepted = false;
        int ticket = generation;
        cameraHandler.post(() -> {
            if (!valid(ticket)) {
                return;
            }
            try {
                CameraManager manager = getSystemService(CameraManager.class);
                if (manager == null || !prepareRearCamera(manager, ticket)) {
                    fail(ticket);
                }
            } catch (CameraAccessException | RuntimeException e) {
                fail(ticket);
            }
        });
    }

    private boolean prepareRearCamera(CameraManager manager, int ticket)
            throws CameraAccessException {
        for (String id : manager.getCameraIdList()) {
            CameraCharacteristics info = manager.getCameraCharacteristics(id);
            Integer lens = info.get(CameraCharacteristics.LENS_FACING);
            StreamConfigurationMap map = info.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            if (lens == null || lens != CameraCharacteristics.LENS_FACING_BACK || map == null) {
                continue;
            }
            Size[] previewOptions = map.getOutputSizes(SurfaceHolder.class);
            Size[] scanOptions = map.getOutputSizes(ImageFormat.YUV_420_888);
            if (previewOptions == null || scanOptions == null) {
                continue;
            }
            Size size = Arrays.stream(scanOptions)
                    .filter(candidate -> candidate.getWidth() <= 1280 && candidate.getHeight() <= 960)
                    .filter(candidate -> Arrays.asList(previewOptions).contains(candidate))
                    .max(Comparator.comparingInt(candidate -> candidate.getWidth() * candidate.getHeight()))
                    .orElse(null);
            if (size == null) {
                continue;
            }
            Integer orientation = info.get(CameraCharacteristics.SENSOR_ORIENTATION);
            boolean supportsNoCrop = supportsNoRotateAndCrop(info);
            runOnUiThread(() -> {
                if (valid(ticket)) {
                    previewSize = size;
                    sensorRotation = orientation == null ? 0 : orientation;
                    SurfaceHolder holder = preview.getHolder();
                    startCamera = () -> {
                        Surface surface = holder.getSurface();
                        cameraHandler.post(() -> openCamera(manager, id, size, surface,
                                supportsNoCrop, ticket));
                    };
                    holder.setFixedSize(size.getWidth(), size.getHeight());
                    fitPreview();
                    startWhenSized();
                }
            });
            return true;
        }
        return false;
    }

    private static boolean supportsNoRotateAndCrop(CameraCharacteristics info) {
        if (Build.VERSION.SDK_INT < 31) {
            return false;
        }
        int[] modes = info.get(CameraCharacteristics.SCALER_AVAILABLE_ROTATE_AND_CROP_MODES);
        return modes != null && Arrays.stream(modes)
                .anyMatch(mode -> mode == CaptureRequest.SCALER_ROTATE_AND_CROP_NONE);
    }

    private void startWhenSized() {
        if (startCamera != null && surfaceWidth == previewSize.getWidth()
                && surfaceHeight == previewSize.getHeight()) {
            Runnable start = startCamera;
            startCamera = null;
            start.run();
        }
    }

    private void openCamera(CameraManager manager, String id, Size size, Surface surface,
                            boolean supportsNoCrop, int ticket) {
        if (!valid(ticket)) {
            return;
        }
        try {
            reader = ImageReader.newInstance(size.getWidth(), size.getHeight(), ImageFormat.YUV_420_888, 2);
            reader.setOnImageAvailableListener(images -> scan(images, ticket), cameraHandler);
            manager.openCamera(id, new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice device) {
                    if (!valid(ticket)) {
                        device.close();
                        return;
                    }
                    camera = device;
                    startPreview(device, surface, supportsNoCrop, ticket);
                }

                @Override public void onDisconnected(CameraDevice device) {
                    device.close();
                    fail(ticket);
                }

                @Override public void onError(CameraDevice device, int error) {
                    device.close();
                    fail(ticket);
                }
            }, cameraHandler);
        } catch (CameraAccessException | RuntimeException e) {
            fail(ticket);
        }
    }

    private void startPreview(CameraDevice device, Surface surface,
                              boolean supportsNoCrop, int ticket) {
        try {
            CaptureRequest.Builder request = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
            if (Build.VERSION.SDK_INT >= 31 && supportsNoCrop) {
                // SurfaceView applies orientation. Keep Camera2 compatibility crop out of the path.
                request.set(CaptureRequest.SCALER_ROTATE_AND_CROP,
                        CaptureRequest.SCALER_ROTATE_AND_CROP_NONE);
            }
            request.addTarget(surface);
            request.addTarget(reader.getSurface());
            device.createCaptureSession(Arrays.asList(surface, reader.getSurface()),
                    new CameraCaptureSession.StateCallback() {
                        @Override public void onConfigured(CameraCaptureSession session) {
                            if (!valid(ticket)) {
                                session.close();
                                return;
                            }
                            capture = session;
                            try {
                                session.setRepeatingRequest(request.build(), null, cameraHandler);
                            } catch (CameraAccessException | RuntimeException e) {
                                fail(ticket);
                            }
                        }

                        @Override public void onConfigureFailed(CameraCaptureSession session) {
                            session.close();
                            fail(ticket);
                        }
                    }, cameraHandler);
        } catch (CameraAccessException | RuntimeException e) {
            fail(ticket);
        }
    }

    private void fitPreview() {
        if (previewSize == null || preview.getDisplay() == null
                || preview.getWidth() == 0 || preview.getHeight() == 0) {
            return;
        }
        int width = preview.getWidth();
        int height = preview.getHeight();
        PreviewGeometry frame = new PreviewGeometry(width, height, previewSize.getWidth(),
                previewSize.getHeight(), sensorRotation, preview.getDisplay().getRotation() * 90);
        preview.setScaleX(frame.width / width);
        preview.setScaleY(frame.height / height);
        viewfinder.setPreviewSpan(Math.min(frame.width, frame.height));
    }

    private void scan(ImageReader images, int ticket) {
        try (Image image = images.acquireLatestImage()) {
            long now = SystemClock.elapsedRealtime();
            if (image == null || !valid(ticket) || now - lastScan < 150) {
                return;
            }
            lastScan = now;
            int width = image.getWidth();
            int height = image.getHeight();
            Image.Plane plane = image.getPlanes()[0];
            ByteBuffer source = plane.getBuffer();
            byte[] luminance = new byte[width * height];
            for (int row = 0; row < height; row++) {
                source.position(row * plane.getRowStride());
                if (plane.getPixelStride() == 1) {
                    source.get(luminance, row * width, width);
                } else {
                    int start = source.position();
                    for (int col = 0; col < width; col++) {
                        luminance[row * width + col] = source.get(start + col * plane.getPixelStride());
                    }
                }
            }
            PlanarYUVLuminanceSource pixels = new PlanarYUVLuminanceSource(
                    luminance, width, height, 0, 0, width, height, false);
            String qr = decoder.decode(new BinaryBitmap(new HybridBinarizer(pixels))).getText();
            Pairing.Scan result = Pairing.identify(qr);
            runOnUiThread(() -> handleScan(qr, result, ticket));
        } catch (ReaderException | IllegalStateException ignored) {
            // A frame can lack a QR code or arrive just as its image reader closes.
        } finally {
            decoder.reset();
        }
    }

    private void handleScan(String qr, Pairing.Scan result, int ticket) {
        if (!valid(ticket) || isFinishing()) {
            return;
        }
        int feedback;
        switch (result) {
            case HELPER:
                accepted = true;
                setResult(RESULT_OK, new Intent().putExtra(QR, qr));
                finish();
                return;
            case WIRELESS_DEBUGGING: feedback = R.string.qr_wireless_debugging; break;
            case UNSUPPORTED_HELPER: feedback = R.string.qr_unsupported; break;
            default: feedback = R.string.qr_invalid;
        }
        if (!getText(feedback).equals(instructions.getText())) {
            instructions.setText(feedback);
        }
    }

    private final class Viewfinder extends View {
        private final Paint paint = new Paint(Paint.ANTI_ALIAS_FLAG);
        private final Path corners = new Path();
        private float previewSpan;

        Viewfinder() {
            super(ScannerActivity.this);
            setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeCap(Paint.Cap.ROUND);
            paint.setStrokeJoin(Paint.Join.ROUND);
        }

        void setPreviewSpan(float span) {
            previewSpan = span;
            updateCorners();
            invalidate();
        }

        @Override protected void onSizeChanged(int width, int height, int oldWidth, int oldHeight) {
            updateCorners();
        }

        private void updateCorners() {
            float side = Math.min(previewSpan * 0.72f, dp(320));
            float left = (getWidth() - side) / 2, top = (getHeight() - side) / 2;
            float right = left + side, bottom = top + side;
            float arm = Math.min(side / 4, dp(24));
            corners.reset();
            corner(left, top, arm, arm);
            corner(right, top, -arm, arm);
            corner(left, bottom, arm, -arm);
            corner(right, bottom, -arm, -arm);
        }

        private void corner(float x, float y, float horizontal, float vertical) {
            corners.moveTo(x, y + vertical);
            corners.lineTo(x, y);
            corners.lineTo(x + horizontal, y);
        }

        @Override protected void onDraw(Canvas canvas) {
            if (previewSpan <= 0) {
                return;
            }
            paint.setColor(Color.BLACK);
            paint.setStrokeWidth(dp(5));
            canvas.drawPath(corners, paint);
            paint.setColor(Color.WHITE);
            paint.setStrokeWidth(dp(2));
            canvas.drawPath(corners, paint);
        }
    }

    private boolean valid(int ticket) {
        return ticket == generation && !accepted;
    }

    private void fail(int ticket) {
        runOnUiThread(() -> {
            if (valid(ticket) && !isFinishing()) {
                setResult(RESULT_CANCELED, new Intent().putExtra(CAMERA_FAILED, true));
                finish();
            }
        });
    }

    private void close() {
        generation++;
        startCamera = null;
        previewSize = null;
        cameraHandler.post(this::closeCamera);
    }

    private void closeCamera() {
        if (capture != null) {
            capture.close();
            capture = null;
        }
        if (camera != null) {
            camera.close();
            camera = null;
        }
        if (reader != null) {
            reader.close();
            reader = null;
        }
    }
}

package app.amirror.helper;

import android.app.Activity;
import android.content.Intent;
import android.graphics.ImageFormat;
import android.graphics.Matrix;
import android.graphics.RectF;
import android.graphics.SurfaceTexture;
import android.hardware.camera2.CameraAccessException;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.StreamConfigurationMap;
import android.media.Image;
import android.media.ImageReader;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.SystemClock;
import android.util.Size;
import android.view.Surface;
import android.view.TextureView;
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

public final class ScannerActivity extends Activity implements TextureView.SurfaceTextureListener {
    static final String QR = "app.amirror.helper.QR";
    static final String CAMERA_FAILED = "app.amirror.helper.CAMERA_FAILED";
    private final QRCodeReader decoder = new QRCodeReader();
    private TextureView preview;
    private TextView instructions;
    private HandlerThread cameraThread;
    private Handler cameraHandler;
    private CameraDevice camera;
    private CameraCaptureSession capture;
    private ImageReader reader;
    private Surface surface;
    private long lastScan;
    private boolean resumed;
    private volatile boolean accepted;
    private volatile int generation;
    private Size previewSize;
    private int sensorRotation;

    @Override protected void onCreate(Bundle state) {
        super.onCreate(state);
        cameraThread = new HandlerThread("amirror QR scanner");
        cameraThread.start();
        cameraHandler = new Handler(cameraThread.getLooper());
        FrameLayout safe = new FrameLayout(this);
        LinearLayout column = new LinearLayout(this);
        column.setOrientation(LinearLayout.VERTICAL);
        column.setPadding(dp(16), dp(16), dp(16), dp(12));
        instructions = new TextView(this);
        instructions.setTextSize(16);
        instructions.setText(R.string.scan_instructions);
        column.addView(instructions);
        preview = new TextureView(this);
        preview.setSurfaceTextureListener(this);
        LinearLayout.LayoutParams cameraView = new LinearLayout.LayoutParams(-1, 0, 1);
        cameraView.topMargin = dp(12);
        cameraView.bottomMargin = dp(8);
        column.addView(preview, cameraView);
        column.addView(ScreenLayout.button(this, R.string.cancel, v -> finish()));
        safe.addView(column);
        ScreenLayout.safeArea(this, safe);
        setContentView(safe);
    }

    @Override protected void onResume() {
        super.onResume();
        resumed = true;
        if (preview.isAvailable()) {
            open(preview.getSurfaceTexture());
        }
    }

    @Override protected void onPause() {
        resumed = false;
        close();
        super.onPause();
    }

    @Override protected void onDestroy() {
        preview.setSurfaceTextureListener(null);
        cameraThread.quitSafely();
        super.onDestroy();
    }

    @Override public void onSurfaceTextureAvailable(SurfaceTexture texture, int width, int height) {
        if (resumed) {
            open(texture);
        }
    }

    @Override public void onSurfaceTextureSizeChanged(SurfaceTexture texture, int width, int height) {
        fitPreview();
    }

    @Override public boolean onSurfaceTextureDestroyed(SurfaceTexture texture) {
        close();
        return true;
    }

    @Override public void onSurfaceTextureUpdated(SurfaceTexture texture) { }

    private int dp(int value) {
        return ScreenLayout.dp(this, value);
    }

    private void open(SurfaceTexture texture) {
        int ticket = ++generation;
        cameraHandler.post(() -> {
            closeCamera();
            if (!valid(ticket)) {
                return;
            }
            try {
                CameraManager manager = getSystemService(CameraManager.class);
                if (manager == null || !openRearCamera(manager, texture, ticket)) {
                    fail(ticket);
                }
            } catch (CameraAccessException | RuntimeException e) {
                fail(ticket);
            }
        });
    }

    private boolean openRearCamera(CameraManager manager, SurfaceTexture texture, int ticket)
            throws CameraAccessException {
        for (String id : manager.getCameraIdList()) {
            CameraCharacteristics info = manager.getCameraCharacteristics(id);
            Integer lens = info.get(CameraCharacteristics.LENS_FACING);
            StreamConfigurationMap map = info.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            if (lens == null || lens != CameraCharacteristics.LENS_FACING_BACK || map == null) {
                continue;
            }
            Size[] previewOptions = map.getOutputSizes(SurfaceTexture.class);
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
            runOnUiThread(() -> {
                if (valid(ticket)) {
                    previewSize = size;
                    sensorRotation = orientation == null ? 0 : orientation;
                    fitPreview();
                }
            });
            texture.setDefaultBufferSize(size.getWidth(), size.getHeight());
            surface = new Surface(texture);
            reader = ImageReader.newInstance(size.getWidth(), size.getHeight(), ImageFormat.YUV_420_888, 2);
            reader.setOnImageAvailableListener(images -> scan(images, ticket), cameraHandler);
            manager.openCamera(id, new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice device) {
                    if (!valid(ticket)) {
                        device.close();
                        return;
                    }
                    camera = device;
                    startPreview(device, ticket);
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
            return true;
        }
        return false;
    }

    private void startPreview(CameraDevice device, int ticket) {
        try {
            CaptureRequest.Builder request = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW);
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
        int relative = (sensorRotation - preview.getDisplay().getRotation() * 90 + 360) % 360;
        float cx = width / 2f;
        float cy = height / 2f;
        float frameWidth = previewSize.getWidth();
        float frameHeight = previewSize.getHeight();
        boolean quarterTurn = relative % 180 == 90;
        float scale = Math.min(width / (quarterTurn ? frameHeight : frameWidth),
                height / (quarterTurn ? frameWidth : frameHeight));
        Matrix transform = new Matrix();
        transform.setRectToRect(new RectF(0, 0, width, height),
                new RectF(cx - frameWidth * scale / 2, cy - frameHeight * scale / 2,
                        cx + frameWidth * scale / 2, cy + frameHeight * scale / 2),
                Matrix.ScaleToFit.FILL);
        transform.postRotate(relative, cx, cy);
        preview.setTransform(transform);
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
            if (Pairing.parse(qr) == null) {
                runOnUiThread(() -> {
                    if (valid(ticket)) {
                        instructions.setText(R.string.qr_invalid);
                    }
                });
                return;
            }
            accepted = true;
            runOnUiThread(() -> {
                if (ticket == generation && !isFinishing()) {
                    setResult(RESULT_OK, new Intent().putExtra(QR, qr));
                    finish();
                } else {
                    accepted = false;
                }
            });
        } catch (ReaderException | IllegalStateException ignored) {
            // A frame can lack a QR code or arrive just as its image reader closes.
        } finally {
            decoder.reset();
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
        if (surface != null) {
            surface.release();
            surface = null;
        }
    }
}

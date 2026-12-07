package app.amirror.helper

import android.content.Intent
import android.content.res.Configuration
import android.graphics.ImageFormat
import android.hardware.camera2.CameraAccessException
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CaptureRequest
import android.hardware.display.DisplayManager
import android.media.ImageReader
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.SystemClock
import android.util.Size
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import app.amirror.helper.ui.theme.AmirrorTheme
import com.google.zxing.BinaryBitmap
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader

class ScannerActivity : ComponentActivity(), SurfaceHolder.Callback {
    private val decoder = QRCodeReader()
    private var previewView: SurfaceView? = null
    private lateinit var cameraThread: HandlerThread
    private lateinit var cameraHandler: Handler
    private var camera: CameraDevice? = null
    private var capture: CameraCaptureSession? = null
    private var reader: ImageReader? = null
    private var lastScan = 0L
    private var resumed = false

    @Volatile
    private var accepted = false

    @Volatile
    private var generation = 0

    private var previewSize: Size? = null
    private var sensorRotation = 0
    private var surfaceWidth = 0
    private var surfaceHeight = 0
    private var startCamera: (() -> Unit)? = null
    private var displays: DisplayManager? = null

    private var instructionsResId by mutableIntStateOf(R.string.scan_instructions)
    private var previewSpanPx by mutableFloatStateOf(0f)

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(id: Int) = Unit
        override fun onDisplayRemoved(id: Int) = Unit
        override fun onDisplayChanged(id: Int) {
            val display = previewView?.display
            if (display != null && display.displayId == id) {
                fitPreview()
            }
        }
    }

    @OptIn(ExperimentalMaterial3Api::class)
    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        cameraThread = HandlerThread("amirror QR scanner").apply { start() }
        cameraHandler = Handler(cameraThread.looper)
        displays = getSystemService(DisplayManager::class.java)

        setContent {
            AmirrorTheme {
                Scaffold(
                    topBar = {
                        TopAppBar(
                            title = { Text(stringResource(R.string.scan_title)) },
                            navigationIcon = {
                                IconButton(
                                    onClick = { finish() },
                                    modifier = Modifier.sizeIn(minWidth = 48.dp, minHeight = 48.dp),
                                ) {
                                    Icon(
                                        imageVector = Icons.Rounded.Close,
                                        contentDescription = stringResource(R.string.close_scanner),
                                    )
                                }
                            },
                        )
                    },
                ) { innerPadding ->
                    Column(
                        modifier = Modifier
                            .fillMaxSize()
                            .padding(innerPadding)
                            .consumeWindowInsets(innerPadding)
                            .imePadding()
                            .padding(horizontal = 16.dp, vertical = 12.dp),
                    ) {
                        Surface(
                            color = MaterialTheme.colorScheme.surfaceContainerHigh,
                            contentColor = MaterialTheme.colorScheme.onSurface,
                            shape = MaterialTheme.shapes.medium,
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(bottom = 12.dp)
                                .semantics { liveRegion = LiveRegionMode.Polite },
                        ) {
                            Text(
                                text = stringResource(instructionsResId),
                                style = MaterialTheme.typography.bodyMedium,
                                modifier = Modifier.padding(14.dp),
                            )
                        }

                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .weight(1f)
                                .clip(MaterialTheme.shapes.large),
                            contentAlignment = Alignment.Center,
                        ) {
                            AndroidView(
                                factory = { ctx ->
                                    SurfaceView(ctx).also { view ->
                                        previewView = view
                                        view.holder.addCallback(this@ScannerActivity)
                                        view.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
                                            fitPreview()
                                        }
                                    }
                                },
                                modifier = Modifier.fillMaxSize(),
                            )
                            ViewfinderOverlay(previewSpanPx = previewSpanPx)
                        }
                    }
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        displays?.registerDisplayListener(displayListener, Handler(mainLooper))
        if (previewView?.holder?.surface?.isValid == true) {
            open()
        }
    }

    override fun onPause() {
        resumed = false
        displays?.unregisterDisplayListener(displayListener)
        close()
        super.onPause()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        if (resumed && previewView?.holder?.surface?.isValid == true) {
            open()
        }
    }

    override fun onDestroy() {
        previewView?.holder?.removeCallback(this)
        cameraThread.quitSafely()
        super.onDestroy()
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        if (resumed) {
            open()
        }
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        surfaceWidth = width
        surfaceHeight = height
        startWhenSized()
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        surfaceWidth = 0
        surfaceHeight = 0
        close()
    }

    private fun open() {
        close()
        accepted = false
        val ticket = generation
        cameraHandler.post {
            if (!valid(ticket)) return@post
            try {
                val manager = getSystemService(CameraManager::class.java)
                if (manager == null || !prepareRearCamera(manager, ticket)) {
                    fail(ticket)
                }
            } catch (_: CameraAccessException) {
                fail(ticket)
            } catch (_: RuntimeException) {
                fail(ticket)
            }
        }
    }

    private fun prepareRearCamera(manager: CameraManager, ticket: Int): Boolean {
        for (id in manager.cameraIdList) {
            val info = manager.getCameraCharacteristics(id)
            val lens = info.get(CameraCharacteristics.LENS_FACING)
            val map = info.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
            if (lens != CameraCharacteristics.LENS_FACING_BACK || map == null) continue

            val previewOptions = map.getOutputSizes(SurfaceHolder::class.java) ?: continue
            val scanOptions = map.getOutputSizes(ImageFormat.YUV_420_888) ?: continue
            val previewSet = previewOptions.toSet()
            val size = scanOptions
                .filter { it.width <= 1280 && it.height <= 960 && it in previewSet }
                .maxByOrNull { it.width * it.height }
                ?: continue

            val orientation = info.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 0
            val supportsNoCrop = supportsNoRotateAndCrop(info)
            runOnUiThread {
                if (valid(ticket)) {
                    previewSize = size
                    sensorRotation = orientation
                    val holder = previewView?.holder ?: return@runOnUiThread
                    startCamera = {
                        val surface = holder.surface
                        cameraHandler.post { openCamera(manager, id, size, surface, supportsNoCrop, ticket) }
                    }
                    holder.setFixedSize(size.width, size.height)
                    fitPreview()
                    startWhenSized()
                }
            }
            return true
        }
        return false
    }

    private fun supportsNoRotateAndCrop(info: CameraCharacteristics): Boolean {
        if (Build.VERSION.SDK_INT < 31) return false
        val modes = info.get(CameraCharacteristics.SCALER_AVAILABLE_ROTATE_AND_CROP_MODES) ?: return false
        return modes.any { it == CaptureRequest.SCALER_ROTATE_AND_CROP_NONE }
    }

    private fun startWhenSized() {
        val size = previewSize ?: return
        if (startCamera != null && surfaceWidth == size.width && surfaceHeight == size.height) {
            val start = startCamera
            startCamera = null
            start?.invoke()
        }
    }

    private fun openCamera(
        manager: CameraManager,
        id: String,
        size: Size,
        surface: Surface,
        supportsNoCrop: Boolean,
        ticket: Int,
    ) {
        if (!valid(ticket)) return
        try {
            reader = ImageReader.newInstance(size.width, size.height, ImageFormat.YUV_420_888, 2).apply {
                setOnImageAvailableListener({ images -> scan(images, ticket) }, cameraHandler)
            }
            manager.openCamera(
                id,
                object : CameraDevice.StateCallback() {
                    override fun onOpened(device: CameraDevice) {
                        if (!valid(ticket)) {
                            device.close()
                            return
                        }
                        camera = device
                        startPreview(device, surface, supportsNoCrop, ticket)
                    }

                    override fun onDisconnected(device: CameraDevice) {
                        device.close()
                        fail(ticket)
                    }

                    override fun onError(device: CameraDevice, error: Int) {
                        device.close()
                        fail(ticket)
                    }
                },
                cameraHandler,
            )
        } catch (_: CameraAccessException) {
            fail(ticket)
        } catch (_: SecurityException) {
            fail(ticket)
        } catch (_: RuntimeException) {
            fail(ticket)
        }
    }

    private fun startPreview(
        device: CameraDevice,
        surface: Surface,
        supportsNoCrop: Boolean,
        ticket: Int,
    ) {
        val scanSurface = reader?.surface ?: return
        try {
            val request = device.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW).apply {
                if (Build.VERSION.SDK_INT >= 31 && supportsNoCrop) {
                    set(CaptureRequest.SCALER_ROTATE_AND_CROP, CaptureRequest.SCALER_ROTATE_AND_CROP_NONE)
                }
                addTarget(surface)
                addTarget(scanSurface)
            }
            @Suppress("DEPRECATION")
            device.createCaptureSession(
                listOf(surface, scanSurface),
                object : CameraCaptureSession.StateCallback() {
                    override fun onConfigured(session: CameraCaptureSession) {
                        if (!valid(ticket)) {
                            session.close()
                            return
                        }
                        capture = session
                        try {
                            session.setRepeatingRequest(request.build(), null, cameraHandler)
                        } catch (_: CameraAccessException) {
                            fail(ticket)
                        } catch (_: RuntimeException) {
                            fail(ticket)
                        }
                    }

                    override fun onConfigureFailed(session: CameraCaptureSession) {
                        session.close()
                        fail(ticket)
                    }
                },
                cameraHandler,
            )
        } catch (_: CameraAccessException) {
            fail(ticket)
        } catch (_: RuntimeException) {
            fail(ticket)
        }
    }

    private fun fitPreview() {
        val view = previewView ?: return
        val size = previewSize ?: return
        val display = view.display ?: return
        if (view.width == 0 || view.height == 0) return
        val frame = PreviewGeometry(
            view.width,
            view.height,
            size.width,
            size.height,
            sensorRotation,
            display.rotation * 90,
        )
        view.scaleX = frame.width / view.width
        view.scaleY = frame.height / view.height
        previewSpanPx = minOf(frame.width, frame.height)
    }

    private fun scan(images: ImageReader, ticket: Int) {
        try {
            val image = images.acquireLatestImage() ?: return
            image.use { img ->
                val now = SystemClock.elapsedRealtime()
                if (!valid(ticket) || now - lastScan < 150) return
                lastScan = now
                val width = img.width
                val height = img.height
                val plane = img.planes[0]
                val source = plane.buffer
                val luminance = ByteArray(width * height)
                for (row in 0 until height) {
                    source.position(row * plane.rowStride)
                    if (plane.pixelStride == 1) {
                        source.get(luminance, row * width, width)
                    } else {
                        val start = source.position()
                        for (col in 0 until width) {
                            luminance[row * width + col] = source.get(start + col * plane.pixelStride)
                        }
                    }
                }
                val pixels = PlanarYUVLuminanceSource(luminance, width, height, 0, 0, width, height, false)
                val qr = decoder.decode(BinaryBitmap(HybridBinarizer(pixels))).text
                val result = Pairing.identify(qr)
                runOnUiThread { handleScan(qr, result, ticket) }
            }
        } catch (_: ReaderException) {
            // Frame lacks a QR code.
        } catch (_: IllegalStateException) {
            // ImageReader closing.
        } finally {
            decoder.reset()
        }
    }

    private fun handleScan(qr: String, result: Pairing.Scan, ticket: Int) {
        if (!valid(ticket) || isFinishing) return
        val feedback = when (result) {
            Pairing.Scan.HELPER -> {
                accepted = true
                setResult(RESULT_OK, Intent().putExtra(QR, qr))
                finish()
                return
            }
            Pairing.Scan.WIRELESS_DEBUGGING -> R.string.qr_wireless_debugging
            Pairing.Scan.UNSUPPORTED_HELPER -> R.string.qr_unsupported
            Pairing.Scan.OTHER -> R.string.qr_invalid
        }
        instructionsResId = feedback
    }

    private fun valid(ticket: Int): Boolean = ticket == generation && !accepted

    private fun fail(ticket: Int) {
        runOnUiThread {
            if (valid(ticket) && !isFinishing) {
                setResult(RESULT_CANCELED, Intent().putExtra(CAMERA_FAILED, true))
                finish()
            }
        }
    }

    private fun close() {
        generation++
        startCamera = null
        previewSize = null
        cameraHandler.post {
            capture?.close()
            capture = null
            camera?.close()
            camera = null
            reader?.close()
            reader = null
        }
    }

    companion object {
        const val QR: String = "app.amirror.helper.QR"
        const val CAMERA_FAILED: String = "app.amirror.helper.CAMERA_FAILED"
    }
}

@Composable
private fun ViewfinderOverlay(previewSpanPx: Float) {
    val outlineColor = MaterialTheme.colorScheme.inverseOnSurface
    val shadowColor = MaterialTheme.colorScheme.scrim.copy(alpha = 0.55f)
    Canvas(modifier = Modifier.fillMaxSize()) {
        val span = if (previewSpanPx > 0f) previewSpanPx else minOf(size.width, size.height)
        val side = minOf(span * 0.72f, 320.dp.toPx())
        val left = (size.width - side) / 2f
        val top = (size.height - side) / 2f
        val right = left + side
        val bottom = top + side
        val arm = minOf(side / 4f, 28.dp.toPx())

        fun drawBrackets(color: androidx.compose.ui.graphics.Color, strokePx: Float) {
            val pairs = listOf(
                Offset(left, top + arm) to Offset(left, top),
                Offset(left, top) to Offset(left + arm, top),
                Offset(right - arm, top) to Offset(right, top),
                Offset(right, top) to Offset(right, top + arm),
                Offset(left, bottom - arm) to Offset(left, bottom),
                Offset(left, bottom) to Offset(left + arm, bottom),
                Offset(right - arm, bottom) to Offset(right, bottom),
                Offset(right, bottom) to Offset(right, bottom - arm),
            )
            for ((start, end) in pairs) {
                drawLine(color = color, start = start, end = end, strokeWidth = strokePx, cap = StrokeCap.Round)
            }
        }

        drawBrackets(shadowColor, 6.dp.toPx())
        drawBrackets(outlineColor, 3.dp.toPx())
    }
}

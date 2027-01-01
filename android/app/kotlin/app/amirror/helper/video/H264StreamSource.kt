package app.amirror.helper

import android.content.Context
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.SystemClock
import android.util.DisplayMetrics
import android.view.Display
import android.view.Surface
import android.view.WindowManager
import java.io.IOException
import java.util.function.Consumer

/**
 * Hardware MediaCodec H.264 surface streamer for amirror Helper.
 * Streams `"AMV\x01"` Annex-B packets directly from a VirtualDisplay input surface at up to 30 fps
 * with automatic rotation/fold rebuild and graceful fallback to JPEG [FrameSource].
 */
internal class H264StreamSource(
    private val context: Context,
    private val projection: MediaProjection,
    private val capture: Handler,
    private val output: Consumer<FrameSource.Frame?>,
    private val onFallbackToJpeg: Consumer<VirtualDisplay?>,
    private val stopped: Runnable,
) {
    private val displays: DisplayManager? = context.getSystemService(DisplayManager::class.java)
    private val state = FrameGeometryState(Build.VERSION.SDK_INT >= 34)
    private var virtualDisplay: VirtualDisplay? = null
    private var codec: MediaCodec? = null
    private var inputSurface: Surface? = null
    private var encodedWidth = 0
    private var encodedHeight = 0
    private var closed = false
    private var fellBack = false
    private var hasEmittedConfig = false
    private var cachedConfigPacket: ByteArray? = null

    private val projectionEvents = object : MediaProjection.Callback() {
        override fun onStop() {
            stopped.run()
        }

        override fun onCapturedContentResize(width: Int, height: Int) {
            if (virtualDisplay != null && !closed) {
                resize(width, height)
            }
        }

        override fun onCapturedContentVisibilityChanged(isVisible: Boolean) {
            if (state.setVisible(isVisible)) {
                output.accept(null)
            }
        }
    }

    private val displayEvents = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(id: Int) = Unit

        override fun onDisplayRemoved(id: Int) {
            if (id == Display.DEFAULT_DISPLAY) {
                stopped.run()
            }
        }

        override fun onDisplayChanged(id: Int) {
            if (id == Display.DEFAULT_DISPLAY && virtualDisplay != null && !closed) {
                val fresh = readDisplay()
                if (fresh == null) {
                    state.invalidate()
                    output.accept(null)
                    return
                }
                when (state.onDisplayChanged(fresh)) {
                    FrameGeometryState.DisplayAction.RESIZE_VIRTUAL_DISPLAY -> {
                        output.accept(null)
                        rebuildPipeline(state.captureWidth(), state.captureHeight(), fresh.density)
                    }
                    FrameGeometryState.DisplayAction.INVALIDATE_ONLY -> output.accept(null)
                    FrameGeometryState.DisplayAction.NONE -> Unit
                }
            }
        }
    }

    fun start(): Boolean {
        val initial = readDisplay()
        if (initial == null || !CastService.canShare(context)) {
            stopped.run()
            return false
        }
        state.start(initial)
        return try {
            val surface = configureEncoder(initial.width, initial.height)
            projection.registerCallback(projectionEvents, capture)
            displays?.registerDisplayListener(displayEvents, capture)
            virtualDisplay = projection.createVirtualDisplay(
                "amirror h264 screen",
                encodedWidth,
                encodedHeight,
                initial.density,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                surface,
                null,
                capture,
            )
            if (virtualDisplay == null) {
                triggerFallback()
                false
            } else {
                true
            }
        } catch (e: IOException) {
            triggerFallback()
            false
        } catch (e: RuntimeException) {
            triggerFallback()
            false
        }
    }

    fun current(frame: FrameSource.Frame?, controls: Boolean): Boolean {
        if (frame == null) return false
        val fresh = if (controls) readDisplay() else null
        return state.isFrameCurrent(frame.version, frame.geometry, frame.hasMask, controls, fresh)
    }

    fun requestSyncFrame() {
        if (closed) return
        val config = cachedConfigPacket
        val geometry = state.currentGeometry()
        if (config != null && geometry != null && state.isVisible() && CastService.canShare(context)) {
            output.accept(
                FrameSource.Frame(
                    config,
                    null,
                    geometry,
                    state.frameVersion(),
                    SystemClock.uptimeMillis(),
                ),
            )
        }
        try {
            val params = Bundle().apply {
                putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
            }
            codec?.setParameters(params)
        } catch (_: RuntimeException) {
            // Encoder may be rebuilding.
        }
    }

    fun close(stopProjection: Boolean = true) {
        if (closed) return
        closed = true
        releaseEncoderAndDisplay(stopProjection = stopProjection, releaseDisplay = true)
    }

    private fun triggerFallback() {
        if (fellBack || closed) return
        fellBack = true
        closed = true
        val existingDisplay = virtualDisplay
        virtualDisplay = null
        try { existingDisplay?.surface = null } catch (_: RuntimeException) { }
        releaseEncoderAndDisplay(stopProjection = false, releaseDisplay = false)
        onFallbackToJpeg.accept(existingDisplay)
    }

    private fun resize(newWidth: Int, newHeight: Int) {
        val fresh = readDisplay()
        if (fresh == null || newWidth <= 0 || newHeight <= 0) {
            stopped.run()
            return
        }
        val rebuild = state.onCapturedContentResize(newWidth, newHeight, fresh)
        if (!rebuild) return
        output.accept(null)
        rebuildPipeline(newWidth, newHeight, fresh.density)
    }

    private fun rebuildPipeline(sourceWidth: Int, sourceHeight: Int, density: Int) {
        try {
            virtualDisplay?.surface = null
            releaseEncoderOnly()
            val surface = configureEncoder(sourceWidth, sourceHeight)
            virtualDisplay?.resize(encodedWidth, encodedHeight, density)
            virtualDisplay?.surface = surface
        } catch (e: IOException) {
            triggerFallback()
        } catch (e: RuntimeException) {
            triggerFallback()
        }
    }

    private fun configureEncoder(sourceWidth: Int, sourceHeight: Int): Surface {
        val factor = minOf(1.0, MAX_SIDE.toDouble() / maxOf(sourceWidth, sourceHeight))
        encodedWidth = VideoPacket.roundToEven((sourceWidth * factor).toInt(), minSize = 64, maxSize = MAX_SIDE)
        encodedHeight = VideoPacket.roundToEven((sourceHeight * factor).toInt(), minSize = 64, maxSize = MAX_SIDE)
        hasEmittedConfig = false
        cachedConfigPacket = null

        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, encodedWidth, encodedHeight).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, BIT_RATE_BPS)
            setInteger(MediaFormat.KEY_FRAME_RATE, TARGET_FPS)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, KEYFRAME_INTERVAL_SECONDS)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            if (Build.VERSION.SDK_INT >= 30) {
                setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
        }

        val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        encoder.setCallback(object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(mc: MediaCodec, index: Int) = Unit

            override fun onOutputBufferAvailable(
                mc: MediaCodec,
                index: Int,
                info: MediaCodec.BufferInfo,
            ) {
                if (closed || mc !== codec) {
                    try { mc.releaseOutputBuffer(index, false) } catch (_: RuntimeException) { }
                    return
                }
                try {
                    val outBuf = mc.getOutputBuffer(index)
                    if (outBuf != null && info.size > 0 && state.isVisible() && CastService.canShare(context)) {
                        val live = readDisplay()
                        val geometry = state.syncForSample(live)
                        if (geometry != null) {
                            var flags = 0
                            if ((info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) {
                                flags = flags or VideoPacket.FLAG_CONFIG
                                hasEmittedConfig = true
                            }
                            if ((info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0) {
                                flags = flags or VideoPacket.FLAG_KEYFRAME
                            }
                            if (hasEmittedConfig) {
                                val wire = VideoPacket.encodeFromBuffer(
                                    flags = flags,
                                    width = encodedWidth,
                                    height = encodedHeight,
                                    buffer = outBuf,
                                    offset = info.offset,
                                    size = info.size,
                                )
                                if (wire != null) {
                                    if ((flags and VideoPacket.FLAG_CONFIG) != 0) {
                                        cachedConfigPacket = wire
                                    }
                                    // Keep H.264 strictly view-only (null pixel mask) so ControlService never
                                    // authorizes gestures on pixels that were not pixel-verified.
                                    output.accept(
                                        FrameSource.Frame(
                                            wire,
                                            null,
                                            geometry,
                                            state.frameVersion(),
                                            SystemClock.uptimeMillis(),
                                        ),
                                    )
                                }
                            }
                        }
                    }
                } catch (_: RuntimeException) {
                    // Skip transient buffer race during encoder teardown.
                } finally {
                    try { mc.releaseOutputBuffer(index, false) } catch (_: RuntimeException) { }
                }
            }

            override fun onError(mc: MediaCodec, e: MediaCodec.CodecException) {
                if (mc === codec && !closed) {
                    triggerFallback()
                }
            }

            override fun onOutputFormatChanged(mc: MediaCodec, format: MediaFormat) = Unit
        }, capture)

        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        val surface = encoder.createInputSurface()
        encoder.start()
        codec = encoder
        inputSurface = surface
        return surface
    }

    private fun releaseEncoderOnly() {
        try { codec?.stop() } catch (_: RuntimeException) { }
        try { codec?.release() } catch (_: RuntimeException) { }
        codec = null
        try { inputSurface?.release() } catch (_: RuntimeException) { }
        inputSurface = null
    }

    private fun releaseEncoderAndDisplay(stopProjection: Boolean, releaseDisplay: Boolean) {
        if (releaseDisplay) {
            try { virtualDisplay?.release() } catch (_: RuntimeException) { }
            virtualDisplay = null
        }
        releaseEncoderOnly()
        try { displays?.unregisterDisplayListener(displayEvents) } catch (_: RuntimeException) { }
        try { projection.unregisterCallback(projectionEvents) } catch (_: RuntimeException) { }
        if (stopProjection) {
            try { projection.stop() } catch (_: RuntimeException) { }
        }
    }

    private fun readDisplay(): FrameGeometryState.Geometry? {
        val active = displays?.getDisplay(Display.DEFAULT_DISPLAY) ?: return null
        if (active.state != Display.STATE_ON) return null
        val metrics = DisplayMetrics()
        @Suppress("DEPRECATION")
        active.getRealMetrics(metrics)
        var width = metrics.widthPixels
        var height = metrics.heightPixels
        val density = metrics.densityDpi
        if (Build.VERSION.SDK_INT >= 30) {
            try {
                val displayContext = context.createDisplayContext(active)
                val wm = displayContext.getSystemService(WindowManager::class.java)
                if (wm != null) {
                    val bounds = wm.maximumWindowMetrics.bounds
                    if (bounds.width() > 0 && bounds.height() > 0) {
                        width = bounds.width()
                        height = bounds.height()
                    }
                }
            } catch (_: RuntimeException) {
                // Fall back to Display.getRealMetrics().
            }
        }
        if (width <= 0 || height <= 0 || density <= 0) return null
        return FrameGeometryState.Geometry(width, height, density, active.rotation)
    }

    private companion object {
        const val MAX_SIDE = 1280
        const val BIT_RATE_BPS = 4_000_000
        const val TARGET_FPS = 30
        const val KEYFRAME_INTERVAL_SECONDS = 2
    }
}

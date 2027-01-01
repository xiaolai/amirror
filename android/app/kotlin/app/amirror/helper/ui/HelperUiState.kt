package app.amirror.helper.ui

import com.spina.amirror.generated.SpinaDefaults
import com.spina.amirror.generated.SpinaKernelBridge

enum class HelperSessionMode {
    IDLE,
    CONNECTING,
    FULL_CONTROL,
    VIEW_ONLY,
}

enum class VideoTransportMode(val wireName: String) {
    H264_HARDWARE("h264"),
    ADAPTIVE_JPEG("jpeg");

    companion object {
        fun fromWireName(name: String?): VideoTransportMode {
            return if (name.equals("h264", ignoreCase = true)) H264_HARDWARE else ADAPTIVE_JPEG
        }
    }
}

data class HelperUiState(
    val isRunning: Boolean = false,
    val statusResId: Int = 0,
    val feedbackResId: Int = 0,
    val controlsServiceEnabled: Boolean = false,
    val controlsOptIn: Boolean = true,
    val preferH264: Boolean = true,
    val activeVideoMode: VideoTransportMode = VideoTransportMode.H264_HARDWARE,
    val pendingQr: String? = null,
    val pairingRemainingSeconds: Int = 0,
    val askingProjection: Boolean = false,
    val requiresRestrictedSettingsGuide: Boolean = false,
    val showNotificationAccessCard: Boolean = false,
    val notificationAccessGranted: Boolean = false,
) {
    val sessionMode: HelperSessionMode
        get() = when {
            !isRunning -> HelperSessionMode.IDLE
            statusResId == 0 -> HelperSessionMode.CONNECTING
            controlsServiceEnabled && controlsOptIn -> HelperSessionMode.FULL_CONTROL
            else -> HelperSessionMode.VIEW_ONLY
        }

    val hasPendingPairing: Boolean
        get() = !isRunning && pendingQr != null

    val pairingProgressFraction: Float
        get() = (pairingRemainingSeconds.toFloat() / PAIRING_LIFETIME_SECONDS.toFloat())
            .coerceIn(0f, 1f)

    companion object {
        const val PAIRING_LIFETIME_SECONDS = 120
        const val EXPECTED_KERNEL_ABI_VERSION: Int = SpinaKernelBridge.EXPECTED_ABI_VERSION
        const val MEDIA_ABI_VERSION: Long = SpinaDefaults.MEDIA_ABI_VERSION
        const val MAX_CLIPBOARD_BYTES: Long = SpinaDefaults.MAX_CLIPBOARD_BYTES
        const val DEFAULT_VIDEO_QUALITY: String = SpinaDefaults.MIRROR_VIDEO_QUALITY

        fun remainingPairingSeconds(scannedAtMs: Long, nowMs: Long): Int {
            if (scannedAtMs <= 0L) return 0
            val elapsedMs = (nowMs - scannedAtMs).coerceAtLeast(0L)
            val remainingMs = (PAIRING_LIFETIME_SECONDS * 1000L - elapsedMs).coerceAtLeast(0L)
            return ((remainingMs + 999L) / 1000L).toInt()
        }
    }
}

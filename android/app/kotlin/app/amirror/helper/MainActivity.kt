package app.amirror.helper

import android.Manifest
import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.SystemClock
import android.provider.Settings
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.amirror.helper.ui.HelperHomeScreen
import app.amirror.helper.ui.HelperUiState
import app.amirror.helper.ui.VideoTransportMode
import app.amirror.helper.ui.theme.AmirrorTheme
import app.amirror.notifications.MirrorListener
import kotlinx.coroutines.delay

class MainActivity : ComponentActivity() {
    private var uiState by mutableStateOf(HelperUiState())
    private var scannedAtMs by mutableLongStateOf(0L)
    private var askedNotificationPermission = false

    private val notificationPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { _ ->
            proceedToProjectionConsent()
        }

    private val cameraPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            if (granted) {
                launchScanner()
            } else {
                uiState = uiState.copy(feedbackResId = R.string.camera_permission)
            }
        }

    private val scannerLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            val data = result.data
            val qr = data?.getStringExtra(ScannerActivity.QR)
            if (result.resultCode == RESULT_OK && Pairing.parse(qr) != null) {
                scannedAtMs = SystemClock.elapsedRealtime()
                val savedOptIn = DeviceIdentity.controlsOptIn(this)
                uiState = uiState.copy(
                    pendingQr = qr,
                    pairingRemainingSeconds = HelperUiState.PAIRING_LIFETIME_SECONDS,
                    controlsOptIn = savedOptIn,
                    feedbackResId = 0,
                )
            } else if (data?.getBooleanExtra(ScannerActivity.CAMERA_FAILED, false) == true) {
                uiState = uiState.copy(feedbackResId = R.string.camera_error)
            }
        }

    private val projectionLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            val qr = uiState.pendingQr
            val remaining = HelperUiState.remainingPairingSeconds(scannedAtMs, SystemClock.elapsedRealtime())
            if (result.resultCode == RESULT_OK && result.data != null && qr != null && remaining > 0) {
                val startIntent = Intent(this, CastService::class.java)
                    .putExtra(CastService.CONSENT, result.data)
                    .putExtra(CastService.PAIRING, qr)
                    .putExtra(CastService.CONTROLS, uiState.controlsOptIn && ControlService.isAvailable())
                scannedAtMs = 0L
                uiState = uiState.copy(
                    pendingQr = null,
                    pairingRemainingSeconds = 0,
                    askingProjection = false,
                    feedbackResId = 0,
                )
                launchCastService(startIntent)
            } else {
                uiState = uiState.copy(
                    askingProjection = false,
                    feedbackResId = if (qr != null) R.string.screen_denied else uiState.feedbackResId,
                )
            }
            refreshLiveState()
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)

        if (savedInstanceState != null) {
            askedNotificationPermission = savedInstanceState.getBoolean(STATE_ASKED_NOTIF, false)
            val savedQr = savedInstanceState.getString(STATE_PENDING_QR)
            val savedScannedAt = savedInstanceState.getLong(STATE_SCANNED_AT_MS, 0L)
            if (savedQr != null && Pairing.parse(savedQr) != null && savedScannedAt > 0L) {
                scannedAtMs = savedScannedAt
                uiState = uiState.copy(
                    pendingQr = savedQr,
                    pairingRemainingSeconds = HelperUiState.remainingPairingSeconds(
                        savedScannedAt,
                        SystemClock.elapsedRealtime(),
                    ),
                )
            }
        }

        uiState = uiState.copy(
            controlsOptIn = DeviceIdentity.controlsOptIn(this),
            preferH264 = DeviceIdentity.preferH264(this),
            requiresRestrictedSettingsGuide = Build.VERSION.SDK_INT >= 33,
            showNotificationAccessCard = Build.VERSION.SDK_INT >= 31,
        )
        refreshLiveState()

        setContent {
            LaunchedEffect(Unit) {
                while (true) {
                    refreshLiveState()
                    delay(350L)
                }
            }

            AmirrorTheme {
                HelperHomeScreen(
                    state = uiState,
                    onScanQr = ::scanQr,
                    onShareScreen = ::requestProjection,
                    onCancelPairing = ::cancelPairing,
                    onSendClipboard = ::sendClipboard,
                    onStopSharing = ::stopSharing,
                    onToggleControlsOptIn = ::toggleControlsOptIn,
                    onTogglePreferH264 = ::togglePreferH264,
                    onOpenAppInfo = ::openAppInfo,
                    onOpenAccessibility = ::openAccessibility,
                    onOpenNotificationAccess = ::openNotificationAccess,
                )
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean(STATE_ASKED_NOTIF, askedNotificationPermission)
        uiState.pendingQr?.let { outState.putString(STATE_PENDING_QR, it) }
        if (scannedAtMs > 0L) outState.putLong(STATE_SCANNED_AT_MS, scannedAtMs)
    }

    override fun onResume() {
        super.onResume()
        refreshLiveState()
    }

    private fun refreshLiveState() {
        val now = SystemClock.elapsedRealtime()
        var pendingQr = uiState.pendingQr
        var remaining = 0
        var feedback = uiState.feedbackResId
        if (pendingQr != null) {
            remaining = HelperUiState.remainingPairingSeconds(scannedAtMs, now)
            if (remaining <= 0) {
                pendingQr = null
                scannedAtMs = 0L
                feedback = R.string.pairing_expired
            }
        }
        val running = CastService.isRunning()
        val controlsAvailable = ControlService.isAvailable()
        val activeCodec = VideoTransportMode.fromWireName(CastService.activeVideoCodec())
        val notifGranted = if (Build.VERSION.SDK_INT >= 31) {
            getSystemService(NotificationManager::class.java)
                ?.isNotificationListenerAccessGranted(ComponentName(this, MirrorListener::class.java)) == true
        } else {
            false
        }
        uiState = uiState.copy(
            isRunning = running,
            statusResId = CastService.status(),
            feedbackResId = feedback,
            controlsServiceEnabled = controlsAvailable,
            activeVideoMode = activeCodec,
            pendingQr = pendingQr,
            pairingRemainingSeconds = remaining,
            notificationAccessGranted = notifGranted,
        )
    }

    private fun scanQr() {
        CastService.clearResult()
        uiState = uiState.copy(feedbackResId = 0)
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            cameraPermissionLauncher.launch(Manifest.permission.CAMERA)
        } else {
            launchScanner()
        }
    }

    private fun launchScanner() {
        scannerLauncher.launch(Intent(this, ScannerActivity::class.java))
    }

    private fun requestProjection() {
        refreshLiveState()
        if (uiState.askingProjection || uiState.pendingQr == null || CastService.isRunning()) {
            return
        }
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !askedNotificationPermission
        ) {
            askedNotificationPermission = true
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            return
        }
        proceedToProjectionConsent()
    }

    private fun proceedToProjectionConsent() {
        refreshLiveState()
        if (uiState.askingProjection || uiState.pendingQr == null || CastService.isRunning()) {
            return
        }
        val lock = getSystemService(KeyguardManager::class.java)
        if (lock == null || lock.isDeviceLocked || lock.isKeyguardLocked) {
            uiState = uiState.copy(feedbackResId = R.string.locked)
            return
        }
        val manager = getSystemService(MediaProjectionManager::class.java)
        if (manager == null) {
            uiState = uiState.copy(feedbackResId = R.string.screen_error)
            return
        }
        val consent = if (Build.VERSION.SDK_INT >= 34) {
            manager.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
        } else {
            manager.createScreenCaptureIntent()
        }
        try {
            uiState = uiState.copy(askingProjection = true, feedbackResId = 0)
            projectionLauncher.launch(consent)
        } catch (_: ActivityNotFoundException) {
            uiState = uiState.copy(askingProjection = false, feedbackResId = R.string.screen_error)
        } catch (_: SecurityException) {
            uiState = uiState.copy(askingProjection = false, feedbackResId = R.string.screen_error)
        }
    }

    private fun cancelPairing() {
        scannedAtMs = 0L
        uiState = uiState.copy(
            pendingQr = null,
            pairingRemainingSeconds = 0,
            feedbackResId = 0,
        )
    }

    private fun launchCastService(startIntent: Intent) {
        try {
            startForegroundService(startIntent)
        } catch (_: IllegalStateException) {
            uiState = uiState.copy(feedbackResId = R.string.screen_error)
        } catch (_: SecurityException) {
            uiState = uiState.copy(feedbackResId = R.string.screen_error)
        }
    }

    private fun sendClipboard() {
        startService(Intent(this, CastService::class.java).setAction(CastService.SEND_CLIPBOARD))
    }

    private fun stopSharing() {
        stopService(Intent(this, CastService::class.java))
        refreshLiveState()
    }

    private fun toggleControlsOptIn(enabled: Boolean) {
        DeviceIdentity.setControlsOptIn(this, enabled)
        uiState = uiState.copy(controlsOptIn = enabled)
    }

    private fun togglePreferH264(enabled: Boolean) {
        DeviceIdentity.setPreferH264(this, enabled)
        uiState = uiState.copy(preferH264 = enabled)
    }

    private fun openAppInfo() {
        try {
            startActivity(
                Intent(
                    Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                    Uri.fromParts("package", packageName, null),
                ),
            )
        } catch (_: ActivityNotFoundException) {
            uiState = uiState.copy(feedbackResId = R.string.control_denied)
        }
    }

    private fun openAccessibility() {
        try {
            startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
        } catch (_: ActivityNotFoundException) {
            uiState = uiState.copy(feedbackResId = R.string.control_denied)
        }
    }

    private fun openNotificationAccess() {
        try {
            startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
        } catch (_: ActivityNotFoundException) {
            uiState = uiState.copy(feedbackResId = R.string.control_denied)
        }
    }

    private companion object {
        const val STATE_PENDING_QR = "pending_qr"
        const val STATE_SCANNED_AT_MS = "scanned_at_ms"
        const val STATE_ASKED_NOTIF = "asked_notif"
    }
}

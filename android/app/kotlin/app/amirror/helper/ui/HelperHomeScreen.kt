package app.amirror.helper.ui

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ScreenShare
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.ContentPasteGo
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material.icons.rounded.Hd
import androidx.compose.material.icons.rounded.Info
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.QrCodeScanner
import androidx.compose.material.icons.rounded.SettingsAccessibility
import androidx.compose.material.icons.rounded.StopCircle
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material3.AssistChip
import androidx.compose.material3.AssistChipDefaults
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.CenterAlignedTopAppBar
import androidx.compose.material3.ElevatedCard
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfo
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.window.core.layout.WindowSizeClass
import app.amirror.helper.R
import app.amirror.helper.ui.theme.AmirrorSpacing
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HelperHomeScreen(
    state: HelperUiState,
    onScanQr: () -> Unit,
    onShareScreen: () -> Unit,
    onCancelPairing: () -> Unit,
    onSendClipboard: () -> Unit,
    onStopSharing: () -> Unit,
    onToggleControlsOptIn: (Boolean) -> Unit,
    onTogglePreferH264: (Boolean) -> Unit,
    onOpenAppInfo: () -> Unit,
    onOpenAccessibility: () -> Unit,
    onOpenNotificationAccess: () -> Unit = {},
) {
    val snackbarHostState = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()
    val clipboardSentMessage = stringResource(R.string.clipboard_sent)
    val adaptiveInfo = currentWindowAdaptiveInfo()
    val isTwoPane = adaptiveInfo.windowSizeClass.isWidthAtLeastBreakpoint(
        WindowSizeClass.WIDTH_DP_MEDIUM_LOWER_BOUND,
    )

    BackHandler(enabled = state.hasPendingPairing && !state.askingProjection) {
        onCancelPairing()
    }

    Scaffold(
        topBar = {
            CenterAlignedTopAppBar(
                title = {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Devices,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.primary,
                        )
                        Text(
                            text = stringResource(R.string.app_name),
                            style = MaterialTheme.typography.titleLarge,
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.surface,
                ),
            )
        },
        snackbarHost = { SnackbarHost(hostState = snackbarHostState) },
        containerColor = MaterialTheme.colorScheme.surface,
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding)
                .consumeWindowInsets(innerPadding)
                .imePadding(),
            contentAlignment = Alignment.TopCenter,
        ) {
            val scrollState = rememberScrollState()
            if (isTwoPane) {
                Row(
                    modifier = Modifier
                        .widthIn(max = 1040.dp)
                        .fillMaxWidth()
                        .verticalScroll(scrollState)
                        .padding(horizontal = AmirrorSpacing.xxl, vertical = AmirrorSpacing.lg),
                    horizontalArrangement = Arrangement.spacedBy(AmirrorSpacing.xl),
                    verticalAlignment = Alignment.Top,
                ) {
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(AmirrorSpacing.lg),
                    ) {
                        PrimaryActionColumn(
                            state = state,
                            onScanQr = onScanQr,
                            onShareScreen = onShareScreen,
                            onCancelPairing = onCancelPairing,
                            onSendClipboard = {
                                onSendClipboard()
                                scope.launch { snackbarHostState.showSnackbar(clipboardSentMessage) }
                            },
                            onStopSharing = onStopSharing,
                            onToggleControlsOptIn = onToggleControlsOptIn,
                        )
                    }
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(AmirrorSpacing.lg),
                    ) {
                        SecondaryDetailsColumn(
                            state = state,
                            onToggleControlsOptIn = onToggleControlsOptIn,
                            onTogglePreferH264 = onTogglePreferH264,
                            onOpenAppInfo = onOpenAppInfo,
                            onOpenAccessibility = onOpenAccessibility,
                            onOpenNotificationAccess = onOpenNotificationAccess,
                        )
                    }
                }
            } else {
                Column(
                    modifier = Modifier
                        .widthIn(max = 560.dp)
                        .fillMaxWidth()
                        .verticalScroll(scrollState)
                        .padding(horizontal = AmirrorSpacing.xl, vertical = AmirrorSpacing.md),
                    verticalArrangement = Arrangement.spacedBy(AmirrorSpacing.lg),
                ) {
                    PrimaryActionColumn(
                        state = state,
                        onScanQr = onScanQr,
                        onShareScreen = onShareScreen,
                        onCancelPairing = onCancelPairing,
                        onSendClipboard = {
                            onSendClipboard()
                            scope.launch { snackbarHostState.showSnackbar(clipboardSentMessage) }
                        },
                        onStopSharing = onStopSharing,
                        onToggleControlsOptIn = onToggleControlsOptIn,
                    )
                    SecondaryDetailsColumn(
                        state = state,
                        onToggleControlsOptIn = onToggleControlsOptIn,
                        onTogglePreferH264 = onTogglePreferH264,
                        onOpenAppInfo = onOpenAppInfo,
                        onOpenAccessibility = onOpenAccessibility,
                        onOpenNotificationAccess = onOpenNotificationAccess,
                    )
                    Spacer(modifier = Modifier.height(12.dp))
                }
            }
        }
    }
}

@Composable
private fun PrimaryActionColumn(
    state: HelperUiState,
    onScanQr: () -> Unit,
    onShareScreen: () -> Unit,
    onCancelPairing: () -> Unit,
    onSendClipboard: () -> Unit,
    onStopSharing: () -> Unit,
    onToggleControlsOptIn: (Boolean) -> Unit,
) {
    AnimatedContent(
        targetState = when {
            state.isRunning -> "running"
            state.hasPendingPairing -> "pairing"
            else -> "idle"
        },
        label = "primary_helper_state",
    ) { phase ->
        when (phase) {
            "running" -> ActiveSessionCard(
                state = state,
                onSendClipboard = onSendClipboard,
                onStopSharing = onStopSharing,
            )
            "pairing" -> PendingPairingCard(
                state = state,
                onShareScreen = onShareScreen,
                onCancelPairing = onCancelPairing,
                onToggleControlsOptIn = onToggleControlsOptIn,
            )
            else -> IdleHeroCard(
                state = state,
                onScanQr = onScanQr,
            )
        }
    }

    val bannerRes = when {
        state.feedbackResId != 0 -> state.feedbackResId
        !state.isRunning && state.statusResId != 0 -> state.statusResId
        else -> 0
    }
    if (bannerRes != 0) {
        Surface(
            color = MaterialTheme.colorScheme.secondaryContainer,
            contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
            shape = MaterialTheme.shapes.medium,
            modifier = Modifier
                .fillMaxWidth()
                .semantics { liveRegion = LiveRegionMode.Polite },
        ) {
            Row(
                modifier = Modifier.padding(16.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(imageVector = Icons.Rounded.Info, contentDescription = null)
                Text(
                    text = stringResource(bannerRes),
                    style = MaterialTheme.typography.bodyMedium,
                )
            }
        }
    }
}

@Composable
private fun IdleHeroCard(
    state: HelperUiState,
    onScanQr: () -> Unit,
) {
    ElevatedCard(
        colors = CardDefaults.elevatedCardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
        ),
        shape = MaterialTheme.shapes.large,
        modifier = Modifier
            .fillMaxWidth()
            .animateContentSize(),
    ) {
        Column(
            modifier = Modifier.padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                HonestCapabilityBadge(
                    controlsReady = state.controlsServiceEnabled && state.controlsOptIn,
                    isConnecting = false,
                )
                VideoCodecChip(
                    mode = if (state.preferH264) VideoTransportMode.H264_HARDWARE else VideoTransportMode.ADAPTIVE_JPEG,
                )
            }

            Text(
                text = stringResource(R.string.intro),
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            Button(
                onClick = onScanQr,
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 56.dp),
                shape = MaterialTheme.shapes.large,
            ) {
                Icon(
                    imageVector = Icons.Rounded.QrCodeScanner,
                    contentDescription = null,
                    modifier = Modifier.size(20.dp),
                )
                Spacer(modifier = Modifier.width(8.dp))
                Text(
                    text = stringResource(R.string.scan),
                    style = MaterialTheme.typography.titleMedium,
                )
            }
        }
    }
}

@Composable
private fun ActiveSessionCard(
    state: HelperUiState,
    onSendClipboard: () -> Unit,
    onStopSharing: () -> Unit,
) {
    ElevatedCard(
        colors = CardDefaults.elevatedCardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
        ),
        shape = MaterialTheme.shapes.large,
        modifier = Modifier
            .fillMaxWidth()
            .animateContentSize(),
    ) {
        Column(
            modifier = Modifier.padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                HonestCapabilityBadge(
                    controlsReady = state.sessionMode == HelperSessionMode.FULL_CONTROL,
                    isConnecting = state.statusResId == R.string.connecting || state.statusResId == 0,
                )
                VideoCodecChip(mode = state.activeVideoMode)
            }

            val statusText = when {
                state.statusResId == R.string.connected_control && !state.controlsServiceEnabled ->
                    stringResource(R.string.connected_view)
                state.statusResId != 0 -> stringResource(state.statusResId)
                else -> stringResource(R.string.connecting)
            }
            Text(
                text = statusText,
                style = MaterialTheme.typography.titleMedium,
                color = MaterialTheme.colorScheme.onSurface,
                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
            )

            FilledTonalButton(
                onClick = onSendClipboard,
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 52.dp),
                shape = MaterialTheme.shapes.medium,
            ) {
                Icon(
                    imageVector = Icons.Rounded.ContentPasteGo,
                    contentDescription = null,
                    modifier = Modifier.size(20.dp),
                )
                Spacer(modifier = Modifier.width(8.dp))
                Text(
                    text = stringResource(R.string.send_clipboard),
                    style = MaterialTheme.typography.labelLarge,
                )
            }

            Button(
                onClick = onStopSharing,
                colors = ButtonDefaults.buttonColors(
                    containerColor = MaterialTheme.colorScheme.errorContainer,
                    contentColor = MaterialTheme.colorScheme.onErrorContainer,
                ),
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 52.dp),
                shape = MaterialTheme.shapes.medium,
            ) {
                Icon(
                    imageVector = Icons.Rounded.StopCircle,
                    contentDescription = null,
                    modifier = Modifier.size(20.dp),
                )
                Spacer(modifier = Modifier.width(8.dp))
                Text(
                    text = stringResource(R.string.stop),
                    style = MaterialTheme.typography.labelLarge,
                )
            }
        }
    }
}

@Composable
private fun PendingPairingCard(
    state: HelperUiState,
    onShareScreen: () -> Unit,
    onCancelPairing: () -> Unit,
    onToggleControlsOptIn: (Boolean) -> Unit,
) {
    ElevatedCard(
        colors = CardDefaults.elevatedCardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
        ),
        shape = MaterialTheme.shapes.large,
        modifier = Modifier
            .fillMaxWidth()
            .animateContentSize(),
    ) {
        Column(
            modifier = Modifier.padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Text(
                text = stringResource(R.string.ready_to_share),
                style = MaterialTheme.typography.titleMedium,
                modifier = Modifier.semantics { heading() },
            )

            LinearProgressIndicator(
                progress = { state.pairingProgressFraction },
                modifier = Modifier.fillMaxWidth(),
            )
            Text(
                text = stringResource(R.string.pairing_expires_in, state.pairingRemainingSeconds),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

            ListItem(
                headlineContent = { Text(stringResource(R.string.control_toggle)) },
                supportingContent = { Text(stringResource(R.string.control_support)) },
                trailingContent = {
                    Switch(
                        checked = state.controlsServiceEnabled && state.controlsOptIn,
                        onCheckedChange = onToggleControlsOptIn,
                        enabled = state.controlsServiceEnabled && !state.askingProjection,
                    )
                },
                colors = ListItemDefaults.colors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainer,
                ),
                modifier = Modifier.fillMaxWidth(),
            )

            Button(
                onClick = onShareScreen,
                enabled = !state.askingProjection,
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 56.dp),
                shape = MaterialTheme.shapes.large,
            ) {
                Icon(
                    imageVector = Icons.AutoMirrored.Rounded.ScreenShare,
                    contentDescription = null,
                    modifier = Modifier.size(20.dp),
                )
                Spacer(modifier = Modifier.width(8.dp))
                Text(
                    text = stringResource(R.string.share),
                    style = MaterialTheme.typography.titleMedium,
                )
            }

            OutlinedButton(
                onClick = onCancelPairing,
                enabled = !state.askingProjection,
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 48.dp),
                shape = MaterialTheme.shapes.large,
            ) {
                Text(
                    text = stringResource(R.string.cancel_pairing),
                    style = MaterialTheme.typography.labelLarge,
                )
            }
        }
    }
}

@Composable
private fun SecondaryDetailsColumn(
    state: HelperUiState,
    onToggleControlsOptIn: (Boolean) -> Unit,
    onTogglePreferH264: (Boolean) -> Unit,
    onOpenAppInfo: () -> Unit,
    onOpenAccessibility: () -> Unit,
    onOpenNotificationAccess: () -> Unit,
) {
    if (!state.controlsServiceEnabled) {
        RestrictedSettingsWizardCard(
            requiresRestrictedSettingsGuide = state.requiresRestrictedSettingsGuide,
            onOpenAppInfo = onOpenAppInfo,
            onOpenAccessibility = onOpenAccessibility,
        )
    } else if (!state.isRunning && !state.hasPendingPairing) {
        ElevatedCard(
            colors = CardDefaults.elevatedCardColors(
                containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
            ),
            shape = MaterialTheme.shapes.large,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(modifier = Modifier.padding(vertical = 8.dp)) {
                ListItem(
                    leadingContent = {
                        Icon(
                            imageVector = Icons.Rounded.CheckCircle,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.primary,
                        )
                    },
                    headlineContent = {
                        Text(
                            text = stringResource(R.string.controls_ready),
                            style = MaterialTheme.typography.titleSmall,
                            modifier = Modifier.semantics { heading() },
                        )
                    },
                    supportingContent = {
                        Text(stringResource(R.string.control_support))
                    },
                    trailingContent = {
                        Switch(
                            checked = state.controlsOptIn,
                            onCheckedChange = onToggleControlsOptIn,
                        )
                    },
                    colors = ListItemDefaults.colors(
                        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
                    ),
                )
            }
        }
    }

    ElevatedCard(
        colors = CardDefaults.elevatedCardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
        ),
        shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(modifier = Modifier.padding(vertical = 12.dp)) {
            Text(
                text = stringResource(R.string.stream_settings_title),
                style = MaterialTheme.typography.titleSmall,
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier
                    .padding(horizontal = 16.dp, vertical = 4.dp)
                    .semantics { heading() },
            )
            ListItem(
                leadingContent = {
                    Icon(imageVector = Icons.Rounded.Hd, contentDescription = null)
                },
                headlineContent = { Text(stringResource(R.string.video_h264_title)) },
                supportingContent = { Text(stringResource(R.string.video_h264_subtitle)) },
                trailingContent = {
                    Switch(
                        checked = state.preferH264,
                        onCheckedChange = onTogglePreferH264,
                        enabled = !state.isRunning,
                    )
                },
                colors = ListItemDefaults.colors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
                ),
            )
            HorizontalDivider(modifier = Modifier.padding(horizontal = 16.dp))
            ListItem(
                leadingContent = {
                    Icon(imageVector = Icons.Rounded.Lock, contentDescription = null)
                },
                headlineContent = { Text(stringResource(R.string.clipboard_privacy_title)) },
                supportingContent = { Text(stringResource(R.string.clipboard_privacy_note)) },
                colors = ListItemDefaults.colors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
                ),
            )
            if (state.showNotificationAccessCard) {
                HorizontalDivider(modifier = Modifier.padding(horizontal = 16.dp))
                ListItem(
                    leadingContent = {
                        Icon(
                            imageVector = if (state.notificationAccessGranted) Icons.Rounded.CheckCircle else Icons.Rounded.Notifications,
                            contentDescription = null,
                            tint = if (state.notificationAccessGranted) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    },
                    headlineContent = {
                        Text(stringResource(if (state.notificationAccessGranted) R.string.notif_access_ready else R.string.notif_access_off))
                    },
                    supportingContent = { Text(stringResource(R.string.notif_access_desc)) },
                    colors = ListItemDefaults.colors(
                        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
                    ),
                )
                OutlinedButton(
                    onClick = onOpenNotificationAccess,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 4.dp)
                        .heightIn(min = 48.dp),
                    shape = MaterialTheme.shapes.medium,
                ) {
                    Text(text = stringResource(R.string.open_notif_access))
                }
            }
        }
    }
}

@Composable
private fun RestrictedSettingsWizardCard(
    requiresRestrictedSettingsGuide: Boolean,
    onOpenAppInfo: () -> Unit,
    onOpenAccessibility: () -> Unit,
) {
    ElevatedCard(
        colors = CardDefaults.elevatedCardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
        ),
        shape = MaterialTheme.shapes.large,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.padding(20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    imageVector = Icons.Rounded.SettingsAccessibility,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.tertiary,
                )
                Text(
                    text = stringResource(
                        if (requiresRestrictedSettingsGuide) R.string.wizard_title else R.string.controls_off_view_only,
                    ),
                    style = MaterialTheme.typography.titleMedium,
                    modifier = Modifier.semantics { heading() },
                )
            }

            if (requiresRestrictedSettingsGuide) {
                WizardStepRow(number = "1", text = stringResource(R.string.wizard_step_1))
                WizardStepRow(number = "2", text = stringResource(R.string.wizard_step_2))
                WizardStepRow(number = "3", text = stringResource(R.string.wizard_step_3))
            } else {
                Text(
                    text = stringResource(R.string.control_support),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }

            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (requiresRestrictedSettingsGuide) {
                    FilledTonalButton(
                        onClick = onOpenAppInfo,
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 48.dp),
                        shape = MaterialTheme.shapes.medium,
                    ) {
                        Text(text = stringResource(R.string.open_app_info))
                    }
                }
                OutlinedButton(
                    onClick = onOpenAccessibility,
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp),
                    shape = MaterialTheme.shapes.medium,
                ) {
                    Text(text = stringResource(R.string.open_accessibility))
                }
            }
        }
    }
}

@Composable
private fun WizardStepRow(number: String, text: String) {
    Row(
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.Top,
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {},
    ) {
        Surface(
            color = MaterialTheme.colorScheme.tertiaryContainer,
            contentColor = MaterialTheme.colorScheme.onTertiaryContainer,
            shape = MaterialTheme.shapes.small,
        ) {
            Text(
                text = number,
                style = MaterialTheme.typography.labelMedium,
                fontWeight = FontWeight.Bold,
                modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp),
            )
        }
        Text(
            text = text,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

@Composable
private fun HonestCapabilityBadge(
    controlsReady: Boolean,
    isConnecting: Boolean,
) {
    val containerColor = when {
        isConnecting -> MaterialTheme.colorScheme.secondaryContainer
        controlsReady -> MaterialTheme.colorScheme.primaryContainer
        else -> MaterialTheme.colorScheme.tertiaryContainer
    }
    val labelColor = when {
        isConnecting -> MaterialTheme.colorScheme.onSecondaryContainer
        controlsReady -> MaterialTheme.colorScheme.onPrimaryContainer
        else -> MaterialTheme.colorScheme.onTertiaryContainer
    }
    val icon = when {
        isConnecting -> Icons.Rounded.Devices
        controlsReady -> Icons.Rounded.TouchApp
        else -> Icons.Rounded.Visibility
    }
    val label = when {
        isConnecting -> stringResource(R.string.mode_connecting)
        controlsReady -> stringResource(R.string.mode_full_control)
        else -> stringResource(R.string.mode_view_only)
    }
    AssistChip(
        onClick = {},
        enabled = false,
        leadingIcon = {
            Icon(
                imageVector = icon,
                contentDescription = null,
                modifier = Modifier.size(18.dp),
            )
        },
        label = { Text(label) },
        colors = AssistChipDefaults.assistChipColors(
            disabledContainerColor = containerColor,
            disabledLabelColor = labelColor,
            disabledLeadingIconContentColor = labelColor,
        ),
        border = null,
    )
}

@Composable
private fun VideoCodecChip(mode: VideoTransportMode) {
    val label = if (mode == VideoTransportMode.H264_HARDWARE) {
        stringResource(R.string.codec_h264_badge)
    } else {
        stringResource(R.string.codec_jpeg_badge)
    }
    AssistChip(
        onClick = {},
        enabled = false,
        leadingIcon = {
            Icon(
                imageVector = Icons.Rounded.Hd,
                contentDescription = null,
                modifier = Modifier.size(18.dp),
            )
        },
        label = { Text(label) },
        colors = AssistChipDefaults.assistChipColors(
            disabledContainerColor = MaterialTheme.colorScheme.surfaceContainerHighest,
            disabledLabelColor = MaterialTheme.colorScheme.onSurfaceVariant,
            disabledLeadingIconContentColor = MaterialTheme.colorScheme.onSurfaceVariant,
        ),
        border = null,
    )
}

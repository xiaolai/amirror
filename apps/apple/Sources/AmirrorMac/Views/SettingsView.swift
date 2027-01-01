import SwiftUI

struct SettingsView: View {
    @Bindable var state: AppState
    @State private var showResetConfirm = false

    var body: some View {
        Form {
            Section {
                HStack(spacing: AppleDesignTokens.space8) {
                    Image(systemName: state.selectedDevice == nil ? "slider.horizontal.3" : "smartphone")
                        .font(.system(size: AppleDesignTokens.profileHeaderIconSize))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(state.selectedDeviceProfileLabel)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if state.selectedDeviceHasProfileOverrides {
                        Button(SpinaStrings.tr("settings_reset_overrides")) {
                            state.resetSelectedDeviceProfile()
                        }
                        .controlSize(.small)
                    }
                }
            }
            Section(SpinaStrings.tr("settings_section_mirroring")) {
                Picker(SpinaStrings.tr("settings_video_quality"), selection: $state.videoQuality) {
                    Text(SpinaStrings.tr("settings_quality_low")).tag("LowLatency")
                    Text(SpinaStrings.tr("settings_quality_balanced")).tag("Balanced")
                    Text(SpinaStrings.tr("settings_quality_high")).tag("HighDetail")
                }
                Picker(SpinaStrings.tr("settings_video_codec"), selection: $state.videoCodec) {
                    Text(SpinaStrings.tr("settings_codec_h264")).tag("h264")
                    Text(SpinaStrings.tr("settings_codec_h265")).tag("h265")
                }
                Picker(SpinaStrings.tr("settings_fps"), selection: $state.targetFps) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                    Text("120 fps").tag(120)
                }
                Toggle(SpinaStrings.tr("settings_stream_audio"), isOn: $state.audioEnabled)
                VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                    Picker(SpinaStrings.tr("settings_audio_source"), selection: $state.audioSourcePreset) {
                        ForEach(AudioSourcePreset.allCases) { preset in
                            Text(preset.title).tag(preset.rawValue)
                        }
                    }
                    .disabled(!state.audioEnabled)
                    Text(SpinaStrings.tr("settings_audio_source_hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle(SpinaStrings.tr("settings_auto_reconnect_short"), isOn: $state.autoReconnect)
                Toggle(SpinaStrings.tr("settings_keep_awake"), isOn: $state.keepScreenAwake)
                Toggle(SpinaStrings.tr("settings_screen_off_mirror"), isOn: $state.autoTurnScreenOff)
                Toggle(SpinaStrings.tr("settings_screen_off_disconnect"), isOn: $state.powerOffOnClose)
                VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                    Picker(SpinaStrings.tr("settings_keyboard_input"), selection: $state.directHidKeyMode) {
                        Text(SpinaStrings.tr("settings_keyboard_direct")).tag(true)
                        Text(SpinaStrings.tr("settings_keyboard_ime")).tag(false)
                    }
                    Text(SpinaStrings.tr("settings_keyboard_hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $state.trackpadGesturesEnabled) {
                    Text(SpinaStrings.tr("settings_trackpad_gestures"))
                    Text(SpinaStrings.tr("settings_trackpad_hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section(SpinaStrings.tr("settings_section_clipboard")) {
                Picker(SpinaStrings.tr("settings_clipboard_sync_mode"), selection: $state.clipboardSyncMode) {
                    Text(SpinaStrings.tr("settings_clipboard_off")).tag("off")
                    Text(SpinaStrings.tr("settings_clipboard_text_only")).tag("textOnly")
                    Text(SpinaStrings.tr("settings_clipboard_text_images")).tag("textAndImages")
                }
                if state.selectedDevice != nil {
                    Toggle(SpinaStrings.tr("settings_clipboard_auto_receive"), isOn: $state.deviceClipboardAutoSyncEnabled)
                        .disabled(state.clipboardSyncMode == "off")
                }
                switch state.clipboardAgentStatus {
                case .active:
                    Label(
                        SpinaStrings.tr("settings_clipboard_privacy_active"),
                        systemImage: "checkmark.circle"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                case .starting:
                    Text(SpinaStrings.tr("settings_clipboard_privacy_starting"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case .bundledIdle:
                    Text(SpinaStrings.tr("settings_clipboard_privacy_idle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                case let .unavailable(reason):
                    Label(
                        "\(SpinaStrings.tr("settings_clipboard_privacy_unavail")) — \(reason)",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }
                HStack {
                    if !state.clipboardStatusMessage.isEmpty {
                        Text(state.clipboardStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(SpinaStrings.tr("settings_clipboard_image_hint"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(SpinaStrings.tr("mirror_send_image")) {
                        state.pushClipboardImageToSelectedDevice()
                    }
                    .disabled(state.clipboardSyncMode != "textAndImages" || state.selectedDevice?.online != true)
                }
            }
            Section(SpinaStrings.tr("settings_section_notifications")) {
                Toggle(SpinaStrings.tr("settings_notif_alerts"), isOn: $state.notificationsEnabled)
                Toggle(SpinaStrings.tr("settings_notif_replies"), isOn: $state.notificationRepliesEnabled)
                    .disabled(!state.notificationsEnabled)
                VStack(alignment: .leading, spacing: AppleDesignTokens.space4) {
                    Text(SpinaStrings.tr("settings_notif_allowed_pkgs"))
                        .foregroundStyle(
                            (!state.notificationsEnabled || state.selectedDevice == nil)
                                ? .secondary
                                : .primary
                        )
                    TextField(
                        SpinaStrings.tr("settings_notif_allowed_pkgs"),
                        text: $state.notificationAllowedAppsText,
                        prompt: Text(SpinaStrings.tr("settings_notif_pkg_placeholder"))
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: .infinity)
                    .disabled(!state.notificationsEnabled || state.selectedDevice == nil)
                    .onSubmit { state.saveNotificationAllowedAppsFromText(normalizeField: true) }
                    .onChange(of: state.notificationAllowedAppsText) { _, _ in
                        state.saveNotificationAllowedAppsFromText(normalizeField: false)
                    }
                }
                Text(state.notificationStatusSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section(SpinaStrings.tr("settings_section_updates_general")) {
                Toggle(isOn: $state.automaticUpdateChecks) {
                    Text(SpinaStrings.tr("settings_check_updates_daily"))
                    if !state.updateManager.supportsAutomaticChecks {
                        Text(SpinaStrings.tr("settings_sparkle_required"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!state.updateManager.supportsAutomaticChecks)
                HStack(spacing: AppleDesignTokens.space8) {
                    Text(state.updateStatusSummary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button(SpinaStrings.tr("menu_check_now")) {
                        state.checkForUpdates()
                    }
                }
                Toggle(SpinaStrings.tr("settings_keep_in_menubar"), isOn: $state.keepRunningInTray)
                Toggle(isOn: $state.dynamicDockIconEnabled) {
                    Text(SpinaStrings.tr("settings_dynamic_dock_icon"))
                    Text(SpinaStrings.tr("settings_dynamic_dock_hint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent(SpinaStrings.tr("settings_engine"), value: state.coreStatus)
                HStack {
                    Spacer()
                    Button(SpinaStrings.tr("menu_reset_all_settings"), role: .destructive) {
                        showResetConfirm = true
                    }
                }
            }
        }
        .alert(SpinaStrings.tr("settings_reset_title"), isPresented: $showResetConfirm) {
            Button(SpinaStrings.tr("common_cancel"), role: .cancel) {}
            Button(SpinaStrings.tr("settings_reset_confirm_btn"), role: .destructive) {
                state.resetAllSettings()
            }
        } message: {
            Text(SpinaStrings.tr("settings_reset_body"))
        }
        .formStyle(.grouped)
        .frame(
            minWidth: AppleDesignTokens.settingsWidth,
            idealWidth: AppleDesignTokens.settingsWidth,
            maxWidth: AppleDesignTokens.settingsWidth,
            minHeight: AppleDesignTokens.settingsMinHeight,
            idealHeight: AppleDesignTokens.settingsHeight,
            maxHeight: AppleDesignTokens.settingsMaxHeight
        )
    }
}

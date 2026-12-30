//! Unit tests for `amirror-gtk` covering device parsing, launcher rules,
//! preferences/Spina defaults, Wayland clipboard fail-closed policy, and live `libamirror_core.so`.

use crate::core_ffi::{parse_adb_exec_response, pipewire_audio_available, CoreKernel};
use crate::model::{
    demo_devices, parse_adb_devices, select_launcher_backend, spina_defaults, AppPreferences,
    LaunchOptions, LauncherBackend,
};
use crate::portal::{evaluate_clipboard_policy, ClipboardAccessDecision, DisplayServer};

#[test]
fn parses_adb_devices_output() {
    let sample = "\
List of devices attached
4B190DLHN00214\tdevice usb:1-1 product:stallion model:Pixel_10a device:stallion transport_id:4
203.0.113.10:5555\tdevice model:Galaxy_S25_Ultra transport_id:7
emulator-5554\tdevice model:sdk_gphone64 transport_id:8
NOPE12345\tno permissions (missing udev rules?) usb:1-2 transport_id:10
ZY22K98MNP\toffline transport_id:9
";
    let rows = parse_adb_devices(sample);
    assert_eq!(rows.len(), 5);
    assert_eq!(rows[0].display_name, "Pixel 10a");
    assert_eq!(rows[0].transport_label, "USB");
    assert_eq!(rows[0].resolution, "Unknown");
    assert!(rows[0].online);
    assert_eq!(rows[1].transport_label, "Wi-Fi");
    assert!(rows[1].online);
    assert_eq!(rows[2].transport_label, "Emulator");
    assert!(rows[2].online);
    assert!(!rows[3].online);
    assert_eq!(rows[3].transport_label, "No Permissions");
    assert_eq!(rows[3].resolution, "no permissions");
    assert!(!rows[4].online);
    assert_eq!(rows[4].transport_label, "Offline");

    assert!(parse_adb_exec_response(&serde_json::json!({
        "ok": true,
        "status": 1,
        "stdout_b64": "",
        "stderr_b64": "YWRiIGZhaWxlZA=="
    }))
    .is_err());
    assert!(parse_adb_exec_response(&serde_json::json!({
        "ok": true,
        "status": null,
        "stdout_b64": ""
    }))
    .is_err());
    assert_eq!(
        parse_adb_exec_response(&serde_json::json!({
            "ok": true,
            "status": 0,
            "stdout_b64": "T0s="
        }))
        .unwrap(),
        "OK"
    );
}

#[test]
fn launcher_selection_rules_match_contract() {
    assert_eq!(select_launcher_backend(Some("KDE")), LauncherBackend::Qt);
    assert_eq!(select_launcher_backend(Some("plasmawayland")), LauncherBackend::Qt);
    assert_eq!(select_launcher_backend(Some("GNOME")), LauncherBackend::Gtk);
    assert_eq!(select_launcher_backend(Some("COSMIC")), LauncherBackend::Gtk);
    assert_eq!(select_launcher_backend(None), LauncherBackend::Gtk);
}

#[test]
fn preferences_consume_spina_defaults() {
    let prefs = AppPreferences::default();
    assert_eq!(prefs.video_quality, spina_defaults::DEFAULT_MIRROR_VIDEO_QUALITY);
    assert_eq!(prefs.target_fps, spina_defaults::DEFAULT_MIRROR_FPS);
    assert_eq!(prefs.audio_enabled, spina_defaults::DEFAULT_MIRROR_AUDIO_ENABLED);
    assert_eq!(prefs.auto_reconnect, spina_defaults::DEFAULT_MIRROR_AUTO_RECONNECT);
    assert_eq!(
        prefs.keep_phone_screen_awake,
        spina_defaults::DEFAULT_MIRROR_KEEP_PHONE_SCREEN_AWAKE
    );
    assert_eq!(
        prefs.clipboard_sync_mode,
        spina_defaults::DEFAULT_MIRROR_CLIPBOARD_SYNC_MODE
    );

    let mut toggled = prefs.with_all_toggles_on();
    assert!(toggled.audio_enabled);
    assert!(toggled.auto_reconnect);
    assert!(toggled.keep_phone_screen_awake);
    assert!(toggled.direct_hid_mode);
    assert!(!toggled.notifications_enabled);
    assert!(!toggled.notification_replies_enabled);
    assert!(!toggled.keep_running_in_tray);

    toggled.set_video_quality_index(0);
    assert_eq!(toggled.video_quality, "Low bandwidth");
    toggled.set_video_quality_index(2);
    assert_eq!(toggled.video_quality, "High quality");
    toggled.set_video_quality_index(3);
    assert_eq!(toggled.video_quality, "Native resolution");
}

#[test]
fn wayland_clipboard_policy_fails_closed() {
    assert_eq!(
        evaluate_clipboard_policy(DisplayServer::Wayland, "textAndImages", false, false, false, false),
        ClipboardAccessDecision::BlockUnfocusedWayland
    );
    assert_eq!(
        evaluate_clipboard_policy(DisplayServer::Wayland, "textAndImages", true, false, false, false),
        ClipboardAccessDecision::AllowFocused
    );
    assert_eq!(
        evaluate_clipboard_policy(DisplayServer::Wayland, "textAndImages", false, true, false, false),
        ClipboardAccessDecision::AllowManualSend
    );
    assert_eq!(
        evaluate_clipboard_policy(DisplayServer::Wayland, "off", true, true, false, false),
        ClipboardAccessDecision::BlockDisabled
    );
    assert_eq!(
        evaluate_clipboard_policy(DisplayServer::X11, "textAndImages", true, false, true, false),
        ClipboardAccessDecision::BlockSensitiveOrLocked
    );
    assert_eq!(
        evaluate_clipboard_policy(DisplayServer::X11, "textAndImages", true, false, false, true),
        ClipboardAccessDecision::BlockSensitiveOrLocked
    );
}

#[test]
fn live_libamirror_core_ffi_roundtrip() {
    let kernel = CoreKernel::open().expect("open live libamirror_core.so");
    assert_eq!(kernel.abi_version, 1);
    assert_eq!(kernel.media_abi_version, 1);
    assert!(kernel.session_id > 0);

    let snap = kernel.snapshot().expect("snapshot");
    assert_eq!(snap["defaults"]["mirror_fps"], 60);
    assert_eq!(snap["defaults"]["mirror_video_quality"], "Balanced");

    let live_frames = kernel.read_audio_silence_check(16);
    assert_eq!(live_frames, 0);

    let blocked = kernel
        .check_clipboard_privacy("textAndImages", &["text/plain"], true, false)
        .expect("privacy check");
    assert!(!blocked);

    let allowed = kernel
        .check_clipboard_privacy("textAndImages", &["text/plain"], false, false)
        .expect("privacy check");
    assert!(allowed);

    assert!(pipewire_audio_available(), "expected libpipewire-0.3 compiled on linux_avx2");
    assert_eq!(demo_devices().len(), 3);

    let opts = LaunchOptions::parse([
        "--demo".into(),
        "--settings".into(),
        "--all-toggles-on".into(),
        "--color-scheme=dark".into(),
        "--width=560".into(),
    ]);
    assert!(opts.demo && opts.open_settings && opts.all_toggles_on);
    assert_eq!(opts.color_scheme.as_deref(), Some("dark"));
    assert_eq!(opts.width, 560);
}

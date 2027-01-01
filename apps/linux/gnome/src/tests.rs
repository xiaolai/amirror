//! Integration & unit tests for `amirror-gtk` covering:
//! - Real FFmpeg 9 H.264 Annex-B decode (asserting non-zero width, height, and BGRA pixels)
//! - H.264 <-> HEVC codec reset & empty-packet safety
//! - Input pointer coordinate clamping, aspect-fit letterboxing, right/middle click & keymap
//! - `AmirrorInputEvent` C-ABI layout matching `core/amirror-ffi/include/amirror_media.h`
//! - Per-device `ro.serialno` persistence round-trip & transient `ip:port` rejection
//! - PipeWire start/stop lifecycle safety
//! - ADB device/battery parsing, launcher rules, Spina defaults, and Wayland clipboard policy

use crate::core_ffi::{
    parse_adb_exec_response, pipewire_audio_available, pipewire_audio_running,
    pipewire_audio_start, pipewire_audio_stop, AmirrorInputEvent, CoreKernel,
};
use crate::ffmpeg::{
    ffmpeg_available, DmabufFdGuard, DmabufPlane, DmabufPlanes, FfmpegDecoder, VideoCodecKind,
};
use crate::input::{
    aspect_fit_rect, map_gdk_keyval_to_android_keycode, map_mouse_button_action,
    map_pointer_to_normalized, map_scroll_delta, MouseButtonAction,
};
use crate::model::{
    demo_devices, select_launcher_backend, spina_defaults,
    AppPreferences, BatteryInfo, LaunchOptions, LauncherBackend, WifiAdbConnectStatus,
    DEFAULT_WIFI_ADB_PORT,
};
use crate::portal::{evaluate_clipboard_policy, ClipboardAccessDecision, DisplayServer};
use gtk4::glib::translate::IntoGlib;
use std::path::PathBuf;

fn fixture_path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../shared/testdata")
        .join(name)
}

#[cfg(unix)]
fn write_fake_adb(dir: &std::path::Path, name: &str, body: &str) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join(name);
    let script = format!("#!/bin/sh\n{body}\n");
    std::fs::write(&path, script).expect("write fake adb");
    let mut perms = std::fs::metadata(&path).expect("stat").permissions();
    perms.set_mode(0o755);
    std::fs::set_permissions(&path, perms).expect("chmod");
    path
}

#[test]
fn parses_adb_devices_and_battery_output() {
    let kernel = CoreKernel::open_with_profile_path(None).expect("open live libamirror_core.so");
    let sample = "\
List of devices attached
4B190DLHN00214\tdevice usb:1-1 product:stallion model:Pixel_10a device:stallion transport_id:4
203.0.113.10:5555\tdevice model:Galaxy_S25_Ultra transport_id:7
emulator-5554\tdevice model:sdk_gphone64 transport_id:8
NOPE12345\tno permissions (missing udev rules?) usb:1-2 transport_id:10
ZY22K98MNP\toffline transport_id:9
";
    let rows = kernel
        .adb_parse_devices(sample)
        .expect("adb_parse_devices via core");
    assert_eq!(rows.len(), 5);
    assert_eq!(rows[0].display_name, "Pixel 10a");
    assert_eq!(rows[0].transport_label, "USB");
    assert_eq!(rows[0].resolution, "Auto");
    assert_eq!(rows[0].profile_key(), Some("4B190DLHN00214"));
    assert!(rows[0].online);
    assert_eq!(rows[1].transport_label, "Wi-Fi");
    assert_eq!(rows[1].profile_key(), None); // transient ip:port rejected
    assert!(rows[1].online);
    assert_eq!(rows[2].transport_label, "Emulator");
    assert!(rows[2].online);
    assert!(!rows[3].online);
    assert_eq!(rows[3].transport_label, "No Permissions");
    assert_eq!(rows[3].resolution, "no permissions");
    assert!(!rows[4].online);
    assert_eq!(rows[4].transport_label, "Offline");

    let bat_charging = kernel
        .adb_parse_battery(
            "Current Battery Service state:\n  AC powered: false\n  USB powered: true\n  status: 2\n  level: 84\n",
        )
        .expect("adb_parse_battery charging");
    assert_eq!(
        bat_charging,
        Some(BatteryInfo {
            level: 84,
            charging: true
        })
    );
    assert_eq!(bat_charging.unwrap().label(), "84% • Charging");

    let bat_discharging = kernel
        .adb_parse_battery("  status: 3\n  level: 51\n")
        .expect("adb_parse_battery discharging");
    assert_eq!(
        bat_discharging,
        Some(BatteryInfo {
            level: 51,
            charging: false
        })
    );
    // Charge-limited plugged-in phone (status=4 NOT_CHARGING, USB powered=true) must NOT report Charging.
    let bat_not_charging = kernel
        .adb_parse_battery("  USB powered: true\n  status: 4\n  level: 80\n")
        .expect("adb_parse_battery not charging");
    assert_eq!(
        bat_not_charging,
        Some(BatteryInfo {
            level: 80,
            charging: false
        })
    );
    assert_eq!(kernel.adb_parse_battery("level: 140\n").unwrap(), None);

    // Real adb_devices_list through libamirror_core.so with a temporary fake adb script
    #[cfg(unix)]
    {
        let tmp_dir =
            std::env::temp_dir().join(format!("amirror_gtk_list_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp_dir);
        std::fs::create_dir_all(&tmp_dir).expect("mkdir");
        let fake_adb = write_fake_adb(
            &tmp_dir,
            "fake_adb",
            "printf 'List of devices attached\\n4B190DLHN00214\\tdevice model:Pixel_10a transport_id:1\\n'",
        );
        let listed = kernel
            .adb_devices_list_with_path(&fake_adb, 5000, false, false)
            .expect("adb_devices_list via core");
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].serial, "4B190DLHN00214");
        assert_eq!(listed[0].display_name, "Pixel 10a");
        let _ = std::fs::remove_dir_all(&tmp_dir);
    }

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
fn real_ffmpeg_h264_annexb_decode_and_codec_reset() {
    assert!(ffmpeg_available(), "FFmpeg 9 decode shim must be compiled on linux_avx2");

    let h264_bytes = std::fs::read(fixture_path("test_frame_64x64.h264"))
        .expect("read H.264 Annex-B fixture");
    let hevc_bytes = std::fs::read(fixture_path("test_frame_64x64.hevc"))
        .expect("read HEVC Annex-B fixture");

    let mut dec = FfmpegDecoder::new(VideoCodecKind::H264, true).expect("create FFmpeg decoder");
    // Empty packet must safely return Ok(None) without error.
    assert!(dec.decode(VideoCodecKind::H264, &[], 0, false, true).unwrap().is_none());

    let frame = dec
        .decode(VideoCodecKind::H264, &h264_bytes, 0, false, true)
        .expect("decode H.264")
        .or_else(|| dec.flush(true).expect("flush H.264"))
        .expect("expected decoded H.264 frame");

    assert_eq!(frame.width, 64);
    assert_eq!(frame.height, 64);
    assert_eq!(frame.hw_accel_active, dec.hw_accel_active());
    assert_eq!(
        frame.backend_name.starts_with("vaapi:"),
        frame.hw_accel_active,
        "backend_name ({}) must match actual hw_accel_active ({})",
        frame.backend_name,
        frame.hw_accel_active
    );
    assert!(frame.dmabuf.is_none(), "unretained raw DMABuf export must remain disabled");
    assert!(frame.bgra_stride >= 64 * 4);
    assert!(frame.bgra.len() >= (frame.bgra_stride as usize) * (frame.height as usize));
    let nonzero_bytes = frame.bgra.iter().filter(|&&b| b != 0).count();
    assert!(nonzero_bytes > 1000, "expected real non-zero BGRA pixels, got {nonzero_bytes}");
    // Verify alpha channel is opaque/populated and RGB vary across testsrc2 frame.
    let distinct_b: std::collections::HashSet<u8> = frame.bgra.iter().step_by(4).copied().collect();
    assert!(distinct_b.len() > 8, "expected varied color content in decoded frame");

    // Codec switch H.264 -> HEVC must cleanly reset and decode HEVC Annex-B.
    let hevc_frame = dec
        .decode(VideoCodecKind::Hevc, &hevc_bytes, 33_000, false, true)
        .expect("decode HEVC after switch")
        .or_else(|| dec.flush(true).expect("flush HEVC"))
        .expect("expected decoded HEVC frame");
    assert_eq!(hevc_frame.width, 64);
    assert_eq!(hevc_frame.height, 64);
    assert_eq!(hevc_frame.hw_accel_active, dec.hw_accel_active());
    assert_eq!(hevc_frame.backend_name.starts_with("vaapi:"), hevc_frame.hw_accel_active);
    assert!(hevc_frame.bgra.iter().filter(|&&b| b != 0).count() > 1000);

    // Switch back HEVC -> H.264 via explicit reset().
    dec.reset(VideoCodecKind::H264).expect("reset to H.264");
    let frame2 = dec
        .decode(VideoCodecKind::H264, &h264_bytes, 66_000, false, true)
        .expect("re-decode H.264")
        .or_else(|| dec.flush(true).expect("flush H.264"))
        .expect("expected second H.264 frame");
    assert_eq!(frame2.width, 64);
    assert_eq!(frame2.height, 64);
}

#[test]
fn pointer_clamping_buttons_scroll_and_keymap() {
    assert_eq!(map_mouse_button_action(1), MouseButtonAction::Touch);
    assert_eq!(map_mouse_button_action(2), MouseButtonAction::Home);
    assert_eq!(map_mouse_button_action(3), MouseButtonAction::Back);
    assert_eq!(map_mouse_button_action(9), MouseButtonAction::Ignore);

    // Frame 100x200 fitted inside 300x200 -> letterboxed horizontally at x=100..200, y=0..200.
    let (rx, ry, rw, rh) = aspect_fit_rect(300.0, 200.0, 100, 200);
    assert!((rx - 100.0).abs() < 0.01);
    assert!((ry - 0.0).abs() < 0.01);
    assert!((rw - 100.0).abs() < 0.01);
    assert!((rh - 200.0).abs() < 0.01);

    assert_eq!(map_pointer_to_normalized(150.0, 100.0, 300.0, 200.0, 100, 200), Some((0.5, 0.5)));
    assert_eq!(map_pointer_to_normalized(-20.0, 500.0, 300.0, 200.0, 100, 200), Some((0.0, 1.0)));
    assert_eq!(map_pointer_to_normalized(999.0, -5.0, 300.0, 200.0, 100, 200), Some((1.0, 0.0)));
    assert_eq!(map_pointer_to_normalized(10.0, 10.0, 0.0, 200.0, 100, 200), None);

    assert_eq!(map_scroll_delta(2.0, -40.0), (-2.0, 16.0));
    assert_eq!(map_gdk_keyval_to_android_keycode(gtk4::gdk::Key::Return.into_glib()), Some(66));
    assert_eq!(map_gdk_keyval_to_android_keycode(gtk4::gdk::Key::BackSpace.into_glib()), Some(67));
    assert_eq!(map_gdk_keyval_to_android_keycode(gtk4::gdk::Key::Escape.into_glib()), Some(111));
    assert_eq!(map_gdk_keyval_to_android_keycode(gtk4::gdk::Key::a.into_glib()), Some(29));
    assert_eq!(map_gdk_keyval_to_android_keycode(gtk4::gdk::Key::_5.into_glib()), Some(12));
}

#[test]
fn input_event_c_abi_layout_matches_header() {
    assert_eq!(std::mem::size_of::<AmirrorInputEvent>(), 56);
    assert_eq!(std::mem::align_of::<AmirrorInputEvent>(), 8);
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
    toggled.set_clipboard_mode_index(1);
    assert_eq!(toggled.clipboard_sync_mode, "textOnly");
    assert_eq!(toggled.clipboard_mode_label(), "Focused (Text)");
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
fn per_device_profile_persistence_and_pipewire_lifecycle() {
    // Hardware serial validation is enforced in Rust core (amirror_core::is_valid_hardware_serial).

    let tmp_dir = std::env::temp_dir().join(format!("amirror_gtk_c1_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp_dir);
    let profile_path = tmp_dir.join("profiles.json");

    {
        let kernel = CoreKernel::open_with_profile_path(Some(&profile_path))
            .expect("open live libamirror_core.so with profile path");
        assert_eq!(kernel.abi_version, 1);
        assert_eq!(kernel.media_abi_version, 1);
        assert!(kernel.session_id > 0);

        let snap = kernel.snapshot().expect("snapshot");
        assert_eq!(snap["defaults"]["mirror_fps"], 60);
        assert_eq!(snap["defaults"]["mirror_video_quality"], "Balanced");

        assert_eq!(kernel.read_audio_silence_check(16), 0);
        assert!(!kernel
            .check_clipboard_privacy("textAndImages", &["text/plain"], true, false)
            .expect("privacy check"));
        assert!(kernel
            .check_clipboard_privacy("textAndImages", &["text/plain"], false, false)
            .expect("privacy check"));

        let mut prefs = AppPreferences::default();
        prefs.target_fps = 120;
        prefs.video_quality = "High quality".to_string();
        prefs.audio_enabled = false;
        prefs.direct_hid_mode = true;
        prefs.clipboard_sync_mode = "textOnly".to_string();
        let existing_extended = serde_json::json!({
            "mirror_video_codec": "h265"
        });
        let merged = prefs.merge_into_profile_json(Some(&existing_extended));
        kernel
            .prefs_set(None, Some(("4B190DLHN00214", &merged)))
            .expect("persist profile via prefs_set");
        // Simulate KDE migrating linux-prefs.json into profiles.json while GTK holds an open handle.
        let mut external_state: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&profile_path).expect("read profiles.json"))
                .expect("parse profiles.json");
        external_state["global"]["keep_running_in_tray"] = serde_json::json!(true);
        external_state["global"]["saved_wifi_endpoints"] = serde_json::json!([
            { "alias": "Desk", "endpoint": "192.0.2.99:5555" }
        ]);
        external_state["profiles"]["MIGRATED001"] = serde_json::json!({
            "mirror_video_quality": "Balanced",
            "mirror_fps": 60,
            "mirror_audio_enabled": true,
            "mirror_display_id": -1,
            "mirror_auto_reconnect": true,
            "mirror_clipboard_sync_mode": "textAndImages",
            "mirror_keep_phone_screen_awake": false,
            "mirror_direct_hid_mode": true
        });
        std::fs::write(
            &profile_path,
            serde_json::to_vec_pretty(&external_state).expect("serialize external state"),
        )
        .expect("write external state");

        kernel
            .prefs_update_last_wifi_endpoint("192.0.2.50:5555")
            .expect("persist last_wifi_adb_endpoint without clobbering external writes");
        kernel
            .prefs_upsert_device_profile("4B190DLHN00214", |existing| {
                prefs.merge_into_profile_json(existing)
            })
            .expect("upsert profile without clobbering external writes");
        assert!(kernel
            .prefs_set(None, Some(("203.0.113.10:5555", &merged)))
            .is_err());

        // PipeWire start/stop lifecycle must be safe whether daemon is active or absent.
        assert!(pipewire_audio_available(), "expected libpipewire-0.3 compiled on linux_avx2");
        let _ = pipewire_audio_start(kernel.session_id);
        pipewire_audio_stop();
        assert!(!pipewire_audio_running());
    }

    // Reopen fresh kernel handle against the same JSON file and confirm persistence round-trip.
    {
        let reopened = CoreKernel::open_with_profile_path(Some(&profile_path))
            .expect("reopen profile store");
        let all = reopened.prefs_get().expect("prefs_get");
        assert_eq!(
            all["global"]["last_wifi_adb_endpoint"].as_str(),
            Some("192.0.2.50:5555")
        );
        assert_eq!(
            all["global"]["keep_running_in_tray"].as_bool(),
            Some(true),
            "stale GTK handle must not clobber externally written keep_running_in_tray"
        );
        assert_eq!(
            all["global"]["saved_wifi_endpoints"][0]["endpoint"].as_str(),
            Some("192.0.2.99:5555")
        );
        assert_eq!(
            all["profiles"]["MIGRATED001"]["mirror_direct_hid_mode"].as_bool(),
            Some(true),
            "stale GTK handle must not clobber externally migrated device profiles"
        );
        let loaded = all["profiles"]["4B190DLHN00214"].clone();
        assert_eq!(loaded["mirror_video_codec"].as_str(), Some("h265"));
        let mut restored = AppPreferences::default();
        restored.apply_profile_json(&loaded);
        assert_eq!(restored.target_fps, 120);
        assert_eq!(restored.video_quality, "High quality");
        assert!(!restored.audio_enabled);
        assert!(restored.direct_hid_mode);
        assert_eq!(restored.clipboard_sync_mode, "textOnly");

        // Applying another profile without mirror_direct_hid_mode resets direct_hid_mode.
        restored.apply_profile_json(&serde_json::json!({}));
        assert!(!restored.direct_hid_mode);
    }

    let _ = std::fs::remove_dir_all(&tmp_dir);

    assert_eq!(demo_devices().len(), 3);
    let opts = LaunchOptions::parse([
        "--demo".into(),
        "--demo-h264=/tmp/foo.h264".into(),
        "--settings".into(),
        "--all-toggles-on".into(),
        "--color-scheme=dark".into(),
        "--width=560".into(),
    ]);
    assert!(opts.demo && opts.open_settings && opts.all_toggles_on);
    assert_eq!(opts.demo_h264.as_deref(), Some("/tmp/foo.h264"));
    assert_eq!(opts.color_scheme.as_deref(), Some("dark"));
    assert_eq!(opts.width, 560);
}

#[test]
fn dmabuf_fd_guard_closes_once_without_leak_or_double_close() {
    extern "C" {
        fn pipe(fds: *mut i32) -> i32;
        fn fcntl(fd: i32, cmd: i32, ...) -> i32;
    }
    const F_GETFD: i32 = 1;

    let mut fds = [-1i32; 2];
    assert_eq!(unsafe { pipe(fds.as_mut_ptr()) }, 0);
    assert!(unsafe { fcntl(fds[0], F_GETFD) } >= 0);
    assert!(unsafe { fcntl(fds[1], F_GETFD) } >= 0);

    let guard = std::sync::Arc::new(DmabufFdGuard::new(DmabufPlanes {
        fourcc: 0,
        modifier: 0,
        planes: vec![
            DmabufPlane { fd: fds[0], offset: 0, stride: 64 },
            DmabufPlane { fd: fds[1], offset: 0, stride: 64 },
        ],
    }));

    // FDs stay open while texture/guard holds ownership.
    assert!(unsafe { fcntl(fds[0], F_GETFD) } >= 0);
    assert!(unsafe { fcntl(fds[1], F_GETFD) } >= 0);

    // First release closes both FDs immediately.
    assert!(guard.release_now());
    assert_eq!(unsafe { fcntl(fds[0], F_GETFD) }, -1);
    assert_eq!(unsafe { fcntl(fds[1], F_GETFD) }, -1);

    // Second release & drop are strict no-ops (no double-close).
    let alias = std::sync::Arc::clone(&guard);
    assert!(!alias.release_now());
    drop(alias);
    drop(guard);

    // Verify direct DmabufPlanes drop also closes owned FDs cleanly.
    let mut fds2 = [-1i32; 2];
    assert_eq!(unsafe { pipe(fds2.as_mut_ptr()) }, 0);
    {
        let _planes = DmabufPlanes {
            fourcc: 0,
            modifier: 0,
            planes: vec![
                DmabufPlane { fd: fds2[0], offset: 0, stride: 64 },
                DmabufPlane { fd: fds2[1], offset: 0, stride: 64 },
            ],
        };
    }
    assert_eq!(unsafe { fcntl(fds2[0], F_GETFD) }, -1);
    assert_eq!(unsafe { fcntl(fds2[1], F_GETFD) }, -1);
}

#[test]
fn clipboard_image_validation_delegates_to_core_kernel() {
    let valid_1x1_png: &[u8] = &[
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89,
        0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54,
        0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0xf0, 0x1f,
        0x00, 0x05, 0x00, 0x01, 0xff, 0x89, 0x99, 0x3d, 0x1d,
        0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44,
        0xae, 0x42, 0x60, 0x82,
    ];
    let png_b64 = gtk4::glib::base64_encode(valid_1x1_png).to_string();
    let kernel = CoreKernel::open_with_profile_path(None).expect("open core kernel");
    assert!(kernel.validate_clipboard_image(&png_b64).is_ok());
    assert!(kernel.validate_clipboard_image("AAAA").is_err());
    assert!(kernel
        .validate_clipboard_image(&gtk4::glib::base64_encode(&valid_1x1_png[..20]))
        .is_err());
    assert!(!kernel
        .check_clipboard_privacy_with_kind("textAndImages", &["x-kde-passwordManagerHint"], false, false, true)
        .unwrap());
    assert!(!kernel
        .check_clipboard_privacy_with_kind("textAndImages", &["application/x-nspasteboard-concealed"], false, false, true)
        .unwrap());
    assert!(kernel
        .clipboard_set_capability("read_focused_only", "textOnly", false, false)
        .is_ok());
    assert!(kernel
        .clipboard_host_changed_image(
            std::path::Path::new("/usr/bin/adb"),
            "SER1",
            None,
            std::path::Path::new("/nonexistent.apk"),
            &png_b64,
            &["image/png"],
            false,
            false,
            false,
            false,
        )
        .is_err());
}

#[test]
fn wifi_adb_validation_and_output_classification() {
    let kernel = CoreKernel::open_with_profile_path(None).expect("open live libamirror_core.so");

    assert_eq!(
        kernel
            .adb_validate_wifi_endpoint("192.0.2.50", Some(DEFAULT_WIFI_ADB_PORT))
            .unwrap(),
        "192.0.2.50:5555"
    );
    assert_eq!(
        kernel
            .adb_validate_wifi_endpoint("  192.0.2.50:5556  ", Some(DEFAULT_WIFI_ADB_PORT))
            .unwrap(),
        "192.0.2.50:5556"
    );
    assert_eq!(
        kernel
            .adb_validate_wifi_endpoint("pixel-10a.local", Some(DEFAULT_WIFI_ADB_PORT))
            .unwrap(),
        "pixel-10a.local:5555"
    );
    assert_eq!(
        kernel
            .adb_validate_wifi_endpoint("[fe80::1]:37099", None)
            .unwrap(),
        "[fe80::1]:37099"
    );
    assert_eq!(
        kernel
            .adb_validate_wifi_endpoint("[::1]", Some(DEFAULT_WIFI_ADB_PORT))
            .unwrap(),
        "[::1]:5555"
    );

    for bad in [
        "",
        "   ",
        "-s",
        "--help",
        "192.0.2.50 5555",
        "192.0.2.50\n:5555",
        "192.0.2.50;id",
        "$(id)",
        "`id`",
        "192.0.2.50:0",
        "192.0.2.50:65536",
        "192.0.2.50:abc",
        "::1",
        "[]:5555",
        "[fe80::1]:0",
        "[fe80::1]junk",
        "..evil",
    ] {
        assert!(
            kernel
                .adb_validate_wifi_endpoint(bad, Some(DEFAULT_WIFI_ADB_PORT))
                .is_err(),
            "expected rejection for {bad:?}"
        );
    }
    assert!(kernel.adb_validate_wifi_endpoint("192.0.2.50", None).is_err());
    assert!(kernel.adb_validate_wifi_endpoint("[::1]", None).is_err());

    assert_eq!(kernel.adb_validate_pairing_code("123456").unwrap(), "123456");
    assert_eq!(kernel.adb_validate_pairing_code("123 456").unwrap(), "123456");
    assert_eq!(
        kernel.adb_validate_pairing_code(" 12-34 56 ").unwrap(),
        "123456"
    );
    for bad in ["", "12345", "1234567", "12a456", "123;56", "123_456"] {
        assert!(
            kernel.adb_validate_pairing_code(bad).is_err(),
            "expected rejection for {bad:?}"
        );
    }

    #[cfg(unix)]
    {
        let tmp_dir =
            std::env::temp_dir().join(format!("amirror_gtk_wifi_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp_dir);
        std::fs::create_dir_all(&tmp_dir).expect("mkdir");

        let ok_adb = write_fake_adb(
            &tmp_dir,
            "adb_ok",
            "printf 'connected to 192.0.2.50:5555\\n'",
        );
        let (st, ep, _) = kernel
            .adb_wifi_connect_with_path(&ok_adb, "192.0.2.50", Some(DEFAULT_WIFI_ADB_PORT))
            .expect("connect ok");
        assert_eq!(st, WifiAdbConnectStatus::Connected);
        assert_eq!(ep, "192.0.2.50:5555");

        let already_adb = write_fake_adb(
            &tmp_dir,
            "adb_already",
            "printf 'already connected to 192.0.2.50:5555\\n'",
        );
        let (st, _, _) = kernel
            .adb_wifi_connect_with_path(&already_adb, "192.0.2.50", Some(DEFAULT_WIFI_ADB_PORT))
            .expect("already connected");
        assert_eq!(st, WifiAdbConnectStatus::Connected);

        let auth_adb = write_fake_adb(
            &tmp_dir,
            "adb_auth",
            "printf 'failed to authenticate to 192.0.2.50:5555\\n'",
        );
        let (st, _, _) = kernel
            .adb_wifi_connect_with_path(&auth_adb, "192.0.2.50", Some(DEFAULT_WIFI_ADB_PORT))
            .expect("auth required");
        assert_eq!(st, WifiAdbConnectStatus::Unauthorized);

        let auth_stderr_adb = write_fake_adb(
            &tmp_dir,
            "adb_auth_stderr",
            "printf 'device unauthorized.\\n' >&2; exit 1",
        );
        let (st, _, _) = kernel
            .adb_wifi_connect_with_path(&auth_stderr_adb, "192.0.2.50", Some(DEFAULT_WIFI_ADB_PORT))
            .expect("stderr unauthorized");
        assert_eq!(st, WifiAdbConnectStatus::Unauthorized);

        let refused_adb = write_fake_adb(
            &tmp_dir,
            "adb_refused",
            "printf 'cannot connect to 192.0.2.50:5555: Connection refused\\n'",
        );
        let (st, _, _) = kernel
            .adb_wifi_connect_with_path(&refused_adb, "192.0.2.50", Some(DEFAULT_WIFI_ADB_PORT))
            .expect("refused");
        assert_eq!(st, WifiAdbConnectStatus::Failed);

        let disc_adb = write_fake_adb(
            &tmp_dir,
            "adb_disc",
            "printf 'disconnected from 192.0.2.50:5555\\n'",
        );
        let (st, _, _) = kernel
            .adb_wifi_connect_with_path(&disc_adb, "192.0.2.50", Some(DEFAULT_WIFI_ADB_PORT))
            .expect("disconnected");
        assert_eq!(st, WifiAdbConnectStatus::Failed);

        let exit1_adb = write_fake_adb(
            &tmp_dir,
            "adb_exit1",
            "printf 'connected to 192.0.2.50:5555\\n'; exit 1",
        );
        let (st, _, _) = kernel
            .adb_wifi_connect_with_path(&exit1_adb, "192.0.2.50", Some(DEFAULT_WIFI_ADB_PORT))
            .expect("exit1");
        assert_eq!(st, WifiAdbConnectStatus::Failed);

        // Pair passes code strictly on stdin (never argv)
        let pair_ok = write_fake_adb(
            &tmp_dir,
            "adb_pair_ok",
            "for a in \"$@\"; do [ \"$a\" = \"123456\" ] && exit 99; done\nIFS= read -r code\n[ \"$code\" = \"123456\" ] || exit 98\nprintf 'Successfully paired to 192.0.2.50:37099\\n'",
        );
        assert!(kernel
            .adb_wifi_pair_with_path(&pair_ok, "192.0.2.50:37099", "123 456")
            .is_ok());

        let pair_bad = write_fake_adb(
            &tmp_dir,
            "adb_pair_bad",
            "IFS= read -r _\nprintf 'Failed: Wrong password or connection was dropped.\\n'",
        );
        assert!(kernel
            .adb_wifi_pair_with_path(&pair_bad, "192.0.2.50:37099", "123456")
            .is_err());

        let pair_exit1 = write_fake_adb(
            &tmp_dir,
            "adb_pair_exit1",
            "IFS= read -r _\nprintf 'Successfully paired to 192.0.2.50:37099\\n'; exit 1",
        );
        assert!(kernel
            .adb_wifi_pair_with_path(&pair_exit1, "192.0.2.50:37099", "123456")
            .is_err());

        let _ = std::fs::remove_dir_all(&tmp_dir);
    }

    let rows = kernel
        .adb_parse_devices("List of devices attached\nDEF987\tunauthorized transport_id:9\n")
        .expect("parse unauthorized");
    assert_eq!(rows.len(), 1);
    assert!(rows[0].is_unauthorized());
}

#[test]
fn spina_i18n_and_tokens_load_from_generated_artifacts() {
    use crate::spina_i18n;
    use crate::spina_tokens;

    assert_eq!(spina_tokens::space_px::SM, 8.0);
    assert_eq!(spina_tokens::radius_px::LG, 16.0);
    assert_eq!(spina_i18n::tr_locale("action_wifi_adb", false), "Wi-Fi ADB");
    assert_eq!(spina_i18n::tr_locale("action_refresh", false), "Refresh");
    assert_eq!(spina_i18n::tr_locale("action_start_mirror", false), "Start Mirroring");
    assert_eq!(spina_i18n::tr_locale("action_refresh", true), "刷新");
    assert_eq!(spina_i18n::tr_locale("action_pair_helper", true), "配对助手");
    assert_eq!(
        spina_i18n::tr_locale("wayland_clipboard_notice", false),
        "Wayland only allows clipboard sync while aMirror is focused."
    );
    assert_eq!(
        spina_i18n::tr_locale("status_unauthorized_hint", false),
        "Device detected (unauthorized) — tap Allow USB debugging on your phone, then click Refresh."
    );
    assert_eq!(spina_i18n::tr_locale("menu_preferences", true), "偏好设置");
    assert_eq!(spina_i18n::tr_locale("settings_quality_low_bw", true), "低带宽");
    assert_eq!(spina_i18n::tr_locale("wifi_pair_device", true), "配对设备");
    assert_eq!(spina_i18n::tr_locale("mirror_screenshot", true), "截屏");
    assert_eq!(spina_i18n::tr_locale("settings_reset_title", true), "确定重置所有设置？");
    assert!(spina_i18n::tr_locale("help_body_summary", true).contains('\n'));
    assert!(spina_i18n::tr_locale("help_body_summary", true).contains("受限制的设置"));
}

#[test]
fn track1c_camera_flex_and_pinch_use_rust_core() {
    use crate::input::{PinchTracker, PINCH_PTR_FIRST, PINCH_PTR_SECOND};
    let kernel = CoreKernel::open_with_profile_path(None).expect("open kernel");

    let cam_front = kernel.session_build_config(&serde_json::json!({
        "adb_path": "adb", "serial": "SER1", "server_jar_path": "scrcpy-server",
        "camera_config": { "facing": "front", "torch": true },
        "overrides": { "audio_enabled": true }
    })).expect("front camera cfg");
    assert_eq!(cam_front["video_source"], "camera");
    assert_eq!(cam_front["camera_facing"], "front");
    assert_eq!(cam_front["camera_torch"], false);
    assert_eq!(cam_front["audio_enabled"], false);
    assert_eq!(cam_front["clipboard_autosync"], false);

    let (fw, fh) = kernel.normalize_flex_display_size(411.3, 914.7, 2.0).expect("flex size");
    assert_eq!((fw, fh), (822, 1828));

    let flex_cfg = kernel.session_build_config(&serde_json::json!({
        "adb_path": "adb", "serial": "SER1", "server_jar_path": "scrcpy-server",
        "new_display": { "width": fw, "height": fh, "dpi": 240, "flex_display": true, "no_vd_destroy_content": false }
    })).expect("flex cfg");
    assert_eq!(flex_cfg["new_display"]["flex_display"], true);

    let mut tr = PinchTracker::default();
    let down = tr.begin(0.5, 0.5, 1080, 1920, |a, b, s, r, w, h| kernel.compute_pinch_points(a, b, s, r, w, h));
    assert_eq!(down.len(), 2);
    assert_eq!(down[0].pointer_id, PINCH_PTR_FIRST);
    assert_eq!(down[1].pointer_id, PINCH_PTR_SECOND);
    let moved = tr.scale(1.5, |a, b, s, r, w, h| kernel.compute_pinch_points(a, b, s, r, w, h));
    assert!(moved[1].nx - moved[0].nx > down[1].nx - down[0].nx);
    let up = tr.end(|a, b, s, r, w, h| kernel.compute_pinch_points(a, b, s, r, w, h));
    assert_eq!(up[0].pointer_id, PINCH_PTR_SECOND);
    assert_eq!(up[1].pointer_id, PINCH_PTR_FIRST);
}

#[test]
fn diagnostics_redactor_scrubs_secrets_ips_and_serials() {
    let raw = "pair=amirror://pair?v=1&host=203.0.113.42&pin=abcdef0123456789abcdef0123456789 token=deadbeef1234 path=/home/alice/file serial=R3CR0001XYZ ip=198.51.100.5:5555 file=phone-203.0.113.42.txt homed=/home/alice/cap-203.0.113.99.txt ver=1.2.3.4.5 invalid=999.0.113.42";
    let clean = crate::portal::redact_diagnostics(raw, &["R3CR0001XYZ".to_string()]);
    assert!(!clean.contains("203.0.113.42"));
    assert!(!clean.contains("203.0.113.99"));
    assert!(!clean.contains("198.51.100.5"));
    assert!(!clean.contains("deadbeef1234"));
    assert!(!clean.contains("/home/alice"));
    assert!(!clean.contains("R3CR0001XYZ"));
    assert!(clean.contains("amirror://pair?<redacted>"));
    assert!(clean.contains("<serial>"));
    assert!(clean.contains("file=phone-<ip>.txt"));
    assert!(clean.contains("homed=~/cap-<ip>.txt"));
    assert!(clean.contains("ver=1.2.3.4.5"));
    assert!(clean.contains("invalid=999.0.113.42"));
}

#[test]
fn persistent_profile_store_flag_matches_profile_path() {
    let mem = CoreKernel::open_with_profile_path(None).expect("open in-memory kernel");
    assert!(!mem.has_persistent_profile_store());

    let tmp_dir = std::env::temp_dir().join(format!("amirror-persist-flag-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp_dir);
    std::fs::create_dir_all(&tmp_dir).expect("create temp dir");
    let profile_path = tmp_dir.join("profiles.json");
    let backed = CoreKernel::open_with_profile_path(Some(&profile_path)).expect("open file-backed kernel");
    assert!(backed.has_persistent_profile_store());
    drop(backed);
    let _ = std::fs::remove_dir_all(&tmp_dir);
}

#[test]
fn resolve_session_prefs_does_not_leak_selected_device_clipboard_policy() {
    use crate::model::DeviceRow;
    let dev_a = DeviceRow {
        serial: "SER_A".to_string(),
        hardware_serial: Some("HW_A".to_string()),
        display_name: "Phone A".to_string(),
        transport_label: "USB".to_string(),
        online: true,
        resolution: "Auto".to_string(),
        battery: None,
    };
    let unverified = DeviceRow {
        serial: "203.0.113.5:5555".to_string(),
        hardware_serial: None,
        display_name: "Wi-Fi Phone".to_string(),
        transport_label: "Wi-Fi".to_string(),
        online: true,
        resolution: "Auto".to_string(),
        battery: None,
    };
    let mut selected_b_prefs = AppPreferences::default();
    selected_b_prefs.clipboard_sync_mode = "textOnly".to_string();
    selected_b_prefs.direct_hid_mode = true;
    let all_prefs = serde_json::json!({
        "profiles": {
            "HW_A": {
                "mirror_clipboard_sync_mode": "off",
                "mirror_direct_hid_mode": false
            }
        }
    });
    // Restarting A while B is selected must load A's profile (off), not B's (textOnly).
    let a_prefs = AppPreferences::resolve_session_prefs(&dev_a, Some("SER_B"), &selected_b_prefs, Some(&all_prefs));
    assert_eq!(a_prefs.clipboard_sync_mode, "off");
    assert!(!a_prefs.direct_hid_mode);
    // Lookup failure fails closed to off / no direct HID.
    let fail_closed = AppPreferences::resolve_session_prefs(&dev_a, Some("SER_B"), &selected_b_prefs, None);
    assert_eq!(fail_closed.clipboard_sync_mode, "off");
    assert!(!fail_closed.direct_hid_mode);
    // Unverified transient Wi-Fi target fails closed even if all_prefs is present.
    let unv_prefs = AppPreferences::resolve_session_prefs(&unverified, Some("SER_B"), &selected_b_prefs, Some(&all_prefs));
    assert_eq!(unv_prefs.clipboard_sync_mode, "off");
    assert!(!unv_prefs.direct_hid_mode);
    // When target IS the selected device, preserve live selected prefs.
    let same_prefs = AppPreferences::resolve_session_prefs(&dev_a, Some("SER_A"), &selected_b_prefs, Some(&all_prefs));
    assert_eq!(same_prefs.clipboard_sync_mode, "textOnly");
    assert!(same_prefs.direct_hid_mode);
}

#[test]
fn flex_resize_reversal_is_not_dropped_while_pending() {
    use crate::input::should_skip_flex_resize;
    let d800 = (800u64 << 32) | 640u64;
    let d1000 = (1000u64 << 32) | 640u64;
    // Last frame is 800x640, pending resize is 1000x640 -> reversal back to 800x640 MUST NOT be skipped.
    assert!(!should_skip_flex_resize(d800, d1000, 800, 640, false));
    // Duplicate of pending 1000x640 -> skipped.
    assert!(should_skip_flex_resize(d800, d1000, 1000, 640, false));
    // No pending resize and matches last frame -> skipped unless forced (reconnect replay).
    assert!(should_skip_flex_resize(d800, 0, 800, 640, false));
    assert!(!should_skip_flex_resize(d800, 0, 800, 640, true));
}

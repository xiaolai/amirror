//! Mandatory Wave T4 isolation, `#4040` pending-stop replay, Wayland `ReadFocusedOnly`
//! fail-closed policy, `MirrorDropHelper`, and `DisplayCaptureHelper` tests.

use super::*;
use crate::{spina_buf_free, spina_kernel_close, spina_kernel_dispatch, spina_kernel_open, SpinaBuf, OK};
use amirror_core::{
    AppEffect, ClipboardCapability, DisplayTarget, DropAction, FilesCoordinator,
};
use amirror_notify::{BridgeApp, BridgeCatalog, BridgePollEvent, BridgePollResponse};
use std::ptr;

unsafe fn call_dispatch(handle: *mut SpinaKernelHandle, payload: &Value) -> Value {
    let bytes = payload.to_string().into_bytes();
    let mut buf = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
    let rc = spina_kernel_dispatch(handle, bytes.as_ptr(), bytes.len(), &mut buf);
    assert_eq!(rc, OK, "dispatch failed for {payload}");
    let s = String::from_utf8(std::slice::from_raw_parts(buf.ptr, buf.len).to_vec()).unwrap();
    spina_buf_free(buf);
    serde_json::from_str(&s).unwrap()
}

#[test]
fn clip_image_validate_rejects_bad_base64_and_truncated_png() {
    let bad = handle_clip_image_validate(&json!({ "png_b64": "!!!!" })).unwrap();
    assert_eq!(bad["ok"], false);
    let trunc = handle_clip_image_validate(&json!({
        "png_b64": b64::encode(b"\x89PNG\r\n\x1a\n\x00\x00")
    }))
    .unwrap();
    assert_eq!(trunc["ok"], false);
    assert!(handle_clip_image_validate(&json!({})).is_err());
}

#[test]
fn cast_loopback_rejected_and_notify_missing_timestamps_fail_closed() {
    let mut h: *mut SpinaKernelHandle = ptr::null_mut();
    let mut b = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
    unsafe {
        assert_eq!(spina_kernel_open(ptr::null(), 0, &mut h, &mut b), OK);
        spina_buf_free(b);
        let bad = crate::phase3_cast_ops::dispatch_cast_op(
            &*h,
            "cast_start_listener",
            &json!({ "advertise_ip": "127.0.0.1" }),
        )
        .unwrap()
        .unwrap();
        assert_eq!(bad["ok"], false);
        spina_kernel_close(h);
    }

    let np = handle_notify_policy_check(&json!({ "enabled": true, "adb_connected": true })).unwrap();
    assert_eq!(np["should_poll"], false);
    let nr = handle_notify_reply_check(&json!({
        "replies_enabled": true, "app": "com.x", "title": "A", "text": "hi"
    }))
    .unwrap();
    assert_eq!(nr["allowed"], false);
}

#[test]
fn two_concurrent_handles_are_isolated_across_files_notify_and_clipboard() {
    let mut ha: *mut SpinaKernelHandle = ptr::null_mut();
    let mut hb: *mut SpinaKernelHandle = ptr::null_mut();
    let mut ba = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
    let mut bb = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
    unsafe {
        assert_eq!(spina_kernel_open(ptr::null(), 0, &mut ha, &mut ba), OK);
        spina_buf_free(ba);
        assert_eq!(spina_kernel_open(ptr::null(), 0, &mut hb, &mut bb), OK);
        spina_buf_free(bb);

        // 1. ClipboardCoordinator isolation (arbitrator echo + capability + sync_mode)
        let sup_a = call_dispatch(
            ha,
            &json!({ "op": "clip_suppress_echo", "sha256": "deadbeef", "device_id": "DEV1", "duration_ms": 5000, "now_ms": 1000 }),
        );
        assert_eq!(sup_a["ok"], true);
        let arb_a = call_dispatch(
            ha,
            &json!({ "op": "clip_arbitrate_incoming", "sha256": "deadbeef", "device_id": "DEV1", "now_ms": 1200 }),
        );
        assert_eq!(arb_a["accept"], false);
        assert_eq!(arb_a["verdict"], "drop_suppressed");

        let arb_b = call_dispatch(
            hb,
            &json!({ "op": "clip_arbitrate_incoming", "sha256": "deadbeef", "device_id": "DEV1", "now_ms": 1200 }),
        );
        assert_eq!(arb_b["accept"], true);

        // Wayland ReadFocusedOnly fail-closed on handle A vs ReadAlways on handle B
        let cap_a = call_dispatch(
            ha,
            &json!({
                "op": "clipboard_set_capability",
                "capability": "read_focused_only",
                "sync_mode": "textOnly",
                "window_focused": false,
                "is_screen_locked": false
            }),
        );
        assert_eq!(cap_a["capability"], "read_focused_only");
        let cap_b = call_dispatch(
            hb,
            &json!({
                "op": "clipboard_set_capability",
                "capability": "read_always",
                "sync_mode": "textAndImages",
                "window_focused": false,
                "is_screen_locked": false
            }),
        );
        assert_eq!(cap_b["capability"], "read_always");

        // Clear dirty bits, then verify blocked unfocused Wayland write STILL advances state_rev
        // and raises DIRTY_CLIPBOARD (#55/#79).
        let _ = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 255, "clear": true }));
        let rev_before = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 255, "clear": false }))["state_rev"].as_u64().unwrap();
        let unfocused_a = call_dispatch(
            ha,
            &json!({ "op": "clipboard_host_changed", "text": "secret-a", "types": ["text/plain"], "now_ms": 2000 }),
        );
        assert_eq!(unfocused_a["allowed"], false);
        assert_eq!(unfocused_a["reason_i18n_key"], "clipboard.error.unfocused_wayland");
        let after_blocked = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 255, "clear": false }));
        assert!(after_blocked["state_rev"].as_u64().unwrap() > rev_before);
        assert_ne!(after_blocked["dirty_mask"].as_u64().unwrap() & amirror_core::protocol::DIRTY_CLIPBOARD, 0);

        // Per-device clipboard mode isolation (#5) + locked state never cleared by queued event (#65).
        let _ = call_dispatch(ha, &json!({
            "op": "clipboard_set_capability", "serial": "DEV_A",
            "capability": "read_always", "sync_mode": "textOnly", "window_focused": true, "is_screen_locked": true
        }));
        let _ = call_dispatch(ha, &json!({
            "op": "clipboard_set_capability", "serial": "DEV_B",
            "capability": "read_always", "sync_mode": "off", "window_focused": true, "is_screen_locked": true
        }));
        let unlock_attempt = call_dispatch(ha, &json!({
            "op": "clipboard_host_changed", "serial": "DEV_A",
            "text": "leaked", "types": ["text/plain"], "is_screen_locked": false, "now_ms": 2005
        }));
        assert_eq!(unlock_attempt["allowed"], false);
        assert_eq!(unlock_attempt["reason_i18n_key"], "clipboard.error.privacy_blocked");
        let snap_lock = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 255, "clear": false }));
        assert_eq!(snap_lock["slices"]["clipboard"]["is_screen_locked"], true);
        let _ = call_dispatch(ha, &json!({
            "op": "clipboard_set_capability", "serial": "DEV_A",
            "capability": "read_focused_only", "sync_mode": "textOnly", "window_focused": false, "is_screen_locked": false
        }));
        let disabled_b = call_dispatch(ha, &json!({
            "op": "clipboard_host_changed", "serial": "DEV_B",
            "text": "blocked-b", "types": ["text/plain"], "manual_trigger": true, "now_ms": 2006
        }));
        assert_eq!(disabled_b["allowed"], false);

        // Restore handle A global mode to textOnly/unfocused for manual_a check below.
        let _ = call_dispatch(ha, &json!({
            "op": "clipboard_set_capability",
            "capability": "read_focused_only", "sync_mode": "textOnly", "window_focused": false, "is_screen_locked": false
        }));

        // Repeated notify_stop_polling while already stopped MUST NOT advance state_rev (#72).
        let _ = call_dispatch(ha, &json!({ "op": "notify_stop_polling", "send_pause": false }));
        let _ = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 255, "clear": true }));
        let rev_notify_idle = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 255, "clear": false }))["state_rev"].as_u64().unwrap();
        let _ = call_dispatch(ha, &json!({ "op": "notify_stop_polling", "send_pause": false }));
        let rev_notify_after = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 255, "clear": false }))["state_rev"].as_u64().unwrap();
        assert_eq!(rev_notify_after, rev_notify_idle);

        let manual_a = call_dispatch(
            ha,
            &json!({ "op": "clipboard_host_changed", "text": "manual-ok", "types": ["text/plain"], "manual_trigger": true, "now_ms": 2001 }),
        );
        assert_eq!(manual_a["allowed"], true);

        let unfocused_b = call_dispatch(
            hb,
            &json!({ "op": "clipboard_host_changed", "text": "bg-b", "types": ["text/plain"], "now_ms": 2000 }),
        );
        assert_eq!(unfocused_b["allowed"], true);

        // 2. NotifyCoordinator isolation + privacy-safe ShowOsNotification effect
        let now_secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        let effs_a = (*ha).controller.notify().ingest_poll_response(
            "DEV_A",
            None,
            &"a".repeat(64),
            BridgeCatalog {
                instance: "11111111-1111-4111-8111-111111111111".into(),
                access: true,
                ready: true,
                apps: vec![BridgeApp { id: "com.chat".into(), name: "Chat".into() }],
            },
            "22222222-2222-4222-8222-222222222222",
            BridgePollResponse {
                access: true,
                ready: true,
                events: vec![BridgePollEvent {
                    app: "com.chat".into(),
                    token: "tok-a".into(),
                    reply: true,
                    audible: true,
                }],
            },
            true,
            now_secs,
        );
        assert_eq!(effs_a.len(), 1);
        assert!(matches!(
            &effs_a[0],
            AppEffect::ShowOsNotification { body_i18n_key, token, .. }
                if body_i18n_key == "notify.privacy_safe_body" && token == "tok-a"
        ));
        assert_eq!(
            (*ha).controller.notify().validate_reply_text("tok-a", "hi", true, now_secs + 50),
            Ok(())
        );
        assert_eq!(
            (*hb).controller.notify().validate_reply_text("tok-a", "hi", true, now_secs + 50),
            Err("notify.reply.token_missing")
        );
        let slice_a = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 255, "clear": false }));
        let slice_b = call_dispatch(hb, &json!({ "op": "snapshot_slice", "mask": 255, "clear": false }));
        assert_eq!(slice_a["slices"]["clipboard"]["capability"], "read_focused_only");
        assert_eq!(slice_b["slices"]["clipboard"]["capability"], "read_always");
        assert_eq!(slice_a["slices"]["notify"]["alerts"].as_array().unwrap().len(), 1);
        assert_eq!(slice_b["slices"]["notify"]["alerts"].as_array().unwrap().len(), 0);

        // 3. FilesCoordinator isolation (favorites + drop classification + display capture helpers)
        let fav_a = call_dispatch(
            ha,
            &json!({ "op": "apps_toggle_favorite", "device_key": "DEV_A", "package": "com.chat" }),
        );
        assert_eq!(fav_a["ok"], true);
        assert_eq!(fav_a["favorite"], true);
        let apps_slice_a = call_dispatch(ha, &json!({ "op": "snapshot_slice", "mask": 16, "clear": false }));
        let apps_slice_b = call_dispatch(hb, &json!({ "op": "snapshot_slice", "mask": 16, "clear": false }));
        assert_eq!(apps_slice_a["slices"]["apps"]["favorite_ids"], json!(["com.chat"]));
        assert_eq!(apps_slice_b["slices"]["apps"]["favorite_ids"], json!([]));

        let fav_b_mismatch = call_dispatch(
            ha,
            &json!({ "op": "apps_toggle_favorite", "device_key": "DEV_B", "package": "com.other" }),
        );
        assert_eq!(fav_b_mismatch["ok"], true);
        assert_eq!(fav_b_mismatch["apps_matched"], false);
        assert_eq!(fav_b_mismatch["apps"], json!([]));

        // Closing handle A must cleanly tear down A without disturbing handle B.
        spina_kernel_close(ha);
        let after_b = call_dispatch(hb, &json!({ "op": "snapshot_slice", "mask": 255, "clear": false }));
        assert_eq!(after_b["ok"], true);
        assert_eq!(after_b["slices"]["clipboard"]["capability"], "read_always");
        spina_kernel_close(hb);
    }

    assert!(!ClipboardCapability::WriteOnly.allow_host_read(true, true));
    assert!(!ClipboardCapability::Unavailable.allow_host_read(true, true));
    assert!(!ClipboardCapability::ReadFocusedOnly.allow_host_read(false, false));
    assert!(ClipboardCapability::ReadFocusedOnly.allow_host_read(true, false));
}

#[test]
fn files_drop_sanitizer_and_display_capture_helpers_match_contract() {
    assert_eq!(
        FilesCoordinator::sanitize_remote_filename("..hidden/sub\\..bad\u{00}name.txt"),
        "_bad_name.txt"
    );
    assert_eq!(FilesCoordinator::sanitize_remote_filename("..."), "dropped-file");
    assert_eq!(FilesCoordinator::sanitize_remote_filename("  .env  "), "env");
    assert_eq!(FilesCoordinator::sanitize_remote_filename_opts(".nomedia", true), ".nomedia");
    assert_eq!(FilesCoordinator::sanitize_remote_filename_opts("..", true), "dropped-file");
    let long = format!("{}.pdf", "a".repeat(260));
    let sanitized = FilesCoordinator::sanitize_remote_filename(&long);
    assert!(sanitized.len() <= 200 && sanitized.ends_with(".pdf"));

    let args = FilesCoordinator::media_scan_args("SER1", "/sdcard/Download/a 'b' #c.jpg");
    assert!(args.contains(&"android.intent.action.MEDIA_SCANNER_SCAN_FILE".to_string()));
    assert!(args.last().unwrap().contains("%20"));

    let tmp = std::env::temp_dir().join(format!("amirror-drop-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(tmp.join("dir")).unwrap();
    let apk = tmp.join("app.apk");
    let txt = tmp.join("note.txt");
    std::fs::write(&apk, b"apk").unwrap();
    std::fs::write(&txt, b"txt").unwrap();
    let actions = FilesCoordinator::classify_drop_paths(&[
        apk.to_string_lossy().into_owned(),
        txt.to_string_lossy().into_owned(),
        tmp.join("dir").to_string_lossy().into_owned(),
    ]);
    assert!(matches!(actions[0], DropAction::InstallApk(_)));
    assert!(matches!(actions[1], DropAction::PushFile { .. }));
    assert!(matches!(actions[2], DropAction::Reject { reason_i18n_key: "files.drop.directory_rejected", .. }));
    let push_only = FilesCoordinator::classify_drop_paths_opts(
        &[apk.to_string_lossy().into_owned()],
        false,
        true,
    );
    assert!(matches!(
        &push_only[0],
        DropAction::PushFile { remote_name, .. } if remote_name == "app.apk"
    ));
    let _ = std::fs::remove_dir_all(&tmp);

    let dumpsys = "mBaseDisplayInfo=DisplayInfo{\"Built-in\", displayId 0, type INTERNAL, uniqueId=\"local:1111\"}\n\
                   mBaseDisplayInfo=DisplayInfo{\"Cover\", displayId 2, type INTERNAL, uniqueId=\"local:2222\"}\n";
    let targets = FilesCoordinator::parse_physical_displays(dumpsys);
    assert_eq!(targets.len(), 2);
    assert_eq!(
        FilesCoordinator::screenshot_command(2, &targets).unwrap().0,
        vec!["exec-out", "screencap", "-p", "-d", "2222"]
    );
    assert!(FilesCoordinator::screenshot_command(9, &targets).is_err());
    assert_eq!(
        FilesCoordinator::screenshot_command(0, &[DisplayTarget { logical_id: 0, physical_id: "1111".into() }])
            .unwrap()
            .0,
        vec!["exec-out", "screencap", "-p"]
    );

    let valid_png: &[u8] = &[
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
        0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    ];
    assert!(FilesCoordinator::validate_png_iend(valid_png));
    assert!(!FilesCoordinator::validate_png_iend(&valid_png[..12]));
}

#[test]
fn rc4_rc6_rc7_lock_order_client_seq_and_effect_drain() {
    let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
    let mut buf = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
    unsafe {
        assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut buf), OK);
        spina_buf_free(buf);
        // RC-4: hub -> files.inner lock order preserves favorite toggle atomically.
        let apps = vec![
            amirror_core::protocol::LaunchableAppSnapshotRow {
                id: "com.alpha".into(),
                name: "Alpha".into(),
                favorite: false,
            },
            amirror_core::protocol::LaunchableAppSnapshotRow {
                id: "com.zeta".into(),
                name: "Zeta".into(),
                favorite: false,
            },
        ];
        {
            let _hub = (*handle).controller.hub().lock().unwrap();
            let s1 = (*handle)
                .controller
                .files()
                .commit_apps_no_emit("DEV_X", apps, &[]);
            assert_eq!(s1.apps[0].id, "com.alpha");
            let s2 = (*handle)
                .controller
                .files()
                .apply_favorites_update_no_emit("DEV_X", vec!["com.zeta".into()])
                .unwrap();
            assert_eq!(s2.apps[0].id, "com.zeta");
            assert!(s2.apps[0].favorite);
        }

        // RC-6: atomic client_seq rejects stale start without mutating key_gen/epoch,
        // and stop/stopAll advance watermarks so queued starts cannot resurrect.
        let clip = (*handle).controller.clipboard();
        let t1 = clip.begin_agent_start_with_seq("S1", Some(10)).unwrap().unwrap();
        let stale_start = clip.begin_agent_start_with_seq("S1", Some(9)).unwrap();
        assert!(stale_start.is_none());
        let eq_start = clip.begin_agent_start_with_seq("S1", Some(10)).unwrap();
        assert!(eq_start.is_none());
        // Stop S1 with expected_gen == t1.gen succeeds and advances client_seq to 20.
        let (_, stale) = clip
            .stop_agent_with_seq_and_hook(Some("S1"), Some(t1.gen), None, Some(20), None)
            .unwrap();
        assert!(!stale);
        assert!(clip.begin_agent_start_with_seq("S1", Some(15)).unwrap().is_none());
        // stopAll with client_seq=30 blocks unseen serial S2 with seq=25.
        let (_, stale_all) = clip
            .stop_agent_with_seq_and_hook(None, None, None, Some(30), None)
            .unwrap();
        assert!(!stale_all);
        assert!(clip.begin_agent_start_with_seq("S2", Some(25)).unwrap().is_none());
        assert!(clip.begin_agent_start_with_seq("S2", Some(31)).unwrap().is_some());

        // Stale JSON clip_agent_start returns aborted:true and gen:null.
        let stale_json = call_dispatch(
            handle,
            &json!({
                "op": "clip_agent_start",
                "serial": "S2",
                "jar_path": "/nonexistent.jar",
                "client_seq": 30
            }),
        );
        assert_eq!(stale_json["ok"], false);
        assert_eq!(stale_json["aborted"], true);
        assert!(stale_json["gen"].is_null());

        // RC-7: 35 queued effects drain cleanly in FIFO batches of 32 + 3 via poll_effects_json.
        let now_s = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_secs();
        let events: Vec<BridgePollEvent> = (0..35)
            .map(|i| BridgePollEvent {
                app: "com.chat".into(),
                token: format!("tok-{i}"),
                reply: false,
                audible: false,
            })
            .collect();
        let effs = (*handle).controller.notify().ingest_poll_response(
            "DEV_X",
            None,
            &"a".repeat(64),
            BridgeCatalog {
                instance: "11111111-1111-4111-8111-111111111111".into(),
                access: true,
                ready: true,
                apps: vec![BridgeApp { id: "com.chat".into(), name: "Chat".into() }],
            },
            "22222222-2222-4222-8222-222222222222",
            BridgePollResponse { access: true, ready: true, events },
            false,
            now_s,
        );
        assert_eq!(effs.len(), 35);
        let b1 = (*handle).controller.poll_effects_json(32);
        let b2 = (*handle).controller.poll_effects_json(32);
        assert_eq!(b1.len(), 32);
        assert_eq!(b2.len(), 3);
        assert_eq!(b2[2]["token"], "tok-34");

        spina_kernel_close(handle);
    }
}

#[test]
fn wave_t5_regression_guards_filename_clip_seq_apps_gen_and_notify_disable() {
    // (b) Valid non-traversal `release..notes.pdf` preserved with preserve_dotfiles=true,
    // and same-batch collision deduped when preserve_dotfiles=false.
    assert_eq!(
        FilesCoordinator::sanitize_remote_filename_opts("release..notes.pdf", true),
        "release..notes.pdf"
    );
    assert_eq!(
        FilesCoordinator::sanitize_remote_filename_opts("..", true),
        "dropped-file"
    );
    let tmp = std::env::temp_dir().join(format!("amirror-t5-dedup-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp);
    std::fs::create_dir_all(&tmp).unwrap();
    let f1 = tmp.join("release..notes.pdf");
    let f2 = tmp.join("release_notes.pdf");
    std::fs::write(&f1, b"a").unwrap();
    std::fs::write(&f2, b"b").unwrap();
    let actions = FilesCoordinator::classify_drop_paths_opts(
        &[f1.to_string_lossy().into_owned(), f2.to_string_lossy().into_owned()],
        true,
        false,
    );
    let names: Vec<String> = actions
        .into_iter()
        .filter_map(|a| match a {
            DropAction::PushFile { remote_name, .. } => Some(remote_name),
            _ => None,
        })
        .collect();
    assert_eq!(names.len(), 2);
    assert_ne!(names[0], names[1], "collision must be disambiguated, never silently overwrite");
    let _ = std::fs::remove_dir_all(&tmp);

    let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
    let mut buf = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
    unsafe {
        assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut buf), OK);
        spina_buf_free(buf);

        // (c) Stale per-serial stop(seq=10) after start(seq=15) MUST be rejected as stale.
        let clip = (*handle).controller.clipboard();
        let t_new = clip.begin_agent_start_with_seq("DEV_SEQ", Some(15)).unwrap().unwrap();
        let (_, stale_stop) = clip
            .stop_agent_with_seq_and_hook(Some("DEV_SEQ"), None, None, Some(10), None)
            .unwrap();
        assert!(stale_stop);
        let t_after_stale = clip.begin_agent_start_with_seq("DEV_SEQ", Some(16)).unwrap().unwrap();
        assert!(t_after_stale.gen > t_new.gen);

        // (c) Stale stopAll(seq=14) MUST preserve pending in-flight start(seq=16) so it finishes cleanly.
        let (_, stale_all) = clip
            .stop_agent_with_seq_and_hook(None, None, None, Some(14), None)
            .unwrap();
        assert!(!stale_all);
        assert!(clip.begin_agent_start_with_seq("DEV_SEQ", Some(15)).unwrap().is_none());

        // Real loopback ClipboardAgent session proving pending seq=16 survives stopAll(14) AND
        // expected_gen mismatch blocks forwarding WITHOUT suppressing echo.
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        let srv = std::thread::spawn(move || {
            let (mut s, _) = listener.accept().expect("accept");
            s.set_read_timeout(Some(std::time::Duration::from_secs(2))).unwrap();
            let ping = amirror_clipboard::ClipboardWireCodec::read_from(&mut s).expect("ping");
            assert_eq!(ping.frame_type, 5);
            amirror_clipboard::ClipboardWireCodec::write_to(&mut s, 5, &[]).expect("pong");
            let txt = amirror_clipboard::ClipboardWireCodec::read_from(&mut s).expect("text");
            assert_eq!(txt.frame_type, 1);
            assert_eq!(std::str::from_utf8(&txt.payload).unwrap(), "match-ok");
            std::thread::sleep(std::time::Duration::from_millis(80));
        });
        let sess = amirror_clipboard::ClipboardAgentSession::connect_loopback(port, false, 2500)
            .expect("connect mock agent");
        assert!(clip
            .finish_agent_start(
                "DEV_SEQ".to_string(),
                t_after_stale.stop_epoch,
                t_after_stale.epoch,
                t_after_stale.gen,
                false,
                sess,
            )
            .unwrap()
            .is_ok(), "pending start seq=16 MUST survive earlier stopAll(14)");

        // Enable clipboard sync & verify matching expected_gen forwards, mismatched rejects cleanly without suppression.
        let _ = call_dispatch(
            handle,
            &json!({
                "op": "clipboard_set_capability",
                "serial": "DEV_SEQ",
                "capability": "read_always",
                "sync_mode": "textOnly",
                "window_focused": true,
                "is_screen_locked": false
            }),
        );
        let mismatch = call_dispatch(
            handle,
            &json!({
                "op": "clipboard_host_changed",
                "serial": "DEV_SEQ",
                "text": "not-suppressed",
                "expected_gen": 999_999u64,
                "manual_trigger": true
            }),
        );
        assert_eq!(mismatch["forwarded"], false);
        assert_eq!(mismatch["reason_i18n_key"], "clipboard.stale_session");
        assert_eq!(
            clip.arbitrate_remote_poll(&amirror_clipboard::sha256_hex(b"not-suppressed"), "DEV_SEQ", false, 5_000).unwrap(),
            amirror_clipboard::ArbitrationVerdict::Accept,
            "stale expected_gen rejection must NOT suppress legitimate remote copy"
        );
        let matched = call_dispatch(
            handle,
            &json!({
                "op": "clipboard_host_changed",
                "serial": "DEV_SEQ",
                "text": "match-ok",
                "expected_gen": t_after_stale.gen,
                "manual_trigger": true
            }),
        );
        assert_eq!(matched["forwarded"], true);
        srv.join().expect("clipboard loopback server assertions failed");

        // (f) apps_refresh_gen blocks stale device catalog overwrite.
        let files = (*handle).controller.files();
        let g1 = files.begin_apps_refresh("DEV_A");
        let g2 = files.begin_apps_refresh("DEV_B");
        assert!(files.commit_apps_for_refresh_no_emit("DEV_A", g1, vec![], &[]).is_none());
        assert!(files.commit_apps_for_refresh_no_emit("DEV_B", g2, vec![], &[]).is_some());
        assert_eq!(files.snapshot_apps_slice().device_key.as_deref(), Some("DEV_B"));

        // (h) notify_stop_polling with enabled=false forces enabled=false & status off.
        let stop_res = call_dispatch(
            handle,
            &json!({
                "op": "notify_stop_polling",
                "send_pause": false,
                "mirror_window_open": true,
                "enabled": false
            }),
        );
        assert_eq!(stop_res["status_i18n_key"], "notify.status.off");
        assert!(!(*handle).controller.notify().snapshot_slice().enabled);

        spina_kernel_close(handle);
    }
}

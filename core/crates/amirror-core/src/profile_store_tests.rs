use super::*;

#[test]
fn rejects_transient_ip_port_and_persists_atomically() {
    assert!(!is_valid_hardware_serial("203.0.113.4:5555"));
    assert!(!is_valid_hardware_serial("adb-XYZ._adb-tls-connect._tcp"));
    assert!(!is_valid_hardware_serial("0000000000000000"));
    assert!(is_valid_hardware_serial("R3CR1234ABC"));

    let path = std::env::temp_dir().join(format!(
        "amirror_profile_store_{}.json",
        std::process::id()
    ));
    let _ = fs::remove_file(&path);
    let mut store = ProfileStore::open(&path).expect("open");
    assert!(store.set("203.0.113.4:5555", DeviceProfile::default()).is_err());

    let p = DeviceProfile {
        mirror_fps: 120,
        ..Default::default()
    };
    store.set("R3CR1234ABC", p).expect("set");

    let reloaded = ProfileStore::open(&path).expect("reload");
    assert_eq!(reloaded.get("R3CR1234ABC").expect("get").mirror_fps, 120);
    let _ = fs::remove_file(&path);
}

#[test]
fn loads_v1_json_without_global_or_extended_fields() {
    let path = std::env::temp_dir().join(format!(
        "amirror_profile_v1_compat_{}.json",
        std::process::id()
    ));
    let v1_json = r#"{
  "schema_version": 1,
  "profiles": {
    "R3CR1234V1": {
      "mirror_video_quality": "High",
      "mirror_fps": 90,
      "mirror_audio_enabled": true,
      "mirror_display_id": 0,
      "mirror_auto_reconnect": true,
      "mirror_clipboard_sync_mode": "manual",
      "mirror_keep_phone_screen_awake": false,
      "mirror_window_zoom": 1.25
    }
  }
}"#;
    fs::write(&path, v1_json).expect("write v1 json");

    let store = ProfileStore::open(&path).expect("open v1");
    assert_eq!(store.get_global_prefs(), GlobalPrefs::default());
    let p = store.get("R3CR1234V1").expect("get v1 profile");
    assert_eq!(p.mirror_video_quality, "High");
    assert_eq!(p.mirror_fps, 90);
    assert_eq!(p.mirror_window_zoom, Some(1.25));
    assert_eq!(p.mirror_video_codec, None);
    assert_eq!(p.mirror_audio_source, None);
    assert_eq!(p.mirror_audio_dup, None);
    assert_eq!(p.mirror_direct_hid_mode, None);
    assert_eq!(p.mirror_auto_screen_off, None);
    assert_eq!(p.mirror_power_off_on_close, None);
    assert_eq!(p.mirror_window_muted, None);
    assert_eq!(p.mirror_window_volume, None);
    let _ = fs::remove_file(&path);
}

#[test]
fn extended_fields_and_global_prefs_round_trip() {
    let path = std::env::temp_dir().join(format!(
        "amirror_profile_ext_{}.json",
        std::process::id()
    ));
    let _ = fs::remove_file(&path);

    let mut store = ProfileStore::open(&path).expect("open");
    let global = GlobalPrefs {
        keep_running_in_tray: Some(true),
        last_wifi_adb_endpoint: Some("192.0.2.42:5555".to_string()),
        saved_wifi_endpoints: vec![SavedWifiEndpoint {
            alias: "Desk Phone".to_string(),
            endpoint: "192.0.2.42:5555".to_string(),
        }],
    };
    let profile = DeviceProfile {
        mirror_video_codec: Some("h265".to_string()),
        mirror_audio_source: Some("output".to_string()),
        mirror_audio_dup: Some(true),
        mirror_direct_hid_mode: Some(true),
        mirror_auto_screen_off: Some(false),
        mirror_power_off_on_close: Some(true),
        mirror_window_muted: Some(false),
        mirror_window_volume: Some(0.75),
        ..Default::default()
    };
    let (committed_g, committed_p) = store
        .update_atomic(Some(global.clone()), Some(("R3CR5678EXT", profile.clone())))
        .expect("atomic update");
    assert_eq!(committed_g, global);
    assert_eq!(committed_p.as_ref(), Some(&profile));

    let reloaded = ProfileStore::open(&path).expect("reload");
    assert_eq!(reloaded.get_global_prefs(), global);
    assert_eq!(reloaded.get("R3CR5678EXT").expect("get ext"), profile);
    let _ = fs::remove_file(&path);
}

#[test]
fn failed_persist_leaves_in_memory_state_unchanged() {
    let dir = std::env::temp_dir().join(format!(
        "amirror_profile_atomic_{}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    let target_is_dir = dir.join("profiles.json");
    fs::create_dir_all(&target_is_dir).expect("mkdir target");

    let mut store = ProfileStore {
        path: Some(target_is_dir),
        global: GlobalPrefs::default(),
        profiles: BTreeMap::new(),
    };
    let bad = DeviceProfile {
        mirror_fps: 144,
        ..Default::default()
    };
    assert!(store.set("R3CR9999XYZ", bad).is_err());
    assert_eq!(
        store.get("R3CR9999XYZ").expect("get").mirror_fps,
        defaults::DEFAULT_MIRROR_FPS
    );

    let bad_global = GlobalPrefs {
        keep_running_in_tray: Some(true),
        last_wifi_adb_endpoint: Some("198.51.100.8:5555".to_string()),
        saved_wifi_endpoints: Vec::new(),
    };
    assert!(store.set_global_prefs(bad_global).is_err());
    assert_eq!(store.get_global_prefs(), GlobalPrefs::default());

    let good_path = dir.join("valid_profiles.json");
    store.path = Some(good_path.clone());
    let unrelated = DeviceProfile {
        mirror_fps: 90,
        ..Default::default()
    };
    store.set("R3CR0001AAA", unrelated).expect("unrelated save");
    let reloaded = ProfileStore::open(&good_path).expect("reload");
    assert_eq!(
        reloaded.get("R3CR9999XYZ").expect("get rejected").mirror_fps,
        defaults::DEFAULT_MIRROR_FPS
    );
    assert_eq!(reloaded.get("R3CR0001AAA").expect("get unrelated").mirror_fps, 90);
    assert_eq!(reloaded.get_global_prefs(), GlobalPrefs::default());
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn dual_handle_concurrent_updates_never_overwrite_profiles_or_global_prefs() {
    use std::sync::{Arc, Barrier};

    let dir = std::env::temp_dir().join(format!(
        "amirror_profile_dual_lock_{}",
        std::process::id()
    ));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).expect("mkdir");
    let path = dir.join("profiles.json");

    // Verify live reload without reopening across two independent handles.
    let mut handle_a = ProfileStore::open(&path).expect("open A");
    let mut handle_b = ProfileStore::open(&path).expect("open B");

    handle_a
        .set(
            "SER_EXT_A",
            DeviceProfile {
                mirror_fps: 90,
                mirror_video_codec: Some("h265".to_string()),
                ..Default::default()
            },
        )
        .expect("set A");
    let global_b = GlobalPrefs {
        keep_running_in_tray: Some(true),
        last_wifi_adb_endpoint: Some("192.0.2.77:5555".to_string()),
        saved_wifi_endpoints: vec![SavedWifiEndpoint {
            alias: "Bench".to_string(),
            endpoint: "192.0.2.77:5555".to_string(),
        }],
    };
    handle_b
        .update_atomic(
            Some(global_b.clone()),
            Some((
                "SER_EXT_B",
                DeviceProfile {
                    mirror_fps: 120,
                    ..Default::default()
                },
            )),
        )
        .expect("update B");
    assert_eq!(handle_a.get("SER_EXT_B").expect("A sees B").mirror_fps, 120);
    assert_eq!(handle_a.get_global_prefs(), global_b);
    handle_a
        .set_preserving_extended(
            "SER_EXT_A",
            DeviceProfile {
                mirror_fps: 60,
                ..Default::default()
            },
        )
        .expect("A preserves extended");
    assert_eq!(
        handle_b
            .get("SER_EXT_A")
            .expect("B sees A")
            .mirror_video_codec
            .as_deref(),
        Some("h265")
    );
    assert_eq!(handle_b.get("SER_EXT_B").expect("B kept").mirror_fps, 120);
    assert_eq!(handle_b.get_global_prefs(), global_b);

    // Concurrent hammered writes across two independent handles.
    let barrier = Arc::new(Barrier::new(2));
    let b1 = Arc::clone(&barrier);
    let p1 = path.clone();
    let t1 = std::thread::spawn(move || {
        let mut s = ProfileStore::open(&p1).expect("open t1");
        b1.wait();
        for i in 0..25 {
            let serial = format!("HANDLE_A_{i:02}");
            s.set(
                &serial,
                DeviceProfile {
                    mirror_fps: 30 + i,
                    ..Default::default()
                },
            )
            .expect("t1 set");
        }
    });
    let b2 = Arc::clone(&barrier);
    let p2 = path.clone();
    let t2 = std::thread::spawn(move || {
        let mut s = ProfileStore::open(&p2).expect("open t2");
        b2.wait();
        for i in 0..25 {
            let serial = format!("HANDLE_B_{i:02}");
            let g = GlobalPrefs {
                keep_running_in_tray: Some(i % 2 == 0),
                last_wifi_adb_endpoint: Some(format!("192.0.2.{}:5555", 10 + i)),
                saved_wifi_endpoints: vec![SavedWifiEndpoint {
                    alias: format!("Phone-{i}"),
                    endpoint: format!("192.0.2.{}:5555", 10 + i),
                }],
            };
            s.update_atomic(
                Some(g),
                Some((
                    &serial,
                    DeviceProfile {
                        mirror_fps: 60 + i,
                        ..Default::default()
                    },
                )),
            )
            .expect("t2 update_atomic");
        }
    });
    t1.join().expect("t1 join");
    t2.join().expect("t2 join");

    let final_store = ProfileStore::open(&path).expect("final reload");
    assert_eq!(
        final_store.get("SER_EXT_A").expect("ext A").mirror_video_codec.as_deref(),
        Some("h265")
    );
    assert_eq!(final_store.get("SER_EXT_B").expect("ext B").mirror_fps, 120);
    for i in 0..25 {
        assert_eq!(
            final_store
                .get(&format!("HANDLE_A_{i:02}"))
                .expect("get A")
                .mirror_fps,
            30 + i
        );
        assert_eq!(
            final_store
                .get(&format!("HANDLE_B_{i:02}"))
                .expect("get B")
                .mirror_fps,
            60 + i
        );
    }
    assert_eq!(
        final_store.get_global_prefs().last_wifi_adb_endpoint.as_deref(),
        Some("192.0.2.34:5555")
    );
    let _ = fs::remove_dir_all(&dir);
}

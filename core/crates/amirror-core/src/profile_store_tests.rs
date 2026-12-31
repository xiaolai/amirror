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
            hardware_serial: Some("R3CR5678EXT".to_string()),
        }],
        notify_allowed_apps: BTreeMap::from([(
            "R3CR5678EXT".to_string(),
            vec!["org.example.chat".to_string()],
        )]),
        app_favorites: BTreeMap::from([(
            "R3CR5678EXT".to_string(),
            vec!["org.example.notes".to_string()],
        )]),
        notifications_enabled: Some(true),
        notification_replies_enabled: Some(false),
        trackpad_gestures_enabled: Some(true),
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
        schema_version: PROFILE_SCHEMA_VERSION,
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
        ..GlobalPrefs::default()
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
            hardware_serial: None,
        }],
        ..GlobalPrefs::default()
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
                    hardware_serial: None,
                }],
                ..GlobalPrefs::default()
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

#[test]
fn contract_replay_v1_to_v2_upgrade_and_v1_subset_backward_read() {
    #[derive(Deserialize)]
    struct V1GlobalSubset {
        keep_running_in_tray: Option<bool>,
        last_wifi_adb_endpoint: Option<String>,
        saved_wifi_endpoints: Vec<V1EndpointSubset>,
    }
    #[derive(Deserialize)]
    struct V1EndpointSubset {
        alias: String,
        endpoint: String,
    }
    #[derive(Deserialize)]
    struct V1FileSubset {
        schema_version: u32,
        global: V1GlobalSubset,
        profiles: BTreeMap<String, DeviceProfile>,
    }

    let path = std::env::temp_dir().join(format!(
        "amirror_profile_v1_to_v2_{}.json",
        std::process::id()
    ));
    let _ = fs::remove_file(&path);
    let v1_json = r#"{
  "schema_version": 1,
  "global": {
    "keep_running_in_tray": false,
    "last_wifi_adb_endpoint": "192.0.2.10:5555",
    "saved_wifi_endpoints": [{ "alias": "Old", "endpoint": "192.0.2.10:5555" }]
  },
  "profiles": {
    "R3CROLD01": { "mirror_fps": 90 }
  }
}"#;
    fs::write(&path, v1_json).expect("write v1");

    let mut store = ProfileStore::open(&path).expect("open v1");
    assert_eq!(store.schema_version(), PROFILE_SCHEMA_VERSION_V1);

    let legacy_global = GlobalPrefs {
        keep_running_in_tray: Some(true), // must NOT clobber existing false
        last_wifi_adb_endpoint: Some("192.0.2.99:5555".to_string()), // must NOT clobber existing
        saved_wifi_endpoints: vec![
            SavedWifiEndpoint {
                alias: "Duplicate".to_string(),
                endpoint: "192.0.2.10:5555".to_string(),
                hardware_serial: Some("IGNORED".to_string()),
            },
            SavedWifiEndpoint {
                alias: "New".to_string(),
                endpoint: "192.0.2.20:5555".to_string(),
                hardware_serial: Some("R3CRNEW02".to_string()),
            },
        ],
        notify_allowed_apps: BTreeMap::from([(
            "R3CROLD01".to_string(),
            vec!["org.example.msg".to_string()],
        )]),
        app_favorites: BTreeMap::from([(
            "R3CROLD01".to_string(),
            vec!["org.example.cam".to_string()],
        )]),
        notifications_enabled: Some(true),
        notification_replies_enabled: Some(true),
        trackpad_gestures_enabled: Some(false),
    };
    let legacy_profiles = BTreeMap::from([
        (
            "R3CROLD01".to_string(),
            DeviceProfile {
                mirror_fps: 30, // must NOT clobber existing 90
                ..DeviceProfile::default()
            },
        ),
        (
            "192.0.2.50:5555".to_string(), // invalid transient serial -> rejected
            DeviceProfile::default(),
        ),
        (
            "R3CRNEW02".to_string(),
            DeviceProfile {
                mirror_video_codec: Some("h265".to_string()),
                ..DeviceProfile::default()
            },
        ),
    ]);
    let legacy_linux = serde_json::json!({
        ":global": {
            "keep_running_in_tray": true,
            "last_wifi_adb_endpoint": "192.0.2.88:5555"
        },
        "R3CROLD01": { "direct_hid_mode": true },
        "R3CRLIN03": { "direct_hid_mode": false },
        "192.0.2.77:5555": { "direct_hid_mode": true }
    });

    let report = store
        .migrate_legacy(Some(legacy_global.clone()), legacy_profiles.clone(), Some(&legacy_linux))
        .expect("migrate legacy");
    assert_eq!(report.schema_version, PROFILE_SCHEMA_VERSION);
    assert!(report.global_merged);
    assert_eq!(report.migrated_profiles, 3); // R3CRNEW02 + R3CROLD01.hid + R3CRLIN03
    assert_eq!(report.skipped_profiles, 1); // duplicate R3CROLD01 profile
    assert_eq!(report.rejected_profiles, 2); // two ip:port keys

    // Existing Core values win on conflict.
    assert_eq!(report.global.keep_running_in_tray, Some(false));
    assert_eq!(report.global.last_wifi_adb_endpoint.as_deref(), Some("192.0.2.10:5555"));
    assert_eq!(report.global.saved_wifi_endpoints.len(), 2);
    assert_eq!(report.global.saved_wifi_endpoints[0].alias, "Old");
    assert_eq!(report.global.saved_wifi_endpoints[0].hardware_serial.as_deref(), Some("IGNORED"));
    assert_eq!(report.global.saved_wifi_endpoints[1].alias, "New");
    assert_eq!(report.global.notifications_enabled, Some(true));
    assert_eq!(report.global.notification_replies_enabled, Some(true));
    assert_eq!(report.global.trackpad_gestures_enabled, Some(false));
    assert_eq!(
        report.global.notify_allowed_apps.get("R3CROLD01").map(Vec::as_slice),
        Some(&["org.example.msg".to_string()][..])
    );
    assert_eq!(
        report.global.app_favorites.get("R3CROLD01").map(Vec::as_slice),
        Some(&["org.example.cam".to_string()][..])
    );
    assert_eq!(store.get("R3CROLD01").expect("old").mirror_fps, 90);
    assert_eq!(store.get("R3CROLD01").expect("old").mirror_direct_hid_mode, Some(true));
    assert_eq!(
        store.get("R3CRNEW02").expect("new").mirror_video_codec.as_deref(),
        Some("h265")
    );
    assert_eq!(store.get("R3CRLIN03").expect("lin").mirror_direct_hid_mode, Some(false));

    // Re-running migration with the FULL original input is idempotent (no new writes/merges).
    let before_bytes = fs::read(&path).expect("read bytes before replay");
    let before_mtime = fs::metadata(&path).expect("stat before").modified().ok();
    let second = store
        .migrate_legacy(Some(legacy_global), legacy_profiles, Some(&legacy_linux))
        .expect("idempotent migrate");
    assert!(!second.global_merged);
    assert_eq!(second.migrated_profiles, 0);
    assert_eq!(fs::read(&path).expect("read bytes after replay"), before_bytes);
    assert_eq!(fs::metadata(&path).expect("stat after").modified().ok(), before_mtime);

    // Existing backfilled hardware_serial must NOT be overwritten by a subsequent migration.
    let overwrite_global = GlobalPrefs {
        saved_wifi_endpoints: vec![SavedWifiEndpoint {
            alias: "LegacyName".into(),
            endpoint: "192.0.2.10:5555".into(),
            hardware_serial: Some("R3CROLDHW".into()),
        }],
        ..Default::default()
    };
    let bf = store.migrate_legacy(Some(overwrite_global), BTreeMap::new(), None).expect("no overwrite");
    assert!(!bf.global_merged);
    assert_eq!(bf.global.saved_wifi_endpoints[0].alias, "Old");
    assert_eq!(bf.global.saved_wifi_endpoints[0].hardware_serial.as_deref(), Some("IGNORED"));

    // Delete via update_atomic_ext removes persisted record cleanly.
    let _ = store.update_atomic_ext(None, None, Some("R3CRLIN03")).expect("delete lin");
    assert!(!store.snapshot().expect("snap").1.contains_key("R3CRLIN03"));

    // v2 JSON on disk stays readable by an older v1-subset reader.
    let disk_text = fs::read_to_string(&path).expect("read v2 disk");
    let v1_read: V1FileSubset = serde_json::from_str(&disk_text).expect("v1 subset parse");
    assert_eq!(v1_read.schema_version, PROFILE_SCHEMA_VERSION);
    assert_eq!(v1_read.global.keep_running_in_tray, Some(false));
    assert_eq!(v1_read.global.last_wifi_adb_endpoint.as_deref(), Some("192.0.2.10:5555"));
    assert_eq!(v1_read.global.saved_wifi_endpoints.len(), 2);
    assert_eq!(v1_read.global.saved_wifi_endpoints[0].alias, "Old");
    assert_eq!(v1_read.global.saved_wifi_endpoints[0].endpoint, "192.0.2.10:5555");
    assert_eq!(v1_read.profiles["R3CROLD01"].mirror_fps, 90);
    let _ = fs::remove_file(&path);
}

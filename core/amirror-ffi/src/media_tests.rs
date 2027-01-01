use super::*;

pub(crate) fn insert_dummy_session_for_test_with_addr(
    session_id: u64,
    recording: RecordingSlot,
    stream_cache: Arc<Mutex<StreamCache>>,
    addr: std::net::SocketAddr,
) {
    let adb = Arc::new(AdbClient::new().expect("adb client"));
    let _guard = adb.runtime().enter();
    let client = adb
        .runtime()
        .block_on(tokio::net::TcpStream::connect(addr))
        .expect("connect");
    let (writer, _) = split_control_stream(client);
    let (token, _) = begin_session_token(session_id).expect("token");
    active_sessions().lock().unwrap().insert(
        session_id,
        ActiveSession {
            token,
            writer: Some(writer),
            scid: 1,
            bg_id: 0,
            adb_path: PathBuf::from("/usr/bin/true"),
            port: 5037,
            serial: "TEST".to_string(),
            remote_jar_path: String::new(),
            adb,
            live_scids: live_scids().clone(),
            tasks: Vec::new(),
            recording,
            stream_cache,
            keyboard_fsm: Arc::new(Mutex::new(KeyboardModeFsm::from_cached(UHID_CACHE_UNKNOWN))),
            clip_sync: Arc::new((Mutex::new(ClipboardSyncState::default()), Condvar::new())),
            flex_resize_gen: Arc::new(AtomicU64::new(0)),
            decoded_frames: Arc::new(AtomicU64::new(0)),
        },
    );
}

pub(crate) fn insert_dummy_session_for_test(
    session_id: u64,
    recording: RecordingSlot,
    stream_cache: Arc<Mutex<StreamCache>>,
) {
    let adb = Arc::new(AdbClient::new().expect("adb client"));
    let _guard = adb.runtime().enter();
    let client_listener = adb
        .runtime()
        .block_on(TcpListener::bind("127.0.0.1:0"))
        .expect("bind");
    let caddr = client_listener.local_addr().expect("addr");
    let client = adb
        .runtime()
        .block_on(tokio::net::TcpStream::connect(caddr))
        .expect("connect");
    let (writer, _) = split_control_stream(client);
    let (token, _) = begin_session_token(session_id).expect("token");
    active_sessions().lock().unwrap().insert(
        session_id,
        ActiveSession {
            token,
            writer: Some(writer),
            scid: 1,
            bg_id: 0,
            adb_path: PathBuf::from("/usr/bin/true"),
            port: 5037,
            serial: "TEST".to_string(),
            remote_jar_path: String::new(),
            adb,
            live_scids: live_scids().clone(),
            tasks: Vec::new(),
            recording,
            stream_cache,
            keyboard_fsm: Arc::new(Mutex::new(KeyboardModeFsm::from_cached(UHID_CACHE_UNKNOWN))),
            clip_sync: Arc::new((Mutex::new(ClipboardSyncState::default()), Condvar::new())),
            flex_resize_gen: Arc::new(AtomicU64::new(0)),
            decoded_frames: Arc::new(AtomicU64::new(0)),
        },
    );
}

pub(crate) fn remove_dummy_session_for_test(session_id: u64) {
    cancel_session_token(session_id);
    active_sessions().lock().unwrap().remove(&session_id);
}

#[test]
fn concurrent_start_and_release_never_publishes_orphan() {
    let sid = 880_010u64;
    let (token, flag) = begin_session_token(sid).expect("begin");
    assert!(is_token_live(sid, token));
    mark_session_released(sid);
    cancel_session_token(sid); // Must NEVER erase released tombstone!
    assert!(flag.load(Ordering::Acquire));
    assert!(!is_token_live(sid, token));
    let cfg = br#"{"adb_path":"/usr/bin/true","serial":"T","server_jar_path":"/nope"}"#;
    let rc = unsafe { amirror_session_start(sid, cfg.as_ptr(), cfg.len()) };
    assert_eq!(rc, ERR_NOT_FOUND);
    assert!(active_sessions().lock().unwrap().get(&sid).is_none());
}

#[test]
fn close_during_connect_cancels_before_publishing_session() {
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let listener = rt.block_on(TcpListener::bind("127.0.0.1:0")).expect("bind");
    let (_token, flag) = begin_session_token(880_002).expect("begin");
    let f_cancel = Arc::clone(&flag);
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(50));
        cancel_session_token(880_002);
    });
    let _guard = rt.enter();
    let res = accept_cancellable(&listener, Duration::from_secs(5), &f_cancel);
    assert!(matches!(res, Err(Ok(()))), "expected immediate cancellation");
    assert!(flag.load(Ordering::Acquire));
    assert!(active_sessions().lock().unwrap().get(&880_002).is_none());
}

#[test]
fn stale_pending_reconnect_cancelled_on_stop() {
    let sid = 880_003u64;
    let (_token, flag) = begin_session_token(sid).expect("begin");
    let f2 = Arc::clone(&flag);
    let start = Instant::now();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(50));
        stop_session_internal(sid);
    });
    let completed = sleep_cancellable(15, &f2);
    assert!(!completed);
    assert!(start.elapsed() < Duration::from_secs(2));
}

#[test]
fn healthy_601s_session_resets_reconnect_deadline_window() {
    let t0 = Instant::now();
    let t_601 = t0 + Duration::from_secs(601);
    let (_, _, _, retry_unhealthy) = next_reconnect_state(false, 4, t0, t_601, false);
    assert!(!retry_unhealthy);
    let (next_attempts, next_started, delay, retry_healthy) =
        next_reconnect_state(true, 4, t0, t_601, false);
    assert!(retry_healthy);
    assert_eq!(next_attempts, 1);
    assert_eq!(delay, 1);
    assert_eq!(next_started, t_601);
}

#[test]
fn reconnect_deadline_checked_before_start_after_sleep() {
    let started_at = Instant::now();
    let before_sleep = started_at + Duration::from_secs(595);
    let (_, _, delay, should_retry) =
        next_reconnect_state(false, 4, started_at, before_sleep, false);
    assert!(should_retry);
    assert_eq!(delay, 15);
    assert!(!should_start_reconnect_attempt(
        started_at,
        before_sleep + Duration::from_secs(delay),
    ));
    assert!(should_start_reconnect_attempt(
        started_at,
        started_at + Duration::from_secs(599),
    ));
}

#[test]
fn audio_ring_cleared_on_session_stop_and_start() {
    let sid = 880_004u64;
    let (slot_idx, ring) = claim_rt_audio_slot(sid).expect("slot");
    ring.write_interleaved(&[0.5, -0.5, 0.25, -0.25]);
    assert_eq!(ring.available_samples(), 4);
    stop_session_internal(sid);
    assert_eq!(ring.available_samples(), 0);
    ring.write_interleaved(&[0.75, -0.75]);
    assert_eq!(ring.available_samples(), 2);
    let _ = begin_session_token(sid);
    assert_eq!(ring.available_samples(), 0);
    release_rt_audio_slot(slot_idx, sid);
}

#[test]
fn session_start_config_deserializes_audio_source_and_dup_defaults() {
    let minimal = r#"{"adb_path":"/usr/bin/adb","serial":"S1","server_jar_path":"/tmp/s.jar"}"#;
    let cfg_min: SessionStartConfig = serde_json::from_str(minimal).expect("minimal");
    assert!(cfg_min.audio_source.is_none());
    assert!(!cfg_min.audio_dup);

    let full = r#"{"adb_path":"/usr/bin/adb","serial":"S1","server_jar_path":"/tmp/s.jar","audio_enabled":true,"audio_source":"playback","audio_dup":true}"#;
    let cfg_full: SessionStartConfig = serde_json::from_str(full).expect("full");
    assert_eq!(cfg_full.audio_source.as_deref(), Some("playback"));
    assert!(cfg_full.audio_dup);
    assert!(cfg_min.video_source.is_none());
    assert!(!cfg_min.camera_torch);

    let cam_json = r#"{"adb_path":"/usr/bin/adb","serial":"PIXEL","server_jar_path":"/tmp/s.jar","video_source":"camera","camera_facing":"back","camera_size":"1280x720","camera_fps":30,"camera_torch":true,"camera_zoom":1.5}"#;
    let cfg_cam: SessionStartConfig = serde_json::from_str(cam_json).expect("cam");
    assert_eq!(cfg_cam.video_source.as_deref(), Some("camera"));
    assert_eq!(cfg_cam.camera_facing.as_deref(), Some("back"));
    assert_eq!(cfg_cam.camera_size.as_deref(), Some("1280x720"));
    assert_eq!(cfg_cam.camera_fps, Some(30));
    assert!(cfg_cam.camera_torch);
    assert_eq!(cfg_cam.camera_zoom, Some(1.5));

    assert_eq!(effective_adb_push_timeout(cfg_min.adb_push_timeout_ms), Duration::from_secs(20));
    assert_eq!(effective_adb_push_timeout(Some(1_000)), Duration::from_secs(5));
    assert_eq!(effective_adb_push_timeout(Some(45_000)), Duration::from_secs(45));
    assert_eq!(effective_adb_push_timeout(Some(500_000)), Duration::from_secs(120));
    let push_json = r#"{"adb_path":"/usr/bin/adb","serial":"S1","server_jar_path":"/tmp/s.jar","adb_push_timeout_ms":45000}"#;
    let cfg_push: SessionStartConfig = serde_json::from_str(push_json).expect("push timeout");
    assert_eq!(cfg_push.adb_push_timeout_ms, Some(45_000));
}

#[cfg(unix)]
#[test]
fn stop_session_kills_remote_scrcpy_before_removing_reverse() {
    use std::os::unix::fs::PermissionsExt;

    let sid = 880_099u64;
    let scid = 0x414D_0077u32;
    let dir = std::env::temp_dir().join(format!("amirror-stop-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let log_path = dir.join("adb.log");
    let adb_sh = dir.join("fake-adb.sh");
    std::fs::write(
        &adb_sh,
        format!(
            "#!/bin/sh\necho \"$*\" >> \"{}\"\n",
            log_path.display()
        ),
    )
    .unwrap();
    let mut perms = std::fs::metadata(&adb_sh).unwrap().permissions();
    perms.set_mode(0o755);
    std::fs::set_permissions(&adb_sh, perms).unwrap();

    let adb = Arc::new(AdbClient::new().expect("adb client"));
    // Include a live spawned task so teardown exercises the abort+timeout drain path off-reactor.
    let dummy_task = adb.runtime().spawn(std::future::pending::<()>());
    let (token, _) = begin_session_token(sid).expect("token");
    active_sessions().lock().unwrap().insert(
        sid,
        ActiveSession {
            token,
            writer: None,
            scid,
            bg_id: 0,
            adb_path: adb_sh,
            port: 5037,
            serial: "192.0.2.10:5555".to_string(),
            remote_jar_path: "/data/local/tmp/amirror-scrcpy-414d0077.jar".to_string(),
            adb,
            live_scids: live_scids().clone(),
            tasks: vec![dummy_task],
            recording: new_recording_slot(),
            stream_cache: Arc::new(Mutex::new(StreamCache::new(StreamCodec::H264, 60))),
            keyboard_fsm: Arc::new(Mutex::new(KeyboardModeFsm::from_cached(UHID_CACHE_UNKNOWN))),
            clip_sync: Arc::new((Mutex::new(ClipboardSyncState::default()), Condvar::new())),
            flex_resize_gen: Arc::new(AtomicU64::new(0)),
            decoded_frames: Arc::new(AtomicU64::new(0)),
        },
    );

    assert_eq!(stop_session_internal(sid), OK);
    let logged = std::fs::read_to_string(&log_path).expect("log");
    let lines: Vec<&str> = logged.lines().collect();
    let kill_idx = lines
        .iter()
        .position(|l| l.contains("scid=414d0077' '") && l.contains("kill -TERM"))
        .expect("remote kill script invoked");
    let rev_idx = lines
        .iter()
        .position(|l| l.contains("reverse --remove localabstract:scrcpy_414d0077"))
        .expect("reverse removed");
    assert!(
        kill_idx < rev_idx,
        "remote scrcpy kill must precede reverse --remove: {lines:#?}"
    );
    let _ = std::fs::remove_dir_all(&dir);
}

fn wait_all_registry_locks_free(timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    loop {
        let free = active_sessions().try_lock().is_ok()
            && pending_finalizations().try_lock().is_ok()
            && cancel_flags().try_lock().is_ok();
        if free {
            return true;
        }
        if Instant::now() >= deadline {
            return false;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
}

#[test]
fn stop_and_release_wait_for_pending_finalization_outside_registry_locks() {
    // 1. `stop_session_internal` after video EOF removed ActiveSession.
    let sid_stop = 881_101u64;
    let rec1 = new_recording_slot();
    let cache1 = Arc::new(Mutex::new(StreamCache::new(StreamCodec::H264, 60)));
    insert_dummy_session_for_test(sid_stop, rec1, cache1);
    let token1 = active_sessions().lock().unwrap().get(&sid_stop).unwrap().token;
    let (_sess1, guard1) = take_session_for_teardown(sid_stop, token1).expect("taken");
    let guard1 = guard1.expect("guard1");
    assert!(active_sessions().lock().unwrap().get(&sid_stop).is_none());
    assert!(pending_finalizations().lock().unwrap().contains_key(&sid_stop));

    let stop_done = Arc::new(AtomicBool::new(false));
    let stop_done_bg = Arc::clone(&stop_done);
    let stop_thread = std::thread::spawn(move || {
        let rc = stop_session_internal(sid_stop);
        stop_done_bg.store(true, Ordering::Release);
        rc
    });
    let wait_deadline = Instant::now() + Duration::from_secs(2);
    while guard1.waiter_count() == 0 && Instant::now() < wait_deadline {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert!(guard1.waiter_count() >= 1, "stop must attach as a waiter on pending finalization");
    std::thread::sleep(Duration::from_millis(30));
    assert!(!stop_done.load(Ordering::Acquire), "stop must remain blocked until finalization completes");
    assert!(
        wait_all_registry_locks_free(Duration::from_millis(500)),
        "stop must not hold registry locks while waiting"
    );
    assert!(!stop_done.load(Ordering::Acquire), "stop must still wait before guard finishes");
    guard1.finish();
    assert_eq!(stop_thread.join().unwrap(), OK);
    assert!(stop_done.load(Ordering::Acquire));
    assert!(!pending_finalizations().lock().unwrap().contains_key(&sid_stop));

    // 2. `amirror_session_release` after video EOF removed ActiveSession.
    let sid_rel = 881_102u64;
    let rec2 = new_recording_slot();
    let cache2 = Arc::new(Mutex::new(StreamCache::new(StreamCodec::H264, 60)));
    insert_dummy_session_for_test(sid_rel, rec2, cache2);
    let token2 = active_sessions().lock().unwrap().get(&sid_rel).unwrap().token;
    let (_sess2, guard2) = take_session_for_teardown(sid_rel, token2).expect("taken");
    let guard2 = guard2.expect("guard2");
    let rel_done = Arc::new(AtomicBool::new(false));
    let rel_done_bg = Arc::clone(&rel_done);
    let rel_thread = std::thread::spawn(move || {
        let rc = amirror_session_release(sid_rel);
        rel_done_bg.store(true, Ordering::Release);
        rc
    });
    let wait_deadline = Instant::now() + Duration::from_secs(2);
    while guard2.waiter_count() == 0 && Instant::now() < wait_deadline {
        std::thread::sleep(Duration::from_millis(2));
    }
    assert!(guard2.waiter_count() >= 1, "release must attach as a waiter on pending finalization");
    std::thread::sleep(Duration::from_millis(30));
    assert!(!rel_done.load(Ordering::Acquire), "release must remain blocked until finalization completes");
    assert!(
        wait_all_registry_locks_free(Duration::from_millis(500)),
        "release must not hold registry locks while waiting"
    );
    assert!(!rel_done.load(Ordering::Acquire), "release must still wait before guard finishes");
    guard2.finish();
    assert_eq!(rel_thread.join().unwrap(), OK);
    assert!(rel_done.load(Ordering::Acquire));
    assert!(!pending_finalizations().lock().unwrap().contains_key(&sid_rel));

    // 3. Guard drop on panic unwind notifies waiters immediately and cleans up the map entry.
    let sid_panic = 881_103u64;
    let rec3 = new_recording_slot();
    let cache3 = Arc::new(Mutex::new(StreamCache::new(StreamCodec::H264, 60)));
    insert_dummy_session_for_test(sid_panic, rec3, cache3);
    let token3 = active_sessions().lock().unwrap().get(&sid_panic).unwrap().token;
    let (_sess3, guard3) = take_session_for_teardown(sid_panic, token3).expect("taken");
    let start = Instant::now();
    let worker3 = std::thread::spawn(move || {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            let _g = guard3.expect("guard3");
            std::thread::sleep(Duration::from_millis(50));
            panic!("simulated finalizer panic");
        }));
    });
    assert_eq!(stop_session_internal(sid_panic), OK);
    assert!(
        start.elapsed() < Duration::from_secs(2),
        "guard drop on panic unwind must notify waiters immediately without timeout"
    );
    worker3.join().unwrap();
    assert!(!pending_finalizations().lock().unwrap().contains_key(&sid_panic));
}

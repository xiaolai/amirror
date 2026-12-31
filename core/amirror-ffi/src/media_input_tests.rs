use super::*;
use amirror_scrcpy::split_control_stream;
use tokio::net::TcpListener;

/// Test helper routing `DEVICE_MSG_TYPE_CLIPBOARD` with default metadata.
fn handle_incoming_clipboard(clip_sync: &ClipboardSync, text: &str) -> bool {
    handle_incoming_clipboard_with_meta(clip_sync, text, "active-session", &[], None, false)
}

#[test]
fn touch_event_encodes_pointer_id_mouse_and_primary_buttons() {
    let make_evt = |action: u32| AmirrorInputEvent {
        session_id: 1,
        kind: AMIRROR_INPUT_TOUCH,
        action,
        arg0: 1080,
        arg1: 2400,
        x: 0.5,
        y: 0.25,
        data: std::ptr::null(),
        len: 0,
    };

    let down = build_touch_frame(&make_evt(0));
    assert_eq!(down[0], 2);
    assert_eq!(down[1], 0);
    assert_eq!(u64::from_be_bytes(down[2..10].try_into().unwrap()), u64::MAX);
    assert_eq!(u32::from_be_bytes(down[24..28].try_into().unwrap()), 1);
    assert_eq!(u32::from_be_bytes(down[28..32].try_into().unwrap()), 1);

    let mv = build_touch_frame(&make_evt(2));
    assert_eq!(mv[1], 2);
    assert_eq!(u64::from_be_bytes(mv[2..10].try_into().unwrap()), u64::MAX);
    assert_eq!(u32::from_be_bytes(mv[24..28].try_into().unwrap()), 0);
    assert_eq!(u32::from_be_bytes(mv[28..32].try_into().unwrap()), 1);

    let up = build_touch_frame(&make_evt(1));
    assert_eq!(up[1], 1);
    assert_eq!(u64::from_be_bytes(up[2..10].try_into().unwrap()), u64::MAX);
    assert_eq!(u32::from_be_bytes(up[24..28].try_into().unwrap()), 1);
    assert_eq!(u32::from_be_bytes(up[28..32].try_into().unwrap()), 0);
}

#[test]
fn touch_frame_clamps_edges_to_valid_bounds() {
    let make_evt = |x: f64, y: f64, w: i32, h: i32| AmirrorInputEvent {
        session_id: 1,
        kind: AMIRROR_INPUT_TOUCH,
        action: 0,
        arg0: w,
        arg1: h,
        x,
        y,
        data: std::ptr::null(),
        len: 0,
    };

    let bottom_right = build_touch_frame(&make_evt(1.0, 1.0, 854, 1920));
    assert_eq!(i32::from_be_bytes(bottom_right[10..14].try_into().unwrap()), 853);
    assert_eq!(i32::from_be_bytes(bottom_right[14..18].try_into().unwrap()), 1919);
    assert_eq!(u16::from_be_bytes(bottom_right[18..20].try_into().unwrap()), 854);
    assert_eq!(u16::from_be_bytes(bottom_right[20..22].try_into().unwrap()), 1920);

    let top_left = build_touch_frame(&make_evt(0.0, 0.0, 854, 1920));
    assert_eq!(i32::from_be_bytes(top_left[10..14].try_into().unwrap()), 0);
    assert_eq!(i32::from_be_bytes(top_left[14..18].try_into().unwrap()), 0);

    let out_of_range = build_touch_frame(&make_evt(-0.25, 1.75, 1080, 2400));
    assert_eq!(i32::from_be_bytes(out_of_range[10..14].try_into().unwrap()), 0);
    assert_eq!(i32::from_be_bytes(out_of_range[14..18].try_into().unwrap()), 2399);

    let zero_size = build_touch_frame(&make_evt(1.0, 1.0, 0, 0));
    assert_eq!(i32::from_be_bytes(zero_size[10..14].try_into().unwrap()), 0);
    assert_eq!(i32::from_be_bytes(zero_size[14..18].try_into().unwrap()), 0);
    assert_eq!(u16::from_be_bytes(zero_size[18..20].try_into().unwrap()), 1);
    assert_eq!(u16::from_be_bytes(zero_size[20..22].try_into().unwrap()), 1);
}

#[test]
fn nav_display_actions_emit_down_then_up() {
    let back = build_nav_display_action_frames(0).expect("back");
    assert_eq!(back.len(), 2);
    assert_eq!(back[0][1], 0);
    assert_eq!(back[1][1], 1);

    let home = build_nav_display_action_frames(1).expect("home");
    assert_eq!(home.len(), 2);
    assert_eq!(home[0][1], 0);
    assert_eq!(home[1][1], 1);
    assert_eq!(u32::from_be_bytes(home[0][2..6].try_into().unwrap()), 3);

    let recents = build_nav_display_action_frames(2).expect("recents");
    assert_eq!(recents.len(), 2);
    assert_eq!(recents[0][1], 0);
    assert_eq!(recents[1][1], 1);
    assert_eq!(u32::from_be_bytes(recents[0][2..6].try_into().unwrap()), 187);
}

#[test]
fn touch_event_explicit_pointer_id_preserves_abi_v1_and_finger_semantics() {
    let pid_bytes = 2u64.to_le_bytes();
    let down_evt = AmirrorInputEvent {
        session_id: 1,
        kind: AMIRROR_INPUT_TOUCH,
        action: 0,
        arg0: 1080,
        arg1: 2400,
        x: 0.4,
        y: 0.5,
        data: pid_bytes.as_ptr(),
        len: pid_bytes.len(),
    };
    let parsed = unsafe { parse_touch_pointer_id(&down_evt) }.expect("valid 8B pointer_id");
    assert_eq!(parsed, Some(2));
    let down = build_touch_frame_with_pointer(&down_evt, parsed);
    assert_eq!(down[0], 2);
    assert_eq!(down[1], 0);
    assert_eq!(u64::from_be_bytes(down[2..10].try_into().unwrap()), 2);
    assert_eq!(u16::from_be_bytes(down[22..24].try_into().unwrap()), u16::MAX);
    assert_eq!(u32::from_be_bytes(down[24..28].try_into().unwrap()), 0);
    assert_eq!(u32::from_be_bytes(down[28..32].try_into().unwrap()), 0);

    let mut up_evt = down_evt;
    up_evt.action = 1;
    let up = build_touch_frame_with_pointer(&up_evt, Some(1));
    assert_eq!(u64::from_be_bytes(up[2..10].try_into().unwrap()), 1);
    assert_eq!(u16::from_be_bytes(up[22..24].try_into().unwrap()), 0);
    assert_eq!(u32::from_be_bytes(up[24..28].try_into().unwrap()), 0);
    assert_eq!(u32::from_be_bytes(up[28..32].try_into().unwrap()), 0);

    let bad_len = AmirrorInputEvent {
        session_id: 1,
        kind: AMIRROR_INPUT_TOUCH,
        action: 0,
        arg0: 1080,
        arg1: 2400,
        x: 0.5,
        y: 0.5,
        data: pid_bytes.as_ptr(),
        len: 4,
    };
    assert_eq!(unsafe { parse_touch_pointer_id(&bad_len) }, Err(ERR_INVALID_ARG));
    let null_nonzero = AmirrorInputEvent {
        data: std::ptr::null(),
        len: 8,
        ..bad_len
    };
    assert_eq!(unsafe { parse_touch_pointer_id(&null_nonzero) }, Err(ERR_INVALID_ARG));
}

#[test]
fn display_action_6_encodes_resize_display_and_validates_bounds() {
    let ok_evt = AmirrorInputEvent {
        session_id: 1,
        kind: AMIRROR_INPUT_DISPLAY_ACTION,
        action: 6,
        arg0: 1080,
        arg1: 2400,
        x: 0.0,
        y: 0.0,
        data: std::ptr::null(),
        len: 0,
    };
    let frames = build_display_action_frames(&ok_evt).expect("resize");
    assert_eq!(frames, vec![vec![21, 0x04, 0x38, 0x09, 0x60]]);

    let zero_w = AmirrorInputEvent { arg0: 0, ..ok_evt };
    assert_eq!(build_display_action_frames(&zero_w), Err(ERR_INVALID_ARG));
    let huge_h = AmirrorInputEvent { arg1: 4097, ..ok_evt };
    assert_eq!(build_display_action_frames(&huge_h), Err(ERR_INVALID_ARG));

    let reset_evt = AmirrorInputEvent { action: 7, ..ok_evt };
    assert_eq!(build_display_action_frames(&reset_evt), Ok(vec![vec![17]]));
}

#[test]
fn schedule_post_resize_reset_coalesces_rapid_resizes_and_emits_opcode_17() {
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let _g = rt.enter();
    let listener = rt.block_on(TcpListener::bind("127.0.0.1:0")).expect("bind");
    let addr = listener.local_addr().expect("addr");
    let server = rt.spawn(async move {
        use tokio::io::AsyncReadExt;
        let (mut sock, _) = listener.accept().await.expect("accept");
        let mut buf = Vec::new();
        let mut first_byte_at: Option<Instant> = None;
        let mut chunk = [0u8; 16];
        loop {
            let n = sock.read(&mut chunk).await.expect("read");
            if n == 0 {
                break;
            }
            if first_byte_at.is_none() {
                first_byte_at = Some(Instant::now());
            }
            buf.extend_from_slice(&chunk[..n]);
        }
        (buf, first_byte_at)
    });
    let client = rt.block_on(tokio::net::TcpStream::connect(addr)).expect("conn");
    let (writer, _) = split_control_stream(client);
    let gen = Arc::new(AtomicU64::new(0));
    let delay = Duration::from_millis(80);
    let first_resize_at = Instant::now();
    schedule_post_resize_reset(rt.handle(), writer.clone(), Arc::clone(&gen), delay);
    rt.block_on(tokio::time::sleep(Duration::from_millis(50)));
    schedule_post_resize_reset(rt.handle(), writer.clone(), Arc::clone(&gen), delay);
    rt.block_on(tokio::time::sleep(Duration::from_millis(50)));
    let last_resize_at = Instant::now();
    schedule_post_resize_reset(rt.handle(), writer.clone(), Arc::clone(&gen), delay);
    rt.block_on(tokio::time::sleep(Duration::from_millis(160)));
    rt.block_on(writer.shutdown());
    let (received, first_byte_at) = rt.block_on(server).expect("server");
    assert_eq!(received, vec![17u8], "coalesced resizes must emit exactly one RESET_VIDEO");
    let arrived = first_byte_at.expect("RESET_VIDEO timestamp");
    assert!(
        arrived.duration_since(last_resize_at) >= Duration::from_millis(75),
        "trailing-edge reset must wait past last resize 80ms debounce (got {:?})",
        arrived.duration_since(last_resize_at)
    );
    assert!(
        arrived.duration_since(first_resize_at) >= Duration::from_millis(175),
        "reset must not fire on the first-event timer (got {:?})",
        arrived.duration_since(first_resize_at)
    );
}

#[test]
fn cjk_commit_waits_for_clipboard_snapshot_and_aborts_if_unavailable() {
    let rt = tokio::runtime::Runtime::new().expect("rt");
    let _g = rt.enter();
    let listener = rt.block_on(TcpListener::bind("127.0.0.1:0")).expect("bind");
    let addr = listener.local_addr().expect("addr");
    let server = rt.spawn(async move {
        let (mut sock, _) = listener.accept().await.expect("accept");
        use tokio::io::AsyncReadExt;
        let mut got = [0u8; 2];
        sock.read_exact(&mut got).await.expect("GET_CLIPBOARD");
        assert_eq!(got, [8, 0]);
        tokio::time::sleep(Duration::from_millis(400)).await;
    });
    let client = rt.block_on(tokio::net::TcpStream::connect(addr)).expect("connect");
    let (writer, _reader) = split_control_stream(client);
    let clip_sync: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::default()), Condvar::new()));
    assert!(matches!(
        fetch_or_reuse_batch_snapshot(&writer, &clip_sync, Duration::from_millis(60)),
        BatchSnapshot::EmptyOrUnavailable
    ));
    assert!(
        !handle_incoming_clipboard(&clip_sync, "late-internal-reply"),
        "late reply after timeout MUST NOT emit to Mac pasteboard"
    );

    // Full dispatch_text_commit_with path: empty/unreplied Android clipboard MUST still send
    // SET_CLIPBOARD(paste=true, "你好世界") and return OK (never abort with ERR_IO),
    // while still swallowing a late straggler reply and blocking PrivacyBlocked.
    let cjk_listener = rt.block_on(TcpListener::bind("127.0.0.1:0")).expect("cjk bind");
    let cjk_addr = cjk_listener.local_addr().expect("cjk addr");
    let cjk_server = rt.spawn(async move {
        let (mut sock, _) = cjk_listener.accept().await.expect("cjk accept");
        use tokio::io::AsyncReadExt;
        let mut get_clip = [0u8; 2];
        sock.read_exact(&mut get_clip).await.expect("GET_CLIPBOARD");
        assert_eq!(get_clip, [8, 0]);
        let mut msg_type = [0u8; 1];
        sock.read_exact(&mut msg_type).await.expect("SET_CLIPBOARD type");
        assert_eq!(msg_type[0], 9, "expected SC_CONTROL_MSG_TYPE_SET_CLIPBOARD");
        let mut seq_buf = [0u8; 8];
        sock.read_exact(&mut seq_buf).await.expect("seq");
        let mut paste_buf = [0u8; 1];
        sock.read_exact(&mut paste_buf).await.expect("paste");
        assert_eq!(paste_buf[0], 1, "paste flag MUST be true");
        let mut len_buf = [0u8; 4];
        sock.read_exact(&mut len_buf).await.expect("len");
        let text_len = u32::from_be_bytes(len_buf) as usize;
        let mut text_buf = vec![0u8; text_len];
        sock.read_exact(&mut text_buf).await.expect("text");
        String::from_utf8(text_buf).expect("utf8")
    });
    let cjk_client = rt.block_on(tokio::net::TcpStream::connect(cjk_addr)).expect("cjk connect");
    let (cjk_writer, _cjk_reader) = split_control_stream(cjk_client);
    let cjk_sync: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::new(false)), Condvar::new()));
    let cjk_adb = Arc::new(AdbClient::new().expect("adb client"));
    let rc_empty = dispatch_text_commit_with(
        999_001,
        "你好世界",
        &cjk_writer,
        &cjk_sync,
        &cjk_adb,
        Duration::from_millis(60),
    );
    assert_eq!(rc_empty, OK, "Chinese commit on empty clipboard MUST return OK");
    let pasted = rt.block_on(cjk_server).expect("cjk server");
    assert_eq!(pasted, "你好世界");
    assert_eq!(cjk_sync.0.lock().unwrap().timed_out_internal_snapshots, 1);
    assert!(cjk_sync.0.lock().unwrap().pending_restore.is_none());
    assert!(
        !handle_incoming_clipboard(&cjk_sync, "late-cjk-straggler"),
        "late straggler reply after empty-clipboard commit MUST be swallowed"
    );
    // PrivacyBlocked (screen locked) MUST still return ERR_IO without sending SET_CLIPBOARD.
    cjk_sync.0.lock().unwrap().is_screen_locked = true;
    let rc_locked = dispatch_text_commit_with(
        999_001,
        "你好世界",
        &cjk_writer,
        &cjk_sync,
        &cjk_adb,
        Duration::from_millis(60),
    );
    assert_eq!(rc_locked, ERR_IO, "PrivacyBlocked commit MUST fail closed with ERR_IO");
    rt.block_on(cjk_writer.shutdown());

    let sync2: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::default()), Condvar::new()));
    let sync_reply = Arc::clone(&sync2);
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(25));
        assert!(!handle_incoming_clipboard(&sync_reply, "orig-A"));
    });
    let BatchSnapshot::Captured { prior: txt_1, gen: gen_1, batch_id: bid_1, .. } =
        fetch_or_reuse_batch_snapshot(&writer, &sync2, Duration::from_millis(250))
    else {
        panic!("expected fresh A");
    };
    std::thread::sleep(Duration::from_millis(100));
    let BatchSnapshot::Captured { prior: txt_2, gen: gen_2, batch_id: bid_2, prev_snap: prev_2 } =
        fetch_or_reuse_batch_snapshot(&writer, &sync2, Duration::from_millis(250))
    else {
        panic!("expected reused A extended TTL");
    };
    std::thread::sleep(Duration::from_millis(100));
    let BatchSnapshot::Captured { prior: txt_3, gen: gen_3_chain, batch_id: bid_3_chain, .. } =
        fetch_or_reuse_batch_snapshot(&writer, &sync2, Duration::from_millis(250))
    else {
        panic!("expected chained 0/100/200ms burst to preserve orig-A");
    };
    assert_eq!(txt_1, "orig-A");
    assert_eq!(txt_2, "orig-A");
    assert_eq!(txt_3, "orig-A");
    assert_eq!(gen_1, gen_2);
    assert_eq!(gen_2, gen_3_chain);
    assert!(bid_2 > bid_1 && bid_3_chain > bid_2);
    assert!(prev_2.1 == bid_1);
    assert!(!should_execute_batch_restore(&sync2, gen_1, bid_1));
    assert!(should_execute_batch_restore(&sync2, gen_3_chain, bid_3_chain));

    let auto_sync: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::new(true)), Condvar::new()));
    assert!(
        matches!(
            fetch_or_reuse_batch_snapshot(&writer, &auto_sync, Duration::from_millis(40)),
            BatchSnapshot::EmptyOrUnavailable
        ),
        "autosync with unknown clipboard MUST yield EmptyOrUnavailable"
    );
    assert!(handle_incoming_clipboard(&auto_sync, "live-auto"));
    let BatchSnapshot::Captured { prior: auto_some, .. } =
        fetch_or_reuse_batch_snapshot(&writer, &auto_sync, Duration::from_millis(40))
    else {
        panic!("expected autosync to reuse last_known_clipboard");
    };
    assert_eq!(auto_some, "live-auto");

    let sync_reply2 = Arc::clone(&sync2);
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(25));
        assert!(!handle_incoming_clipboard(&sync_reply2, "orig-A2"));
    });
    let BatchSnapshot::Captured { gen: gen_3, batch_id: bid_3, .. } =
        fetch_or_reuse_batch_snapshot(&writer, &sync2, Duration::from_millis(250))
    else {
        panic!("expected fresh A2");
    };
    assert!(handle_incoming_clipboard(&sync2, "external-B"));
    assert!(!should_execute_batch_restore(&sync2, gen_3, bid_3));
    rt.block_on(writer.shutdown());
    server.abort();

    let listener = rt.block_on(TcpListener::bind("127.0.0.1:0")).expect("bind2");
    let addr = listener.local_addr().expect("addr2");
    let peer_task = rt.spawn(async move {
        use tokio::io::AsyncReadExt;
        let (mut sock, _) = listener.accept().await.expect("accept2");
        let mut got = Vec::new();
        sock.read_to_end(&mut got).await.expect("read_to_end");
        got
    });
    let client_sock = rt.block_on(tokio::net::TcpStream::connect(addr)).expect("conn2");
    let _enter = rt.enter();
    let (flush_writer, _fr) = split_control_stream(client_sock);
    drop(_enter);
    let flush_sync: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::new(false)), Condvar::new()));
    let expected = encode_set_clipboard(42, false, "restore-before-eof").expect("enc");
    {
        let mut g = flush_sync.0.lock().unwrap();
        g.active_paste_batch_id = 7;
        g.generation = 3;
        g.pending_restore = Some((3, 7, expected.clone()));
    }
    flush_pending_paste_restore(&flush_sync, &flush_writer, &rt);
    rt.block_on(flush_writer.shutdown());
    let received = rt.block_on(peer_task).expect("peer");
    assert_eq!(received, expected, "restore frame MUST reach TCP peer before EOF");
}

#[test]
fn expired_reply_swallowed_and_live_privacy_blocks_sensitive_and_locked() {
    let sync: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::new(false)), Condvar::new()));
    {
        let mut g = sync.0.lock().unwrap();
        g.timed_out_internal_snapshots = 1;
    }
    assert!(
        !handle_incoming_clipboard(&sync, "delayed-past-grace-secret"),
        "expired internal snapshot reply MUST be swallowed"
    );
    assert!(sync.0.lock().unwrap().last_known_clipboard.is_none());

    // Simulate privacy-blocked internal reply waking waiter immediately (never hangs until timeout).
    let rt = tokio::runtime::Runtime::new().expect("rt-priv");
    let _g = rt.enter();
    let l_priv = rt.block_on(TcpListener::bind("127.0.0.1:0")).expect("bind-priv");
    let addr_priv = l_priv.local_addr().unwrap();
    let srv_priv = rt.spawn(async move {
        let (_s, _) = l_priv.accept().await.unwrap();
        tokio::time::sleep(Duration::from_secs(2)).await;
    });
    let cli_priv = rt.block_on(tokio::net::TcpStream::connect(addr_priv)).unwrap();
    let (w_priv, _r_priv) = split_control_stream(cli_priv);
    let block_sync: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::new(false)), Condvar::new()));
    let bs_reply = Arc::clone(&block_sync);
    let j1 = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(20));
        assert!(!handle_incoming_clipboard_with_meta(
            &bs_reply, "secret", "dev1", &[], None, true
        ));
    });
    let t0 = Instant::now();
    assert!(matches!(
        fetch_or_reuse_batch_snapshot(&w_priv, &block_sync, Duration::from_secs(2)),
        BatchSnapshot::PrivacyBlocked
    ));
    j1.join().unwrap();
    assert!(t0.elapsed() < Duration::from_millis(500), "privacy-blocked reply MUST wake waiter promptly");

    // Lost reply A (real timeout) followed by active request B: B receives timely reply,
    // and any delayed straggler arriving later while idle is swallowed.
    let seq_sync: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::new(false)), Condvar::new()));
    assert!(matches!(
        fetch_or_reuse_batch_snapshot(&w_priv, &seq_sync, Duration::from_millis(40)),
        BatchSnapshot::EmptyOrUnavailable
    ));
    assert_eq!(seq_sync.0.lock().unwrap().timed_out_internal_snapshots, 1);
    let seq_reply = Arc::clone(&seq_sync);
    let j2 = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(20));
        assert!(!handle_incoming_clipboard(&seq_reply, "reply-for-B"));
    });
    let BatchSnapshot::Captured { prior: got_b, .. } =
        fetch_or_reuse_batch_snapshot(&w_priv, &seq_sync, Duration::from_millis(250))
    else {
        panic!("B MUST succeed even after A timed out");
    };
    j2.join().unwrap();
    assert_eq!(got_b, "reply-for-B");
    assert!(!handle_incoming_clipboard(&seq_sync, "late-straggler"));
    rt.block_on(w_priv.shutdown());
    srv_priv.abort();

    // Unsolicited clip while sync_mode == Off MUST NOT be forwarded to Mac pasteboard.
    assert!(!handle_incoming_clipboard(&sync, "unsolicited-when-off"));

    let live: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::new(true)), Condvar::new()));
    assert!(!handle_incoming_clipboard_with_meta(
        &live,
        "super-secret-password",
        "dev1",
        &["android.content.extra.IS_SENSITIVE".to_string()],
        None,
        true,
    ));
    assert!(live.0.lock().unwrap().last_known_clipboard.is_none());

    assert!(!handle_incoming_clipboard_with_meta(
        &live,
        "1p-secret",
        "dev1",
        &[],
        Some("com.agilebits.onepassword"),
        false,
    ));
    assert!(live.0.lock().unwrap().last_known_clipboard.is_none());

    live.0.lock().unwrap().is_screen_locked = true;
    assert!(!handle_incoming_clipboard_with_meta(
        &live, "locked-text", "dev1", &[], None, false
    ));
    assert!(live.0.lock().unwrap().last_known_clipboard.is_none());

    // A -> B -> A: origin-echo dedup updates last_known_clipboard & generation when no paste is pending.
    let aba: ClipboardSync =
        Arc::new((Mutex::new(ClipboardSyncState::new(true)), Condvar::new()));
    assert!(handle_incoming_clipboard_with_meta(&aba, "A", "dev1", &[], None, false));
    assert!(handle_incoming_clipboard_with_meta(&aba, "B", "dev1", &[], None, false));
    let gen_before_echo = aba.0.lock().unwrap().generation;
    aba.0.lock().unwrap().arbitrator.record_sent_to(&sha256_hex(b"A"), "dev1", now_epoch_ms());
    assert!(!handle_incoming_clipboard_with_meta(&aba, "A", "dev1", &[], None, false));
    {
        let g = aba.0.lock().unwrap();
        assert_eq!(g.last_known_clipboard.as_deref(), Some("A"));
        assert_eq!(g.generation, gen_before_echo.wrapping_add(1));
    }

    // Own-paste-restore: echo of our pasted temp text MUST NOT clobber cache/gen or cancel restore.
    {
        let mut g = aba.0.lock().unwrap();
        g.last_known_clipboard = Some("orig".to_string());
        g.generation = 10;
        g.active_paste_original = Some(("orig".to_string(), 10, Instant::now() + Duration::from_secs(5)));
        g.pending_restore = Some((10, 7, vec![1, 2, 3]));
        g.arbitrator.record_sent_to(&sha256_hex(b"temp-cjk"), "dev1", now_epoch_ms());
    }
    assert!(!handle_incoming_clipboard_with_meta(&aba, "temp-cjk", "dev1", &[], None, false));
    {
        let g = aba.0.lock().unwrap();
        assert_eq!(g.last_known_clipboard.as_deref(), Some("orig"));
        assert_eq!(g.generation, 10);
        assert!(g.pending_restore.is_some());
        assert!(g.active_paste_original.is_some());
    }
}

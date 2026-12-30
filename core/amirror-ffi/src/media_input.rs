//! Input event dispatch, nav key down+up, UHID/SDK keyboard mode query, screen power,
//! clipboard sync, and Unicode/CJK-safe text commit with bounded `GET_CLIPBOARD` wait.

use crate::media::{
    active_sessions, AMIRROR_INPUT_DISPLAY_ACTION, AMIRROR_INPUT_KEYCODE,
    AMIRROR_INPUT_SCROLL, AMIRROR_INPUT_TEXT_COMMIT, AMIRROR_INPUT_TOUCH, AMIRROR_INPUT_UHID,
    AMIRROR_STATUS_TEARDOWN_ERROR, ERR_INVALID_ARG, ERR_IO, ERR_NOT_FOUND, ERR_NULL_PTR,
    ERR_PANIC, ERR_RESOURCE_EXHAUSTED, OK,
};
use crate::media_callbacks::{emit_status, AmirrorInputEvent};
use amirror_adb::{AdbClient, AdbRequest};
use amirror_proto::keyboard::KB_MODE_SDK;
use amirror_proto::scrcpy_msg::{
    encode_back_or_screen_on, encode_collapse_panels, encode_expand_notification_panel,
    encode_get_clipboard, encode_inject_keycode, encode_inject_scroll, encode_inject_touch,
    encode_rotate_device, encode_set_clipboard, encode_set_display_power, encode_uhid_input,
    ScrcpyDeviceMessage, COPY_KEY_NONE, MAX_CLIPBOARD_BYTES,
};
use amirror_scrcpy::{
    encode_text_commit_frames, is_direct_inject_text_safe, run_device_msg_reader,
    split_control_stream, verify_file_sha256, ControlWriterHandle, ServerLaunchConfig,
    PINNED_SCRCPY_SERVER_SHA256,
};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;

const CLIPBOARD_RESTORE_DELAY: Duration = Duration::from_millis(150);
const CLIPBOARD_FETCH_TIMEOUT: Duration = Duration::from_millis(250);
static NEXT_CLIP_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Default)]
pub(crate) struct ClipboardSyncState {
    pub(crate) seq: u64,
    pub(crate) generation: u64,
    pub(crate) clipboard_autosync: bool,
    pub(crate) last_known_clipboard: Option<String>,
    pub(crate) awaiting_internal_snapshot: usize,
    pub(crate) timed_out_internal_snapshots: usize,
    pub(crate) explicit_get_pending: usize,
    pub(crate) pending_internal_reply: Option<String>,
    pub(crate) active_paste_original: Option<(String, u64, Instant)>,
    pub(crate) active_paste_batch_id: u64,
    pub(crate) pending_restore: Option<(u64, u64, Vec<u8>)>,
}

impl ClipboardSyncState {
    pub(crate) fn new(clipboard_autosync: bool) -> Self {
        Self {
            clipboard_autosync,
            ..Self::default()
        }
    }
}

pub(crate) type ClipboardSync = Arc<(Mutex<ClipboardSyncState>, Condvar)>;

/// Routes `DEVICE_MSG_TYPE_CLIPBOARD`; always updates `last_known_clipboard` (used under
/// `clipboard_autosync`, where scrcpy 5.0.1 ignores `GET_CLIPBOARD(COPY_KEY_NONE)`).
pub(crate) fn handle_incoming_clipboard(clip_sync: &ClipboardSync, text: &str) -> bool {
    let (mu, cv) = &**clip_sync;
    let Ok(mut g) = mu.lock() else {
        return true;
    };
    g.seq = g.seq.wrapping_add(1);
    g.last_known_clipboard = Some(text.to_string());
    if g.awaiting_internal_snapshot > 0 {
        g.awaiting_internal_snapshot -= 1;
        g.pending_internal_reply = Some(text.to_string());
        cv.notify_all();
        return false;
    }
    if g.timed_out_internal_snapshots > 0 {
        g.timed_out_internal_snapshots -= 1;
        return false;
    }
    if g.explicit_get_pending > 0 {
        g.explicit_get_pending -= 1;
        return true;
    }
    g.active_paste_original = None;
    g.pending_restore = None;
    g.generation = g.generation.wrapping_add(1);
    true
}

pub(crate) fn should_execute_batch_restore(
    clip_sync: &ClipboardSync,
    gen_before_paste: u64,
    batch_id: u64,
) -> bool {
    let (mu, _) = &**clip_sync;
    let Ok(mut g) = mu.lock() else {
        return false;
    };
    if g.active_paste_batch_id == batch_id && g.generation == gen_before_paste {
        g.active_paste_original = None;
        g.pending_restore = None;
        true
    } else {
        false
    }
}

/// Immediately sends any still-pending Unicode paste restore before closing the control socket.
pub(crate) fn flush_pending_paste_restore(
    clip_sync: &ClipboardSync,
    writer: &ControlWriterHandle,
    rt: &tokio::runtime::Runtime,
) {
    let frame = clip_sync.0.lock().ok().and_then(|mut g| {
        let (gen, bid, f) = g.pending_restore.take()?;
        if g.active_paste_batch_id == bid && g.generation == gen {
            g.active_paste_original = None;
            Some(f)
        } else {
            None
        }
    });
    if let Some(f) = frame {
        let _ = rt.block_on(writer.send_and_wait(f, Duration::from_millis(250)));
    }
}

/// Returns `Some(true)` if `/dev/uhid` exists & is writable, `Some(false)` if `test` exited 1,
/// and `None` on transient ADB error/timeout (so callers never poison `UHID_CACHE`).
pub(crate) fn probe_device_uhid(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
) -> Option<bool> {
    let req = AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "test".to_string(),
            "-c".to_string(),
            "/dev/uhid".to_string(),
            "-a".to_string(),
            "-w".to_string(),
            "/dev/uhid".to_string(),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(4),
        max_output_bytes: 4 * 1024,
    };
    match adb.exec_blocking(&req).status {
        Some(0) => Some(true),
        Some(1) => Some(false),
        _ => None,
    }
}

fn build_nav_display_action_frames(action: u32) -> Result<Vec<Vec<u8>>, i32> {
    match action {
        0 => Ok(vec![
            encode_back_or_screen_on(0).to_vec(),
            encode_back_or_screen_on(1).to_vec(),
        ]),
        1 => Ok(vec![
            encode_inject_keycode(0, 3, 0, 0).to_vec(),
            encode_inject_keycode(1, 3, 0, 0).to_vec(),
        ]),
        2 => Ok(vec![
            encode_inject_keycode(0, 187, 0, 0).to_vec(),
            encode_inject_keycode(1, 187, 0, 0).to_vec(),
        ]),
        3 => Ok(vec![encode_expand_notification_panel().to_vec()]),
        4 => Ok(vec![encode_collapse_panels().to_vec()]),
        5 => Ok(vec![encode_rotate_device().to_vec()]),
        _ => Err(ERR_INVALID_ARG),
    }
}


/// Returns active keyboard mode (`0` = UHID, `1` = SDK fallback, `<0` on error).
#[no_mangle]
pub extern "C" fn amirror_session_keyboard_mode(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let fsm = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| Arc::clone(&s.keyboard_fsm)));
        let Some(fsm) = fsm else {
            return ERR_NOT_FOUND;
        };
        let mode = fsm.lock().map(|g| g.mode).unwrap_or(KB_MODE_SDK);
        mode as i32
    }))
    .unwrap_or(ERR_PANIC)
}

/// Returns `(prior_text, gen, batch_id, prev_orig_snapshot)` for Unicode paste.
/// Under `clipboard_autosync == true`, returns `None` when `last_known_clipboard` is unknown
/// (refusing to silently overwrite phone clipboard) since scrcpy 5.0.1 ignores `GET_CLIPBOARD(NONE)`.
type PrevPasteSnap = (Option<(String, u64, Instant)>, u64);

fn fetch_or_reuse_batch_snapshot(
    writer: &ControlWriterHandle,
    clip_sync: &ClipboardSync,
    timeout: Duration,
) -> Option<(String, u64, u64, PrevPasteSnap)> {
    let (mu, cv) = &**clip_sync;
    let now = Instant::now();
    let prev_snap: PrevPasteSnap;
    {
        let mut g = mu.lock().ok()?;
        prev_snap = (g.active_paste_original.clone(), g.active_paste_batch_id);
        if let Some((ref orig, orig_gen, expires_at)) = g.active_paste_original {
            if g.generation == orig_gen && now < expires_at {
                let orig_copy = orig.clone();
                // Extend TTL on chained rapid Unicode bursts (0/100/200ms).
                g.active_paste_original = Some((orig_copy.clone(), orig_gen, now + CLIPBOARD_RESTORE_DELAY));
                g.active_paste_batch_id = g.active_paste_batch_id.wrapping_add(1);
                return Some((orig_copy, orig_gen, g.active_paste_batch_id, prev_snap));
            }
            g.active_paste_original = None;
        }
        if g.clipboard_autosync {
            let known = g.last_known_clipboard.clone()?;
            let gen = g.generation;
            g.active_paste_original = Some((known.clone(), gen, now + CLIPBOARD_RESTORE_DELAY));
            g.active_paste_batch_id = g.active_paste_batch_id.wrapping_add(1);
            return Some((known, gen, g.active_paste_batch_id, prev_snap));
        }
        g.pending_internal_reply = None;
        g.awaiting_internal_snapshot = g.awaiting_internal_snapshot.saturating_add(1);
    }
    if writer
        .try_send(encode_get_clipboard(COPY_KEY_NONE).to_vec())
        .is_err()
    {
        if let Ok(mut g) = mu.lock() {
            g.awaiting_internal_snapshot = g.awaiting_internal_snapshot.saturating_sub(1);
            g.active_paste_original = prev_snap.0;
            g.active_paste_batch_id = prev_snap.1;
        }
        return None;
    }
    let deadline = Instant::now() + timeout;
    let mut g = mu.lock().ok()?;
    while g.pending_internal_reply.is_none() {
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            g.awaiting_internal_snapshot = g.awaiting_internal_snapshot.saturating_sub(1);
            g.timed_out_internal_snapshots = g.timed_out_internal_snapshots.saturating_add(1);
            return None;
        }
        let (next_g, timed_out) = cv.wait_timeout(g, rem).ok()?;
        g = next_g;
        if timed_out.timed_out() && g.pending_internal_reply.is_none() {
            g.awaiting_internal_snapshot = g.awaiting_internal_snapshot.saturating_sub(1);
            g.timed_out_internal_snapshots = g.timed_out_internal_snapshots.saturating_add(1);
            return None;
        }
    }
    let text = g.pending_internal_reply.take()?;
    let gen = g.generation;
    g.active_paste_original = Some((text.clone(), gen, Instant::now() + CLIPBOARD_RESTORE_DELAY));
    g.active_paste_batch_id = g.active_paste_batch_id.wrapping_add(1);
    Some((text, gen, g.active_paste_batch_id, prev_snap))
}

fn dispatch_text_commit(session_id: u64, text: &str) -> i32 {
    let entry = active_sessions().lock().ok().and_then(|m| {
        m.get(&session_id)
            .map(|s| (s.writer.clone(), Arc::clone(&s.clip_sync), Arc::clone(&s.adb)))
    });
    let Some((writer, clip_sync, adb)) = entry else {
        return ERR_NOT_FOUND;
    };
    let (prior, gen_before_paste, batch_id, prev_snap) = if is_direct_inject_text_safe(text) {
        (None, None, 0, (None, 0))
    } else {
        match fetch_or_reuse_batch_snapshot(&writer, &clip_sync, CLIPBOARD_FETCH_TIMEOUT) {
            Some((p, gen, bid, prev)) => (Some(p), Some(gen), bid, prev),
            None => {
                emit_status(
                    session_id,
                    AMIRROR_STATUS_TEARDOWN_ERROR,
                    ERR_IO,
                    "Cannot safely paste Unicode text: existing device clipboard is unknown",
                );
                return ERR_IO;
            }
        }
    };
    let rollback_batch = || {
        if let Ok(mut g) = clip_sync.0.lock() {
            if g.active_paste_batch_id == batch_id {
                g.active_paste_original = prev_snap.0.clone();
                g.active_paste_batch_id = prev_snap.1;
            }
        }
    };
    let seq = NEXT_CLIP_SEQ.fetch_add(2, Ordering::Relaxed);
    let Ok((primary, restore)) = encode_text_commit_frames(text, seq, prior.as_deref()) else {
        if gen_before_paste.is_some() {
            rollback_batch();
        }
        return ERR_INVALID_ARG;
    };
    if writer.try_send(primary).is_err() {
        if gen_before_paste.is_some() {
            rollback_batch();
        }
        return ERR_RESOURCE_EXHAUSTED;
    }
    if restore.is_none() && gen_before_paste.is_some() {
        if let Ok(mut g) = clip_sync.0.lock() {
            if g.active_paste_batch_id == batch_id {
                g.active_paste_original = None;
                g.pending_restore = None;
            }
        }
    }
    if let (Some(restore_frame), Some(gen)) = (restore, gen_before_paste) {
        if let Ok(mut g) = clip_sync.0.lock() {
            if g.active_paste_batch_id == batch_id && g.generation == gen {
                g.pending_restore = Some((gen, batch_id, restore_frame.clone()));
            }
        }
        let clip_c = Arc::clone(&clip_sync);
        let _rt_guard = adb.runtime().enter();
        adb.runtime().spawn(async move {
            tokio::time::sleep(CLIPBOARD_RESTORE_DELAY).await;
            if should_execute_batch_restore(&clip_c, gen, batch_id) {
                let _ = writer.send(restore_frame).await;
            }
        });
    }
    OK
}

/// Sends clipboard text (and optional paste) over a transient control-only `scrcpy-server` 5.0.1
/// session so Send Text works cleanly even without an open mirror window.
pub(crate) fn send_clipboard_text_standalone(
    adb: &AdbClient,
    adb_path: &str,
    port: u16,
    serial: &str,
    server_jar_path: &str,
    text: &str,
    paste: bool,
) -> Result<(), String> {
    if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES as usize {
        return Err("text length out of range (1..=262130 bytes)".to_string());
    }
    verify_file_sha256(Path::new(server_jar_path), PINNED_SCRCPY_SERVER_SHA256)?;
    let scid = crate::media::alloc_next_scid();
    let mut launch = ServerLaunchConfig::new(scid);
    launch.video_enabled = false;
    launch.audio_enabled = false;
    launch.control_enabled = true;
    launch.clipboard_autosync = false;
    let shell_args = launch
        .to_adb_shell_args(serial)
        .map_err(|e| e.to_string())?;
    let ap = PathBuf::from(adb_path);
    let push_req = AdbRequest {
        adb_path: ap.clone(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "push".to_string(),
            server_jar_path.to_string(),
            launch.remote_jar_path.clone(),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(15),
        max_output_bytes: 32 * 1024,
    };
    let push = adb.exec_blocking(&push_req);
    if push.status != Some(0) {
        return Err(push.combined_lossy());
    }
    let result = (|| -> Result<(), String> {
        let listener = adb
            .runtime()
            .block_on(TcpListener::bind("127.0.0.1:0"))
            .map_err(|e| e.to_string())?;
        let local_port = listener.local_addr().map_err(|e| e.to_string())?.port();
        let rev_req = AdbRequest {
            adb_path: ap.clone(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args: vec![
                "-s".to_string(),
                serial.to_string(),
                "reverse".to_string(),
                launch.socket_abstract_name(),
                format!("tcp:{local_port}"),
            ],
            stdin_data: None,
            timeout: Duration::from_secs(10),
            max_output_bytes: 16 * 1024,
        };
        struct ReverseCleanupGuard<'a> {
            adb: &'a AdbClient,
            ap: &'a Path,
            port: u16,
            serial: &'a str,
            scid: u32,
        }
        impl Drop for ReverseCleanupGuard<'_> {
            fn drop(&mut self) {
                crate::media::remove_reverse_tunnel(self.adb, self.ap, self.port, self.serial, self.scid);
            }
        }
        if adb.exec_blocking(&rev_req).status != Some(0) {
            return Err("adb reverse failed".to_string());
        }
        let _rev_guard = ReverseCleanupGuard { adb, ap: &ap, port, serial, scid };
        let svr_req = AdbRequest {
            adb_path: ap.clone(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args: shell_args,
            stdin_data: None,
            timeout: Duration::from_secs(20),
            max_output_bytes: 32 * 1024,
        };
        let bg_id = adb.spawn_background_blocking(&svr_req)?;
        let send_res = adb.runtime().block_on(async {
            let (ctrl_sock, _) = tokio::time::timeout(Duration::from_secs(8), listener.accept())
                .await
                .map_err(|_| "control connect timeout".to_string())?
                .map_err(|e| e.to_string())?;
            let (writer, reader) = split_control_stream(ctrl_sock);
            let seq = NEXT_CLIP_SEQ.fetch_add(1, Ordering::Relaxed);
            let frame = encode_set_clipboard(seq, paste, text).map_err(|e| e.to_string())?;
            writer.send(frame).await.map_err(|e| e.to_string())?;
            let (tx_ack, rx_ack) = tokio::sync::oneshot::channel::<bool>();
            let tx_ack = std::sync::Mutex::new(Some(tx_ack));
            let reader_task = tokio::spawn(async move {
                let _ = run_device_msg_reader(reader, |msg| {
                    if let ScrcpyDeviceMessage::AckClipboard { sequence: ack_seq } = msg {
                        if ack_seq == seq {
                            if let Ok(mut g) = tx_ack.lock() {
                                if let Some(ch) = g.take() {
                                    let _ = ch.send(true);
                                }
                            }
                        }
                    }
                })
                .await;
            });
            let acked = tokio::time::timeout(Duration::from_secs(3), rx_ack)
                .await
                .ok()
                .and_then(Result::ok)
                .unwrap_or(false);
            reader_task.abort();
            writer.shutdown().await;
            if acked {
                Ok(())
            } else {
                Err("device did not acknowledge clipboard update".to_string())
            }
        });
        adb.stop_background_blocking(bg_id);
        send_res
    })();
    crate::media::remove_remote_jar(adb, &ap, port, serial, &launch.remote_jar_path);
    result
}

/// Submits a POD input event to the session's single-writer control socket.
///
/// # Safety
/// `evt` must be null or point to a valid initialized `AmirrorInputEvent`. For `UHID` and
/// `TEXT_COMMIT` events, `evt.data` must be valid for reading `evt.len` bytes.
#[no_mangle]
pub unsafe extern "C" fn amirror_send_input(evt: *const AmirrorInputEvent) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if evt.is_null() {
            return ERR_NULL_PTR;
        }
        let e = *evt;
        if e.kind == AMIRROR_INPUT_TEXT_COMMIT {
            if e.data.is_null() || e.len == 0 {
                return ERR_INVALID_ARG;
            }
            let Ok(text) = std::str::from_utf8(std::slice::from_raw_parts(e.data, e.len)) else {
                return ERR_INVALID_ARG;
            };
            return dispatch_text_commit(e.session_id, text);
        }
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&e.session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        if e.kind == AMIRROR_INPUT_DISPLAY_ACTION {
            let Ok(frames) = build_nav_display_action_frames(e.action) else {
                return ERR_INVALID_ARG;
            };
            return if writer.try_send_batch(frames).is_ok() {
                OK
            } else {
                ERR_RESOURCE_EXHAUSTED
            };
        }
        let frame = match e.kind {
            AMIRROR_INPUT_TOUCH => {
                let w = e.arg0.max(1) as u16;
                let h = e.arg1.max(1) as u16;
                let px = (e.x.clamp(0.0, 1.0) * (w as f64)).round() as i32;
                let py = (e.y.clamp(0.0, 1.0) * (h as f64)).round() as i32;
                let pressure = if e.action == 1 { 0.0 } else { 1.0 };
                encode_inject_touch(
                    e.action as u8,
                    0,
                    px,
                    py,
                    w,
                    h,
                    pressure,
                    1,
                    u32::from(e.action != 1),
                )
                .to_vec()
            }
            AMIRROR_INPUT_SCROLL => {
                let w = e.arg0.max(1) as u16;
                let h = e.arg1.max(1) as u16;
                let (px, py) = if !e.data.is_null() && e.len >= 8 {
                    let b = std::slice::from_raw_parts(e.data, 8);
                    let rx = i32::from_le_bytes([b[0], b[1], b[2], b[3]]).clamp(0, w as i32);
                    let ry = i32::from_le_bytes([b[4], b[5], b[6], b[7]]).clamp(0, h as i32);
                    (rx, ry)
                } else {
                    ((w as i32) / 2, (h as i32) / 2)
                };
                encode_inject_scroll(px, py, w, h, e.x as f32, e.y as f32, 0).to_vec()
            }
            AMIRROR_INPUT_KEYCODE => {
                if e.action == 2 {
                    let down = encode_inject_keycode(0, e.arg0 as u32, 0, e.arg1 as u32).to_vec();
                    let up = encode_inject_keycode(1, e.arg0 as u32, 0, e.arg1 as u32).to_vec();
                    return if writer.try_send_batch(vec![down, up]).is_ok() {
                        OK
                    } else {
                        ERR_RESOURCE_EXHAUSTED
                    };
                }
                encode_inject_keycode(e.action as u8, e.arg0 as u32, 0, e.arg1 as u32).to_vec()
            }
            AMIRROR_INPUT_UHID => {
                if e.data.is_null() || e.len == 0 {
                    return ERR_INVALID_ARG;
                }
                let report = std::slice::from_raw_parts(e.data, e.len);
                if e.action == 1 {
                    if e.len < 2 || !e.len.is_multiple_of(2) {
                        return ERR_INVALID_ARG;
                    }
                    let mid = e.len / 2;
                    let Ok(f0) = encode_uhid_input(e.arg0 as u16, &report[..mid]) else {
                        return ERR_INVALID_ARG;
                    };
                    let Ok(f1) = encode_uhid_input(e.arg0 as u16, &report[mid..]) else {
                        return ERR_INVALID_ARG;
                    };
                    return if writer.try_send_batch(vec![f0, f1]).is_ok() {
                        OK
                    } else {
                        ERR_RESOURCE_EXHAUSTED
                    };
                }
                match encode_uhid_input(e.arg0 as u16, report) {
                    Ok(v) => v,
                    Err(_) => return ERR_INVALID_ARG,
                }
            }
            _ => return ERR_INVALID_ARG,
        };
        if writer.try_send(frame).is_ok() {
            OK
        } else {
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_session_set_screen_power(session_id: u64, on: u8) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        if writer.try_send(encode_set_display_power(on != 0).to_vec()).is_ok() {
            OK
        } else {
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

/// Sends `SET_CLIPBOARD` over the active session's in-process control socket.
///
/// # Safety
/// When `len > 0`, `utf8` must be valid for reading `len` bytes.
#[no_mangle]
pub unsafe extern "C" fn amirror_session_set_clipboard(
    session_id: u64,
    seq: u64,
    paste: u8,
    utf8: *const u8,
    len: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if len > 0 && utf8.is_null() {
            return ERR_NULL_PTR;
        }
        let bytes = if len == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(utf8, len)
        };
        let Ok(text) = std::str::from_utf8(bytes) else {
            return ERR_INVALID_ARG;
        };
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        let Ok(frame) = amirror_proto::scrcpy_msg::encode_set_clipboard(seq, paste != 0, text)
        else {
            return ERR_INVALID_ARG;
        };
        if writer.try_send(frame).is_ok() {
            OK
        } else {
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_session_get_clipboard(session_id: u64, copy_key: u8) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let entry = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| (s.writer.clone(), Arc::clone(&s.clip_sync))));
        let Some((writer, clip_sync)) = entry else {
            return ERR_NOT_FOUND;
        };
        let track_explicit = if let Ok(mut g) = clip_sync.0.lock() {
            // scrcpy 5.0.1 ignores GET_CLIPBOARD(COPY_KEY_NONE) when clipboard_autosync is enabled.
            if !(g.clipboard_autosync && copy_key == COPY_KEY_NONE) {
                g.explicit_get_pending = g.explicit_get_pending.saturating_add(1);
                true
            } else {
                false
            }
        } else {
            false
        };
        let frame = encode_get_clipboard(copy_key).to_vec();
        if writer.try_send(frame).is_ok() {
            OK
        } else {
            if track_explicit {
                if let Ok(mut g) = clip_sync.0.lock() {
                    g.explicit_get_pending = g.explicit_get_pending.saturating_sub(1);
                }
            }
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

/// Sends Unicode/CJK-safe text over the active session's in-process control socket.
///
/// # Safety
/// When `len > 0`, `utf8` must be valid for reading `len` bytes.
#[no_mangle]
pub unsafe extern "C" fn amirror_session_inject_text(
    session_id: u64,
    utf8: *const u8,
    len: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if len > 0 && utf8.is_null() {
            return ERR_NULL_PTR;
        }
        let bytes = if len == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(utf8, len)
        };
        let Ok(text) = std::str::from_utf8(bytes) else {
            return ERR_INVALID_ARG;
        };
        dispatch_text_commit(session_id, text)
    }))
    .unwrap_or(ERR_PANIC)
}


#[cfg(test)]
mod tests {
    use super::*;
    use amirror_scrcpy::split_control_stream;
    use tokio::net::TcpListener;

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
        let clip_sync: ClipboardSync = Arc::new((Mutex::new(ClipboardSyncState::default()), Condvar::new()));
        // Timeout -> returns None AND late reply MUST be swallowed as internal (return false)!
        assert!(fetch_or_reuse_batch_snapshot(&writer, &clip_sync, Duration::from_millis(60)).is_none());
        assert!(
            !handle_incoming_clipboard(&clip_sync, "late-internal-reply"),
            "late reply after timeout MUST NOT emit to Mac pasteboard"
        );

        // Rapid Unicode commits (<150ms): original pre-batch A is preserved across both commits,
        // earlier batch restore is superseded, and only final batch restores A!
        let sync2: ClipboardSync = Arc::new((Mutex::new(ClipboardSyncState::default()), Condvar::new()));
        let sync_reply = Arc::clone(&sync2);
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(25));
            assert!(!handle_incoming_clipboard(&sync_reply, "orig-A"));
        });
        let (txt_1, gen_1, bid_1, _) =
            fetch_or_reuse_batch_snapshot(&writer, &sync2, Duration::from_millis(250))
                .expect("fresh A");
        std::thread::sleep(Duration::from_millis(100));
        let (txt_2, gen_2, bid_2, prev_2) =
            fetch_or_reuse_batch_snapshot(&writer, &sync2, Duration::from_millis(250))
                .expect("reused A extended TTL");
        std::thread::sleep(Duration::from_millis(100));
        let (txt_3, gen_3_chain, bid_3_chain, _) =
            fetch_or_reuse_batch_snapshot(&writer, &sync2, Duration::from_millis(250))
                .expect("chained 0/100/200ms burst MUST preserve orig-A");
        assert_eq!(txt_1, "orig-A");
        assert_eq!(txt_2, "orig-A");
        assert_eq!(txt_3, "orig-A");
        assert_eq!(gen_1, gen_2);
        assert_eq!(gen_2, gen_3_chain);
        assert!(bid_2 > bid_1 && bid_3_chain > bid_2);
        assert!(prev_2.1 == bid_1);
        assert!(!should_execute_batch_restore(&sync2, gen_1, bid_1));
        assert!(should_execute_batch_restore(&sync2, gen_3_chain, bid_3_chain));

        // Autosync mode NEVER sends GET_CLIPBOARD(COPY_KEY_NONE) and refuses paste when unknown.
        let auto_sync: ClipboardSync =
            Arc::new((Mutex::new(ClipboardSyncState::new(true)), Condvar::new()));
        assert!(
            fetch_or_reuse_batch_snapshot(&writer, &auto_sync, Duration::from_millis(40)).is_none(),
            "autosync with unknown clipboard MUST fail closed (ERR_IO)"
        );
        assert!(handle_incoming_clipboard(&auto_sync, "live-auto"));
        let (auto_some, _, _, _) =
            fetch_or_reuse_batch_snapshot(&writer, &auto_sync, Duration::from_millis(40))
                .expect("autosync reuses last_known_clipboard");
        assert_eq!(auto_some, "live-auto");

        // External clipboard change B emits status and cancels pending restore.
        let sync_reply2 = Arc::clone(&sync2);
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(25));
            assert!(!handle_incoming_clipboard(&sync_reply2, "orig-A2"));
        });
        let (_t3, gen_3, bid_3, _) =
            fetch_or_reuse_batch_snapshot(&writer, &sync2, Duration::from_millis(250))
                .expect("fresh A2");
        assert!(handle_incoming_clipboard(&sync2, "external-B"));
        assert!(!should_execute_batch_restore(&sync2, gen_3, bid_3));
        rt.block_on(writer.shutdown());
        server.abort();

        // Loopback TCP teardown test: flush_pending_paste_restore delivers frame before EOF.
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
}

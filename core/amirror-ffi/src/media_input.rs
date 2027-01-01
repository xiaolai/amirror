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
use amirror_clipboard::{
    sha256_hex, ArbitrationVerdict, ClipboardArbitrator, ClipboardPrivacyPolicy, ClipboardSyncMode,
};
use amirror_proto::keyboard::KB_MODE_SDK;
use amirror_proto::scrcpy_msg::{
    encode_back_or_screen_on, encode_collapse_panels, encode_expand_notification_panel,
    encode_get_clipboard, encode_inject_keycode, encode_inject_scroll, encode_inject_touch,
    encode_reset_video, encode_resize_display, encode_rotate_device, encode_set_clipboard,
    encode_set_display_power, encode_uhid_input, ScrcpyDeviceMessage, COPY_KEY_NONE,
    MAX_CLIPBOARD_BYTES,
};
use amirror_scrcpy::{
    encode_text_commit_frames, is_direct_inject_text_safe, run_device_msg_reader,
    split_control_stream, verify_file_sha256, ControlWriterHandle, ServerLaunchConfig,
    MAX_SCRCPY_SIZE, PINNED_SCRCPY_SERVER_SHA256,
};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;

const CLIPBOARD_RESTORE_DELAY: Duration = Duration::from_millis(150);
const CLIPBOARD_FETCH_TIMEOUT: Duration = Duration::from_millis(250);
/// Wait past `scrcpy-server` 5.0.1's `DisplayResizeDebouncer` (300ms) before issuing `RESET_VIDEO`.
const POST_RESIZE_RESET_DELAY: Duration = Duration::from_millis(450);
static NEXT_CLIP_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Default)]
pub(crate) struct ClipboardSyncState {
    pub(crate) seq: u64,
    pub(crate) generation: u64,
    pub(crate) clipboard_autosync: bool,
    pub(crate) sync_mode: Option<ClipboardSyncMode>,
    pub(crate) is_screen_locked: bool,
    pub(crate) last_known_clipboard: Option<String>,
    pub(crate) awaiting_internal_snapshot: usize,
    pub(crate) timed_out_internal_snapshots: usize,
    pub(crate) internal_reply_blocked: bool,
    pub(crate) explicit_get_pending: usize,
    pub(crate) pending_internal_reply: Option<String>,
    pub(crate) active_paste_original: Option<(String, u64, Instant)>,
    pub(crate) active_paste_batch_id: u64,
    pub(crate) pending_restore: Option<(u64, u64, Vec<u8>)>,
    pub(crate) arbitrator: ClipboardArbitrator,
}

impl ClipboardSyncState {
    pub(crate) fn new(clipboard_autosync: bool) -> Self {
        Self {
            clipboard_autosync,
            sync_mode: Some(if clipboard_autosync {
                ClipboardSyncMode::TextOnly
            } else {
                ClipboardSyncMode::Off
            }),
            ..Self::default()
        }
    }
}

pub(crate) type ClipboardSync = Arc<(Mutex<ClipboardSyncState>, Condvar)>;

fn now_epoch_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Routes incoming clipboard updates through `ClipboardPrivacyPolicy` and `ClipboardArbitrator`.
/// Sensitive, concealed, or locked-screen clips are NEVER cached or forwarded to the Mac pasteboard.
/// Expired internal snapshot replies (even after 250ms timeout + 2s+ grace) are ALWAYS swallowed.
pub(crate) fn handle_incoming_clipboard_with_meta(
    clip_sync: &ClipboardSync,
    text: &str,
    device_id: &str,
    types: &[String],
    source_app: Option<&str>,
    is_sensitive: bool,
) -> bool {
    let (mu, cv) = &**clip_sync;
    let Ok(mut g) = mu.lock() else {
        return false;
    };
    let privacy_blocked = g.is_screen_locked
        || is_sensitive
        || ClipboardPrivacyPolicy::has_blocked_type(types)
        || ClipboardPrivacyPolicy::is_sensitive_source(source_app);
    if privacy_blocked {
        if g.awaiting_internal_snapshot > 0 {
            g.awaiting_internal_snapshot -= 1;
            g.pending_internal_reply = None;
            g.internal_reply_blocked = true;
            cv.notify_all();
        } else if g.timed_out_internal_snapshots > 0 {
            g.timed_out_internal_snapshots -= 1;
        } else if g.explicit_get_pending > 0 {
            g.explicit_get_pending -= 1;
        }
        return false;
    }

    // Prioritize an active internal waiter BEFORE timed-out waiters so one dropped reply
    // cannot starve subsequent Unicode commits indefinitely.
    if g.awaiting_internal_snapshot > 0 {
        g.awaiting_internal_snapshot -= 1;
        g.seq = g.seq.wrapping_add(1);
        g.last_known_clipboard = Some(text.to_string());
        g.pending_internal_reply = Some(text.to_string());
        g.internal_reply_blocked = false;
        cv.notify_all();
        return false;
    }
    // Expired internal snapshot replies (regardless of grace elapsed) MUST be swallowed
    // and never cached or forwarded to the Mac pasteboard.
    if g.timed_out_internal_snapshots > 0 {
        g.timed_out_internal_snapshots -= 1;
        return false;
    }
    if g.explicit_get_pending > 0 {
        g.explicit_get_pending -= 1;
        g.seq = g.seq.wrapping_add(1);
        g.last_known_clipboard = Some(text.to_string());
        return true;
    }
    // Enforce explicit `sync_mode == Off` on unsolicited device-to-Mac clipboard forwarding.
    if g.sync_mode == Some(ClipboardSyncMode::Off) {
        return false;
    }

    let digest = sha256_hex(text.as_bytes());
    let own_paste_active = g.active_paste_original.is_some() || g.pending_restore.is_some();
    if g.arbitrator
        .arbitrate_incoming(&digest, device_id, false, now_epoch_ms())
        != ArbitrationVerdict::Accept
    {
        // Keep cache & generation current on origin-echo dedup (A -> B -> A),
        // EXCEPT while our own paste restore is pending so its echo never cancels restore.
        if !own_paste_active {
            g.last_known_clipboard = Some(text.to_string());
            g.generation = g.generation.wrapping_add(1);
        }
        return false;
    }
    g.seq = g.seq.wrapping_add(1);
    g.last_known_clipboard = Some(text.to_string());
    g.active_paste_original = None;
    g.pending_restore = None;
    g.generation = g.generation.wrapping_add(1);
    true
}

/// Updates live clipboard privacy mode and screen-lock state for an active mirror session.
#[no_mangle]
pub extern "C" fn amirror_session_set_clipboard_privacy(
    session_id: u64,
    sync_mode: u32,
    screen_locked: u8,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let clip = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| Arc::clone(&s.clip_sync)));
        let Some(clip) = clip else {
            return ERR_NOT_FOUND;
        };
        let Ok(mut g) = clip.0.lock() else {
            return ERR_PANIC;
        };
        g.sync_mode = Some(ClipboardSyncMode::from_u64(sync_mode as u64));
        g.is_screen_locked = screen_locked != 0;
        if g.is_screen_locked {
            g.last_known_clipboard = None;
        }
        OK
    }))
    .unwrap_or(ERR_PANIC)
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

const POINTER_ID_MOUSE: u64 = u64::MAX;

/// Builds a `INJECT_TOUCH_EVENT` frame. When `explicit_pointer_id` is `Some(pid)` (ABI v1
/// extension carried as 8 LE bytes in `evt.data`/`evt.len`), emits a finger pointer event with
/// `buttons = 0` and `action_button = 0`. When `None`, preserves exact mouse behavior.
fn build_touch_frame_with_pointer(
    e: &AmirrorInputEvent,
    explicit_pointer_id: Option<u64>,
) -> [u8; 32] {
    let w = e.arg0.clamp(1, u16::MAX as i32) as u16;
    let h = e.arg1.clamp(1, u16::MAX as i32) as u16;
    let max_x = (w as i32 - 1).max(0);
    let max_y = (h as i32 - 1).max(0);
    let px = ((e.x.clamp(0.0, 1.0) * (w as f64)).round() as i32).clamp(0, max_x);
    let py = ((e.y.clamp(0.0, 1.0) * (h as f64)).round() as i32).clamp(0, max_y);
    let pressure = if e.action == 1 { 0.0 } else { 1.0 };
    let (pointer_id, action_button, buttons) = match explicit_pointer_id {
        Some(pid) => (pid, 0, 0),
        None => (
            POINTER_ID_MOUSE,
            if e.action == 2 { 0 } else { 1 },
            u32::from(e.action != 1),
        ),
    };
    encode_inject_touch(
        e.action as u8,
        pointer_id,
        px,
        py,
        w,
        h,
        pressure,
        action_button,
        buttons,
    )
}

#[cfg(test)]
fn build_touch_frame(e: &AmirrorInputEvent) -> [u8; 32] {
    build_touch_frame_with_pointer(e, None)
}

/// Parses optional ABI-v1-compatible explicit 8-byte LE `pointer_id` for `AMIRROR_INPUT_TOUCH`.
/// Returns `Ok(None)` when `data` is null and `len == 0` (legacy mouse pointer).
/// Rejects malformed non-empty lengths != 8 with `ERR_INVALID_ARG`.
unsafe fn parse_touch_pointer_id(e: &AmirrorInputEvent) -> Result<Option<u64>, i32> {
    if e.data.is_null() {
        return if e.len == 0 {
            Ok(None)
        } else {
            Err(ERR_INVALID_ARG)
        };
    }
    if e.len == 0 {
        return Ok(None);
    }
    if e.len != 8 {
        return Err(ERR_INVALID_ARG);
    }
    let b = std::slice::from_raw_parts(e.data, 8);
    Ok(Some(u64::from_le_bytes([
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
    ])))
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
        7 => Ok(vec![encode_reset_video().to_vec()]),
        _ => Err(ERR_INVALID_ARG),
    }
}

pub(crate) fn schedule_post_resize_reset(
    rt: &tokio::runtime::Handle,
    writer: ControlWriterHandle,
    resize_gen: Arc<AtomicU64>,
    delay: Duration,
) {
    let ticket = resize_gen.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
    rt.spawn(async move {
        tokio::time::sleep(delay).await;
        if resize_gen.load(Ordering::Acquire) == ticket {
            let _ = writer.try_send(encode_reset_video().to_vec());
        }
    });
}

/// Builds display action frames including ABI-v1-compatible action `6` (`RESIZE_DISPLAY`),
/// passing target width/height in `arg0`/`arg1` (bounded to `1..=MAX_SCRCPY_SIZE`).
fn build_display_action_frames(e: &AmirrorInputEvent) -> Result<Vec<Vec<u8>>, i32> {
    if e.action == 6 {
        let max_side = MAX_SCRCPY_SIZE as i32;
        if e.arg0 < 1 || e.arg0 > max_side || e.arg1 < 1 || e.arg1 > max_side {
            return Err(ERR_INVALID_ARG);
        }
        return Ok(vec![encode_resize_display(e.arg0 as u16, e.arg1 as u16).to_vec()]);
    }
    build_nav_display_action_frames(e.action)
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

/// Returns a `BatchSnapshot` for Unicode paste.
/// Under `clipboard_autosync == true`, returns `EmptyOrUnavailable` when `last_known_clipboard`
/// is unknown since scrcpy 5.0.1 ignores `GET_CLIPBOARD(NONE)`.
type PrevPasteSnap = (Option<(String, u64, Instant)>, u64);

#[derive(Debug)]
enum BatchSnapshot {
    Captured {
        prior: String,
        gen: u64,
        batch_id: u64,
        prev_snap: PrevPasteSnap,
    },
    EmptyOrUnavailable,
    PrivacyBlocked,
}

fn fetch_or_reuse_batch_snapshot(
    writer: &ControlWriterHandle,
    clip_sync: &ClipboardSync,
    timeout: Duration,
) -> BatchSnapshot {
    let (mu, cv) = &**clip_sync;
    let now = Instant::now();
    let prev_snap: PrevPasteSnap;
    {
        let Ok(mut g) = mu.lock() else {
            return BatchSnapshot::PrivacyBlocked;
        };
        if g.is_screen_locked {
            return BatchSnapshot::PrivacyBlocked;
        }
        prev_snap = (g.active_paste_original.clone(), g.active_paste_batch_id);
        if let Some((ref orig, orig_gen, expires_at)) = g.active_paste_original {
            if g.generation == orig_gen && now < expires_at {
                let orig_copy = orig.clone();
                // Extend TTL on chained rapid Unicode bursts (0/100/200ms).
                g.active_paste_original = Some((orig_copy.clone(), orig_gen, now + CLIPBOARD_RESTORE_DELAY));
                g.active_paste_batch_id = g.active_paste_batch_id.wrapping_add(1);
                return BatchSnapshot::Captured {
                    prior: orig_copy,
                    gen: orig_gen,
                    batch_id: g.active_paste_batch_id,
                    prev_snap,
                };
            }
            g.active_paste_original = None;
        }
        if g.clipboard_autosync {
            let Some(known) = g.last_known_clipboard.clone() else {
                return BatchSnapshot::EmptyOrUnavailable;
            };
            let gen = g.generation;
            g.active_paste_original = Some((known.clone(), gen, now + CLIPBOARD_RESTORE_DELAY));
            g.active_paste_batch_id = g.active_paste_batch_id.wrapping_add(1);
            return BatchSnapshot::Captured {
                prior: known,
                gen,
                batch_id: g.active_paste_batch_id,
                prev_snap,
            };
        }
        g.pending_internal_reply = None;
        g.internal_reply_blocked = false;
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
        return BatchSnapshot::EmptyOrUnavailable;
    }
    let deadline = Instant::now() + timeout;
    let Ok(mut g) = mu.lock() else {
        return BatchSnapshot::PrivacyBlocked;
    };
    while g.pending_internal_reply.is_none() {
        if g.is_screen_locked {
            g.internal_reply_blocked = false;
            g.awaiting_internal_snapshot = g.awaiting_internal_snapshot.saturating_sub(1);
            g.timed_out_internal_snapshots = g.timed_out_internal_snapshots.saturating_add(1);
            return BatchSnapshot::PrivacyBlocked;
        }
        if g.internal_reply_blocked {
            g.internal_reply_blocked = false;
            return BatchSnapshot::PrivacyBlocked;
        }
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            g.awaiting_internal_snapshot = g.awaiting_internal_snapshot.saturating_sub(1);
            g.timed_out_internal_snapshots = g.timed_out_internal_snapshots.saturating_add(1);
            return BatchSnapshot::EmptyOrUnavailable;
        }
        let Ok((next_g, timed_out)) = cv.wait_timeout(g, rem) else {
            return BatchSnapshot::PrivacyBlocked;
        };
        g = next_g;
        if g.is_screen_locked {
            g.internal_reply_blocked = false;
            g.awaiting_internal_snapshot = g.awaiting_internal_snapshot.saturating_sub(1);
            g.timed_out_internal_snapshots = g.timed_out_internal_snapshots.saturating_add(1);
            return BatchSnapshot::PrivacyBlocked;
        }
        if g.internal_reply_blocked {
            g.internal_reply_blocked = false;
            return BatchSnapshot::PrivacyBlocked;
        }
        if timed_out.timed_out() && g.pending_internal_reply.is_none() {
            g.awaiting_internal_snapshot = g.awaiting_internal_snapshot.saturating_sub(1);
            g.timed_out_internal_snapshots = g.timed_out_internal_snapshots.saturating_add(1);
            return BatchSnapshot::EmptyOrUnavailable;
        }
    }
    if g.is_screen_locked {
        g.pending_internal_reply = None;
        return BatchSnapshot::PrivacyBlocked;
    }
    let Some(text) = g.pending_internal_reply.take() else {
        return BatchSnapshot::EmptyOrUnavailable;
    };
    let gen = g.generation;
    g.active_paste_original = Some((text.clone(), gen, Instant::now() + CLIPBOARD_RESTORE_DELAY));
    g.active_paste_batch_id = g.active_paste_batch_id.wrapping_add(1);
    BatchSnapshot::Captured {
        prior: text,
        gen,
        batch_id: g.active_paste_batch_id,
        prev_snap,
    }
}

fn dispatch_text_commit_with(
    session_id: u64,
    text: &str,
    writer: &ControlWriterHandle,
    clip_sync: &ClipboardSync,
    adb: &Arc<AdbClient>,
    fetch_timeout: Duration,
) -> i32 {
    let (prior, gen_before_paste, batch_id, prev_snap) = if is_direct_inject_text_safe(text) {
        (None, None, 0, (None, 0))
    } else {
        match fetch_or_reuse_batch_snapshot(writer, clip_sync, fetch_timeout) {
            BatchSnapshot::Captured {
                prior,
                gen,
                batch_id,
                prev_snap,
            } => (Some(prior), Some(gen), batch_id, prev_snap),
            BatchSnapshot::EmptyOrUnavailable => (None, None, 0, (None, 0)),
            BatchSnapshot::PrivacyBlocked => {
                emit_status(
                    session_id,
                    AMIRROR_STATUS_TEARDOWN_ERROR,
                    ERR_IO,
                    "Cannot paste Unicode text while screen is locked or clipboard is marked sensitive",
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
        let clip_c = Arc::clone(clip_sync);
        let writer_c = writer.clone();
        let _rt_guard = adb.runtime().enter();
        adb.runtime().spawn(async move {
            tokio::time::sleep(CLIPBOARD_RESTORE_DELAY).await;
            if should_execute_batch_restore(&clip_c, gen, batch_id) {
                let _ = writer_c.send(restore_frame).await;
            }
        });
    }
    OK
}

fn dispatch_text_commit(session_id: u64, text: &str) -> i32 {
    let entry = active_sessions().lock().ok().and_then(|m| {
        m.get(&session_id)
            .map(|s| (s.writer.clone(), Arc::clone(&s.clip_sync), Arc::clone(&s.adb)))
    });
    let Some((writer_opt, clip_sync, adb)) = entry else {
        return ERR_NOT_FOUND;
    };
    let Some(writer) = writer_opt else {
        return ERR_INVALID_ARG;
    };
    dispatch_text_commit_with(session_id, text, &writer, &clip_sync, &adb, CLIPBOARD_FETCH_TIMEOUT)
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
        .to_adb_watchdog_shell_args(serial, amirror_scrcpy::WATCHDOG_TIMEOUT_SECS)
        .map_err(|e| e.to_string())?;
    let _scid_guard = crate::media::live_scids().register(scid);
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
        let bg_id = adb.spawn_background_with_heartbeat_blocking(
            &svr_req,
            amirror_scrcpy::WATCHDOG_HEARTBEAT_PAYLOAD,
            Duration::from_secs(amirror_scrcpy::WATCHDOG_HEARTBEAT_INTERVAL_SECS),
        )?;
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
        crate::media::kill_and_remove_remote_scrcpy(
            adb,
            &ap,
            port,
            serial,
            scid,
            &launch.remote_jar_path,
            &crate::media::live_scids().active_hex_ids(),
        );
        send_res
    })();
    if result.is_err() {
        // Ensure pushed jar is removed even if listener bind or reverse failed before spawn.
        crate::media::remove_remote_jar(adb, &ap, port, serial, &launch.remote_jar_path);
    }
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
        let session_entry = active_sessions().lock().ok().and_then(|m| {
            m.get(&e.session_id).map(|s| {
                (
                    s.writer.clone(),
                    Arc::clone(&s.adb),
                    Arc::clone(&s.flex_resize_gen),
                )
            })
        });
        let Some((writer_opt, adb_arc, flex_resize_gen)) = session_entry else {
            return ERR_NOT_FOUND;
        };
        let Some(writer) = writer_opt else {
            return ERR_INVALID_ARG;
        };
        if e.kind == AMIRROR_INPUT_DISPLAY_ACTION {
            let Ok(frames) = build_display_action_frames(&e) else {
                return ERR_INVALID_ARG;
            };
            return if writer.try_send_batch(frames).is_ok() {
                if e.action == 6 {
                    // Send RESET_VIDEO (17) once after scrcpy-server's 300ms resize debouncer
                    // so Android 17 refreshes SessionMeta / SPS+PPS if VirtualDisplay stalls.
                    schedule_post_resize_reset(
                        adb_arc.runtime().handle(),
                        writer,
                        flex_resize_gen,
                        POST_RESIZE_RESET_DELAY,
                    );
                }
                OK
            } else {
                ERR_RESOURCE_EXHAUSTED
            };
        }
        let frame = match e.kind {
            AMIRROR_INPUT_TOUCH => {
                let Ok(explicit_pid) = parse_touch_pointer_id(&e) else {
                    return ERR_INVALID_ARG;
                };
                build_touch_frame_with_pointer(&e, explicit_pid).to_vec()
            }
            AMIRROR_INPUT_SCROLL => {
                let w = e.arg0.clamp(1, u16::MAX as i32) as u16;
                let h = e.arg1.clamp(1, u16::MAX as i32) as u16;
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
        let writer_opt = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer_opt) = writer_opt else {
            return ERR_NOT_FOUND;
        };
        let Some(writer) = writer_opt else {
            return ERR_INVALID_ARG;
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
        let writer_opt = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer_opt) = writer_opt else {
            return ERR_NOT_FOUND;
        };
        let Some(writer) = writer_opt else {
            return ERR_INVALID_ARG;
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
        let Some((writer_opt, clip_sync)) = entry else {
            return ERR_NOT_FOUND;
        };
        let Some(writer) = writer_opt else {
            return ERR_INVALID_ARG;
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
#[path = "media_input_tests.rs"]
mod tests;

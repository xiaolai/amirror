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
    encode_rotate_device, encode_set_display_power, encode_uhid_input, COPY_KEY_NONE,
};
use amirror_scrcpy::{encode_text_commit_frames, is_direct_inject_text_safe, ControlWriterHandle};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

const CLIPBOARD_RESTORE_DELAY: Duration = Duration::from_millis(150);
const CLIPBOARD_FETCH_TIMEOUT: Duration = Duration::from_millis(250);
static NEXT_CLIP_SEQ: AtomicU64 = AtomicU64::new(1);

pub(crate) type ClipboardSync = Arc<(Mutex<(u64, Option<String>)>, Condvar)>;

pub(crate) fn probe_device_uhid(adb: &AdbClient, adb_path: &Path, port: u16, serial: &str) -> bool {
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
        ],
        stdin_data: None,
        timeout: Duration::from_secs(4),
        max_output_bytes: 4 * 1024,
    };
    adb.exec_blocking(&req).status == Some(0)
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

fn fetch_or_snapshot_clipboard(
    writer: &ControlWriterHandle,
    clip_sync: &ClipboardSync,
    timeout: Duration,
) -> Option<String> {
    let (mu, cv) = &**clip_sync;
    let start_seq = {
        let g = mu.lock().ok()?;
        if let Some(ref existing) = g.1 {
            return Some(existing.clone());
        }
        g.0
    };
    if writer
        .try_send(encode_get_clipboard(COPY_KEY_NONE).to_vec())
        .is_err()
    {
        return None;
    }
    let deadline = Instant::now() + timeout;
    let mut g = mu.lock().ok()?;
    while g.0 == start_seq {
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            return None;
        }
        let (next_g, timed_out) = cv.wait_timeout(g, rem).ok()?;
        g = next_g;
        if timed_out.timed_out() && g.0 == start_seq {
            return None;
        }
    }
    g.1.clone()
}

fn dispatch_text_commit(session_id: u64, text: &str) -> i32 {
    let entry = active_sessions().lock().ok().and_then(|m| {
        m.get(&session_id)
            .map(|s| (s.writer.clone(), Arc::clone(&s.clip_sync), Arc::clone(&s.adb)))
    });
    let Some((writer, clip_sync, adb)) = entry else {
        return ERR_NOT_FOUND;
    };
    // For non-ASCII/CJK/>300B, refuse to overwrite an unknown phone clipboard; fetch with 250ms wait.
    let prior = if is_direct_inject_text_safe(text) {
        None
    } else {
        match fetch_or_snapshot_clipboard(&writer, &clip_sync, CLIPBOARD_FETCH_TIMEOUT) {
            Some(p) => Some(p),
            None => {
                emit_status(
                    session_id,
                    AMIRROR_STATUS_TEARDOWN_ERROR,
                    ERR_IO,
                    "Cannot safely paste Unicode text: failed to snapshot existing device clipboard",
                );
                return ERR_IO;
            }
        }
    };
    let seq = NEXT_CLIP_SEQ.fetch_add(2, Ordering::Relaxed);
    let Ok((primary, restore)) = encode_text_commit_frames(text, seq, prior.as_deref()) else {
        return ERR_INVALID_ARG;
    };
    if writer.try_send(primary).is_err() {
        return ERR_RESOURCE_EXHAUSTED;
    }
    if let Some(restore_frame) = restore {
        let _rt_guard = adb.runtime().enter();
        adb.runtime().spawn(async move {
            tokio::time::sleep(CLIPBOARD_RESTORE_DELAY).await;
            let _ = writer.send(restore_frame).await;
        });
    }
    OK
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
            for frame in frames {
                if writer.try_send(frame).is_err() {
                    return ERR_RESOURCE_EXHAUSTED;
                }
            }
            return OK;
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
                encode_inject_keycode(e.action as u8, e.arg0 as u32, 0, e.arg1 as u32).to_vec()
            }
            AMIRROR_INPUT_UHID => {
                if e.data.is_null() || e.len == 0 {
                    return ERR_INVALID_ARG;
                }
                let report = std::slice::from_raw_parts(e.data, e.len);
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
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        let frame = encode_get_clipboard(copy_key).to_vec();
        if writer.try_send(frame).is_ok() {
            OK
        } else {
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
        let clip_sync: ClipboardSync = Arc::new((Mutex::new((0u64, None)), Condvar::new()));
        // Timeout -> returns None (must NOT overwrite device clipboard silently!)
        assert!(fetch_or_snapshot_clipboard(&writer, &clip_sync, Duration::from_millis(80)).is_none());

        // When device replies promptly -> returns exact prior clipboard!
        let sync2: ClipboardSync = Arc::new((Mutex::new((0u64, None)), Condvar::new()));
        let sync_reply = Arc::clone(&sync2);
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            let (mu, cv) = &*sync_reply;
            let mut g = mu.lock().unwrap();
            g.0 += 1;
            g.1 = Some("existing-clip".to_string());
            cv.notify_all();
        });
        assert_eq!(
            fetch_or_snapshot_clipboard(&writer, &sync2, Duration::from_millis(250)).as_deref(),
            Some("existing-clip")
        );
        rt.block_on(writer.shutdown());
        server.abort();
    }
}

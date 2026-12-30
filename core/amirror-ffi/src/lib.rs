//! Hybrid FFI boundary for `aMirror` v2:
//! - Spina fixed 7-symbol `cabi-bytes` v1 control/state plane (`core/include/spina_kernel.h`).
//! - Zero-copy data-plane entry points (`core/amirror-ffi/include/amirror_media.h`).

use core_rt::{SpscAudioRing, DEFAULT_RAMP_FRAMES, DEFAULT_STEREO_SAMPLES};
use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

#[allow(dead_code, clippy::redundant_static_lifetimes)]
pub mod spina_defaults {
    include!("../../generated/spina_defaults.rs");
}

pub const SPINA_KERNEL_ABI_VERSION: u32 = 1;
pub const AMIRROR_MEDIA_ABI_VERSION: u32 = 1;

pub const OK: i32 = 0;
pub const ERR_NULL_PTR: i32 = -1;
pub const ERR_PANIC: i32 = -2;
pub const ERR_INVALID_ARG: i32 = -3;

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SpinaBuf {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
}

impl SpinaBuf {
    fn empty() -> Self {
        Self {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        }
    }

    fn from_vec(mut data: Vec<u8>) -> Self {
        let len = data.len();
        let cap = data.capacity();
        if cap == 0 {
            return Self::empty();
        }
        let ptr = data.as_mut_ptr();
        std::mem::forget(data);
        Self { ptr, len, cap }
    }
}

pub struct SpinaKernelHandle {
    session_id: u64,
    audio_ring: Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>,
}

static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);
static AUDIO_SESSIONS: OnceLock<Mutex<BTreeMap<u64, Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>>>> =
    OnceLock::new();

fn audio_registry() -> &'static Mutex<BTreeMap<u64, Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>>> {
    AUDIO_SESSIONS.get_or_init(|| Mutex::new(BTreeMap::new()))
}

fn json_escape(input: &str, out: &mut String) {
    for ch in input.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
}

fn write_opt_f64(val: Option<f64>, out: &mut String) {
    match val {
        Some(v) if v.is_finite() => {
            let _ = write!(out, "{v}");
        }
        _ => out.push_str("null"),
    }
}

fn snapshot_json(session_id: u64) -> String {
    let mut out = String::with_capacity(384);
    out.push_str("{\"abi_version\":");
    let _ = write!(out, "{SPINA_KERNEL_ABI_VERSION}");
    out.push_str(",\"media_abi_version\":");
    let _ = write!(out, "{}", spina_defaults::DEFAULT_MEDIA_ABI_VERSION);
    out.push_str(",\"session_id\":");
    let _ = write!(out, "{session_id}");
    out.push_str(",\"defaults\":{\"mirror_video_quality\":\"");
    json_escape(spina_defaults::DEFAULT_MIRROR_VIDEO_QUALITY, &mut out);
    out.push_str("\",\"mirror_fps\":");
    let _ = write!(out, "{}", spina_defaults::DEFAULT_MIRROR_FPS);
    out.push_str(",\"mirror_audio_enabled\":");
    out.push_str(if spina_defaults::DEFAULT_MIRROR_AUDIO_ENABLED {
        "true"
    } else {
        "false"
    });
    out.push_str(",\"mirror_display_id\":");
    let _ = write!(out, "{}", spina_defaults::DEFAULT_MIRROR_DISPLAY_ID);
    out.push_str(",\"mirror_auto_reconnect\":");
    out.push_str(if spina_defaults::DEFAULT_MIRROR_AUTO_RECONNECT {
        "true"
    } else {
        "false"
    });
    out.push_str(",\"mirror_clipboard_sync_mode\":\"");
    json_escape(spina_defaults::DEFAULT_MIRROR_CLIPBOARD_SYNC_MODE, &mut out);
    out.push_str("\",\"mirror_keep_phone_screen_awake\":");
    out.push_str(if spina_defaults::DEFAULT_MIRROR_KEEP_PHONE_SCREEN_AWAKE {
        "true"
    } else {
        "false"
    });
    out.push_str(",\"mirror_window_zoom\":");
    write_opt_f64(spina_defaults::DEFAULT_MIRROR_WINDOW_ZOOM, &mut out);
    out.push_str(",\"app_keep_running_in_tray\":");
    out.push_str(if spina_defaults::DEFAULT_APP_KEEP_RUNNING_IN_TRAY {
        "true"
    } else {
        "false"
    });
    out.push_str(",\"max_clipboard_bytes\":");
    let _ = write!(out, "{}", spina_defaults::DEFAULT_MAX_CLIPBOARD_BYTES);
    out.push_str("}}");
    out
}

/// SAFETY: Caller must provide a valid writable `out_buf` pointer.
unsafe fn set_out_buf(out_buf: *mut SpinaBuf, data: Vec<u8>) {
    if !out_buf.is_null() {
        *out_buf = SpinaBuf::from_vec(data);
    }
}

#[no_mangle]
pub extern "C" fn spina_kernel_abi_version() -> u32 {
    SPINA_KERNEL_ABI_VERSION
}

#[no_mangle]
pub extern "C" fn amirror_media_abi_version() -> u32 {
    AMIRROR_MEDIA_ABI_VERSION
}

/// Opens a new kernel handle and writes the initial JSON snapshot into `out_buf`.
///
/// # Safety
/// `out_handle` and `out_buf` must be valid, writable, non-aliasing pointers.
/// When `cfg_len > 0`, `cfg_ptr` must be valid for reading `cfg_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_open(
    cfg_ptr: *const u8,
    cfg_len: usize,
    out_handle: *mut *mut SpinaKernelHandle,
    out_buf: *mut SpinaBuf,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if out_handle.is_null() || out_buf.is_null() {
            return ERR_NULL_PTR;
        }
        *out_handle = ptr::null_mut();
        *out_buf = SpinaBuf::empty();
        if cfg_len > 0 {
            if cfg_ptr.is_null() {
                return ERR_NULL_PTR;
            }
            let cfg_bytes = std::slice::from_raw_parts(cfg_ptr, cfg_len);
            if std::str::from_utf8(cfg_bytes).is_err() {
                return ERR_INVALID_ARG;
            }
        }
        let Some(ring) = SpscAudioRing::<DEFAULT_STEREO_SAMPLES>::new(DEFAULT_RAMP_FRAMES) else {
            return ERR_INVALID_ARG;
        };
        let audio_ring = Arc::new(ring);
        let session_id = NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed);
        if let Ok(mut reg) = audio_registry().lock() {
            reg.insert(session_id, Arc::clone(&audio_ring));
        } else {
            return ERR_PANIC;
        }
        let handle = Box::new(SpinaKernelHandle {
            session_id,
            audio_ring,
        });
        let snap = snapshot_json(session_id);
        *out_handle = Box::into_raw(handle);
        set_out_buf(out_buf, snap.into_bytes());
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

/// Dispatches a JSON command envelope (Phase 0 skeleton returns ack + current session id).
///
/// # Safety
/// `handle` must be a live handle returned by `spina_kernel_open`, `out_buf` must be writable,
/// and when `cmd_len > 0`, `cmd_ptr` must be valid for reading `cmd_len` bytes.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_dispatch(
    handle: *mut SpinaKernelHandle,
    cmd_ptr: *const u8,
    cmd_len: usize,
    out_buf: *mut SpinaBuf,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_buf.is_null() {
            return ERR_NULL_PTR;
        }
        *out_buf = SpinaBuf::empty();
        if cmd_len > 0 {
            if cmd_ptr.is_null() {
                return ERR_NULL_PTR;
            }
            let cmd_bytes = std::slice::from_raw_parts(cmd_ptr, cmd_len);
            if std::str::from_utf8(cmd_bytes).is_err() {
                return ERR_INVALID_ARG;
            }
        }
        let h = &*handle;
        let ack = format!("{{\"ok\":true,\"session_id\":{}}}", h.session_id);
        set_out_buf(out_buf, ack.into_bytes());
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

/// Returns the canonical JSON-lossless state snapshot containing `SpinaDefaults`.
///
/// # Safety
/// `handle` must be a live handle returned by `spina_kernel_open` and `out_buf` must be writable.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_snapshot(
    handle: *mut SpinaKernelHandle,
    out_buf: *mut SpinaBuf,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_buf.is_null() {
            return ERR_NULL_PTR;
        }
        let h = &*handle;
        set_out_buf(out_buf, snapshot_json(h.session_id).into_bytes());
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

/// Polls queued effects (Phase 0 skeleton returns an empty JSON array).
///
/// # Safety
/// `handle` must be a live handle returned by `spina_kernel_open` and `out_buf` must be writable.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_poll_effects(
    handle: *mut SpinaKernelHandle,
    _max_items: u32,
    out_buf: *mut SpinaBuf,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_buf.is_null() {
            return ERR_NULL_PTR;
        }
        let _ = &*handle;
        set_out_buf(out_buf, b"[]".to_vec());
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

/// Closes a handle previously returned by `spina_kernel_open`.
///
/// # Safety
/// `handle` must be null or a live handle returned once by `spina_kernel_open`.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_close(handle: *mut SpinaKernelHandle) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() {
            return;
        }
        let boxed = Box::from_raw(handle);
        if let Ok(mut reg) = audio_registry().lock() {
            reg.remove(&boxed.session_id);
        }
        let _ = &boxed.audio_ring;
    }));
}

/// Frees a buffer previously allocated by this library.
///
/// # Safety
/// `buf` must have been produced by this library and freed at most once.
#[no_mangle]
pub unsafe extern "C" fn spina_buf_free(buf: SpinaBuf) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !buf.ptr.is_null() && buf.cap > 0 {
            let _ = Vec::from_raw_parts(buf.ptr, buf.len, buf.cap);
        }
    }));
}

/// Real-time audio pull entry point matching `core/amirror-ffi/include/amirror_media.h`.
/// Returns the number of live stereo frames copied; remaining frames are zero-filled.
///
/// # Safety
/// `out_interleaved` must be valid for writing `frames * 2` `f32` samples.
#[no_mangle]
pub unsafe extern "C" fn amirror_audio_read(
    session_id: u64,
    out_interleaved: *mut f32,
    frames: u32,
) -> u32 {
    catch_unwind(AssertUnwindSafe(|| {
        if out_interleaved.is_null() || frames == 0 {
            return 0;
        }
        let sample_count = (frames as usize).saturating_mul(2);
        let out = std::slice::from_raw_parts_mut(out_interleaved, sample_count);
        let ring = audio_registry()
            .lock()
            .ok()
            .and_then(|reg| reg.get(&session_id).cloned());
        if let Some(ring) = ring {
            let live_samples = ring.read_interleaved(out);
            (live_samples >> 1) as u32
        } else {
            out.fill(0.0);
            0
        }
    }))
    .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe fn take_string(buf: SpinaBuf) -> String {
        let s = if buf.ptr.is_null() || buf.len == 0 {
            String::new()
        } else {
            String::from_utf8(std::slice::from_raw_parts(buf.ptr, buf.len).to_vec())
                .expect("valid UTF-8")
        };
        spina_buf_free(buf);
        s
    }

    #[test]
    fn cabi_lifecycle_and_defaults_snapshot() {
        assert_eq!(spina_kernel_abi_version(), 1);
        assert_eq!(amirror_media_abi_version(), 1);

        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut buf = SpinaBuf::empty();
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut buf), OK);
            assert!(!handle.is_null());
            let open_json = take_string(buf);
            assert!(open_json.contains("\"mirror_video_quality\":\"Balanced\""));
            assert!(open_json.contains("\"mirror_fps\":60"));
            assert!(open_json.contains("\"mirror_window_zoom\":null"));
            assert!(open_json.contains("\"max_clipboard_bytes\":262130"));

            let session_id = (*handle).session_id;
            let pushed = (*handle).audio_ring.write_interleaved(&[0.25, -0.25, 0.5, -0.5]);
            assert_eq!(pushed, 4);

            let mut pcm = [0.0_f32; 8];
            let live_frames = amirror_audio_read(session_id, pcm.as_mut_ptr(), 4);
            assert_eq!(live_frames, 2);
            assert_eq!(pcm, [0.25, -0.25, 0.5, -0.5, 0.0, 0.0, 0.0, 0.0]);

            let cmd = br#"{"op":"ping"}"#;
            assert_eq!(
                spina_kernel_dispatch(handle, cmd.as_ptr(), cmd.len(), &mut buf),
                OK
            );
            assert!(take_string(buf).contains("\"ok\":true"));

            assert_eq!(spina_kernel_snapshot(handle, &mut buf), OK);
            assert!(take_string(buf).contains("\"media_abi_version\":1"));

            assert_eq!(spina_kernel_poll_effects(handle, 8, &mut buf), OK);
            assert_eq!(take_string(buf), "[]");

            spina_kernel_close(handle);
            // Unknown/closed session fills silence safely.
            let mut after = [1.0_f32; 4];
            assert_eq!(amirror_audio_read(session_id, after.as_mut_ptr(), 2), 0);
            assert_eq!(after, [0.0; 4]);
        }
    }

    #[test]
    fn cabi_rejects_null_pointers_safely() {
        let mut buf = SpinaBuf::empty();
        unsafe {
            assert_eq!(
                spina_kernel_open(ptr::null(), 0, ptr::null_mut(), &mut buf),
                ERR_NULL_PTR
            );
            assert_eq!(
                spina_kernel_snapshot(ptr::null_mut(), &mut buf),
                ERR_NULL_PTR
            );
            assert_eq!(
                spina_kernel_dispatch(ptr::null_mut(), ptr::null(), 0, &mut buf),
                ERR_NULL_PTR
            );
            assert_eq!(
                spina_kernel_poll_effects(ptr::null_mut(), 4, &mut buf),
                ERR_NULL_PTR
            );
            spina_kernel_close(ptr::null_mut());
            spina_buf_free(SpinaBuf::empty());
        }
    }
}

//! Hybrid FFI boundary for `aMirror` v2:
//! - Spina fixed 7-symbol `cabi-bytes` v1 control/state plane (`core/include/spina_kernel.h`).
//! - Zero-copy data-plane entry points (`core/amirror-ffi/include/amirror_media.h`).

pub mod app_launch;
pub mod clip_agent_ops;
pub mod core_ops;
pub mod media;
pub mod media_callbacks;
pub mod media_input;
pub mod media_recording;
pub mod media_streams;
pub mod phase3_cast_ops;
pub mod phase3_dispatch;

pub use media_input::amirror_session_set_clipboard_privacy;

use amirror_adb::{AdbClient, AdbRequest, DEFAULT_MAX_OUTPUT_BYTES};
use amirror_core::{defaults, DeviceHubState, HubCommand};
use core_rt::{SpscAudioRing, DEFAULT_STEREO_SAMPLES};
use serde::Deserialize;
use std::collections::BTreeMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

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
    audio_slot: usize,
    audio_ring: Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>,
    adb: Arc<AdbClient>,
    hub: Mutex<DeviceHubState>,
}

static NEXT_SESSION_ID: AtomicU64 = AtomicU64::new(1);
static ADB_CLIENTS: OnceLock<Mutex<BTreeMap<u64, Arc<AdbClient>>>> = OnceLock::new();

pub(crate) fn next_session_id() -> u64 {
    NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed)
}

pub(crate) fn adb_registry() -> &'static Mutex<BTreeMap<u64, Arc<AdbClient>>> {
    ADB_CLIENTS.get_or_init(|| Mutex::new(BTreeMap::new()))
}

#[derive(Deserialize)]
struct OpenConfig {
    #[serde(default)]
    profile_path: Option<String>,
}

#[derive(Deserialize)]
struct AdbExecPayload {
    #[serde(default)]
    request_id: Option<u64>,
    adb_path: String,
    #[serde(default = "default_host")]
    host: String,
    #[serde(default = "default_port")]
    port: u16,
    #[serde(default = "default_true")]
    pin_host: bool,
    #[serde(default)]
    args: Vec<String>,
    #[serde(default)]
    stdin_b64: Option<String>,
    #[serde(default = "default_timeout_ms")]
    timeout_ms: u64,
    #[serde(default = "default_max_bytes")]
    max_bytes: usize,
}

#[derive(Deserialize)]
struct AdbBgHandlePayload {
    handle: u64,
}

#[derive(Deserialize)]
struct AdbPropOpenPayload {
    adb_path: String,
    #[serde(default = "default_port")]
    port: u16,
    #[serde(default)]
    target_args: Vec<String>,
    query: String,
    delimiter_count: usize,
    #[serde(default = "default_prop_timeout_ms")]
    timeout_ms: u64,
}

#[derive(Deserialize)]
struct AdbPropPingPayload {
    handle: u64,
    #[serde(default = "default_ping_timeout_ms")]
    timeout_ms: u64,
}

fn default_host() -> String {
    "127.0.0.1".to_string()
}
fn default_port() -> u16 {
    5037
}
fn default_true() -> bool {
    true
}
fn default_timeout_ms() -> u64 {
    15_000
}
fn default_prop_timeout_ms() -> u64 {
    4_000
}
fn default_ping_timeout_ms() -> u64 {
    1_000
}
fn default_max_bytes() -> usize {
    DEFAULT_MAX_OUTPUT_BYTES
}

mod b64 {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

    pub fn encode(input: &[u8]) -> String {
        let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
        let mut i = 0;
        while i < input.len() {
            let b0 = input[i] as u32;
            let b1 = if i + 1 < input.len() {
                input[i + 1] as u32
            } else {
                0
            };
            let b2 = if i + 2 < input.len() {
                input[i + 2] as u32
            } else {
                0
            };
            let triple = (b0 << 16) | (b1 << 8) | b2;
            out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
            out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
            if i + 1 < input.len() {
                out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
            } else {
                out.push('=');
            }
            if i + 2 < input.len() {
                out.push(TABLE[(triple & 0x3f) as usize] as char);
            } else {
                out.push('=');
            }
            i += 3;
        }
        out
    }

    fn val(b: u8) -> Option<u32> {
        match b {
            b'A'..=b'Z' => Some((b - b'A') as u32),
            b'a'..=b'z' => Some((b - b'a' + 26) as u32),
            b'0'..=b'9' => Some((b - b'0' + 52) as u32),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }

    pub fn decode(input: &str) -> Result<Vec<u8>, String> {
        let clean: Vec<u8> = input
            .bytes()
            .filter(|b| !b.is_ascii_whitespace())
            .collect();
        if clean.is_empty() {
            return Ok(Vec::new());
        }
        if !clean.len().is_multiple_of(4) {
            return Err("invalid base64 length".to_string());
        }
        let mut out = Vec::with_capacity((clean.len() / 4) * 3);
        let mut i = 0;
        while i < clean.len() {
            let c0 = val(clean[i]).ok_or_else(|| "invalid base64 byte".to_string())?;
            let c1 = val(clean[i + 1]).ok_or_else(|| "invalid base64 byte".to_string())?;
            let p2 = clean[i + 2] == b'=';
            let p3 = clean[i + 3] == b'=';
            let c2 = if p2 {
                0
            } else {
                val(clean[i + 2]).ok_or_else(|| "invalid base64 byte".to_string())?
            };
            let c3 = if p3 {
                0
            } else {
                val(clean[i + 3]).ok_or_else(|| "invalid base64 byte".to_string())?
            };
            let triple = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
            out.push(((triple >> 16) & 0xff) as u8);
            if !p2 {
                out.push(((triple >> 8) & 0xff) as u8);
            }
            if !p3 {
                out.push((triple & 0xff) as u8);
            }
            i += 4;
        }
        Ok(out)
    }
}

fn snapshot_value(session_id: u64, epoch: u64, suppress: bool) -> serde_json::Value {
    let audio_codec = amirror_scrcpy::active_audio_codec().as_str();
    let opus_supported = matches!(
        amirror_scrcpy::opus_support_status(),
        amirror_scrcpy::AudioStatus::Supported
    );
    serde_json::json!({
        "abi_version": SPINA_KERNEL_ABI_VERSION,
        "media_abi_version": defaults::DEFAULT_MEDIA_ABI_VERSION,
        "audio_codec": audio_codec,
        "opus_supported": opus_supported,
        "session_id": session_id,
        "adb_server_epoch": epoch,
        "suppress_auto_mirror": suppress,
        "defaults": {
            "mirror_video_quality": defaults::DEFAULT_MIRROR_VIDEO_QUALITY,
            "mirror_fps": defaults::DEFAULT_MIRROR_FPS,
            "mirror_audio_enabled": defaults::DEFAULT_MIRROR_AUDIO_ENABLED,
            "mirror_display_id": defaults::DEFAULT_MIRROR_DISPLAY_ID,
            "mirror_auto_reconnect": defaults::DEFAULT_MIRROR_AUTO_RECONNECT,
            "mirror_clipboard_sync_mode": defaults::DEFAULT_MIRROR_CLIPBOARD_SYNC_MODE,
            "mirror_keep_phone_screen_awake": defaults::DEFAULT_MIRROR_KEEP_PHONE_SCREEN_AWAKE,
            "mirror_window_zoom": defaults::DEFAULT_MIRROR_WINDOW_ZOOM,
            "app_keep_running_in_tray": defaults::DEFAULT_APP_KEEP_RUNNING_IN_TRAY,
            "max_clipboard_bytes": defaults::DEFAULT_MAX_CLIPBOARD_BYTES,
        }
    })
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
        let mut profile_path: Option<PathBuf> = None;
        if cfg_len > 0 {
            if cfg_ptr.is_null() {
                return ERR_NULL_PTR;
            }
            let cfg_bytes = std::slice::from_raw_parts(cfg_ptr, cfg_len);
            let Ok(cfg_str) = std::str::from_utf8(cfg_bytes) else {
                return ERR_INVALID_ARG;
            };
            if !cfg_str.trim().is_empty() {
                match serde_json::from_str::<OpenConfig>(cfg_str) {
                    Ok(cfg) => {
                        profile_path = cfg.profile_path.map(PathBuf::from);
                    }
                    Err(_) => return ERR_INVALID_ARG,
                }
            }
        }
        let session_id = NEXT_SESSION_ID.fetch_add(1, Ordering::Relaxed);
        let Some((audio_slot, audio_ring)) = media::claim_rt_audio_slot(session_id) else {
            return media::ERR_RESOURCE_EXHAUSTED;
        };
        let Ok(hub_state) = DeviceHubState::new(session_id, profile_path) else {
            media::release_rt_audio_slot(audio_slot, session_id);
            return ERR_PANIC;
        };
        let adb = Arc::clone(&hub_state.adb);
        if let Ok(mut areg) = adb_registry().lock() {
            areg.insert(session_id, Arc::clone(&adb));
        } else {
            media::release_rt_audio_slot(audio_slot, session_id);
            return ERR_PANIC;
        }
        let handle = Box::new(SpinaKernelHandle {
            session_id,
            audio_slot,
            audio_ring,
            adb,
            hub: Mutex::new(hub_state),
        });
        let snap = snapshot_value(session_id, 0, false).to_string();
        *out_handle = Box::into_raw(handle);
        set_out_buf(out_buf, snap.into_bytes());
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

fn dispatch_json(h: &SpinaKernelHandle, cmd_str: &str) -> Result<serde_json::Value, i32> {
    let raw: serde_json::Value = serde_json::from_str(cmd_str).map_err(|_| ERR_INVALID_ARG)?;
    let op = raw
        .get("op")
        .and_then(|v| v.as_str())
        .ok_or(ERR_INVALID_ARG)?;

    // Execute blocking ADB commands WITHOUT holding the hub mutex so concurrent
    // discovery/file-transfer/clipboard calls proceed in parallel.
    match op {
        "adb_exec" => {
            let p: AdbExecPayload = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
            let stdin_data = match p.stdin_b64 {
                Some(ref s) => Some(b64::decode(s).map_err(|_| ERR_INVALID_ARG)?),
                None => None,
            };
            let req = AdbRequest {
                adb_path: PathBuf::from(p.adb_path),
                host: p.host,
                port: p.port,
                pin_host: p.pin_host,
                args: p.args,
                stdin_data,
                timeout: Duration::from_millis(p.timeout_ms),
                max_output_bytes: if p.max_bytes == 0 {
                    DEFAULT_MAX_OUTPUT_BYTES
                } else {
                    p.max_bytes
                },
            };
            let resp = match p.request_id {
                Some(req_id) => h.adb.exec_blocking_with_id(req_id, &req),
                None => h.adb.exec_blocking(&req),
            };
            Ok(serde_json::json!({
                "ok": resp.error.is_none() && !resp.timed_out && !resp.cancelled,
                "status": resp.status,
                "stdout_b64": b64::encode(&resp.stdout),
                "stderr_b64": b64::encode(&resp.stderr),
                "timed_out": resp.timed_out,
                "cancelled": resp.cancelled,
                "stdout_truncated": resp.stdout_truncated,
                "stderr_truncated": resp.stderr_truncated,
                "error": resp.error,
            }))
        }
        "adb_bg_spawn" => {
            let p: AdbExecPayload = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
            let req = AdbRequest {
                adb_path: PathBuf::from(p.adb_path),
                host: p.host,
                port: p.port,
                pin_host: p.pin_host,
                args: p.args,
                stdin_data: None,
                timeout: Duration::from_millis(p.timeout_ms),
                max_output_bytes: DEFAULT_MAX_OUTPUT_BYTES,
            };
            match h.adb.spawn_background_blocking(&req) {
                Ok(id) => Ok(serde_json::json!({ "ok": true, "handle": id })),
                Err(e) => Ok(serde_json::json!({ "ok": false, "error": e })),
            }
        }
        "adb_bg_running" => {
            let p: AdbBgHandlePayload = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
            Ok(serde_json::json!({
                "ok": true,
                "running": h.adb.background_running_blocking(p.handle),
            }))
        }
        "adb_bg_stop" => {
            let p: AdbBgHandlePayload = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
            h.adb.stop_background_blocking(p.handle);
            Ok(serde_json::json!({ "ok": true }))
        }
        "adb_prop_open" => {
            let p: AdbPropOpenPayload = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
            match h.adb.prop_open_blocking(
                PathBuf::from(p.adb_path),
                p.port,
                p.target_args,
                &p.query,
                p.delimiter_count,
                Duration::from_millis(p.timeout_ms),
            ) {
                Ok((id, data)) => Ok(serde_json::json!({
                    "ok": true,
                    "handle": id,
                    "data_b64": b64::encode(&data),
                })),
                Err(e) => Ok(serde_json::json!({ "ok": false, "error": e })),
            }
        }
        "adb_prop_ping" => {
            let p: AdbPropPingPayload = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
            let alive = h
                .adb
                .prop_ping_blocking(p.handle, Duration::from_millis(p.timeout_ms));
            Ok(serde_json::json!({ "ok": true, "alive": alive }))
        }
        "adb_prop_close" => {
            let p: AdbBgHandlePayload = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
            h.adb.prop_close_blocking(p.handle);
            Ok(serde_json::json!({ "ok": true }))
        }
        "send_clipboard_text" => {
            let adb_path = raw.get("adb_path").and_then(|v| v.as_str()).ok_or(ERR_INVALID_ARG)?;
            let port = raw.get("port").and_then(|v| v.as_u64()).unwrap_or(5037) as u16;
            let serial = raw.get("serial").and_then(|v| v.as_str()).ok_or(ERR_INVALID_ARG)?;
            let jar_path = raw
                .get("server_jar_path")
                .and_then(|v| v.as_str())
                .ok_or(ERR_INVALID_ARG)?;
            let text = raw.get("text").and_then(|v| v.as_str()).ok_or(ERR_INVALID_ARG)?;
            let paste = raw.get("paste").and_then(|v| v.as_bool()).unwrap_or(true);
            match media_input::send_clipboard_text_standalone(
                &h.adb, adb_path, port, serial, jar_path, text, paste,
            ) {
                Ok(()) => Ok(serde_json::json!({ "ok": true })),
                Err(e) => Ok(serde_json::json!({ "ok": false, "error": e })),
            }
        }
        _ => {
            if let Some(res) = core_ops::dispatch_core_op(h, op, &raw) {
                return res;
            }
            if let Some(res) = clip_agent_ops::dispatch_clip_agent_op(h, op, &raw) {
                return res;
            }
            if let Some(res) = phase3_dispatch::dispatch_phase3_op(h, op, &raw) {
                return res;
            }
            let cmd: HubCommand = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
            let mut hub = h.hub.lock().map_err(|_| ERR_PANIC)?;
            Ok(hub.apply(cmd))
        }
    }
}

/// Dispatches a JSON-lossless command envelope into `amirror-core` / `amirror-adb`.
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
        if cmd_len == 0 || cmd_ptr.is_null() {
            return if cmd_ptr.is_null() && cmd_len > 0 {
                ERR_NULL_PTR
            } else {
                ERR_INVALID_ARG
            };
        }
        let cmd_bytes = std::slice::from_raw_parts(cmd_ptr, cmd_len);
        let Ok(cmd_str) = std::str::from_utf8(cmd_bytes) else {
            return ERR_INVALID_ARG;
        };
        let h = &*handle;
        match dispatch_json(h, cmd_str) {
            Ok(val) => {
                set_out_buf(out_buf, val.to_string().into_bytes());
                OK
            }
            Err(code) => code,
        }
    }))
    .unwrap_or(ERR_PANIC)
}

/// Returns the canonical JSON-lossless state snapshot containing `SpinaDefaults` and hub epoch.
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
        let (epoch, suppress) = match h.hub.lock() {
            Ok(mut hub) => {
                hub.drain_track_notifications();
                (hub.adb_server_epoch, hub.suppress_auto_mirror != 0)
            }
            Err(_) => return ERR_PANIC,
        };
        set_out_buf(
            out_buf,
            snapshot_value(h.session_id, epoch, suppress)
                .to_string()
                .into_bytes(),
        );
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

/// Polls queued effects (such as `devices_changed` / `adb_restarted` events).
///
/// # Safety
/// `handle` must be a live handle returned by `spina_kernel_open` and `out_buf` must be writable.
#[no_mangle]
pub unsafe extern "C" fn spina_kernel_poll_effects(
    handle: *mut SpinaKernelHandle,
    max_items: u32,
    out_buf: *mut SpinaBuf,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if handle.is_null() || out_buf.is_null() {
            return ERR_NULL_PTR;
        }
        let h = &*handle;
        let effects = match h.hub.lock() {
            Ok(mut hub) => hub.poll_effects(max_items as usize),
            Err(_) => return ERR_PANIC,
        };
        let encoded = serde_json::to_vec(&effects).unwrap_or_else(|_| b"[]".to_vec());
        set_out_buf(out_buf, encoded);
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
        clip_agent_ops::stop_agents_for_handle(boxed.session_id);
        phase3_cast_ops::stop_cast_listeners_for_handle(boxed.session_id);
        media::cleanup_session_media(boxed.session_id);
        boxed.adb.shutdown_all();
        media::release_rt_audio_slot(boxed.audio_slot, boxed.session_id);
        if let Ok(mut areg) = adb_registry().lock() {
            areg.remove(&boxed.session_id);
        }
        let _ = &boxed.audio_ring;
    }));
}

/// Cancels an in-flight `adb_exec` command by `request_id` across active kernel sessions.
#[no_mangle]
pub extern "C" fn amirror_adb_cancel(request_id: u64) -> bool {
    catch_unwind(AssertUnwindSafe(|| {
        if request_id == 0 {
            return false;
        }
        let clients: Vec<Arc<AdbClient>> = adb_registry()
            .lock()
            .map(|m| m.values().cloned().collect())
            .unwrap_or_default();
        let mut any = false;
        for client in clients {
            if client.cancel_request(request_id) {
                any = true;
            }
        }
        any
    }))
    .unwrap_or(false)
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

/// Scalar-argument buffer free helper for dynamic `dlsym` loaders without C struct import.
///
/// # Safety
/// `(ptr, len, cap)` must have been produced by this library and freed at most once.
#[no_mangle]
pub unsafe extern "C" fn amirror_buf_free_parts(ptr: *mut u8, len: usize, cap: usize) {
    spina_buf_free(SpinaBuf { ptr, len, cap });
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
        media::rt_audio_read_lockfree(session_id, out)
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
    fn cabi_lifecycle_dispatch_and_defaults_snapshot() {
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
            if cfg!(feature = "audio-opus") {
                assert!(open_json.contains("\"audio_codec\":\"opus\""));
                assert!(open_json.contains("\"opus_supported\":true"));
            } else {
                assert!(open_json.contains("\"audio_codec\":\"raw\""));
                assert!(open_json.contains("\"opus_supported\":false"));
            }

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

            let route_cmd = br#"{"op":"route_select_pair","iface_a":2,"ip_a":1,"iface_b":1,"ip_b":1}"#;
            assert_eq!(
                spina_kernel_dispatch(handle, route_cmd.as_ptr(), route_cmd.len(), &mut buf),
                OK
            );
            assert!(take_string(buf).contains("\"decision\":2"));

            let zoom_cmd = br#"{"op":"zoom_next_step","direction":1,"current_pm":1000}"#;
            assert_eq!(
                spina_kernel_dispatch(handle, zoom_cmd.as_ptr(), zoom_cmd.len(), &mut buf),
                OK
            );
            assert!(take_string(buf).contains("\"step_pm\":1250"));

            assert_eq!(spina_kernel_snapshot(handle, &mut buf), OK);
            assert!(take_string(buf).contains("\"media_abi_version\":1"));

            assert_eq!(spina_kernel_poll_effects(handle, 8, &mut buf), OK);
            assert_eq!(take_string(buf), "[]");

            spina_kernel_close(handle);
            let mut after = [1.0_f32; 4];
            assert_eq!(amirror_audio_read(session_id, after.as_mut_ptr(), 2), 0);
            assert_eq!(after, [0.0; 4]);
        }
    }

    #[test]
    fn base64_roundtrip() {
        for raw in [&b""[..], b"a", b"ab", b"abc", b"\x00\xff\x80\x01hello"] {
            let enc = b64::encode(raw);
            assert_eq!(b64::decode(&enc).expect("decode"), raw);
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

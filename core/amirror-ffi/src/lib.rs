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
pub mod session_ops;

pub use media_input::amirror_session_set_clipboard_privacy;

use amirror_adb::{AdbClient, AdbRequest, DEFAULT_MAX_OUTPUT_BYTES};
use amirror_core::{defaults, protocol, AppController, HubCommand};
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
    pub(crate) controller: AppController,
}

impl SpinaKernelHandle {
    /// Advances `state_rev`, ORs `bits` into `dirty_mask`, and wakes any registered
    /// effect-wakeup callback strictly outside all mutexes.
    pub(crate) fn bump_state(&self, bits: u64) -> (u64, u64) {
        self.controller.bump_state(bits)
    }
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

fn defaults_json() -> serde_json::Value {
    serde_json::json!({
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
    })
}

fn snapshot_value(
    session_id: u64,
    epoch: u64,
    suppress: bool,
    state_rev: u64,
    dirty_mask: u64,
) -> serde_json::Value {
    let audio_codec = amirror_scrcpy::active_audio_codec().as_str();
    let opus_supported = matches!(
        amirror_scrcpy::opus_support_status(),
        amirror_scrcpy::AudioStatus::Supported
    );
    serde_json::json!({
        "abi_version": SPINA_KERNEL_ABI_VERSION,
        "media_abi_version": defaults::DEFAULT_MEDIA_ABI_VERSION,
        "state_rev": state_rev,
        "dirty_mask": dirty_mask,
        "audio_codec": audio_codec,
        "opus_supported": opus_supported,
        "session_id": session_id,
        "adb_server_epoch": epoch,
        "suppress_auto_mirror": suppress,
        "defaults": defaults_json(),
    })
}

fn mutation_dirty_bits(op: &str, val: &serde_json::Value) -> u64 {
    if val.get("ok").and_then(|v| v.as_bool()) == Some(false) {
        return 0;
    }
    match op {
        "adb_cancel" => {
            if val.get("cancelled").and_then(|v| v.as_bool()) == Some(true) {
                protocol::DIRTY_DEVICES
            } else {
                0
            }
        }
        "adb_unmute_remote_submix" => {
            if val.get("unmute_attempted").and_then(|v| v.as_bool()) == Some(true) {
                protocol::DIRTY_SESSIONS
            } else {
                0
            }
        }
        "cast_trust_forget" => {
            if val.get("removed").and_then(|v| v.as_bool()) == Some(true) {
                protocol::DIRTY_CAST
            } else {
                0
            }
        }
        "track_reset"
        | "track_step"
        | "track_stream_start"
        | "track_stream_stop"
        | "device_refresh"
        | "device_start_tracking"
        | "device_stop_tracking"
        | "device_select"
        | "device_enable_wifi"
        | "session_set_audio"
        | "session_focus"
        | "files_drop"
        | "apps_refresh"
        | "apps_toggle_favorite"
        | "notify_start_polling"
        | "notify_stop_polling"
        | "clipboard_set_capability"
        | "clipboard_host_changed"
        | "clip_suppress_echo"
        | "clip_push_image"
        | "clip_agent_start"
        | "clip_agent_stop"
        | "files_queue_pull"
        | "files_queue_push"
        | "files_queue_cancel" => 0,
        "profile_set" => protocol::DIRTY_PREFS,
        "send_clipboard_text"
        | "clip_set_session_privacy" => protocol::DIRTY_CLIPBOARD,
        "launch_app" => protocol::DIRTY_APPS,
        _ => protocol::dirty_mask_for_op(op),
    }
}

/// Handles `snapshot_slice` (`{ "op": "snapshot_slice", "mask"?: u64, "clear"?: bool }`).
/// When `clear` is `true`, requested bits are cleared atomically *before* reading hub/prefs
/// state so concurrent writes between clear and read remain set for the next wakeup.
fn handle_snapshot_slice(h: &SpinaKernelHandle, raw: &serde_json::Value) -> Result<serde_json::Value, i32> {
    let req_mask = match raw.get("mask") {
        None | Some(serde_json::Value::Null) => protocol::DIRTY_ALL,
        Some(v) => v.as_u64().ok_or(ERR_INVALID_ARG)? & protocol::DIRTY_ALL,
    };
    let clear = match raw.get("clear") {
        None | Some(serde_json::Value::Null) => false,
        Some(v) => v.as_bool().ok_or(ERR_INVALID_ARG)?,
    };

    let (prev_dirty, cleared_mask) = if clear && req_mask != 0 {
        h.controller.clear_dirty_bits(req_mask)
    } else {
        (h.controller.dirty_mask(), 0)
    };

    let prefs_snap = if (req_mask & protocol::DIRTY_PREFS) != 0 {
        let hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
        Some(hub.profiles.snapshot_versioned())
    } else {
        None
    };

    let dev_slice = if (req_mask & protocol::DIRTY_DEVICES) != 0 {
        Some(h.controller.devices_slice())
    } else {
        None
    };

    let (epoch, suppress) = match dev_slice.as_ref() {
        Some(ds) => (ds.adb_server_epoch, ds.suppress_auto_mirror),
        None => h.controller.device_header_state(),
    };
    let state_rev = h.controller.state_rev();
    let current_dirty = h.controller.dirty_mask();

    let mut slices = serde_json::Map::new();
    slices.insert(
        "header".to_string(),
        serde_json::json!({
            "state_rev": state_rev,
            "dirty_mask": current_dirty,
            "abi_version": SPINA_KERNEL_ABI_VERSION,
            "media_abi_version": defaults::DEFAULT_MEDIA_ABI_VERSION,
            "session_id": h.session_id,
            "adb_server_epoch": epoch,
            "suppress_auto_mirror": suppress,
        }),
    );
    if let Some(ds) = dev_slice {
        slices.insert(
            "devices".to_string(),
            serde_json::to_value(ds).map_err(|_| ERR_PANIC)?,
        );
    }
    if (req_mask & protocol::DIRTY_SESSIONS) != 0 {
        let audio_codec = amirror_scrcpy::active_audio_codec().as_str();
        let opus_supported = matches!(
            amirror_scrcpy::opus_support_status(),
            amirror_scrcpy::AudioStatus::Supported
        );
        let sess_slice = h.controller.sessions_slice(audio_codec, opus_supported);
        slices.insert(
            "sessions".to_string(),
            serde_json::to_value(sess_slice).map_err(|_| ERR_PANIC)?,
        );
    }
    if let Some(res) = prefs_snap {
        let prefs_val = match res {
            Ok((schema_version, global, profiles)) => serde_json::json!({
                "ok": true,
                "schema_version": schema_version,
                "global": global,
                "profiles": profiles,
            }),
            Err(error) => serde_json::json!({
                "ok": false,
                "schema_version": 0,
                "error": error,
            }),
        };
        slices.insert("prefs".to_string(), prefs_val);
    }
    if (req_mask & protocol::DIRTY_FILES) != 0 {
        let (queue_rev, files_slice) = h.controller.files().snapshot_files_slice_with_rev();
        let mut f_val = serde_json::to_value(files_slice).map_err(|_| ERR_PANIC)?;
        if let Some(obj) = f_val.as_object_mut() {
            obj.insert("queue_rev".to_string(), serde_json::json!(queue_rev));
        }
        slices.insert("files".to_string(), f_val);
    }
    if (req_mask & protocol::DIRTY_APPS) != 0 {
        slices.insert(
            "apps".to_string(),
            serde_json::to_value(h.controller.apps_slice()).map_err(|_| ERR_PANIC)?,
        );
    }
    if (req_mask & protocol::DIRTY_NOTIFY) != 0 {
        slices.insert(
            "notify".to_string(),
            serde_json::to_value(h.controller.notify_slice()).map_err(|_| ERR_PANIC)?,
        );
    }
    if (req_mask & protocol::DIRTY_CLIPBOARD) != 0 {
        slices.insert(
            "clipboard".to_string(),
            serde_json::to_value(h.controller.clipboard_slice()).map_err(|_| ERR_PANIC)?,
        );
    }
    for (key, bit) in [
        ("cast", protocol::DIRTY_CAST),
        ("banners", protocol::DIRTY_BANNERS),
    ] {
        if (req_mask & bit) != 0 {
            slices.insert(
                key.to_string(),
                serde_json::json!({ "dirty": (prev_dirty & bit) != 0 }),
            );
        }
    }

    Ok(serde_json::json!({
        "ok": true,
        "state_rev": state_rev,
        "dirty_mask": current_dirty,
        "cleared_mask": cleared_mask,
        "mask": req_mask,
        "slices": slices,
    }))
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
        let Ok(controller) = AppController::new(
            session_id,
            profile_path,
            Arc::new(move |rev, mask| {
                media_callbacks::emit_effect_wakeup(session_id, rev, mask);
            }),
        ) else {
            media::release_rt_audio_slot(audio_slot, session_id);
            return ERR_PANIC;
        };
        let adb = Arc::clone(&controller.adb);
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
            controller,
        });
        let snap = snapshot_value(session_id, 0, false, 0, 0).to_string();
        *out_handle = Box::into_raw(handle);
        set_out_buf(out_buf, snap.into_bytes());
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

fn dispatch_json(h: &SpinaKernelHandle, cmd_str: &str) -> Result<serde_json::Value, i32> {
    let raw: serde_json::Value = serde_json::from_str(cmd_str).map_err(|_| ERR_INVALID_ARG)?;
    let op_owned = raw
        .get("op")
        .and_then(|v| v.as_str())
        .ok_or(ERR_INVALID_ARG)?
        .to_string();
    let op = op_owned.as_str();

    // Execute blocking ADB commands WITHOUT holding the hub mutex so concurrent
    // discovery/file-transfer/clipboard calls proceed in parallel.
    let result: Result<serde_json::Value, i32> = match op {
        "snapshot_slice" => return handle_snapshot_slice(h, &raw),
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
        "device_refresh" => {
            let adb_path = raw
                .get("adb_path")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("adb"));
            let port = match raw.get("port") {
                None | Some(serde_json::Value::Null) => 5037u16,
                Some(v) => v.as_u64().and_then(|p| u16::try_from(p).ok()).ok_or(ERR_INVALID_ARG)?,
            };
            let timeout_ms = raw
                .get("timeout_ms")
                .and_then(|v| v.as_u64())
                .filter(|&n| n > 0)
                .unwrap_or(5_000)
                .clamp(500, 120_000);
            let enrich_serial = raw.get("enrich_serial").and_then(|v| v.as_bool()).unwrap_or(false);
            let enrich_battery = raw.get("enrich_battery").and_then(|v| v.as_bool()).unwrap_or(false);
            let (ok, slice) = h.controller.device_refresh(
                adb_path,
                port,
                Duration::from_millis(timeout_ms),
                enrich_serial,
                enrich_battery,
            );
            let mut val = serde_json::to_value(slice).map_err(|_| ERR_PANIC)?;
            if let Some(obj) = val.as_object_mut() {
                obj.insert("ok".to_string(), serde_json::json!(ok));
            }
            Ok(val)
        }
        "device_start_tracking" => {
            let adb_path = raw
                .get("adb_path")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or(ERR_INVALID_ARG)?;
            let port = match raw.get("port") {
                None | Some(serde_json::Value::Null) => 5037u16,
                Some(v) => v.as_u64().and_then(|p| u16::try_from(p).ok()).ok_or(ERR_INVALID_ARG)?,
            };
            let battery_poll_secs = raw
                .get("battery_poll_secs")
                .and_then(|v| v.as_u64())
                .unwrap_or(30);
            let slice = h.controller.device_start_tracking(PathBuf::from(adb_path), port, battery_poll_secs);
            Ok(serde_json::json!({
                "ok": true,
                "tracking_active": slice.tracking_active,
                "adb_server_epoch": slice.adb_server_epoch,
                "suppress_auto_mirror": slice.suppress_auto_mirror,
            }))
        }
        "device_stop_tracking" => {
            let slice = h.controller.device_stop_tracking();
            Ok(serde_json::json!({
                "ok": true,
                "tracking_active": slice.tracking_active,
            }))
        }
        "device_select" => {
            let serial = match raw.get("serial") {
                None | Some(serde_json::Value::Null) => None,
                Some(v) => Some(v.as_str().ok_or(ERR_INVALID_ARG)?.to_string()),
            };
            let (selected_serial, changed) = h.controller.device_select(serial);
            Ok(serde_json::json!({
                "ok": true,
                "selected_serial": selected_serial,
                "changed": changed,
            }))
        }
        "device_enable_wifi" => {
            let adb_path = raw
                .get("adb_path")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| PathBuf::from("adb"));
            let port = match raw.get("port") {
                None | Some(serde_json::Value::Null) => 5037u16,
                Some(v) => v.as_u64().and_then(|p| u16::try_from(p).ok()).ok_or(ERR_INVALID_ARG)?,
            };
            let usb_serial = raw.get("usb_serial").and_then(|v| v.as_str()).ok_or(ERR_INVALID_ARG)?;
            let tcp_port = match raw.get("tcp_port") {
                None | Some(serde_json::Value::Null) => 5555u16,
                Some(v) => v.as_u64().and_then(|p| u16::try_from(p).ok()).ok_or(ERR_INVALID_ARG)?,
            };
            let retry_delays_ms = raw.get("retry_delays_ms").and_then(|v| v.as_array()).map(|arr| {
                arr.iter().filter_map(|x| x.as_u64()).collect::<Vec<_>>()
            });
            let res = h.controller.device_enable_wifi(adb_path, port, usb_serial, tcp_port, retry_delays_ms);
            serde_json::to_value(res).map_err(|_| ERR_PANIC)
        }
        "launch_route_eval" => {
            let initial_view = raw.get("initial_view").and_then(|v| v.as_str());
            let is_reopen = raw.get("is_reopen").and_then(|v| v.as_bool()).unwrap_or(false);
            let suppress_override = raw.get("suppress_auto_mirror").and_then(|v| v.as_bool());
            let override_devices: Option<Vec<protocol::DeviceSnapshotRow>> = match raw.get("devices") {
                None | Some(serde_json::Value::Null) => None,
                Some(v) => Some(serde_json::from_value(v.clone()).map_err(|_| ERR_INVALID_ARG)?),
            };
            let (route, distinct_count) = h.controller.launch_route_eval(
                initial_view,
                is_reopen,
                suppress_override,
                override_devices.as_deref(),
            );
            Ok(serde_json::json!({
                "ok": true,
                "kind": route.kind,
                "serial": route.serial,
                "suppressed": route.suppressed,
                "distinct_count": distinct_count,
            }))
        }
        _ => {
            if let Some(res) = core_ops::dispatch_core_op(h, op, &raw) {
                res
            } else if let Some(res) = session_ops::dispatch_session_op(h, op, &raw) {
                res
            } else if let Some(res) = clip_agent_ops::dispatch_clip_agent_op(h, op, &raw) {
                res
            } else if let Some(res) = phase3_dispatch::dispatch_phase3_op(h, op, &raw) {
                res
            } else {
                let cmd: HubCommand = serde_json::from_value(raw).map_err(|_| ERR_INVALID_ARG)?;
                h.controller.apply_hub_command(cmd).map_err(|_| ERR_PANIC)
            }
        }
    };
    let val = result?;
    let dirty = mutation_dirty_bits(op, &val);
    if dirty != 0 {
        h.bump_state(dirty);
    }
    Ok(val)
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
        let (epoch, suppress) = h.controller.device_header_state();
        let state_rev = h.controller.state_rev();
        let dirty_mask = h.controller.dirty_mask();
        set_out_buf(
            out_buf,
            snapshot_value(h.session_id, epoch, suppress, state_rev, dirty_mask)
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
        let effects = h.controller.poll_effects_json(max_items as usize);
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
        boxed.controller.shutdown();
        media::cleanup_session_media(boxed.session_id);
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

    #[test]
    fn effect_wakeup_drains_on_close_and_rejects_reentrant_unregister() {
        use std::sync::atomic::{AtomicBool, AtomicI32};
        use std::sync::{Barrier, Condvar};

        struct WakeupCtx {
            entered: Barrier,
            gate_mu: Mutex<bool>,
            gate_cv: Condvar,
            exited: AtomicBool,
            reentrant_rc: AtomicI32,
            last_rev: AtomicU64,
            last_mask: AtomicU64,
            session_id: u64,
            test_reentrant: AtomicBool,
        }

        impl WakeupCtx {
            fn release(&self) {
                if let Ok(mut open) = self.gate_mu.lock() {
                    *open = true;
                    self.gate_cv.notify_all();
                }
            }
            fn wait_gate(&self) {
                let Ok(mut open) = self.gate_mu.lock() else { return; };
                while !*open {
                    open = match self.gate_cv.wait(open) {
                        Ok(g) => g,
                        Err(p) => p.into_inner(),
                    };
                }
            }
        }

        unsafe extern "C" fn wakeup_cb(rev: u64, mask: u64, ud: *mut core::ffi::c_void) {
            let ctx = &*(ud as *const WakeupCtx);
            ctx.last_rev.store(rev, Ordering::Release);
            ctx.last_mask.store(mask, Ordering::Release);
            if ctx.test_reentrant.load(Ordering::Acquire) {
                let rc = media::amirror_set_effect_wakeup(ctx.session_id, None, ptr::null_mut());
                ctx.reentrant_rc.store(rc, Ordering::Release);
                return;
            }
            ctx.entered.wait();
            ctx.wait_gate();
            ctx.exited.store(true, Ordering::Release);
        }

        assert_eq!(
            media::amirror_set_effect_wakeup(0, Some(wakeup_cb), ptr::null_mut()),
            ERR_INVALID_ARG
        );

        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut buf = SpinaBuf::empty();
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut buf), OK);
            spina_buf_free(buf);
            let sid = (*handle).session_id;

            let ctx = Box::new(WakeupCtx {
                entered: Barrier::new(2),
                gate_mu: Mutex::new(false),
                gate_cv: Condvar::new(),
                exited: AtomicBool::new(false),
                reentrant_rc: AtomicI32::new(99),
                last_rev: AtomicU64::new(0),
                last_mask: AtomicU64::new(0),
                session_id: sid,
                test_reentrant: AtomicBool::new(true),
            });
            let ctx_ptr = &*ctx as *const WakeupCtx as *mut core::ffi::c_void;
            assert_eq!(media::amirror_set_effect_wakeup(sid, Some(wakeup_cb), ctx_ptr), OK);

            // Reentrant unregister from inside wakeup callback fails closed without deadlock.
            media_callbacks::emit_effect_wakeup(sid, 7, protocol::DIRTY_BANNERS);
            assert_eq!(ctx.reentrant_rc.load(Ordering::Acquire), ERR_INVALID_ARG);
            assert_eq!(ctx.last_rev.load(Ordering::Acquire), 7);
            assert_eq!(ctx.last_mask.load(Ordering::Acquire), protocol::DIRTY_BANNERS);

            // Concurrent double unregister: BOTH callers must block until callback exits (zero UAF).
            ctx.test_reentrant.store(false, Ordering::Release);
            let fire_unreg = std::thread::spawn(move || {
                media_callbacks::emit_effect_wakeup(sid, 42, protocol::DIRTY_PREFS);
            });
            ctx.entered.wait();
            let u1_done = Arc::new(AtomicBool::new(false));
            let u2_done = Arc::new(AtomicBool::new(false));
            let u1_flag = Arc::clone(&u1_done);
            let u2_flag = Arc::clone(&u2_done);
            let unreg1 = std::thread::spawn(move || {
                let rc = media::amirror_set_effect_wakeup(sid, None, ptr::null_mut());
                u1_flag.store(true, Ordering::Release);
                rc
            });
            let unreg2 = std::thread::spawn(move || {
                let rc = media::amirror_set_effect_wakeup(sid, None, ptr::null_mut());
                u2_flag.store(true, Ordering::Release);
                rc
            });
            std::thread::sleep(Duration::from_millis(40));
            assert!(!u1_done.load(Ordering::Acquire), "first unregister returned before drain");
            assert!(!u2_done.load(Ordering::Acquire), "second concurrent unregister returned before drain");
            ctx.release();
            assert_eq!(unreg1.join().expect("unreg1 join"), OK);
            assert_eq!(unreg2.join().expect("unreg2 join"), OK);
            assert!(ctx.exited.load(Ordering::Acquire));
            fire_unreg.join().expect("fire_unreg join");

            // Deterministic close-drain: spina_kernel_close cannot return until gate opens.
            *ctx.gate_mu.lock().unwrap() = false;
            ctx.exited.store(false, Ordering::Release);
            assert_eq!(media::amirror_set_effect_wakeup(sid, Some(wakeup_cb), ctx_ptr), OK);
            let fire_close = std::thread::spawn(move || {
                media_callbacks::emit_effect_wakeup(sid, 99, protocol::DIRTY_DEVICES);
            });
            ctx.entered.wait();
            let close_done = Arc::new(AtomicBool::new(false));
            let close_flag = Arc::clone(&close_done);
            let handle_addr = handle as usize;
            let close_thread = std::thread::spawn(move || {
                spina_kernel_close(handle_addr as *mut SpinaKernelHandle);
                close_flag.store(true, Ordering::Release);
            });
            std::thread::sleep(Duration::from_millis(40));
            assert!(
                !close_done.load(Ordering::Acquire),
                "spina_kernel_close MUST remain blocked while effect wakeup callback is in-flight"
            );
            ctx.release();
            close_thread.join().expect("close join");
            assert!(ctx.exited.load(Ordering::Acquire));
            fire_close.join().expect("fire_close join");
            drop(ctx);
        }
    }

    #[cfg(unix)]
    #[test]
    fn async_track_stream_notifies_effect_wakeup_without_polling() {
        use std::fs;
        use std::os::unix::fs::PermissionsExt;
        use std::sync::Condvar;

        struct AsyncWake {
            mu: Mutex<(u64, u64, u64)>,
            cv: Condvar,
        }
        unsafe extern "C" fn on_async_wake(rev: u64, mask: u64, ud: *mut core::ffi::c_void) {
            let st = &*(ud as *const AsyncWake);
            if let Ok(mut g) = st.mu.lock() {
                g.0 += 1;
                g.1 = rev;
                g.2 = mask;
                st.cv.notify_all();
            }
        }

        let dir = std::env::temp_dir().join(format!("amirror_async_wake_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("mkdir");
        let fake_adb = dir.join("fake-adb");
        fs::write(
            &fake_adb,
            "#!/bin/sh\nprintf '0010R3CR1234\\tdevice\\n'\nsleep 5\n",
        )
        .expect("write fake adb");
        let mut perms = fs::metadata(&fake_adb).expect("stat").permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&fake_adb, perms).expect("chmod");

        let wake = Arc::new(AsyncWake {
            mu: Mutex::new((0, 0, 0)),
            cv: Condvar::new(),
        });
        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut buf = SpinaBuf::empty();
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut buf), OK);
            spina_buf_free(buf);
            let sid = (*handle).session_id;
            assert_eq!(
                media::amirror_set_effect_wakeup(
                    sid,
                    Some(on_async_wake),
                    Arc::as_ptr(&wake) as *mut core::ffi::c_void
                ),
                OK
            );
            let start_cmd = serde_json::json!({
                "op": "track_stream_start",
                "adb_path": fake_adb.to_string_lossy(),
                "port": 5037
            })
            .to_string();
            assert_eq!(
                spina_kernel_dispatch(handle, start_cmd.as_ptr(), start_cmd.len(), &mut buf),
                OK
            );
            spina_buf_free(buf);

            // Wait solely for push wakeup — NEVER call snapshot/snapshot_slice/poll_effects first.
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            let mut g = wake.mu.lock().unwrap();
            while g.0 < 2 {
                let rem = deadline.saturating_duration_since(std::time::Instant::now());
                assert!(!rem.is_zero(), "timed out waiting for async track wakeup (count={})", g.0);
                let (ng, _) = wake.cv.wait_timeout(g, rem).unwrap();
                g = ng;
            }
            assert!(g.1 >= 2);
            assert_ne!(g.2 & protocol::DIRTY_DEVICES, 0);
            drop(g);

            // Single-drain poll_effects returns the delivered effect cleanly.
            assert_eq!(spina_kernel_poll_effects(handle, 8, &mut buf), OK);
            let effects_json = take_string(buf);
            assert!(effects_json.contains("devices_changed"), "got {effects_json}");

            let stop_cmd = br#"{"op":"track_stream_stop"}"#;
            assert_eq!(
                spina_kernel_dispatch(handle, stop_cmd.as_ptr(), stop_cmd.len(), &mut buf),
                OK
            );
            spina_buf_free(buf);
            spina_kernel_close(handle);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn snapshot_and_snapshot_slice_advance_state_rev_and_dirty_mask() {
        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut buf = SpinaBuf::empty();
        let wakeups = Arc::new((AtomicU64::new(0), AtomicU64::new(0), AtomicU64::new(0)));
        unsafe extern "C" fn record_wakeup(rev: u64, mask: u64, ud: *mut core::ffi::c_void) {
            let w = &*(ud as *const (AtomicU64, AtomicU64, AtomicU64));
            w.0.fetch_add(1, Ordering::AcqRel);
            w.1.store(rev, Ordering::Release);
            w.2.store(mask, Ordering::Release);
        }

        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut buf), OK);
            let open_val: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(open_val["state_rev"], 0);
            assert_eq!(open_val["dirty_mask"], 0);
            let sid = (*handle).session_id;
            assert_eq!(
                media::amirror_set_effect_wakeup(
                    sid,
                    Some(record_wakeup),
                    Arc::as_ptr(&wakeups) as *mut core::ffi::c_void
                ),
                OK
            );

            // Mutating prefs_set bumps state_rev=1, sets DIRTY_PREFS, and wakes listener.
            let prefs_cmd = serde_json::json!({
                "op": "prefs_set",
                "global": { "keep_running_in_tray": true }
            })
            .to_string();
            assert_eq!(
                spina_kernel_dispatch(handle, prefs_cmd.as_ptr(), prefs_cmd.len(), &mut buf),
                OK
            );
            let prefs_resp: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(prefs_resp["ok"], true);
            assert_eq!(wakeups.0.load(Ordering::Acquire), 1);
            assert_eq!(wakeups.1.load(Ordering::Acquire), 1);
            assert_eq!(wakeups.2.load(Ordering::Acquire), protocol::DIRTY_PREFS);

            // Mutating track_step bumps state_rev=2 and accumulates DIRTY_DEVICES | DIRTY_PREFS.
            let track_cmd = br#"{"op":"track_step","buf_len":4,"header_valid":1,"payload_len":0,"eof_or_restart":0,"frame_device_count":1}"#;
            assert_eq!(
                spina_kernel_dispatch(handle, track_cmd.as_ptr(), track_cmd.len(), &mut buf),
                OK
            );
            let _ = take_string(buf);
            assert_eq!(spina_kernel_snapshot(handle, &mut buf), OK);
            let snap: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(snap["state_rev"], 2);
            assert_eq!(
                snap["dirty_mask"],
                protocol::DIRTY_PREFS | protocol::DIRTY_DEVICES
            );

            // snapshot_slice with clear=false preserves dirty bits.
            let slice_keep = serde_json::json!({
                "op": "snapshot_slice",
                "mask": protocol::DIRTY_PREFS,
                "clear": false
            })
            .to_string();
            assert_eq!(
                spina_kernel_dispatch(handle, slice_keep.as_ptr(), slice_keep.len(), &mut buf),
                OK
            );
            let kept: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(kept["ok"], true);
            assert_eq!(kept["state_rev"], 2);
            assert_eq!(kept["cleared_mask"], 0);
            assert_eq!(
                kept["dirty_mask"],
                protocol::DIRTY_PREFS | protocol::DIRTY_DEVICES
            );
            assert_eq!(kept["slices"]["prefs"]["ok"], true);

            // snapshot_slice with clear=true clears only requested bit without re-firing wakeup.
            let slice_clear = serde_json::json!({
                "op": "snapshot_slice",
                "mask": protocol::DIRTY_PREFS,
                "clear": true
            })
            .to_string();
            assert_eq!(
                spina_kernel_dispatch(handle, slice_clear.as_ptr(), slice_clear.len(), &mut buf),
                OK
            );
            let cleared: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(cleared["ok"], true);
            assert_eq!(cleared["cleared_mask"], protocol::DIRTY_PREFS);
            assert_eq!(cleared["dirty_mask"], protocol::DIRTY_DEVICES);
            assert_eq!(wakeups.0.load(Ordering::Acquire), 2);

            // Invalid mask / clear fail closed.
            let bad_mask = br#"{"op":"snapshot_slice","mask":"oops"}"#;
            assert_eq!(
                spina_kernel_dispatch(handle, bad_mask.as_ptr(), bad_mask.len(), &mut buf),
                ERR_INVALID_ARG
            );
            let bad_clear = br#"{"op":"snapshot_slice","clear":1}"#;
            assert_eq!(
                spina_kernel_dispatch(handle, bad_clear.as_ptr(), bad_clear.len(), &mut buf),
                ERR_INVALID_ARG
            );

            spina_kernel_close(handle);
        }
    }

    #[test]
    fn audio_set_gain_and_muted_ramp_samples_to_silence_and_back() {
        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut buf = SpinaBuf::empty();
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut buf), OK);
            spina_buf_free(buf);
            let sid = (*handle).session_id;

            // Validation failures.
            assert_eq!(media::amirror_audio_set_gain(0, 1.0), ERR_INVALID_ARG);
            assert_eq!(media::amirror_audio_set_muted(0, 1), ERR_INVALID_ARG);
            assert_eq!(media::amirror_audio_set_gain(sid, f32::NAN), ERR_INVALID_ARG);
            assert_eq!(media::amirror_audio_set_gain(sid, f32::INFINITY), ERR_INVALID_ARG);
            assert_eq!(media::amirror_audio_set_gain(sid, f32::NEG_INFINITY), ERR_INVALID_ARG);
            assert_eq!(media::amirror_audio_set_gain(999_999_999, 1.0), media::ERR_NOT_FOUND);
            assert_eq!(media::amirror_audio_set_muted(999_999_999, 1), media::ERR_NOT_FOUND);

            // Feed 2048 stereo frames (4096 samples) of constant 0.5.
            let src = vec![0.5_f32; 4096];
            assert_eq!((*handle).audio_ring.write_interleaved(&src), 4096);

            let mut out = vec![0.0_f32; 260 * 2];
            assert_eq!(amirror_audio_read(sid, out.as_mut_ptr(), 16), 16);
            assert!((out[0] - 0.5).abs() < 1e-5);

            // Mute ramps monotonically across both stereo channels to exact silence.
            assert_eq!(media::amirror_audio_set_muted(sid, 1), OK);
            assert_eq!(amirror_audio_read(sid, out.as_mut_ptr(), 260), 260);
            assert!(out[0] < 0.5 && out[0] > 0.0, "expected ramp start < 0.5, got {}", out[0]);
            for i in 0..260 {
                assert_eq!(out[i * 2], out[i * 2 + 1], "L/R mismatch at frame {i}");
                if i > 0 {
                    assert!(out[i * 2] <= out[(i - 1) * 2] + 1e-6, "mute ramp not monotonic at {i}");
                }
            }
            assert!(out[120 * 2] > 0.0 && out[120 * 2] < 0.5, "expected smooth mute midpoint");
            assert_eq!(out[259 * 2], 0.0, "expected tail silenced after ramp");

            // Unmute ramps monotonically across both stereo channels back up to 0.5.
            assert_eq!(media::amirror_audio_set_muted(sid, 0), OK);
            assert_eq!(amirror_audio_read(sid, out.as_mut_ptr(), 260), 260);
            assert!(out[0] > 0.0 && out[0] < 0.5, "expected ramp-up start, got {}", out[0]);
            for i in 0..260 {
                assert_eq!(out[i * 2], out[i * 2 + 1], "L/R mismatch at frame {i}");
                if i > 0 {
                    assert!(out[i * 2] >= out[(i - 1) * 2] - 1e-6, "unmute ramp not monotonic at {i}");
                }
            }
            assert!(out[120 * 2] > 0.0 && out[120 * 2] < 0.5, "expected smooth unmute midpoint");
            assert!((out[259 * 2] - 0.5).abs() < 1e-5, "expected full recovery to 0.5, got {}", out[259 * 2]);

            // Gain 0.5 ramps monotonically across stereo channels to 0.25.
            assert_eq!(media::amirror_audio_set_gain(sid, 0.5), OK);
            assert_eq!(amirror_audio_read(sid, out.as_mut_ptr(), 260), 260);
            for i in 0..260 {
                assert_eq!(out[i * 2], out[i * 2 + 1], "L/R mismatch at frame {i}");
                if i > 0 {
                    assert!(out[i * 2] <= out[(i - 1) * 2] + 1e-6, "gain-down ramp not monotonic at {i}");
                }
            }
            assert!(out[120 * 2] > 0.25 && out[120 * 2] < 0.5, "expected smooth gain-down midpoint");
            assert!((out[259 * 2] - 0.25).abs() < 1e-5, "expected gain 0.5 -> 0.25, got {}", out[259 * 2]);

            // Gain > 2.0 clamps cleanly to 2.0 and ramps monotonically to 1.0.
            assert_eq!(media::amirror_audio_set_gain(sid, 3.5), OK);
            assert_eq!(amirror_audio_read(sid, out.as_mut_ptr(), 260), 260);
            for i in 0..260 {
                assert_eq!(out[i * 2], out[i * 2 + 1], "L/R mismatch at frame {i}");
                if i > 0 {
                    assert!(out[i * 2] >= out[(i - 1) * 2] - 1e-6, "gain-up ramp not monotonic at {i}");
                }
            }
            assert!(out[120 * 2] > 0.25 && out[120 * 2] < 1.0, "expected smooth gain-up midpoint");
            assert!((out[259 * 2] - 1.0).abs() < 1e-5, "expected clamped gain 2.0 -> 1.0, got {}", out[259 * 2]);

            spina_kernel_close(handle);
        }
    }

    #[test]
    fn devices_slice_and_two_handle_isolation_work() {
        let mut h1: *mut SpinaKernelHandle = ptr::null_mut();
        let mut h2: *mut SpinaKernelHandle = ptr::null_mut();
        let mut buf = SpinaBuf::empty();
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut h1, &mut buf), OK);
            spina_buf_free(buf);
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut h2, &mut buf), OK);
            spina_buf_free(buf);

            let sel1 = br#"{"op":"device_select","serial":"SER-ONE"}"#;
            assert_eq!(spina_kernel_dispatch(h1, sel1.as_ptr(), sel1.len(), &mut buf), OK);
            assert!(take_string(buf).contains("\"changed\":true"));

            let sel2 = br#"{"op":"device_select","serial":"SER-TWO"}"#;
            assert_eq!(spina_kernel_dispatch(h2, sel2.as_ptr(), sel2.len(), &mut buf), OK);
            assert!(take_string(buf).contains("\"changed\":true"));

            let slice_cmd = serde_json::json!({
                "op": "snapshot_slice",
                "mask": protocol::DIRTY_DEVICES,
                "clear": true
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h1, slice_cmd.as_ptr(), slice_cmd.len(), &mut buf), OK);
            let s1: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(s1["slices"]["devices"]["selected_serial"], "SER-ONE");
            assert_eq!(s1["slices"]["devices"]["tracking_active"], false);
            assert_eq!(s1["slices"]["devices"]["launch_route"]["kind"], "stay_in_tray");

            assert_eq!(spina_kernel_dispatch(h2, slice_cmd.as_ptr(), slice_cmd.len(), &mut buf), OK);
            let s2: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(s2["slices"]["devices"]["selected_serial"], "SER-TWO");

            let route_cmd = serde_json::json!({
                "op": "launch_route_eval",
                "devices": [
                    {
                        "serial": "192.0.2.10:5555", "state": "device", "online": true, "unauthorized": false,
                        "model": "Pixel", "product": null, "transport_id": null, "display_name": "Pixel",
                        "is_wifi": true, "is_emulator": false, "transport_label": "Wi-Fi", "resolution": "Auto",
                        "hardware_serial": "HW-PIXEL", "battery": null
                    },
                    {
                        "serial": "USB-PIXEL", "state": "device", "online": true, "unauthorized": false,
                        "model": "Pixel", "product": null, "transport_id": null, "display_name": "Pixel",
                        "is_wifi": false, "is_emulator": false, "transport_label": "USB", "resolution": "Auto",
                        "hardware_serial": "HW-PIXEL", "battery": null
                    }
                ]
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h1, route_cmd.as_ptr(), route_cmd.len(), &mut buf), OK);
            let r: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(r["kind"], "mirror_device");
            assert_eq!(r["serial"], "USB-PIXEL");
            assert_eq!(r["distinct_count"], 1);

            spina_kernel_close(h1);
            spina_kernel_close(h2);
        }
    }

    #[test]
    fn t3_prefs_v2_migration_session_orchestrator_and_audio_forwarding() {
        let mut h: *mut SpinaKernelHandle = ptr::null_mut();
        let mut buf = SpinaBuf::empty();
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut h, &mut buf), OK);
            spina_buf_free(buf);
            let sid = (*h).session_id;

            let mig = serde_json::json!({
                "op": "prefs_migrate_legacy",
                "global": {
                    "keep_running_in_tray": true,
                    "notifications_enabled": true,
                    "notification_replies_enabled": false,
                    "trackpad_gestures_enabled": true,
                    "notify_allowed_apps": { "R3CRT3001": ["org.example.chat"] },
                    "app_favorites": { "R3CRT3001": ["org.example.cam"] },
                    "saved_wifi_endpoints": [{ "alias": "Lab", "endpoint": "192.0.2.42:5555", "hardware_serial": "R3CRT3001" }]
                },
                "profiles": {
                    "R3CRT3001": {
                        "mirror_video_quality": "High quality",
                        "mirror_video_codec": "hevc",
                        "mirror_audio_source": "playbackDup",
                        "mirror_fps": 120,
                        "mirror_clipboard_sync_mode": "textAndImages"
                    },
                    "192.0.2.42:5555": { "mirror_fps": 30 }
                }
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h, mig.as_ptr(), mig.len(), &mut buf), OK);
            let mr: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(mr["ok"], true);
            assert_eq!(mr["schema_version"], 2);
            assert_eq!(mr["migrated_profiles"], 1);
            assert_eq!(mr["rejected_profiles"], 1);

            let build_cmd = serde_json::json!({
                "op": "session_build_config",
                "adb_path": "/usr/bin/adb",
                "serial": "R3CRT3001",
                "hardware_serial": "R3CRT3001",
                "server_jar_path": "/tmp/scrcpy-server.jar",
                "clipboard_agent_available": false
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h, build_cmd.as_ptr(), build_cmd.len(), &mut buf), OK);
            let bc: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(bc["ok"], true);
            assert_eq!(bc["video_codec"], "h265");
            assert_eq!(bc["audio_source_preset"], "playbackDup");
            assert_eq!(bc["audio_source"], "playback");
            assert_eq!(bc["audio_dup"], true);
            assert_eq!(bc["max_size"], 2560);
            assert_eq!(bc["video_bit_rate"], 16_000_000);
            assert_eq!(bc["clipboard_autosync"], false);

            let reg_cmd = serde_json::json!({
                "op": "session_focus",
                "action": "register",
                "session_id": sid,
                "serial": "R3CRT3001",
                "hardware_serial": "R3CRT3001",
                "kind": "mirror",
                "audio_source": "playbackDup",
                "video_codec": "hevc"
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h, reg_cmd.as_ptr(), reg_cmd.len(), &mut buf), OK);
            let rr: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(rr["focused_session_id"], sid);
            assert_eq!(rr["active_serial"], "R3CRT3001");

            // session_set_audio forwards unmuted gain ramp strictly into SpscAudioRing first, then mute.
            let src = vec![0.5_f32; 2048];
            assert_eq!((*h).audio_ring.write_interleaved(&src), 2048);
            let gain_cmd = serde_json::json!({
                "op": "session_set_audio",
                "session_id": sid,
                "gain": 0.5,
                "muted": false
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h, gain_cmd.as_ptr(), gain_cmd.len(), &mut buf), OK);
            let gr: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(gr["ok"], true);
            assert_eq!(gr["gain"], 0.5);
            assert_eq!(gr["muted"], false);
            let mut gain_pcm = vec![0.0_f32; 260 * 2];
            assert_eq!(amirror_audio_read(sid, gain_pcm.as_mut_ptr(), 260), 260);
            assert!((gain_pcm[259 * 2] - 0.25).abs() < 1e-4, "left={}", gain_pcm[259 * 2]);
            assert!((gain_pcm[259 * 2 + 1] - 0.25).abs() < 1e-4, "right={}", gain_pcm[259 * 2 + 1]);

            let audio_cmd = serde_json::json!({
                "op": "session_set_audio",
                "session_id": sid,
                "muted": true
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h, audio_cmd.as_ptr(), audio_cmd.len(), &mut buf), OK);
            let ar: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(ar["ok"], true);
            assert_eq!(ar["gain"], 0.5);
            assert_eq!(ar["muted"], true);
            let mut pcm = vec![0.0_f32; 260 * 2];
            assert_eq!(amirror_audio_read(sid, pcm.as_mut_ptr(), 260), 260);
            assert_eq!(pcm[259 * 2], 0.0);
            assert_eq!(pcm[259 * 2 + 1], 0.0);

            // Unknown/missing session ring returns ok=false without creating a coordinator row.
            let bad_cmd = serde_json::json!({
                "op": "session_set_audio",
                "session_id": 999_999_u64,
                "muted": true
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h, bad_cmd.as_ptr(), bad_cmd.len(), &mut buf), OK);
            let br: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(br["ok"], false);

            let slice_cmd = serde_json::json!({
                "op": "snapshot_slice",
                "mask": protocol::DIRTY_SESSIONS | protocol::DIRTY_PREFS,
                "clear": true
            })
            .to_string();
            assert_eq!(spina_kernel_dispatch(h, slice_cmd.as_ptr(), slice_cmd.len(), &mut buf), OK);
            let sl: serde_json::Value = serde_json::from_str(&take_string(buf)).unwrap();
            assert_eq!(sl["slices"]["prefs"]["schema_version"], 2);
            assert_eq!(sl["slices"]["prefs"]["global"]["notifications_enabled"], true);
            assert_eq!(sl["slices"]["sessions"]["focused_session_id"], sid);
            assert_eq!(sl["slices"]["sessions"]["sessions"].as_array().unwrap().len(), 1);
            assert_eq!(sl["slices"]["sessions"]["sessions"][0]["muted"], true);
            assert_eq!(sl["slices"]["sessions"]["sessions"][0]["gain_milli"], 500);

            spina_kernel_close(h);
        }
    }
}

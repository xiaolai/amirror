//! Safe Rust wrappers around `libamirror_core.so` (`spina_kernel.h` + `amirror_media.h`)
//! and the native `libpipewire-0.3` RT playback hook.

#[cfg(test)]
use crate::model::{battery_info_from_core_json, BatteryInfo, DeviceRow};
use crate::model::{wifi_connect_status_from_str, WifiAdbConnectStatus, DEFAULT_WIFI_ADB_PORT};
use std::ffi::c_void;
use std::path::{Path, PathBuf};
use std::ptr;
use std::slice;
use std::sync::{Mutex, RwLock};

#[repr(C)]
pub struct SpinaKernelHandle {
    _private: [u8; 0],
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct SpinaBuf {
    pub ptr: *mut u8,
    pub len: usize,
    pub cap: usize,
}

impl SpinaBuf {
    pub fn empty() -> Self {
        Self {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        }
    }
}

pub const AMIRROR_CODEC_HEVC: u8 = 1;
pub const AMIRROR_VIDEO_FLAG_CONFIG: u8 = 1 << 0;

pub const AMIRROR_INPUT_TOUCH: u32 = 0;
pub const AMIRROR_INPUT_SCROLL: u32 = 1;
pub const AMIRROR_INPUT_KEYCODE: u32 = 2;
#[allow(dead_code)]
pub const AMIRROR_INPUT_UHID: u32 = 3;
#[allow(dead_code)]
pub const AMIRROR_INPUT_TEXT_COMMIT: u32 = 4;
pub const AMIRROR_INPUT_DISPLAY_ACTION: u32 = 5;

pub const AMIRROR_STATUS_CONNECTING: u32 = 0;
pub const AMIRROR_STATUS_CONNECTED: u32 = 1;
pub const AMIRROR_STATUS_CLIPBOARD: u32 = 2;
pub const AMIRROR_STATUS_NO_DATA: u32 = 3;
pub const AMIRROR_STATUS_UNDECODABLE: u32 = 4;
pub const AMIRROR_STATUS_TEARDOWN_ERROR: u32 = 5;
pub const AMIRROR_STATUS_AUDIO_UNSUPPORTED: u32 = 6;
pub const AMIRROR_STATUS_DISCONNECTED: u32 = 7;
pub const AMIRROR_STATUS_RECORDING_SAVED: u32 = 8;
pub const AMIRROR_STATUS_RECORDING_PARTIAL: u32 = 9;
pub const AMIRROR_STATUS_RECORDING_CORRUPT: u32 = 10;
pub const AMIRROR_STATUS_RECONNECTING: u32 = 11;

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AmirrorVideoPacket {
    pub session_id: u64,
    pub pts_us: u64,
    pub frame_seq: u64,
    pub width: u32,
    pub height: u32,
    pub crop_left: u32,
    pub crop_top: u32,
    pub crop_right: u32,
    pub crop_bottom: u32,
    pub codec: u8,
    pub flags: u8,
    pub color_matrix: u8,
    pub color_range: u8,
    pub data: *const u8,
    pub len: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AmirrorInputEvent {
    pub session_id: u64,
    pub kind: u32,
    pub action: u32,
    pub arg0: i32,
    pub arg1: i32,
    pub x: f64,
    pub y: f64,
    pub data: *const u8,
    pub len: usize,
}

pub type AmirrorVideoCallback =
    Option<unsafe extern "C" fn(*const AmirrorVideoPacket, *mut c_void)>;
pub type AmirrorStatusCallback =
    Option<unsafe extern "C" fn(u64, u32, i32, *const u8, usize, *mut c_void)>;
pub type AmirrorEffectWakeup = Option<unsafe extern "C" fn(u64, u64, *mut c_void)>;

extern "C" {
    fn spina_kernel_abi_version() -> u32;
    fn spina_kernel_open(
        cfg_ptr: *const u8,
        cfg_len: usize,
        out_handle: *mut *mut SpinaKernelHandle,
        out_buf: *mut SpinaBuf,
    ) -> i32;
    fn spina_kernel_dispatch(
        handle: *mut SpinaKernelHandle,
        cmd_ptr: *const u8,
        cmd_len: usize,
        out_buf: *mut SpinaBuf,
    ) -> i32;
    #[allow(dead_code)]
    fn spina_kernel_snapshot(handle: *mut SpinaKernelHandle, out_buf: *mut SpinaBuf) -> i32;
    fn spina_kernel_poll_effects(handle: *mut SpinaKernelHandle, max_items: u32, out_buf: *mut SpinaBuf) -> i32;
    fn spina_kernel_close(handle: *mut SpinaKernelHandle);
    fn spina_buf_free(buf: SpinaBuf);

    fn amirror_media_abi_version() -> u32;
    #[allow(dead_code)]
    fn amirror_audio_read(session_id: u64, out_interleaved: *mut f32, frames: u32) -> u32;
    fn amirror_set_video_callback(
        session_id: u64,
        cb: AmirrorVideoCallback,
        user_data: *mut c_void,
    ) -> i32;
    fn amirror_set_status_callback(
        session_id: u64,
        cb: AmirrorStatusCallback,
        user_data: *mut c_void,
    ) -> i32;
    fn amirror_set_effect_wakeup(
        session_id: u64,
        cb: AmirrorEffectWakeup,
        user_data: *mut c_void,
    ) -> i32;
    fn amirror_send_input(evt: *const AmirrorInputEvent) -> i32;
    fn amirror_session_start(session_id: u64, cfg_json: *const u8, cfg_len: usize) -> i32;
    fn amirror_session_stop(session_id: u64) -> i32;
    fn amirror_session_start_recording(session_id: u64, path_utf8: *const u8, path_len: usize) -> i32;
    fn amirror_session_stop_recording(session_id: u64) -> i32;
    fn amirror_session_set_clipboard(
        session_id: u64,
        seq: u64,
        paste: u8,
        utf8: *const u8,
        len: usize,
    ) -> i32;
    fn amirror_session_set_clipboard_privacy(
        session_id: u64,
        sync_mode: u32,
        screen_locked: u8,
    ) -> i32;
    #[allow(dead_code)]
    fn amirror_session_get_clipboard(session_id: u64, copy_key: u8) -> i32;
    fn amirror_session_inject_text(session_id: u64, utf8: *const u8, len: usize) -> i32;
    fn amirror_session_notify_frame_decoded(session_id: u64) -> i32;

    fn amirror_pw_audio_available() -> i32;
    fn amirror_pw_audio_running() -> i32;
    fn amirror_pw_audio_start(session_id: u64) -> i32;
    fn amirror_pw_audio_stop();
}

unsafe fn take_buf_string(buf: SpinaBuf) -> Result<String, String> {
    let result = if buf.ptr.is_null() || buf.len == 0 {
        Ok(String::new())
    } else {
        let bytes = slice::from_raw_parts(buf.ptr, buf.len);
        String::from_utf8(bytes.to_vec()).map_err(|e| format!("kernel UTF-8 error: {e}"))
    };
    spina_buf_free(buf);
    result
}

/// Returns the default XDG config file path for per-device persistent profiles.
pub fn default_profile_path() -> Option<PathBuf> {
    if let Some(xdg) = std::env::var_os("XDG_CONFIG_HOME") {
        if !xdg.is_empty() {
            return Some(PathBuf::from(xdg).join("amirror").join("profiles.json"));
        }
    }
    std::env::var_os("HOME")
        .filter(|h| !h.is_empty())
        .map(|h| PathBuf::from(h).join(".config").join("amirror").join("profiles.json"))
}

/// Discovers `scrcpy-server` v5.0.1 jar on disk without downloading or fabricating one.
pub fn find_scrcpy_server_jar() -> Option<PathBuf> {
    if let Ok(explicit) = std::env::var("AMIRROR_SCRCPY_SERVER_PATH") {
        let p = PathBuf::from(explicit);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            for rel in ["scrcpy-server", "../share/amirror/scrcpy-server"] {
                let p = dir.join(rel);
                if p.is_file() {
                    return Some(p);
                }
            }
        }
    }
    for path in [
        "/usr/share/amirror/scrcpy-server",
        "/usr/local/share/amirror/scrcpy-server",
    ] {
        let p = PathBuf::from(path);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

pub fn clipboard_mode_to_u32(mode: &str) -> u32 {
    match mode {
        "off" => 0,
        "textOnly" => 1,
        _ => 2,
    }
}

fn open_raw_kernel(profile_path: Option<&Path>) -> Result<(*mut SpinaKernelHandle, u64), String> {
    let cfg_bytes = profile_path
        .map(|p| {
            serde_json::json!({
                "profile_path": p.to_string_lossy()
            })
            .to_string()
            .into_bytes()
        })
        .unwrap_or_default();

    let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
    let mut buf = SpinaBuf::empty();
    let rc = unsafe {
        spina_kernel_open(
            if cfg_bytes.is_empty() {
                ptr::null()
            } else {
                cfg_bytes.as_ptr()
            },
            cfg_bytes.len(),
            &mut handle,
            &mut buf,
        )
    };
    let open_json = unsafe { take_buf_string(buf)? };
    if rc != 0 || handle.is_null() {
        return Err(format!("spina_kernel_open failed (rc={rc})"));
    }

    let parsed: serde_json::Value =
        serde_json::from_str(&open_json).map_err(|e| format!("parse kernel snapshot: {e}"))?;
    let session_id = parsed
        .get("session_id")
        .and_then(|v| v.as_u64())
        .unwrap_or(0);
    Ok((handle, session_id))
}

fn dispatch_on_handle(
    handle: *mut SpinaKernelHandle,
    cmd: &serde_json::Value,
) -> Result<serde_json::Value, String> {
    let payload = cmd.to_string();
    let mut buf = SpinaBuf::empty();
    let rc = unsafe { spina_kernel_dispatch(handle, payload.as_ptr(), payload.len(), &mut buf) };
    let text = unsafe { take_buf_string(buf)? };
    if rc != 0 {
        return Err(format!("spina_kernel_dispatch failed (rc={rc})"));
    }
    serde_json::from_str(&text).map_err(|e| format!("parse dispatch response: {e}"))
}

struct WakeupCtx {
    handler: Box<dyn Fn(u64, u64) + Send + Sync>,
}

unsafe extern "C" fn effect_wakeup_trampoline(rev: u64, mask: u64, user_data: *mut c_void) {
    if user_data.is_null() {
        return;
    }
    let ctx = &*(user_data as *const WakeupCtx);
    (ctx.handler)(rev, mask);
}

pub struct CoreKernel {
    handle: *mut SpinaKernelHandle,
    // Shared read lock allows blocking adb_exec (e.g. 60s push) concurrently with UI profile/privacy
    // calls; exclusive write lock is taken strictly inside Drop before spina_kernel_close.
    op_lock: RwLock<()>,
    wakeup_ctx: Mutex<Option<usize>>,
    pub session_id: u64,
    pub abi_version: u32,
    #[allow(dead_code)]
    pub media_abi_version: u32,
    persistent_profile_store: bool,
}

unsafe impl Send for CoreKernel {}
unsafe impl Sync for CoreKernel {}

impl CoreKernel {
    #[allow(dead_code)]
    pub fn open() -> Result<Self, String> {
        Self::open_with_profile_path(None)
    }

    pub fn open_with_profile_path(profile_path: Option<&Path>) -> Result<Self, String> {
        let abi_version = unsafe { spina_kernel_abi_version() };
        let media_abi_version = unsafe { amirror_media_abi_version() };
        if abi_version != 1 || media_abi_version != 1 || crate::protocol::PROTOCOL_SCHEMA_VERSION != 1 || crate::protocol::DIRTY_ALL != 0x1FF {
            return Err(format!(
                "ABI mismatch: kernel={abi_version} media={media_abi_version} (expected 1/1)"
            ));
        }

        let (handle, session_id) = open_raw_kernel(profile_path)?;

        Ok(Self {
            handle,
            op_lock: RwLock::new(()),
            wakeup_ctx: Mutex::new(None),
            session_id,
            abi_version,
            media_abi_version,
            persistent_profile_store: profile_path.is_some(),
        })
    }

    pub fn has_persistent_profile_store(&self) -> bool {
        self.persistent_profile_store
    }

    pub fn set_effect_wakeup<F>(&self, handler: F) -> Result<(), i32>
    where
        F: Fn(u64, u64) + Send + Sync + 'static,
    {
        let boxed = Box::new(WakeupCtx {
            handler: Box::new(handler),
        });
        let raw_ptr = Box::into_raw(boxed);
        let rc = unsafe {
            amirror_set_effect_wakeup(
                self.session_id,
                Some(effect_wakeup_trampoline),
                raw_ptr as *mut c_void,
            )
        };
        if rc != 0 {
            unsafe { drop(Box::from_raw(raw_ptr)); }
            return Err(rc);
        }
        let prev = self
            .wakeup_ctx
            .lock()
            .ok()
            .and_then(|mut slot| slot.replace(raw_ptr as usize));
        if let Some(old_addr) = prev {
            unsafe { drop(Box::from_raw(old_addr as *mut WakeupCtx)); }
        }
        Ok(())
    }

    pub fn clear_effect_wakeup(&self) {
        let rc = unsafe { amirror_set_effect_wakeup(self.session_id, None, ptr::null_mut()) };
        if rc == 0 {
            let prev = self
                .wakeup_ctx
                .lock()
                .ok()
                .and_then(|mut slot| slot.take());
            if let Some(old_addr) = prev {
                unsafe { drop(Box::from_raw(old_addr as *mut WakeupCtx)); }
            }
        }
    }

    pub fn snapshot_devices_slice(&self, clear: bool) -> Result<crate::protocol::DevicesSlice, String> {
        let cmd = serde_json::json!({
            "op": crate::protocol::ops::SNAPSHOT_SLICE,
            "mask": crate::protocol::DIRTY_DEVICES | crate::protocol::DIRTY_SESSIONS | crate::protocol::DIRTY_PREFS,
            "clear": clear,
        });
        let resp = self.dispatch(&cmd)?;
        let dev = resp
            .get("slices")
            .and_then(|s| s.get("devices"))
            .ok_or_else(|| "missing devices slice".to_string())?;
        crate::protocol::DevicesSlice::from_json(dev)
            .ok_or_else(|| "invalid devices slice".to_string())
    }

    pub fn device_refresh(&self, timeout_ms: u64) -> Result<crate::protocol::DevicesSlice, String> {
        let adb_path = locate_adb_path()
            .ok_or_else(|| "ADB executable could not be found. Check aMirror's bundled tools or reinstall the app.".to_string())?;
        let cmd = serde_json::json!({
            "op": crate::protocol::ops::DEVICE_REFRESH,
            "adb_path": adb_path.to_string_lossy(),
            "port": 5037,
            "timeout_ms": timeout_ms,
            "enrich_serial": true,
            "enrich_battery": false,
        });
        let resp = self.dispatch(&cmd)?;
        crate::protocol::DevicesSlice::from_json(&resp)
            .ok_or_else(|| "invalid device_refresh response".to_string())
    }

    pub fn session_build_config(&self, req: &serde_json::Value) -> Result<serde_json::Value, String> {
        let mut cmd = req.clone();
        if let Some(obj) = cmd.as_object_mut() {
            obj.insert("op".to_string(), serde_json::json!(crate::protocol::ops::SESSION_BUILD_CONFIG));
        }
        let resp = self.dispatch_ok(&cmd, "session_build_config failed")?;
        resp.get("config").cloned().ok_or_else(|| "missing config in session_build_config".to_string())
    }

    pub fn session_set_audio(&self, gain: Option<f32>, muted: Option<bool>) -> Result<(), String> {
        let mut cmd = serde_json::json!({
            "op": crate::protocol::ops::SESSION_SET_AUDIO,
            "session_id": self.session_id,
        });
        if let Some(g) = gain { cmd["gain"] = serde_json::json!(g); }
        if let Some(m) = muted { cmd["muted"] = serde_json::json!(m); }
        let _ = self.dispatch_ok(&cmd, "session_set_audio failed")?;
        Ok(())
    }

    pub fn session_focus(&self, action: &str, serial: Option<&str>, hw_serial: Option<&str>, status: Option<&str>, cfg: Option<&serde_json::Value>) {
        let mut cmd = serde_json::json!({ "op": crate::protocol::ops::SESSION_FOCUS, "action": action, "session_id": self.session_id });
        if let Some(s) = serial { cmd["serial"] = serde_json::json!(s); }
        if let Some(h) = hw_serial { cmd["hardware_serial"] = serde_json::json!(h); }
        if let Some(st) = status { cmd["status"] = serde_json::json!(st); }
        if let Some(c) = cfg { for k in ["audio_enabled", "audio_source", "audio_dup", "video_codec"] { if let Some(v) = c.get(k) { cmd[k] = v.clone(); } } }
        let _ = self.dispatch(&cmd);
    }

    pub fn device_start_tracking(&self, adb_path: &Path, port: u16, battery_poll_secs: u64) -> Result<(), String> {
        let cmd = serde_json::json!({
            "op": crate::protocol::ops::DEVICE_START_TRACKING,
            "adb_path": adb_path.to_string_lossy(),
            "port": port,
            "battery_poll_secs": battery_poll_secs,
        });
        let _ = self.dispatch(&cmd)?;
        Ok(())
    }

    pub fn device_stop_tracking(&self) -> Result<(), String> {
        let cmd = serde_json::json!({ "op": crate::protocol::ops::DEVICE_STOP_TRACKING });
        let _ = self.dispatch(&cmd)?;
        Ok(())
    }

    #[allow(dead_code)]
    pub fn device_select(&self, serial: Option<&str>) -> Result<(), String> {
        let cmd = serde_json::json!({
            "op": crate::protocol::ops::DEVICE_SELECT,
            "serial": serial,
        });
        let _ = self.dispatch(&cmd)?;
        Ok(())
    }

    pub fn dispatch(&self, cmd: &serde_json::Value) -> Result<serde_json::Value, String> {
        let _guard = self.op_lock.read().map_err(|_| "kernel rwlock poisoned".to_string())?;
        dispatch_on_handle(self.handle, cmd)
    }

    fn dispatch_ok(&self, cmd: &serde_json::Value, fallback: &str) -> Result<serde_json::Value, String> {
        let resp = self.dispatch(cmd)?;
        if resp.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
            Ok(resp)
        } else {
            Err(resp.get("error").and_then(|v| v.as_str()).unwrap_or(fallback).to_string())
        }
    }

    #[allow(dead_code)]
    pub fn snapshot(&self) -> Result<serde_json::Value, String> {
        let mut buf = SpinaBuf::empty();
        let rc = unsafe { spina_kernel_snapshot(self.handle, &mut buf) };
        let text = unsafe { take_buf_string(buf)? };
        if rc != 0 {
            return Err(format!("spina_kernel_snapshot failed (rc={rc})"));
        }
        serde_json::from_str(&text).map_err(|e| format!("parse snapshot: {e}"))
    }

    #[allow(dead_code)]
    pub fn read_audio_silence_check(&self, frames: u32) -> u32 {
        let mut pcm = vec![0.0_f32; (frames as usize).saturating_mul(2)];
        unsafe { amirror_audio_read(self.session_id, pcm.as_mut_ptr(), frames) }
    }

    #[cfg(test)]
    pub fn adb_parse_devices(&self, stdout: &str) -> Result<Vec<DeviceRow>, String> {
        let resp = self.dispatch_ok(&serde_json::json!({ "op": "adb_parse_devices", "stdout": stdout }), "adb_parse_devices failed")?;
        let rows = resp.get("devices").and_then(|v| v.as_array()).ok_or_else(|| "missing devices array".to_string())?;
        Ok(rows.iter().filter_map(crate::protocol::DeviceSnapshotRow::from_json).map(|r| DeviceRow::from_protocol(&r)).collect())
    }

    #[cfg(test)]
    pub fn adb_devices_list_with_path(&self, adb_path: &Path, timeout_ms: u64, enrich_battery: bool, enrich_serial: bool) -> Result<Vec<DeviceRow>, String> {
        let resp = self.dispatch(&serde_json::json!({
            "op": "adb_devices_list", "adb_path": adb_path.to_string_lossy(), "port": 5037,
            "timeout_ms": timeout_ms, "enrich_battery": enrich_battery, "enrich_serial": enrich_serial,
        }))?;
        if !resp.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
            let stderr = resp.get("stderr").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty());
            let code = resp.get("exit_code").and_then(|v| v.as_i64()).unwrap_or(-1);
            return Err(stderr.map(ToString::to_string).unwrap_or_else(|| format!("adb devices exited with status {code}")));
        }
        let rows = resp.get("devices").and_then(|v| v.as_array()).ok_or_else(|| "missing devices array".to_string())?;
        Ok(rows.iter().filter_map(crate::protocol::DeviceSnapshotRow::from_json).map(|r| DeviceRow::from_protocol(&r)).collect())
    }

    #[cfg(test)]
    pub fn adb_parse_battery(&self, stdout: &str) -> Result<Option<BatteryInfo>, String> {
        let resp = self.dispatch_ok(&serde_json::json!({ "op": "adb_parse_battery", "stdout": stdout }), "adb_parse_battery failed")?;
        Ok(battery_info_from_core_json(&resp))
    }

    pub fn adb_validate_wifi_endpoint(&self, input: &str, default_port: Option<u16>) -> Result<String, String> {
        let resp = self.dispatch_ok(&serde_json::json!({ "op": "adb_validate_wifi_endpoint", "input": input, "default_port": default_port.unwrap_or(0) }), "Invalid Wi-Fi ADB endpoint.")?;
        resp.get("endpoint").and_then(|v| v.as_str()).map(ToString::to_string).ok_or_else(|| "missing endpoint".to_string())
    }

    pub fn adb_validate_pairing_code(&self, input: &str) -> Result<String, String> {
        let resp = self.dispatch_ok(&serde_json::json!({ "op": "adb_validate_pairing_code", "input": input }), "Invalid pairing code.")?;
        resp.get("code").and_then(|v| v.as_str()).map(ToString::to_string).ok_or_else(|| "missing pairing code".to_string())
    }

    pub fn adb_wifi_connect(
        &self,
        host_input: &str,
    ) -> Result<(WifiAdbConnectStatus, String, String), String> {
        let endpoint = self.adb_validate_wifi_endpoint(host_input, Some(DEFAULT_WIFI_ADB_PORT))?;
        let adb_path = locate_adb_path()
            .ok_or_else(|| "adb was not found on PATH or standard SDK locations.".to_string())?;
        self.adb_wifi_connect_with_path(&adb_path, &endpoint, Some(DEFAULT_WIFI_ADB_PORT))
    }

    pub fn adb_wifi_connect_with_path(
        &self,
        adb_path: &Path,
        host_input: &str,
        default_port: Option<u16>,
    ) -> Result<(WifiAdbConnectStatus, String, String), String> {
        let validated = self.adb_validate_wifi_endpoint(host_input, default_port)?;
        let cmd = serde_json::json!({
            "op": "adb_wifi_connect",
            "adb_path": adb_path.to_string_lossy(),
            "port": 5037,
            "endpoint": validated,
            "default_port": default_port.unwrap_or(0),
            "timeout_ms": 10_000,
        });
        let resp = self.dispatch(&cmd)?;
        let status = wifi_connect_status_from_str(
            resp.get("status").and_then(|v| v.as_str()).unwrap_or("failed"),
        );
        let endpoint = resp
            .get("endpoint")
            .and_then(|v| v.as_str())
            .unwrap_or(&validated)
            .to_string();
        let message = resp
            .get("message")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .unwrap_or_else(|| format!("adb connect finished ({})", endpoint));
        Ok((status, endpoint, message))
    }

    pub fn adb_wifi_pair(
        &self,
        pair_endpoint_input: &str,
        pairing_code_input: &str,
    ) -> Result<String, String> {
        let pair_endpoint = self.adb_validate_wifi_endpoint(pair_endpoint_input, None)?;
        let code = self.adb_validate_pairing_code(pairing_code_input)?;
        let adb_path = locate_adb_path()
            .ok_or_else(|| "adb was not found on PATH or standard SDK locations.".to_string())?;
        self.adb_wifi_pair_with_path(&adb_path, &pair_endpoint, &code)
    }

    pub fn adb_wifi_pair_with_path(
        &self,
        adb_path: &Path,
        pair_endpoint_input: &str,
        pairing_code_input: &str,
    ) -> Result<String, String> {
        let pair_endpoint = self.adb_validate_wifi_endpoint(pair_endpoint_input, None)?;
        let code = self.adb_validate_pairing_code(pairing_code_input)?;
        let cmd = serde_json::json!({
            "op": "adb_wifi_pair",
            "adb_path": adb_path.to_string_lossy(),
            "port": 5037,
            "endpoint": pair_endpoint,
            "code": code,
            "timeout_ms": 15_000,
        });
        let resp = self.dispatch(&cmd)?;
        let message = resp
            .get("message")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .unwrap_or_else(|| format!("adb pair finished ({pair_endpoint})"));
        if resp.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
            Ok(message)
        } else {
            Err(message)
        }
    }

    pub fn prefs_get(&self) -> Result<serde_json::Value, String> {
        self.dispatch_ok(&serde_json::json!({ "op": "prefs_get" }), "prefs_get failed")
    }

    pub fn prefs_set(&self, global: Option<&serde_json::Value>, device: Option<(&str, &serde_json::Value)>) -> Result<serde_json::Value, String> {
        let mut cmd = serde_json::json!({ "op": "prefs_set" });
        if let Some(map) = cmd.as_object_mut() {
            if let Some(g) = global { map.insert("global".to_string(), g.clone()); }
            if let Some((serial, profile)) = device {
                map.insert("serial".to_string(), serde_json::json!(serial));
                map.insert("profile".to_string(), profile.clone());
            }
        }
        self.dispatch_ok(&cmd, "prefs_set failed")
    }

    pub fn prefs_update_last_wifi_endpoint(&self, endpoint: &str) -> Result<(), String> {
        let mut global = self.prefs_get()?.get("global").and_then(|v| v.as_object()).cloned().unwrap_or_default();
        global.insert("last_wifi_adb_endpoint".to_string(), serde_json::json!(endpoint));
        self.prefs_set(Some(&serde_json::Value::Object(global)), None).map(|_| ())
    }

    pub fn prefs_upsert_device_profile(&self, serial: &str, merge: impl FnOnce(Option<&serde_json::Value>) -> serde_json::Value) -> Result<(), String> {
        let current = self.prefs_get()?;
        let merged = merge(current.get("profiles").and_then(|p| p.get(serial)));
        self.prefs_set(None, Some((serial, &merged))).map(|_| ())
    }

    pub fn prefs_delete_device_profile(&self, serial: &str) -> Result<(), String> {
        let cmd = serde_json::json!({ "op": "prefs_set", "serial": serial, "delete_profile": true });
        self.dispatch_ok(&cmd, "prefs_set delete_profile failed").map(|_| ())
    }

    pub fn adb_push_file(&self, serial: &str, local_path: &Path) -> Result<String, String> {
        let adb_path = locate_adb_path()
            .ok_or_else(|| "adb was not found on PATH or standard SDK locations.".to_string())?;
        let resp = self.dispatch_ok(
            &serde_json::json!({
                "op": crate::protocol::ops::FILES_DROP,
                "adb_path": adb_path.to_string_lossy(),
                "port": 5037,
                "serial": serial,
                "paths": [local_path.to_string_lossy()],
                "install_apks": false,
                "preserve_dotfiles": true,
            }),
            "File drop failed",
        )?;
        Ok(resp
            .get("results")
            .and_then(|v| v.as_array())
            .and_then(|a| a.first())
            .and_then(|r| r.get("remote_name"))
            .and_then(|v| v.as_str())
            .map(|n| format!("/sdcard/Download/{n}"))
            .unwrap_or_else(|| "/sdcard/Download".to_string()))
    }

    pub fn send_clipboard_text_standalone(&self, serial: &str, server_jar_path: &Path, text: &str, paste: bool) -> Result<(), String> {
        let adb_path = locate_adb_path()
            .ok_or_else(|| "adb was not found on PATH or standard SDK locations.".to_string())?;
        let cmd = serde_json::json!({
            "op": "send_clipboard_text", "adb_path": adb_path.to_string_lossy(), "port": 5037,
            "serial": serial, "server_jar_path": server_jar_path.to_string_lossy(), "text": text, "paste": paste,
        });
        self.dispatch_ok(&cmd, "Send Text failed").map(|_| ())
    }

    pub fn check_clipboard_privacy(&self, sync_mode: &str, types: &[&str], screen_locked: bool, sensitive: bool) -> Result<bool, String> {
        self.check_clipboard_privacy_with_kind(sync_mode, types, screen_locked, sensitive, false)
    }

    pub fn check_clipboard_privacy_with_kind(&self, sync_mode: &str, types: &[&str], screen_locked: bool, sensitive: bool, is_image: bool) -> Result<bool, String> {
        let resp = self.dispatch(&serde_json::json!({
            "op": "clip_privacy_check", "mode": sync_mode, "types": types,
            "is_screen_locked": screen_locked, "is_sensitive": sensitive, "is_image": is_image,
        }))?;
        Ok(resp.get("allowed").and_then(|v| v.as_bool()).unwrap_or(false))
    }

    pub fn clipboard_set_capability(&self, capability: &str, sync_mode: &str, window_focused: bool, is_screen_locked: bool) -> Result<(), String> {
        self.dispatch_ok(&serde_json::json!({
            "op": crate::protocol::ops::CLIPBOARD_SET_CAPABILITY,
            "capability": capability,
            "sync_mode": sync_mode,
            "window_focused": window_focused,
            "is_screen_locked": is_screen_locked,
        }), "clipboard_set_capability failed").map(|_| ())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn clipboard_host_changed_image_with_mode(
        &self,
        adb_path: &Path,
        serial: &str,
        hw_serial: Option<&str>,
        apk_path: &Path,
        png_b64: &str,
        types: &[&str],
        sync_mode: Option<&str>,
        screen_locked: bool,
        sensitive: bool,
        window_focused: bool,
        manual_trigger: bool,
    ) -> Result<(), String> {
        let mut req = serde_json::json!({
            "op": crate::protocol::ops::CLIPBOARD_HOST_CHANGED,
            "adb_path": adb_path.to_string_lossy(),
            "port": 5037,
            "serial": serial,
            "apk_path": apk_path.to_string_lossy(),
            "png_b64": png_b64,
            "types": types,
            "is_screen_locked": screen_locked,
            "is_sensitive": sensitive,
            "window_focused": window_focused,
            "manual_trigger": manual_trigger,
        });
        if let Some(m) = sync_mode.filter(|s| !s.is_empty()) {
            req["sync_mode"] = serde_json::json!(m);
        }
        if let Some(hw) = hw_serial.filter(|s| !s.is_empty()) {
            req["hw_serial"] = serde_json::json!(hw);
        }
        let resp = self.dispatch(&req)?;
        if resp.get("ok").and_then(|v| v.as_bool()).unwrap_or(false)
            && resp.get("allowed").and_then(|v| v.as_bool()).unwrap_or(false)
        {
            return Ok(());
        }
        Err(resp
            .get("error")
            .and_then(|v| v.as_str())
            .or_else(|| resp.get("reason_i18n_key").and_then(|v| v.as_str()))
            .unwrap_or("Image upload failed")
            .to_string())
    }

    #[cfg(test)] pub fn clipboard_host_changed_image(
        &self,
        adb_path: &Path,
        serial: &str,
        hw_serial: Option<&str>,
        apk_path: &Path,
        png_b64: &str,
        types: &[&str],
        screen_locked: bool,
        sensitive: bool,
        window_focused: bool,
        manual_trigger: bool,
    ) -> Result<(), String> {
        self.clipboard_host_changed_image_with_mode(
            adb_path, serial, hw_serial, apk_path, png_b64, types, None,
            screen_locked, sensitive, window_focused, manual_trigger,
        )
    }

    #[cfg(test)] pub fn validate_clipboard_image(&self, png_b64: &str) -> Result<(), String> {
        self.dispatch_ok(&serde_json::json!({ "op": "clip_image_validate", "png_b64": png_b64 }), "Invalid PNG clipboard payload.").map(|_| ())
    }

    pub fn poll_effects(&self, max_items: u32) -> Vec<serde_json::Value> {
        let Ok(_guard) = self.op_lock.read() else { return Vec::new(); };
        if self.handle.is_null() { return Vec::new(); }
        let mut buf = SpinaBuf::empty();
        let rc = unsafe { spina_kernel_poll_effects(self.handle, max_items, &mut buf) };
        let Ok(text) = (unsafe { take_buf_string(buf) }) else { return Vec::new(); };
        if rc != 0 { return Vec::new(); }
        serde_json::from_str(&text).unwrap_or_default()
    }

    pub fn set_video_callback(
        &self,
        cb: AmirrorVideoCallback,
        user_data: *mut c_void,
    ) -> Result<(), i32> {
        let rc = unsafe { amirror_set_video_callback(self.session_id, cb, user_data) };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn set_status_callback(
        &self,
        cb: AmirrorStatusCallback,
        user_data: *mut c_void,
    ) -> Result<(), i32> {
        let rc = unsafe { amirror_set_status_callback(self.session_id, cb, user_data) };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn session_start(&self, cfg: &serde_json::Value) -> Result<(), i32> {
        let json = cfg.to_string();
        let rc = unsafe { amirror_session_start(self.session_id, json.as_ptr(), json.len()) };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn session_stop(&self) -> Result<(), i32> {
        let rc = unsafe { amirror_session_stop(self.session_id) };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn start_recording(&self, path: &Path) -> Result<(), i32> {
        let s = path.to_string_lossy();
        let rc = unsafe { amirror_session_start_recording(self.session_id, s.as_ptr(), s.len()) };
        if rc == 0 { Ok(()) } else { Err(rc) }
    }

    pub fn stop_recording(&self) -> Result<(), i32> {
        let rc = unsafe { amirror_session_stop_recording(self.session_id) };
        if rc == 0 { Ok(()) } else { Err(rc) }
    }

    pub fn notify_frame_decoded(&self) {
        let _ = unsafe { amirror_session_notify_frame_decoded(self.session_id) };
    }

    pub fn send_input(&self, evt: &AmirrorInputEvent) -> Result<(), i32> {
        let rc = unsafe { amirror_send_input(evt) };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn normalize_flex_display_size(&self, width_pt: f64, height_pt: f64, scale: f64) -> Option<(u32, u32)> {
        let r = self.dispatch(&serde_json::json!({ "op": "geometry_normalize_flex", "width_pt": width_pt, "height_pt": height_pt, "scale": scale })).ok()?;
        r.get("ok")?.as_bool()?.then(|| Some((r.get("width")?.as_u64()? as u32, r.get("height")?.as_u64()? as u32))).flatten()
    }

    pub fn compute_pinch_points(&self, cx: f64, cy: f64, half_span: f64, angle_rad: f64, vw: u32, vh: u32) -> Option<((f64, f64), (f64, f64))> {
        let r = self.dispatch(&serde_json::json!({ "op": "geometry_pinch_points", "cx": cx, "cy": cy, "half_span": half_span, "angle_rad": angle_rad, "video_w": vw, "video_h": vh })).ok()?;
        if !r.get("ok")?.as_bool()? { return None; }
        let (p1, p2) = (r.get("p1")?, r.get("p2")?);
        Some(((p1.get("x")?.as_f64()?, p1.get("y")?.as_f64()?), (p2.get("x")?.as_f64()?, p2.get("y")?.as_f64()?)))
    }

    pub fn set_clipboard(&self, seq: u64, paste: bool, text: &str) -> Result<(), i32> {
        let rc = unsafe {
            amirror_session_set_clipboard(
                self.session_id,
                seq,
                u8::from(paste),
                text.as_ptr(),
                text.len(),
            )
        };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn set_clipboard_privacy(&self, sync_mode: &str, screen_locked: bool) -> Result<(), i32> {
        let rc = unsafe {
            amirror_session_set_clipboard_privacy(
                self.session_id,
                clipboard_mode_to_u32(sync_mode),
                u8::from(screen_locked),
            )
        };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }

    pub fn inject_text(&self, text: &str) -> Result<(), i32> {
        let rc = unsafe { amirror_session_inject_text(self.session_id, text.as_ptr(), text.len()) };
        if rc == 0 {
            Ok(())
        } else {
            Err(rc)
        }
    }
}

impl Drop for CoreKernel {
    fn drop(&mut self) {
        pipewire_audio_stop();
        self.clear_effect_wakeup();
        let _guard = self.op_lock.write();
        if !self.handle.is_null() {
            unsafe {
                let _ = amirror_set_video_callback(self.session_id, None, ptr::null_mut());
                let _ = amirror_set_status_callback(self.session_id, None, ptr::null_mut());
                spina_kernel_close(self.handle);
            }
            self.handle = ptr::null_mut();
        }
    }
}

#[cfg(test)] pub fn parse_adb_exec_response(resp: &serde_json::Value) -> Result<String, String> {
    let ok = resp.get("ok").and_then(|v| v.as_bool()).unwrap_or(false);
    let status = resp.get("status").and_then(|v| v.as_i64());
    if !ok || status != Some(0) {
        let stderr = resp
            .get("stderr_b64")
            .and_then(|v| v.as_str())
            .and_then(|s| decode_base64_lossy(s).ok())
            .unwrap_or_default();
        let err = resp
            .get("error")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(ToString::to_string)
            .or_else(|| {
                let trimmed = stderr.trim();
                (!trimmed.is_empty()).then(|| trimmed.to_string())
            })
            .unwrap_or_else(|| match status {
                Some(code) => format!("adb exited with status {code}"),
                None => "adb unavailable".to_string(),
            });
        return Err(err);
    }
    let b64 = resp
        .get("stdout_b64")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    decode_base64_lossy(b64)
}

pub fn pipewire_audio_available() -> bool {
    unsafe { amirror_pw_audio_available() != 0 }
}

pub fn pipewire_audio_running() -> bool {
    unsafe { amirror_pw_audio_running() != 0 }
}

pub fn pipewire_audio_start(session_id: u64) -> Result<(), i32> {
    let rc = unsafe { amirror_pw_audio_start(session_id) };
    if rc == 0 {
        Ok(())
    } else {
        Err(rc)
    }
}

pub fn pipewire_audio_stop() {
    unsafe { amirror_pw_audio_stop() };
}

#[cfg(test)] fn decode_base64_lossy(input: &str) -> Result<String, String> {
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

    let clean: Vec<u8> = input.bytes().filter(|b| !b.is_ascii_whitespace()).collect();
    if clean.is_empty() {
        return Ok(String::new());
    }
    if clean.len() % 4 != 0 {
        return Err("invalid base64 payload from kernel".to_string());
    }
    let mut out = Vec::with_capacity((clean.len() / 4) * 3);
    for chunk in clean.chunks_exact(4) {
        let c0 = val(chunk[0]).ok_or_else(|| "invalid base64 byte".to_string())?;
        let c1 = val(chunk[1]).ok_or_else(|| "invalid base64 byte".to_string())?;
        let p2 = chunk[2] == b'=';
        let p3 = chunk[3] == b'=';
        let c2 = if p2 {
            0
        } else {
            val(chunk[2]).ok_or_else(|| "invalid base64 byte".to_string())?
        };
        let c3 = if p3 {
            0
        } else {
            val(chunk[3]).ok_or_else(|| "invalid base64 byte".to_string())?
        };
        let triple = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
        out.push(((triple >> 16) & 0xff) as u8);
        if !p2 {
            out.push(((triple >> 8) & 0xff) as u8);
        }
        if !p3 {
            out.push((triple & 0xff) as u8);
        }
    }
    Ok(String::from_utf8_lossy(&out).to_string())
}

pub fn locate_adb_path() -> Option<PathBuf> {
    if let Some(path_var) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path_var) {
            let candidate = dir.join("adb");
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    for fixed in ["/usr/bin/adb", "/usr/local/bin/adb"] {
        let p = PathBuf::from(fixed);
        if p.is_file() {
            return Some(p);
        }
    }
    for env_key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
        if let Some(root) = std::env::var_os(env_key) {
            let p = PathBuf::from(root).join("platform-tools").join("adb");
            if p.is_file() {
                return Some(p);
            }
        }
    }
    None
}

pub fn find_image_clipboard_helper_apk() -> Option<PathBuf> {
    for var in ["AMIRROR_APK_PATH", "AMIRROR_IMAGE_CLIPBOARD_HELPER_PATH"] {
        if let Ok(explicit) = std::env::var(var) {
            let p = PathBuf::from(explicit);
            if p.is_absolute() && p.is_file() {
                return Some(p);
            }
        }
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(dir) = exe.parent() {
            for rel in ["amirror.apk", "../share/amirror/amirror.apk"] {
                let p = dir.join(rel);
                if p.is_absolute() && p.is_file() {
                    return Some(p);
                }
            }
        }
    }
    for fixed in ["/usr/share/amirror/amirror.apk", "/usr/local/share/amirror/amirror.apk"] {
        let p = PathBuf::from(fixed);
        if p.is_file() {
            return Some(p);
        }
    }
    None
}

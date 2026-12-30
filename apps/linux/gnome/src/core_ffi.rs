//! Safe Rust wrappers around `libamirror_core.so` (`spina_kernel.h` + `amirror_media.h`)
//! and the native `libpipewire-0.3` RT playback hook.

use std::ffi::c_void;
use std::ptr;
use std::slice;
use std::sync::Mutex;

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
    #[allow(dead_code)]
    fn spina_kernel_close(handle: *mut SpinaKernelHandle);
    fn spina_buf_free(buf: SpinaBuf);

    fn amirror_media_abi_version() -> u32;
    #[allow(dead_code)]
    fn amirror_audio_read(session_id: u64, out_interleaved: *mut f32, frames: u32) -> u32;

    fn amirror_pw_audio_available() -> i32;
    fn amirror_pw_audio_running() -> i32;
    #[allow(dead_code)]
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

#[allow(dead_code)]
pub struct CoreKernel {
    handle: *mut SpinaKernelHandle,
    op_lock: Mutex<()>,
    pub session_id: u64,
    pub abi_version: u32,
    pub media_abi_version: u32,
}

unsafe impl Send for CoreKernel {}
unsafe impl Sync for CoreKernel {}

impl CoreKernel {
    pub fn open() -> Result<Self, String> {
        let abi_version = unsafe { spina_kernel_abi_version() };
        let media_abi_version = unsafe { amirror_media_abi_version() };
        if abi_version != 1 || media_abi_version != 1 {
            return Err(format!(
                "ABI mismatch: kernel={abi_version} media={media_abi_version} (expected 1/1)"
            ));
        }

        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut buf = SpinaBuf::empty();
        let rc = unsafe { spina_kernel_open(ptr::null(), 0, &mut handle, &mut buf) };
        let open_json = unsafe { take_buf_string(buf)? };
        if rc != 0 || handle.is_null() {
            return Err(format!("spina_kernel_open failed (rc={rc})"));
        }

        let parsed: serde_json::Value = serde_json::from_str(&open_json)
            .map_err(|e| format!("parse kernel snapshot: {e}"))?;
        let session_id = parsed
            .get("session_id")
            .and_then(|v| v.as_u64())
            .unwrap_or(0);

        Ok(Self {
            handle,
            op_lock: Mutex::new(()),
            session_id,
            abi_version,
            media_abi_version,
        })
    }

    pub fn dispatch(&self, cmd: &serde_json::Value) -> Result<serde_json::Value, String> {
        let _guard = self.op_lock.lock().map_err(|_| "kernel mutex poisoned".to_string())?;
        let payload = cmd.to_string();
        let mut buf = SpinaBuf::empty();
        let rc = unsafe {
            spina_kernel_dispatch(self.handle, payload.as_ptr(), payload.len(), &mut buf)
        };
        let text = unsafe { take_buf_string(buf)? };
        if rc != 0 {
            return Err(format!("spina_kernel_dispatch failed (rc={rc})"));
        }
        serde_json::from_str(&text).map_err(|e| format!("parse dispatch response: {e}"))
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

    pub fn list_adb_devices(&self) -> Result<String, String> {
        let cmd = serde_json::json!({
            "op": "adb_exec",
            "adb_path": "adb",
            "args": ["devices", "-l"],
            "timeout_ms": 4000,
        });
        let resp = self.dispatch(&cmd)?;
        parse_adb_exec_response(&resp)
    }

    #[allow(dead_code)]
    pub fn check_clipboard_privacy(
        &self,
        sync_mode: &str,
        types: &[&str],
        screen_locked: bool,
        sensitive: bool,
    ) -> Result<bool, String> {
        let cmd = serde_json::json!({
            "op": "clip_privacy_check",
            "mode": sync_mode,
            "types": types,
            "is_screen_locked": screen_locked,
            "is_sensitive": sensitive,
            "is_image": false,
        });
        let resp = self.dispatch(&cmd)?;
        Ok(resp
            .get("allowed")
            .and_then(|v| v.as_bool())
            .unwrap_or(false))
    }
}

impl Drop for CoreKernel {
    fn drop(&mut self) {
        pipewire_audio_stop();
        if !self.handle.is_null() {
            unsafe {
                spina_kernel_close(self.handle);
            }
            self.handle = ptr::null_mut();
        }
    }
}

pub fn parse_adb_exec_response(resp: &serde_json::Value) -> Result<String, String> {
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

#[allow(dead_code)]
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

fn decode_base64_lossy(input: &str) -> Result<String, String> {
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
    let _ = ptr::null::<c_void>();
    Ok(String::from_utf8_lossy(&out).to_string())
}

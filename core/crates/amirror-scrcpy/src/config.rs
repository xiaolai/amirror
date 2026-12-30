//! Typed, validated `scrcpy-server` 5.0.1 launch configuration (zero shell interpolation!).
//!
//! IMPORTANT protocol fact verified against official `scrcpy-server` 5.0.1 sources
//! (`Options.java:345-350`, `DesktopConnection.java:47-54`):
//! `scid` is parsed via `Integer.parseInt(value, 16)` as a **31-bit non-negative hex integer**
//! (`0x0000_0000..=0x7fff_ffff`), and creates `localabstract:scrcpy_%08x` (it rejects non-hex
//! prefixes such as `am_`). `amirror-scrcpy` therefore tracks its own live 31-bit `scid`s in
//! `LiveScidSet` and tears down only tunnels it owns.

use crate::audio::{active_audio_codec, AudioCodecKind};
use std::collections::HashSet;
use std::sync::{Arc, Mutex};

pub const PINNED_SCRCPY_SERVER_VERSION: &str = "5.0.1";
/// SHA-256 of official `scrcpy-server` v5.0.1 (733,930 bytes).
pub const PINNED_SCRCPY_SERVER_SHA256: &str =
    "764eb6f79811d5211fe9df341120882ba9994c7a61b897d7bf3fb662e53bc536";

pub const MAX_SCRCPY_BITRATE: u32 = 100_000_000;
pub const MIN_SCRCPY_BITRATE: u32 = 100_000;
pub const MAX_SCRCPY_SIZE: u32 = 4_096;
pub const MAX_SCRCPY_FPS: u32 = 240;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VideoCodecArg {
    H264,
    H265,
}

impl VideoCodecArg {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::H264 => "h264",
            Self::H265 => "h265",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VirtualDisplaySpec {
    pub width: u32,
    pub height: u32,
    pub dpi: u32,
    pub flex_display: bool,
    pub no_vd_destroy_content: bool,
}

#[derive(Clone, Debug)]
pub struct ServerLaunchConfig {
    pub scid: u32,
    pub remote_jar_path: String,
    pub video_codec: VideoCodecArg,
    pub audio_codec: AudioCodecKind,
    pub max_size: u32,
    pub max_fps: u32,
    pub video_bit_rate: u32,
    pub audio_enabled: bool,
    pub control_enabled: bool,
    pub display_id: u32,
    pub new_display: Option<VirtualDisplaySpec>,
    pub stay_awake: bool,
    pub power_off_on_close: bool,
    pub tunnel_forward: bool,
}

impl ServerLaunchConfig {
    pub fn new(scid: u32) -> Self {
        let masked_scid = scid & 0x7FFF_FFFF;
        Self {
            scid: masked_scid,
            remote_jar_path: format!("/data/local/tmp/amirror-scrcpy-{masked_scid:08x}.jar"),
            video_codec: VideoCodecArg::H264,
            audio_codec: active_audio_codec(),
            max_size: 1920,
            max_fps: 60,
            video_bit_rate: 8_000_000,
            audio_enabled: true,
            control_enabled: true,
            display_id: 0,
            new_display: None,
            stay_awake: false,
            power_off_on_close: false,
            tunnel_forward: false,
        }
    }

    pub fn scid_hex(&self) -> String {
        format!("{:08x}", self.scid & 0x7FFF_FFFF)
    }

    pub fn socket_abstract_name(&self) -> String {
        format!("localabstract:scrcpy_{:08x}", self.scid & 0x7FFF_FFFF)
    }

    pub fn validate(&self) -> Result<(), &'static str> {
        if self.scid > 0x7FFF_FFFF {
            return Err("scid must fit in 31-bit non-negative hex range");
        }
        if !self.remote_jar_path.starts_with("/data/local/tmp/")
            || self.remote_jar_path.contains("..")
            || self.remote_jar_path.bytes().any(|b| !(b.is_ascii_alphanumeric() || b"/-_.".contains(&b)))
        {
            return Err("invalid remote_jar_path");
        }
        if self.max_size > MAX_SCRCPY_SIZE {
            return Err("max_size must be in [0, 4096]");
        }
        if self.max_fps == 0 || self.max_fps > MAX_SCRCPY_FPS {
            return Err("max_fps must be in [1, 240]");
        }
        if self.video_bit_rate < MIN_SCRCPY_BITRATE || self.video_bit_rate > MAX_SCRCPY_BITRATE {
            return Err("video_bit_rate must be in [100_000, 100_000_000]");
        }
        if let Some(ref vd) = self.new_display {
            if vd.width == 0 || vd.width > MAX_SCRCPY_SIZE || vd.height == 0 || vd.height > MAX_SCRCPY_SIZE {
                return Err("virtual display dimensions out of range");
            }
            if vd.dpi < 72 || vd.dpi > 960 {
                return Err("virtual display dpi out of range");
            }
        }
        Ok(())
    }

    /// Builds `adb shell` argv passed directly to `app_process` without shell interpolation.
    pub fn to_adb_shell_args(&self, serial: &str) -> Result<Vec<String>, &'static str> {
        self.validate()?;
        let mut args = vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            format!("CLASSPATH={}", self.remote_jar_path),
            "app_process".to_string(),
            "/".to_string(),
            "com.genymobile.scrcpy.Server".to_string(),
            PINNED_SCRCPY_SERVER_VERSION.to_string(),
            format!("scid={}", self.scid_hex()),
            "log_level=info".to_string(),
            "video=true".to_string(),
            format!("video_codec={}", self.video_codec.as_str()),
            format!("video_bit_rate={}", self.video_bit_rate),
            format!("max_size={}", self.max_size),
            format!("max_fps={}", self.max_fps),
            format!("audio={}", self.audio_enabled),
            format!("audio_codec={}", self.audio_codec.as_str()),
            format!("control={}", self.control_enabled),
            "clipboard_autosync=false".to_string(),
            "send_device_meta=false".to_string(),
            "send_frame_meta=true".to_string(),
            "send_stream_meta=true".to_string(),
            format!("tunnel_forward={}", self.tunnel_forward),
            format!("stay_awake={}", self.stay_awake),
            format!("power_off_on_close={}", self.power_off_on_close),
        ];
        if let Some(ref vd) = self.new_display {
            args.push(format!("new_display={}x{}/{}", vd.width, vd.height, vd.dpi));
            if vd.flex_display {
                args.push("flex_display=true".to_string());
            }
            if vd.no_vd_destroy_content {
                args.push("vd_destroy_content=false".to_string());
            }
        } else {
            args.push(format!("display_id={}", self.display_id));
        }
        Ok(args)
    }
}

/// Thread-safe set tracking ONLY active 31-bit hex `scid`s owned by this `aMirror` process.
#[derive(Clone, Debug, Default)]
pub struct LiveScidSet {
    inner: Arc<Mutex<HashSet<u32>>>,
}

impl LiveScidSet {
    pub fn register(&self, scid: u32) -> LiveScidGuard {
        let masked = scid & 0x7FFF_FFFF;
        if let Ok(mut set) = self.inner.lock() {
            set.insert(masked);
        }
        LiveScidGuard {
            scid: masked,
            inner: Arc::clone(&self.inner),
        }
    }

    pub fn contains(&self, scid: u32) -> bool {
        self.inner
            .lock()
            .map(|set| set.contains(&(scid & 0x7FFF_FFFF)))
            .unwrap_or(false)
    }

    pub fn active_hex_ids(&self) -> Vec<String> {
        self.inner
            .lock()
            .map(|set| set.iter().map(|s| format!("{s:08x}")).collect())
            .unwrap_or_default()
    }
}

pub struct LiveScidGuard {
    scid: u32,
    inner: Arc<Mutex<HashSet<u32>>>,
}

impl LiveScidGuard {
    pub fn scid(&self) -> u32 {
        self.scid
    }
}

impl Drop for LiveScidGuard {
    fn drop(&mut self) {
        if let Ok(mut set) = self.inner.lock() {
            set.remove(&self.scid);
        }
    }
}

/// Validates Android package names strictly before invoking `am start`.
pub fn is_valid_android_package(pkg: &str) -> bool {
    let mut parts = pkg.split('.');
    let Some(first) = parts.next() else {
        return false;
    };
    if first.is_empty() {
        return false;
    }
    let check_part = |part: &str| {
        let mut chars = part.chars();
        match chars.next() {
            Some(c) if c.is_ascii_alphabetic() => {
                chars.all(|ch| ch.is_ascii_alphanumeric() || ch == '_')
            }
            _ => false,
        }
    };
    check_part(first) && parts.all(check_part)
}

/// Extracts `id=<N>` printed by `scrcpy-server` 5.0.1 when spawning a virtual display.
pub fn parse_virtual_display_id(output: &str) -> Option<u32> {
    for line in output.lines() {
        if let Some(pos) = line.find("id=") {
            let digits: String = line[pos + 3..]
                .chars()
                .take_while(|c| c.is_ascii_digit())
                .collect();
            if !digits.is_empty() {
                if let Ok(id) = digits.parse::<u32>() {
                    return Some(id);
                }
            }
        }
    }
    None
}

/// Builds `am start -W` argv targeting virtual display `display_id` (or main display `0` fallback).
pub fn build_am_start_args(serial: &str, component_or_pkg: &str, display_id: u32) -> Result<Vec<String>, &'static str> {
    let pkg = component_or_pkg.split('/').next().unwrap_or(component_or_pkg);
    if !is_valid_android_package(pkg) {
        return Err("invalid Android package identifier");
    }
    Ok(vec![
        "-s".to_string(),
        serial.to_string(),
        "shell".to_string(),
        "am".to_string(),
        "start".to_string(),
        "-W".to_string(),
        "--display".to_string(),
        display_id.to_string(),
        component_or_pkg.to_string(),
    ])
}

fn extract_display_id(text: &str) -> Option<u32> {
    for needle in ["displayId=", "displayId "] {
        if let Some(pos) = text.find(needle) {
            let digits: String = text[pos + needle.len()..]
                .chars()
                .take_while(|c| c.is_ascii_digit())
                .collect();
            if !digits.is_empty() {
                if let Ok(id) = digits.parse::<u32>() {
                    return Some(id);
                }
            }
        }
    }
    None
}

/// Parses `dumpsys display` output to locate the active built-in display (for foldable followers).
/// Supports both `DisplayDeviceInfo{...displayId=N...}` and
/// `mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 7, ..., type INTERNAL, state ON}`.
pub fn parse_active_builtin_display(dumpsys: &str) -> Option<u32> {
    let mut current_id: Option<u32> = None;
    let mut is_builtin = false;
    let mut is_on = false;
    for line in dumpsys.lines() {
        let trimmed = line.trim();
        let entry = trimmed
            .strip_prefix("DisplayDeviceInfo{")
            .or_else(|| trimmed.strip_prefix("mBaseDisplayInfo=DisplayInfo{"));
        if let Some(rest) = entry {
            if let (Some(id), true, true) = (current_id, is_builtin, is_on) {
                return Some(id);
            }
            is_builtin = rest.contains("type INTERNAL") || rest.contains("Built-in");
            is_on = rest.contains("state ON");
            current_id = extract_display_id(rest);
        } else if let Some(rest) = trimmed.strip_prefix("mDisplayId=") {
            if current_id.is_none() {
                current_id = rest.trim().parse::<u32>().ok();
            }
        } else if trimmed.contains("state ON") {
            is_on = true;
        }
    }
    if let (Some(id), true, true) = (current_id, is_builtin, is_on) {
        return Some(id);
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn foldable_base_display_info_parses_active_builtin_id() {
        // Matches tests/macos/FoldScaleSmoke.swift:12-14
        let dumpsys = r#"
  Display: mDisplayId=7
    mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 7, real 1080 x 1272, uniqueId "local:456", type INTERNAL, state ON}
"#;
        assert_eq!(parse_active_builtin_display(dumpsys), Some(7));

        let off_then_on = r#"
    mBaseDisplayInfo=DisplayInfo{"Cover Screen", displayId 0, real 1080 x 2400, uniqueId "local:123", type INTERNAL, state OFF}
    mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 7, real 1080 x 1272, uniqueId "local:456", type INTERNAL, state ON}
"#;
        assert_eq!(parse_active_builtin_display(off_then_on), Some(7));
    }

    #[test]
    fn launch_config_validates_bounds_and_avoids_shell_interp() {
        let mut cfg = ServerLaunchConfig::new(0x414D_1234);
        cfg.new_display = Some(VirtualDisplaySpec {
            width: 1080,
            height: 2400,
            dpi: 420,
            flex_display: true,
            no_vd_destroy_content: true,
        });
        let args = cfg.to_adb_shell_args("SERIAL;rm -rf /").expect("argv");
        assert!(args.contains(&"scid=414d1234".to_string()));
        assert!(args.contains(&"clipboard_autosync=false".to_string()));
        assert!(args.contains(&"new_display=1080x2400/420".to_string()));
        assert!(args.contains(&"flex_display=true".to_string()));
        assert!(args.contains(&"vd_destroy_content=false".to_string()));
        assert_eq!(cfg.socket_abstract_name(), "localabstract:scrcpy_414d1234");

        cfg.max_fps = 0;
        assert!(cfg.validate().is_err());
        cfg.max_fps = 60;
        cfg.remote_jar_path = "/data/local/tmp/../evil.jar".to_string();
        assert!(cfg.validate().is_err());

        assert_eq!(parse_virtual_display_id("INFO: New display created id=42\n"), Some(42));
        assert!(is_valid_android_package("com.example.app_1"));
        assert!(!is_valid_android_package("com.example;id"));
        let dumpsys = "  DisplayDeviceInfo{\"Built-in Screen\": displayId=1, state ON, type INTERNAL}\n";
        assert_eq!(parse_active_builtin_display(dumpsys), Some(1));

        let live = LiveScidSet::default();
        let guard = live.register(0x1234);
        assert!(live.contains(0x1234));
        drop(guard);
        assert!(!live.contains(0x1234));
    }
}

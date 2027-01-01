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
/// Upper bound for explicit `camera_size=WxH` (Pixel 10a front sensor reports `4208x3072`).
pub const MAX_CAMERA_SIZE: u32 = 8_192;
pub const MAX_SCRCPY_FPS: u32 = 240;

/// Device-side watchdog heartbeat cadence and silence timeout (seconds).
/// A 2s heartbeat with a 10s timeout tolerates 4 dropped beats (~8s Wi-Fi blip)
/// while restoring phone audio ~10-12s after walk-away, Mac sleep, or host SIGKILL.
pub const WATCHDOG_HEARTBEAT_INTERVAL_SECS: u64 = 2;
pub const WATCHDOG_TIMEOUT_SECS: u32 = 10;
pub const WATCHDOG_HEARTBEAT_PAYLOAD: &[u8] = b"k\n";

/// Returns true iff `hex` is a strictly 8-char lowercase 31-bit non-negative hex `scid`.
pub fn is_valid_scid_hex(hex: &str) -> bool {
    let bytes = hex.as_bytes();
    bytes.len() == 8
        && matches!(bytes[0], b'0'..=b'7')
        && bytes
            .iter()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b))
}

/// Exact `AudioSource` names verified via `dexdump` on `scrcpy-server` 5.0.1.
pub const ALLOWED_AUDIO_SOURCES: &[&str] = &[
    "output",
    "mic",
    "playback",
    "mic-unprocessed",
    "mic-camcorder",
    "mic-voice-recognition",
    "mic-voice-communication",
    "voice-call",
    "voice-call-uplink",
    "voice-call-downlink",
    "voice-performance",
];

pub fn is_valid_audio_source(source: &str) -> bool {
    ALLOWED_AUDIO_SOURCES.contains(&source)
}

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

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum VideoSourceArg {
    #[default]
    Display,
    Camera,
}

impl VideoSourceArg {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Display => "display",
            Self::Camera => "camera",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CameraFacingArg {
    Back,
    Front,
}

impl CameraFacingArg {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Back => "back",
            Self::Front => "front",
        }
    }
}

/// Strictly validates `camera_size` as `<W>x<H>` with ASCII digits and `1..=MAX_CAMERA_SIZE`.
pub fn is_valid_camera_size(size: &str) -> bool {
    let Some((w_str, h_str)) = size.split_once('x') else {
        return false;
    };
    if h_str.contains('x') || w_str.is_empty() || h_str.is_empty() {
        return false;
    }
    if !w_str.bytes().all(|b| b.is_ascii_digit()) || !h_str.bytes().all(|b| b.is_ascii_digit()) {
        return false;
    }
    match (w_str.parse::<u32>(), h_str.parse::<u32>()) {
        (Ok(w), Ok(h)) => (1..=MAX_CAMERA_SIZE).contains(&w) && (1..=MAX_CAMERA_SIZE).contains(&h),
        _ => false,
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
    pub video_source: VideoSourceArg,
    pub video_codec: VideoCodecArg,
    pub audio_codec: AudioCodecKind,
    pub max_size: u32,
    pub max_fps: u32,
    pub video_bit_rate: u32,
    pub video_enabled: bool,
    pub audio_enabled: bool,
    pub audio_source: Option<String>,
    pub audio_dup: bool,
    pub control_enabled: bool,
    pub clipboard_autosync: bool,
    pub display_id: u32,
    pub new_display: Option<VirtualDisplaySpec>,
    pub camera_facing: Option<CameraFacingArg>,
    pub camera_size: Option<String>,
    pub camera_fps: Option<u32>,
    pub camera_torch: bool,
    pub camera_zoom: Option<f32>,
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
            video_source: VideoSourceArg::Display,
            video_codec: VideoCodecArg::H264,
            audio_codec: active_audio_codec(),
            max_size: 1920,
            max_fps: 60,
            video_bit_rate: 8_000_000,
            video_enabled: true,
            audio_enabled: true,
            audio_source: None,
            audio_dup: false,
            control_enabled: true,
            clipboard_autosync: false,
            display_id: 0,
            new_display: None,
            camera_facing: None,
            camera_size: None,
            camera_fps: None,
            camera_torch: false,
            camera_zoom: None,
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
            || self
                .remote_jar_path
                .bytes()
                .any(|b| !(b.is_ascii_alphanumeric() || b"/-_.".contains(&b)))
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
        if let Some(ref src) = self.audio_source {
            if !is_valid_audio_source(src) {
                return Err("unsupported audio_source");
            }
        }
        if self.audio_dup && self.audio_source.as_deref() != Some("playback") {
            return Err("audio_dup requires audio_source=playback");
        }
        if let Some(ref vd) = self.new_display {
            if vd.width == 0
                || vd.width > MAX_SCRCPY_SIZE
                || vd.height == 0
                || vd.height > MAX_SCRCPY_SIZE
            {
                return Err("virtual display dimensions out of range");
            }
            if vd.dpi < 72 || vd.dpi > 960 {
                return Err("virtual display dpi out of range");
            }
        }
        match self.video_source {
            VideoSourceArg::Display => {
                if self.camera_facing.is_some()
                    || self.camera_size.is_some()
                    || self.camera_fps.is_some()
                    || self.camera_torch
                    || self.camera_zoom.is_some()
                {
                    return Err("camera options require video_source=camera");
                }
            }
            VideoSourceArg::Camera => {
                if self.new_display.is_some() {
                    return Err("video_source=camera cannot be combined with new_display");
                }
                if self.camera_facing.is_none() {
                    return Err("camera_facing is required when video_source=camera");
                }
                if let Some(ref sz) = self.camera_size {
                    if !is_valid_camera_size(sz) {
                        return Err("camera_size must be strict WxH within [1, 8192]");
                    }
                }
                if let Some(fps) = self.camera_fps {
                    if fps == 0 || fps > MAX_SCRCPY_FPS {
                        return Err("camera_fps must be in [1, 240]");
                    }
                }
                if self.camera_torch && self.camera_facing != Some(CameraFacingArg::Back) {
                    return Err("camera_torch requires camera_facing=back");
                }
                if let Some(zoom) = self.camera_zoom {
                    if !zoom.is_finite() || zoom <= 0.0 {
                        return Err("camera_zoom must be finite and > 0");
                    }
                }
            }
        }
        Ok(())
    }

    /// Returns effective control socket setting (`false` enforced for `video_source=camera`).
    pub fn effective_control_enabled(&self) -> bool {
        if self.video_source == VideoSourceArg::Camera {
            false
        } else {
            self.control_enabled
        }
    }

    /// Builds `adb shell` argv passed directly to `app_process` without shell interpolation.
    pub fn to_adb_shell_args(&self, serial: &str) -> Result<Vec<String>, &'static str> {
        self.validate()?;
        let effective_control = self.effective_control_enabled();
        let effective_autosync = effective_control && self.clipboard_autosync;
        let is_camera = self.video_source == VideoSourceArg::Camera;
        let effective_max_size = if is_camera && self.camera_size.is_some() {
            0
        } else {
            self.max_size
        };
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
            format!("video={}", self.video_enabled),
            format!("video_codec={}", self.video_codec.as_str()),
            format!("video_bit_rate={}", self.video_bit_rate),
            format!("max_size={effective_max_size}"),
            format!("max_fps={}", self.max_fps),
            format!("audio={}", self.audio_enabled),
            format!("audio_codec={}", self.audio_codec.as_str()),
            format!("control={effective_control}"),
            format!("clipboard_autosync={effective_autosync}"),
            "send_device_meta=false".to_string(),
            "send_frame_meta=true".to_string(),
            "send_stream_meta=true".to_string(),
            format!("tunnel_forward={}", self.tunnel_forward),
            format!("stay_awake={}", if is_camera { false } else { self.stay_awake }),
            format!(
                "power_off_on_close={}",
                if is_camera { false } else { self.power_off_on_close }
            ),
        ];
        if let Some(ref src) = self.audio_source {
            args.push(format!("audio_source={src}"));
        }
        if self.audio_dup {
            args.push("audio_dup=true".to_string());
        }
        if is_camera {
            args.push("video_source=camera".to_string());
            // scrcpy-server 5.0.1 defaults i-frame-interval to 10s; camera mode has control=false
            // (no RESET_VIDEO), so request 1s GOP cadence for responsive mid-session recordings.
            args.push("video_codec_options=i-frame-interval=1".to_string());
            if let Some(facing) = self.camera_facing {
                args.push(format!("camera_facing={}", facing.as_str()));
            }
            if let Some(ref sz) = self.camera_size {
                args.push(format!("camera_size={sz}"));
            }
            if let Some(fps) = self.camera_fps {
                args.push(format!("camera_fps={fps}"));
            }
            if self.camera_torch {
                args.push("camera_torch=true".to_string());
            }
            if let Some(zoom) = self.camera_zoom {
                args.push(format!("camera_zoom={zoom}"));
            }
        } else if let Some(ref vd) = self.new_display {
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

    /// Builds `adb shell -T <script>` wrapping `com.genymobile.scrcpy.Server` in a POSIX/mksh
    /// heartbeat watchdog so walk-away, Mac sleep (`SIGSTOP`/lid close), host crash (`SIGKILL`),
    /// and graceful stdin EOF all terminate `app_process` promptly (`SIGTERM` -> `SIGKILL`).
    pub fn to_adb_watchdog_shell_args(
        &self,
        serial: &str,
        timeout_secs: u32,
    ) -> Result<Vec<String>, &'static str> {
        if !(1..=120).contains(&timeout_secs) {
            return Err("watchdog timeout_secs must be in [1, 120]");
        }
        let raw_args = self.to_adb_shell_args(serial)?;
        if raw_args.len() < 5 {
            return Err("invalid scrcpy shell args");
        }
        let classpath_arg = &raw_args[3];
        let Some(jar_path) = classpath_arg.strip_prefix("CLASSPATH=") else {
            return Err("missing CLASSPATH prefix in scrcpy args");
        };
        let mut launch_cmd = format!("CLASSPATH={}", shell_single_quote(jar_path));
        for arg in &raw_args[4..] {
            launch_cmd.push(' ');
            launch_cmd.push_str(&shell_single_quote(arg));
        }
        // Zero double quotes, zero newlines, zero backticks for Windows `adb.exe` + Android `mksh` parity.
        // Parent traps HUP/INT/TERM (adbd disconnect); watchdog loops on fd 3 stdin (`read -t`)
        // AND parent liveness (`kill -0 $SHPID`). `app_process` closes fd 3 and reads `/dev/null`.
        let script = format!(
            "exec 3<&0; SHPID=$$; WP=; {launch_cmd} </dev/null 3<&- >/dev/null 2>&1 & SP=$!; \
             cleanup() {{ trap '' HUP INT TERM; kill -TERM $SP 2>/dev/null; i=0; \
             while [ $i -lt 10 ] && kill -0 $SP 2>/dev/null; do \
             if sleep 0.1 2>/dev/null; then i=$((i+1)); else sleep 1; break; fi; done; \
             kill -0 $SP 2>/dev/null && kill -KILL $SP 2>/dev/null; }}; \
             trap 'cleanup; [ $WP ] && kill $WP 2>/dev/null; [ $WP ] && wait $WP 2>/dev/null; exit 129' HUP; \
             trap 'cleanup; [ $WP ] && kill $WP 2>/dev/null; [ $WP ] && wait $WP 2>/dev/null; exit 143' INT TERM; \
             ( trap 'exit 0' HUP INT TERM; \
             while kill -0 $SP 2>/dev/null && kill -0 $SHPID 2>/dev/null; do \
             IFS= read -r -t {timeout_secs} hb <&3; \
             if [ $? -ne 0 ]; then cleanup; exit 0; fi; done; \
             kill -0 $SHPID 2>/dev/null || cleanup ) & \
             WP=$!; wait $SP; SRC=$?; kill $WP 2>/dev/null; wait $WP 2>/dev/null; exit $SRC"
        );
        Ok(vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "-T".to_string(),
            script,
        ])
    }
}

/// Validates a remote `/data/local/tmp/...` jar path (empty permitted to skip direct removal).
fn is_valid_remote_jar_path(path: &str) -> bool {
    path.is_empty()
        || (path.starts_with("/data/local/tmp/")
            && !path.contains("..")
            && path
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"/-_.".contains(&b)))
}

/// Builds a surgical POSIX/mksh script that:
/// 1. Terminates ONLY `com.genymobile.scrcpy.Server` processes matching `scid={scid:08x}`
///    (`SIGTERM`, poll up to 1s for graceful `CleanUp`, then `SIGKILL` if still alive).
/// 2. Removes `remote_jar_path` (if non-empty and valid under `/data/local/tmp/`).
/// 3. Sweeps stale `/data/local/tmp/amirror-scrcpy-<hex>.jar` files not belonging to any
///    live `scid` in `live_scid_hexes` or any running `com.genymobile.scrcpy.Server` process.
pub fn build_kill_remote_scrcpy_script(
    scid: u32,
    remote_jar_path: &str,
    live_scid_hexes: &[String],
) -> Result<String, &'static str> {
    if !is_valid_remote_jar_path(remote_jar_path) {
        return Err("invalid remote_jar_path");
    }
    let scid_hex = format!("{:08x}", scid & 0x7FFF_FFFF);
    let safe_live: Vec<&str> = live_scid_hexes
        .iter()
        .map(String::as_str)
        .filter(|h| is_valid_scid_hex(h))
        .collect();
    let live_list = safe_live.join(" ");
    let rm_direct = if remote_jar_path.is_empty() {
        String::new()
    } else {
        format!("rm -f {}; ", shell_single_quote(remote_jar_path))
    };
    // Single `grep -al` pass avoids forking `tr` ~800x over `/proc/[0-9]*` (stays <50ms on Android).
    Ok(format!(
        "files=$(grep -al 'com\\.genymobile\\.scrcpy\\.Server' /proc/[0-9]*/cmdline 2>/dev/null); \
         pids=; live_scids=' '; \
         for f in $files; do \
         pid=${{f#/proc/}}; pid=${{pid%/cmdline}}; [ $pid = $$ ] && continue; \
         cmd=$(tr '\\000' ' ' < $f 2>/dev/null) || continue; \
         case $cmd in sh\\ *|/system/bin/sh\\ *|/bin/sh\\ *|mksh\\ *|/system/bin/mksh\\ *) continue ;; esac; \
         case \" $cmd \" in \
         *com.genymobile.scrcpy.Server*' 'scid={scid_hex}' '*) pids=\"$pids $pid\" ;; \
         *com.genymobile.scrcpy.Server*' 'scid=*) \
         rest=${{cmd#*scid=}}; jid=${{rest%% *}}; \
         case $jid in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) live_scids=\"$live_scids$jid \" ;; esac ;; \
         esac; done; \
         if [ -n \"$pids\" ]; then kill -TERM $pids 2>/dev/null; i=0; \
         while [ $i -lt 10 ]; do alive=; for pid in $pids; do kill -0 $pid 2>/dev/null && alive=1; done; \
         [ -z \"$alive\" ] && break; \
         if sleep 0.1 2>/dev/null; then i=$((i+1)); else sleep 1; break; fi; done; \
         for pid in $pids; do kill -0 $pid 2>/dev/null && kill -KILL $pid 2>/dev/null; done; fi; \
         {rm_direct}\
         for j in $(find /data/local/tmp -maxdepth 1 -type f -name 'amirror-scrcpy-*.jar' -mmin +5 2>/dev/null); do \
         b=${{j##*/}}; jhex=${{b#amirror-scrcpy-}}; jhex=${{jhex%.jar}}; \
         case $jhex in [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) continue ;; esac; \
         case ' {live_list} ' in *' '$jhex' '*) continue ;; esac; \
         case \"$live_scids\" in *' '$jhex' '*) continue ;; esac; \
         rm -f \"$j\"; done"
    ))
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

/// Validates an Android component string (`pkg/activity`) belonging strictly to `expected_pkg`.
/// Allows nested class `$` separators (e.g. `org.example.chat/.Main$Nested`) and rejects shell chars.
pub fn is_valid_android_component(expected_pkg: &str, component: &str) -> bool {
    if !is_valid_android_package(expected_pkg) {
        return false;
    }
    let Some((pkg, cls)) = component.split_once('/') else {
        return false;
    };
    if pkg != expected_pkg || cls.is_empty() || cls.contains('/') {
        return false;
    }
    let body = cls.strip_prefix('.').unwrap_or(cls);
    if body.is_empty() {
        return false;
    }
    body.split('.').all(|seg| {
        let mut chars = seg.chars();
        match chars.next() {
            Some(c) if c.is_ascii_alphabetic() || c == '_' || c == '$' => {
                chars.all(|ch| ch.is_ascii_alphanumeric() || ch == '_' || ch == '$')
            }
            _ => false,
        }
    })
}

/// POSIX single-quoting helper safe for `adb shell` arguments containing `$` nested class names.
pub fn shell_single_quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

/// Strictly extracts virtual display ID from `scrcpy-server` 5.0.1 output:
/// matches lines starting with `[server] INFO: New display: ... (id=<N>)` where `1 <= N <= i32::MAX`.
pub fn parse_virtual_display_id(output: &str) -> Option<u32> {
    for raw_line in output.lines() {
        let line = raw_line.trim_end_matches('\r').trim();
        let Some(rest) = line.strip_prefix("[server] INFO: New display:") else {
            continue;
        };
        let Some(open) = rest.rfind("(id=") else {
            continue;
        };
        let after = &rest[open + 4..];
        let Some(digits) = after.strip_suffix(')') else {
            continue;
        };
        if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
            continue;
        }
        if let Ok(id) = digits.parse::<u32>() {
            if (1..=i32::MAX as u32).contains(&id) {
                return Some(id);
            }
        }
    }
    None
}

/// Builds `cmd package resolve-activity` argv for resolving a package's launcher component.
pub fn build_resolve_activity_args(
    serial: &str,
    package: &str,
    category: &str,
) -> Result<Vec<String>, &'static str> {
    if !is_valid_android_package(package) {
        return Err("invalid Android package identifier");
    }
    if category != "android.intent.category.LAUNCHER"
        && category != "android.intent.category.LEANBACK_LAUNCHER"
    {
        return Err("unsupported launcher category");
    }
    Ok(vec![
        "-s".to_string(),
        serial.to_string(),
        "shell".to_string(),
        "-T".to_string(),
        "cmd".to_string(),
        "package".to_string(),
        "resolve-activity".to_string(),
        "--brief".to_string(),
        "--user".to_string(),
        "current".to_string(),
        "-a".to_string(),
        "android.intent.action.MAIN".to_string(),
        "-c".to_string(),
        category.to_string(),
        "-p".to_string(),
        package.to_string(),
    ])
}

/// Extracts and validates `<pkg>/<activity>` from `cmd package resolve-activity --brief` output.
pub fn parse_launcher_component(output: &str, expected_pkg: &str) -> Option<String> {
    let last = output.lines().rev().find(|l| !l.trim().is_empty())?.trim();
    if is_valid_android_component(expected_pkg, last) {
        Some(last.to_string())
    } else {
        None
    }
}

/// Builds `am start -W` argv targeting virtual display `display_id` (omits `--display` when `0`).
/// Validates component ownership strictly and single-quotes `-n` component safely for `adb shell`.
pub fn build_am_start_args(
    serial: &str,
    expected_pkg: &str,
    component: &str,
    display_id: u32,
) -> Result<Vec<String>, &'static str> {
    build_am_start_args_with_category(
        serial,
        expected_pkg,
        component,
        display_id,
        "android.intent.category.LAUNCHER",
    )
}

/// Builds `am start -W` argv with an explicit validated launcher category.
pub fn build_am_start_args_with_category(
    serial: &str,
    expected_pkg: &str,
    component: &str,
    display_id: u32,
    category: &str,
) -> Result<Vec<String>, &'static str> {
    if !is_valid_android_component(expected_pkg, component) {
        return Err("invalid Android component identifier");
    }
    if category != "android.intent.category.LAUNCHER"
        && category != "android.intent.category.LEANBACK_LAUNCHER"
    {
        return Err("unsupported launcher category");
    }
    let mut args = vec![
        "-s".to_string(),
        serial.to_string(),
        "shell".to_string(),
        "-T".to_string(),
        "am".to_string(),
        "start".to_string(),
        "-W".to_string(),
    ];
    if display_id > 0 {
        args.push("--display".to_string());
        args.push(display_id.to_string());
    }
    args.push("-a".to_string());
    args.push("android.intent.action.MAIN".to_string());
    args.push("-c".to_string());
    args.push(category.to_string());
    args.push("-n".to_string());
    args.push(shell_single_quote(component));
    Ok(args)
}

/// Builds a direct `am start -W [--display <id>] -a MAIN -c LAUNCHER -p <pkg>` argv
/// rejecting invalid or shell-injectable package IDs.
pub fn build_am_start_package_args(
    serial: &str,
    package: &str,
    display_id: u32,
) -> Result<Vec<String>, &'static str> {
    if !is_valid_android_package(package) {
        return Err("invalid Android package identifier");
    }
    let mut args = vec![
        "-s".to_string(),
        serial.to_string(),
        "shell".to_string(),
        "-T".to_string(),
        "am".to_string(),
        "start".to_string(),
        "-W".to_string(),
    ];
    if display_id > 0 {
        args.push("--display".to_string());
        args.push(display_id.to_string());
    }
    args.push("-a".to_string());
    args.push("android.intent.action.MAIN".to_string());
    args.push("-c".to_string());
    args.push("android.intent.category.LAUNCHER".to_string());
    args.push("-p".to_string());
    args.push(package.to_string());
    Ok(args)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PhonePosture {
    Folded,
    HalfOpen,
    Unfolded,
    Unknown,
}

/// Parses `cmd device_state state` / `dumpsys device_state` committed posture matching AndroidControlsSmoke.
pub fn parse_phone_posture(output: &str) -> PhonePosture {
    let mut state_name: Option<&str> = None;
    for line in output.lines() {
        let trimmed = line.trim();
        if let Some(pos) = trimmed.find("Committed state: DeviceState{") {
            let body = &trimmed[pos..];
            if let Some(npos) = body.find("name='") {
                let rest = &body[npos + 6..];
                if let Some(end) = rest.find('\'') {
                    state_name = Some(&rest[..end]);
                }
            }
        }
    }
    match state_name {
        Some("CLOSED_HALL" | "CLOSED" | "FOLDED") => PhonePosture::Folded,
        Some("TENT" | "HALF_OPENED_QVD" | "HALF_OPENED_MAIN") => PhonePosture::HalfOpen,
        Some("OPENED" | "OPENED_HALL" | "UNFOLDED") => PhonePosture::Unfolded,
        _ => PhonePosture::Unknown,
    }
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

fn extract_unique_id(text: &str) -> Option<String> {
    for needle in ["uniqueId=\"", "uniqueId \""] {
        if let Some(pos) = text.find(needle) {
            let rest = &text[pos + needle.len()..];
            if let Some(end) = rest.find('"') {
                return Some(rest[..end].to_string());
            }
        }
    }
    None
}

/// Parses `dumpsys display` (+ optional `cmd device_state state` output) to locate the active
/// built-in display ID, supporting:
/// - Foldable `mIsCliDisplay=true/false` panels paired with `CLOSED_HALL -> cover`, `OPENED -> inner`
/// - `Display id N: DisplayInfo{displayId N, state ON, type INTERNAL, ...}, isValid=true`
///   (rejecting ambiguous multiple active panels, `DOZE`, `VIRTUAL`, or `isValid=false`)
/// - `mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId N, ..., type INTERNAL, state ON}`
pub fn parse_active_builtin_display(dumpsys: &str) -> Option<u32> {
    // 1. Check foldable `mIsCliDisplay` + `mBaseDisplayInfo` panel map guided by committed posture.
    let posture = parse_phone_posture(dumpsys);
    let mut pending_uid: Option<String> = None;
    let mut uid_is_cli: std::collections::BTreeMap<String, bool> = std::collections::BTreeMap::new();
    let mut base_panels: Vec<(u32, String, bool)> = Vec::new(); // (display_id, unique_id, is_on)

    for raw in dumpsys.lines() {
        let trimmed = raw.trim();
        if trimmed.starts_with("DisplayDeviceInfo{") {
            pending_uid = extract_unique_id(trimmed);
        } else if trimmed.starts_with("mIsCliDisplay=") {
            if let Some(ref uid) = pending_uid {
                let is_cli = trimmed.ends_with("true");
                uid_is_cli.insert(uid.clone(), is_cli);
            }
        } else if let Some(rest) = trimmed.strip_prefix("mBaseDisplayInfo=DisplayInfo{") {
            if rest.contains("type INTERNAL") {
                if let (Some(id), Some(uid)) = (extract_display_id(rest), extract_unique_id(rest)) {
                    let is_on = rest.contains("state ON");
                    base_panels.push((id, uid, is_on));
                }
            }
        }
    }

    if !uid_is_cli.is_empty() && !base_panels.is_empty() {
        match posture {
            PhonePosture::Folded => {
                if let Some((id, _, _)) = base_panels
                    .iter()
                    .find(|(_, uid, _)| uid_is_cli.get(uid) == Some(&true))
                {
                    return Some(*id);
                }
            }
            PhonePosture::Unfolded => {
                if let Some((id, _, _)) = base_panels
                    .iter()
                    .find(|(_, uid, _)| uid_is_cli.get(uid) == Some(&false))
                {
                    return Some(*id);
                }
            }
            PhonePosture::HalfOpen => {
                // In tent / half-open posture, prefer the unique awake/ON panel (e.g., cover screen 7)
                // before falling back to the inner non-CLI panel.
                let on_panels: Vec<u32> = base_panels
                    .iter()
                    .filter(|(_, _, is_on)| *is_on)
                    .map(|(id, _, _)| *id)
                    .collect();
                if on_panels.len() == 1 {
                    return Some(on_panels[0]);
                }
                if on_panels.len() > 1 {
                    return None; // Both panels awake -> ambiguous; fail closed.
                }
                if let Some((id, _, _)) = base_panels
                    .iter()
                    .find(|(_, uid, _)| uid_is_cli.get(uid) == Some(&false))
                {
                    return Some(*id);
                }
            }
            PhonePosture::Unknown => {
                // Without posture, do not guess between cover and inner panel.
                let on_panels: Vec<u32> = base_panels
                    .iter()
                    .filter(|(_, _, is_on)| *is_on)
                    .map(|(id, _, _)| *id)
                    .collect();
                if on_panels.len() == 1 {
                    return Some(on_panels[0]);
                }
                if on_panels.len() > 1 {
                    return None; // Both panels awake -> ambiguous; fail closed.
                }
                return None;
            }
        }
    }

    // 2. Check `Display id N: DisplayInfo{...}, isValid=true` lines (strict ambiguity rejection).
    let mut display_info_matches = Vec::new();
    for raw in dumpsys.lines() {
        let trimmed = raw.trim();
        if trimmed.starts_with("Display id ")
            && trimmed.contains("DisplayInfo{")
            && trimmed.contains("state ON")
            && trimmed.contains("type INTERNAL")
            && trimmed.contains("isValid=true")
        {
            if let Some(id) = extract_display_id(trimmed) {
                display_info_matches.push(id);
            }
        }
    }
    if display_info_matches.len() == 1 {
        return Some(display_info_matches[0]);
    }
    if display_info_matches.len() > 1 {
        return None;
    }

    // 3. Fallback for `DisplayDeviceInfo{...displayId=N...}` or `mBaseDisplayInfo=DisplayInfo{...}`.
    let mut matches: Vec<u32> = Vec::new();
    let mut current_id: Option<u32> = None;
    let mut is_builtin = false;
    let mut is_on = false;
    for raw in dumpsys.lines() {
        let trimmed = raw.trim();
        let entry = trimmed
            .strip_prefix("DisplayDeviceInfo{")
            .or_else(|| trimmed.strip_prefix("mBaseDisplayInfo=DisplayInfo{"));
        if let Some(rest) = entry {
            if let (Some(id), true, true) = (current_id, is_builtin, is_on) {
                if !matches.contains(&id) {
                    matches.push(id);
                }
            }
            is_builtin = rest.contains("type INTERNAL") || rest.contains("Built-in");
            is_on = rest.contains("state ON");
            current_id = extract_display_id(rest);
        } else if let Some(rest) = trimmed.strip_prefix("mDisplayId=") {
            if current_id.is_none() {
                current_id = rest.trim().parse::<u32>().ok();
            }
        } else if trimmed.contains("state ON") && !trimmed.contains("type VIRTUAL") {
            is_on = true;
        }
    }
    if let (Some(id), true, true) = (current_id, is_builtin, is_on) {
        if !matches.contains(&id) {
            matches.push(id);
        }
    }
    if matches.len() == 1 {
        Some(matches[0])
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_launcher_smoke_parity() {
        assert!(!is_valid_android_package("org.bad;false"));
        assert!(!is_valid_android_package("org.$(id)"));
        assert!(is_valid_android_package("com.example.app_1"));
        assert!(is_valid_android_component("org.example.chat", "org.example.chat/.Main$Nested"));
        assert!(is_valid_android_component("org.example.tv", "org.example.tv/com.vendor.TvActivity"));
        assert!(!is_valid_android_component("org.example.invalid", "org.example.invalid/.Main;echo injected"));
        assert!(!is_valid_android_component("org.example.invalid", "org.example.invalid.other/.Launcher"));

        assert_eq!(parse_virtual_display_id("[server] INFO: New display: 1600x1200/160 (id=12)"), Some(12));
        assert_eq!(parse_virtual_display_id("[server] INFO: New display: 1600x1200/160 (id=12)\r"), Some(12));
        assert_eq!(parse_virtual_display_id("On original display (id=0)"), None);
        assert_eq!(parse_virtual_display_id("[server] INFO: New display: 1600x1200/160 (id=0)"), None);
        assert_eq!(parse_virtual_display_id("[server] INFO: New display: 1600x1200/160 (id=2147483648)"), None);
        assert_eq!(parse_virtual_display_id("other log New display: 1600x1200/160 (id=12)"), None);

        let args12 = build_am_start_args("test-serial", "org.example.chat", "org.example.chat/.Main$Nested", 12)
            .expect("args12");
        assert!(args12.contains(&"--display".to_string()));
        assert!(args12.contains(&"'org.example.chat/.Main$Nested'".to_string()));
        let args0 = build_am_start_args("test-serial", "org.example.chat", "org.example.chat/.Main$Nested", 0)
            .expect("args0");
        assert!(!args0.contains(&"--display".to_string()));
    }

    #[test]
    fn android_controls_and_fold_scale_smoke_parity() {
        for name in ["CLOSED_HALL", "CLOSED", "FOLDED"] {
            let s = format!("Committed state: DeviceState{{identifier=5, name='{name}', app_accessible=true}}");
            assert_eq!(parse_phone_posture(&s), PhonePosture::Folded);
        }
        for name in ["TENT", "HALF_OPENED_QVD", "HALF_OPENED_MAIN"] {
            let s = format!("Committed state: DeviceState{{identifier=5, name='{name}', app_accessible=true}}");
            assert_eq!(parse_phone_posture(&s), PhonePosture::HalfOpen);
        }
        for name in ["OPENED", "OPENED_HALL", "UNFOLDED"] {
            let s = format!("Committed state: DeviceState{{identifier=5, name='{name}', app_accessible=true}}");
            assert_eq!(parse_phone_posture(&s), PhonePosture::Unfolded);
        }
        assert_eq!(parse_phone_posture("Committed state: DeviceState{identifier=5, name='DEFAULT'}"), PhonePosture::Unknown);
        assert_eq!(parse_phone_posture("5"), PhonePosture::Unknown);

        let disp = "Display id 1: DisplayInfo{displayId 1, state ON, type INTERNAL, something}, isValid=true";
        assert_eq!(parse_active_builtin_display(disp), Some(1));
        assert_eq!(
            parse_active_builtin_display(&format!("{disp}\n{}", disp.replace("id 1:", "id 2:"))),
            None
        );
        assert_eq!(parse_active_builtin_display(&disp.replace("ON,", "DOZE,")), None);
        assert_eq!(parse_active_builtin_display(&disp.replace("INTERNAL,", "VIRTUAL,")), None);
        assert_eq!(parse_active_builtin_display(&disp.replace("true", "false")), None);

        let panels = r#"
  DisplayDeviceInfo{"Built-in Screen": uniqueId="local:135"}
    mIsCliDisplay=false
  DisplayDeviceInfo{"Built-in Screen": uniqueId="local:246"}
    mIsCliDisplay=true
    mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 0, state OFF, committedState OFF, type INTERNAL, uniqueId "local:135"}
    mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 7, state OFF, committedState OFF, type INTERNAL, uniqueId "local:246"}
    mBaseDisplayInfo=DisplayInfo{"scrcpy", displayId 42, state ON, committedState UNKNOWN, type VIRTUAL, uniqueId "virtual:42"}
"#;
        let closed = "\nCommitted state: DeviceState{identifier=11, name='CLOSED_HALL'}";
        let opened = "\nCommitted state: DeviceState{identifier=18, name='OPENED'}";
        assert_eq!(parse_active_builtin_display(&format!("{panels}{closed}")), Some(7));
        assert_eq!(parse_active_builtin_display(&format!("{panels}{opened}")), Some(0));
        assert_eq!(parse_active_builtin_display(panels), None);
        let lit_cover = panels.replace("displayId 7, state OFF", "displayId 7, state ON");
        assert_eq!(parse_active_builtin_display(&lit_cover), Some(7));
        let half_open = "\nCommitted state: DeviceState{identifier=12, name='HALF_OPENED_QVD'}";
        assert_eq!(parse_active_builtin_display(&format!("{lit_cover}{half_open}")), Some(7));
        assert_eq!(parse_active_builtin_display(&format!("{panels}{half_open}")), Some(0));

        // Matches tests/macos/FoldScaleSmoke.swift:12-14
        let fold_scale = r#"
  Display: mDisplayId=7
    mBaseDisplayInfo=DisplayInfo{"Built-in Screen", displayId 7, real 1080 x 1272, uniqueId "local:456", type INTERNAL, state ON}
"#;
        assert_eq!(parse_active_builtin_display(fold_scale), Some(7));
    }

    #[test]
    fn launch_config_validates_bounds_and_clipboard_autosync() {
        let mut cfg = ServerLaunchConfig::new(0x414D_1234);
        cfg.clipboard_autosync = true;
        cfg.new_display = Some(VirtualDisplaySpec {
            width: 1080,
            height: 2400,
            dpi: 420,
            flex_display: true,
            no_vd_destroy_content: true,
        });
        let args = cfg.to_adb_shell_args("SERIAL;rm -rf /").expect("argv");
        assert!(args.contains(&"scid=414d1234".to_string()));
        assert!(args.contains(&"clipboard_autosync=true".to_string()));
        assert!(args.contains(&"new_display=1080x2400/420".to_string()));
        assert!(args.contains(&"flex_display=true".to_string()));
        assert!(args.contains(&"vd_destroy_content=false".to_string()));
        assert_eq!(cfg.socket_abstract_name(), "localabstract:scrcpy_414d1234");

        cfg.max_fps = 0;
        assert!(cfg.validate().is_err());
        cfg.max_fps = 60;
        cfg.remote_jar_path = "/data/local/tmp/../evil.jar".to_string();
        assert!(cfg.validate().is_err());

        let live = LiveScidSet::default();
        let guard = live.register(0x1234);
        assert!(live.contains(0x1234));
        drop(guard);
        assert!(!live.contains(0x1234));
    }

    #[test]
    fn audio_source_allowlist_and_audio_dup_validation() {
        let mut cfg = ServerLaunchConfig::new(0x1020);
        cfg.audio_source = Some("playback".to_string());
        cfg.audio_dup = true;
        let args = cfg.to_adb_shell_args("SERIAL").expect("valid playback+dup");
        assert!(args.contains(&"audio_source=playback".to_string()));
        assert!(args.contains(&"audio_dup=true".to_string()));

        cfg.audio_source = Some("mic".to_string());
        assert!(cfg.validate().is_err(), "audio_dup requires playback");
        cfg.audio_dup = false;
        let mic_args = cfg.to_adb_shell_args("SERIAL").expect("valid mic");
        assert!(mic_args.contains(&"audio_source=mic".to_string()));
        assert!(!mic_args.contains(&"audio_dup=true".to_string()));

        cfg.audio_source = Some("output;rm -rf /".to_string());
        assert!(cfg.validate().is_err(), "injectable audio_source rejected");
        cfg.audio_source = None;
        cfg.audio_dup = true;
        assert!(cfg.validate().is_err(), "audio_dup without playback rejected");
        for allowed in ALLOWED_AUDIO_SOURCES {
            assert!(is_valid_audio_source(allowed));
        }
    }

    #[test]
    fn camera_config_validation_forces_control_false_and_formats_exact_args() {
        let mut cfg = ServerLaunchConfig::new(0x2040);
        cfg.video_source = VideoSourceArg::Camera;
        cfg.control_enabled = true;
        cfg.clipboard_autosync = true;
        cfg.stay_awake = true;
        cfg.power_off_on_close = true;
        assert!(cfg.validate().is_err(), "camera_facing required");

        cfg.camera_facing = Some(CameraFacingArg::Back);
        cfg.camera_size = Some("1280x720".to_string());
        cfg.camera_fps = Some(30);
        cfg.camera_torch = true;
        cfg.camera_zoom = Some(1.5);
        cfg.audio_enabled = false;

        let args = cfg.to_adb_shell_args("PIXEL").expect("valid back camera");
        assert!(args.contains(&"video_source=camera".to_string()));
        assert!(args.contains(&"video_codec_options=i-frame-interval=1".to_string()));
        assert!(args.contains(&"camera_facing=back".to_string()));
        assert!(args.contains(&"camera_size=1280x720".to_string()));
        assert!(args.contains(&"camera_fps=30".to_string()));
        assert!(args.contains(&"camera_torch=true".to_string()));
        assert!(args.contains(&"camera_zoom=1.5".to_string()));
        assert!(args.contains(&"control=false".to_string()));
        assert!(args.contains(&"clipboard_autosync=false".to_string()));
        assert!(args.contains(&"stay_awake=false".to_string()));
        assert!(args.contains(&"power_off_on_close=false".to_string()));
        assert!(args.contains(&"max_size=0".to_string()));
        assert!(args.contains(&"audio=false".to_string()));
        assert!(!args.iter().any(|a| a.starts_with("display_id=")));
        assert!(!args.iter().any(|a| a.starts_with("new_display=")));

        // Front camera accepts native high-res size (4208x3072) and rejects torch.
        cfg.camera_facing = Some(CameraFacingArg::Front);
        cfg.camera_size = Some("4208x3072".to_string());
        assert!(cfg.validate().is_err(), "torch must fail on front camera");
        cfg.camera_torch = false;
        let front_args = cfg.to_adb_shell_args("PIXEL").expect("valid front camera");
        assert!(front_args.contains(&"camera_facing=front".to_string()));
        assert!(!front_args.iter().any(|a| a.starts_with("camera_torch=")));

        // Reject malformed camera_size, fps, zoom, new_display, and display+camera mixing.
        for bad in ["", "0x720", "1280x0", "1280X720", "1280x720;id", "9000x100", "1280x720x1"] {
            assert!(!is_valid_camera_size(bad), "expected reject for {bad}");
        }
        assert!(is_valid_camera_size("4000x3000"));
        cfg.camera_size = Some("bad".to_string());
        assert!(cfg.validate().is_err());
        cfg.camera_size = Some("1280x720".to_string());
        cfg.camera_fps = Some(0);
        assert!(cfg.validate().is_err());
        cfg.camera_fps = Some(241);
        assert!(cfg.validate().is_err());
        cfg.camera_fps = Some(60);
        for bad_zoom in [0.0, -1.0, f32::NAN, f32::INFINITY] {
            cfg.camera_zoom = Some(bad_zoom);
            assert!(cfg.validate().is_err(), "expected reject for zoom {bad_zoom}");
        }
        cfg.camera_zoom = None;
        cfg.new_display = Some(VirtualDisplaySpec {
            width: 720,
            height: 1280,
            dpi: 320,
            flex_display: false,
            no_vd_destroy_content: false,
        });
        assert!(cfg.validate().is_err());

        let mut disp = ServerLaunchConfig::new(0x2041);
        disp.camera_torch = true;
        assert!(disp.validate().is_err());
        disp.camera_torch = false;
        disp.camera_facing = Some(CameraFacingArg::Back);
        assert!(disp.validate().is_err());
    }

    #[test]
    fn watchdog_shell_args_preserve_playback_and_avoid_double_quotes() {
        let mut cfg = ServerLaunchConfig::new(0x414D_0007);
        cfg.audio_enabled = true;
        cfg.audio_source = Some("playback".to_string());
        let args = cfg
            .to_adb_watchdog_shell_args("192.0.2.10:5555", WATCHDOG_TIMEOUT_SECS)
            .expect("watchdog args");
        assert_eq!(&args[..4], &["-s", "192.0.2.10:5555", "shell", "-T"]);
        let script = &args[4];
        assert!(script.contains("CLASSPATH='/data/local/tmp/amirror-scrcpy-414d0007.jar' 'app_process'"));
        assert!(script.contains("'scid=414d0007'"));
        assert!(script.contains("'audio_source=playback'"));
        assert!(script.contains("read -r -t 10 hb <&3"));
        assert!(script.contains("</dev/null 3<&- >/dev/null 2>&1 &"));
        assert!(script.contains("kill -0 $SHPID"));
        assert!(script.contains("kill -TERM $SP"));
        assert!(script.contains("kill -KILL $SP"));
        assert!(!script.contains('"'), "zero double quotes for Windows adb.exe safety");
        assert!(!script.contains('\n'), "single-line shell command");
        assert!(cfg.to_adb_watchdog_shell_args("S", 0).is_err());
        assert!(cfg.to_adb_watchdog_shell_args("S", 121).is_err());
    }

    #[test]
    fn kill_remote_scrcpy_script_targets_exact_scid_and_filters_live_jars() {
        assert!(is_valid_scid_hex("414d0007"));
        assert!(!is_valid_scid_hex("814d0007"));
        assert!(!is_valid_scid_hex("414d0007;id"));
        assert!(!is_valid_scid_hex("414D0007"));
        assert!(build_kill_remote_scrcpy_script(0x1234, "/tmp/../evil.jar", &[]).is_err());

        let live = vec!["414d0099".to_string(), "bad;rm -rf /".to_string()];
        let script = build_kill_remote_scrcpy_script(
            0x414D_0007,
            "/data/local/tmp/amirror-scrcpy-414d0007.jar",
            &live,
        )
        .expect("kill script");
        assert!(script.contains("scid=414d0007' '"));
        assert!(script.contains("rm -f '/data/local/tmp/amirror-scrcpy-414d0007.jar'"));
        assert!(script.contains("case ' 414d0099 ' in"));
        assert!(!script.contains("bad;rm"));
        assert!(script.contains("kill -TERM $pids"));
        assert!(script.contains("kill -KILL $pid"));
        assert!(script.contains("-mmin +5"), "orphan jar sweep must skip recently pushed jars");
    }

    #[cfg(unix)]
    #[test]
    fn watchdog_script_terminates_child_on_eof_and_silence() {
        use std::io::Write;
        use std::os::unix::fs::PermissionsExt;
        use std::process::{Command, Stdio};
        use std::time::{Duration, Instant};

        // Pick a POSIX shell supporting `read -t` (mksh on Android, bash on macOS/Linux).
        let shell_bin = if Command::new("bash")
            .args(["-c", "IFS= read -r -t 1 x </dev/null; [ $? -ne 0 ]"])
            .status()
            .is_ok_and(|s| s.success())
        {
            "bash"
        } else {
            return;
        };

        let dir = std::env::temp_dir().join(format!("amirror-wd-exec-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let pid_file = dir.join("child.pid");
        let fake_app = dir.join("app_process");
        std::fs::write(
            &fake_app,
            format!("#!/bin/sh\necho $$ > \"{}\"\nexec sleep 30\n", pid_file.display()),
        )
        .unwrap();
        let mut perms = std::fs::metadata(&fake_app).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&fake_app, perms).unwrap();

        let cfg = ServerLaunchConfig::new(0x414D_0079);
        let args = cfg.to_adb_watchdog_shell_args("SERIAL", 1).expect("wd args");
        let script = &args[4];
        let path_env = format!(
            "{}:{}",
            dir.display(),
            std::env::var("PATH").unwrap_or_default()
        );
        let read_pid = |pf: &std::path::Path| -> u32 {
            let deadline = Instant::now() + Duration::from_secs(2);
            while Instant::now() < deadline {
                if let Ok(s) = std::fs::read_to_string(pf) {
                    if let Ok(pid) = s.trim().parse::<u32>() {
                        return pid;
                    }
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            panic!("fake app_process did not record pid");
        };
        let pid_alive = |pid: u32| -> bool {
            Command::new("kill")
                .args(["-0", &pid.to_string()])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success())
        };

        // Case A: stdin EOF terminates child immediately.
        let mut child = Command::new(shell_bin)
            .args(["-c", script])
            .env("PATH", &path_env)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn watchdog");
        let mut stdin = child.stdin.take().unwrap();
        let spid = read_pid(&pid_file);
        stdin.write_all(b"k\n").unwrap();
        stdin.flush().unwrap();
        std::thread::sleep(Duration::from_millis(200));
        assert!(pid_alive(spid), "heartbeat must keep child alive");
        drop(stdin);
        let _ = child.wait();
        let deadline = Instant::now() + Duration::from_secs(2);
        while pid_alive(spid) && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert!(!pid_alive(spid), "stdin EOF must terminate child");

        // Case B: silence past timeout (no EOF) terminates child.
        let _ = std::fs::remove_file(&pid_file);
        let mut child2 = Command::new(shell_bin)
            .args(["-c", script])
            .env("PATH", &path_env)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn watchdog 2");
        let _keep_open = child2.stdin.take().unwrap();
        let spid2 = read_pid(&pid_file);
        let deadline2 = Instant::now() + Duration::from_secs(4);
        while pid_alive(spid2) && Instant::now() < deadline2 {
            std::thread::sleep(Duration::from_millis(50));
        }
        let still_alive = pid_alive(spid2);
        let _ = child2.kill();
        let _ = child2.wait();
        if still_alive {
            let _ = Command::new("kill").args(["-KILL", &spid2.to_string()]).status();
        }
        let _ = std::fs::remove_dir_all(&dir);
        assert!(!still_alive, "heartbeat timeout must terminate child even with stdin open");
    }
}

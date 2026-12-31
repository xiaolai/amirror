//! Single-owner `SessionCoordinator` (`SessionOrchestrator`):
//! - Authoritative `sessions` slice (`snapshot_slice(DIRTY_SESSIONS)`) keyed by `session_id`
//! - Multi-window focus router (`register`, `focus`, `close` with key-window fallback)
//! - Canonical quality preset table, codec/clipboard/audio-source normalization, and
//!   privacy-safe `build_session_config` JSON assembly
//! - Reconnect backoff FSM respecting `suppress_auto_mirror`
//! - Per-session recording state and gain/mute tracking (forwarded outside locks to `core-rt`)
//!
//! Locking invariant:
//! - `mark_dirty` updates atomics just before releasing `inner` so `snapshot_slice` stays coherent.
//! - `notify_wakeup` runs strictly AFTER releasing `inner`.

use crate::defaults;
use crate::generated_protocol::{SessionSnapshotRow, SessionsSlice, DIRTY_SESSIONS};
use crate::profile_store::{DeviceProfile, GlobalPrefs};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};

pub const MIN_GAIN: f32 = 0.0;
pub const MAX_GAIN: f32 = 2.0;
pub const RECONNECT_BACKOFF_MS: &[u64] = &[500, 1_000, 2_000, 4_000, 8_000];

pub struct SessionWakeupHooks {
    pub mark_dirty: Arc<dyn Fn(u64) -> (u64, u64) + Send + Sync>,
    pub notify_wakeup: Arc<dyn Fn(u64, u64) + Send + Sync>,
}

/// Maps all canonical and legacy quality preset names to `(max_size, video_bit_rate)`.
pub fn quality_preset_params(quality: &str) -> (u32, u32) {
    match quality.trim() {
        "Low bandwidth" | "LowLatency" => (1280, 4_000_000),
        "High quality" | "HighDetail" => (2560, 16_000_000),
        "Native resolution" | "Native" => (4096, 24_000_000),
        _ => (1920, 8_000_000),
    }
}

/// Normalizes video codec names to `"h264"` or `"h265"`.
pub fn normalize_video_codec(raw: Option<&str>) -> &'static str {
    match raw.map(str::trim).map(str::to_ascii_lowercase).as_deref() {
        Some("h265" | "hevc") => "h265",
        _ => "h264",
    }
}

/// Normalizes clipboard sync mode across camelCase and snake_case callers (fail-closed `"off"` on unknown).
pub fn normalize_clipboard_mode(raw: &str) -> &'static str {
    match raw.trim() {
        "text_and_images" | "textAndImages" => "textAndImages",
        "text_only" | "textOnly" => "textOnly",
        "off" => "off",
        _ => "off",
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NormalizedAudioSource {
    pub preset: &'static str,
    pub scrcpy_audio_source: &'static str,
    pub audio_dup: bool,
}

/// Normalizes `AudioSourcePreset` identifiers verified against `scrcpy-server` 5.0.1.
/// Defaults to `"playback"` (unity pre-volume capture on Android 13+) for `None` or unrecognized inputs;
/// explicit `"output"`, `"playbackDup"`/`"playback_dup"`, and `"mic"` remain intact.
pub fn normalize_audio_source(raw: Option<&str>) -> NormalizedAudioSource {
    match raw.map(str::trim) {
        Some("output") => NormalizedAudioSource {
            preset: "output",
            scrcpy_audio_source: "output",
            audio_dup: false,
        },
        Some("playbackDup" | "playback_dup") => NormalizedAudioSource {
            preset: "playbackDup",
            scrcpy_audio_source: "playback",
            audio_dup: true,
        },
        Some("mic") => NormalizedAudioSource {
            preset: "mic",
            scrcpy_audio_source: "mic",
            audio_dup: false,
        },
        _ => NormalizedAudioSource {
            preset: "playback",
            scrcpy_audio_source: "playback",
            audio_dup: false,
        },
    }
}

pub fn parse_android_major(raw: &str) -> Option<u32> {
    let head = raw.trim().split(['.', '-', ' ']).next()?;
    if head.is_empty() || !head.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    head.parse::<u32>().ok()
}

/// Computes bounded exponential reconnect delay; returns `None` when auto-reconnect is suppressed or disabled.
pub fn next_reconnect_delay_ms(
    attempt: u32,
    auto_reconnect: bool,
    suppress_auto_mirror: bool,
) -> Option<u64> {
    if !auto_reconnect || suppress_auto_mirror {
        return None;
    }
    let idx = (attempt as usize).min(RECONNECT_BACKOFF_MS.len() - 1);
    RECONNECT_BACKOFF_MS.get(idx).copied()
}

/// Sanitizes linear gain into `[0.0, 2.0]`, returning `Err` on NaN/infinite values.
pub fn sanitize_session_gain(gain: f32) -> Result<f32, &'static str> {
    if !gain.is_finite() {
        return Err("gain must be finite");
    }
    Ok(gain.clamp(MIN_GAIN, MAX_GAIN))
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct VirtualDisplayInput {
    pub width: u32,
    pub height: u32,
    pub dpi: u32,
    pub flex_display: bool,
    pub no_vd_destroy_content: bool,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct CameraConfigInput {
    pub facing: Option<String>,
    pub size: Option<String>,
    pub fps: Option<u32>,
    pub torch: bool,
    pub zoom: Option<f64>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct SessionConfigOverrides {
    pub video_quality: Option<String>,
    pub video_codec: Option<String>,
    pub max_fps: Option<i64>,
    pub audio_enabled: Option<bool>,
    pub audio_source: Option<String>,
    pub clipboard_sync_mode: Option<String>,
    pub clipboard_auto_sync_enabled: Option<bool>,
    pub stay_awake: Option<bool>,
    pub power_off_on_close: Option<bool>,
    pub auto_reconnect: Option<bool>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct SessionConfigRequest {
    pub adb_path: String,
    pub port: Option<u16>,
    pub serial: String,
    pub hardware_serial: Option<String>,
    pub server_jar_path: String,
    pub display_id: Option<u32>,
    pub android_version: Option<String>,
    pub start_app: Option<String>,
    pub new_display: Option<VirtualDisplayInput>,
    pub camera_config: Option<CameraConfigInput>,
    pub clipboard_agent_available: Option<bool>,
    pub overrides: SessionConfigOverrides,
    pub global_defaults: SessionConfigOverrides,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct BuiltSessionConfig {
    pub ok: bool,
    pub config: Value,
    pub video_codec: String,
    pub audio_source_preset: String,
    pub audio_source: String,
    pub audio_dup: bool,
    pub max_size: u32,
    pub video_bit_rate: u32,
    pub clipboard_autosync: bool,
}

/// Assembles normalized `amirror_session_start` config JSON from `DeviceProfile` + global defaults + overrides.
pub fn build_session_config(
    req: &SessionConfigRequest,
    profile: Option<&DeviceProfile>,
    _global: Option<&GlobalPrefs>,
) -> Result<BuiltSessionConfig, &'static str> {
    if req.adb_path.trim().is_empty()
        || req.serial.trim().is_empty()
        || req.server_jar_path.trim().is_empty()
    {
        return Err("adb_path, serial, and server_jar_path are required");
    }

    let is_camera = req.camera_config.is_some();
    let quality = req
        .overrides
        .video_quality
        .as_deref()
        .or_else(|| profile.map(|p| p.mirror_video_quality.as_str()))
        .or(req.global_defaults.video_quality.as_deref())
        .unwrap_or(defaults::DEFAULT_MIRROR_VIDEO_QUALITY);
    let (preset_max_size, bit_rate) = quality_preset_params(quality);
    let codec = normalize_video_codec(
        req.overrides
            .video_codec
            .as_deref()
            .or_else(|| profile.and_then(|p| p.mirror_video_codec.as_deref()))
            .or(req.global_defaults.video_codec.as_deref()),
    );
    let fps = req
        .overrides
        .max_fps
        .or_else(|| profile.map(|p| p.mirror_fps))
        .or(req.global_defaults.max_fps)
        .unwrap_or(defaults::DEFAULT_MIRROR_FPS)
        .max(1);
    let audio_enabled = if is_camera {
        false
    } else {
        req.overrides
            .audio_enabled
            .or_else(|| profile.map(|p| p.mirror_audio_enabled))
            .or(req.global_defaults.audio_enabled)
            .unwrap_or(defaults::DEFAULT_MIRROR_AUDIO_ENABLED)
    };
    let explicit_audio_source = req
        .overrides
        .audio_source
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| {
            profile
                .and_then(|p| p.mirror_audio_source.as_deref())
                .filter(|s| !s.trim().is_empty())
        })
        .or_else(|| {
            req.global_defaults
                .audio_source
                .as_deref()
                .filter(|s| !s.trim().is_empty())
        });
    let audio_src = match explicit_audio_source {
        Some(raw) => normalize_audio_source(Some(raw)),
        None if req
            .android_version
            .as_deref()
            .and_then(parse_android_major)
            .is_some_and(|major| major > 0 && major < 13) =>
        {
            normalize_audio_source(Some("output"))
        }
        None => normalize_audio_source(None),
    };
    let clip_mode_raw = req
        .overrides
        .clipboard_sync_mode
        .as_deref()
        .or_else(|| profile.map(|p| p.mirror_clipboard_sync_mode.as_str()))
        .or(req.global_defaults.clipboard_sync_mode.as_deref())
        .unwrap_or(defaults::DEFAULT_MIRROR_CLIPBOARD_SYNC_MODE);
    let clip_mode = normalize_clipboard_mode(clip_mode_raw);
    let clip_pref_enabled = req.overrides.clipboard_auto_sync_enabled.unwrap_or(true);
    let has_agent = req.clipboard_agent_available.unwrap_or(false);
    // Honest wire boundary: stock scrcpy-server 5.0.1 carries no IS_SENSITIVE metadata,
    // so keep clipboard_autosync false unless a verified ClipboardAgent is live.
    let clipboard_autosync =
        !is_camera && has_agent && clip_mode != "off" && clip_pref_enabled;

    let stay_awake = if is_camera {
        false
    } else {
        req.overrides
            .stay_awake
            .or_else(|| profile.map(|p| p.mirror_keep_phone_screen_awake))
            .or(req.global_defaults.stay_awake)
            .unwrap_or(defaults::DEFAULT_MIRROR_KEEP_PHONE_SCREEN_AWAKE)
    };
    let power_off_on_close = if is_camera {
        false
    } else {
        req.overrides
            .power_off_on_close
            .or_else(|| profile.and_then(|p| p.mirror_power_off_on_close))
            .or(req.global_defaults.power_off_on_close)
            .unwrap_or(false)
    };
    let auto_reconnect = if is_camera {
        false
    } else {
        req.overrides
            .auto_reconnect
            .or_else(|| profile.map(|p| p.mirror_auto_reconnect))
            .or(req.global_defaults.auto_reconnect)
            .unwrap_or(defaults::DEFAULT_MIRROR_AUTO_RECONNECT)
    };
    let display_id = if is_camera || req.new_display.is_some() {
        0
    } else {
        req.display_id.unwrap_or(0)
    };
    let max_size = if is_camera { 0 } else { preset_max_size };

    let mut cfg = json!({
        "adb_path": req.adb_path,
        "port": req.port.unwrap_or(5037),
        "serial": req.serial,
        "server_jar_path": req.server_jar_path,
        "video_codec": codec,
        "max_size": max_size,
        "max_fps": fps,
        "video_bit_rate": bit_rate,
        "audio_enabled": audio_enabled,
        "audio_source": audio_src.scrcpy_audio_source,
        "audio_dup": audio_src.audio_dup,
        "clipboard_autosync": clipboard_autosync,
        "display_id": display_id,
        "stay_awake": stay_awake,
        "power_off_on_close": power_off_on_close,
        "auto_reconnect": auto_reconnect,
    });

    if let Some(map) = cfg.as_object_mut() {
        if let Some(cam) = &req.camera_config {
            let facing = match cam.facing.as_deref() {
                Some("front") => "front",
                _ => "back",
            };
            map.insert("video_source".to_string(), json!("camera"));
            map.insert("camera_facing".to_string(), json!(facing));
            map.insert("camera_torch".to_string(), json!(facing == "back" && cam.torch));
            if let Some(sz) = cam.size.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                map.insert("camera_size".to_string(), json!(sz));
            }
            if let Some(cfps) = cam.fps.filter(|&f| f > 0) {
                map.insert("camera_fps".to_string(), json!(cfps));
            }
            if let Some(zoom) = cam.zoom.filter(|z| z.is_finite() && *z > 0.0) {
                map.insert("camera_zoom".to_string(), json!(zoom));
            }
        } else {
            if let Some(app) = req.start_app.as_deref().filter(|s| !s.is_empty()) {
                map.insert("start_app".to_string(), json!(app));
            }
            if let Some(vd) = &req.new_display {
                map.insert(
                    "new_display".to_string(),
                    json!({
                        "width": vd.width,
                        "height": vd.height,
                        "dpi": vd.dpi,
                        "flex_display": vd.flex_display,
                        "no_vd_destroy_content": vd.no_vd_destroy_content,
                    }),
                );
            }
        }
    }

    Ok(BuiltSessionConfig {
        ok: true,
        config: cfg,
        video_codec: codec.to_string(),
        audio_source_preset: audio_src.preset.to_string(),
        audio_source: audio_src.scrcpy_audio_source.to_string(),
        audio_dup: audio_src.audio_dup,
        max_size,
        video_bit_rate: bit_rate,
        clipboard_autosync,
    })
}

#[derive(Clone, Debug, Default)]
pub struct SessionPatch {
    pub action: String,
    pub session_id: u64,
    pub serial: Option<String>,
    pub hardware_serial: Option<String>,
    pub kind: Option<String>,
    pub display_id: Option<u32>,
    pub key_window_session_id: Option<u64>,
    pub status: Option<String>,
    pub recording_active: Option<bool>,
    pub audio_enabled: Option<bool>,
    pub audio_source: Option<String>,
    pub audio_dup: Option<bool>,
    pub video_codec: Option<String>,
    pub suppress_auto_mirror: Option<bool>,
    pub last_message: Option<String>,
}

pub type SessionActionResult = (Option<u64>, Option<String>, Vec<u64>, Vec<SessionSnapshotRow>);

struct SessionInner {
    order: Vec<u64>,
    entries: BTreeMap<u64, SessionSnapshotRow>,
    focused_session_id: Option<u64>,
}

pub struct SessionCoordinator {
    inner: Mutex<SessionInner>,
    hooks: SessionWakeupHooks,
}

impl SessionCoordinator {
    pub fn new(hooks: SessionWakeupHooks) -> Self {
        Self {
            inner: Mutex::new(SessionInner {
                order: Vec::new(),
                entries: BTreeMap::new(),
                focused_session_id: None,
            }),
            hooks,
        }
    }

    fn emit_dirty(&self, notify_args: Option<(u64, u64)>) {
        if let Some((rev, mask)) = notify_args {
            (self.hooks.notify_wakeup)(rev, mask);
        }
    }

    /// Registers, focuses, updates status/recording, or closes a session entry.
    /// Returns `(focused_session_id, active_serial, matching_serial_session_ids, rows)`.
    pub fn apply_session_action(
        &self,
        patch: SessionPatch,
    ) -> Result<SessionActionResult, String> {
        let mut notify: Option<(u64, u64)> = None;
        let out = {
            let mut st = self
                .inner
                .lock()
                .map_err(|_| "session lock poisoned".to_string())?;
            let action = if patch.action.is_empty() {
                "focus"
            } else {
                patch.action.as_str()
            };
            let mut dirty = false;
            match action {
                "register" => {
                    if patch.session_id == 0 {
                        return Err("session_id must be non-zero".to_string());
                    }
                    let serial = patch.serial.clone().unwrap_or_default();
                    let audio = normalize_audio_source(patch.audio_source.as_deref());
                    let prev_audio = st.entries.get(&patch.session_id).map(|e| (e.gain_milli, e.muted));
                    let entry = SessionSnapshotRow {
                        session_id: patch.session_id,
                        serial,
                        hardware_serial: patch.hardware_serial,
                        kind: patch.kind.unwrap_or_else(|| "mirror".to_string()),
                        display_id: patch.display_id.unwrap_or(0),
                        status: patch.status.unwrap_or_else(|| "connecting".to_string()),
                        reconnect_attempts: 0,
                        suppress_auto_mirror: patch.suppress_auto_mirror.unwrap_or(false),
                        recording_active: patch.recording_active.unwrap_or(false),
                        audio_enabled: patch.audio_enabled.unwrap_or(true),
                        audio_source: audio.scrcpy_audio_source.to_string(),
                        audio_dup: patch.audio_dup.unwrap_or(audio.audio_dup),
                        video_codec: normalize_video_codec(patch.video_codec.as_deref()).to_string(),
                        gain_milli: prev_audio.map_or(1000, |p| p.0),
                        muted: prev_audio.is_some_and(|p| p.1),
                        last_message: patch.last_message,
                    };
                    st.order.retain(|&id| id != patch.session_id);
                    st.order.push(patch.session_id);
                    st.entries.insert(patch.session_id, entry);
                    st.focused_session_id = Some(patch.session_id);
                    dirty = true;
                }
                "focus" => {
                    if st.entries.contains_key(&patch.session_id)
                        && st.focused_session_id != Some(patch.session_id)
                    {
                        st.focused_session_id = Some(patch.session_id);
                        dirty = true;
                    }
                }
                "update" => {
                    if let Some(entry) = st.entries.get_mut(&patch.session_id) {
                        if let Some(status) = patch.status {
                            if status == "reconnecting" {
                                entry.reconnect_attempts =
                                    entry.reconnect_attempts.saturating_add(1);
                            } else if status == "connected" {
                                entry.reconnect_attempts = 0;
                            }
                            entry.status = status;
                        }
                        if let Some(rec) = patch.recording_active {
                            entry.recording_active = rec;
                        }
                        if let Some(sup) = patch.suppress_auto_mirror {
                            entry.suppress_auto_mirror = sup;
                        }
                        if let Some(msg) = patch.last_message {
                            entry.last_message = Some(msg);
                        }
                        if let Some(audio) = patch.audio_enabled {
                            entry.audio_enabled = audio;
                        }
                        dirty = true;
                    }
                }
                "close" => {
                    let removed = st.entries.remove(&patch.session_id).is_some();
                    st.order.retain(|&id| id != patch.session_id);
                    let prev_focus = st.focused_session_id;
                    if let Some(key_id) = patch.key_window_session_id {
                        if st.entries.contains_key(&key_id) {
                            st.focused_session_id = Some(key_id);
                        } else if st.focused_session_id == Some(patch.session_id)
                            || st.focused_session_id.is_none()
                        {
                            st.focused_session_id = st.order.last().copied();
                        }
                    } else if st.focused_session_id == Some(patch.session_id)
                        || st.focused_session_id.is_none()
                    {
                        st.focused_session_id = st.order.last().copied();
                    }
                    dirty = removed || prev_focus != st.focused_session_id;
                }
                "status" => {}
                other => return Err(format!("unsupported session_focus action: {other}")),
            }
            if dirty {
                notify = Some((self.hooks.mark_dirty)(DIRTY_SESSIONS));
            }
            let active_serial = st
                .focused_session_id
                .and_then(|fid| st.entries.get(&fid))
                .or_else(|| st.order.last().and_then(|id| st.entries.get(id)))
                .map(|r| r.serial.clone());
            let rows: Vec<SessionSnapshotRow> = st
                .order
                .iter()
                .filter_map(|id| st.entries.get(id).cloned())
                .collect();
            let matching_ids: Vec<u64> = match patch.serial.as_deref() {
                Some(target) => rows
                    .iter()
                    .filter(|r| r.serial == target)
                    .map(|r| r.session_id)
                    .collect(),
                None => Vec::new(),
            };
            (st.focused_session_id, active_serial, matching_ids, rows)
        };
        self.emit_dirty(notify);
        Ok(out)
    }

    /// Updates gain/mute state for `session_id`, creating a lightweight record if needed
    /// for single-window shells, and returns `(effective_gain, effective_muted)`.
    pub fn set_audio_state(
        &self,
        session_id: u64,
        gain: Option<f32>,
        muted: Option<bool>,
    ) -> Result<(f32, bool), String> {
        if session_id == 0 {
            return Err("session_id must be non-zero".to_string());
        }
        let clean_gain = match gain {
            Some(g) => Some(sanitize_session_gain(g).map_err(ToString::to_string)?),
            None => None,
        };
        let (result, notify) = {
            let mut st = self
                .inner
                .lock()
                .map_err(|_| "session lock poisoned".to_string())?;
            if !st.entries.contains_key(&session_id) {
                st.order.push(session_id);
                st.entries.insert(
                    session_id,
                    SessionSnapshotRow {
                        session_id,
                        serial: String::new(),
                        hardware_serial: None,
                        kind: "mirror".to_string(),
                        display_id: 0,
                        status: "idle".to_string(),
                        reconnect_attempts: 0,
                        suppress_auto_mirror: false,
                        recording_active: false,
                        audio_enabled: true,
                        audio_source: "playback".to_string(),
                        audio_dup: false,
                        video_codec: "h264".to_string(),
                        gain_milli: 1000,
                        muted: false,
                        last_message: None,
                    },
                );
            }
            let entry = st
                .entries
                .get_mut(&session_id)
                .ok_or_else(|| "missing session entry".to_string())?;
            if let Some(g) = clean_gain {
                entry.gain_milli = (g * 1000.0).round() as u32;
            }
            if let Some(m) = muted {
                entry.muted = m;
            }
            let out = ((entry.gain_milli as f32) / 1000.0, entry.muted);
            let n = (self.hooks.mark_dirty)(DIRTY_SESSIONS);
            (out, Some(n))
        };
        self.emit_dirty(notify);
        Ok(result)
    }

    pub fn snapshot_slice(
        &self,
        audio_codec: &str,
        opus_supported: bool,
        suppress_auto_mirror: bool,
    ) -> SessionsSlice {
        let Ok(st) = self.inner.lock() else {
            return SessionsSlice {
                sessions: Vec::new(),
                focused_session_id: None,
                active_serial: None,
                audio_codec: audio_codec.to_string(),
                opus_supported,
                suppress_auto_mirror,
            };
        };
        let sessions: Vec<SessionSnapshotRow> = st
            .order
            .iter()
            .filter_map(|id| st.entries.get(id).cloned())
            .collect();
        let active_serial = st
            .focused_session_id
            .and_then(|fid| st.entries.get(&fid))
            .or_else(|| sessions.last())
            .map(|r| r.serial.clone());
        SessionsSlice {
            sessions,
            focused_session_id: st.focused_session_id,
            active_serial,
            audio_codec: audio_codec.to_string(),
            opus_supported,
            suppress_auto_mirror,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    #[test]
    fn preset_codec_clipboard_and_audio_source_normalization() {
        assert_eq!(quality_preset_params("LowLatency"), (1280, 4_000_000));
        assert_eq!(quality_preset_params("Low bandwidth"), (1280, 4_000_000));
        assert_eq!(quality_preset_params("Balanced"), (1920, 8_000_000));
        assert_eq!(quality_preset_params("HighDetail"), (2560, 16_000_000));
        assert_eq!(quality_preset_params("High quality"), (2560, 16_000_000));
        assert_eq!(quality_preset_params("Native resolution"), (4096, 24_000_000));
        assert_eq!(normalize_video_codec(Some("HEVC")), "h265");
        assert_eq!(normalize_video_codec(Some("unknown")), "h264");
        assert_eq!(normalize_clipboard_mode("text_and_images"), "textAndImages");
        assert_eq!(normalize_clipboard_mode("text_only"), "textOnly");
        assert_eq!(normalize_clipboard_mode("bogus"), "off");
        let dup = normalize_audio_source(Some("playbackDup"));
        assert_eq!((dup.preset, dup.scrcpy_audio_source, dup.audio_dup), ("playbackDup", "playback", true));
        let dup_snake = normalize_audio_source(Some("playback_dup"));
        assert_eq!((dup_snake.preset, dup_snake.scrcpy_audio_source, dup_snake.audio_dup), ("playbackDup", "playback", true));
        let none_def = normalize_audio_source(None);
        assert_eq!((none_def.preset, none_def.scrcpy_audio_source, none_def.audio_dup), ("playback", "playback", false));
        let explicit_out = normalize_audio_source(Some("output"));
        assert_eq!((explicit_out.preset, explicit_out.scrcpy_audio_source, explicit_out.audio_dup), ("output", "output", false));
        let weird = normalize_audio_source(Some("weird"));
        assert_eq!((weird.preset, weird.scrcpy_audio_source, weird.audio_dup), ("playback", "playback", false));
        assert_eq!(normalize_audio_source(Some("mic")).scrcpy_audio_source, "mic");
        assert_eq!(parse_android_major("12"), Some(12));
        assert_eq!(parse_android_major("12.1"), Some(12));
        assert_eq!(parse_android_major("17 Beta 1"), Some(17));
        assert_eq!(parse_android_major("unknown"), None);
        assert_eq!(next_reconnect_delay_ms(0, true, false), Some(500));
        assert_eq!(next_reconnect_delay_ms(9, true, false), Some(8_000));
        assert_eq!(next_reconnect_delay_ms(0, true, true), None);
        assert_eq!(next_reconnect_delay_ms(0, false, false), None);
    }

    #[test]
    fn router_audio_state_and_wakeup_outside_locks() {
        let wakes = Arc::new(AtomicU64::new(0));
        let rev = Arc::new(AtomicU64::new(0));
        let rev_c = Arc::clone(&rev);
        let wakes_c = Arc::clone(&wakes);
        let coord_slot: Arc<std::sync::OnceLock<Arc<SessionCoordinator>>> =
            Arc::new(std::sync::OnceLock::new());
        let slot_c = Arc::clone(&coord_slot);
        let coord = Arc::new(SessionCoordinator::new(SessionWakeupHooks {
            mark_dirty: Arc::new(move |m| (rev_c.fetch_add(1, Ordering::AcqRel) + 1, m)),
            notify_wakeup: Arc::new(move |_, _| {
                if let Some(c) = slot_c.get() {
                    assert!(c.inner.try_lock().is_ok(), "notify_wakeup called while holding session mutex");
                }
                wakes_c.fetch_add(1, Ordering::AcqRel);
            }),
        }));
        let _ = coord_slot.set(Arc::clone(&coord));
        let (f1, a1, _, _) = coord
            .apply_session_action(SessionPatch {
                action: "register".into(),
                session_id: 10,
                serial: Some("SER_A".into()),
                ..Default::default()
            })
            .expect("reg A");
        assert_eq!((f1, a1.as_deref()), (Some(10), Some("SER_A")));
        // Pre-existing audio state must survive register.
        let _ = coord.set_audio_state(20, Some(0.5), Some(true)).expect("pre-audio B");
        coord
            .apply_session_action(SessionPatch {
                action: "register".into(),
                session_id: 20,
                serial: Some("SER_B".into()),
                audio_enabled: Some(false),
                video_codec: Some("hevc".into()),
                ..Default::default()
            })
            .expect("reg B");
        let snap_b = coord.snapshot_slice("opus", true, false);
        let row_b = snap_b.sessions.iter().find(|r| r.session_id == 20).expect("row B");
        assert_eq!((row_b.gain_milli, row_b.muted, row_b.audio_enabled, row_b.video_codec.as_str()), (500, true, false, "h265"));
        let (f_refocus, a_refocus, _, _) = coord
            .apply_session_action(SessionPatch {
                action: "focus".into(),
                session_id: 10,
                ..Default::default()
            })
            .expect("focus A");
        assert_eq!((f_refocus, a_refocus.as_deref()), (Some(10), Some("SER_A")));
        let (gain, muted) = coord.set_audio_state(10, Some(3.0), Some(true)).expect("audio");
        assert_eq!((gain, muted), (2.0, true));
        assert!(coord.set_audio_state(10, Some(f32::NAN), None).is_err());
        let (f_close, a_close, _, rows) = coord
            .apply_session_action(SessionPatch {
                action: "close".into(),
                session_id: 10,
                ..Default::default()
            })
            .expect("close A");
        assert_eq!((f_close, a_close.as_deref(), rows.len()), (Some(20), Some("SER_B"), 1));
        assert_eq!(wakes.load(Ordering::Acquire), 6);
    }

    #[test]
    fn build_session_config_enforces_privacy_and_camera_rules() {
        let profile = DeviceProfile {
            mirror_video_quality: "High quality".into(),
            mirror_video_codec: Some("h265".into()),
            mirror_audio_source: Some("playbackDup".into()),
            mirror_clipboard_sync_mode: "textAndImages".into(),
            mirror_fps: 120,
            ..Default::default()
        };
        let req = SessionConfigRequest {
            adb_path: "/usr/bin/adb".into(),
            serial: "SER1".into(),
            server_jar_path: "/tmp/scrcpy.jar".into(),
            clipboard_agent_available: Some(false),
            ..Default::default()
        };
        let built = build_session_config(&req, Some(&profile), None).expect("build");
        assert_eq!(built.video_codec, "h265");
        assert_eq!(built.audio_source_preset, "playbackDup");
        assert_eq!(built.audio_source, "playback");
        assert!(built.audio_dup);
        assert_eq!((built.max_size, built.video_bit_rate), (2560, 16_000_000));
        assert!(!built.clipboard_autosync);

        let mut cam_req = req;
        cam_req.clipboard_agent_available = Some(true);
        cam_req.camera_config = Some(CameraConfigInput {
            facing: Some("front".into()),
            torch: true,
            ..Default::default()
        });
        let cam = build_session_config(&cam_req, Some(&profile), None).expect("camera build");
        assert_eq!(cam.max_size, 0);
        assert!(!cam.clipboard_autosync);
        assert_eq!(cam.config["camera_torch"], false);
        assert_eq!(cam.config["audio_enabled"], false);
        assert_eq!(cam.config["stay_awake"], false);
    }

    #[test]
    fn build_session_config_audio_source_android_version_policy() {
        let base_req = SessionConfigRequest {
            adb_path: "/usr/bin/adb".into(),
            serial: "SER1".into(),
            server_jar_path: "/tmp/scrcpy.jar".into(),
            ..Default::default()
        };

        let def_no_ver = build_session_config(&base_req, None, None).expect("default");
        assert_eq!(def_no_ver.audio_source_preset, "playback");
        assert_eq!(def_no_ver.audio_source, "playback");
        assert!(!def_no_ver.audio_dup);

        for ver in ["13", "14", "17", "17.0"] {
            let mut req = base_req.clone();
            req.android_version = Some(ver.into());
            let built = build_session_config(&req, None, None).expect("android 13+");
            assert_eq!(built.audio_source, "playback", "ver={ver}");
            assert!(!built.audio_dup, "ver={ver}");
        }

        for ver in ["11", "12", "12.1"] {
            let mut req = base_req.clone();
            req.android_version = Some(ver.into());
            let built = build_session_config(&req, None, None).expect("android <13");
            assert_eq!(built.audio_source_preset, "output", "ver={ver}");
            assert_eq!(built.audio_source, "output", "ver={ver}");
            assert!(!built.audio_dup, "ver={ver}");
        }

        // Explicit override/profile/global wins over Android 12 fallback.
        let mut override_req = base_req.clone();
        override_req.android_version = Some("12".into());
        override_req.overrides.audio_source = Some("playback".into());
        let ov = build_session_config(&override_req, None, None).expect("override");
        assert_eq!(ov.audio_source, "playback");

        let mut profile_req = base_req.clone();
        profile_req.android_version = Some("12".into());
        let profile = DeviceProfile {
            mirror_audio_source: Some("playbackDup".into()),
            ..Default::default()
        };
        let pr = build_session_config(&profile_req, Some(&profile), None).expect("profile");
        assert_eq!(pr.audio_source_preset, "playbackDup");
        assert_eq!(pr.audio_source, "playback");
        assert!(pr.audio_dup);

        let mut global_req = base_req.clone();
        global_req.android_version = Some("12".into());
        global_req.global_defaults.audio_source = Some("mic".into());
        let gl = build_session_config(&global_req, None, None).expect("global");
        assert_eq!(gl.audio_source, "mic");

        // Explicit legacy output wins over Android 17 default.
        let mut legacy_req = base_req;
        legacy_req.android_version = Some("17".into());
        legacy_req.overrides.audio_source = Some("output".into());
        let lg = build_session_config(&legacy_req, None, None).expect("legacy");
        assert_eq!(lg.audio_source, "output");
    }
}

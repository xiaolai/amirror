//! Wave T3 FFI handlers for `prefs_migrate_legacy`, `session_build_config`,
//! `session_set_audio`, and `session_focus`.
//!
//! Keeps blocking work and `amirror_audio_set_{gain,muted}` strictly outside hub/session locks.

use crate::{media, SpinaKernelHandle, ERR_INVALID_ARG, ERR_PANIC};
use amirror_core::{
    build_session_config, DeviceProfile, GlobalPrefs, SessionConfigRequest, SessionPatch,
};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::Path;

pub(crate) fn dispatch_session_op(
    h: &SpinaKernelHandle,
    op: &str,
    raw: &Value,
) -> Option<Result<Value, i32>> {
    let res = match op {
        "prefs_migrate_legacy" => handle_prefs_migrate_legacy(h, raw),
        "session_build_config" => handle_session_build_config(h, raw),
        "session_set_audio" => handle_session_set_audio(h, raw),
        "session_focus" => handle_session_focus(h, raw),
        _ => return None,
    };
    Some(res)
}

fn handle_prefs_migrate_legacy(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let incoming_global: Option<GlobalPrefs> = match raw.get("global") {
        None | Some(Value::Null) => None,
        Some(v) => Some(serde_json::from_value(v.clone()).map_err(|_| ERR_INVALID_ARG)?),
    };
    let incoming_profiles: BTreeMap<String, DeviceProfile> = match raw.get("profiles") {
        None | Some(Value::Null) => BTreeMap::new(),
        Some(v) => serde_json::from_value(v.clone()).map_err(|_| ERR_INVALID_ARG)?,
    };
    let legacy_linux = raw.get("legacy_linux").filter(|v| !v.is_null());

    let mut hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
    match hub
        .profiles
        .migrate_legacy(incoming_global, incoming_profiles, legacy_linux)
    {
        Ok(report) => Ok(json!({
            "ok": true,
            "schema_version": report.schema_version,
            "global": report.global,
            "global_merged": report.global_merged,
            "migrated_profiles": report.migrated_profiles,
            "skipped_profiles": report.skipped_profiles,
            "rejected_profiles": report.rejected_profiles,
        })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_session_build_config(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let mut req: SessionConfigRequest =
        serde_json::from_value(raw.clone()).map_err(|_| ERR_INVALID_ARG)?;
    let (global, profile) = {
        let hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
        let (g, profiles) = hub.profiles.snapshot().map_err(|_| ERR_PANIC)?;
        let p = req
            .hardware_serial
            .as_deref()
            .filter(|s| amirror_core::is_valid_hardware_serial(s))
            .and_then(|s| profiles.get(s.trim()).cloned());
        (g, p)
    };
    let has_explicit_audio = req
        .overrides
        .audio_source
        .as_deref()
        .is_some_and(|s| !s.trim().is_empty())
        || profile
            .as_ref()
            .and_then(|p| p.mirror_audio_source.as_deref())
            .is_some_and(|s| !s.trim().is_empty())
        || req
            .global_defaults
            .audio_source
            .as_deref()
            .is_some_and(|s| !s.trim().is_empty());
    if !has_explicit_audio
        && req.camera_config.is_none()
        && req
            .android_version
            .as_deref()
            .is_none_or(|s| s.trim().is_empty())
    {
        req.android_version = h.controller.devices().resolve_android_version_blocking(
            Path::new(&req.adb_path),
            req.port.unwrap_or(5037),
            &req.serial,
            req.hardware_serial.as_deref(),
            1_000,
        );
    }
    match build_session_config(&req, profile.as_ref(), Some(&global)) {
        Ok(built) => serde_json::to_value(built).map_err(|_| ERR_PANIC),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_session_set_audio(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let session_id = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .filter(|&id| id != 0)
        .ok_or(ERR_INVALID_ARG)?;
    let gain = match raw.get("gain") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_f64().ok_or(ERR_INVALID_ARG)? as f32),
    };
    let clean_gain = match gain {
        Some(g) => match amirror_core::sanitize_session_gain(g) {
            Ok(cg) => Some(cg),
            Err(error) => return Ok(json!({ "ok": false, "error": error })),
        },
        None => None,
    };
    let muted = match raw.get("muted") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_bool().ok_or(ERR_INVALID_ARG)?),
    };
    // Forward strictly outside coordinator/hub locks into core-rt::SpscAudioRing first so
    // missing/released/reconnecting slots fail honestly without mutating or recreating state.
    if let Some(cg) = clean_gain {
        let rc = media::amirror_audio_set_gain(session_id, cg);
        if rc != crate::OK {
            return Ok(json!({
                "ok": false,
                "session_id": session_id,
                "rc": rc,
                "error": format!("amirror_audio_set_gain failed ({rc})"),
            }));
        }
    }
    if let Some(m) = muted {
        let rc = media::amirror_audio_set_muted(session_id, u8::from(m));
        if rc != crate::OK {
            return Ok(json!({
                "ok": false,
                "session_id": session_id,
                "rc": rc,
                "error": format!("amirror_audio_set_muted failed ({rc})"),
            }));
        }
    }
    let (eff_gain, eff_muted) = match h.controller.sessions().set_audio_state(session_id, clean_gain, muted) {
        Ok(pair) => pair,
        Err(error) => return Ok(json!({ "ok": false, "error": error })),
    };
    Ok(json!({
        "ok": true,
        "session_id": session_id,
        "gain": eff_gain,
        "muted": eff_muted,
    }))
}

fn handle_session_focus(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let action = raw
        .get("action")
        .and_then(Value::as_str)
        .unwrap_or("focus")
        .to_string();
    let session_id = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let patch = SessionPatch {
        action,
        session_id,
        serial: raw.get("serial").and_then(Value::as_str).map(ToString::to_string),
        hardware_serial: raw
            .get("hardware_serial")
            .and_then(Value::as_str)
            .map(ToString::to_string),
        kind: raw.get("kind").and_then(Value::as_str).map(ToString::to_string),
        display_id: raw
            .get("display_id")
            .and_then(Value::as_u64)
            .and_then(|n| u32::try_from(n).ok()),
        key_window_session_id: raw.get("key_window_session_id").and_then(Value::as_u64),
        status: raw.get("status").and_then(Value::as_str).map(ToString::to_string),
        recording_active: raw.get("recording_active").and_then(Value::as_bool),
        audio_enabled: raw.get("audio_enabled").and_then(Value::as_bool),
        audio_source: raw
            .get("audio_source")
            .and_then(Value::as_str)
            .map(ToString::to_string),
        audio_dup: raw.get("audio_dup").and_then(Value::as_bool),
        video_codec: raw
            .get("video_codec")
            .and_then(Value::as_str)
            .map(ToString::to_string),
        suppress_auto_mirror: raw.get("suppress_auto_mirror").and_then(Value::as_bool),
        last_message: raw
            .get("last_message")
            .and_then(Value::as_str)
            .map(ToString::to_string),
    };
    match h.controller.sessions().apply_session_action(patch) {
        Ok((focused, active_serial, session_ids, sessions)) => Ok(json!({
            "ok": true,
            "focused_session_id": focused,
            "active_serial": active_serial,
            "session_ids": session_ids,
            "sessions": sessions,
        })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::time::Duration;

    #[test]
    fn session_build_config_uses_cached_android_version_from_device_refresh() {
        #[cfg(unix)]
        {
            use std::fs;
            use std::os::unix::fs::PermissionsExt;

            let dir = std::env::temp_dir().join(format!(
                "amirror_session_ops_ver_{}",
                std::process::id()
            ));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).expect("mkdir");
            let adb_bin = dir.join("adb");
            fs::write(
                &adb_bin,
                r#"#!/bin/sh
if [ "$1" = "-H" ]; then shift 2; fi
if [ "$1" = "-P" ]; then shift 2; fi
if [ "$1" = "devices" ] && [ "$2" = "-l" ]; then
  printf 'List of devices attached\nSER_A12\tdevice model:OldPhone\nSER_A17\tdevice model:Pixel_10a\n'
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "getprop" ] && [ "$5" = "ro.serialno" ]; then
  printf 'HW_%s\n' "$2"
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "getprop" ] && [ "$5" = "ro.build.version.release" ]; then
  if [ "$2" = "SER_A12" ]; then echo "12.1"; else echo "17"; fi
  exit 0
fi
exit 1
"#,
            )
            .expect("write stub adb");
            let mut perms = fs::metadata(&adb_bin).expect("stat").permissions();
            perms.set_mode(0o755);
            fs::set_permissions(&adb_bin, perms).expect("chmod");

            let profile_path = dir.join("profiles.json");
            let cfg = json!({ "profile_path": profile_path.to_string_lossy() }).to_string();
            let mut ptr: *mut SpinaKernelHandle = std::ptr::null_mut();
            let mut open_buf = crate::SpinaBuf::empty();
            let rc = unsafe {
                crate::spina_kernel_open(cfg.as_ptr(), cfg.len(), &mut ptr, &mut open_buf)
            };
            unsafe { crate::spina_buf_free(open_buf) };
            assert_eq!(rc, crate::OK);
            assert!(!ptr.is_null());
            let h = unsafe { &*(ptr as *const SpinaKernelHandle) };
            let (ok, _) = h.controller.device_refresh(
                PathBuf::from(&adb_bin),
                5037,
                Duration::from_secs(5),
                true,
                false,
            );
            assert!(ok);
            assert_eq!(
                h.controller
                    .devices()
                    .cached_android_version("SER_A12", Some("HW_SER_A12"))
                    .as_deref(),
                Some("12.1")
            );
            assert_eq!(
                h.controller
                    .devices()
                    .cached_android_version("SER_A17", Some("HW_SER_A17"))
                    .as_deref(),
                Some("17")
            );

            let res_a12 = handle_session_build_config(
                h,
                &json!({
                    "adb_path": adb_bin.to_string_lossy(),
                    "serial": "SER_A12",
                    "hardware_serial": "HW_SER_A12",
                    "server_jar_path": "/tmp/scrcpy.jar",
                }),
            )
            .expect("build a12");
            assert_eq!(res_a12["audio_source"], "output");
            assert_eq!(res_a12["audio_dup"], false);

            let res_a17 = handle_session_build_config(
                h,
                &json!({
                    "adb_path": adb_bin.to_string_lossy(),
                    "serial": "SER_A17",
                    "hardware_serial": "HW_SER_A17",
                    "server_jar_path": "/tmp/scrcpy.jar",
                }),
            )
            .expect("build a17");
            assert_eq!(res_a17["audio_source"], "playback");
            assert_eq!(res_a17["audio_dup"], false);

            // Cold-start cache miss without prior device_refresh must still probe Android <13 -> output.
            let res_cold = handle_session_build_config(
                h,
                &json!({
                    "adb_path": adb_bin.to_string_lossy(),
                    "serial": "SER_A12",
                    "server_jar_path": "/tmp/scrcpy.jar",
                }),
            )
            .expect("cold cached a12");
            assert_eq!(res_cold["audio_source"], "output");

            let cold_ptr_cfg = json!({ "profile_path": dir.join("cold_profiles.json").to_string_lossy() }).to_string();
            let mut cold_ptr: *mut SpinaKernelHandle = std::ptr::null_mut();
            let mut cold_buf = crate::SpinaBuf::empty();
            let cold_rc = unsafe {
                crate::spina_kernel_open(cold_ptr_cfg.as_ptr(), cold_ptr_cfg.len(), &mut cold_ptr, &mut cold_buf)
            };
            unsafe { crate::spina_buf_free(cold_buf) };
            assert_eq!(cold_rc, crate::OK);
            let cold_h = unsafe { &*(cold_ptr as *const SpinaKernelHandle) };
            let res_cold_miss = handle_session_build_config(
                cold_h,
                &json!({
                    "adb_path": adb_bin.to_string_lossy(),
                    "serial": "SER_A12",
                    "server_jar_path": "/tmp/scrcpy.jar",
                }),
            )
            .expect("cold miss a12");
            assert_eq!(res_cold_miss["audio_source"], "output");
            assert_eq!(res_cold_miss["audio_dup"], false);
            assert_eq!(
                cold_h.controller.devices().cached_android_version("SER_A12", None).as_deref(),
                Some("12.1")
            );
            unsafe { crate::spina_kernel_close(cold_ptr) };

            unsafe { crate::spina_kernel_close(ptr) };
            let _ = fs::remove_dir_all(&dir);
        }
    }
}

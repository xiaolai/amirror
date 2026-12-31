//! Wave R1 additive JSON dispatch ops (`adb_*`, `geometry_*`, `prefs_*`).
//!
//! Keeps C-ABI v1 unchanged (`spina_kernel_abi_version() == 1`, `amirror_media_abi_version() == 1`).
//! All blocking `adb` subprocess calls execute strictly outside the hub mutex.

use crate::{SpinaKernelHandle, ERR_INVALID_ARG, ERR_PANIC};
use amirror_adb::{
    classify_adb_connect_output, is_adb_pair_output_success, normalize_wifi_adb_endpoint_opts,
    parse_adb_devices, parse_battery_dumpsys, parse_remote_submix_audio_state,
    validate_adb_serial_arg, validate_handoff_url, validate_pairing_code_opts, AdbRequest,
    WifiConnectStatus, DEFAULT_WIFI_ADB_PORT, KEYCODE_VOLUME_MUTE,
    REMOTE_SUBMIX_LOW_VOLUME_LEGACY_WARNING, REMOTE_SUBMIX_LOW_VOLUME_WARNING,
    REMOTE_SUBMIX_ZERO_VOLUME_WARNING,
};
use amirror_core::coordinators::input::{
    can_zoom_in, can_zoom_out, constrain_window_frame_size, dominant_swipe_action,
    normalize_pointer, parse_launch_args, parse_nav_section, plan_window_zoom,
    window_zoom_bounds, Rect2D, Size2D, ZoomAction, AXIS_DOMINANCE_RATIO,
};
use amirror_core::{is_valid_hardware_serial, DeviceProfile, GlobalPrefs};
use amirror_proto::geometry::{
    aspect_fit_rect, compute_pinch_points, map_pointer_to_video, normalize_flex_display_size,
    zoom_next_step,
};
use amirror_scrcpy::shell_single_quote;
use serde_json::{json, Value};
use std::path::PathBuf;
use std::time::Duration;

const DEFAULT_ADB_PATH: &str = "adb";
const DEFAULT_ADB_SERVER_PORT: u16 = 5037;
const DEFAULT_LIST_TIMEOUT_MS: u64 = 10_000;
const DEFAULT_ENRICH_TIMEOUT_MS: u64 = 3_000;
const DEFAULT_CONNECT_TIMEOUT_MS: u64 = 12_000;
const DEFAULT_PAIR_TIMEOUT_MS: u64 = 15_000;
const DEFAULT_TCPIP_TIMEOUT_MS: u64 = 8_000;
const DEFAULT_OPEN_URL_TIMEOUT_MS: u64 = 8_000;

pub(crate) fn dispatch_core_op(
    h: &SpinaKernelHandle,
    op: &str,
    raw: &Value,
) -> Option<Result<Value, i32>> {
    let res = match op {
        "adb_parse_devices" => handle_adb_parse_devices(raw),
        "adb_devices_list" => handle_adb_devices_list(h, raw),
        "adb_parse_battery" => handle_adb_parse_battery(raw),
        "adb_validate_wifi_endpoint" => handle_adb_validate_wifi_endpoint(raw),
        "adb_validate_pairing_code" => handle_adb_validate_pairing_code(raw),
        "adb_wifi_connect" => handle_adb_wifi_connect(h, raw),
        "adb_wifi_pair" => handle_adb_wifi_pair(h, raw),
        "adb_wifi_tcpip" => handle_adb_wifi_tcpip(h, raw),
        "adb_open_url" => handle_adb_open_url(h, raw),
        "adb_audio_submix_status" => handle_adb_audio_submix_status(h, raw),
        "adb_unmute_remote_submix" => handle_adb_unmute_remote_submix(h, raw),
        "adb_cancel" => handle_adb_cancel(h, raw),
        "recording_status" => handle_recording_status(raw),
        "geometry_aspect_fit" => handle_geometry_aspect_fit(raw),
        "geometry_map_pointer" => handle_geometry_map_pointer(raw),
        "geometry_normalize_flex" => handle_geometry_normalize_flex(raw),
        "geometry_zoom_step" => handle_geometry_zoom_step(raw),
        "geometry_pinch_points" => handle_geometry_pinch_points(raw),
        "input_zoom_plan" => handle_input_zoom_plan(raw),
        "input_swipe_action" => handle_input_swipe_action(raw),
        "input_normalize_pointer" => handle_input_normalize_pointer(raw),
        "input_nav_parse_section" => handle_input_nav_parse_section(raw),
        "input_nav_parse_args" => handle_input_nav_parse_args(raw),
        "prefs_get" => handle_prefs_get(h),
        "prefs_set" => handle_prefs_set(h, raw),
        _ => return None,
    };
    Some(res)
}

fn opt_adb_path(raw: &Value) -> PathBuf {
    raw.get("adb_path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(DEFAULT_ADB_PATH))
}

fn opt_adb_server_port(raw: &Value, key: &str) -> Result<u16, i32> {
    match raw.get(key) {
        None | Some(Value::Null) => Ok(DEFAULT_ADB_SERVER_PORT),
        Some(v) => {
            let p = v.as_u64().ok_or(ERR_INVALID_ARG)?;
            u16::try_from(p).map_err(|_| ERR_INVALID_ARG)
        }
    }
}

fn opt_timeout(raw: &Value, default_ms: u64) -> Duration {
    let ms = raw
        .get("timeout_ms")
        .and_then(Value::as_u64)
        .filter(|&n| n > 0)
        .unwrap_or(default_ms)
        .clamp(500, 120_000);
    Duration::from_millis(ms)
}

fn req_u32(raw: &Value, key: &str) -> Result<u32, i32> {
    let n = raw.get(key).and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    u32::try_from(n).map_err(|_| ERR_INVALID_ARG)
}

fn req_f64(raw: &Value, key: &str) -> Result<f64, i32> {
    raw.get(key).and_then(Value::as_f64).ok_or(ERR_INVALID_ARG)
}

fn handle_adb_parse_devices(raw: &Value) -> Result<Value, i32> {
    let stdout = raw.get("stdout").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let devices: Vec<_> = parse_adb_devices(stdout)
        .iter()
        .map(|row| amirror_core::snapshot_row_from_adb(row, None, None))
        .collect();
    Ok(json!({ "ok": true, "devices": devices }))
}

fn handle_adb_parse_battery(raw: &Value) -> Result<Value, i32> {
    let stdout = raw.get("stdout").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let info = parse_battery_dumpsys(stdout);
    Ok(json!({
        "ok": true,
        "level": info.level,
        "charging": info.charging,
        "status": info.status,
        "wireless_powered": info.wireless_powered,
    }))
}

fn handle_adb_devices_list(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = opt_adb_path(raw);
    let port = opt_adb_server_port(raw, "port")?;
    let timeout = opt_timeout(raw, DEFAULT_LIST_TIMEOUT_MS);
    let enrich_battery = raw
        .get("enrich_battery")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let enrich_serial = raw
        .get("enrich_serial")
        .and_then(Value::as_bool)
        .unwrap_or(false);

    let mut req = AdbRequest::new(
        adb_path.clone(),
        port,
        vec!["devices".to_string(), "-l".to_string()],
    );
    req.timeout = timeout;
    let resp = h.adb.exec_blocking(&req);
    let stdout = resp.stdout_lossy();
    let stderr = String::from_utf8_lossy(&resp.stderr).into_owned();
    let exit_code = resp.status.unwrap_or(-1);

    if !resp.success() {
        return Ok(json!({
            "ok": false,
            "devices": [],
            "exit_code": exit_code,
            "stderr": resp.error.unwrap_or(stderr),
        }));
    }

    let rows = parse_adb_devices(&stdout);
    let mut devices = Vec::with_capacity(rows.len());
    for row in rows {
        let hw_serial = if enrich_serial && row.online {
            let mut sreq = AdbRequest::new(
                adb_path.clone(),
                port,
                vec![
                    "-s".to_string(),
                    row.serial.clone(),
                    "shell".to_string(),
                    "getprop".to_string(),
                    "ro.serialno".to_string(),
                ],
            );
            sreq.timeout = Duration::from_millis(DEFAULT_ENRICH_TIMEOUT_MS);
            sreq.max_output_bytes = 4 * 1024;
            let sresp = h.adb.exec_blocking(&sreq);
            if sresp.success() {
                let candidate = sresp.stdout_lossy().trim().to_string();
                is_valid_hardware_serial(&candidate).then_some(candidate)
            } else {
                None
            }
        } else {
            None
        };
        let battery = if enrich_battery && row.online {
            let mut breq = AdbRequest::new(
                adb_path.clone(),
                port,
                vec![
                    "-s".to_string(),
                    row.serial.clone(),
                    "shell".to_string(),
                    "dumpsys".to_string(),
                    "battery".to_string(),
                ],
            );
            breq.timeout = Duration::from_millis(DEFAULT_ENRICH_TIMEOUT_MS);
            breq.max_output_bytes = 64 * 1024;
            let bresp = h.adb.exec_blocking(&breq);
            if bresp.success() {
                let parsed = parse_battery_dumpsys(&bresp.stdout_lossy());
                parsed.level.map(|_| amirror_core::protocol::DeviceBatteryInfo {
                    level: parsed.level,
                    charging: parsed.charging,
                    status: parsed.status,
                    wireless_powered: parsed.wireless_powered,
                })
            } else {
                None
            }
        } else {
            None
        };
        let snap = amirror_core::snapshot_row_from_adb(&row, hw_serial, battery);
        devices.push(serde_json::to_value(snap).map_err(|_| ERR_PANIC)?);
    }

    Ok(json!({
        "ok": true,
        "devices": devices,
        "exit_code": exit_code,
        "stderr": stderr,
    }))
}

fn handle_adb_validate_wifi_endpoint(raw: &Value) -> Result<Value, i32> {
    let input = raw.get("input").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let reject_loopback = raw
        .get("reject_loopback")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let default_port = match raw.get("default_port") {
        None | Some(Value::Null) => DEFAULT_WIFI_ADB_PORT,
        Some(v) => {
            let Some(p) = v.as_u64() else {
                return Ok(json!({
                    "ok": false,
                    "error": "Default port must be between 0 and 65535.",
                }));
            };
            match u16::try_from(p) {
                Ok(val) => val,
                Err(_) => {
                    return Ok(json!({
                        "ok": false,
                        "error": "Default port must be between 0 and 65535.",
                    }));
                }
            }
        }
    };
    match normalize_wifi_adb_endpoint_opts(input, default_port, reject_loopback) {
        Ok(endpoint) => Ok(json!({ "ok": true, "endpoint": endpoint })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_adb_validate_pairing_code(raw: &Value) -> Result<Value, i32> {
    let input = raw.get("input").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let allow_qr_password = raw
        .get("allow_qr_password")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    match validate_pairing_code_opts(input, allow_qr_password) {
        Ok(code) => Ok(json!({ "ok": true, "code": code })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_adb_wifi_connect(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = opt_adb_path(raw);
    let adb_port = opt_adb_server_port(raw, "port")?;
    let raw_endpoint = raw
        .get("endpoint")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let reject_loopback = raw
        .get("reject_loopback")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let default_port = match raw.get("default_port") {
        None | Some(Value::Null) => DEFAULT_WIFI_ADB_PORT,
        Some(v) => {
            let Some(p) = v.as_u64().and_then(|n| u16::try_from(n).ok()) else {
                return Ok(json!({
                    "ok": false,
                    "status": "failed",
                    "endpoint": raw_endpoint.trim(),
                    "message": "Default port must be between 0 and 65535.",
                    "stdout": "",
                    "stderr": "",
                    "exit_code": -1,
                }));
            };
            p
        }
    };
    let endpoint = match normalize_wifi_adb_endpoint_opts(raw_endpoint, default_port, reject_loopback) {
        Ok(ep) => ep,
        Err(err) => {
            return Ok(json!({
                "ok": false,
                "status": "failed",
                "endpoint": raw_endpoint.trim(),
                "message": err,
                "stdout": "",
                "stderr": "",
                "exit_code": -1,
            }));
        }
    };

    let mut req = AdbRequest::new(
        adb_path,
        adb_port,
        vec!["connect".to_string(), endpoint.clone()],
    );
    req.timeout = opt_timeout(raw, DEFAULT_CONNECT_TIMEOUT_MS);
    req.max_output_bytes = 64 * 1024;
    let resp = h.adb.exec_blocking(&req);
    let stdout = resp.stdout_lossy();
    let stderr = String::from_utf8_lossy(&resp.stderr).into_owned();
    let exit_code = resp.status.unwrap_or(-1);

    if resp.timed_out || resp.cancelled || resp.error.is_some() {
        let msg = resp
            .error
            .unwrap_or_else(|| "adb connect did not complete".to_string());
        return Ok(json!({
            "ok": false,
            "status": "failed",
            "endpoint": endpoint,
            "message": msg,
            "stdout": stdout,
            "stderr": stderr,
            "exit_code": exit_code,
        }));
    }

    let classified = classify_adb_connect_output(&stdout, &stderr, exit_code);
    let ok = classified.status == WifiConnectStatus::Connected;
    Ok(json!({
        "ok": ok,
        "status": classified.status,
        "endpoint": endpoint,
        "message": classified.message,
        "stdout": stdout,
        "stderr": stderr,
        "exit_code": exit_code,
    }))
}

fn handle_adb_wifi_pair(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = opt_adb_path(raw);
    let adb_port = opt_adb_server_port(raw, "port")?;
    let raw_endpoint = raw
        .get("endpoint")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let raw_code = raw.get("code").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let allow_qr_password = raw
        .get("allow_qr_password")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let reject_loopback = raw
        .get("reject_loopback")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let timeout = opt_timeout(raw, DEFAULT_PAIR_TIMEOUT_MS);

    let endpoint = match normalize_wifi_adb_endpoint_opts(raw_endpoint, 0, reject_loopback) {
        Ok(ep) => ep,
        Err(err) => {
            return Ok(json!({
                "ok": false,
                "endpoint": raw_endpoint.trim(),
                "message": err,
                "stdout": "",
                "stderr": "",
                "exit_code": -1,
            }));
        }
    };
    let code = match validate_pairing_code_opts(raw_code, allow_qr_password) {
        Ok(c) => c,
        Err(err) => {
            return Ok(json!({
                "ok": false,
                "endpoint": endpoint,
                "message": err,
                "stdout": "",
                "stderr": "",
                "exit_code": -1,
            }));
        }
    };

    // Pass pairing code strictly via stdin (never argv).
    let resp = h
        .adb
        .runtime()
        .block_on(h.adb.pair_with_stdin(adb_path, adb_port, &endpoint, &code, timeout));
    let stdout = resp.stdout_lossy();
    let stderr = String::from_utf8_lossy(&resp.stderr).into_owned();
    let exit_code = resp.status.unwrap_or(-1);

    if resp.timed_out || resp.cancelled || resp.error.is_some() {
        let msg = resp
            .error
            .unwrap_or_else(|| "adb pair did not complete".to_string());
        return Ok(json!({
            "ok": false,
            "endpoint": endpoint,
            "message": msg,
            "stdout": stdout,
            "stderr": stderr,
            "exit_code": exit_code,
        }));
    }

    let ok = is_adb_pair_output_success(&stdout, &stderr, exit_code);
    let message = stderr
        .lines()
        .chain(stdout.lines())
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| {
            if ok {
                format!("Paired with {endpoint}")
            } else {
                format!("adb pair failed (exit {exit_code})")
            }
        });
    Ok(json!({
        "ok": ok,
        "endpoint": endpoint,
        "message": message,
        "stdout": stdout,
        "stderr": stderr,
        "exit_code": exit_code,
    }))
}

fn handle_adb_wifi_tcpip(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = opt_adb_path(raw);
    let adb_port = opt_adb_server_port(raw, "adb_port")?;
    let raw_serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let serial = match validate_adb_serial_arg(raw_serial) {
        Ok(s) => s,
        Err(err) => {
            return Ok(json!({
                "ok": false,
                "serial": raw_serial.trim(),
                "port": DEFAULT_WIFI_ADB_PORT,
                "message": err,
                "stdout": "",
                "stderr": "",
                "exit_code": -1,
            }));
        }
    };
    let tcp_port = match raw.get("port") {
        None | Some(Value::Null) => DEFAULT_WIFI_ADB_PORT,
        Some(v) => {
            let Some(p) = v.as_u64().and_then(|n| u16::try_from(n).ok()).filter(|&n| n > 0) else {
                return Ok(json!({
                    "ok": false,
                    "serial": serial,
                    "port": 0,
                    "message": "TCP/IP port must be between 1 and 65535.",
                    "stdout": "",
                    "stderr": "",
                    "exit_code": -1,
                }));
            };
            p
        }
    };

    let mut req = AdbRequest::new(
        adb_path,
        adb_port,
        vec![
            "-s".to_string(),
            serial.clone(),
            "tcpip".to_string(),
            tcp_port.to_string(),
        ],
    );
    req.timeout = opt_timeout(raw, DEFAULT_TCPIP_TIMEOUT_MS);
    req.max_output_bytes = 64 * 1024;
    let resp = h.adb.exec_blocking(&req);
    let stdout = resp.stdout_lossy();
    let stderr = String::from_utf8_lossy(&resp.stderr).into_owned();
    let exit_code = resp.status.unwrap_or(-1);
    let ok = resp.success();
    let message = if let Some(err) = resp.error {
        err
    } else {
        stderr
            .lines()
            .chain(stdout.lines())
            .map(str::trim)
            .find(|l| !l.is_empty())
            .map(ToString::to_string)
            .unwrap_or_else(|| {
                if ok {
                    format!("Switched {serial} to TCP/IP port {tcp_port}")
                } else {
                    format!("adb tcpip failed (exit {exit_code})")
                }
            })
    };

    Ok(json!({
        "ok": ok,
        "serial": serial,
        "port": tcp_port,
        "message": message,
        "stdout": stdout,
        "stderr": stderr,
        "exit_code": exit_code,
    }))
}

fn handle_adb_open_url(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = opt_adb_path(raw);
    let adb_port = opt_adb_server_port(raw, "port")?;
    let raw_serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let raw_url = raw.get("url").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;

    let serial = match validate_adb_serial_arg(raw_serial) {
        Ok(s) => s,
        Err(err) => {
            return Ok(json!({
                "ok": false,
                "serial": raw_serial.trim(),
                "url": raw_url.trim(),
                "message": err,
                "stdout": "",
                "stderr": "",
                "exit_code": -1,
            }));
        }
    };
    let validated_url = match validate_handoff_url(raw_url) {
        Ok(u) => u,
        Err(err) => {
            return Ok(json!({
                "ok": false,
                "serial": serial,
                "url": raw_url.trim(),
                "message": err,
                "stdout": "",
                "stderr": "",
                "exit_code": -1,
            }));
        }
    };

    let mut req = AdbRequest::new(
        adb_path,
        adb_port,
        vec![
            "-s".to_string(),
            serial.clone(),
            "shell".to_string(),
            "am".to_string(),
            "start".to_string(),
            "-a".to_string(),
            "android.intent.action.VIEW".to_string(),
            "-d".to_string(),
            shell_single_quote(&validated_url),
        ],
    );
    req.timeout = opt_timeout(raw, DEFAULT_OPEN_URL_TIMEOUT_MS);
    req.max_output_bytes = 32 * 1024;
    let resp = h.adb.exec_blocking(&req);
    let stdout = resp.stdout_lossy();
    let stderr = String::from_utf8_lossy(&resp.stderr).into_owned();
    let exit_code = resp.status.unwrap_or(-1);
    let ok = resp.success() && !stderr.to_ascii_lowercase().contains("error:");
    let message = if let Some(err) = resp.error {
        err
    } else {
        stderr
            .lines()
            .chain(stdout.lines())
            .map(str::trim)
            .find(|l| !l.is_empty())
            .map(ToString::to_string)
            .unwrap_or_else(|| {
                if ok {
                    format!("Opened {validated_url}")
                } else {
                    format!("Open URL failed (exit {exit_code})")
                }
            })
    };

    Ok(json!({
        "ok": ok,
        "serial": serial,
        "url": validated_url,
        "message": message,
        "stdout": stdout,
        "stderr": stderr,
        "exit_code": exit_code,
    }))
}

fn handle_adb_audio_submix_status(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let stdout = if let Some(raw_out) = raw.get("stdout").and_then(Value::as_str) {
        raw_out.to_string()
    } else {
        let adb_path = opt_adb_path(raw);
        let adb_port = opt_adb_server_port(raw, "port")?;
        let raw_serial = raw
            .get("serial")
            .and_then(Value::as_str)
            .ok_or(ERR_INVALID_ARG)?;
        let serial = match validate_adb_serial_arg(raw_serial) {
            Ok(s) => s,
            Err(error) => return Ok(json!({ "ok": false, "found": false, "error": error })),
        };
        let mut req = AdbRequest::new(
            adb_path,
            adb_port,
            vec![
                "-s".to_string(),
                serial,
                "shell".to_string(),
                "dumpsys".to_string(),
                "audio".to_string(),
            ],
        );
        req.timeout = opt_timeout(raw, DEFAULT_ENRICH_TIMEOUT_MS);
        req.max_output_bytes = 512 * 1024;
        let resp = h.adb.exec_blocking(&req);
        if !resp.success() {
            return Ok(json!({
                "ok": false,
                "found": false,
                "exit_code": resp.status.unwrap_or(-1),
                "error": resp.error.unwrap_or_else(|| String::from_utf8_lossy(&resp.stderr).into_owned()),
            }));
        }
        resp.stdout_lossy()
    };
    let state = parse_remote_submix_audio_state(&stdout);
    let warning = remote_submix_warning(h, raw.get("serial").and_then(Value::as_str), &state);
    Ok(json!({
        "ok": true,
        "found": state.found,
        "muted": state.muted,
        "min": state.min,
        "max": state.max,
        "speaker_volume": state.speaker_volume,
        "remote_submix_volume": state.remote_submix_volume,
        "should_attempt_unmute": state.should_attempt_unmute,
        "is_remote_submix_zero": state.is_remote_submix_zero,
        "is_remote_submix_low": state.is_remote_submix_low,
        "warning": warning,
    }))
}

#[cfg(test)]
std::thread_local! {
    static AFTER_DUMPSYS_HOOK: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

fn remote_submix_warning(
    h: &SpinaKernelHandle,
    serial: Option<&str>,
    state: &amirror_adb::RemoteSubmixAudioState,
) -> Option<&'static str> {
    if state.is_remote_submix_zero {
        return Some(REMOTE_SUBMIX_ZERO_VOLUME_WARNING);
    }
    if !state.is_remote_submix_low {
        return None;
    }
    let is_legacy = serial
        .and_then(|s| h.controller.devices().cached_android_version(s, None))
        .and_then(|v| amirror_core::parse_android_major(&v))
        .is_some_and(|major| major > 0 && major < 13);
    Some(if is_legacy {
        REMOTE_SUBMIX_LOW_VOLUME_LEGACY_WARNING
    } else {
        REMOTE_SUBMIX_LOW_VOLUME_WARNING
    })
}

fn handle_adb_cancel(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let request_id = raw
        .get("request_id")
        .and_then(Value::as_u64)
        .filter(|&id| id != 0)
        .ok_or(ERR_INVALID_ARG)?;
    let cancelled = h.adb.cancel_request(request_id);
    Ok(json!({ "ok": true, "cancelled": cancelled }))
}

fn handle_adb_unmute_remote_submix(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = opt_adb_path(raw);
    let adb_port = opt_adb_server_port(raw, "port")?;
    let request_id = match raw.get("request_id") {
        None | Some(Value::Null) => None,
        Some(v) => {
            let id = v.as_u64().ok_or(ERR_INVALID_ARG)?;
            if id == 0 {
                return Err(ERR_INVALID_ARG);
            }
            Some(id)
        }
    };
    let raw_serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let serial = match validate_adb_serial_arg(raw_serial) {
        Ok(s) => s,
        Err(error) => return Ok(json!({ "ok": false, "unmuted": false, "error": error })),
    };
    let timeout = opt_timeout(raw, DEFAULT_ENRICH_TIMEOUT_MS);
    let settle_ms = raw
        .get("settle_ms")
        .and_then(Value::as_u64)
        .unwrap_or(150)
        .min(2_000);

    let _scope = request_id.map(|id| h.adb.begin_request_scope(id));
    let cancel_token = _scope.as_ref().map(|s| s.token());
    let is_cancelled = || cancel_token.as_ref().is_some_and(|t| t.is_cancelled());

    let read_dumpsys = || {
        let mut req = AdbRequest::new(
            adb_path.clone(),
            adb_port,
            vec![
                "-s".to_string(),
                serial.clone(),
                "shell".to_string(),
                "dumpsys".to_string(),
                "audio".to_string(),
            ],
        );
        req.timeout = timeout;
        req.max_output_bytes = 512 * 1024;
        h.adb.exec_blocking_with_token(&req, cancel_token.clone())
    };

    let initial_resp = read_dumpsys();
    if initial_resp.cancelled || is_cancelled() {
        return Ok(json!({
            "ok": false,
            "cancelled": true,
            "unmute_attempted": false,
            "unmuted": false,
            "error": "cancelled",
        }));
    }
    if !initial_resp.success() {
        return Ok(json!({
            "ok": false,
            "unmute_attempted": false,
            "unmuted": false,
            "exit_code": initial_resp.status.unwrap_or(-1),
            "error": initial_resp.error.unwrap_or_else(|| String::from_utf8_lossy(&initial_resp.stderr).into_owned()),
        }));
    }
    let mut state = parse_remote_submix_audio_state(&initial_resp.stdout_lossy());
    if !state.found {
        return Ok(json!({
            "ok": true,
            "found": false,
            "unmute_attempted": false,
            "unmuted": false,
            "warning": Value::Null,
        }));
    }
    #[cfg(test)]
    if let Some(hook) = AFTER_DUMPSYS_HOOK.with(|slot| slot.borrow_mut().take()) {
        hook();
    }
    let mut unmute_attempted = false;
    let mut unmuted = false;
    if state.should_attempt_unmute {
        if is_cancelled() {
            return Ok(json!({
                "ok": false,
                "cancelled": true,
                "unmute_attempted": false,
                "unmuted": false,
                "error": "cancelled",
            }));
        }
        unmute_attempted = true;
        let mut key_req = AdbRequest::new(
            adb_path.clone(),
            adb_port,
            vec![
                "-s".to_string(),
                serial.clone(),
                "shell".to_string(),
                "input".to_string(),
                "keyevent".to_string(),
                KEYCODE_VOLUME_MUTE.to_string(),
            ],
        );
        key_req.timeout = timeout;
        let key_resp = h.adb.exec_blocking_with_token(&key_req, cancel_token.clone());
        if key_resp.cancelled || is_cancelled() {
            return Ok(json!({
                "ok": false,
                "cancelled": true,
                "unmute_attempted": true,
                "unmuted": false,
                "error": "cancelled",
            }));
        }
        if settle_ms > 0 {
            let sleep_cancelled = if let Some(ref tok) = cancel_token {
                h.adb.runtime().block_on(async {
                    tokio::select! {
                        _ = tokio::time::sleep(Duration::from_millis(settle_ms)) => false,
                        _ = tok.wait() => true,
                    }
                })
            } else {
                std::thread::sleep(Duration::from_millis(settle_ms));
                false
            };
            if sleep_cancelled || is_cancelled() {
                return Ok(json!({
                    "ok": false,
                    "cancelled": true,
                    "unmute_attempted": true,
                    "unmuted": false,
                    "error": "cancelled",
                }));
            }
        }
        let refreshed_resp = read_dumpsys();
        if refreshed_resp.cancelled || is_cancelled() {
            return Ok(json!({
                "ok": false,
                "cancelled": true,
                "unmute_attempted": true,
                "unmuted": false,
                "error": "cancelled",
            }));
        }
        if refreshed_resp.success() {
            let refreshed = parse_remote_submix_audio_state(&refreshed_resp.stdout_lossy());
            if refreshed.found {
                state = refreshed;
            }
        }
        unmuted = key_resp.success() && !state.muted;
    }
    let warning = remote_submix_warning(h, raw.get("serial").and_then(Value::as_str), &state);
    Ok(json!({
        "ok": true,
        "found": state.found,
        "unmute_attempted": unmute_attempted,
        "unmuted": unmuted,
        "muted": state.muted,
        "min": state.min,
        "max": state.max,
        "speaker_volume": state.speaker_volume,
        "remote_submix_volume": state.remote_submix_volume,
        "should_attempt_unmute": state.should_attempt_unmute,
        "is_remote_submix_zero": state.is_remote_submix_zero,
        "is_remote_submix_low": state.is_remote_submix_low,
        "warning": warning,
    }))
}

fn handle_recording_status(raw: &Value) -> Result<Value, i32> {
    let session_id = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    let st = crate::media_recording::recording_status_snapshot(session_id);
    Ok(json!({
        "ok": true,
        "found": st.found,
        "active": st.active,
        "recording_id": st.recording_id,
        "last_finalized_id": st.last_finalized_id,
        "last_event": st.last_event,
        "last_message": st.last_message,
    }))
}

fn handle_geometry_aspect_fit(raw: &Value) -> Result<Value, i32> {
    let cw = req_f64(raw, "container_w")?;
    let ch = req_f64(raw, "container_h")?;
    let vw = req_u32(raw, "video_w")?;
    let vh = req_u32(raw, "video_h")?;
    match aspect_fit_rect(cw, ch, vw, vh) {
        Some((x, y, w, h)) => Ok(json!({
            "ok": true,
            "x": x,
            "y": y,
            "w": w,
            "h": h,
        })),
        None => Ok(json!({ "ok": false, "error": "invalid geometry inputs" })),
    }
}

fn handle_geometry_map_pointer(raw: &Value) -> Result<Value, i32> {
    let px = req_f64(raw, "px")?;
    let py = req_f64(raw, "py")?;
    let cw = req_f64(raw, "container_w")?;
    let ch = req_f64(raw, "container_h")?;
    let vw = req_u32(raw, "video_w")?;
    let vh = req_u32(raw, "video_h")?;
    let clamp = raw.get("clamp").and_then(Value::as_bool).unwrap_or(false);
    match map_pointer_to_video(px, py, cw, ch, vw, vh, clamp) {
        Some((nx, ny)) => Ok(json!({ "ok": true, "nx": nx, "ny": ny })),
        None => Ok(json!({ "ok": false, "error": "pointer outside letterbox or invalid inputs" })),
    }
}

fn handle_geometry_normalize_flex(raw: &Value) -> Result<Value, i32> {
    let w = req_f64(raw, "width_pt")?;
    let h = req_f64(raw, "height_pt")?;
    let scale = req_f64(raw, "scale")?;
    match normalize_flex_display_size(w, h, scale) {
        Some((width, height)) => Ok(json!({ "ok": true, "width": width, "height": height })),
        None => Ok(json!({ "ok": false, "error": "invalid flex display dimensions" })),
    }
}

fn handle_geometry_zoom_step(raw: &Value) -> Result<Value, i32> {
    let direction = raw
        .get("direction")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    let current_pm = raw
        .get("current_pm")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    Ok(json!({
        "ok": true,
        "step_pm": zoom_next_step(direction, current_pm),
    }))
}

fn handle_geometry_pinch_points(raw: &Value) -> Result<Value, i32> {
    let cx = req_f64(raw, "cx")?;
    let cy = req_f64(raw, "cy")?;
    let half_span = req_f64(raw, "half_span")?;
    let angle_rad = req_f64(raw, "angle_rad")?;
    let vw = req_u32(raw, "video_w")?;
    let vh = req_u32(raw, "video_h")?;
    match compute_pinch_points(cx, cy, half_span, angle_rad, vw, vh) {
        Some(((x1, y1), (x2, y2))) => Ok(json!({
            "ok": true,
            "p1": { "x": x1, "y": y1 },
            "p2": { "x": x2, "y": y2 },
        })),
        None => Ok(json!({ "ok": false, "error": "invalid pinch inputs" })),
    }
}

fn opt_size(raw: &Value, key: &str) -> Result<Size2D, i32> {
    let obj = raw.get(key).ok_or(ERR_INVALID_ARG)?;
    Ok(Size2D {
        width: req_f64(obj, "width")?,
        height: req_f64(obj, "height")?,
    })
}

fn opt_rect(raw: &Value, key: &str) -> Result<Rect2D, i32> {
    let obj = raw.get(key).ok_or(ERR_INVALID_ARG)?;
    Ok(Rect2D {
        x: req_f64(obj, "x")?,
        y: req_f64(obj, "y")?,
        width: req_f64(obj, "width")?,
        height: req_f64(obj, "height")?,
    })
}

fn handle_input_zoom_plan(raw: &Value) -> Result<Value, i32> {
    let mode = raw.get("mode").and_then(Value::as_str).unwrap_or("plan");
    let native = opt_size(raw, "native")?;
    let chrome = opt_size(raw, "chrome")?;
    let visible = opt_rect(raw, "visible")?;
    let min_w = raw
        .get("minimum_content_width")
        .and_then(Value::as_f64)
        .unwrap_or(0.0);
    match mode {
        "bounds" => match window_zoom_bounds(native, chrome, visible, min_w) {
            Some(b) => Ok(json!({ "ok": true, "bounds": b })),
            None => Ok(json!({ "ok": false })),
        },
        "constrain" => {
            let proposed = opt_size(raw, "proposed")?;
            let out = constrain_window_frame_size(proposed, native, chrome, visible, min_w);
            Ok(json!({ "ok": true, "frame": out }))
        }
        "can_zoom_in" => {
            let scale = raw.get("backing_scale").and_then(Value::as_f64).unwrap_or(1.0);
            let current = opt_size(raw, "current_content")?;
            Ok(json!({
                "ok": true,
                "allowed": can_zoom_in(native, scale, chrome, visible, current, min_w),
            }))
        }
        "can_zoom_out" => {
            let scale = raw.get("backing_scale").and_then(Value::as_f64).unwrap_or(1.0);
            let current = opt_size(raw, "current_content")?;
            Ok(json!({
                "ok": true,
                "allowed": can_zoom_out(native, scale, chrome, visible, current, min_w),
            }))
        }
        _ => {
            let scale = raw.get("backing_scale").and_then(Value::as_f64).unwrap_or(1.0);
            let frame = opt_rect(raw, "frame")?;
            let current = opt_size(raw, "current_content")?;
            let action = match raw.get("action").and_then(Value::as_str).unwrap_or("fit") {
                "zoom_in" => ZoomAction::ZoomIn,
                "zoom_out" => ZoomAction::ZoomOut,
                "actual_size" => ZoomAction::ActualSize,
                "factor" => ZoomAction::Factor {
                    value: req_f64(raw, "factor")?,
                },
                _ => ZoomAction::Fit,
            };
            match plan_window_zoom(native, scale, chrome, frame, visible, current, action, min_w) {
                Some(plan) => Ok(json!({ "ok": true, "plan": plan })),
                None => Ok(json!({ "ok": false })),
            }
        }
    }
}

fn handle_input_swipe_action(raw: &Value) -> Result<Value, i32> {
    let dx = req_f64(raw, "dx")?;
    let dy = req_f64(raw, "dy")?;
    let threshold = req_f64(raw, "threshold")?;
    let ratio = raw
        .get("dominance_ratio")
        .and_then(Value::as_f64)
        .unwrap_or(AXIS_DOMINANCE_RATIO);
    let action = dominant_swipe_action(dx, dy, threshold, ratio);
    Ok(json!({ "ok": true, "action": action }))
}

fn handle_input_normalize_pointer(raw: &Value) -> Result<Value, i32> {
    let sx = req_f64(raw, "surface_x")?;
    let sy = req_f64(raw, "surface_y")?;
    let sw = req_f64(raw, "surface_w")?;
    let sh = req_f64(raw, "surface_h")?;
    let vw = req_u32(raw, "video_w")?;
    let vh = req_u32(raw, "video_h")?;
    let ptr = normalize_pointer(sx, sy, sw, sh, vw, vh);
    Ok(json!({
        "ok": true,
        "x": ptr.x,
        "y": ptr.y,
        "inside_video": ptr.inside_video,
    }))
}

fn handle_input_nav_parse_section(raw: &Value) -> Result<Value, i32> {
    let s = raw.get("raw").and_then(Value::as_str);
    Ok(json!({ "ok": true, "section": parse_nav_section(s) }))
}

fn handle_input_nav_parse_args(raw: &Value) -> Result<Value, i32> {
    let args: Vec<String> = raw
        .get("args")
        .and_then(Value::as_array)
        .ok_or(ERR_INVALID_ARG)?
        .iter()
        .filter_map(|v| v.as_str().map(ToString::to_string))
        .collect();
    let opts = parse_launch_args(&args);
    Ok(json!({ "ok": true, "options": opts }))
}

fn handle_prefs_get(h: &SpinaKernelHandle) -> Result<Value, i32> {
    let hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
    match hub.profiles.snapshot_versioned() {
        Ok((schema_version, global, profiles)) => Ok(json!({
            "ok": true,
            "schema_version": schema_version,
            "global": global,
            "profiles": profiles,
        })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_prefs_set(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let global: Option<GlobalPrefs> = match raw.get("global") {
        None | Some(Value::Null) => None,
        Some(v) => Some(serde_json::from_value(v.clone()).map_err(|_| ERR_INVALID_ARG)?),
    };
    let serial_opt = raw.get("serial").and_then(Value::as_str);
    let profile_val = raw.get("profile").filter(|v| !v.is_null());
    let delete_profile = raw.get("delete_profile").and_then(Value::as_bool).unwrap_or(false);

    if delete_profile {
        let Some(serial) = serial_opt else {
            return Ok(json!({ "ok": false, "error": "serial is required for delete_profile" }));
        };
        if !is_valid_hardware_serial(serial) {
            return Ok(json!({
                "ok": false,
                "error": "profile key must be a valid hardware ro.serialno",
            }));
        }
        let mut hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
        return match hub.profiles.update_atomic_ext(global, None, Some(serial)) {
            Ok((committed_global, _)) => Ok(json!({ "ok": true, "global": committed_global, "deleted_serial": serial.trim() })),
            Err(error) => Ok(json!({ "ok": false, "error": error })),
        };
    }

    if serial_opt.is_some() != profile_val.is_some() {
        return Ok(json!({
            "ok": false,
            "error": "serial and profile must be provided together",
        }));
    }
    let device: Option<(&str, DeviceProfile)> = match (serial_opt, profile_val) {
        (Some(serial), Some(pv)) => {
            if !is_valid_hardware_serial(serial) {
                return Ok(json!({
                    "ok": false,
                    "error": "profile key must be a valid hardware ro.serialno",
                }));
            }
            let profile: DeviceProfile =
                serde_json::from_value(pv.clone()).map_err(|_| ERR_INVALID_ARG)?;
            Some((serial, profile))
        }
        _ => None,
    };
    if global.is_none() && device.is_none() {
        return Ok(json!({
            "ok": false,
            "error": "provide global and/or serial+profile",
        }));
    }

    let mut hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
    match hub.profiles.update_atomic(global, device) {
        Ok((committed_global, committed_profile)) => {
            let mut out = json!({
                "ok": true,
                "global": committed_global,
            });
            if let Some(profile) = committed_profile {
                if let Some(map) = out.as_object_mut() {
                    map.insert("profile".to_string(), json!(profile));
                }
            }
            Ok(out)
        }
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{spina_buf_free, spina_kernel_close, spina_kernel_dispatch, spina_kernel_open, SpinaBuf, OK};
    use std::ptr;

    unsafe fn call_dispatch(handle: *mut SpinaKernelHandle, payload: &Value) -> Value {
        let bytes = payload.to_string().into_bytes();
        let mut buf = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let rc = spina_kernel_dispatch(handle, bytes.as_ptr(), bytes.len(), &mut buf);
        assert_eq!(rc, OK, "dispatch failed for {payload}");
        let s = String::from_utf8(std::slice::from_raw_parts(buf.ptr, buf.len).to_vec())
            .expect("utf8");
        spina_buf_free(buf);
        serde_json::from_str(&s).expect("json")
    }

    #[test]
    fn dispatch_adb_parsers_validators_and_geometry_ops() {
        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut open_buf = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut open_buf), OK);
            spina_buf_free(open_buf);

            let parsed = call_dispatch(
                handle,
                &json!({
                    "op": "adb_parse_devices",
                    "stdout": "List of devices attached\n192.0.2.50:5555\tunauthorized model:Pixel_10a transport_id:7\n"
                }),
            );
            assert_eq!(parsed["ok"], true);
            assert_eq!(parsed["devices"][0]["unauthorized"], true);
            assert_eq!(parsed["devices"][0]["is_wifi"], true);
            assert_eq!(parsed["devices"][0]["display_name"], "Pixel 10a");

            let batt = call_dispatch(
                handle,
                &json!({
                    "op": "adb_parse_battery",
                    "stdout": "  USB powered: true\n  Wireless powered: true\n  status: 4\n  level: 80\n"
                }),
            );
            assert_eq!(batt["level"], 80);
            assert_eq!(batt["charging"], false);
            assert_eq!(batt["status"], 4);
            assert_eq!(batt["wireless_powered"], true);

            let ep_ok = call_dispatch(
                handle,
                &json!({ "op": "adb_validate_wifi_endpoint", "input": "192.0.2.9" }),
            );
            assert_eq!(ep_ok["ok"], true);
            assert_eq!(ep_ok["endpoint"], "192.0.2.9:5555");

            let ep_bad = call_dispatch(
                handle,
                &json!({ "op": "adb_validate_wifi_endpoint", "input": "-H 192.0.2.9" }),
            );
            assert_eq!(ep_bad["ok"], false);

            let ep_bad_v4 = call_dispatch(
                handle,
                &json!({ "op": "adb_validate_wifi_endpoint", "input": "192.0.2.999" }),
            );
            assert_eq!(ep_bad_v4["ok"], false);

            let ep_loop_ok = call_dispatch(
                handle,
                &json!({ "op": "adb_validate_wifi_endpoint", "input": "127.0.0.1:5555" }),
            );
            assert_eq!(ep_loop_ok["ok"], true);
            let ep_loop_rej = call_dispatch(
                handle,
                &json!({ "op": "adb_validate_wifi_endpoint", "input": "127.0.0.1:5555", "reject_loopback": true }),
            );
            assert_eq!(ep_loop_rej["ok"], false);

            let code_ok = call_dispatch(
                handle,
                &json!({ "op": "adb_validate_pairing_code", "input": "456-789" }),
            );
            assert_eq!(code_ok["ok"], true);
            assert_eq!(code_ok["code"], "456789");

            let qr_rej = call_dispatch(
                handle,
                &json!({ "op": "adb_validate_pairing_code", "input": "0123456789abcdef" }),
            );
            assert_eq!(qr_rej["ok"], false);
            let qr_ok = call_dispatch(
                handle,
                &json!({ "op": "adb_validate_pairing_code", "input": "0123456789abcdef", "allow_qr_password": true }),
            );
            assert_eq!(qr_ok["ok"], true);
            assert_eq!(qr_ok["code"], "0123456789abcdef");

            let submix_parse = call_dispatch(
                handle,
                &json!({
                    "op": "adb_audio_submix_status",
                    "stdout": "- STREAM_MUSIC:\n   Muted: true\n   Min: 0\n   Max: 25\n   Current: 2 (speaker): 18, 8000 (remote_submix): 0\n"
                }),
            );
            assert_eq!(submix_parse["ok"], true);
            assert_eq!(submix_parse["should_attempt_unmute"], true);
            assert_eq!(submix_parse["is_remote_submix_zero"], true);
            assert_eq!(submix_parse["is_remote_submix_low"], true);

            let submix_low = call_dispatch(
                handle,
                &json!({
                    "op": "adb_audio_submix_status",
                    "stdout": "- STREAM_MUSIC:\n   Muted: false\n   Min: 0\n   Max: 25\n   Current: 2 (speaker): 18, 8000 (remote_submix): 6\n"
                }),
            );
            assert_eq!(submix_low["ok"], true);
            assert_eq!(submix_low["is_remote_submix_zero"], false);
            assert_eq!(submix_low["is_remote_submix_low"], true);
            assert_eq!(submix_low["warning"], REMOTE_SUBMIX_LOW_VOLUME_WARNING);

            #[cfg(unix)]
            {
                use std::fs;
                use std::os::unix::fs::PermissionsExt;
                let dir = std::env::temp_dir()
                    .join(format!("amirror_submix_legacy_{}", std::process::id()));
                let _ = fs::remove_dir_all(&dir);
                fs::create_dir_all(&dir).expect("mkdir legacy");
                let bin = dir.join("adb");
                fs::write(&bin, "#!/bin/sh\necho 12\n").expect("write legacy adb");
                let mut perms = fs::metadata(&bin).expect("stat").permissions();
                perms.set_mode(0o755);
                fs::set_permissions(&bin, perms).expect("chmod");
                let h_ref = &*handle;
                assert_eq!(
                    h_ref
                        .controller
                        .devices()
                        .resolve_android_version_blocking(&bin, 5037, "SER_LEGACY_12", None, 1_000)
                        .as_deref(),
                    Some("12")
                );
                let legacy_warn = call_dispatch(
                    handle,
                    &json!({
                        "op": "adb_audio_submix_status",
                        "serial": "SER_LEGACY_12",
                        "stdout": "- STREAM_MUSIC:\n   Muted: false\n   Min: 0\n   Max: 25\n   Current: 2 (speaker): 18, 8000 (remote_submix): 6\n"
                    }),
                );
                assert_eq!(legacy_warn["warning"], REMOTE_SUBMIX_LOW_VOLUME_LEGACY_WARNING);
                assert!(!legacy_warn["warning"].as_str().unwrap().contains("Playback"));
                let _ = fs::remove_dir_all(&dir);
            }

            let rec_missing = call_dispatch(
                handle,
                &json!({ "op": "recording_status", "session_id": 888_777_666u64 }),
            );
            assert_eq!(rec_missing["ok"], true);
            assert_eq!(rec_missing["found"], false);
            assert_eq!(rec_missing["active"], false);

            // Invalid endpoint/serial/url must fail closed before spawning adb.
            #[cfg(unix)]
            let (guard_dir, guard_adb, spawned_marker) = {
                use std::fs;
                use std::os::unix::fs::PermissionsExt;
                let dir = std::env::temp_dir()
                    .join(format!("amirror_core_ops_guard_{}", std::process::id()));
                let _ = fs::remove_dir_all(&dir);
                fs::create_dir_all(&dir).expect("mkdir guard");
                let bin = dir.join("fail-if-spawned");
                let marker = dir.join("SPAWNED");
                fs::write(
                    &bin,
                    format!("#!/bin/sh\ntouch \"{}\"\nexit 99\n", marker.display()),
                )
                .expect("write guard");
                let mut perms = fs::metadata(&bin).expect("stat").permissions();
                perms.set_mode(0o755);
                fs::set_permissions(&bin, perms).expect("chmod");
                (dir, bin.to_string_lossy().to_string(), marker)
            };
            #[cfg(not(unix))]
            let guard_adb = "/nonexistent/adb".to_string();

            let bad_conn = call_dispatch(
                handle,
                &json!({ "op": "adb_wifi_connect", "adb_path": guard_adb, "endpoint": "192.0.2.1;id" }),
            );
            assert_eq!(bad_conn["ok"], false);
            assert_eq!(bad_conn["status"], "failed");
            assert_eq!(bad_conn["exit_code"], -1);

            let bad_pair = call_dispatch(
                handle,
                &json!({ "op": "adb_wifi_pair", "adb_path": guard_adb, "endpoint": "192.0.2.1", "code": "123456" }),
            );
            assert_eq!(bad_pair["ok"], false);
            assert_eq!(bad_pair["exit_code"], -1);

            let bad_pair_loop = call_dispatch(
                handle,
                &json!({
                    "op": "adb_wifi_pair",
                    "adb_path": guard_adb,
                    "endpoint": "127.0.0.1:37099",
                    "code": "123456",
                    "reject_loopback": true
                }),
            );
            assert_eq!(bad_pair_loop["ok"], false);
            assert_eq!(bad_pair_loop["exit_code"], -1);

            let bad_tcpip = call_dispatch(
                handle,
                &json!({ "op": "adb_wifi_tcpip", "adb_path": guard_adb, "serial": "-s" }),
            );
            assert_eq!(bad_tcpip["ok"], false);
            assert_eq!(bad_tcpip["exit_code"], -1);

            let bad_url = call_dispatch(
                handle,
                &json!({ "op": "adb_open_url", "adb_path": guard_adb, "serial": "R3CR123", "url": "javascript:alert(1)" }),
            );
            assert_eq!(bad_url["ok"], false);
            assert_eq!(bad_url["exit_code"], -1);

            #[cfg(unix)]
            {
                assert!(
                    !spawned_marker.exists(),
                    "negative validation spawned adb unexpectedly"
                );
                let _ = std::fs::remove_dir_all(&guard_dir);
            }

            let fit = call_dispatch(
                handle,
                &json!({ "op": "geometry_aspect_fit", "container_w": 1000.0, "container_h": 1000.0, "video_w": 1080, "video_h": 2400 }),
            );
            assert_eq!(fit["ok"], true);
            assert_eq!(fit["x"], 275.0);
            assert_eq!(fit["w"], 450.0);

            let ptr_out = call_dispatch(
                handle,
                &json!({ "op": "geometry_map_pointer", "px": 50.0, "py": 500.0, "container_w": 1000.0, "container_h": 1000.0, "video_w": 1080, "video_h": 2400, "clamp": false }),
            );
            assert_eq!(ptr_out["ok"], false);

            let flex = call_dispatch(
                handle,
                &json!({ "op": "geometry_normalize_flex", "width_pt": 540.5, "height_pt": 901.0, "scale": 2.0 }),
            );
            assert_eq!(flex["width"], 1080);
            assert_eq!(flex["height"], 1802);

            let zoom = call_dispatch(
                handle,
                &json!({ "op": "geometry_zoom_step", "direction": 1, "current_pm": 1000 }),
            );
            assert_eq!(zoom["step_pm"], 1250);

            let pinch = call_dispatch(
                handle,
                &json!({ "op": "geometry_pinch_points", "cx": 0.5, "cy": 0.5, "half_span": 0.25, "angle_rad": 0.0, "video_w": 1080, "video_h": 2400 }),
            );
            assert_eq!(pinch["ok"], true);
            assert_eq!(pinch["p1"]["x"], 270.0);
            assert_eq!(pinch["p2"]["x"], 810.0);

            spina_kernel_close(handle);
        }
    }

    #[test]
    fn dispatch_prefs_get_set_and_serial_validation() {
        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut open_buf = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut open_buf), OK);
            spina_buf_free(open_buf);

            let bad = call_dispatch(
                handle,
                &json!({
                    "op": "prefs_set",
                    "serial": "192.0.2.50:5555",
                    "profile": { "mirror_fps": 90 }
                }),
            );
            assert_eq!(bad["ok"], false);

            let set = call_dispatch(
                handle,
                &json!({
                    "op": "prefs_set",
                    "global": {
                        "keep_running_in_tray": true,
                        "last_wifi_adb_endpoint": "192.0.2.50:5555",
                        "saved_wifi_endpoints": [{ "alias": "Lab", "endpoint": "192.0.2.50:5555" }]
                    },
                    "serial": "R3CR7777TEST",
                    "profile": {
                        "mirror_video_codec": "h265",
                        "mirror_audio_dup": true,
                        "mirror_direct_hid_mode": true,
                        "mirror_window_muted": false,
                        "mirror_window_volume": 0.6
                    }
                }),
            );
            assert_eq!(set["ok"], true);

            let got = call_dispatch(handle, &json!({ "op": "prefs_get" }));
            assert_eq!(got["ok"], true);
            assert_eq!(got["global"]["keep_running_in_tray"], true);
            assert_eq!(got["global"]["saved_wifi_endpoints"][0]["alias"], "Lab");
            assert_eq!(got["profiles"]["R3CR7777TEST"]["mirror_video_codec"], "h265");
            assert_eq!(got["profiles"]["R3CR7777TEST"]["mirror_direct_hid_mode"], true);
            assert_eq!(got["profiles"]["R3CR7777TEST"]["mirror_window_volume"], 0.6);

            // Legacy profile_set omitting extended Option fields MUST preserve stored values.
            let legacy_set = call_dispatch(
                handle,
                &json!({
                    "op": "profile_set",
                    "serial": "R3CR7777TEST",
                    "profile": {
                        "mirror_video_quality": "High",
                        "mirror_fps": 120,
                        "mirror_audio_enabled": true,
                        "mirror_display_id": 0,
                        "mirror_auto_reconnect": true,
                        "mirror_clipboard_sync_mode": "manual",
                        "mirror_keep_phone_screen_awake": true,
                        "mirror_window_zoom": 1.25
                    }
                }),
            );
            assert_eq!(legacy_set["ok"], true);
            let after_legacy = call_dispatch(handle, &json!({ "op": "prefs_get" }));
            let prof = &after_legacy["profiles"]["R3CR7777TEST"];
            assert_eq!(prof["mirror_fps"], 120);
            assert_eq!(prof["mirror_video_quality"], "High");
            assert_eq!(prof["mirror_video_codec"], "h265");
            assert_eq!(prof["mirror_audio_dup"], true);
            assert_eq!(prof["mirror_direct_hid_mode"], true);
            assert_eq!(prof["mirror_window_muted"], false);
            assert_eq!(prof["mirror_window_volume"], 0.6);

            spina_kernel_close(handle);
        }
    }

    #[cfg(unix)]
    #[test]
    fn dispatch_adb_subprocess_ops_with_fake_adb() {
        use std::fs;
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("amirror_core_ops_fake_adb_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("mkdir");
        let fake_adb = dir.join("fake-adb");
        let argv_log = dir.join("argv.log");
        let script = format!(
            r#"#!/bin/sh
printf '%s\n' "$*" >> "{log}"
while [ "$1" = "-H" ] || [ "$1" = "-P" ]; do
  shift 2
done
if [ "$1" = "devices" ] && [ "$2" = "-l" ]; then
  printf 'List of devices attached\n'
  printf 'R3CRTEST01\tdevice model:Pixel_10a transport_id:1\n'
  printf '192.0.2.50:5555\tunauthorized model:Pixel_8 transport_id:2\n'
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "getprop" ] && [ "$5" = "ro.serialno" ]; then
  printf 'R3CRHW0001\n'
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "dumpsys" ] && [ "$5" = "battery" ]; then
  printf '  USB powered: true\n  status: 4\n  level: 77\n'
  exit 0
fi
if [ "$1" = "connect" ]; then
  printf 'connected to %s\n' "$2"
  exit 0
fi
if [ "$1" = "pair" ]; then
  IFS= read -r code
  case "$*" in
    *"$code"*) echo "ERROR: secret leaked in argv" >&2; exit 2 ;;
  esac
  if [ "$code" = "654321" ] || [ "$code" = "0123456789abcdef" ]; then
    printf 'Successfully paired to %s [guid=adb-TEST]\n' "$2"
    exit 0
  fi
  printf 'Failed: Wrong password\n'
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "dumpsys" ] && [ "$5" = "audio" ]; then
  if [ -f "{dir}/unmuted" ]; then
    printf -- '- STREAM_MUSIC:\n   Muted: false\n   Min: 0\n   Max: 25\n   Current: 2 (speaker): 18, 8000 (remote_submix): 12\n'
  else
    printf -- '- STREAM_MUSIC:\n   Muted: true\n   Min: 0\n   Max: 25\n   Current: 2 (speaker): 18, 8000 (remote_submix): 0\n'
  fi
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "input" ] && [ "$5" = "keyevent" ] && [ "$6" = "164" ]; then
  touch "{dir}/unmuted"
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "tcpip" ]; then
  printf 'restarting in TCP mode port: %s\n' "$4"
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "am" ] && [ "$5" = "start" ]; then
  printf 'Starting: Intent {{ dat=%s }}\n' "$9"
  exit 0
fi
exit 1
"#,
            log = argv_log.display(),
            dir = dir.display()
        );
        fs::write(&fake_adb, script).expect("write fake adb");
        let mut perms = fs::metadata(&fake_adb).expect("stat").permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&fake_adb, perms).expect("chmod");
        let adb_str = fake_adb.to_string_lossy().to_string();

        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut open_buf = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut open_buf), OK);
            spina_buf_free(open_buf);

            let list = call_dispatch(
                handle,
                &json!({
                    "op": "adb_devices_list",
                    "adb_path": adb_str,
                    "enrich_battery": true,
                    "enrich_serial": true
                }),
            );
            assert_eq!(list["ok"], true);
            assert_eq!(list["devices"][0]["hardware_serial"], "R3CRHW0001");
            assert_eq!(list["devices"][0]["battery"]["level"], 77);
            assert_eq!(list["devices"][0]["battery"]["charging"], false);
            assert_eq!(list["devices"][1]["unauthorized"], true);
            assert!(list["devices"][1]["hardware_serial"].is_null());

            let conn = call_dispatch(
                handle,
                &json!({
                    "op": "adb_wifi_connect",
                    "adb_path": adb_str,
                    "endpoint": "192.0.2.50"
                }),
            );
            assert_eq!(conn["ok"], true);
            assert_eq!(conn["status"], "connected");
            assert_eq!(conn["endpoint"], "192.0.2.50:5555");

            let pair = call_dispatch(
                handle,
                &json!({
                    "op": "adb_wifi_pair",
                    "adb_path": adb_str,
                    "endpoint": "192.0.2.50:37099",
                    "code": "654-321"
                }),
            );
            assert_eq!(pair["ok"], true, "pair result: {pair}");

            let pair_qr = call_dispatch(
                handle,
                &json!({
                    "op": "adb_wifi_pair",
                    "adb_path": adb_str,
                    "endpoint": "192.0.2.50:37099",
                    "code": "0123456789abcdef",
                    "allow_qr_password": true
                }),
            );
            assert_eq!(pair_qr["ok"], true, "pair qr result: {pair_qr}");

            let pair_loop = call_dispatch(
                handle,
                &json!({
                    "op": "adb_wifi_pair",
                    "adb_path": adb_str,
                    "endpoint": "127.0.0.1:37099",
                    "code": "0123456789abcdef",
                    "allow_qr_password": true,
                    "reject_loopback": true
                }),
            );
            assert_eq!(pair_loop["ok"], false);
            assert_eq!(pair_loop["exit_code"], -1);

            let conn_loop = call_dispatch(
                handle,
                &json!({
                    "op": "adb_wifi_connect",
                    "adb_path": adb_str,
                    "endpoint": "localhost:5555",
                    "reject_loopback": true
                }),
            );
            assert_eq!(conn_loop["ok"], false);
            assert_eq!(conn_loop["exit_code"], -1);

            let submix_before = call_dispatch(
                handle,
                &json!({
                    "op": "adb_audio_submix_status",
                    "adb_path": adb_str,
                    "serial": "R3CRTEST01"
                }),
            );
            assert_eq!(submix_before["ok"], true);
            assert_eq!(submix_before["muted"], true);
            assert_eq!(submix_before["remote_submix_volume"], 0);

            let unmute = call_dispatch(
                handle,
                &json!({
                    "op": "adb_unmute_remote_submix",
                    "adb_path": adb_str,
                    "serial": "R3CRTEST01",
                    "settle_ms": 0
                }),
            );
            assert_eq!(unmute["ok"], true, "unmute result: {unmute}");
            assert_eq!(unmute["unmute_attempted"], true);
            assert_eq!(unmute["unmuted"], true);
            assert_eq!(unmute["remote_submix_volume"], 12);
            assert!(unmute["warning"].is_null());

            let tcpip = call_dispatch(
                handle,
                &json!({
                    "op": "adb_wifi_tcpip",
                    "adb_path": adb_str,
                    "serial": "R3CRTEST01",
                    "port": 5556
                }),
            );
            assert_eq!(tcpip["ok"], true);
            assert_eq!(tcpip["port"], 5556);

            let open = call_dispatch(
                handle,
                &json!({
                    "op": "adb_open_url",
                    "adb_path": adb_str,
                    "serial": "R3CRTEST01",
                    "url": "https://example.com/a?b=1&c='x'"
                }),
            );
            assert_eq!(open["ok"], true, "open url result: {open}");

            let log_text = fs::read_to_string(&argv_log).expect("read argv log");
            assert!(!log_text.contains("654321"), "pairing code leaked in argv: {log_text}");
            assert!(!log_text.contains("654-321"), "raw pairing code leaked in argv: {log_text}");
            assert!(!log_text.contains("0123456789abcdef"), "QR password leaked in argv: {log_text}");
            assert!(
                log_text.contains("'https://example.com/a?b=1&c='\\''x'\\'''"),
                "missing POSIX single-quote escaping: {log_text}"
            );

            spina_kernel_close(handle);
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn adb_unmute_remote_submix_cancel_between_dumpsys_and_keyevent_skips_keyevent() {
        use std::fs;
        use std::os::unix::fs::PermissionsExt;
        use std::sync::{Arc, Barrier};

        let dir = std::env::temp_dir().join(format!(
            "amirror_core_ops_cancel_submix_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("mkdir");
        let fake_adb = dir.join("fake-adb");
        let argv_log = dir.join("argv.log");
        let step1_exited = dir.join("step1_exited");
        let script = format!(
            r#"#!/bin/sh
printf '%s\n' "$*" >> "{log}"
while [ "$1" = "-H" ] || [ "$1" = "-P" ]; do
  shift 2
done
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "dumpsys" ] && [ "$5" = "audio" ]; then
  if [ -f "{dir}/unmuted" ]; then
    printf -- '- STREAM_MUSIC:\n   Muted: false\n   Min: 0\n   Max: 25\n   Current: 2 (speaker): 18, 8000 (remote_submix): 12\n'
  else
    printf -- '- STREAM_MUSIC:\n   Muted: true\n   Min: 0\n   Max: 25\n   Current: 2 (speaker): 18, 8000 (remote_submix): 0\n'
    touch "{step1}"
  fi
  exit 0
fi
if [ "$1" = "-s" ] && [ "$3" = "shell" ] && [ "$4" = "input" ] && [ "$5" = "keyevent" ] && [ "$6" = "164" ]; then
  touch "{dir}/unmuted"
  exit 0
fi
exit 1
"#,
            log = argv_log.display(),
            dir = dir.display(),
            step1 = step1_exited.display()
        );
        fs::write(&fake_adb, script).expect("write fake adb");
        let mut perms = fs::metadata(&fake_adb).expect("stat").permissions();
        perms.set_mode(0o755);
        fs::set_permissions(&fake_adb, perms).expect("chmod");
        let adb_str = fake_adb.to_string_lossy().to_string();

        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut open_buf = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        unsafe {
            assert_eq!(
                spina_kernel_open(ptr::null(), 0, &mut handle, &mut open_buf),
                OK
            );
            spina_buf_free(open_buf);

            // request_id == 0 must be rejected with ERR_INVALID_ARG.
            let bad_cancel = json!({ "op": "adb_cancel", "request_id": 0 })
                .to_string()
                .into_bytes();
            let mut out = SpinaBuf {
                ptr: ptr::null_mut(),
                len: 0,
                cap: 0,
            };
            assert_eq!(
                spina_kernel_dispatch(handle, bad_cancel.as_ptr(), bad_cancel.len(), &mut out),
                ERR_INVALID_ARG
            );
            spina_buf_free(out);

            let bad_unmute = json!({
                "op": "adb_unmute_remote_submix",
                "adb_path": adb_str,
                "serial": "R3CRCANCEL01",
                "request_id": 0
            })
            .to_string()
            .into_bytes();
            let mut out2 = SpinaBuf {
                ptr: ptr::null_mut(),
                len: 0,
                cap: 0,
            };
            assert_eq!(
                spina_kernel_dispatch(handle, bad_unmute.as_ptr(), bad_unmute.len(), &mut out2),
                ERR_INVALID_ARG
            );
            spina_buf_free(out2);

            // 1. Cancel strictly between Step 1 dumpsys returning Muted:true and Step 2 keyevent 164.
            let req_id: u64 = 7001;
            let after_step1 = Arc::new(Barrier::new(2));
            let after_cancel = Arc::new(Barrier::new(2));
            let b1 = Arc::clone(&after_step1);
            let b2 = Arc::clone(&after_cancel);
            let handle_addr = handle as usize;
            let step1_check = step1_exited.clone();

            let canceller = std::thread::spawn(move || {
                struct ReleaseOnDrop(Arc<Barrier>);
                impl Drop for ReleaseOnDrop {
                    fn drop(&mut self) {
                        self.0.wait();
                    }
                }
                b1.wait();
                let _release = ReleaseOnDrop(b2);
                assert!(
                    step1_check.exists(),
                    "Step 1 dumpsys must have exited cleanly before cancel fires"
                );
                let h_ptr = handle_addr as *mut SpinaKernelHandle;
                let res = call_dispatch(h_ptr, &json!({ "op": "adb_cancel", "request_id": req_id }));
                assert_eq!(res["ok"], true);
                assert_eq!(res["cancelled"], true);
            });

            AFTER_DUMPSYS_HOOK.with(|slot| {
                *slot.borrow_mut() = Some(Box::new(move || {
                    after_step1.wait();
                    after_cancel.wait();
                }));
            });

            let cancelled = call_dispatch(
                handle,
                &json!({
                    "op": "adb_unmute_remote_submix",
                    "adb_path": adb_str,
                    "serial": "R3CRCANCEL01",
                    "settle_ms": 0,
                    "request_id": req_id
                }),
            );
            canceller.join().expect("canceller join");

            assert_eq!(cancelled["ok"], false, "cancelled resp: {cancelled}");
            assert_eq!(cancelled["cancelled"], true);
            assert_eq!(cancelled["unmute_attempted"], false);
            assert_eq!(cancelled["unmuted"], false);
            let log_cancelled = fs::read_to_string(&argv_log).expect("read argv log");
            assert!(
                log_cancelled.contains("dumpsys audio"),
                "expected dumpsys audio in log: {log_cancelled}"
            );
            assert!(
                !log_cancelled.contains("input keyevent 164"),
                "keyevent 164 must NOT be sent after cancel: {log_cancelled}"
            );

            // 2. Control run without cancel still sends input keyevent 164 and unmutes.
            let _ = fs::remove_file(&argv_log);
            let control = call_dispatch(
                handle,
                &json!({
                    "op": "adb_unmute_remote_submix",
                    "adb_path": adb_str,
                    "serial": "R3CRCANCEL01",
                    "settle_ms": 0,
                    "request_id": req_id + 1
                }),
            );
            assert_eq!(control["ok"], true, "control resp: {control}");
            assert_eq!(control["unmute_attempted"], true);
            assert_eq!(control["unmuted"], true);
            assert_eq!(control["remote_submix_volume"], 12);
            let log_control = fs::read_to_string(&argv_log).expect("read control argv log");
            assert!(
                log_control.contains("input keyevent 164"),
                "control run must send keyevent 164: {log_control}"
            );

            spina_kernel_close(handle);
        }
        let _ = fs::remove_dir_all(&dir);
    }
}

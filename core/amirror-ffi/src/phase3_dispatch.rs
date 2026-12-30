//! Real Phase 3 JSON dispatch (`amirror-clipboard`, `amirror-files`, `amirror-notify`,
//! `launch_app` `#3731`, plus delegation to `phase3_cast_ops`).

use crate::{b64, SpinaKernelHandle, ERR_INVALID_ARG, ERR_PANIC};
use amirror_adb::{AdbClient, AdbRequest};
use amirror_clipboard::{
    api37_device_id, push_image_via_adb, validate_png_bytes, AndroidProviderTrust,
    ArbitrationVerdict, ClipboardArbitrator, ClipboardPrivacyPolicy, ClipboardSyncMode,
    UPLOAD_AUTHORITY, UPLOAD_PACKAGE, UPLOAD_PROVIDER,
};
use amirror_files::{
    can_commit_transfer, contained_shell_args, has_case_collision, list_entries_script,
    parse_entries, path_is_contained, valid_name, FileTransferWorker, PhoneFolder, PullJobSpec,
    PushJobSpec,
};
use amirror_notify::{
    notify_catalog_via_adb, notify_pause_via_adb, notify_poll_via_adb, notify_provider_trust,
    notify_recipient_via_adb, notify_reply_via_adb, should_poll, NotificationLease,
    NotificationPolicy, ReplyRecipient,
};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

fn arbitrator() -> &'static Mutex<ClipboardArbitrator> {
    static ARB: OnceLock<Mutex<ClipboardArbitrator>> = OnceLock::new();
    ARB.get_or_init(|| Mutex::new(ClipboardArbitrator::default()))
}

fn files_worker() -> Result<&'static FileTransferWorker, i32> {
    static WORKER: OnceLock<Result<FileTransferWorker, String>> = OnceLock::new();
    match WORKER.get_or_init(|| {
        let adb = Arc::new(AdbClient::new()?);
        FileTransferWorker::new(adb)
    }) {
        Ok(w) => Ok(w),
        Err(_) => Err(crate::media::ERR_IO),
    }
}

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn string_vec(raw: &Value, key: &str) -> Vec<String> {
    raw.get(key)
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(|v| v.as_str().map(ToString::to_string)).collect())
        .unwrap_or_default()
}

fn parse_folder(raw: &Value) -> Result<PhoneFolder, i32> {
    match raw.get("folder").and_then(Value::as_str) {
        None | Some("") => Ok(PhoneFolder::downloads()),
        Some(rel) => PhoneFolder::from_relative(rel).map_err(|_| ERR_INVALID_ARG),
    }
}

pub(crate) fn dispatch_phase3_op(
    h: &SpinaKernelHandle,
    op: &str,
    raw: &Value,
) -> Option<Result<Value, i32>> {
    if let Some(res) = crate::phase3_cast_ops::dispatch_cast_op(h.session_id, op, raw) {
        return Some(res);
    }
    let res = match op {
        "clip_privacy_check" => handle_clip_privacy_check(raw),
        "clip_arbitrate_incoming" => handle_clip_arbitrate(raw),
        "clip_suppress_echo" => handle_clip_suppress_echo(raw),
        "clip_api37_device_id" => handle_clip_api37(raw),
        "clip_image_validate" => handle_clip_image_validate(raw),
        "clip_provider_trust_cmd" => handle_clip_provider_trust_cmd(raw),
        "clip_push_image" => handle_clip_push_image(h, raw),
        "clip_set_session_privacy" => handle_clip_set_session_privacy(raw),
        "files_validate_commit" => handle_files_validate_commit(raw),
        "files_list" => handle_files_list(h, raw),
        "files_queue_pull" => handle_files_queue_pull(raw),
        "files_queue_push" => handle_files_queue_push(raw),
        "files_queue_status" => handle_files_queue_status(raw),
        "files_queue_cancel" => handle_files_queue_cancel(raw),
        "notify_policy_check" => handle_notify_policy_check(raw),
        "notify_reply_check" => handle_notify_reply_check(raw),
        "notify_provider_trust_cmd" => handle_notify_provider_trust_cmd(raw),
        "notify_catalog" => handle_notify_catalog(h, raw),
        "notify_poll" => handle_notify_poll(h, raw),
        "notify_pause" => handle_notify_pause(h, raw),
        "notify_recipient" => handle_notify_recipient(h, raw),
        "notify_reply" => handle_notify_reply(h, raw),
        "launch_app" => handle_launch_app(h, raw),
        _ => return None,
    };
    Some(res)
}

fn handle_clip_privacy_check(raw: &Value) -> Result<Value, i32> {
    let mode = if let Some(s) = raw.get("mode").and_then(Value::as_str) {
        ClipboardSyncMode::from_str_name(s)
    } else {
        ClipboardSyncMode::from_u64(raw.get("mode").and_then(Value::as_u64).unwrap_or(0))
    };
    let types = string_vec(raw, "types");
    let source_app = raw.get("source_app").and_then(Value::as_str);
    let locked = raw.get("is_screen_locked").and_then(Value::as_bool).unwrap_or(false);
    let sensitive = raw.get("is_sensitive").and_then(Value::as_bool).unwrap_or(false);
    let is_image = raw.get("is_image").and_then(Value::as_bool).unwrap_or(false);
    let allowed = ClipboardPrivacyPolicy::allow_read(mode, &types, source_app, locked, sensitive, is_image);
    Ok(json!({ "ok": true, "allowed": allowed }))
}

fn handle_clip_arbitrate(raw: &Value) -> Result<Value, i32> {
    let sha = raw.get("sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let device_id = raw.get("device_id").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let is_sensitive = raw.get("is_sensitive").and_then(Value::as_bool).unwrap_or(false);
    let ts = raw.get("now_ms").and_then(Value::as_u64).unwrap_or_else(now_ms);
    let mut arb = arbitrator().lock().map_err(|_| ERR_PANIC)?;
    let verdict = arb.arbitrate_incoming(sha, device_id, is_sensitive, ts);
    Ok(json!({
        "ok": true,
        "accept": verdict == ArbitrationVerdict::Accept,
        "verdict": verdict,
    }))
}

fn handle_clip_suppress_echo(raw: &Value) -> Result<Value, i32> {
    let sha = raw.get("sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let device_id = raw.get("device_id").and_then(Value::as_str);
    let duration_ms = raw.get("duration_ms").and_then(Value::as_u64).unwrap_or(3_000);
    let ts = raw.get("now_ms").and_then(Value::as_u64).unwrap_or_else(now_ms);
    let mut arb = arbitrator().lock().map_err(|_| ERR_PANIC)?;
    arb.suppress_echo(sha, device_id, duration_ms, ts);
    Ok(json!({ "ok": true }))
}

fn handle_clip_api37(raw: &Value) -> Result<Value, i32> {
    let req = raw.get("requested_device_id").and_then(Value::as_u64).unwrap_or(0);
    let is_37 = raw.get("is_api37_plus").and_then(Value::as_bool).unwrap_or(true);
    Ok(json!({ "ok": true, "device_id": api37_device_id(req, is_37) }))
}

/// Strictly decodes `png_b64` (NEVER fabricates a synthetic PNG header on missing/invalid input)
/// and validates real PNG structure, CRC-32, dimensions, and size against `UploadProvider.java`.
fn handle_clip_image_validate(raw: &Value) -> Result<Value, i32> {
    let b64_str = raw.get("png_b64").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let bytes = match b64::decode(b64_str) {
        Ok(b) => b,
        Err(e) => return Ok(json!({ "ok": false, "error": e })),
    };
    match validate_png_bytes(&bytes) {
        Ok(info) => Ok(json!({ "ok": true, "png": info })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_clip_provider_trust_cmd(raw: &Value) -> Result<Value, i32> {
    let pkg = raw.get("package").and_then(Value::as_str).unwrap_or(UPLOAD_PACKAGE);
    let auth = raw.get("authority").and_then(Value::as_str).unwrap_or(UPLOAD_AUTHORITY);
    let prov = raw.get("provider").and_then(Value::as_str).unwrap_or(UPLOAD_PROVIDER);
    let user = raw.get("user").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let digest = raw.get("digest").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let serial = raw.get("serial").and_then(Value::as_str);
    let operation = string_vec(raw, "operation");
    let trust = AndroidProviderTrust::new(pkg, auth, prov);
    match trust.command(user, digest, serial, &operation) {
        Ok(script) => Ok(json!({
            "ok": true,
            "script": script,
            "device_id": api37_device_id(0, true),
        })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_clip_push_image(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha256 = raw.get("apk_sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let png_b64 = raw.get("png_b64").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let png_bytes = match b64::decode(png_b64) {
        Ok(b) => b,
        Err(e) => return Ok(json!({ "ok": false, "error": e })),
    };
    match push_image_via_adb(&h.adb, Path::new(adb_path), port, serial, hw_serial, apk_sha256, &png_bytes) {
        Ok(receipt) => Ok(json!({ "ok": true, "receipt": receipt })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_clip_set_session_privacy(raw: &Value) -> Result<Value, i32> {
    let sid = raw.get("session_id").and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    let mode = if let Some(s) = raw.get("mode").and_then(Value::as_str) {
        ClipboardSyncMode::from_str_name(s) as u32
    } else {
        raw.get("mode").and_then(Value::as_u64).unwrap_or(0) as u32
    };
    let locked = u8::from(raw.get("is_screen_locked").and_then(Value::as_bool).unwrap_or(false));
    let rc = crate::media_input::amirror_session_set_clipboard_privacy(sid, mode, locked);
    Ok(json!({ "ok": rc == 0, "code": rc }))
}

fn handle_files_validate_commit(raw: &Value) -> Result<Value, i32> {
    let name = raw.get("name").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let existing = string_vec(raw, "existing_names");
    let resolved_under_root = raw.get("resolved_under_root").and_then(Value::as_bool).unwrap_or(false);
    let is_symlink = raw.get("is_symlink").and_then(Value::as_bool).unwrap_or(false);
    let has_traversal = raw.get("has_traversal").and_then(Value::as_bool).unwrap_or(false);
    let quit_locked = raw.get("quit_locked").and_then(Value::as_bool).unwrap_or(false);
    let name_ok = valid_name(name);
    let contained = path_is_contained(resolved_under_root, is_symlink, has_traversal, name_ok);
    let collision = has_case_collision(&existing, name);
    let allowed = can_commit_transfer(contained, collision, quit_locked);
    Ok(json!({
        "ok": true,
        "name_valid": name_ok,
        "contained": contained,
        "collision": collision,
        "allowed": allowed,
    }))
}

fn handle_files_list(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let folder = parse_folder(raw)?;
    let mut args = vec!["-s".to_string(), serial.to_string()];
    let shell = match contained_shell_args(&folder, list_entries_script()) {
        Ok(s) => s,
        Err(e) => return Ok(json!({ "ok": false, "error": e })),
    };
    args.extend(shell);
    let resp = h.adb.exec_blocking(&AdbRequest {
        adb_path: PathBuf::from(adb_path),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args,
        stdin_data: None,
        timeout: Duration::from_secs(20),
        max_output_bytes: 4 * 1024 * 1024,
    });
    if resp.status != Some(0) || resp.stdout_truncated {
        return Ok(json!({ "ok": false, "error": resp.combined_lossy() }));
    }
    let entries: Vec<Value> = parse_entries(&resp.stdout)
        .into_iter()
        .map(|(name, is_dir)| json!({ "name": name, "directory": is_dir }))
        .collect();
    Ok(json!({ "ok": true, "folder": folder.path(), "entries": entries }))
}

fn handle_files_queue_pull(raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let folder = parse_folder(raw)?;
    let remote_name = raw
        .get("remote_name")
        .or_else(|| raw.get("name"))
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let dest_path = raw.get("dest_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let case_sensitive = raw.get("case_sensitive_dest").and_then(Value::as_bool).unwrap_or(false);
    let worker = files_worker()?;
    match worker.enqueue_pull(PullJobSpec {
        adb_path: PathBuf::from(adb_path),
        port,
        serial: serial.to_string(),
        folder,
        remote_name: remote_name.to_string(),
        dest_path: PathBuf::from(dest_path),
        case_sensitive_dest: case_sensitive,
    }) {
        Ok(id) => Ok(json!({ "ok": true, "id": id, "quit_locked": worker.is_quit_locked() })),
        Err(e) => Ok(json!({ "ok": false, "error": e, "quit_locked": worker.is_quit_locked() })),
    }
}

fn handle_files_queue_push(raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let folder = parse_folder(raw)?;
    let local_path = raw.get("local_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let worker = files_worker()?;
    match worker.enqueue_push(PushJobSpec {
        adb_path: PathBuf::from(adb_path),
        port,
        serial: serial.to_string(),
        folder,
        local_path: PathBuf::from(local_path),
    }) {
        Ok(id) => Ok(json!({ "ok": true, "id": id, "quit_locked": worker.is_quit_locked() })),
        Err(e) => Ok(json!({ "ok": false, "error": e, "quit_locked": worker.is_quit_locked() })),
    }
}

fn handle_files_queue_status(raw: &Value) -> Result<Value, i32> {
    let worker = files_worker()?;
    if let Some(id) = raw.get("id").and_then(Value::as_str) {
        return Ok(json!({
            "ok": true,
            "quit_locked": worker.is_quit_locked(),
            "item": worker.status(id),
        }));
    }
    let (quit_locked, items) = worker.snapshot();
    Ok(json!({ "ok": true, "quit_locked": quit_locked, "items": items }))
}

fn handle_files_queue_cancel(raw: &Value) -> Result<Value, i32> {
    let id = raw.get("id").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let worker = files_worker()?;
    let cancelled = worker.cancel(id);
    Ok(json!({ "ok": true, "cancelled": cancelled, "quit_locked": worker.is_quit_locked() }))
}

fn handle_notify_policy_check(raw: &Value) -> Result<Value, i32> {
    let policy = NotificationPolicy {
        enabled: raw.get("enabled").and_then(Value::as_bool).unwrap_or(false),
        replies_enabled: raw.get("replies_enabled").and_then(Value::as_bool).unwrap_or(false),
        instance_id: raw.get("instance_id").and_then(Value::as_str).map(ToString::to_string),
        allowed_apps: string_vec(raw, "allowed_apps").into_iter().collect(),
    };
    let mirror_open = raw.get("mirror_window_open").and_then(Value::as_bool).unwrap_or(false);
    let adb_connected = raw.get("adb_connected").and_then(Value::as_bool).unwrap_or(false);
    let (Some(granted), Some(now)) = (
        raw.get("lease_granted_at_secs").and_then(Value::as_u64),
        raw.get("now_secs").and_then(Value::as_u64),
    ) else {
        return Ok(json!({ "ok": true, "should_poll": false }));
    };
    let lease = NotificationLease { granted_at_secs: granted };
    Ok(json!({
        "ok": true,
        "should_poll": should_poll(&policy, mirror_open, adb_connected, &lease, now),
    }))
}

fn handle_notify_reply_check(raw: &Value) -> Result<Value, i32> {
    let replies_enabled = raw.get("replies_enabled").and_then(Value::as_bool).unwrap_or(false);
    let app = raw.get("app").and_then(Value::as_str).unwrap_or("");
    let title = raw.get("title").and_then(Value::as_str).unwrap_or("");
    let text = raw.get("text").and_then(Value::as_str).unwrap_or("");
    let (Some(issued), Some(now)) = (
        raw.get("token_issued_at_secs").and_then(Value::as_u64),
        raw.get("now_secs").and_then(Value::as_u64),
    ) else {
        return Ok(json!({ "ok": true, "allowed": false }));
    };
    let rec = ReplyRecipient {
        app: app.to_string(),
        title: title.to_string(),
        token_issued_at_secs: issued,
    };
    Ok(json!({ "ok": true, "allowed": rec.can_reply(replies_enabled, text, now) }))
}

fn handle_notify_provider_trust_cmd(raw: &Value) -> Result<Value, i32> {
    let user = raw.get("user").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let digest = raw.get("digest").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let serial = raw.get("serial").and_then(Value::as_str);
    let operation = string_vec(raw, "operation");
    match notify_provider_trust().command(user, digest, serial, &operation) {
        Ok(script) => Ok(json!({ "ok": true, "script": script })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_catalog(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw.get("apk_sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    match notify_catalog_via_adb(&h.adb, Path::new(adb_path), port, serial, hw_serial, apk_sha) {
        Ok(cat) => Ok(json!({ "ok": true, "catalog": cat })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_poll(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw.get("apk_sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let instance = raw.get("instance").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let session = raw.get("session").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let policy = NotificationPolicy {
        enabled: raw.get("enabled").and_then(Value::as_bool).unwrap_or(false),
        replies_enabled: raw.get("replies_enabled").and_then(Value::as_bool).unwrap_or(false),
        instance_id: Some(instance.to_string()),
        allowed_apps: string_vec(raw, "allowed_apps").into_iter().collect(),
    };
    let mirror_open = raw.get("mirror_window_open").and_then(Value::as_bool).unwrap_or(true);
    let adb_connected = raw.get("adb_connected").and_then(Value::as_bool).unwrap_or(false);
    let (Some(granted), Some(now)) = (
        raw.get("lease_granted_at_secs").and_then(Value::as_u64),
        raw.get("now_secs").and_then(Value::as_u64),
    ) else {
        return Ok(json!({ "ok": false, "error": "missing lease timestamp" }));
    };
    let lease = NotificationLease { granted_at_secs: granted };
    match notify_poll_via_adb(
        &h.adb, Path::new(adb_path), port, serial, hw_serial, apk_sha, instance, session,
        &policy, mirror_open, adb_connected, &lease, now,
    ) {
        Ok(resp) => Ok(json!({ "ok": true, "poll": resp })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_pause(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw.get("apk_sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let instance = raw.get("instance").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let session = raw.get("session").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    match notify_pause_via_adb(&h.adb, Path::new(adb_path), port, serial, hw_serial, apk_sha, instance, session) {
        Ok(()) => Ok(json!({ "ok": true })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_recipient(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw.get("apk_sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let instance = raw.get("instance").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let session = raw.get("session").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let token = raw.get("token").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    match notify_recipient_via_adb(
        &h.adb, Path::new(adb_path), port, serial, hw_serial, apk_sha, instance, session, token,
    ) {
        Ok(rec) => Ok(json!({ "ok": true, "recipient": rec })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_reply(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw.get("apk_sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let instance = raw.get("instance").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let session = raw.get("session").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let token = raw.get("token").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let text = raw.get("text").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let replies = raw.get("replies_enabled").and_then(Value::as_bool).unwrap_or(false);
    let app = raw.get("app").and_then(Value::as_str).unwrap_or("");
    let title = raw.get("title").and_then(Value::as_str).unwrap_or("");
    let (Some(issued), Some(now)) = (
        raw.get("token_issued_at_secs").and_then(Value::as_u64),
        raw.get("now_secs").and_then(Value::as_u64),
    ) else {
        return Ok(json!({ "ok": false, "error": "missing reply timestamp" }));
    };
    let recipient = ReplyRecipient {
        app: app.to_string(),
        title: title.to_string(),
        token_issued_at_secs: issued,
    };
    match notify_reply_via_adb(
        &h.adb, Path::new(adb_path), port, serial, hw_serial, apk_sha, instance, session, token,
        &recipient, replies, now, text,
    ) {
        Ok(status) => Ok(json!({ "ok": true, "status": status })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_launch_app(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw.get("adb_path").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw.get("serial").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let package = raw.get("package").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let display_id = raw.get("display_id").and_then(Value::as_u64).unwrap_or(0) as u32;
    match crate::app_launch::launch_android_app(
        &h.adb,
        Path::new(adb_path),
        port,
        serial,
        package,
        display_id,
    ) {
        Ok(receipt) => Ok(json!({ "ok": true, "receipt": receipt })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clip_image_validate_rejects_bad_base64_and_truncated_png() {
        let bad = handle_clip_image_validate(&json!({ "png_b64": "!!!!" })).unwrap();
        assert_eq!(bad["ok"], false);
        let trunc = handle_clip_image_validate(&json!({ "png_b64": b64::encode(b"\x89PNG\r\n\x1a\n\x00\x00") })).unwrap();
        assert_eq!(trunc["ok"], false);
        assert!(handle_clip_image_validate(&json!({})).is_err());
    }

    #[test]
    fn cast_loopback_rejected_and_trust_seed_forget_roundtrip() {
        let bad = crate::phase3_cast_ops::dispatch_cast_op(
            1,
            "cast_start_listener",
            &json!({ "advertise_ip": "127.0.0.1" }),
        )
        .unwrap()
        .unwrap();
        assert_eq!(bad["ok"], false);

        let seeded = crate::phase3_cast_ops::dispatch_cast_op(
            1,
            "cast_trust_seed",
            &json!({ "bindings": [[" dev-p3 ", "SER-P3"]] }),
        )
        .unwrap()
        .unwrap();
        assert_eq!(seeded["ok"], true);
        let hijack = crate::phase3_cast_ops::dispatch_cast_op(
            1,
            "cast_trust_validate",
            &json!({ "device_id": "other-dev", "expected_target": "SER-P3" }),
        )
        .unwrap()
        .unwrap();
        assert_eq!(hijack["ok"], false);
        let forgot = crate::phase3_cast_ops::dispatch_cast_op(
            1,
            "cast_trust_forget",
            &json!({ "device_id": "  dev-p3 " }),
        )
        .unwrap()
        .unwrap();
        assert_eq!(forgot["removed"], true);
        let now_ok = crate::phase3_cast_ops::dispatch_cast_op(
            1,
            "cast_trust_validate",
            &json!({ "device_id": "other-dev", "expected_target": "SER-P3" }),
        )
        .unwrap()
        .unwrap();
        assert_eq!(now_ok["ok"], true);

        let _ = crate::phase3_cast_ops::dispatch_cast_op(
            1,
            "cast_handoff_step",
            &json!({ "session_key": "t1", "adb_ready": false, "helper_live": true, "event": "helper_connected" }),
        );
        let _ = crate::phase3_cast_ops::dispatch_cast_op(
            1,
            "cast_handoff_step",
            &json!({ "session_key": "t1", "adb_ready": false, "helper_live": true, "event": "adb_begin_probe" }),
        );
        let stay = crate::phase3_cast_ops::dispatch_cast_op(
            1,
            "cast_handoff_step",
            &json!({ "session_key": "t1", "adb_ready": false, "helper_live": true, "event": "adb_first_frame" }),
        )
        .unwrap()
        .unwrap();
        assert_eq!(stay["next_owner"], 3);
        assert_eq!(stay["keep_helper_live"], true);
        assert_eq!(stay["reset_modifiers"], false);

        // Missing notification timestamps MUST fail closed (never treated as fresh age=0).
        let np = handle_notify_policy_check(&json!({ "enabled": true, "adb_connected": true })).unwrap();
        assert_eq!(np["should_poll"], false);
        let nr = handle_notify_reply_check(&json!({ "replies_enabled": true, "app": "com.x", "title": "A", "text": "hi" })).unwrap();
        assert_eq!(nr["allowed"], false);
    }
}

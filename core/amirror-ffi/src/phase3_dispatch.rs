//! Real Phase 3 JSON dispatch routed strictly to per-handle coordinators
//! (`ClipboardCoordinator`, `FilesCoordinator`, `NotifyCoordinator`, plus `phase3_cast_ops`).
//! Zero global `OnceLock` singletons remain in this module.

use crate::{b64, SpinaKernelHandle, ERR_INVALID_ARG, ERR_PANIC};
use amirror_clipboard::{
    api37_device_id, validate_png_bytes, AndroidProviderTrust, ArbitrationVerdict,
    ClipboardPrivacyPolicy, ClipboardSyncMode, UPLOAD_AUTHORITY, UPLOAD_PACKAGE, UPLOAD_PROVIDER,
};
use amirror_core::{ClipboardCapability, HostClipboardChangeRequest, NotifyPollingConfig};
use amirror_files::{
    can_commit_transfer, has_case_collision, path_is_contained, valid_name, PhoneFolder,
    PullJobSpec, PushJobSpec,
};
use amirror_notify::{
    notify_catalog_via_adb, notify_pause_via_adb, notify_poll_via_adb, notify_provider_trust,
    notify_recipient_via_adb, should_poll, NotificationLease, NotificationPolicy, ReplyRecipient,
};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::path::{Path, PathBuf};

fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn string_vec(raw: &Value, key: &str) -> Vec<String> {
    raw.get(key)
        .and_then(Value::as_array)
        .map(|a| {
            a.iter()
                .filter_map(|v| v.as_str().map(ToString::to_string))
                .collect()
        })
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
    if let Some(res) = crate::phase3_cast_ops::dispatch_cast_op(h, op, raw) {
        return Some(res);
    }
    let res = match op {
        "clip_privacy_check" => handle_clip_privacy_check(raw),
        "clip_arbitrate_incoming" => handle_clip_arbitrate(h, raw),
        "clip_suppress_echo" => handle_clip_suppress_echo(h, raw),
        "clip_api37_device_id" => handle_clip_api37(raw),
        "clip_image_validate" => handle_clip_image_validate(raw),
        "clip_provider_trust_cmd" => handle_clip_provider_trust_cmd(raw),
        "clip_push_image" => handle_clip_push_image(h, raw),
        "clip_set_session_privacy" => handle_clip_set_session_privacy(raw),
        "clipboard_set_capability" => handle_clipboard_set_capability(h, raw),
        "clipboard_host_changed" => handle_clipboard_host_changed(h, raw),
        "files_validate_commit" => handle_files_validate_commit(raw),
        "files_list" => handle_files_list(h, raw),
        "files_queue_pull" => handle_files_queue_pull(h, raw),
        "files_queue_push" => handle_files_queue_push(h, raw),
        "files_queue_status" => handle_files_queue_status(h, raw),
        "files_queue_cancel" => handle_files_queue_cancel(h, raw),
        "files_drop" => handle_files_drop(h, raw),
        "display_capture_png" => handle_display_capture_png(h, raw),
        "apps_refresh" => handle_apps_refresh(h, raw),
        "apps_toggle_favorite" => handle_apps_toggle_favorite(h, raw),
        "notify_policy_check" => handle_notify_policy_check(raw),
        "notify_reply_check" => handle_notify_reply_check(raw),
        "notify_provider_trust_cmd" => handle_notify_provider_trust_cmd(raw),
        "notify_catalog" => handle_notify_catalog(h, raw),
        "notify_poll" => handle_notify_poll(h, raw),
        "notify_pause" => handle_notify_pause(h, raw),
        "notify_recipient" => handle_notify_recipient(h, raw),
        "notify_reply" => handle_notify_reply(h, raw),
        "notify_start_polling" => handle_notify_start_polling(h, raw),
        "notify_stop_polling" => handle_notify_stop_polling(h, raw),
        "launch_app" => handle_launch_app(h, raw),
        _ => return None,
    };
    Some(res)
}

fn parse_sync_mode(raw: &Value, key: &str) -> ClipboardSyncMode {
    if let Some(s) = raw.get(key).and_then(Value::as_str) {
        ClipboardSyncMode::from_str_name(s)
    } else {
        ClipboardSyncMode::from_u64(raw.get(key).and_then(Value::as_u64).unwrap_or(0))
    }
}

fn handle_clip_privacy_check(raw: &Value) -> Result<Value, i32> {
    let mode = parse_sync_mode(raw, "mode");
    let types = string_vec(raw, "types");
    let source_app = raw.get("source_app").and_then(Value::as_str);
    let locked = raw
        .get("is_screen_locked")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let sensitive = raw
        .get("is_sensitive")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let is_image = raw.get("is_image").and_then(Value::as_bool).unwrap_or(false);
    let allowed = ClipboardPrivacyPolicy::allow_read(
        mode,
        &types,
        source_app,
        locked,
        sensitive,
        is_image,
    );
    Ok(json!({ "ok": true, "allowed": allowed }))
}

fn handle_clip_arbitrate(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let sha = raw.get("sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let device_id = raw
        .get("device_id")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let is_sensitive = raw
        .get("is_sensitive")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let ts = raw.get("now_ms").and_then(Value::as_u64).unwrap_or_else(now_ms);
    let verdict = h
        .controller
        .clipboard()
        .arbitrate_incoming(sha, device_id, is_sensitive, ts)
        .map_err(|_| ERR_PANIC)?;
    Ok(json!({
        "ok": true,
        "accept": verdict == ArbitrationVerdict::Accept,
        "verdict": verdict,
    }))
}

fn handle_clip_suppress_echo(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let sha = raw.get("sha256").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let device_id = raw.get("device_id").and_then(Value::as_str);
    let duration_ms = raw
        .get("duration_ms")
        .and_then(Value::as_u64)
        .unwrap_or(3_000);
    let ts = raw.get("now_ms").and_then(Value::as_u64).unwrap_or_else(now_ms);
    h.controller
        .clipboard()
        .suppress_echo(sha, device_id, duration_ms, ts)
        .map_err(|_| ERR_PANIC)?;
    Ok(json!({ "ok": true }))
}

fn handle_clip_api37(raw: &Value) -> Result<Value, i32> {
    let req = raw
        .get("requested_device_id")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let is_37 = raw
        .get("is_api37_plus")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    Ok(json!({ "ok": true, "device_id": api37_device_id(req, is_37) }))
}

fn handle_clip_image_validate(raw: &Value) -> Result<Value, i32> {
    let b64_str = raw
        .get("png_b64")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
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
    let pkg = raw
        .get("package")
        .and_then(Value::as_str)
        .unwrap_or(UPLOAD_PACKAGE);
    let auth = raw
        .get("authority")
        .and_then(Value::as_str)
        .unwrap_or(UPLOAD_AUTHORITY);
    let prov = raw
        .get("provider")
        .and_then(Value::as_str)
        .unwrap_or(UPLOAD_PROVIDER);
    let user = raw.get("user").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let digest = raw
        .get("digest")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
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
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha256 = raw
        .get("apk_sha256")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let png_b64 = raw
        .get("png_b64")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let png_bytes = match b64::decode(png_b64) {
        Ok(b) => b,
        Err(e) => return Ok(json!({ "ok": false, "error": e })),
    };
    match h.controller.clipboard().push_image(
        Path::new(adb_path),
        port,
        serial,
        hw_serial,
        apk_sha256,
        &png_bytes,
    ) {
        Ok(receipt) => Ok(json!({ "ok": true, "receipt": receipt })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_clip_set_session_privacy(raw: &Value) -> Result<Value, i32> {
    let sid = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    let mode = parse_sync_mode(raw, "mode") as u32;
    let locked = u8::from(
        raw.get("is_screen_locked")
            .and_then(Value::as_bool)
            .unwrap_or(false),
    );
    let rc = crate::media_input::amirror_session_set_clipboard_privacy(sid, mode, locked);
    Ok(json!({ "ok": rc == 0, "code": rc }))
}

fn handle_clipboard_set_capability(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let cap_str = raw
        .get("capability")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let cap = ClipboardCapability::from_str_name(cap_str);
    let serial = raw.get("serial").and_then(Value::as_str);
    let mode = raw.get("sync_mode").map(|_| parse_sync_mode(raw, "sync_mode"));
    let focused = raw.get("window_focused").and_then(Value::as_bool);
    let locked = raw.get("is_screen_locked").and_then(Value::as_bool);
    let (next_cap, next_mode, next_focused, next_locked) = h
        .controller
        .clipboard()
        .set_capability_for_serial(serial, cap, mode, focused, locked);
    let mode_name = match next_mode {
        ClipboardSyncMode::Off => "off",
        ClipboardSyncMode::TextOnly => "textOnly",
        ClipboardSyncMode::TextAndImages => "textAndImages",
    };
    Ok(json!({
        "ok": true,
        "capability": next_cap.as_str(),
        "sync_mode": mode_name,
        "window_focused": next_focused,
        "is_screen_locked": next_locked,
    }))
}

fn handle_clipboard_host_changed(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let text = raw.get("text").and_then(Value::as_str).map(ToString::to_string);
    let png_bytes = match raw.get("png_b64").and_then(Value::as_str) {
        Some(s) => match b64::decode(s) {
            Ok(bytes) => Some(bytes),
            Err(e) => {
                return Ok(json!({
                    "ok": false,
                    "allowed": false,
                    "forwarded": false,
                    "reason_i18n_key": "clipboard.error.invalid_png",
                    "error": e,
                }));
            }
        },
        None => None,
    };
    let req = HostClipboardChangeRequest {
        text,
        png_bytes,
        types: string_vec(raw, "types"),
        source_app: raw.get("source_app").and_then(Value::as_str).map(ToString::to_string),
        is_screen_locked: raw.get("is_screen_locked").and_then(Value::as_bool),
        is_sensitive: raw.get("is_sensitive").and_then(Value::as_bool).unwrap_or(false),
        window_focused: raw.get("window_focused").and_then(Value::as_bool),
        sync_mode: raw.get("sync_mode").map(|_| parse_sync_mode(raw, "sync_mode")),
        manual_trigger: raw.get("manual_trigger").and_then(Value::as_bool).unwrap_or(false),
        serial: raw.get("serial").and_then(Value::as_str).map(ToString::to_string),
        hw_serial: raw.get("hw_serial").and_then(Value::as_str).map(ToString::to_string),
        adb_path: raw.get("adb_path").and_then(Value::as_str).map(PathBuf::from),
        port: raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16,
        apk_sha256: raw.get("apk_sha256").and_then(Value::as_str).map(ToString::to_string),
        apk_path: raw.get("apk_path").and_then(Value::as_str).map(PathBuf::from),
        expected_gen: raw.get("expected_gen").and_then(Value::as_u64),
        now_ms: raw.get("now_ms").and_then(Value::as_u64).unwrap_or_else(now_ms),
    };
    let res = h.controller.clipboard().host_clipboard_changed(req);
    Ok(json!({
        "ok": res.ok,
        "allowed": res.allowed,
        "forwarded": res.forwarded,
        "reason_i18n_key": res.reason_i18n_key,
        "error": res.error,
    }))
}

fn handle_files_validate_commit(raw: &Value) -> Result<Value, i32> {
    let name = raw.get("name").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let existing = string_vec(raw, "existing_names");
    let resolved_under_root = raw
        .get("resolved_under_root")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let is_symlink = raw
        .get("is_symlink")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let has_traversal = raw
        .get("has_traversal")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let quit_locked = raw
        .get("quit_locked")
        .and_then(Value::as_bool)
        .unwrap_or(false);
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
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let folder = parse_folder(raw)?;
    match h
        .controller
        .files()
        .list_entries(Path::new(adb_path), port, serial, &folder)
    {
        Ok(entries) => Ok(json!({ "ok": true, "folder": folder.path(), "entries": entries })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_files_queue_pull(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let folder = parse_folder(raw)?;
    let remote_name = raw
        .get("remote_name")
        .or_else(|| raw.get("name"))
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let dest_path = raw
        .get("dest_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let case_sensitive = raw
        .get("case_sensitive_dest")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    match h.controller.files().queue_pull_with_rev(PullJobSpec {
        adb_path: PathBuf::from(adb_path),
        port,
        serial: serial.to_string(),
        folder,
        remote_name: remote_name.to_string(),
        dest_path: PathBuf::from(dest_path),
        case_sensitive_dest: case_sensitive,
    }) {
        Ok((id, queue_rev, quit_locked)) => Ok(json!({
            "ok": true,
            "id": id,
            "quit_locked": quit_locked,
            "queue_rev": queue_rev,
        })),
        Err(e) => {
            let (queue_rev, quit_locked) = h.controller.files().quit_locked_with_rev();
            Ok(json!({
                "ok": false,
                "error": e,
                "quit_locked": quit_locked,
                "queue_rev": queue_rev,
            }))
        }
    }
}

fn handle_files_queue_push(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let folder = parse_folder(raw)?;
    let local_path = raw
        .get("local_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    match h.controller.files().queue_push_with_rev(PushJobSpec {
        adb_path: PathBuf::from(adb_path),
        port,
        serial: serial.to_string(),
        folder,
        local_path: PathBuf::from(local_path),
    }) {
        Ok((id, queue_rev, quit_locked)) => Ok(json!({
            "ok": true,
            "id": id,
            "quit_locked": quit_locked,
            "queue_rev": queue_rev,
        })),
        Err(e) => {
            let (queue_rev, quit_locked) = h.controller.files().quit_locked_with_rev();
            Ok(json!({
                "ok": false,
                "error": e,
                "quit_locked": quit_locked,
                "queue_rev": queue_rev,
            }))
        }
    }
}

fn handle_files_queue_status(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    if let Some(id) = raw.get("id").and_then(Value::as_str) {
        let (queue_rev, quit_locked, item) = h.controller.files().queue_status_item_with_rev(id);
        return Ok(json!({
            "ok": true,
            "quit_locked": quit_locked,
            "queue_rev": queue_rev,
            "item": item,
        }));
    }
    let (queue_rev, quit_locked, items) = h.controller.files().queue_status_with_rev();
    Ok(json!({
        "ok": true,
        "quit_locked": quit_locked,
        "queue_rev": queue_rev,
        "items": items,
    }))
}

fn handle_files_queue_cancel(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let id = raw.get("id").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let (cancelled, queue_rev, quit_locked) = h.controller.files().queue_cancel_with_rev(id);
    Ok(json!({
        "ok": true,
        "cancelled": cancelled,
        "quit_locked": quit_locked,
        "queue_rev": queue_rev,
    }))
}

fn handle_files_drop(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let paths = string_vec(raw, "paths");
    let install_apks = raw
        .get("install_apks")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let preserve_dotfiles = raw
        .get("preserve_dotfiles")
        .and_then(Value::as_bool)
        .unwrap_or(!install_apks);
    match h.controller.files().drop_files_with_options(
        Path::new(adb_path),
        port,
        serial,
        &paths,
        install_apks,
        preserve_dotfiles,
    ) {
        Ok(outcome) => serde_json::to_value(outcome).map_err(|_| ERR_PANIC),
        Err(e) => Ok(json!({
            "ok": false,
            "succeeded": 0,
            "failed": paths.len() as u64,
            "skipped": 0,
            "results": [],
            "status_i18n_key": "files.drop.failed",
            "error": e,
        })),
    }
}

fn handle_display_capture_png(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let logical_display_id = raw
        .get("logical_display_id")
        .and_then(Value::as_u64)
        .unwrap_or(0) as u32;
    match h.controller.files().capture_display_png(
        Path::new(adb_path),
        port,
        serial,
        logical_display_id,
    ) {
        Ok(cap) => Ok(json!({
            "ok": true,
            "png_b64": b64::encode(&cap.png_bytes),
            "byte_len": cap.png_bytes.len() as u64,
            "physical_display_id": cap.physical_display_id,
        })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_apps_refresh(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let device_key = raw
        .get("device_key")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(serial);
    // Canonical lock order: hub -> files.inner (emit hooks only after dropping hub).
    let refresh_gen = h.controller.files().begin_apps_refresh(device_key);
    let discovered = match h
        .controller
        .files()
        .discover_launchable_apps(Path::new(adb_path), port, serial)
    {
        Ok(apps) => apps,
        Err(e) => {
            let (favs, cleared) = {
                let hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
                let favs = hub
                    .profiles
                    .get_global_prefs()
                    .app_favorites
                    .get(device_key)
                    .cloned()
                    .unwrap_or_default();
                let cleared = h
                    .controller
                    .files()
                    .clear_apps_for_failed_refresh_no_emit(device_key, refresh_gen, &favs);
                (favs, cleared)
            };
            if cleared.is_some() {
                h.controller.files().emit_apps_dirty();
            }
            return Ok(json!({
                "ok": false,
                "device_key": device_key,
                "apps": [],
                "favorite_ids": favs,
                "stale": cleared.is_none(),
                "error": e,
            }));
        }
    };
    let slice_opt = {
        let hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
        let favs = hub
            .profiles
            .get_global_prefs()
            .app_favorites
            .get(device_key)
            .cloned()
            .unwrap_or_default();
        h.controller
            .files()
            .commit_apps_for_refresh_no_emit(device_key, refresh_gen, discovered, &favs)
    };
    let Some(slice) = slice_opt else {
        return Ok(json!({
            "ok": false,
            "stale": true,
            "device_key": device_key,
            "apps": [],
            "favorite_ids": [],
        }));
    };
    h.controller.files().emit_apps_dirty();
    Ok(json!({
        "ok": true,
        "device_key": device_key,
        "apps": slice.apps,
        "favorite_ids": slice.favorite_ids,
    }))
}

fn handle_apps_toggle_favorite(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let device_key = raw
        .get("device_key")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(ERR_INVALID_ARG)?;
    let package = raw
        .get("package")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(ERR_INVALID_ARG)?;
    let (now_fav, fav_ids, slice) = {
        let mut hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
        let mut global = hub.profiles.get_global_prefs();
        let entry = global
            .app_favorites
            .entry(device_key.to_string())
            .or_default();
        let now_fav = if let Some(pos) = entry.iter().position(|id| id == package) {
            entry.remove(pos);
            false
        } else {
            entry.push(package.to_string());
            true
        };
        let fav_ids = entry.clone();
        if fav_ids.is_empty() {
            global.app_favorites.remove(device_key);
        }
        if let Err(err) = hub.profiles.update_atomic(Some(global), None) {
            return Ok(json!({
                "ok": false,
                "device_key": device_key,
                "favorite": !now_fav,
                "favorite_ids": [],
                "apps": [],
                "error": err,
            }));
        }
        // Canonical lock order: hold hub while updating files.inner, emit strictly outside.
        let slice = h
            .controller
            .files()
            .apply_favorites_update_no_emit(device_key, fav_ids.clone());
        (now_fav, fav_ids, slice)
    };
    if slice.is_some() {
        h.controller.files().emit_apps_dirty();
    }
    h.bump_state(amirror_core::protocol::DIRTY_PREFS);
    Ok(json!({
        "ok": true,
        "device_key": device_key,
        "favorite": now_fav,
        "favorite_ids": fav_ids,
        "apps_matched": slice.is_some(),
        "apps": slice.map(|s| s.apps).unwrap_or_default(),
    }))
}

fn handle_notify_policy_check(raw: &Value) -> Result<Value, i32> {
    let policy = NotificationPolicy {
        enabled: raw.get("enabled").and_then(Value::as_bool).unwrap_or(false),
        replies_enabled: raw
            .get("replies_enabled")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        instance_id: raw
            .get("instance_id")
            .and_then(Value::as_str)
            .map(ToString::to_string),
        allowed_apps: string_vec(raw, "allowed_apps").into_iter().collect(),
    };
    let mirror_open = raw
        .get("mirror_window_open")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let adb_connected = raw
        .get("adb_connected")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let (Some(granted), Some(now)) = (
        raw.get("lease_granted_at_secs").and_then(Value::as_u64),
        raw.get("now_secs").and_then(Value::as_u64),
    ) else {
        return Ok(json!({ "ok": true, "should_poll": false }));
    };
    let lease = NotificationLease {
        granted_at_secs: granted,
    };
    Ok(json!({
        "ok": true,
        "should_poll": should_poll(&policy, mirror_open, adb_connected, &lease, now),
    }))
}

fn handle_notify_reply_check(raw: &Value) -> Result<Value, i32> {
    let replies_enabled = raw
        .get("replies_enabled")
        .and_then(Value::as_bool)
        .unwrap_or(false);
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
    let digest = raw
        .get("digest")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let serial = raw.get("serial").and_then(Value::as_str);
    let operation = string_vec(raw, "operation");
    match notify_provider_trust().command(user, digest, serial, &operation) {
        Ok(script) => Ok(json!({ "ok": true, "script": script })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_catalog(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw
        .get("apk_sha256")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    match notify_catalog_via_adb(&h.adb, Path::new(adb_path), port, serial, hw_serial, apk_sha) {
        Ok(cat) => Ok(json!({ "ok": true, "catalog": cat })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_poll(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw
        .get("apk_sha256")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let instance = raw
        .get("instance")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let session = raw
        .get("session")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let policy = NotificationPolicy {
        enabled: raw.get("enabled").and_then(Value::as_bool).unwrap_or(false),
        replies_enabled: raw
            .get("replies_enabled")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        instance_id: Some(instance.to_string()),
        allowed_apps: string_vec(raw, "allowed_apps").into_iter().collect(),
    };
    let mirror_open = raw
        .get("mirror_window_open")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let adb_connected = raw
        .get("adb_connected")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let (Some(granted), Some(now)) = (
        raw.get("lease_granted_at_secs").and_then(Value::as_u64),
        raw.get("now_secs").and_then(Value::as_u64),
    ) else {
        return Ok(json!({ "ok": false, "error": "missing lease timestamp" }));
    };
    let lease = NotificationLease {
        granted_at_secs: granted,
    };
    match notify_poll_via_adb(
        &h.adb,
        Path::new(adb_path),
        port,
        serial,
        hw_serial,
        apk_sha,
        instance,
        session,
        &policy,
        mirror_open,
        adb_connected,
        &lease,
        now,
    ) {
        Ok(resp) => Ok(json!({ "ok": true, "poll": resp })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_pause(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw
        .get("apk_sha256")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let instance = raw
        .get("instance")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let session = raw
        .get("session")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    match notify_pause_via_adb(
        &h.adb,
        Path::new(adb_path),
        port,
        serial,
        hw_serial,
        apk_sha,
        instance,
        session,
    ) {
        Ok(()) => Ok(json!({ "ok": true })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_recipient(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
    let apk_sha = raw
        .get("apk_sha256")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let instance = raw
        .get("instance")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let session = raw
        .get("session")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let token = raw
        .get("token")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    match notify_recipient_via_adb(
        &h.adb,
        Path::new(adb_path),
        port,
        serial,
        hw_serial,
        apk_sha,
        instance,
        session,
        token,
    ) {
        Ok(rec) => Ok(json!({ "ok": true, "recipient": rec })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_reply(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let token = raw
        .get("token")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let text = raw.get("text").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let replies = raw
        .get("replies_enabled")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let now = raw
        .get("now_secs")
        .and_then(Value::as_u64)
        .unwrap_or_else(|| {
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0)
        });
    if raw.get("instance").and_then(Value::as_str).is_some() {
        let serial = raw
            .get("serial")
            .and_then(Value::as_str)
            .ok_or(ERR_INVALID_ARG)?;
        let hw_serial = raw.get("hw_serial").and_then(Value::as_str);
        let apk_sha = raw
            .get("apk_sha256")
            .and_then(Value::as_str)
            .ok_or(ERR_INVALID_ARG)?;
        let instance = raw
            .get("instance")
            .and_then(Value::as_str)
            .ok_or(ERR_INVALID_ARG)?;
        let session = raw
            .get("session")
            .and_then(Value::as_str)
            .ok_or(ERR_INVALID_ARG)?;
        let app = raw.get("app").and_then(Value::as_str).unwrap_or("");
        let title = raw.get("title").and_then(Value::as_str).unwrap_or("");
        let Some(issued) = raw.get("token_issued_at_secs").and_then(Value::as_u64) else {
            return Ok(json!({ "ok": false, "error": "missing reply timestamp" }));
        };
        let recipient = ReplyRecipient {
            app: app.to_string(),
            title: title.to_string(),
            token_issued_at_secs: issued,
        };
        return match amirror_notify::notify_reply_via_adb(
            &h.adb,
            Path::new(adb_path),
            port,
            serial,
            hw_serial,
            apk_sha,
            instance,
            session,
            token,
            &recipient,
            replies,
            now,
            text,
        ) {
            Ok(status) => Ok(json!({ "ok": true, "status": status })),
            Err(e) => Ok(json!({ "ok": false, "error": e })),
        };
    }
    match h
        .controller
        .notify()
        .submit_reply(Path::new(adb_path), port, token, text, replies, now)
    {
        Ok(status) => Ok(json!({ "ok": true, "status": status })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_notify_start_polling(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let hw_serial = raw
        .get("hw_serial")
        .and_then(Value::as_str)
        .map(ToString::to_string);
    let apk_sha256 = raw
        .get("apk_sha256")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let enabled = raw.get("enabled").and_then(Value::as_bool).unwrap_or(true);
    let replies_enabled = raw
        .get("replies_enabled")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let mirror_window_open = raw
        .get("mirror_window_open")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let allowed_apps: BTreeSet<String> = if raw.get("allowed_apps").is_some() {
        string_vec(raw, "allowed_apps").into_iter().collect()
    } else {
        let hub = h.controller.hub().lock().map_err(|_| ERR_PANIC)?;
        let global = hub.profiles.get_global_prefs();
        global
            .notify_allowed_apps
            .get(serial)
            .or_else(|| hw_serial.as_deref().and_then(|hw| global.notify_allowed_apps.get(hw)))
            .cloned()
            .unwrap_or_default()
            .into_iter()
            .collect()
    };
    let (active, status_key, session) = h.controller.notify().start_polling(NotifyPollingConfig {
        adb_path: PathBuf::from(adb_path),
        port,
        serial: serial.to_string(),
        hw_serial,
        apk_sha256,
        enabled,
        replies_enabled,
        mirror_window_open,
        allowed_apps,
    });
    Ok(json!({
        "ok": true,
        "polling_active": active,
        "status_i18n_key": status_key,
        "session": session,
    }))
}

fn handle_notify_stop_polling(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let send_pause = raw
        .get("send_pause")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let mirror_window_open = raw.get("mirror_window_open").and_then(Value::as_bool);
    let enabled_override = raw.get("enabled").and_then(Value::as_bool);
    let override_target = match (
        raw.get("adb_path").and_then(Value::as_str),
        raw.get("serial").and_then(Value::as_str),
        raw.get("apk_sha256").and_then(Value::as_str),
    ) {
        (Some(adb_path), Some(serial), Some(apk_sha256)) => Some((
            PathBuf::from(adb_path),
            raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16,
            serial.to_string(),
            raw.get("hw_serial")
                .and_then(Value::as_str)
                .map(ToString::to_string),
            apk_sha256.to_string(),
        )),
        _ => None,
    };
    let (active, status_key) = h.controller.notify().stop_polling_with_enabled(
        send_pause,
        override_target,
        mirror_window_open,
        enabled_override,
    );
    Ok(json!({
        "ok": true,
        "polling_active": active,
        "status_i18n_key": status_key,
    }))
}

fn handle_launch_app(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(5037) as u16;
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let package = raw
        .get("package")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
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
#[path = "phase3_dispatch_tests.rs"]
mod tests;

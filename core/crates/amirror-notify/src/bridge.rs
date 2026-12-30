//! Exact `BridgeProvider.java` v2 URI builders, parsers, and ADB execution helpers.
//!
//! Matches `android/notifications/src/local/adbmirror/notifications/BridgeProvider.java`:
//! - `content read  --uri content://local.adbmirror.notifications/v2/catalog --user <user>`
//! - `content read  --uri content://local.adbmirror.notifications/v2/<instance>/poll/<session>/<0|1>/<apps_or_dash> --user <user>`
//! - `content read  --uri content://local.adbmirror.notifications/v2/<instance>/pause/<session> --user <user>`
//! - `content read  --uri content://local.adbmirror.notifications/v2/<instance>/recipient/<session>/<token> --user <user>`
//! - `content read  --uri content://local.adbmirror.notifications/v2/<instance>/result/<session>/<token> --user <user>`
//! - `content write --uri content://local.adbmirror.notifications/v2/<instance>/reply/<session>/<token> --user <user>`

use crate::{
    BRIDGE_AUTHORITY, BRIDGE_ENDPOINT_V2, BRIDGE_PACKAGE, BRIDGE_PROVIDER, MAX_REPLY_BYTES,
    MAX_SOURCE_APPS, MAX_SOURCE_BYTES,
};
use amirror_adb::{AdbClient, AdbRequest};
use amirror_clipboard::{AndroidProviderTrust, MISMATCH_EXIT};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::path::Path;
use std::time::Duration;

pub fn notify_provider_trust() -> AndroidProviderTrust {
    AndroidProviderTrust::new(BRIDGE_PACKAGE, BRIDGE_AUTHORITY, BRIDGE_PROVIDER)
}

pub fn is_valid_uuid(id: &str) -> bool {
    let bytes = id.as_bytes();
    if bytes.len() != 36 {
        return false;
    }
    for (i, &b) in bytes.iter().enumerate() {
        if matches!(i, 8 | 13 | 18 | 23) {
            if b != b'-' {
                return false;
            }
        } else if !(b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
            return false;
        }
    }
    true
}

pub fn is_valid_package_name(pkg: &str) -> bool {
    !pkg.is_empty()
        && pkg.split('.').all(|seg| {
            !seg.is_empty()
                && seg
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'_')
        })
}

fn validate_apps_allowlist(apps: &BTreeSet<String>) -> Result<String, String> {
    if apps.len() > MAX_SOURCE_APPS {
        return Err("allowed apps exceeds 128-app limit".to_string());
    }
    for app in apps {
        if !is_valid_package_name(app) {
            return Err(format!("invalid package name: {app}"));
        }
    }
    let allow = if apps.is_empty() {
        "-".to_string()
    } else {
        apps.iter().cloned().collect::<Vec<_>>().join(",")
    };
    if allow.len() > MAX_SOURCE_BYTES {
        return Err("allowed apps list exceeds 24000 bytes".to_string());
    }
    Ok(allow)
}

pub fn build_catalog_read_args(user: &str) -> Vec<String> {
    vec![
        "content".to_string(),
        "read".to_string(),
        "--uri".to_string(),
        format!("{BRIDGE_ENDPOINT_V2}/catalog"),
        "--user".to_string(),
        user.to_string(),
    ]
}

pub fn build_poll_read_args(
    user: &str,
    instance: &str,
    session: &str,
    apps: &BTreeSet<String>,
    replies_enabled: bool,
) -> Result<Vec<String>, String> {
    if !is_valid_uuid(instance) || !is_valid_uuid(session) {
        return Err("instance and session must be lowercase UUIDs".to_string());
    }
    let allow = validate_apps_allowlist(apps)?;
    let flag = if replies_enabled { "1" } else { "0" };
    Ok(vec![
        "content".to_string(),
        "read".to_string(),
        "--uri".to_string(),
        format!("{BRIDGE_ENDPOINT_V2}/{instance}/poll/{session}/{flag}/{allow}"),
        "--user".to_string(),
        user.to_string(),
    ])
}

pub fn build_pause_read_args(user: &str, instance: &str, session: &str) -> Result<Vec<String>, String> {
    if !is_valid_uuid(instance) || !is_valid_uuid(session) {
        return Err("instance and session must be lowercase UUIDs".to_string());
    }
    Ok(vec![
        "content".to_string(),
        "read".to_string(),
        "--uri".to_string(),
        format!("{BRIDGE_ENDPOINT_V2}/{instance}/pause/{session}"),
        "--user".to_string(),
        user.to_string(),
    ])
}

pub fn build_recipient_read_args(
    user: &str,
    instance: &str,
    session: &str,
    token: &str,
) -> Result<Vec<String>, String> {
    if !is_valid_uuid(instance) || !is_valid_uuid(session) || !is_valid_uuid(token) {
        return Err("instance, session, and token must be lowercase UUIDs".to_string());
    }
    Ok(vec![
        "content".to_string(),
        "read".to_string(),
        "--uri".to_string(),
        format!("{BRIDGE_ENDPOINT_V2}/{instance}/recipient/{session}/{token}"),
        "--user".to_string(),
        user.to_string(),
    ])
}

pub fn build_result_read_args(
    user: &str,
    instance: &str,
    session: &str,
    token: &str,
) -> Result<Vec<String>, String> {
    if !is_valid_uuid(instance) || !is_valid_uuid(session) || !is_valid_uuid(token) {
        return Err("instance, session, and token must be lowercase UUIDs".to_string());
    }
    Ok(vec![
        "content".to_string(),
        "read".to_string(),
        "--uri".to_string(),
        format!("{BRIDGE_ENDPOINT_V2}/{instance}/result/{session}/{token}"),
        "--user".to_string(),
        user.to_string(),
    ])
}

pub fn build_reply_write_args(
    user: &str,
    instance: &str,
    session: &str,
    token: &str,
    text: &str,
) -> Result<Vec<String>, String> {
    if !is_valid_uuid(instance) || !is_valid_uuid(session) || !is_valid_uuid(token) {
        return Err("instance, session, and token must be lowercase UUIDs".to_string());
    }
    if text.trim().is_empty() || text.len() > MAX_REPLY_BYTES || text.chars().any(crate::has_forbidden_format_char) {
        return Err("reply text must be non-blank, <= 4096 UTF-8 bytes, without format/bidi chars".to_string());
    }
    Ok(vec![
        "content".to_string(),
        "write".to_string(),
        "--uri".to_string(),
        format!("{BRIDGE_ENDPOINT_V2}/{instance}/reply/{session}/{token}"),
        "--user".to_string(),
        user.to_string(),
    ])
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct BridgeApp {
    pub id: String,
    pub name: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct BridgeCatalog {
    pub instance: String,
    pub access: bool,
    #[serde(default)]
    pub ready: bool,
    #[serde(default)]
    pub apps: Vec<BridgeApp>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct BridgePollEvent {
    pub app: String,
    pub token: String,
    pub reply: bool,
    pub audible: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct BridgePollResponse {
    pub access: bool,
    pub ready: bool,
    #[serde(default)]
    pub events: Vec<BridgePollEvent>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct BridgeRecipient {
    pub app: String,
    pub title: String,
}

#[derive(Deserialize)]
struct BridgeReplyResult {
    status: String,
}

fn current_user(adb: &AdbClient, adb_path: &Path, port: u16, serial: &str) -> Result<String, String> {
    let resp = adb.exec_blocking(&AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "-n".to_string(),
            "-T".to_string(),
            "am get-current-user".to_string(),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(5),
        max_output_bytes: 4096,
    });
    if resp.status != Some(0) {
        return Err("could not determine active Android user".to_string());
    }
    let user = String::from_utf8_lossy(&resp.stdout).trim().to_string();
    if user.is_empty() || !user.bytes().all(|b| b.is_ascii_digit()) {
        return Err("invalid active Android user".to_string());
    }
    Ok(user)
}

#[allow(clippy::too_many_arguments)]
fn run_trusted(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    user: &str,
    apk_sha256: &str,
    op: &[String],
    stdin_data: Option<Vec<u8>>,
) -> Result<Vec<u8>, String> {
    let script = notify_provider_trust().command(user, apk_sha256, hw_serial, op)?;
    let mut args = if stdin_data.is_none() {
        vec!["-s", serial, "shell", "-n", "-T"]
    } else {
        vec!["-s", serial, "shell", "-T"]
    }
    .into_iter()
    .map(ToString::to_string)
    .collect::<Vec<_>>();
    args.push(script);
    let resp = adb.exec_blocking(&AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args,
        stdin_data,
        timeout: Duration::from_secs(8),
        max_output_bytes: 1_048_576,
    });
    if resp.status == Some(MISMATCH_EXIT) {
        return Err("notification companion verification failed (exit 77)".to_string());
    }
    if resp.status != Some(0) || resp.stdout_truncated {
        return Err("notification bridge command failed".to_string());
    }
    Ok(resp.stdout)
}

pub fn notify_catalog_via_adb(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    apk_sha256: &str,
) -> Result<BridgeCatalog, String> {
    let user = current_user(adb, adb_path, port, serial)?;
    let out = run_trusted(
        adb, adb_path, port, serial, hw_serial, &user, apk_sha256,
        &build_catalog_read_args(&user), None,
    )?;
    serde_json::from_slice(&out).map_err(|e| format!("invalid catalog JSON: {e}"))
}

#[allow(clippy::too_many_arguments)]
pub fn notify_poll_via_adb(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    apk_sha256: &str,
    instance: &str,
    session: &str,
    policy: &crate::NotificationPolicy,
    mirror_window_open: bool,
    adb_connected: bool,
    lease: &crate::NotificationLease,
    now_secs: u64,
) -> Result<BridgePollResponse, String> {
    if !crate::should_poll(policy, mirror_window_open, adb_connected, lease, now_secs) {
        return Err("notification poll denied by policy or expired lease".to_string());
    }
    let user = current_user(adb, adb_path, port, serial)?;
    let args = build_poll_read_args(&user, instance, session, &policy.allowed_apps, policy.replies_enabled)?;
    let out = run_trusted(adb, adb_path, port, serial, hw_serial, &user, apk_sha256, &args, None)?;
    serde_json::from_slice(&out).map_err(|e| format!("invalid poll JSON: {e}"))
}

#[allow(clippy::too_many_arguments)]
pub fn notify_pause_via_adb(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    apk_sha256: &str,
    instance: &str,
    session: &str,
) -> Result<(), String> {
    let user = current_user(adb, adb_path, port, serial)?;
    let args = build_pause_read_args(&user, instance, session)?;
    let _ = run_trusted(adb, adb_path, port, serial, hw_serial, &user, apk_sha256, &args, None)?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub fn notify_recipient_via_adb(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    apk_sha256: &str,
    instance: &str,
    session: &str,
    token: &str,
) -> Result<BridgeRecipient, String> {
    let user = current_user(adb, adb_path, port, serial)?;
    let args = build_recipient_read_args(&user, instance, session, token)?;
    let out = run_trusted(adb, adb_path, port, serial, hw_serial, &user, apk_sha256, &args, None)?;
    serde_json::from_slice(&out).map_err(|e| format!("invalid recipient JSON: {e}"))
}

#[allow(clippy::too_many_arguments)]
pub fn notify_reply_via_adb(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    apk_sha256: &str,
    instance: &str,
    session: &str,
    token: &str,
    recipient: &crate::ReplyRecipient,
    replies_enabled: bool,
    now_secs: u64,
    text: &str,
) -> Result<String, String> {
    if !recipient.can_reply(replies_enabled, text, now_secs) {
        return Err("notification reply denied by policy, format check, or expired token".to_string());
    }
    let user = current_user(adb, adb_path, port, serial)?;
    let write_args = build_reply_write_args(&user, instance, session, token, text)?;
    let _ = run_trusted(
        adb, adb_path, port, serial, hw_serial, &user, apk_sha256,
        &write_args, Some(text.as_bytes().to_vec()),
    )?;
    let result_args = build_result_read_args(&user, instance, session, token)?;
    for _ in 0..5 {
        std::thread::sleep(Duration::from_millis(150));
        let out = run_trusted(
            adb, adb_path, port, serial, hw_serial, &user, apk_sha256, &result_args, None,
        )?;
        let res: BridgeReplyResult =
            serde_json::from_slice(&out).map_err(|e| format!("invalid result JSON: {e}"))?;
        if res.status == "sent" {
            return Ok("sent".to_string());
        }
        if res.status != "pending" {
            return Err(format!("reply failed with status: {}", res.status));
        }
    }
    Err("reply confirmation timed out".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bridge_provider_v2_uris_match_java_contract() {
        let inst = "11111111-1111-4111-8111-111111111111";
        let sess = "22222222-2222-4222-8222-222222222222";
        let tok = "33333333-3333-4333-8333-333333333333";

        assert!(build_reply_write_args("0", inst, sess, tok, "hi\u{061C}alm").is_err());
        let cat = build_catalog_read_args("0");
        assert_eq!(cat[3], "content://local.adbmirror.notifications/v2/catalog");

        let mut apps = BTreeSet::new();
        apps.insert("org.signal".into());
        apps.insert("com.Slack".into());
        let poll = build_poll_read_args("0", inst, sess, &apps, true).unwrap();
        assert_eq!(poll[0..2], ["content", "read"]);
        assert_eq!(
            poll[3],
            format!("content://local.adbmirror.notifications/v2/{inst}/poll/{sess}/1/com.Slack,org.signal")
        );

        let poll_empty = build_poll_read_args("0", inst, sess, &BTreeSet::new(), false).unwrap();
        assert_eq!(
            poll_empty[3],
            format!("content://local.adbmirror.notifications/v2/{inst}/poll/{sess}/0/-")
        );

        let reply = build_reply_write_args("0", inst, sess, tok, "On my way").unwrap();
        assert_eq!(reply[0..2], ["content", "write"]);
        assert_eq!(
            reply[3],
            format!("content://local.adbmirror.notifications/v2/{inst}/reply/{sess}/{tok}")
        );

        assert!(build_reply_write_args("0", inst, sess, tok, "   ").is_err());
        assert!(build_reply_write_args("0", "bad", sess, tok, "ok").is_err());
    }
}

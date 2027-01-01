//! Exact `UploadProvider.java` image clipboard upload protocol & ADB execution.
//!
//! Matches `android/app/src/app/amirror/clipboard/image/UploadProvider.java`:
//! - `content call --user <user> --uri content://app.amirror.clipboard.upload --method protocol`
//! - `content write --user <user> --uri content://app.amirror.clipboard.upload/<32hex>/<64hex>`
//! - `content call --user <user> --uri content://app.amirror.clipboard.upload --method status --arg <32hex>`
//! - `am start --user <user> -n app.amirror/.clipboard.image.PublishActivity --es token <32hex>`

use crate::{sha256_hex, validate_png_bytes, AndroidProviderTrust, MISMATCH_EXIT};
use amirror_adb::{AdbClient, AdbRequest};
use serde::Serialize;
use std::path::Path;
use std::time::{Duration, Instant};
use uuid::Uuid;

pub const UPLOAD_PACKAGE: &str = "app.amirror";
pub const UPLOAD_AUTHORITY: &str = "app.amirror.clipboard.upload";
pub const UPLOAD_PROVIDER: &str = ".clipboard.image.UploadProvider";
pub const UPLOAD_URI: &str = "content://app.amirror.clipboard.upload";
pub const UPLOAD_PROTOCOL_VERSION: &str = "adbmirror-image-v1";

pub fn image_provider_trust() -> AndroidProviderTrust {
    AndroidProviderTrust::new(UPLOAD_PACKAGE, UPLOAD_AUTHORITY, UPLOAD_PROVIDER)
}

pub fn generate_upload_token() -> String {
    Uuid::new_v4().simple().to_string().to_ascii_lowercase()
}

pub fn is_valid_upload_token(token: &str) -> bool {
    token.len() == 32
        && token
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn is_valid_sha256_hex(digest: &str) -> bool {
    digest.len() == 64
        && digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn build_upload_write_uri(token: &str, sha256: &str) -> Result<String, String> {
    if !is_valid_upload_token(token) {
        return Err("upload token must be 32 lowercase hex chars".to_string());
    }
    if !is_valid_sha256_hex(sha256) {
        return Err("upload sha256 must be 64 lowercase hex chars".to_string());
    }
    Ok(format!("{UPLOAD_URI}/{token}/{sha256}"))
}

pub fn build_protocol_call_args(user: &str) -> Vec<String> {
    vec![
        "content".to_string(),
        "call".to_string(),
        "--user".to_string(),
        user.to_string(),
        "--uri".to_string(),
        UPLOAD_URI.to_string(),
        "--method".to_string(),
        "protocol".to_string(),
    ]
}

pub fn build_status_call_args(user: &str, token: &str) -> Result<Vec<String>, String> {
    if !is_valid_upload_token(token) {
        return Err("upload token must be 32 lowercase hex chars".to_string());
    }
    Ok(vec![
        "content".to_string(),
        "call".to_string(),
        "--user".to_string(),
        user.to_string(),
        "--uri".to_string(),
        UPLOAD_URI.to_string(),
        "--method".to_string(),
        "status".to_string(),
        "--arg".to_string(),
        token.to_string(),
    ])
}

pub fn build_upload_write_args(
    user: &str,
    token: &str,
    sha256: &str,
) -> Result<Vec<String>, String> {
    let uri = build_upload_write_uri(token, sha256)?;
    Ok(vec![
        "content".to_string(),
        "write".to_string(),
        "--user".to_string(),
        user.to_string(),
        "--uri".to_string(),
        uri,
    ])
}

pub fn build_publish_activity_args(user: &str, token: &str) -> Result<Vec<String>, String> {
    if !is_valid_upload_token(token) {
        return Err("upload token must be 32 lowercase hex chars".to_string());
    }
    Ok(vec![
        "am".to_string(),
        "start".to_string(),
        "--user".to_string(),
        user.to_string(),
        "-n".to_string(),
        format!("{UPLOAD_PACKAGE}/.clipboard.image.PublishActivity"),
        "--es".to_string(),
        "token".to_string(),
        token.to_string(),
    ])
}

/// Parses `Result: Bundle[{mirrorStatus=<value>}]` emitted by `adb shell content call`.
pub fn parse_mirror_status(output: &str) -> Option<String> {
    let prefix = "Result: Bundle[{mirrorStatus=";
    output.lines().find_map(|line| {
        let trimmed = line.trim();
        trimmed
            .strip_prefix(prefix)
            .and_then(|rest| rest.strip_suffix("}]"))
            .map(ToString::to_string)
    })
}

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct PushImageReceipt {
    pub token: String,
    pub sha256: String,
    pub upload_uri: String,
    pub width: u32,
    pub height: u32,
    pub byte_len: usize,
    pub status: String,
}

#[allow(clippy::too_many_arguments)]
fn run_trusted_op(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    user: &str,
    apk_sha256: &str,
    operation: &[String],
    stdin_data: Option<Vec<u8>>,
) -> Result<String, String> {
    let trust = image_provider_trust();
    let script = trust.command(user, apk_sha256, hw_serial, operation)?;
    let shell_flag = if stdin_data.is_none() {
        vec!["-s", serial, "shell", "-n", "-T"]
    } else {
        vec!["-s", serial, "shell", "-T"]
    };
    let mut args: Vec<String> = shell_flag.into_iter().map(ToString::to_string).collect();
    args.push(script);
    let req = AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args,
        stdin_data,
        timeout: Duration::from_secs(15),
        max_output_bytes: 16 * 1024,
    };
    let resp = adb.exec_blocking(&req);
    if resp.status == Some(MISMATCH_EXIT) {
        return Err("image clipboard helper verification failed (exit 77)".to_string());
    }
    if resp.status != Some(0) {
        return Err(resp.combined_lossy());
    }
    Ok(resp.combined_lossy())
}

#[allow(clippy::too_many_arguments)]
fn wait_for_status(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    user: &str,
    apk_sha256: &str,
    token: &str,
    expected: &str,
) -> Result<bool, String> {
    let args = build_status_call_args(user, token)?;
    let deadline = Instant::now() + Duration::from_secs(6);
    loop {
        let out = run_trusted_op(adb, adb_path, port, serial, hw_serial, user, apk_sha256, &args, None)?;
        if parse_mirror_status(&out).as_deref() == Some(expected) {
            return Ok(true);
        }
        if Instant::now() >= deadline {
            return Ok(false);
        }
        std::thread::sleep(Duration::from_millis(150));
    }
}

/// Validates PNG bytes, verifies `UploadProvider` trust + protocol version via `call()`,
/// streams the image via `content write .../<token>/<sha256>`, waits for `ready`, launches
/// `PublishActivity`, and waits for `published`.
pub fn push_image_via_adb(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    hw_serial: Option<&str>,
    apk_sha256: &str,
    png_bytes: &[u8],
) -> Result<PushImageReceipt, String> {
    let info = validate_png_bytes(png_bytes)?;
    let user_resp = adb.exec_blocking(&AdbRequest {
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
    if user_resp.status != Some(0) {
        return Err("could not determine active Android user".to_string());
    }
    let user = String::from_utf8_lossy(&user_resp.stdout).trim().to_string();
    if user.is_empty() || !user.bytes().all(|b| b.is_ascii_digit()) {
        return Err("invalid active Android user".to_string());
    }

    let proto_out = run_trusted_op(
        adb,
        adb_path,
        port,
        serial,
        hw_serial,
        &user,
        apk_sha256,
        &build_protocol_call_args(&user),
        None,
    )?;
    if parse_mirror_status(&proto_out).as_deref() != Some(UPLOAD_PROTOCOL_VERSION) {
        return Err("UploadProvider protocol mismatch".to_string());
    }

    let token = generate_upload_token();
    let digest = sha256_hex(png_bytes);
    let write_uri = build_upload_write_uri(&token, &digest)?;
    let write_args = build_upload_write_args(&user, &token, &digest)?;
    run_trusted_op(
        adb,
        adb_path,
        port,
        serial,
        hw_serial,
        &user,
        apk_sha256,
        &write_args,
        Some(png_bytes.to_vec()),
    )?;
    if !wait_for_status(adb, adb_path, port, serial, hw_serial, &user, apk_sha256, &token, "ready")? {
        return Err("UploadProvider did not report ready".to_string());
    }
    let pub_args = build_publish_activity_args(&user, &token)?;
    run_trusted_op(adb, adb_path, port, serial, hw_serial, &user, apk_sha256, &pub_args, None)?;
    if !wait_for_status(
        adb,
        adb_path,
        port,
        serial,
        hw_serial,
        &user,
        apk_sha256,
        &token,
        "published",
    )? {
        return Err("UploadProvider did not confirm published".to_string());
    }

    Ok(PushImageReceipt {
        token,
        sha256: digest,
        upload_uri: write_uri,
        width: info.width,
        height: info.height,
        byte_len: info.byte_len,
        status: "published".to_string(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::png::make_test_png;
    use std::os::unix::fs::PermissionsExt;
    use std::process::Command;

    #[test]
    fn upload_protocol_uri_and_call_contract() {
        let png = make_test_png(4, 4);
        let digest = sha256_hex(&png);
        let token = "0123456789abcdef0123456789abcdef";
        let uri = build_upload_write_uri(token, &digest).expect("uri");
        assert_eq!(
            uri,
            format!("content://app.amirror.clipboard.upload/{token}/{digest}")
        );
        let call = build_protocol_call_args("0");
        assert_eq!(call[0..2], ["content", "call"]);
        assert!(call.contains(&"--method".to_string()) && call.contains(&"protocol".to_string()));
        assert!(!call.contains(&"read".to_string()));
        let write = build_upload_write_args("0", token, &digest).expect("write");
        assert_eq!(write[0..2], ["content", "write"]);
        assert!(write.contains(&uri));
        assert_eq!(
            parse_mirror_status("Result: Bundle[{mirrorStatus=adbmirror-image-v1}]\n"),
            Some(UPLOAD_PROTOCOL_VERSION.to_string())
        );
        let pub_args = build_publish_activity_args("0", token).expect("publish");
        assert!(pub_args.contains(&"app.amirror/.clipboard.image.PublishActivity".to_string()));
        assert!(build_upload_write_uri("bad", &digest).is_err());
        assert!(build_upload_write_uri(token, "bad").is_err());
    }

    #[test]
    fn trust_shell_command_executes_and_enforces_exit_77() {
        let dir = std::env::temp_dir().join(format!("amirror-trust-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let good_sha = "a".repeat(64);
        let bad_sha = "b".repeat(64);

        let write_stub = |name: &str, body: &str| {
            let p = dir.join(name);
            std::fs::write(&p, format!("#!/bin/sh\n{body}\n")).unwrap();
            let mut perms = std::fs::metadata(&p).unwrap().permissions();
            perms.set_mode(0o755);
            std::fs::set_permissions(&p, perms).unwrap();
        };
        write_stub("getprop", "echo SER123");
        write_stub("am", "echo 0");
        write_stub("pm", "echo package:/data/app/~~abc/app.amirror/base.apk");
        write_stub("sha256sum", &format!("echo {good_sha}  \"$1\""));
        write_stub(
            "dumpsys",
            "printf 'ContentProvider Authorities:\\n  [app.amirror.clipboard.upload]:\\n    Provider{1234abcd app.amirror/.clipboard.image.UploadProvider}\\n'",
        );
        write_stub("content", "echo 'Result: Bundle[{mirrorStatus=adbmirror-image-v1}]'");

        let path_env = format!(
            "{}:{}",
            dir.display(),
            std::env::var("PATH").unwrap_or_default()
        );
        let trust = image_provider_trust();
        let op = build_protocol_call_args("0");

        let shell_bin = if std::path::Path::new("/bin/bash").is_file() {
            "/bin/bash"
        } else {
            "sh"
        };
        let ok_cmd = trust.command("0", &good_sha, Some("SER123"), &op).unwrap();
        let ok_out = Command::new(shell_bin)
            .args(["-c", &ok_cmd])
            .env("PATH", &path_env)
            .output()
            .expect("run ok shell");
        assert!(ok_out.status.success(), "stderr={}", String::from_utf8_lossy(&ok_out.stderr));
        assert!(String::from_utf8_lossy(&ok_out.stdout).contains("adbmirror-image-v1"));

        let bad_cmd = trust.command("0", &bad_sha, Some("SER123"), &op).unwrap();
        let bad_out = Command::new(shell_bin)
            .args(["-c", &bad_cmd])
            .env("PATH", &path_env)
            .output()
            .expect("run bad shell");
        assert_eq!(bad_out.status.code(), Some(MISMATCH_EXIT));

        // Split APK must also exit 77.
        write_stub("pm", "printf 'package:/data/app/~~abc/app.amirror/base.apk\\npackage:/data/app/~~abc/app.amirror/split_x.apk\\n'");
        let split_out = Command::new(shell_bin)
            .args(["-c", &ok_cmd])
            .env("PATH", &path_env)
            .output()
            .expect("run split shell");
        assert_eq!(split_out.status.code(), Some(MISMATCH_EXIT));

        // Authority hijack must also exit 77.
        write_stub("pm", "echo package:/data/app/~~abc/app.amirror/base.apk");
        write_stub(
            "dumpsys",
            "printf 'ContentProvider Authorities:\\n  [app.amirror.clipboard.upload]:\\n    Provider{1234abcd evil.pkg/.EvilProvider}\\n'",
        );
        let auth_out = Command::new(shell_bin)
            .args(["-c", &ok_cmd])
            .env("PATH", &path_env)
            .output()
            .expect("run auth shell");
        assert_eq!(auth_out.status.code(), Some(MISMATCH_EXIT));

        let _ = std::fs::remove_dir_all(&dir);
    }
}

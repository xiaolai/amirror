//! Android app launching on main or virtual (`new_display`) displays (`#3731`) plus
//! ADB cleanup helpers extracted from `media.rs` to keep every module `< 38 KB`.

use amirror_adb::{AdbClient, AdbRequest};
use amirror_scrcpy::{
    build_am_start_args_with_category, build_kill_remote_scrcpy_script,
    build_resolve_activity_args, is_valid_android_package, parse_active_builtin_display,
    parse_launcher_component, shell_single_quote,
};
use serde::Serialize;
use std::collections::BTreeSet;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::time::{Duration, Instant};

#[derive(Clone, Debug, Serialize, PartialEq, Eq)]
pub struct LaunchAppReceipt {
    pub package: String,
    pub component: String,
    pub display_id: u32,
    pub category: String,
}

fn missing_activity(output: &str) -> bool {
    let lower = output.to_ascii_lowercase();
    output.contains("unable to resolve Intent")
        || lower.contains("no activity found")
        || (output.contains("Error: Activity class ") && output.contains(" does not exist."))
}

/// Validates `package`, resolves its launcher component via `cmd package resolve-activity`,
/// and runs `am start -W [--display <display_id>] -a MAIN -c <category> -n '<component>'`.
pub(crate) fn launch_android_app(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    package: &str,
    display_id: u32,
) -> Result<LaunchAppReceipt, String> {
    launch_android_app_with_liveness(adb, adb_path, port, serial, package, display_id, None)
}

pub(crate) fn launch_android_app_with_liveness(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    package: &str,
    display_id: u32,
    session_token: Option<(u64, u64)>,
) -> Result<LaunchAppReceipt, String> {
    if !is_valid_android_package(package) {
        return Err("invalid Android package identifier".to_string());
    }
    let mut attempted = false;
    for category in [
        "android.intent.category.LAUNCHER",
        "android.intent.category.LEANBACK_LAUNCHER",
    ] {
        let resolve_args = build_resolve_activity_args(serial, package, category)?;
        let res = adb.exec_blocking(&AdbRequest {
            adb_path: adb_path.to_path_buf(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args: resolve_args,
            stdin_data: None,
            timeout: Duration::from_secs(15),
            max_output_bytes: 32 * 1024,
        });
        let res_out = res.combined_lossy();
        if res.status != Some(0) && !missing_activity(&res_out) {
            return Err("failed to resolve launcher activity".to_string());
        }
        let Some(component) = parse_launcher_component(&res_out, package) else {
            continue;
        };
        if let Some((sid, tok)) = session_token {
            let owned = crate::media::is_token_live(sid, tok)
                && crate::media::active_sessions()
                    .lock()
                    .ok()
                    .and_then(|m| m.get(&sid).map(|s| s.token == tok))
                    .unwrap_or(false);
            if !owned {
                return Err("session stopped before am start".to_string());
            }
        }
        attempted = true;
        let start_args =
            build_am_start_args_with_category(serial, package, &component, display_id, category)?;
        let launch = adb.exec_blocking(&AdbRequest {
            adb_path: adb_path.to_path_buf(),
            host: "127.0.0.1".to_string(),
            port,
            pin_host: true,
            args: start_args,
            stdin_data: None,
            timeout: Duration::from_secs(20),
            max_output_bytes: 32 * 1024,
        });
        let launch_out = launch.combined_lossy();
        if launch.status == Some(0)
            && launch_out.lines().any(|l| l.trim() == "Status: ok")
        {
            return Ok(LaunchAppReceipt {
                package: package.to_string(),
                component,
                display_id,
                category: category.to_string(),
            });
        }
        if !missing_activity(&launch_out) {
            return Err(format!("am start failed: {}", launch_out.trim()));
        }
    }
    if attempted {
        Err(format!("Android could not open {package} on display {display_id}"))
    } else {
        Err(format!("no launcher activity found for {package}"))
    }
}

/// Parses `dumpsys display` (+ optional `cmd device_state state`) to resolve the active built-in
/// display ID (`>= 0`), or returns `-1` when unknown or ambiguous.
///
/// # Safety
/// When `len > 0`, `utf8` must be valid for reading `len` bytes.
#[no_mangle]
pub unsafe extern "C" fn amirror_parse_active_display(utf8: *const u8, len: usize) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if len == 0 || utf8.is_null() {
            return -1;
        }
        let Ok(text) = std::str::from_utf8(std::slice::from_raw_parts(utf8, len)) else {
            return -1;
        };
        parse_active_builtin_display(text)
            .map(|id| id as i32)
            .unwrap_or(-1)
    }))
    .unwrap_or(-1)
}

/// Resolves stable hardware `ro.serialno` for sticky UHID capability caching (never caches
/// transient wireless `ip:port` transport endpoints).
pub(crate) fn query_hardware_serial(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    transport_serial: &str,
) -> Option<String> {
    let req = AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            transport_serial.to_string(),
            "shell".to_string(),
            "getprop".to_string(),
            "ro.serialno".to_string(),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(3),
        max_output_bytes: 1024,
    };
    let resp = adb.exec_blocking(&req);
    if resp.status == Some(0) {
        let hw = String::from_utf8_lossy(&resp.stdout).trim().to_string();
        if !hw.is_empty() && !hw.contains(':') {
            return Some(hw);
        }
    }
    if !transport_serial.contains(':') && !transport_serial.contains("_adb-tls-connect") {
        Some(transport_serial.to_string())
    } else {
        None
    }
}

pub(crate) fn parse_scrcpy_virtual_display_ids(dumpsys: &str) -> BTreeSet<u32> {
    let mut ids = BTreeSet::new();
    for raw in dumpsys.lines() {
        let line = raw.trim();
        if line.contains("type VIRTUAL") && line.contains("scrcpy") {
            if let Some(pos) = line.find("displayId ") {
                let digits: String = line[pos + 10..]
                    .chars()
                    .take_while(|c| c.is_ascii_digit())
                    .collect();
                if let Ok(id) = digits.parse::<u32>() {
                    if id > 0 {
                        ids.insert(id);
                    }
                }
            } else if let Some(pos) = line.find("displayId=") {
                let digits: String = line[pos + 10..]
                    .chars()
                    .take_while(|c| c.is_ascii_digit())
                    .collect();
                if let Ok(id) = digits.parse::<u32>() {
                    if id > 0 {
                        ids.insert(id);
                    }
                }
            }
        }
    }
    ids
}

pub(crate) fn query_scrcpy_virtual_display_ids(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
) -> BTreeSet<u32> {
    let resp = adb.exec_blocking(&AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "dumpsys".to_string(),
            "display".to_string(),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(4),
        max_output_bytes: 512 * 1024,
    });
    if resp.status == Some(0) {
        parse_scrcpy_virtual_display_ids(&String::from_utf8_lossy(&resp.stdout))
    } else {
        BTreeSet::new()
    }
}

pub(crate) fn wait_new_scrcpy_virtual_display_id(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    existing: &BTreeSet<u32>,
) -> Option<u32> {
    let deadline = Instant::now() + Duration::from_secs(4);
    loop {
        let now_ids = query_scrcpy_virtual_display_ids(adb, adb_path, port, serial);
        if let Some(&new_id) = now_ids.difference(existing).last() {
            return Some(new_id);
        }
        if Instant::now() >= deadline {
            return None;
        }
        std::thread::sleep(Duration::from_millis(150));
    }
}

/// Spawns a liveness-guarded background launcher resolving any newly created `scrcpy` virtual
/// display ID (failing closed instead of falling back to display 0) before invoking `am start`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn spawn_start_app_task(
    session_id: u64,
    token: u64,
    adb: std::sync::Arc<AdbClient>,
    adb_path: std::path::PathBuf,
    port: u16,
    serial: String,
    pkg: String,
    display_id: u32,
    prior_vds: Option<BTreeSet<u32>>,
) {
    std::thread::spawn(move || {
        if !crate::media::is_token_live(session_id, token) {
            return;
        }
        let target_display = match prior_vds {
            Some(ref existing) => {
                match wait_new_scrcpy_virtual_display_id(&adb, &adb_path, port, &serial, existing) {
                    Some(id) => id,
                    None => {
                        if crate::media::is_token_live(session_id, token) {
                            crate::media_callbacks::emit_status(
                                session_id,
                                crate::media::AMIRROR_STATUS_TEARDOWN_ERROR,
                                crate::media::ERR_IO,
                                "start_app failed: could not resolve virtual display id",
                            );
                        }
                        return;
                    }
                }
            }
            None => display_id,
        };
        if !crate::media::is_token_live(session_id, token) {
            return;
        }
        if let Err(err) = launch_android_app_with_liveness(
            &adb,
            &adb_path,
            port,
            &serial,
            &pkg,
            target_display,
            Some((session_id, token)),
        ) {
            if crate::media::is_token_live(session_id, token) {
                crate::media_callbacks::emit_status(
                    session_id,
                    crate::media::AMIRROR_STATUS_TEARDOWN_ERROR,
                    crate::media::ERR_IO,
                    &format!("start_app failed: {err}"),
                );
            }
        }
    });
}

pub(crate) fn remove_remote_jar(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    remote_jar_path: &str,
) {
    let req = AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "rm".to_string(),
            "-f".to_string(),
            shell_single_quote(remote_jar_path),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(5),
        max_output_bytes: 8 * 1024,
    };
    let _ = adb.exec_blocking(&req);
}

/// Terminates ONLY the remote `com.genymobile.scrcpy.Server` process matching `scid`,
/// removes `remote_jar_path`, and sweeps any stale orphaned `amirror-scrcpy-*.jar`
/// files not owned by `live_scid_hexes` or any running `scrcpy.Server` process.
pub(crate) fn kill_and_remove_remote_scrcpy(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    scid: u32,
    remote_jar_path: &str,
    live_scid_hexes: &[String],
) {
    let Ok(script) = build_kill_remote_scrcpy_script(scid, remote_jar_path, live_scid_hexes) else {
        if !remote_jar_path.is_empty() {
            remove_remote_jar(adb, adb_path, port, serial, remote_jar_path);
        }
        return;
    };
    let req = AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "-T".to_string(),
            script,
        ],
        stdin_data: None,
        timeout: Duration::from_secs(4),
        max_output_bytes: 8 * 1024,
    };
    let _ = adb.exec_blocking(&req);
}

pub(crate) fn remove_reverse_tunnel(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    scid: u32,
) {
    let abstract_name = format!("localabstract:scrcpy_{scid:08x}");
    let req = AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "reverse".to_string(),
            "--remove".to_string(),
            abstract_name,
        ],
        stdin_data: None,
        timeout: Duration::from_secs(5),
        max_output_bytes: 8 * 1024,
    };
    let _ = adb.exec_blocking(&req);
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn launch_app_passes_package_and_display_and_rejects_injection() {
        let adb = AdbClient::new().expect("adb client");
        assert!(launch_android_app(
            &adb,
            Path::new("/usr/bin/false"),
            5037,
            "S1",
            "com.bad;rm -rf /",
            12
        )
        .is_err());

        let dir = std::env::temp_dir().join(format!("amirror-launch-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log_path = dir.join("args.log");
        let adb_sh = dir.join("fake-adb.sh");
        std::fs::write(
            &adb_sh,
            format!(
                r#"#!/bin/sh
echo "$@" >> "{}"
case "$*" in
  *"resolve-activity"*)
    echo "com.example.chat/.Main\$Nested"
    ;;
  *"am start"*)
    echo "Status: ok"
    ;;
  *) exit 1 ;;
esac
"#,
                log_path.display()
            ),
        )
        .unwrap();
        let mut perms = std::fs::metadata(&adb_sh).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&adb_sh, perms).unwrap();

        let receipt = launch_android_app(&adb, &adb_sh, 5037, "SER1", "com.example.chat", 12)
            .expect("launch receipt");
        assert_eq!(receipt.package, "com.example.chat");
        assert_eq!(receipt.display_id, 12);
        assert_eq!(receipt.component, "com.example.chat/.Main$Nested");

        let logged = std::fs::read_to_string(&log_path).unwrap();
        assert!(logged.contains("--display 12"));
        assert!(logged.contains("-p com.example.chat"));
        assert!(logged.contains("'com.example.chat/.Main$Nested'"));

        let dumpsys = r#"mBaseDisplayInfo=DisplayInfo{"scrcpy", displayId 42, state ON, type VIRTUAL}"#;
        assert_eq!(parse_scrcpy_virtual_display_ids(dumpsys), BTreeSet::from([42]));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn kill_and_remove_remote_scrcpy_invokes_shell_t_with_exact_scid() {
        let adb = AdbClient::new().expect("adb client");
        let dir = std::env::temp_dir().join(format!("amirror-kill-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log_path = dir.join("kill.log");
        let adb_sh = dir.join("fake-adb.sh");
        std::fs::write(
            &adb_sh,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"{}\"\n",
                log_path.display()
            ),
        )
        .unwrap();
        let mut perms = std::fs::metadata(&adb_sh).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&adb_sh, perms).unwrap();

        kill_and_remove_remote_scrcpy(
            &adb,
            &adb_sh,
            5037,
            "192.0.2.10:5555",
            0x414D_0007,
            "/data/local/tmp/amirror-scrcpy-414d0007.jar",
            &["414d0008".to_string()],
        );
        let logged = std::fs::read_to_string(&log_path).unwrap();
        assert!(logged.contains("-T"));
        assert!(logged.contains("scid=414d0007' '"));
        assert!(logged.contains("rm -f '/data/local/tmp/amirror-scrcpy-414d0007.jar'"));
        assert!(logged.contains("case ' 414d0008 ' in"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}

//! Fault-injection and regression tests for `amirror-adb` using disposable fake `adb` scripts.

use amirror_adb::{
    match_mdns_guid, parse_mdns_services, parse_wifi_qr_payload, AdbClient, AdbRequest,
    MdnsServiceKind, PropertyConnection,
};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU16, AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

fn write_fake_adb(dir: &Path, name: &str, script: &str) -> PathBuf {
    let path = dir.join(name);
    fs::write(&path, script).expect("write fake adb");
    let mut perms = fs::metadata(&path).expect("metadata").permissions();
    perms.set_mode(0o755);
    fs::set_permissions(&path, perms).expect("chmod");
    path
}

fn temp_dir(label: &str) -> PathBuf {
    let pid = std::process::id();
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("clock")
        .as_nanos();
    let dir = std::env::temp_dir().join(format!("amirror_adb_test_{label}_{pid}_{nanos}"));
    fs::create_dir_all(&dir).expect("mkdir");
    dir
}

#[tokio::test]
async fn large_stdout_over_128kb_does_not_deadlock() {
    let dir = temp_dir("big_stdout");
    let fake = write_fake_adb(
        &dir,
        "adb",
        "#!/bin/sh\n\
         python3 -c 'import sys; sys.stdout.write(\"A\" * 262144); sys.stdout.flush(); sys.stderr.write(\"E\" * 98304); sys.stderr.flush()'\n",
    );
    let client = AdbClient::new().expect("client");
    let mut req = AdbRequest::new(fake, 5037, vec!["shell".to_string(), "dumpsys".to_string()]);
    req.timeout = Duration::from_secs(5);
    let resp = client.exec(&req).await;
    assert!(resp.success(), "expected ok, got {:?}", resp.error);
    assert_eq!(resp.stdout.len(), 262_144);
    assert_eq!(resp.stderr.len(), 98_304);
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn hanging_adbd_times_out_within_bounded_duration() {
    let dir = temp_dir("hang");
    let fake = write_fake_adb(&dir, "adb", "#!/bin/sh\nsleep 30\n");
    let client = AdbClient::new().expect("client");
    let mut req = AdbRequest::new(fake, 5037, vec!["wait-for-device".to_string()]);
    req.timeout = Duration::from_millis(300);
    let start = Instant::now();
    let resp = client.exec(&req).await;
    let elapsed = start.elapsed();
    assert!(resp.timed_out);
    assert!(!resp.success());
    assert!(elapsed < Duration::from_secs(3), "took too long: {elapsed:?}");
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn request_id_cancel_terminates_inflight_command() {
    let dir = temp_dir("cancel");
    let fake = write_fake_adb(&dir, "adb", "#!/bin/sh\nexec /bin/sleep 30\n");
    let client = Arc::new(AdbClient::new().expect("client"));
    let req = AdbRequest::new(fake, 5037, vec!["shell".to_string(), "sleep".to_string()]);
    let c2 = Arc::clone(&client);
    let handle = std::thread::spawn(move || c2.exec_blocking_with_id(77, &req));
    tokio::time::sleep(Duration::from_millis(120)).await;
    let start = Instant::now();
    assert!(client.cancel_request(77));
    let resp = handle.join().expect("join");
    let elapsed = start.elapsed();
    assert!(resp.cancelled, "expected cancelled, got {resp:?}");
    assert!(!resp.success());
    assert!(elapsed < Duration::from_secs(2), "cancel took too long: {elapsed:?}");
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn vpn_tun0_before_wlan0_selects_wlan0_rfc1918() {
    let dir = temp_dir("route");
    let log_file = dir.join("calls.log");
    let vpn_net = ["10", "8", "0", "0"].join(".");
    let vpn_ip = ["10", "8", "0", "2"].join(".");
    let cgnat_ip = ["100", "64", "12", "3"].join(".");
    let lan_gw = ["192", "168", "10", "1"].join(".");
    let lan_net = ["192", "168", "10", "0"].join(".");
    let lan_ip = ["192", "168", "10", "42"].join(".");
    let script = format!(
        "#!/bin/sh\n\
         echo \"$*\" >> '{}'\n\
         case \"$*\" in\n\
           *\"ip route\"*)\n\
             printf '{vpn_net}/24 dev tun0 proto kernel scope link src {vpn_ip}\\n'\n\
             printf 'default via {lan_gw} dev rmnet0 src {cgnat_ip}\\n'\n\
             printf '{lan_net}/24 dev wlan0 proto kernel scope link src {lan_ip}\\n'\n\
             ;;\n\
           *\"tcpip\"*) echo 'restarting in TCP mode port: 5555' ;;\n\
           *\"connect {lan_ip}:5555\"*) echo 'connected to {lan_ip}:5555' ;;\n\
           *) echo 'unexpected' >&2; exit 1 ;;\n\
         esac\n",
        log_file.display()
    );
    let fake = write_fake_adb(&dir, "adb", &script);
    let client = AdbClient::new().expect("client");
    let ep = client
        .switch_usb_to_wifi(fake, 5037, "R3CR1234", 5555)
        .await
        .expect("switch");
    assert_eq!(ep, format!("{lan_ip}:5555"));
    let log = fs::read_to_string(&log_file).expect("log");
    assert!(!log.contains(&vpn_ip));
    assert!(!log.contains(&cgnat_ip));
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn failed_wifi_handoff_rolls_back_to_usb_mode() {
    let dir = temp_dir("rollback");
    let log_file = dir.join("calls.log");
    let lan_net = ["192", "168", "20", "0"].join(".");
    let lan_ip = ["192", "168", "20", "55"].join(".");
    let script = format!(
        "#!/bin/sh\n\
         echo \"$*\" >> '{}'\n\
         case \"$*\" in\n\
           *\"ip route\"*)\n\
             printf '{lan_net}/24 dev wlan0 proto kernel scope link src {lan_ip}\\n'\n\
             ;;\n\
           *\"tcpip\"*) echo 'restarting in TCP mode port: 5555' ;;\n\
           *\"connect\"*) echo 'failed to connect' >&2; exit 1 ;;\n\
           *\"wait-for-device\"*) exit 0 ;;\n\
           *\"usb\"*) echo 'restarting in USB mode'; exit 0 ;;\n\
           *) exit 1 ;;\n\
         esac\n",
        log_file.display()
    );
    let fake = write_fake_adb(&dir, "adb", &script);
    let client = AdbClient::new().expect("client");
    let err = client
        .switch_usb_to_wifi(fake, 5037, "R3CR1234", 5555)
        .await
        .expect_err("expected connect failure");
    assert!(err.contains("USB rollback succeeded"), "got: {err}");
    let log = fs::read_to_string(&log_file).expect("log");
    assert!(log.contains("wait-for-device"), "missing wait-for-device: {log}");
    assert!(log.contains(" usb"), "missing adb usb rollback: {log}");
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn reverse_cleanup_handles_usbffs_and_removes_only_stale_am_prefix() {
    let dir = temp_dir("reverse");
    let log_file = dir.join("rm.log");
    let script = format!(
        "#!/bin/sh\n\
         case \"$*\" in\n\
           *\"reverse --list\"*)\n\
             printf 'UsbFfs localabstract:scrcpy_12345678 tcp:27183\\n'\n\
             printf 'UsbFfs localabstract:scrcpy_am_11111111 tcp:27184\\n'\n\
             printf 'UsbFfs localabstract:scrcpy_am_abcdef01 tcp:27185\\n'\n\
             printf 'UsbFfs tcp:9000 tcp:9000\\n'\n\
             printf 'OTHERDEV localabstract:scrcpy_am_deadbeef tcp:27186\\n'\n\
             ;;\n\
           *\"reverse --remove\"*)\n\
             echo \"$*\" >> '{}'\n\
             ;;\n\
           *) exit 1 ;;\n\
         esac\n",
        log_file.display()
    );
    let fake = write_fake_adb(&dir, "adb", &script);
    let client = AdbClient::new().expect("client");
    let removed = client
        .cleanup_stale_reverses(fake, 5037, "R3CR1234", &["am_11111111".to_string()])
        .await
        .expect("cleanup");
    assert_eq!(removed, vec!["localabstract:scrcpy_am_abcdef01".to_string()]);
    let log = fs::read_to_string(&log_file).expect("log");
    assert!(log.contains("scrcpy_am_abcdef01"));
    assert!(!log.contains("scrcpy_12345678"));
    assert!(!log.contains("scrcpy_am_11111111"));
    assert!(!log.contains("scrcpy_am_deadbeef"));
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn track_devices_eof_clears_last_snapshot_and_delivers_identical_baseline() {
    let dir = temp_dir("track_eof");
    let count_file = dir.join("count");
    fs::write(&count_file, "0").expect("init count");
    let script = format!(
        "#!/bin/sh\n\
         c=$(cat '{0}')\n\
         c=$((c + 1))\n\
         echo \"$c\" > '{0}'\n\
         if [ \"$c\" -eq 1 ]; then\n\
           printf '0010R3CR1234\\tdevice\\n'\n\
           exit 0\n\
         elif [ \"$c\" -eq 2 ]; then\n\
           printf '0010R3CR1234\\tdevice\\n'\n\
           sleep 5\n\
         else\n\
           sleep 5\n\
         fi\n",
        count_file.display()
    );
    let fake = write_fake_adb(&dir, "adb", &script);
    let client = AdbClient::new().expect("client");
    let (tx, mut rx) = mpsc::channel(16);
    client.start_track_devices(fake, 5037, tx);

    let ev1 = tokio::time::timeout(Duration::from_secs(3), rx.recv())
        .await
        .expect("ev1 timeout")
        .expect("ev1");
    assert!(!ev1.restarted);
    assert_eq!(ev1.device_count, 1);

    let ev_eof = tokio::time::timeout(Duration::from_secs(3), rx.recv())
        .await
        .expect("eof timeout")
        .expect("eof");
    assert!(ev_eof.restarted);
    assert!(ev_eof.suppress_auto_mirror);

    // Replacement child sends the EXACT same snapshot; it MUST be delivered with no false auto-mirror.
    let ev2 = tokio::time::timeout(Duration::from_secs(5), rx.recv())
        .await
        .expect("ev2 timeout")
        .expect("ev2");
    assert!(!ev2.restarted);
    assert_eq!(ev2.snapshot, "R3CR1234\tdevice\n");
    assert!(!ev2.suppress_auto_mirror);
    assert!(!ev2.allow_auto_mirror);

    client.stop_track_devices();
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn track_devices_recycles_on_malformed_header_even_when_child_stays_open() {
    let dir = temp_dir("track_bad_hex");
    let count_file = dir.join("count");
    fs::write(&count_file, "0").expect("init count");
    let script = format!(
        "#!/bin/sh\n\
         c=$(cat '{0}')\n\
         c=$((c + 1))\n\
         echo \"$c\" > '{0}'\n\
         if [ \"$c\" -eq 1 ]; then\n\
           printf 'ZZZZ'\n\
           exec /bin/sleep 30\n\
         else\n\
           printf '0010R3CR1234\\tdevice\\n'\n\
           exec /bin/sleep 30\n\
         fi\n",
        count_file.display()
    );
    let fake = write_fake_adb(&dir, "adb", &script);
    let client = AdbClient::new().expect("client");
    let (tx, mut rx) = mpsc::channel(16);
    client.start_track_devices(fake, 5037, tx);

    let ev_bad = tokio::time::timeout(Duration::from_secs(3), rx.recv())
        .await
        .expect("bad hex timeout")
        .expect("bad hex");
    assert!(ev_bad.restarted);
    assert!(ev_bad.suppress_auto_mirror);

    let ev_ok = tokio::time::timeout(Duration::from_secs(6), rx.recv())
        .await
        .expect("recycle timeout")
        .expect("ev_ok");
    assert!(!ev_ok.restarted);
    assert_eq!(ev_ok.device_count, 1);
    assert!(!ev_ok.allow_auto_mirror);

    client.stop_track_devices();
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn track_devices_reresolves_port_on_reconnect() {
    let dir = temp_dir("track_port");
    let log_file = dir.join("ports.log");
    let script = format!(
        "#!/bin/sh\n\
         echo \"$*\" >> '{}'\n\
         printf '0010R3CR1234\\tdevice\\n'\n\
         exit 0\n",
        log_file.display()
    );
    let fake = write_fake_adb(&dir, "adb", &script);
    let port = Arc::new(AtomicU16::new(5037));
    let calls = Arc::new(AtomicUsize::new(0));
    let p_clone = Arc::clone(&port);
    let c_clone = Arc::clone(&calls);

    let client = AdbClient::new().expect("client");
    let (tx, mut rx) = mpsc::channel(16);
    client.start_track_devices_with_port_provider(
        fake,
        move || {
            let n = c_clone.fetch_add(1, Ordering::SeqCst);
            if n == 0 {
                5037
            } else {
                p_clone.store(5038, Ordering::SeqCst);
                5038
            }
        },
        tx,
    );

    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        if let Ok(text) = fs::read_to_string(&log_file) {
            if text.contains("-P 5037") && text.contains("-P 5038") {
                break;
            }
        }
        assert!(Instant::now() < deadline, "tracker never switched to port 5038");
        let _ = tokio::time::timeout(Duration::from_millis(100), rx.recv()).await;
    }
    client.stop_track_devices();
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn pairing_secret_passed_strictly_via_stdin_and_mdns_qr_parsed() {
    let dir = temp_dir("pair");
    let peer_ip = "203.0.113.9";
    let pair_ep = format!("{peer_ip}:37000");
    let conn_ep = format!("{peer_ip}:41000");
    let fake = write_fake_adb(
        &dir,
        "adb",
        &format!(
            "#!/bin/sh\n\
             case \"$*\" in\n\
               *654321*) echo 'SECRET_LEAKED_IN_ARGV' >&2; exit 9 ;;\n\
             esac\n\
             code=$(cat)\n\
             if [ \"$code\" = \"654321\" ]; then\n\
               echo 'Successfully paired to {pair_ep} [guid=adb-XYZ-123]'\n\
               exit 0\n\
             fi\n\
             exit 1\n"
        ),
    );
    let client = AdbClient::new().expect("client");
    let resp = client
        .pair_with_stdin(fake, 5037, &pair_ep, "654321", Duration::from_secs(5))
        .await;
    assert!(resp.success(), "stderr={}", String::from_utf8_lossy(&resp.stderr));
    assert!(resp.stdout_lossy().contains("guid=adb-XYZ-123"));

    let mdns = parse_mdns_services(&format!(
        "List of discovered mdns services\n\
         adb-XYZ-123 _adb-tls-connect._tcp. {conn_ep}\n\
         adb-XYZ-123 _adb-tls-pairing._tcp. {pair_ep}\n"
    ));
    assert_eq!(
        match_mdns_guid(&mdns, "adb-XYZ-123", MdnsServiceKind::Connect)
            .map(|s| s.endpoint.as_str()),
        Some(conn_ep.as_str())
    );
    let qr = parse_wifi_qr_payload("WIFI:T:ADB;S:amirror-svc;P:987654;;").expect("qr");
    assert_eq!(qr.service, "amirror-svc");
    assert_eq!(qr.password, "987654");
    let _ = fs::remove_dir_all(&dir);
}

#[tokio::test]
async fn env_sanitization_strips_socket_and_dyld_vars() {
    let dir = temp_dir("env");
    let fake = write_fake_adb(
        &dir,
        "adb",
        "#!/bin/sh\n\
         printf 'SOCK=%s TRACE=%s DYLD=%s\\n' \"$ADB_SERVER_SOCKET\" \"$ADB_TRACE\" \"$DYLD_INSERT_LIBRARIES\"\n",
    );
    std::env::set_var("ADB_SERVER_SOCKET", "tcp:evil:9999");
    std::env::set_var("ADB_TRACE", "all");
    std::env::set_var("DYLD_INSERT_LIBRARIES", "/tmp/evil.dylib");
    let client = AdbClient::new().expect("client");
    let resp = client
        .exec(&AdbRequest::new(fake, 5037, vec!["version".to_string()]))
        .await;
    assert_eq!(resp.stdout_lossy().trim(), "SOCK= TRACE= DYLD=");
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn early_cancel_before_register_prevents_adb_spawn() {
    let dir = temp_dir("early_cancel");
    let marker = dir.join("spawned");
    let fake = write_fake_adb(
        &dir,
        "adb",
        &format!("#!/bin/sh\ntouch '{}'\nexit 0\n", marker.display()),
    );
    let client = AdbClient::new().expect("client");
    assert!(client.cancel_request(901));
    let req = AdbRequest::new(fake, 5037, vec!["version".to_string()]);
    let resp = client.exec_blocking_with_id(901, &req);
    assert!(resp.cancelled, "expected cancelled, got {resp:?}");
    assert!(!resp.success());
    assert!(!marker.exists(), "adb should never have spawned after early cancel");
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn track_devices_stop_start_port_change_preserves_epoch_and_suppression() {
    let dir = temp_dir("track_persist");
    let count_file = dir.join("count");
    let log_file = dir.join("ports.log");
    fs::write(&count_file, "0").expect("init count");
    let script = format!(
        "#!/bin/sh\n\
         echo \"$*\" >> '{1}'\n\
         c=$(cat '{0}')\n\
         c=$((c + 1))\n\
         echo \"$c\" > '{0}'\n\
         printf '0010R3CR1234\\tdevice\\n'\n\
         if [ \"$c\" -eq 1 ]; then\n\
           exit 0\n\
         fi\n\
         exec /bin/sleep 5\n",
        count_file.display(),
        log_file.display()
    );
    let fake = write_fake_adb(&dir, "adb", &script);
    let client = AdbClient::new().expect("client");
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("rt");
    rt.block_on(async {
        let (tx1, mut rx1) = mpsc::channel(16);
        client.start_track_devices(fake.clone(), 5037, tx1);
        let ev1 = tokio::time::timeout(Duration::from_secs(3), rx1.recv())
            .await
            .expect("ev1 timeout")
            .expect("ev1");
        assert_eq!(ev1.epoch, 0);
        let eof = tokio::time::timeout(Duration::from_secs(3), rx1.recv())
            .await
            .expect("eof timeout")
            .expect("eof");
        assert!(eof.restarted);
        assert!(eof.epoch >= 1);
        assert!(eof.suppress_auto_mirror);

        // Stop stream 1 and restart on a new port; persisted state MUST survive!
        client.stop_track_devices();
        let st = client.track_state();
        assert!(st.epoch >= 1 && st.suppress_auto_mirror, "lost track state: {st:?}");

        let (tx2, mut rx2) = mpsc::channel(16);
        client.start_track_devices(fake, 5038, tx2);
        let ev2 = tokio::time::timeout(Duration::from_secs(4), rx2.recv())
            .await
            .expect("ev2 timeout")
            .expect("ev2");
        assert!(!ev2.restarted);
        assert!(ev2.epoch >= eof.epoch, "epoch regressed: {} < {}", ev2.epoch, eof.epoch);
        assert!(!ev2.suppress_auto_mirror);
        assert!(!ev2.allow_auto_mirror, "false auto-mirror on port-change baseline!");
        client.stop_track_devices();
    });
    let log = fs::read_to_string(&log_file).expect("log");
    assert!(log.contains("-P 5037") && log.contains("-P 5038"), "log={log}");
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn sigpipe_default_disposition_does_not_kill_host_process() {
    if std::env::var_os("AMIRROR_SIGPIPE_INNER").is_some() {
        // Set SIG_DFL AFTER Rust stdlib startup so SIGPIPE is genuinely default disposition.
        unsafe {
            let prev = libc::signal(libc::SIGPIPE, libc::SIG_DFL);
            assert_ne!(prev, libc::SIG_ERR);
        }
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("rt");
        rt.block_on(async {
            let dir = temp_dir("sigpipe_inner");
            let prop_fake = write_fake_adb(&dir, "adb_prop", "#!/bin/sh\nprintf 'ok\\0'\nexit 0\n");
            let (mut conn, data) = PropertyConnection::open(
                prop_fake,
                5037,
                vec!["-s".to_string(), "R3CR".to_string()],
                "echo ok",
                1,
                Duration::from_secs(3),
            )
            .await
            .expect("open prop");
            assert_eq!(data, b"ok\0");
            tokio::time::sleep(Duration::from_millis(80)).await;
            assert!(!conn.responds(Duration::from_secs(1)).await);
            conn.close().await;

            let dead_fake = write_fake_adb(&dir, "adb_dead", "#!/bin/sh\nexit 0\n");
            let mut req = AdbRequest::new(dead_fake, 5037, vec!["pair".to_string()]);
            req.stdin_data = Some(vec![b'x'; 1_048_576]);
            req.timeout = Duration::from_secs(5);
            let resp = amirror_adb::exec_adb(&req).await;
            assert_eq!(resp.status, Some(0));
            let _ = fs::remove_dir_all(&dir);
        });
        return;
    }

    let exe = std::env::current_exe().expect("current_exe");
    let status = std::process::Command::new(exe)
        .arg("--exact")
        .arg("sigpipe_default_disposition_does_not_kill_host_process")
        .arg("--nocapture")
        .env("AMIRROR_SIGPIPE_INNER", "1")
        .status()
        .expect("spawn sigpipe child");
    assert!(
        status.success(),
        "child died under SIG_DFL SIGPIPE (status={status:?})"
    );
}

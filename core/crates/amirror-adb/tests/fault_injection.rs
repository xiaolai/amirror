//! Fault-injection tests for `amirror-adb` using disposable fake `adb` scripts.

use amirror_adb::{
    match_mdns_guid, parse_mdns_services, parse_wifi_qr_payload, AdbClient, AdbRequest,
    MdnsServiceKind,
};
use amirror_proto::track::{TrackFrameEvent, TrackFrameParser};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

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
         # Emit 256 KiB to stdout and 96 KiB to stderr concurrently\n\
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
async fn reverse_cleanup_removes_only_stale_am_prefix() {
    let dir = temp_dir("reverse");
    let log_file = dir.join("rm.log");
    let script = format!(
        "#!/bin/sh\n\
         case \"$*\" in\n\
           *\"reverse --list\"*)\n\
             printf 'R3CR1234 localabstract:scrcpy_12345678 tcp:27183\\n'\n\
             printf 'R3CR1234 localabstract:scrcpy_am_11111111 tcp:27184\\n'\n\
             printf 'R3CR1234 localabstract:scrcpy_am_abcdef01 tcp:27185\\n'\n\
             printf 'R3CR1234 tcp:9000 tcp:9000\\n'\n\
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
async fn adbd_restart_snapshot_drop_and_reappear_suppresses_auto_mirror() {
    let mut parser = TrackFrameParser::new();
    let frame1 = "0010R3CR1234\tdevice\n";
    let ev1 = parser.feed(frame1.as_bytes());
    assert_eq!(ev1.len(), 1);
    assert!(matches!(
        &ev1[0],
        TrackFrameEvent::Snapshot {
            device_count: 1,
            epoch: 0,
            suppress_auto_mirror: false,
            allow_auto_mirror: true,
            ..
        }
    ));

    // Snapshot collapses to empty (0000) -> epoch bumps to 1, suppression enabled.
    let ev2 = parser.feed(b"0000");
    assert!(matches!(
        &ev2[0],
        TrackFrameEvent::Snapshot {
            device_count: 0,
            epoch: 1,
            suppress_auto_mirror: true,
            allow_auto_mirror: false,
            ..
        }
    ));

    // Intermediate empty frame stays suppressed.
    let ev3 = parser.feed(b"0000");
    assert!(matches!(
        &ev3[0],
        TrackFrameEvent::Snapshot {
            device_count: 0,
            epoch: 1,
            suppress_auto_mirror: true,
            allow_auto_mirror: false,
            ..
        }
    ));

    // Existing phone reappears -> baseline re-established, NO false auto-mirror!
    let ev4 = parser.feed(frame1.as_bytes());
    assert!(matches!(
        &ev4[0],
        TrackFrameEvent::Snapshot {
            device_count: 1,
            epoch: 1,
            suppress_auto_mirror: false,
            allow_auto_mirror: false,
            ..
        }
    ));

    // Genuine second phone plugs in -> auto-mirror ALLOWED!
    let two = "R3CR1234\tdevice\nR3CR5678\tdevice\n";
    let frame2 = format!("{:04x}{two}", two.len());
    let ev5 = parser.feed(frame2.as_bytes());
    assert!(matches!(
        &ev5[0],
        TrackFrameEvent::Snapshot {
            device_count: 2,
            epoch: 1,
            suppress_auto_mirror: false,
            allow_auto_mirror: true,
            ..
        }
    ));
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

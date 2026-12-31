//! Pure, panic-free parsers and validators for `adb` CLI outputs and endpoints.
//!
//! Single source of truth shared across macOS, Windows, and Linux shells via `amirror-ffi`.

use serde::{Deserialize, Serialize};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::str::FromStr;

pub const DEFAULT_WIFI_ADB_PORT: u16 = 5555;
pub const KEYCODE_VOLUME_MUTE: u32 = 164;
pub const REMOTE_SUBMIX_ZERO_VOLUME_WARNING: &str =
    "Android remote audio volume is 0 — press ⌥⌘↑ while audio plays or switch Audio Source to Playback in Settings.";
pub const REMOTE_SUBMIX_LOW_VOLUME_WARNING: &str =
    "Android remote audio volume is very low — press ⌥⌘↑ while audio plays, or on Android 13+ switch Audio Source to Playback (App Audio) in Settings.";
pub const REMOTE_SUBMIX_LOW_VOLUME_LEGACY_WARNING: &str =
    "Android remote audio volume is very low — press ⌥⌘↑ while audio plays to raise media volume.";
pub const UNAUTHORIZED_BANNER_MESSAGE: &str =
    "Device detected (unauthorized) — tap Allow USB debugging on your phone, then click Refresh.";
const MAX_HANDOFF_URL_LEN: usize = 4096;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdbDeviceRow {
    pub serial: String,
    pub state: String,
    pub online: bool,
    pub unauthorized: bool,
    pub model: Option<String>,
    pub product: Option<String>,
    pub transport_id: Option<String>,
    pub display_name: String,
    pub is_wifi: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct BatteryInfo {
    pub level: Option<u8>,
    pub charging: bool,
    pub status: Option<i32>,
    pub wireless_powered: bool,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteSubmixAudioState {
    pub found: bool,
    pub muted: bool,
    pub min: i32,
    pub max: i32,
    pub speaker_volume: Option<i32>,
    pub remote_submix_volume: Option<i32>,
    pub should_attempt_unmute: bool,
    pub is_remote_submix_zero: bool,
    pub is_remote_submix_low: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WifiConnectStatus {
    Connected,
    Unauthorized,
    Failed,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct WifiConnectResult {
    pub status: WifiConnectStatus,
    pub message: String,
}

/// Parses `adb devices -l` output into structured rows.
pub fn parse_adb_devices(output: &str) -> Vec<AdbDeviceRow> {
    let mut rows = Vec::new();
    for raw_line in output.lines() {
        let line = raw_line.trim();
        if line.is_empty()
            || line
                .as_bytes()
                .get(..15)
                .is_some_and(|p| p.eq_ignore_ascii_case(b"list of devices"))
            || line.starts_with('*')
        {
            continue;
        }
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 2 {
            continue;
        }
        let serial = parts[0];
        let (state, meta_start) = if parts.len() >= 3
            && parts[1].eq_ignore_ascii_case("no")
            && parts[2].eq_ignore_ascii_case("permissions")
        {
            ("no permissions", 3)
        } else {
            (parts[1], 2)
        };
        let online = state.eq_ignore_ascii_case("device");
        let unauthorized = state.eq_ignore_ascii_case("unauthorized");
        let mut model: Option<String> = None;
        let mut product: Option<String> = None;
        let mut transport_id: Option<String> = None;

        for token in &parts[meta_start..] {
            if let Some(val) = token.strip_prefix("model:") {
                if !val.is_empty() {
                    model = Some(val.to_string());
                }
            } else if let Some(val) = token.strip_prefix("product:") {
                if !val.is_empty() {
                    product = Some(val.to_string());
                }
            } else if let Some(val) = token.strip_prefix("transport_id:") {
                if !val.is_empty() {
                    transport_id = Some(val.to_string());
                }
            }
        }

        let display_name = model
            .as_deref()
            .map(|m| m.replace('_', " "))
            .unwrap_or_else(|| serial.to_string());
        let is_wifi = serial.contains(':') || serial.contains("_adb-tls-connect");

        rows.push(AdbDeviceRow {
            serial: serial.to_string(),
            state: state.to_string(),
            online,
            unauthorized,
            model,
            product,
            transport_id,
            display_name,
            is_wifi,
        });
    }
    rows
}

/// Parses `adb shell dumpsys battery` output.
///
/// Honors Android `BatteryManager.BATTERY_STATUS_NOT_CHARGING` (`status == 4`), which
/// overrides `powered == true` on charge-limited plugged-in phones.
pub fn parse_battery_dumpsys(output: &str) -> BatteryInfo {
    let mut level: Option<u8> = None;
    let mut ac_powered = false;
    let mut usb_powered = false;
    let mut wireless_powered = false;
    let mut status: Option<i32> = None;

    for raw in output.lines() {
        let line = raw.trim();
        if let Some(v) = line.strip_prefix("level:") {
            if let Ok(n) = v.trim().parse::<i32>() {
                if (0..=100).contains(&n) {
                    level = Some(n as u8);
                }
            }
        } else if let Some(v) = line.strip_prefix("AC powered:") {
            ac_powered = v.trim().eq_ignore_ascii_case("true");
        } else if let Some(v) = line.strip_prefix("USB powered:") {
            usb_powered = v.trim().eq_ignore_ascii_case("true");
        } else if let Some(v) = line.strip_prefix("Wireless powered:") {
            wireless_powered = v.trim().eq_ignore_ascii_case("true");
        } else if let Some(v) = line.strip_prefix("status:") {
            if let Ok(s) = v.trim().parse::<i32>() {
                status = Some(s);
            }
        }
    }

    let powered = ac_powered || usb_powered || wireless_powered;
    let charging = if status == Some(4) {
        false
    } else {
        powered || matches!(status, Some(2 | 5))
    };

    BatteryInfo {
        level,
        charging,
        status,
        wireless_powered,
    }
}

/// Parses Android `dumpsys audio` `STREAM_MUSIC:` state for `remote_submix` and `speaker` volumes.
///
/// Mirrors `RemoteSubmixVolumeHelper.parseStreamMusic` (on Android 17 `AudioHardening`,
/// `cmd media_session volume --set` from uid 2000 is ignored; only `input keyevent 164` unmutes).
pub fn parse_remote_submix_audio_state(output: &str) -> RemoteSubmixAudioState {
    let mut in_stream_music = false;
    let mut saw_block = false;
    let mut muted: Option<bool> = None;
    let mut min_vol = 0i32;
    let mut max_vol = 0i32;
    let mut speaker_vol: Option<i32> = None;
    let mut remote_submix_vol: Option<i32> = None;

    for raw_line in output.lines() {
        let trimmed = raw_line.trim();
        if !in_stream_music {
            if trimmed == "- STREAM_MUSIC:" || trimmed == "STREAM_MUSIC:" {
                in_stream_music = true;
                saw_block = true;
            }
            continue;
        }
        if trimmed.is_empty() {
            continue;
        }
        let stripped = trimmed
            .strip_prefix('-')
            .map(str::trim)
            .unwrap_or(trimmed);
        if stripped.starts_with("STREAM_") && stripped.ends_with(':') {
            break;
        }
        let Some((raw_key, raw_val)) = trimmed.split_once(':') else {
            continue;
        };
        let key = raw_key.trim().to_ascii_lowercase();
        let value = raw_val.trim();
        match key.as_str() {
            "muted" => {
                if value.eq_ignore_ascii_case("true") {
                    muted = Some(true);
                } else if value.eq_ignore_ascii_case("false") {
                    muted = Some(false);
                }
            }
            "min" => {
                if let Ok(parsed) = value.parse::<i32>() {
                    min_vol = parsed;
                }
            }
            "max" => {
                if let Ok(parsed) = value.parse::<i32>() {
                    max_vol = parsed;
                }
            }
            "current" => {
                for entry in value.split(',') {
                    let segment = entry.trim();
                    if let Some(v) = extract_device_volume("(speaker)", segment) {
                        speaker_vol = Some(v);
                    } else if let Some(v) = extract_device_volume("(remote_submix)", segment) {
                        remote_submix_vol = Some(v);
                    }
                }
            }
            _ => {}
        }
    }

    if !saw_block || (muted.is_none() && speaker_vol.is_none() && remote_submix_vol.is_none()) {
        return RemoteSubmixAudioState::default();
    }
    let muted = muted.unwrap_or(false);
    let is_remote_submix_zero = remote_submix_vol == Some(0);
    let is_remote_submix_low = remote_submix_vol
        .is_some_and(|v| v <= 0 || (max_vol >= 15 && i64::from(v) * 4 <= i64::from(max_vol)));
    RemoteSubmixAudioState {
        found: true,
        muted,
        min: min_vol,
        max: max_vol,
        speaker_volume: speaker_vol,
        remote_submix_volume: remote_submix_vol,
        should_attempt_unmute: muted && speaker_vol.unwrap_or(0) > 0,
        is_remote_submix_zero,
        is_remote_submix_low,
    }
}

fn extract_device_volume(tag: &str, segment: &str) -> Option<i32> {
    let lower = segment.to_ascii_lowercase();
    let idx = lower.find(tag)?;
    let after_tag = &segment[idx + tag.len()..];
    let (_, num_part) = after_tag.split_once(':')?;
    num_part.trim().parse::<i32>().ok()
}

/// Validates and normalizes a Wi-Fi ADB endpoint (`host`, `host:port`, `[ipv6]`, or `[ipv6]:port`).
///
/// Passing `default_port == 0` requires an explicit port in `input` (used for Android 11+ `adb pair`).
pub fn normalize_wifi_adb_endpoint(input: &str, default_port: u16) -> Result<String, String> {
    normalize_wifi_adb_endpoint_opts(input, default_port, false)
}

/// Validates and normalizes a Wi-Fi ADB endpoint with strict IPv4 checks and optional loopback/unspecified rejection.
pub fn normalize_wifi_adb_endpoint_opts(
    input: &str,
    default_port: u16,
    reject_loopback: bool,
) -> Result<String, String> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Err(if default_port == 0 {
            "Enter the pairing IP:port shown in Wireless debugging.".to_string()
        } else {
            "Enter a device IP address or hostname.".to_string()
        });
    }
    if trimmed.starts_with('-') {
        return Err("Host must not start with '-'.".to_string());
    }
    if trimmed.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("Endpoint must not contain whitespace or control characters.".to_string());
    }

    if let Some(rest) = trimmed.strip_prefix('[') {
        let Some(close_idx) = rest.find(']') else {
            return Err("Invalid IPv6 endpoint format. Use [ipv6]:port.".to_string());
        };
        let ipv6 = &rest[..close_idx];
        if ipv6.is_empty()
            || ipv6.len() > 45
            || !ipv6.contains(':')
            || !ipv6.bytes().all(|b| b.is_ascii_hexdigit() || b == b':')
        {
            return Err("Invalid IPv6 address inside brackets.".to_string());
        }
        let parsed_v6 = ipv6
            .parse::<Ipv6Addr>()
            .map_err(|_| "Invalid IPv6 address inside brackets.".to_string())?;
        if reject_loopback {
            let mapped_bad = parsed_v6
                .to_ipv4_mapped()
                .is_some_and(|v4| v4.is_loopback() || v4.is_unspecified());
            if parsed_v6.is_loopback() || parsed_v6.is_unspecified() || mapped_bad {
                return Err("Loopback or unspecified endpoints are not allowed.".to_string());
            }
        }
        let remainder = &rest[close_idx + 1..];
        if remainder.is_empty() {
            if default_port == 0 {
                return Err(
                    "Enter the pairing port after the IPv6 address (e.g. [::1]:37099).".to_string(),
                );
            }
            return Ok(format!("[{ipv6}]:{default_port}"));
        }
        let Some(port_part) = remainder.strip_prefix(':') else {
            return Err("Invalid IPv6 endpoint format. Use [ipv6]:port.".to_string());
        };
        let port = parse_wifi_adb_port(port_part)?;
        return Ok(format!("[{ipv6}]:{port}"));
    }

    if let Some((host, port_part)) = trimmed.split_once(':') {
        if port_part.contains(':') {
            return Err("Use [ipv6]:port format for IPv6 addresses.".to_string());
        }
        validate_wifi_adb_host(host, reject_loopback)?;
        let port = parse_wifi_adb_port(port_part)?;
        return Ok(format!("{host}:{port}"));
    }

    validate_wifi_adb_host(trimmed, reject_loopback)?;
    if default_port == 0 {
        return Err(
            "Enter the pairing IP:port shown in Wireless debugging (port required).".to_string(),
        );
    }
    Ok(format!("{trimmed}:{default_port}"))
}

fn validate_wifi_adb_host(host: &str, reject_loopback: bool) -> Result<(), String> {
    if host.is_empty() || host.len() > 253 {
        return Err("Enter a valid IP address or hostname.".to_string());
    }
    if host.starts_with('-') || host.starts_with('.') || host.contains("..") {
        return Err("Host contains invalid leading or repeated punctuation.".to_string());
    }
    if !host
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return Err("Host contains unsupported or unsafe characters.".to_string());
    }
    let host_no_dot = host.trim_end_matches('.');
    if !host_no_dot.is_empty()
        && host_no_dot
            .split('.')
            .all(|label| !label.is_empty() && label.bytes().all(|b| b.is_ascii_digit()))
    {
        let ipv4 =
            Ipv4Addr::from_str(host_no_dot).map_err(|_| "Invalid IPv4 address.".to_string())?;
        if reject_loopback && (ipv4.is_loopback() || ipv4.is_unspecified()) {
            return Err("Loopback or unspecified endpoints are not allowed.".to_string());
        }
    } else if reject_loopback {
        let lower = host_no_dot.to_ascii_lowercase();
        if lower == "localhost" || lower.ends_with(".localhost") {
            return Err("Loopback or unspecified endpoints are not allowed.".to_string());
        }
    }
    Ok(())
}

fn parse_wifi_adb_port(port_part: &str) -> Result<u16, String> {
    if port_part.is_empty()
        || port_part.len() > 5
        || !port_part.bytes().all(|b| b.is_ascii_digit())
    {
        return Err("Port must contain digits only (1–65535).".to_string());
    }
    let port: u16 = port_part
        .parse()
        .map_err(|_| "Port must be between 1 and 65535.".to_string())?;
    if port == 0 {
        return Err("Port must be between 1 and 65535.".to_string());
    }
    Ok(port)
}

/// Validates an Android 11+ Wireless Debugging pairing code (exact 6 ASCII digits after stripping spaces/hyphens).
pub fn validate_pairing_code(input: &str) -> Result<String, String> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Err("Enter the 6-digit Wi-Fi pairing code.".to_string());
    }
    let mut digits = String::with_capacity(6);
    for ch in trimmed.chars() {
        if ch == ' ' || ch == '-' {
            continue;
        }
        if !ch.is_ascii_digit() {
            return Err(
                "Pairing code must contain exactly 6 digits (spaces or hyphens allowed)."
                    .to_string(),
            );
        }
        if digits.len() == 6 {
            return Err("Pairing code must contain exactly 6 digits.".to_string());
        }
        digits.push(ch);
    }
    if digits.len() != 6 {
        return Err("Pairing code must contain exactly 6 digits.".to_string());
    }
    Ok(digits)
}

/// Validates an Android 11+ Wireless Debugging pairing code (6-digit manual code),
/// or when `allow_qr_password == true`, accepts only a 6-digit manual code OR an exact
/// 16-character ASCII hex QR pairing password (strictly no whitespace or control chars).
pub fn validate_pairing_code_opts(input: &str, allow_qr_password: bool) -> Result<String, String> {
    if !allow_qr_password {
        return validate_pairing_code(input);
    }
    if input.is_empty() {
        return Err("Enter the 6-digit pairing code or 16-hex QR pairing password.".to_string());
    }
    if input.chars().any(|c| c.is_control()) {
        return Err("Pairing code must not contain control characters.".to_string());
    }
    if input.len() == 16 && input.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Ok(input.to_string());
    }
    if let Ok(code) = validate_pairing_code(input) {
        return Ok(code);
    }
    Err("Pairing code must be 6 digits or an exact 16-character hex QR password.".to_string())
}

/// Classifies `adb connect` output (`adb connect` often exits `0` on auth or socket errors).
pub fn classify_adb_connect_output(stdout: &str, stderr: &str, exit_code: i32) -> WifiConnectResult {
    let combined = format!("{stdout}\n{stderr}");
    let lower = combined.to_ascii_lowercase();
    let trimmed_msg = first_non_empty_line(stdout, stderr);

    if lower.contains("failed to authenticate") || lower.contains("unauthorized") {
        return WifiConnectResult {
            status: WifiConnectStatus::Unauthorized,
            message: UNAUTHORIZED_BANNER_MESSAGE.to_string(),
        };
    }

    if lower.contains("failed to connect")
        || lower.contains("cannot connect")
        || lower.contains("unable to connect")
        || lower.contains("connection refused")
        || lower.contains("connection timed out")
        || lower.contains("timed out")
        || lower.contains("no route to host")
        || lower.contains("protocol fault")
    {
        return WifiConnectResult {
            status: WifiConnectStatus::Failed,
            message: trimmed_msg.unwrap_or_else(|| format!("adb connect failed (exit {exit_code})")),
        };
    }

    if exit_code == 0 {
        for raw_line in combined.lines() {
            let line = raw_line.trim();
            let line_lower = line.to_ascii_lowercase();
            if line_lower.starts_with("connected to ")
                || line_lower.starts_with("already connected to ")
            {
                return WifiConnectResult {
                    status: WifiConnectStatus::Connected,
                    message: line.to_string(),
                };
            }
        }
    }

    WifiConnectResult {
        status: WifiConnectStatus::Failed,
        message: trimmed_msg.unwrap_or_else(|| format!("adb connect failed (exit {exit_code})")),
    }
}

/// Returns `true` only when `adb pair` exited `0`, reported no failure strings, and printed `"successfully paired"`.
pub fn is_adb_pair_output_success(stdout: &str, stderr: &str, exit_code: i32) -> bool {
    if exit_code != 0 {
        return false;
    }
    let lower = format!("{stdout}\n{stderr}").to_ascii_lowercase();
    if lower.contains("failed:")
        || lower.contains("failed to ")
        || lower.contains("wrong password")
        || lower.contains("unable to ")
        || lower.contains("cannot ")
        || lower.contains("error:")
        || lower.contains("protocol fault")
        || lower.contains("connection refused")
        || lower.contains("timed out")
    {
        return false;
    }
    lower.contains("successfully paired")
}

/// Validates a URL for phone handoff via `am start -a android.intent.action.VIEW -d <url>`.
///
/// Enforces an `http://` or `https://` scheme allowlist with a non-empty host (not starting
/// with `-`) and rejects whitespace/control characters while preserving RFC 3986 query/path
/// characters (including `&` and `'`). Callers passing the URL through `adb shell` must
/// quote it with `amirror_scrcpy::shell_single_quote`.
pub fn validate_handoff_url(url: &str) -> Result<String, String> {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        return Err("Enter an http:// or https:// URL.".to_string());
    }
    if trimmed.len() > MAX_HANDOFF_URL_LEN {
        return Err("URL exceeds maximum allowed length.".to_string());
    }
    if trimmed.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("URL must not contain whitespace or control characters.".to_string());
    }
    let rest = if trimmed
        .as_bytes()
        .get(..7)
        .is_some_and(|p| p.eq_ignore_ascii_case(b"http://"))
    {
        &trimmed[7..]
    } else if trimmed
        .as_bytes()
        .get(..8)
        .is_some_and(|p| p.eq_ignore_ascii_case(b"https://"))
    {
        &trimmed[8..]
    } else {
        return Err("Only http:// and https:// URLs are allowed.".to_string());
    };
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() {
        return Err("URL must include a valid host.".to_string());
    }
    // Reject bare userinfo@ without a host or leading '-' hostnames.
    let host_port = authority
        .rsplit_once('@')
        .map(|(_, hp)| hp)
        .unwrap_or(authority);
    if host_port.is_empty() || host_port.starts_with('-') {
        return Err("URL must include a valid host.".to_string());
    }
    let host = if let Some(after_open) = host_port.strip_prefix('[') {
        let Some(close_idx) = after_open.find(']') else {
            return Err("Invalid IPv6 host in URL.".to_string());
        };
        let ipv6 = &after_open[..close_idx];
        if ipv6.parse::<Ipv6Addr>().is_err() {
            return Err("Invalid IPv6 host in URL.".to_string());
        }
        let rem = &after_open[close_idx + 1..];
        if !rem.is_empty() {
            let Some(port_part) = rem.strip_prefix(':') else {
                return Err("Invalid port in URL.".to_string());
            };
            parse_wifi_adb_port(port_part)?;
        }
        ipv6
    } else if let Some((h, port_part)) = host_port.split_once(':') {
        if port_part.contains(':') {
            return Err("Use [ipv6] notation for IPv6 URL hosts.".to_string());
        }
        parse_wifi_adb_port(port_part)?;
        h
    } else {
        host_port
    };
    if host.is_empty() {
        return Err("URL must include a valid host.".to_string());
    }
    Ok(trimmed.to_string())
}

/// Validates an adb device serial argument against empty strings, leading `-` flag injection,
/// and whitespace/control characters.
pub fn validate_adb_serial_arg(serial: &str) -> Result<String, String> {
    let trimmed = serial.trim();
    if trimmed.is_empty() {
        return Err("Device serial must not be empty.".to_string());
    }
    if trimmed.starts_with('-') {
        return Err("Device serial must not start with '-'.".to_string());
    }
    if trimmed.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err("Device serial must not contain whitespace or control characters.".to_string());
    }
    Ok(trimmed.to_string())
}

fn first_non_empty_line(stdout: &str, stderr: &str) -> Option<String> {
    stderr
        .lines()
        .chain(stdout.lines())
        .map(str::trim)
        .find(|l| !l.is_empty())
        .map(ToString::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_adb_devices_handles_states_metadata_and_wifi() {
        let raw = "\
* daemon not running; starting now at tcp:5037
List of devices attached
R3CR1234ABC\tdevice usb:1-1 product:dm3q model:Pixel_10a device:dm3q transport_id:1
192.0.2.50:5555\tunauthorized product:husky model:Pixel_8_Pro transport_id:2
adb-XYZ._adb-tls-connect._tcp\tdevice model:Galaxy_S24 transport_id:3
198.51.100.7:5555\toffline transport_id:4
SERIALREC01\trecovery
NOPE12345\tno permissions (missing udev rules?) usb:1-2 transport_id:10
malformed_only_one_token
";
        let rows = parse_adb_devices(raw);
        assert_eq!(rows.len(), 6);

        assert_eq!(rows[0].serial, "R3CR1234ABC");
        assert_eq!(rows[0].state, "device");
        assert!(rows[0].online);
        assert!(!rows[0].unauthorized);
        assert_eq!(rows[0].model.as_deref(), Some("Pixel_10a"));
        assert_eq!(rows[0].product.as_deref(), Some("dm3q"));
        assert_eq!(rows[0].transport_id.as_deref(), Some("1"));
        assert_eq!(rows[0].display_name, "Pixel 10a");
        assert!(!rows[0].is_wifi);

        assert_eq!(rows[1].serial, "192.0.2.50:5555");
        assert!(!rows[1].online);
        assert!(rows[1].unauthorized);
        assert!(rows[1].is_wifi);
        assert_eq!(rows[1].display_name, "Pixel 8 Pro");

        assert_eq!(rows[2].serial, "adb-XYZ._adb-tls-connect._tcp");
        assert!(rows[2].online);
        assert!(rows[2].is_wifi);
        assert_eq!(rows[2].display_name, "Galaxy S24");

        assert_eq!(rows[3].state, "offline");
        assert!(!rows[3].online);
        assert!(!rows[3].unauthorized);
        assert!(rows[3].is_wifi);
        assert_eq!(rows[3].display_name, "198.51.100.7:5555");

        assert_eq!(rows[4].state, "recovery");
        assert!(!rows[4].online);
        assert!(!rows[4].is_wifi);
        assert_eq!(rows[4].model, None);

        assert_eq!(rows[5].serial, "NOPE12345");
        assert_eq!(rows[5].state, "no permissions");
        assert!(!rows[5].online);
        assert!(!rows[5].unauthorized);
        assert!(!rows[5].is_wifi);
        assert_eq!(rows[5].transport_id.as_deref(), Some("10"));
    }

    #[test]
    fn parse_battery_dumpsys_handles_status_4_and_wireless() {
        let charging = "Current Battery Service state:\n  AC powered: false\n  USB powered: true\n  Wireless powered: false\n  status: 2\n  level: 84\n";
        assert_eq!(
            parse_battery_dumpsys(charging),
            BatteryInfo {
                level: Some(84),
                charging: true,
                status: Some(2),
                wireless_powered: false,
            }
        );

        let not_charging_limited =
            "  USB powered: true\n  Wireless powered: false\n  status: 4\n  level: 80\n";
        assert_eq!(
            parse_battery_dumpsys(not_charging_limited),
            BatteryInfo {
                level: Some(80),
                charging: false,
                status: Some(4),
                wireless_powered: false,
            }
        );

        let wireless = "  Wireless powered: true\n  status: 2\n  level: 55\n";
        assert_eq!(
            parse_battery_dumpsys(wireless),
            BatteryInfo {
                level: Some(55),
                charging: true,
                status: Some(2),
                wireless_powered: true,
            }
        );

        let wireless_no_status = "  Wireless powered: true\n  level: 62\n";
        assert_eq!(
            parse_battery_dumpsys(wireless_no_status),
            BatteryInfo {
                level: Some(62),
                charging: true,
                status: None,
                wireless_powered: true,
            }
        );

        let missing = "  status: 3\n  level: 999\n";
        assert_eq!(
            parse_battery_dumpsys(missing),
            BatteryInfo {
                level: None,
                charging: false,
                status: Some(3),
                wireless_powered: false,
            }
        );
    }

    #[test]
    fn normalize_wifi_adb_endpoint_validates_and_rejects_injection() {
        assert_eq!(
            normalize_wifi_adb_endpoint(" 192.0.2.10 ", 5555).unwrap(),
            "192.0.2.10:5555"
        );
        assert_eq!(
            normalize_wifi_adb_endpoint("phone.example.test", 5555).unwrap(),
            "phone.example.test:5555"
        );
        assert_eq!(
            normalize_wifi_adb_endpoint("198.51.100.9:37099", 0).unwrap(),
            "198.51.100.9:37099"
        );
        assert_eq!(
            normalize_wifi_adb_endpoint("[2001:db8::1]:37099", 5555).unwrap(),
            "[2001:db8::1]:37099"
        );
        assert_eq!(
            normalize_wifi_adb_endpoint("[2001:db8::1]", 5555).unwrap(),
            "[2001:db8::1]:5555"
        );

        for bad in [
            "",
            "   ",
            "-H 192.0.2.1",
            "--version",
            "192.0.2.1;id",
            "192.0.2.1$(whoami)",
            "192.0.2.1:0",
            "192.0.2.1:65536",
            "192.0.2.1:abc",
            "192.0.2.1\n5555",
            "192.0.2.1 5555",
            "2001:db8::1",
            "[::::]:5555",
            "[2001:db8::1",
            "..example.test",
        ] {
            assert!(
                normalize_wifi_adb_endpoint(bad, 5555).is_err(),
                "expected reject for {bad:?}"
            );
        }
        assert!(normalize_wifi_adb_endpoint("192.0.2.10", 0).is_err());
        assert!(normalize_wifi_adb_endpoint("[2001:db8::1]", 0).is_err());

        // Strict IPv4 validation rejects out-of-range/incomplete/leading-zero numeric hosts.
        for bad_v4 in [
            "192.0.2.999",
            "192.0.2.999:5555",
            "192.0.2.999.",
            "192.0.2",
            "192.0.2.1.5",
            "01.02.03.04",
            "12345",
        ] {
            assert!(
                normalize_wifi_adb_endpoint(bad_v4, 5555).is_err(),
                "expected strict IPv4 reject for {bad_v4:?}"
            );
        }

        // Loopback/unspecified allowed when reject_loopback=false, rejected when true.
        assert_eq!(
            normalize_wifi_adb_endpoint_opts("127.0.0.1", 5555, false).unwrap(),
            "127.0.0.1:5555"
        );
        for loop_ep in [
            "127.0.0.1",
            "127.0.1.9:5555",
            "localhost",
            "LOCALHOST:5555",
            "localhost.",
            "sub.localhost:5555",
            "[::1]:5555",
            "[::]:5555",
            "[::ffff:127.0.0.1]:5555",
            "[::ffff:7f00:1]:5555",
            "0.0.0.0:5555",
        ] {
            assert!(
                normalize_wifi_adb_endpoint_opts(loop_ep, 5555, true).is_err(),
                "expected loopback reject for {loop_ep:?}"
            );
        }
        assert_eq!(
            normalize_wifi_adb_endpoint_opts("192.0.2.44", 5555, true).unwrap(),
            "192.0.2.44:5555"
        );
    }

    #[test]
    fn pairing_code_qr_and_remote_submix_parser() {
        assert_eq!(
            validate_pairing_code_opts("a1b2c3d4e5f60718", true).unwrap(),
            "a1b2c3d4e5f60718"
        );
        assert_eq!(
            validate_pairing_code_opts("A1B2C3D4E5F60718", true).unwrap(),
            "A1B2C3D4E5F60718"
        );
        assert_eq!(
            validate_pairing_code_opts("123 456", true).unwrap(),
            "123456"
        );
        assert!(validate_pairing_code_opts("a1b2c3d4e5f60718", false).is_err());
        for bad_qr in [
            "",
            "1234567",
            "AbCd1234",
            "0123456789abcde",
            "0123456789abcdef0",
            "g1b2c3d4e5f60718",
            "a1b2c3d4 e5f60718",
            " a1b2c3d4e5f60718",
            "a1b2c3d4e5f60718 ",
            "a1b2c3d4\ne5f60718",
            "123456\n",
            "a1b2c3d4;id",
            "a1b2c3d4-e5f6",
            &"f".repeat(64),
            &"f".repeat(65),
        ] {
            assert!(
                validate_pairing_code_opts(bad_qr, true).is_err(),
                "expected reject for QR password {bad_qr:?}"
            );
        }

        let muted = "\
Stream volumes (device):
- STREAM_VOICE_CALL:
   Muted: false
   Min: 1
   Max: 7
   Current: 2 (speaker): 5, 40000000 (default): 5
- STREAM_MUSIC:
   Muted: true
   Muted Internally: false
   Min: 0
   Max: 25
   streamVolume:18
   Current: 2 (speaker): 18, 8000 (remote_submix): 0, 40000000 (default): 12
   Devices: speaker
- STREAM_ALARM:
   Muted: false
   Min: 1
   Max: 7
   Current: 2 (speaker): 6
";
        assert_eq!(
            parse_remote_submix_audio_state(muted),
            RemoteSubmixAudioState {
                found: true,
                muted: true,
                min: 0,
                max: 25,
                speaker_volume: Some(18),
                remote_submix_volume: Some(0),
                should_attempt_unmute: true,
                is_remote_submix_zero: true,
                is_remote_submix_low: true,
            }
        );

        let low = "\
- STREAM_MUSIC:
   Muted: false
   Min: 0
   Max: 25
   Current: 2 (speaker): 18, 8000 (remote_submix): 6
";
        let s_low = parse_remote_submix_audio_state(low);
        assert!(s_low.found);
        assert!(!s_low.should_attempt_unmute);
        assert!(!s_low.is_remote_submix_zero);
        assert!(s_low.is_remote_submix_low);
        assert_eq!(s_low.remote_submix_volume, Some(6));

        let healthy = "\
- STREAM_MUSIC:
   Muted: false
   Min: 0
   Max: 25
   Current: 2 (speaker): 18, 8000 (remote_submix): 12
";
        let s_healthy = parse_remote_submix_audio_state(healthy);
        assert!(s_healthy.found);
        assert!(!s_healthy.should_attempt_unmute);
        assert!(!s_healthy.is_remote_submix_zero);
        assert!(!s_healthy.is_remote_submix_low);
        assert_eq!(s_healthy.remote_submix_volume, Some(12));

        let muted_spk_zero = "\
- STREAM_MUSIC:
   Muted: true
   Min: 0
   Max: 25
   Current: 2 (speaker): 0, 8000 (remote_submix): 0
";
        let s_zero = parse_remote_submix_audio_state(muted_spk_zero);
        assert!(s_zero.found);
        assert!(!s_zero.should_attempt_unmute);
        assert!(s_zero.is_remote_submix_zero);

        assert!(!parse_remote_submix_audio_state("").found);
        assert!(!parse_remote_submix_audio_state("garbage output").found);
        assert!(!parse_remote_submix_audio_state("- STREAM_MUSIC:\n   Devices: speaker\n").found);
    }

    #[test]
    fn pairing_code_connect_and_pair_classifiers() {
        assert_eq!(validate_pairing_code("123 456").unwrap(), "123456");
        assert_eq!(validate_pairing_code("12-34-56").unwrap(), "123456");
        for bad in ["", "12345", "1234567", "12345a", "12;345"] {
            assert!(validate_pairing_code(bad).is_err(), "expected reject for {bad:?}");
        }

        assert_eq!(
            classify_adb_connect_output("connected to 192.0.2.50:5555\n", "", 0).status,
            WifiConnectStatus::Connected
        );
        assert_eq!(
            classify_adb_connect_output("already connected to 192.0.2.50:5555\n", "", 0).status,
            WifiConnectStatus::Connected
        );
        assert_eq!(
            classify_adb_connect_output("failed to authenticate to 192.0.2.50:5555\n", "", 0).status,
            WifiConnectStatus::Unauthorized
        );
        assert_eq!(
            classify_adb_connect_output("cannot connect to 192.0.2.50:5555: Connection refused", "", 0).status,
            WifiConnectStatus::Failed
        );
        assert_eq!(
            classify_adb_connect_output("connected to 192.0.2.50:5555", "", 1).status,
            WifiConnectStatus::Failed
        );

        assert!(is_adb_pair_output_success(
            "Successfully paired to 192.0.2.50:37099 [guid=adb-XYZ]\n",
            "",
            0
        ));
        assert!(!is_adb_pair_output_success("Failed: Wrong password or connection was dropped.", "", 0));
        assert!(!is_adb_pair_output_success("Successfully paired", "", 1));
    }

    #[test]
    fn validate_handoff_url_enforces_scheme_and_allows_rfc3986_query() {
        assert_eq!(
            validate_handoff_url("  https://example.test/docs/page?q=1  ").unwrap(),
            "https://example.test/docs/page?q=1"
        );
        assert_eq!(
            validate_handoff_url(" https://example.com/a?b=1&c='x' ").unwrap(),
            "https://example.com/a?b=1&c='x'"
        );
        assert_eq!(
            validate_handoff_url("HTTP://192.0.2.20:8080/status").unwrap(),
            "HTTP://192.0.2.20:8080/status"
        );
        assert_eq!(
            validate_handoff_url("https://[2001:db8::1]:8443/path").unwrap(),
            "https://[2001:db8::1]:8443/path"
        );

        for bad in [
            "",
            "ftp://example.test/file",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "intent://scan/#Intent;end",
            "https://",
            "https:///no-host",
            "https://example.test/a b",
            "https://example.test/a\nb",
            "https://example.test/\x07bell",
            "https://-badhost.example.test/",
            "https://[::::]/bad",
            "https://example.test:99999/",
        ] {
            assert!(
                validate_handoff_url(bad).is_err(),
                "expected reject for {bad:?}"
            );
        }
    }
}

//! Shared Linux GNOME UI state models backed by Spina-generated defaults.

#[allow(dead_code)]
pub mod spina_defaults {
    include!("../../generated/spina_defaults.rs");
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct BatteryInfo {
    pub level: i32,
    pub charging: bool,
}

impl BatteryInfo {
    pub fn label(self) -> String {
        if self.charging {
            format!("{}% • Charging", self.level)
        } else {
            format!("{}%", self.level)
        }
    }
}

/// Parses `adb shell dumpsys battery` output. Returns `None` if level is absent/invalid.
pub fn parse_dumpsys_battery(output: &str) -> Option<BatteryInfo> {
    let mut level: Option<i32> = None;
    let mut powered = false;
    let mut status = 0i32;
    for raw in output.lines() {
        let line = raw.trim();
        if let Some(v) = line.strip_prefix("level:") {
            if let Ok(n) = v.trim().parse::<i32>() {
                if (0..=100).contains(&n) {
                    level = Some(n);
                }
            }
        } else if let Some(v) = line
            .strip_prefix("AC powered:")
            .or_else(|| line.strip_prefix("USB powered:"))
            .or_else(|| line.strip_prefix("Wireless powered:"))
        {
            if v.trim().eq_ignore_ascii_case("true") {
                powered = true;
            }
        } else if let Some(v) = line.strip_prefix("status:") {
            if let Ok(s) = v.trim().parse::<i32>() {
                status = s;
            }
        }
    }
    level.map(|lvl| BatteryInfo {
        level: lvl,
        // Android BatteryManager.BATTERY_STATUS_NOT_CHARGING == 4 overrides powered=true
        // on charge-limited plugged-in phones.
        charging: if status == 4 {
            false
        } else {
            powered || status == 2 || status == 5
        },
    })
}

pub const DEFAULT_WIFI_ADB_PORT: u16 = 5555;
pub const UNAUTHORIZED_BANNER_MESSAGE: &str =
    "Device detected (unauthorized) — tap Allow USB debugging on your phone, then click Refresh.";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WifiAdbConnectStatus {
    Connected,
    Unauthorized,
    Failed,
}

/// Validates and normalizes a Wi-Fi ADB endpoint (`host`, `host:port`, `[ipv6]`, or `[ipv6]:port`).
/// Passing `default_port = None` requires an explicit port (used for Android 11+ `adb pair`).
pub fn normalize_wifi_adb_endpoint(
    input: &str,
    default_port: Option<u16>,
) -> Result<String, String> {
    if default_port == Some(0) {
        return Err("Default port must be between 1 and 65535.".to_string());
    }
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Err(if default_port.is_none() {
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
        let remainder = &rest[close_idx + 1..];
        if remainder.is_empty() {
            let Some(port) = default_port else {
                return Err(
                    "Enter the pairing port after the IPv6 address (e.g. [::1]:37099).".to_string(),
                );
            };
            return Ok(format!("[{ipv6}]:{port}"));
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
        validate_wifi_adb_host(host)?;
        let port = parse_wifi_adb_port(port_part)?;
        return Ok(format!("{host}:{port}"));
    }

    validate_wifi_adb_host(trimmed)?;
    let Some(port) = default_port else {
        return Err(
            "Enter the pairing IP:port shown in Wireless debugging (port required).".to_string(),
        );
    };
    Ok(format!("{trimmed}:{port}"))
}

fn validate_wifi_adb_host(host: &str) -> Result<(), String> {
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

/// Validates an Android 11+ Wireless Debugging pairing code (6 ASCII digits; spaces/hyphens stripped).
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

/// Classifies `adb connect` output (note: `adb connect` often exits 0 on authentication or socket failure).
pub fn classify_adb_connect_output(
    stdout: &str,
    stderr: &str,
    exit_code: i32,
) -> WifiAdbConnectStatus {
    let lower = format!("{stdout}\n{stderr}").to_ascii_lowercase();
    if lower.contains("failed to authenticate") || lower.contains("unauthorized") {
        return WifiAdbConnectStatus::Unauthorized;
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
        return WifiAdbConnectStatus::Failed;
    }
    if exit_code == 0 {
        for raw_line in lower.lines() {
            let line = raw_line.trim();
            if line.starts_with("connected to ") || line.starts_with("already connected to ") {
                return WifiAdbConnectStatus::Connected;
            }
        }
    }
    WifiAdbConnectStatus::Failed
}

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

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeviceRow {
    pub serial: String,
    pub hardware_serial: Option<String>,
    pub display_name: String,
    pub transport_label: String,
    pub online: bool,
    pub resolution: String,
    pub battery: Option<BatteryInfo>,
}

impl DeviceRow {
    pub fn is_unauthorized(&self) -> bool {
        !self.online && self.transport_label.eq_ignore_ascii_case("Unauthorized")
    }

    pub fn profile_key(&self) -> Option<&str> {
        if let Some(hw) = self.hardware_serial.as_deref() {
            if is_valid_hardware_serial(hw) {
                return Some(hw);
            }
        }
        if is_valid_hardware_serial(&self.serial) {
            Some(self.serial.as_str())
        } else {
            None
        }
    }
}

/// Validates that `serial` is a stable hardware `ro.serialno` (never transient `ip:port`).
pub fn is_valid_hardware_serial(serial: &str) -> bool {
    let trimmed = serial.trim();
    if trimmed.is_empty() || trimmed.len() > 128 {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    if matches!(lower.as_str(), "null" | "unknown" | "0000000000000000") {
        return false;
    }
    if lower.starts_with("emulator-") {
        return false;
    }
    if trimmed.contains(':') || trimmed.contains("._adb") || trimmed.contains('\0') {
        return false;
    }
    trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AppPreferences {
    pub video_quality: String,
    pub target_fps: i64,
    pub audio_enabled: bool,
    pub auto_reconnect: bool,
    pub keep_phone_screen_awake: bool,
    pub direct_hid_mode: bool,
    pub clipboard_sync_mode: String,
    pub notifications_enabled: bool,
    pub notification_replies_enabled: bool,
    pub keep_running_in_tray: bool,
}

impl Default for AppPreferences {
    fn default() -> Self {
        Self {
            video_quality: spina_defaults::DEFAULT_MIRROR_VIDEO_QUALITY.to_string(),
            target_fps: spina_defaults::DEFAULT_MIRROR_FPS,
            audio_enabled: spina_defaults::DEFAULT_MIRROR_AUDIO_ENABLED,
            auto_reconnect: spina_defaults::DEFAULT_MIRROR_AUTO_RECONNECT,
            keep_phone_screen_awake: spina_defaults::DEFAULT_MIRROR_KEEP_PHONE_SCREEN_AWAKE,
            direct_hid_mode: false,
            clipboard_sync_mode: spina_defaults::DEFAULT_MIRROR_CLIPBOARD_SYNC_MODE.to_string(),
            notifications_enabled: false,
            notification_replies_enabled: false,
            keep_running_in_tray: spina_defaults::DEFAULT_APP_KEEP_RUNNING_IN_TRAY,
        }
    }
}

impl AppPreferences {
    pub fn with_all_toggles_on(mut self) -> Self {
        self.audio_enabled = true;
        self.auto_reconnect = true;
        self.keep_phone_screen_awake = true;
        self.direct_hid_mode = true;
        // Notifications, inline replies, and background tray remain PHASE-2 (disabled).
        self
    }

    pub fn clipboard_mode_label(&self) -> &'static str {
        match self.clipboard_sync_mode.as_str() {
            "off" => "Off",
            "textOnly" => "Focused (Text)",
            _ => "Focused",
        }
    }

    pub fn to_profile_json(&self) -> serde_json::Value {
        serde_json::json!({
            "mirror_video_quality": self.video_quality,
            "mirror_fps": self.target_fps,
            "mirror_audio_enabled": self.audio_enabled,
            "mirror_display_id": spina_defaults::DEFAULT_MIRROR_DISPLAY_ID,
            "mirror_auto_reconnect": self.auto_reconnect,
            "mirror_clipboard_sync_mode": self.clipboard_sync_mode,
            "mirror_keep_phone_screen_awake": self.keep_phone_screen_awake,
            "mirror_window_zoom": serde_json::Value::Null,
        })
    }

    pub fn apply_profile_json(&mut self, profile: &serde_json::Value) {
        if let Some(q) = profile.get("mirror_video_quality").and_then(|v| v.as_str()) {
            self.video_quality = q.to_string();
        }
        if let Some(fps) = profile.get("mirror_fps").and_then(|v| v.as_i64()) {
            self.target_fps = fps;
        }
        if let Some(audio) = profile.get("mirror_audio_enabled").and_then(|v| v.as_bool()) {
            self.audio_enabled = audio;
        }
        if let Some(recon) = profile.get("mirror_auto_reconnect").and_then(|v| v.as_bool()) {
            self.auto_reconnect = recon;
        }
        if let Some(awake) = profile.get("mirror_keep_phone_screen_awake").and_then(|v| v.as_bool()) {
            self.keep_phone_screen_awake = awake;
        }
        if let Some(mode) = profile.get("mirror_clipboard_sync_mode").and_then(|v| v.as_str()) {
            self.clipboard_sync_mode = mode.to_string();
        }
    }

    pub fn video_quality_index(&self) -> u32 {
        match self.video_quality.as_str() {
            "Low bandwidth" => 0,
            "High quality" => 2,
            "Native resolution" => 3,
            _ => 1,
        }
    }

    pub fn set_video_quality_index(&mut self, idx: u32) {
        self.video_quality = match idx {
            0 => "Low bandwidth",
            2 => "High quality",
            3 => "Native resolution",
            _ => "Balanced",
        }
        .to_string();
    }

    pub fn fps_index(&self) -> u32 {
        match self.target_fps {
            30 => 0,
            120 => 2,
            _ => 1,
        }
    }

    pub fn set_fps_index(&mut self, idx: u32) {
        self.target_fps = match idx {
            0 => 30,
            2 => 120,
            _ => 60,
        };
    }

    pub fn clipboard_mode_index(&self) -> u32 {
        match self.clipboard_sync_mode.as_str() {
            "off" => 0,
            "textOnly" => 1,
            _ => 2,
        }
    }

    pub fn set_clipboard_mode_index(&mut self, idx: u32) {
        self.clipboard_sync_mode = match idx {
            0 => "off",
            1 => "textOnly",
            _ => "textAndImages",
        }
        .to_string();
    }

    pub fn quality_preset_params(&self) -> (u32, u32) {
        match self.video_quality.as_str() {
            "Low bandwidth" => (1280, 4_000_000),
            "High quality" => (2560, 16_000_000),
            "Native resolution" => (4096, 24_000_000),
            _ => (1920, 8_000_000),
        }
    }
}

/// Parses `adb devices -l` stdout into normalized device rows.
pub fn parse_adb_devices(output: &str) -> Vec<DeviceRow> {
    let mut rows = Vec::new();
    for raw_line in output.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with("List of devices") || line.starts_with('*') {
            continue;
        }
        let parts: Vec<&str> = line.split_whitespace().collect();
        if parts.len() < 2 {
            continue;
        }
        let serial = parts[0];
        let (state, meta_start) = if parts.len() >= 3 && parts[1] == "no" && parts[2] == "permissions" {
            ("no permissions", 3)
        } else {
            (parts[1], 2)
        };
        let online = state == "device";
        let mut display_name = serial.to_string();
        for token in &parts[meta_start..] {
            if let Some(model) = token.strip_prefix("model:") {
                if !model.is_empty() {
                    display_name = model.replace('_', " ");
                }
            }
        }
        let is_wifi = serial.contains(':') || serial.contains("_adb-tls-connect");
        let is_emulator = serial.starts_with("emulator-");
        let transport_label = if online {
            if is_emulator {
                "Emulator".to_string()
            } else if is_wifi {
                "Wi-Fi".to_string()
            } else {
                "USB".to_string()
            }
        } else if state == "no permissions" {
            "No Permissions".to_string()
        } else {
            let mut chars = state.chars();
            match chars.next() {
                Some(first) => format!("{}{}", first.to_ascii_uppercase(), chars.as_str()),
                None => "Offline".to_string(),
            }
        };
        let hardware_serial = is_valid_hardware_serial(serial).then(|| serial.to_string());
        rows.push(DeviceRow {
            serial: serial.to_string(),
            hardware_serial,
            display_name,
            transport_label,
            online,
            resolution: if online {
                "Unknown".to_string()
            } else {
                state.to_string()
            },
            battery: None,
        });
    }
    rows
}

/// Deterministic preview devices used only when explicitly launched with `--demo`
/// for real-desktop visual verification without an attached handset.
pub fn demo_devices() -> Vec<DeviceRow> {
    vec![
        DeviceRow {
            serial: "4B190DLHN00214".to_string(),
            hardware_serial: Some("4B190DLHN00214".to_string()),
            display_name: "Pixel 10a".to_string(),
            transport_label: "USB".to_string(),
            online: true,
            resolution: "1080 × 2424".to_string(),
            battery: Some(BatteryInfo {
                level: 84,
                charging: true,
            }),
        },
        DeviceRow {
            serial: "R3CX402ABCD".to_string(),
            hardware_serial: Some("R3CX402ABCD".to_string()),
            display_name: "Galaxy S25 Ultra".to_string(),
            transport_label: "Wi-Fi".to_string(),
            online: true,
            resolution: "1440 × 3120".to_string(),
            battery: Some(BatteryInfo {
                level: 62,
                charging: false,
            }),
        },
        DeviceRow {
            serial: "ZY22K98MNP".to_string(),
            hardware_serial: Some("ZY22K98MNP".to_string()),
            display_name: "Razr 50 Ultra".to_string(),
            transport_label: "Offline".to_string(),
            online: false,
            resolution: "offline".to_string(),
            battery: None,
        },
    ]
}

#[allow(dead_code)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LauncherBackend {
    Gtk,
    Qt,
}

/// Pure mirror of launcher desktop selection rules for unit verification inside GNOME tests.
#[allow(dead_code)]
pub fn select_launcher_backend(xdg_current_desktop: Option<&str>) -> LauncherBackend {
    let lower = xdg_current_desktop.unwrap_or("").to_ascii_lowercase();
    if lower
        .split([':', ';', ' ', '/'])
        .any(|t| matches!(t.trim(), "kde" | "plasma" | "plasmawayland" | "lxqt"))
    {
        LauncherBackend::Qt
    } else {
        LauncherBackend::Gtk
    }
}

#[derive(Clone, Debug, Default)]
pub struct LaunchOptions {
    pub demo: bool,
    pub demo_h264: Option<String>,
    pub open_settings: bool,
    pub all_toggles_on: bool,
    pub color_scheme: Option<String>,
    pub width: i32,
    pub height: i32,
    pub select_device: Option<usize>,
}

impl LaunchOptions {
    pub fn parse<I: IntoIterator<Item = String>>(args: I) -> Self {
        let mut opts = Self {
            width: 1120,
            height: 720,
            ..Self::default()
        };
        for arg in args {
            if arg == "--demo" {
                opts.demo = true;
            } else if let Some(val) = arg.strip_prefix("--demo-h264=") {
                if !val.is_empty() {
                    opts.demo_h264 = Some(val.to_string());
                }
            } else if arg == "--settings" {
                opts.open_settings = true;
            } else if arg == "--all-toggles-on" {
                opts.all_toggles_on = true;
            } else if let Some(val) = arg.strip_prefix("--color-scheme=") {
                opts.color_scheme = Some(val.to_ascii_lowercase());
            } else if let Some(val) = arg.strip_prefix("--width=") {
                if let Ok(w) = val.parse::<i32>() {
                    opts.width = w.max(360);
                }
            } else if let Some(val) = arg.strip_prefix("--height=") {
                if let Ok(h) = val.parse::<i32>() {
                    opts.height = h.max(420);
                }
            } else if let Some(val) = arg.strip_prefix("--select-device=") {
                if let Ok(idx) = val.parse::<usize>() {
                    opts.select_device = Some(idx);
                }
            }
        }
        opts
    }
}

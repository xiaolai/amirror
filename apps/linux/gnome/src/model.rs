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

/// Converts a `battery` object returned by Rust core (`adb_parse_battery` or `adb_devices_list`)
/// into the thin GTK DTO. Returns `None` if `level` is absent or out of range.
pub fn battery_info_from_core_json(v: &serde_json::Value) -> Option<BatteryInfo> {
    let level = v.get("level")?.as_i64()?;
    if !(0..=100).contains(&level) {
        return None;
    }
    let charging = v.get("charging").and_then(|c| c.as_bool()).unwrap_or(false);
    Some(BatteryInfo {
        level: level as i32,
        charging,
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

pub fn wifi_connect_status_from_str(status: &str) -> WifiAdbConnectStatus {
    match status {
        "connected" => WifiAdbConnectStatus::Connected,
        "unauthorized" => WifiAdbConnectStatus::Unauthorized,
        _ => WifiAdbConnectStatus::Failed,
    }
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

    pub fn merge_into_profile_json(&self, existing: Option<&serde_json::Value>) -> serde_json::Value {
        let mut obj = existing
            .and_then(|v| v.as_object())
            .cloned()
            .unwrap_or_default();
        obj.insert(
            "mirror_video_quality".to_string(),
            serde_json::json!(self.video_quality),
        );
        obj.insert("mirror_fps".to_string(), serde_json::json!(self.target_fps));
        obj.insert(
            "mirror_audio_enabled".to_string(),
            serde_json::json!(self.audio_enabled),
        );
        obj.entry("mirror_display_id".to_string())
            .or_insert_with(|| serde_json::json!(spina_defaults::DEFAULT_MIRROR_DISPLAY_ID));
        obj.insert(
            "mirror_auto_reconnect".to_string(),
            serde_json::json!(self.auto_reconnect),
        );
        obj.insert(
            "mirror_clipboard_sync_mode".to_string(),
            serde_json::json!(self.clipboard_sync_mode),
        );
        obj.insert(
            "mirror_keep_phone_screen_awake".to_string(),
            serde_json::json!(self.keep_phone_screen_awake),
        );
        obj.insert(
            "mirror_direct_hid_mode".to_string(),
            serde_json::json!(self.direct_hid_mode),
        );
        obj.entry("mirror_window_zoom".to_string())
            .or_insert(serde_json::Value::Null);
        serde_json::Value::Object(obj)
    }

    pub fn to_profile_json(&self) -> serde_json::Value {
        self.merge_into_profile_json(None)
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
        self.direct_hid_mode = profile
            .get("mirror_direct_hid_mode")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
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

/// Converts a device row returned by Rust core (`adb_parse_devices` or `adb_devices_list`)
/// into the thin GTK DTO.
pub fn device_row_from_core_json(v: &serde_json::Value) -> Option<DeviceRow> {
    let serial = v.get("serial")?.as_str()?.to_string();
    let state = v.get("state").and_then(|s| s.as_str()).unwrap_or("offline");
    let online = v.get("online").and_then(|b| b.as_bool()).unwrap_or(false);
    let display_name = v
        .get("display_name")
        .and_then(|s| s.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(&serial)
        .to_string();
    let is_wifi = v.get("is_wifi").and_then(|b| b.as_bool()).unwrap_or(false);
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
    let hardware_serial = v
        .get("hardware_serial")
        .and_then(|s| s.as_str())
        .filter(|s| is_valid_hardware_serial(s))
        .map(ToString::to_string)
        .or_else(|| is_valid_hardware_serial(&serial).then(|| serial.clone()));
    let battery = v.get("battery").and_then(battery_info_from_core_json);
    Some(DeviceRow {
        serial,
        hardware_serial,
        display_name,
        transport_label,
        online,
        resolution: if online {
            "Unknown".to_string()
        } else {
            state.to_string()
        },
        battery,
    })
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

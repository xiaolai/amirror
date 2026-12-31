//! Shared Linux GNOME UI state models backed by Spina-generated defaults.

#[allow(dead_code)]
pub mod spina_defaults {
    include!("../../generated/spina_defaults.rs");
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DeviceRow {
    pub serial: String,
    pub display_name: String,
    pub transport_label: String,
    pub online: bool,
    pub resolution: String,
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

    #[allow(dead_code)]
    pub fn clipboard_mode_label(&self) -> &'static str {
        match self.clipboard_sync_mode.as_str() {
            "off" => "Off",
            "textOnly" => "Text Only",
            _ => "Text & Images",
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
        rows.push(DeviceRow {
            serial: serial.to_string(),
            display_name,
            transport_label,
            online,
            resolution: if online {
                "Unknown".to_string()
            } else {
                state.to_string()
            },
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
            display_name: "Pixel 10a".to_string(),
            transport_label: "USB".to_string(),
            online: true,
            resolution: "1080 × 2424".to_string(),
        },
        DeviceRow {
            serial: "R3CX402ABCD".to_string(),
            display_name: "Galaxy S25 Ultra".to_string(),
            transport_label: "Wi-Fi".to_string(),
            online: true,
            resolution: "1440 × 3120".to_string(),
        },
        DeviceRow {
            serial: "ZY22K98MNP".to_string(),
            display_name: "Razr 50 Ultra".to_string(),
            transport_label: "Offline".to_string(),
            online: false,
            resolution: "offline".to_string(),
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

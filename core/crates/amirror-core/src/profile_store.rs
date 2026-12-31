//! Atomic JSON profile store keyed strictly by hardware `ro.serialno` (never transient `ip:port`),
//! plus backwards-compatible `GlobalPrefs` stored in the same `profiles.json` file.

use crate::defaults;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct DeviceProfile {
    pub mirror_video_quality: String,
    pub mirror_fps: i64,
    pub mirror_audio_enabled: bool,
    pub mirror_display_id: i64,
    pub mirror_auto_reconnect: bool,
    pub mirror_clipboard_sync_mode: String,
    pub mirror_keep_phone_screen_awake: bool,
    pub mirror_window_zoom: Option<f64>,
    pub mirror_video_codec: Option<String>,
    pub mirror_audio_source: Option<String>,
    pub mirror_audio_dup: Option<bool>,
    pub mirror_direct_hid_mode: Option<bool>,
    pub mirror_auto_screen_off: Option<bool>,
    pub mirror_power_off_on_close: Option<bool>,
    pub mirror_window_muted: Option<bool>,
    pub mirror_window_volume: Option<f64>,
}

impl Default for DeviceProfile {
    fn default() -> Self {
        Self {
            mirror_video_quality: defaults::DEFAULT_MIRROR_VIDEO_QUALITY.to_string(),
            mirror_fps: defaults::DEFAULT_MIRROR_FPS,
            mirror_audio_enabled: defaults::DEFAULT_MIRROR_AUDIO_ENABLED,
            mirror_display_id: defaults::DEFAULT_MIRROR_DISPLAY_ID,
            mirror_auto_reconnect: defaults::DEFAULT_MIRROR_AUTO_RECONNECT,
            mirror_clipboard_sync_mode: defaults::DEFAULT_MIRROR_CLIPBOARD_SYNC_MODE.to_string(),
            mirror_keep_phone_screen_awake: defaults::DEFAULT_MIRROR_KEEP_PHONE_SCREEN_AWAKE,
            mirror_window_zoom: defaults::DEFAULT_MIRROR_WINDOW_ZOOM,
            mirror_video_codec: None,
            mirror_audio_source: None,
            mirror_audio_dup: None,
            mirror_direct_hid_mode: None,
            mirror_auto_screen_off: None,
            mirror_power_off_on_close: None,
            mirror_window_muted: None,
            mirror_window_volume: None,
        }
    }
}

impl DeviceProfile {
    /// Merges base v1 fields from `incoming` while preserving stored extended `Option<T>`
    /// fields whenever `incoming` omits them (`None`), preventing legacy `profile_set`
    /// callers from wiping Wave R1 fields.
    pub fn merge_preserving_extended(self, incoming: DeviceProfile) -> DeviceProfile {
        DeviceProfile {
            mirror_video_codec: incoming.mirror_video_codec.or(self.mirror_video_codec),
            mirror_audio_source: incoming.mirror_audio_source.or(self.mirror_audio_source),
            mirror_audio_dup: incoming.mirror_audio_dup.or(self.mirror_audio_dup),
            mirror_direct_hid_mode: incoming
                .mirror_direct_hid_mode
                .or(self.mirror_direct_hid_mode),
            mirror_auto_screen_off: incoming
                .mirror_auto_screen_off
                .or(self.mirror_auto_screen_off),
            mirror_power_off_on_close: incoming
                .mirror_power_off_on_close
                .or(self.mirror_power_off_on_close),
            mirror_window_muted: incoming.mirror_window_muted.or(self.mirror_window_muted),
            mirror_window_volume: incoming.mirror_window_volume.or(self.mirror_window_volume),
            ..incoming
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SavedWifiEndpoint {
    pub alias: String,
    pub endpoint: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct GlobalPrefs {
    pub keep_running_in_tray: Option<bool>,
    pub last_wifi_adb_endpoint: Option<String>,
    pub saved_wifi_endpoints: Vec<SavedWifiEndpoint>,
}

/// Validates that `serial` is a stable hardware `ro.serialno`, rejecting transient
/// `ip:port`, mDNS instance names, and placeholder values.
pub fn is_valid_hardware_serial(serial: &str) -> bool {
    let trimmed = serial.trim();
    if trimmed.is_empty() || trimmed.len() > 128 {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    if matches!(lower.as_str(), "null" | "unknown" | "0000000000000000") {
        return false;
    }
    if trimmed.contains(':') || trimmed.contains("._adb") || trimmed.contains('\0') {
        return false;
    }
    trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct ProfileFile {
    #[serde(default)]
    schema_version: u32,
    #[serde(default)]
    global: GlobalPrefs,
    #[serde(default)]
    profiles: BTreeMap<String, DeviceProfile>,
}

pub struct ProfileStore {
    path: Option<PathBuf>,
    global: GlobalPrefs,
    profiles: BTreeMap<String, DeviceProfile>,
}

impl ProfileStore {
    pub fn in_memory() -> Self {
        Self {
            path: None,
            global: GlobalPrefs::default(),
            profiles: BTreeMap::new(),
        }
    }

    pub fn open(path: impl Into<PathBuf>) -> Result<Self, String> {
        let path = path.into();
        let (global, profiles) = if path.is_file() {
            let text = fs::read_to_string(&path).map_err(|e| format!("read profile store: {e}"))?;
            let parsed: ProfileFile =
                serde_json::from_str(&text).map_err(|e| format!("parse profile store: {e}"))?;
            (parsed.global, parsed.profiles)
        } else {
            (GlobalPrefs::default(), BTreeMap::new())
        };
        Ok(Self {
            path: Some(path),
            global,
            profiles,
        })
    }

    pub fn get(&self, serial: &str) -> Result<DeviceProfile, String> {
        if !is_valid_hardware_serial(serial) {
            return Err("profile key must be a valid hardware ro.serialno".to_string());
        }
        Ok(self.profiles.get(serial.trim()).cloned().unwrap_or_default())
    }

    pub fn set(&mut self, serial: &str, profile: DeviceProfile) -> Result<(), String> {
        if !is_valid_hardware_serial(serial) {
            return Err("profile key must be a valid hardware ro.serialno".to_string());
        }
        let mut next = self.profiles.clone();
        next.insert(serial.trim().to_string(), profile);
        self.persist_state(&self.global, &next)?;
        self.profiles = next;
        Ok(())
    }

    /// Updates a device profile while keeping previously stored extended `Option<T>` fields
    /// that `profile` leaves as `None` (used by legacy `profile_set`).
    pub fn set_preserving_extended(
        &mut self,
        serial: &str,
        profile: DeviceProfile,
    ) -> Result<(), String> {
        if !is_valid_hardware_serial(serial) {
            return Err("profile key must be a valid hardware ro.serialno".to_string());
        }
        let key = serial.trim().to_string();
        let merged = self
            .profiles
            .get(&key)
            .cloned()
            .unwrap_or_default()
            .merge_preserving_extended(profile);
        let mut next = self.profiles.clone();
        next.insert(key, merged);
        self.persist_state(&self.global, &next)?;
        self.profiles = next;
        Ok(())
    }

    pub fn get_global_prefs(&self) -> GlobalPrefs {
        self.global.clone()
    }

    pub fn set_global_prefs(&mut self, global: GlobalPrefs) -> Result<(), String> {
        self.persist_state(&global, &self.profiles)?;
        self.global = global;
        Ok(())
    }

    /// Atomically updates `global` and/or a single `ro.serialno` device profile in one write+rename.
    pub fn update_atomic(
        &mut self,
        global: Option<GlobalPrefs>,
        device: Option<(&str, DeviceProfile)>,
    ) -> Result<(), String> {
        let next_global = global.unwrap_or_else(|| self.global.clone());
        let mut next_profiles = self.profiles.clone();
        if let Some((serial, profile)) = device {
            if !is_valid_hardware_serial(serial) {
                return Err("profile key must be a valid hardware ro.serialno".to_string());
            }
            next_profiles.insert(serial.trim().to_string(), profile);
        }
        self.persist_state(&next_global, &next_profiles)?;
        self.global = next_global;
        self.profiles = next_profiles;
        Ok(())
    }

    pub fn all_profiles(&self) -> &BTreeMap<String, DeviceProfile> {
        &self.profiles
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    fn persist_state(
        &self,
        global: &GlobalPrefs,
        map: &BTreeMap<String, DeviceProfile>,
    ) -> Result<(), String> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir profile dir: {e}"))?;
        }
        let payload = ProfileFile {
            schema_version: 1,
            global: global.clone(),
            profiles: map.clone(),
        };
        let bytes =
            serde_json::to_vec_pretty(&payload).map_err(|e| format!("serialize profiles: {e}"))?;
        let tmp = path.with_extension("json.tmp");
        let write_res = (|| -> Result<(), String> {
            let mut file = File::create(&tmp).map_err(|e| format!("create temp profile: {e}"))?;
            file.write_all(&bytes)
                .map_err(|e| format!("write temp profile: {e}"))?;
            file.sync_all()
                .map_err(|e| format!("fsync temp profile: {e}"))?;
            fs::rename(&tmp, path).map_err(|e| format!("atomic rename profile store: {e}"))?;
            Ok(())
        })();
        if write_res.is_err() {
            let _ = fs::remove_file(&tmp);
        }
        write_res
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_transient_ip_port_and_persists_atomically() {
        assert!(!is_valid_hardware_serial("203.0.113.4:5555"));
        assert!(!is_valid_hardware_serial("adb-XYZ._adb-tls-connect._tcp"));
        assert!(!is_valid_hardware_serial("0000000000000000"));
        assert!(is_valid_hardware_serial("R3CR1234ABC"));

        let path = std::env::temp_dir().join(format!(
            "amirror_profile_store_{}.json",
            std::process::id()
        ));
        let _ = fs::remove_file(&path);
        let mut store = ProfileStore::open(&path).expect("open");
        assert!(store.set("203.0.113.4:5555", DeviceProfile::default()).is_err());

        let p = DeviceProfile {
            mirror_fps: 120,
            ..Default::default()
        };
        store.set("R3CR1234ABC", p).expect("set");

        let reloaded = ProfileStore::open(&path).expect("reload");
        assert_eq!(reloaded.get("R3CR1234ABC").expect("get").mirror_fps, 120);
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn loads_v1_json_without_global_or_extended_fields() {
        let path = std::env::temp_dir().join(format!(
            "amirror_profile_v1_compat_{}.json",
            std::process::id()
        ));
        let v1_json = r#"{
  "schema_version": 1,
  "profiles": {
    "R3CR1234V1": {
      "mirror_video_quality": "High",
      "mirror_fps": 90,
      "mirror_audio_enabled": true,
      "mirror_display_id": 0,
      "mirror_auto_reconnect": true,
      "mirror_clipboard_sync_mode": "manual",
      "mirror_keep_phone_screen_awake": false,
      "mirror_window_zoom": 1.25
    }
  }
}"#;
        fs::write(&path, v1_json).expect("write v1 json");

        let store = ProfileStore::open(&path).expect("open v1");
        assert_eq!(store.get_global_prefs(), GlobalPrefs::default());
        let p = store.get("R3CR1234V1").expect("get v1 profile");
        assert_eq!(p.mirror_video_quality, "High");
        assert_eq!(p.mirror_fps, 90);
        assert_eq!(p.mirror_window_zoom, Some(1.25));
        assert_eq!(p.mirror_video_codec, None);
        assert_eq!(p.mirror_audio_source, None);
        assert_eq!(p.mirror_audio_dup, None);
        assert_eq!(p.mirror_direct_hid_mode, None);
        assert_eq!(p.mirror_auto_screen_off, None);
        assert_eq!(p.mirror_power_off_on_close, None);
        assert_eq!(p.mirror_window_muted, None);
        assert_eq!(p.mirror_window_volume, None);
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn extended_fields_and_global_prefs_round_trip() {
        let path = std::env::temp_dir().join(format!(
            "amirror_profile_ext_{}.json",
            std::process::id()
        ));
        let _ = fs::remove_file(&path);

        let mut store = ProfileStore::open(&path).expect("open");
        let global = GlobalPrefs {
            keep_running_in_tray: Some(true),
            last_wifi_adb_endpoint: Some("192.0.2.42:5555".to_string()),
            saved_wifi_endpoints: vec![SavedWifiEndpoint {
                alias: "Desk Phone".to_string(),
                endpoint: "192.0.2.42:5555".to_string(),
            }],
        };
        let profile = DeviceProfile {
            mirror_video_codec: Some("h265".to_string()),
            mirror_audio_source: Some("output".to_string()),
            mirror_audio_dup: Some(true),
            mirror_direct_hid_mode: Some(true),
            mirror_auto_screen_off: Some(false),
            mirror_power_off_on_close: Some(true),
            mirror_window_muted: Some(false),
            mirror_window_volume: Some(0.75),
            ..Default::default()
        };
        store
            .update_atomic(Some(global.clone()), Some(("R3CR5678EXT", profile.clone())))
            .expect("atomic update");

        let reloaded = ProfileStore::open(&path).expect("reload");
        assert_eq!(reloaded.get_global_prefs(), global);
        assert_eq!(reloaded.get("R3CR5678EXT").expect("get ext"), profile);
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn failed_persist_leaves_in_memory_state_unchanged() {
        let dir = std::env::temp_dir().join(format!(
            "amirror_profile_atomic_{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        let target_is_dir = dir.join("profiles.json");
        fs::create_dir_all(&target_is_dir).expect("mkdir target");

        let mut store = ProfileStore {
            path: Some(target_is_dir),
            global: GlobalPrefs::default(),
            profiles: BTreeMap::new(),
        };
        let bad = DeviceProfile {
            mirror_fps: 144,
            ..Default::default()
        };
        assert!(store.set("R3CR9999XYZ", bad).is_err());
        assert_eq!(
            store.get("R3CR9999XYZ").expect("get").mirror_fps,
            defaults::DEFAULT_MIRROR_FPS
        );

        let bad_global = GlobalPrefs {
            keep_running_in_tray: Some(true),
            last_wifi_adb_endpoint: Some("198.51.100.8:5555".to_string()),
            saved_wifi_endpoints: Vec::new(),
        };
        assert!(store.set_global_prefs(bad_global).is_err());
        assert_eq!(store.get_global_prefs(), GlobalPrefs::default());

        let good_path = dir.join("valid_profiles.json");
        store.path = Some(good_path.clone());
        let unrelated = DeviceProfile {
            mirror_fps: 90,
            ..Default::default()
        };
        store.set("R3CR0001AAA", unrelated).expect("unrelated save");
        let reloaded = ProfileStore::open(&good_path).expect("reload");
        assert_eq!(
            reloaded.get("R3CR9999XYZ").expect("get rejected").mirror_fps,
            defaults::DEFAULT_MIRROR_FPS
        );
        assert_eq!(reloaded.get("R3CR0001AAA").expect("get unrelated").mirror_fps, 90);
        assert_eq!(reloaded.get_global_prefs(), GlobalPrefs::default());
        let _ = fs::remove_dir_all(&dir);
    }
}

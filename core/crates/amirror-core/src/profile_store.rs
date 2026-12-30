//! Atomic JSON profile store keyed strictly by hardware `ro.serialno` (never transient `ip:port`).

use crate::defaults;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DeviceProfile {
    pub mirror_video_quality: String,
    pub mirror_fps: i64,
    pub mirror_audio_enabled: bool,
    pub mirror_display_id: i64,
    pub mirror_auto_reconnect: bool,
    pub mirror_clipboard_sync_mode: String,
    pub mirror_keep_phone_screen_awake: bool,
    pub mirror_window_zoom: Option<f64>,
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
        }
    }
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
    schema_version: u32,
    profiles: BTreeMap<String, DeviceProfile>,
}

pub struct ProfileStore {
    path: Option<PathBuf>,
    profiles: BTreeMap<String, DeviceProfile>,
}

impl ProfileStore {
    pub fn in_memory() -> Self {
        Self {
            path: None,
            profiles: BTreeMap::new(),
        }
    }

    pub fn open(path: impl Into<PathBuf>) -> Result<Self, String> {
        let path = path.into();
        let profiles = if path.is_file() {
            let text = fs::read_to_string(&path).map_err(|e| format!("read profile store: {e}"))?;
            let parsed: ProfileFile =
                serde_json::from_str(&text).map_err(|e| format!("parse profile store: {e}"))?;
            parsed.profiles
        } else {
            BTreeMap::new()
        };
        Ok(Self {
            path: Some(path),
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
        self.persist_map(&next)?;
        self.profiles = next;
        Ok(())
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    fn persist_map(&self, map: &BTreeMap<String, DeviceProfile>) -> Result<(), String> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("mkdir profile dir: {e}"))?;
        }
        let payload = ProfileFile {
            schema_version: 1,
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
        store.set("R3CR1234ABC", p.clone()).expect("set");

        let reloaded = ProfileStore::open(&path).expect("reload");
        assert_eq!(reloaded.get("R3CR1234ABC").expect("get").mirror_fps, 120);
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
        let _ = fs::remove_dir_all(&dir);
    }
}

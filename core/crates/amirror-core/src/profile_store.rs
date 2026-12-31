//! Atomic JSON profile store keyed strictly by hardware `ro.serialno` (never transient `ip:port`),
//! plus backwards-compatible `GlobalPrefs` stored in the same `profiles.json` file.

use crate::defaults;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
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

pub const PROFILE_SCHEMA_VERSION_V1: u32 = 1;
pub const PROFILE_SCHEMA_VERSION: u32 = 2;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SavedWifiEndpoint {
    pub alias: String,
    pub endpoint: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hardware_serial: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct GlobalPrefs {
    pub keep_running_in_tray: Option<bool>,
    pub last_wifi_adb_endpoint: Option<String>,
    pub saved_wifi_endpoints: Vec<SavedWifiEndpoint>,
    pub notify_allowed_apps: BTreeMap<String, Vec<String>>,
    pub app_favorites: BTreeMap<String, Vec<String>>,
    pub notifications_enabled: Option<bool>,
    pub notification_replies_enabled: Option<bool>,
    pub trackpad_gestures_enabled: Option<bool>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LegacyMigrationReport {
    pub schema_version: u32,
    pub global_merged: bool,
    pub migrated_profiles: u64,
    pub skipped_profiles: u64,
    pub rejected_profiles: u64,
    pub global: GlobalPrefs,
}

/// Validates that `serial` is a stable hardware `ro.serialno`, rejecting transient
/// `ip:port`, mDNS instance names, and placeholder values.
pub fn is_valid_hardware_serial(serial: &str) -> bool {
    let trimmed = serial.trim();
    if trimmed.is_empty() || trimmed.len() > 128 {
        return false;
    }
    let lower = trimmed.to_ascii_lowercase();
    if matches!(lower.as_str(), "null" | "unknown" | "0000000000000000") || lower.starts_with("emulator-") {
        return false;
    }
    if trimmed.contains(':') || trimmed.contains("._adb") || trimmed.contains('\0') {
        return false;
    }
    trimmed
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn default_schema_version_v1() -> u32 {
    PROFILE_SCHEMA_VERSION_V1
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct ProfileFile {
    #[serde(default = "default_schema_version_v1")]
    schema_version: u32,
    #[serde(default)]
    global: GlobalPrefs,
    #[serde(default)]
    profiles: BTreeMap<String, DeviceProfile>,
}

pub struct ProfileStore {
    path: Option<PathBuf>,
    schema_version: u32,
    global: GlobalPrefs,
    profiles: BTreeMap<String, DeviceProfile>,
}

impl ProfileStore {
    pub fn in_memory() -> Self {
        Self {
            path: None,
            schema_version: PROFILE_SCHEMA_VERSION,
            global: GlobalPrefs::default(),
            profiles: BTreeMap::new(),
        }
    }

    pub fn open(path: impl Into<PathBuf>) -> Result<Self, String> {
        let path = path.into();
        let (schema_version, global, profiles) = if path.is_file() {
            with_file_lock(&path, false, || read_profile_file_versioned(&path))?
        } else {
            (PROFILE_SCHEMA_VERSION, GlobalPrefs::default(), BTreeMap::new())
        };
        Ok(Self {
            path: Some(path),
            schema_version,
            global,
            profiles,
        })
    }

    pub fn schema_version(&self) -> u32 {
        if let Some(path) = &self.path {
            if let Ok((ver, _, _)) = with_file_lock(path, false, || read_profile_file_versioned(path)) {
                return ver;
            }
        }
        self.schema_version
    }

    pub fn get(&self, serial: &str) -> Result<DeviceProfile, String> {
        if !is_valid_hardware_serial(serial) {
            return Err("profile key must be a valid hardware ro.serialno".to_string());
        }
        let key = serial.trim();
        if let Some(path) = &self.path {
            let (_, _, profiles) = with_file_lock(path, false, || read_profile_file_versioned(path))?;
            return Ok(profiles.get(key).cloned().unwrap_or_default());
        }
        Ok(self.profiles.get(key).cloned().unwrap_or_default())
    }

    pub fn set(&mut self, serial: &str, profile: DeviceProfile) -> Result<(), String> {
        if !is_valid_hardware_serial(serial) {
            return Err("profile key must be a valid hardware ro.serialno".to_string());
        }
        let key = serial.trim().to_string();
        if let Some(path) = self.path.clone() {
            let (global, next) = with_file_lock(&path, true, || {
                let (_, global, mut profiles) = read_profile_file_versioned(&path)?;
                profiles.insert(key, profile);
                persist_state_unlocked(&path, &global, &profiles)?;
                Ok((global, profiles))
            })?;
            self.schema_version = PROFILE_SCHEMA_VERSION;
            self.global = global;
            self.profiles = next;
            return Ok(());
        }
        self.schema_version = PROFILE_SCHEMA_VERSION;
        self.profiles.insert(key, profile);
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
        if let Some(path) = self.path.clone() {
            let (global, next) = with_file_lock(&path, true, || {
                let (_, global, mut profiles) = read_profile_file_versioned(&path)?;
                let merged = profiles
                    .get(&key)
                    .cloned()
                    .unwrap_or_default()
                    .merge_preserving_extended(profile);
                profiles.insert(key, merged);
                persist_state_unlocked(&path, &global, &profiles)?;
                Ok((global, profiles))
            })?;
            self.schema_version = PROFILE_SCHEMA_VERSION;
            self.global = global;
            self.profiles = next;
            return Ok(());
        }
        let merged = self
            .profiles
            .get(&key)
            .cloned()
            .unwrap_or_default()
            .merge_preserving_extended(profile);
        self.schema_version = PROFILE_SCHEMA_VERSION;
        self.profiles.insert(key, merged);
        Ok(())
    }

    pub fn get_global_prefs(&self) -> GlobalPrefs {
        if let Some(path) = &self.path {
            if let Ok((_, global, _)) = with_file_lock(path, false, || read_profile_file_versioned(path)) {
                return global;
            }
        }
        self.global.clone()
    }

    pub fn set_global_prefs(&mut self, global: GlobalPrefs) -> Result<(), String> {
        if let Some(path) = self.path.clone() {
            let (next_global, profiles) = with_file_lock(&path, true, || {
                let (_, _, profiles) = read_profile_file_versioned(&path)?;
                persist_state_unlocked(&path, &global, &profiles)?;
                Ok((global, profiles))
            })?;
            self.schema_version = PROFILE_SCHEMA_VERSION;
            self.global = next_global;
            self.profiles = profiles;
            return Ok(());
        }
        self.schema_version = PROFILE_SCHEMA_VERSION;
        self.global = global;
        Ok(())
    }

    /// Atomically updates `global` and/or sets/deletes a single `ro.serialno` device profile.
    pub fn update_atomic(
        &mut self,
        global: Option<GlobalPrefs>,
        device: Option<(&str, DeviceProfile)>,
    ) -> Result<(GlobalPrefs, Option<DeviceProfile>), String> {
        self.update_atomic_ext(global, device, None)
    }

    /// Atomically updates `global`, sets `device`, and/or removes `delete_serial` in one locked write.
    pub fn update_atomic_ext(
        &mut self,
        global: Option<GlobalPrefs>,
        device: Option<(&str, DeviceProfile)>,
        delete_serial: Option<&str>,
    ) -> Result<(GlobalPrefs, Option<DeviceProfile>), String> {
        let bad = device.as_ref().map(|(s, _)| *s).or(delete_serial);
        if let Some(s) = bad {
            if !is_valid_hardware_serial(s) {
                return Err("profile key must be a valid hardware ro.serialno".to_string());
            }
        }
        let dev_owned = device.map(|(s, p)| (s.trim().to_string(), p));
        let del_owned = delete_serial.map(|s| s.trim().to_string());
        if let Some(path) = self.path.clone() {
            let (next_global, next_profiles, committed_device) = with_file_lock(&path, true, || {
                let (_, cur_global, mut cur_profiles) = read_profile_file_versioned(&path)?;
                let next_global = global.unwrap_or(cur_global);
                if let Some(dk) = &del_owned { cur_profiles.remove(dk); }
                let committed_device = dev_owned.map(|(key, profile)| {
                    cur_profiles.insert(key, profile.clone());
                    profile
                });
                persist_state_unlocked(&path, &next_global, &cur_profiles)?;
                Ok((next_global, cur_profiles, committed_device))
            })?;
            self.schema_version = PROFILE_SCHEMA_VERSION;
            self.global = next_global.clone();
            self.profiles = next_profiles;
            return Ok((next_global, committed_device));
        }
        let next_global = global.unwrap_or_else(|| self.global.clone());
        let mut next_profiles = self.profiles.clone();
        if let Some(dk) = &del_owned { next_profiles.remove(dk); }
        let committed_device = dev_owned.map(|(key, profile)| {
            next_profiles.insert(key, profile.clone());
            profile
        });
        self.schema_version = PROFILE_SCHEMA_VERSION;
        self.global = next_global.clone();
        self.profiles = next_profiles;
        Ok((next_global, committed_device))
    }

    /// Additive, non-destructive migration from legacy macOS `UserDefaults` maps and/or
    /// legacy Linux `linux-prefs.json`. Existing Core values always win; invalid serial keys
    /// are skipped cleanly rather than aborting the migration.
    pub fn migrate_legacy(
        &mut self,
        incoming_global: Option<GlobalPrefs>,
        incoming_profiles: BTreeMap<String, DeviceProfile>,
        legacy_linux: Option<&serde_json::Value>,
    ) -> Result<LegacyMigrationReport, String> {
        if let Some(path) = self.path.clone() {
            let (next_global, next_profiles, report) = with_file_lock(&path, true, || {
                let (cur_ver, mut cur_global, mut cur_profiles) = read_profile_file_versioned(&path)?;
                let res = crate::profile_migration::apply_legacy_migration(
                    cur_ver,
                    &mut cur_global,
                    &mut cur_profiles,
                    incoming_global,
                    incoming_profiles,
                    legacy_linux,
                );
                if res.needs_write {
                    persist_state_unlocked(&path, &cur_global, &cur_profiles)?;
                }
                Ok((cur_global, cur_profiles, res.report))
            })?;
            self.schema_version = report.schema_version;
            self.global = next_global;
            self.profiles = next_profiles;
            return Ok(report);
        }

        let mut next_global = self.global.clone();
        let mut next_profiles = self.profiles.clone();
        let res = crate::profile_migration::apply_legacy_migration(
            self.schema_version,
            &mut next_global,
            &mut next_profiles,
            incoming_global,
            incoming_profiles,
            legacy_linux,
        );
        self.schema_version = res.report.schema_version;
        self.global = next_global;
        self.profiles = next_profiles;
        Ok(res.report)
    }

    /// Returns a consistent `(GlobalPrefs, profiles)` snapshot, reloading from disk under
    /// `<path>.lock` for file-backed stores.
    pub fn snapshot(&self) -> Result<(GlobalPrefs, BTreeMap<String, DeviceProfile>), String> {
        let (_, global, profiles) = self.snapshot_versioned()?;
        Ok((global, profiles))
    }

    /// Returns `(schema_version, GlobalPrefs, profiles)` under `<path>.lock` for file-backed stores.
    pub fn snapshot_versioned(&self) -> Result<(u32, GlobalPrefs, BTreeMap<String, DeviceProfile>), String> {
        if let Some(path) = &self.path {
            return with_file_lock(path, false, || read_profile_file_versioned(path));
        }
        Ok((self.schema_version, self.global.clone(), self.profiles.clone()))
    }

    pub fn all_profiles(&self) -> &BTreeMap<String, DeviceProfile> {
        &self.profiles
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }
}

fn lock_file_path(path: &Path) -> PathBuf {
    let mut os = OsString::from(path.as_os_str());
    os.push(".lock");
    PathBuf::from(os)
}

fn with_file_lock<T>(
    path: &Path,
    create_parent: bool,
    f: impl FnOnce() -> Result<T, String>,
) -> Result<T, String> {
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty());
    if let Some(parent_dir) = parent {
        if create_parent {
            fs::create_dir_all(parent_dir).map_err(|e| format!("mkdir profile dir: {e}"))?;
        } else if !parent_dir.is_dir() {
            return f();
        }
    }
    let lock_path = lock_file_path(path);
    if !create_parent && !lock_path.exists() && !path.is_file() {
        return f();
    }
    let lock_file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|e| format!("open profile lock: {e}"))?;
    lock_file
        .lock()
        .map_err(|e| format!("lock profile store: {e}"))?;
    // Lock is released automatically when `lock_file` is dropped.
    f()
}

fn read_profile_file_versioned(
    path: &Path,
) -> Result<(u32, GlobalPrefs, BTreeMap<String, DeviceProfile>), String> {
    if !path.is_file() {
        return Ok((PROFILE_SCHEMA_VERSION, GlobalPrefs::default(), BTreeMap::new()));
    }
    let text = fs::read_to_string(path).map_err(|e| format!("read profile store: {e}"))?;
    let parsed: ProfileFile =
        serde_json::from_str(&text).map_err(|e| format!("parse profile store: {e}"))?;
    Ok((parsed.schema_version, parsed.global, parsed.profiles))
}

fn persist_state_unlocked(
    path: &Path,
    global: &GlobalPrefs,
    map: &BTreeMap<String, DeviceProfile>,
) -> Result<(), String> {
    if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
        fs::create_dir_all(parent).map_err(|e| format!("mkdir profile dir: {e}"))?;
    }
    let payload = ProfileFile {
        schema_version: PROFILE_SCHEMA_VERSION,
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
        // Close handle before rename for Windows compatibility.
        drop(file);
        fs::rename(&tmp, path).map_err(|e| format!("atomic rename profile store: {e}"))?;
        Ok(())
    })();
    if write_res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    write_res
}

#[cfg(test)]
#[path = "profile_store_tests.rs"]
mod tests;

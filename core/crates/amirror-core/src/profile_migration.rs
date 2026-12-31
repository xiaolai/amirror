//! Additive, non-destructive legacy preference migration (`UserDefaults` / `linux-prefs.json`)
//! into `ProfileStore` v2. Existing Core entries always win; invalid transient serials are skipped.

use crate::profile_store::{
    is_valid_hardware_serial, DeviceProfile, GlobalPrefs, LegacyMigrationReport,
    PROFILE_SCHEMA_VERSION,
};
use serde_json::Value;
use std::collections::BTreeMap;

pub(crate) struct MigrationApplyResult {
    pub needs_write: bool,
    pub report: LegacyMigrationReport,
}

pub(crate) fn apply_legacy_migration(
    cur_ver: u32,
    cur_global: &mut GlobalPrefs,
    cur_profiles: &mut BTreeMap<String, DeviceProfile>,
    incoming_global: Option<GlobalPrefs>,
    incoming_profiles: BTreeMap<String, DeviceProfile>,
    legacy_linux: Option<&Value>,
) -> MigrationApplyResult {
    let mut global_merged = false;
    let mut migrated_profiles = 0u64;
    let mut skipped_profiles = 0u64;
    let mut rejected_profiles = 0u64;

    if let Some(inc) = incoming_global {
        if cur_global.keep_running_in_tray.is_none() && inc.keep_running_in_tray.is_some() {
            cur_global.keep_running_in_tray = inc.keep_running_in_tray;
            global_merged = true;
        }
        if cur_global.last_wifi_adb_endpoint.is_none() {
            if let Some(ep) = inc.last_wifi_adb_endpoint.filter(|s| !s.trim().is_empty()) {
                cur_global.last_wifi_adb_endpoint = Some(ep.trim().to_string());
                global_merged = true;
            }
        }
        for ep in inc.saved_wifi_endpoints {
            if ep.endpoint.trim().is_empty() {
                continue;
            }
            if let Some(existing) = cur_global
                .saved_wifi_endpoints
                .iter_mut()
                .find(|e| e.endpoint == ep.endpoint)
            {
                if existing.hardware_serial.is_none() {
                    if let Some(serial) = ep.hardware_serial.filter(|s| !s.trim().is_empty()) {
                        existing.hardware_serial = Some(serial);
                        global_merged = true;
                    }
                }
            } else {
                cur_global.saved_wifi_endpoints.push(ep);
                global_merged = true;
            }
        }
        for (k, apps) in inc.notify_allowed_apps {
            if !k.trim().is_empty() && !cur_global.notify_allowed_apps.contains_key(&k) {
                cur_global.notify_allowed_apps.insert(k, apps);
                global_merged = true;
            }
        }
        for (k, favs) in inc.app_favorites {
            if !k.trim().is_empty() && !cur_global.app_favorites.contains_key(&k) {
                cur_global.app_favorites.insert(k, favs);
                global_merged = true;
            }
        }
        if cur_global.notifications_enabled.is_none() && inc.notifications_enabled.is_some() {
            cur_global.notifications_enabled = inc.notifications_enabled;
            global_merged = true;
        }
        if cur_global.notification_replies_enabled.is_none()
            && inc.notification_replies_enabled.is_some()
        {
            cur_global.notification_replies_enabled = inc.notification_replies_enabled;
            global_merged = true;
        }
        if cur_global.trackpad_gestures_enabled.is_none()
            && inc.trackpad_gestures_enabled.is_some()
        {
            cur_global.trackpad_gestures_enabled = inc.trackpad_gestures_enabled;
            global_merged = true;
        }
    }

    for (raw_key, profile) in incoming_profiles {
        let key = raw_key.trim();
        if !is_valid_hardware_serial(key) {
            rejected_profiles = rejected_profiles.saturating_add(1);
            continue;
        }
        if cur_profiles.contains_key(key) {
            skipped_profiles = skipped_profiles.saturating_add(1);
            continue;
        }
        cur_profiles.insert(key.to_string(), profile);
        migrated_profiles = migrated_profiles.saturating_add(1);
    }

    if let Some(root) = legacy_linux.and_then(Value::as_object) {
        if let Some(lg) = root.get(":global").and_then(Value::as_object) {
            if cur_global.keep_running_in_tray.is_none() {
                if let Some(b) = lg.get("keep_running_in_tray").and_then(Value::as_bool) {
                    cur_global.keep_running_in_tray = Some(b);
                    global_merged = true;
                }
            }
            if cur_global.last_wifi_adb_endpoint.is_none() {
                if let Some(ep) = lg
                    .get("last_wifi_adb_endpoint")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    cur_global.last_wifi_adb_endpoint = Some(ep.to_string());
                    global_merged = true;
                }
            }
        }
        for (serial, val) in root {
            if serial == ":global" {
                continue;
            }
            let Some(entry) = val.as_object() else { continue };
            let Some(hid) = entry.get("direct_hid_mode").and_then(Value::as_bool) else {
                continue;
            };
            let key = serial.trim();
            if !is_valid_hardware_serial(key) {
                rejected_profiles = rejected_profiles.saturating_add(1);
                continue;
            }
            if let Some(existing) = cur_profiles.get_mut(key) {
                if existing.mirror_direct_hid_mode.is_none() {
                    existing.mirror_direct_hid_mode = Some(hid);
                    migrated_profiles = migrated_profiles.saturating_add(1);
                } else {
                    skipped_profiles = skipped_profiles.saturating_add(1);
                }
            } else {
                cur_profiles.insert(
                    key.to_string(),
                    DeviceProfile {
                        mirror_direct_hid_mode: Some(hid),
                        ..DeviceProfile::default()
                    },
                );
                migrated_profiles = migrated_profiles.saturating_add(1);
            }
        }
    }

    let needs_write = global_merged || migrated_profiles > 0 || cur_ver < PROFILE_SCHEMA_VERSION;
    let schema_version = if needs_write {
        PROFILE_SCHEMA_VERSION
    } else {
        cur_ver
    };
    MigrationApplyResult {
        needs_write,
        report: LegacyMigrationReport {
            schema_version,
            global_merged,
            migrated_profiles,
            skipped_profiles,
            rejected_profiles,
            global: cur_global.clone(),
        },
    }
}

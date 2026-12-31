//! `aMirror` v2 kernel foundation (`amirror-core`): Spina defaults, `ro.serialno`-keyed
//! atomic profile store, and `DeviceHubState` command reducer over `amirror-adb` + `amirror-proto`.

pub mod app_controller;
pub mod coordinators;
pub mod defaults;
pub mod generated_protocol;
pub mod hub;
mod profile_migration;
pub mod profile_store;

pub use app_controller::AppController;
pub use coordinators::{
    build_session_config, connect_with_retry, distinct_connectable_devices, evaluate_launch_route,
    friendly_device_scan_message, next_reconnect_delay_ms, normalize_audio_source,
    normalize_clipboard_mode, normalize_video_codec, quality_preset_params, sanitize_session_gain,
    select_wlan_ip_from_outputs, snapshot_row_from_adb, BuiltSessionConfig, CameraConfigInput,
    DeviceCoordinator, DeviceEnableWifiResult, DeviceWakeupHooks, NormalizedAudioSource,
    SessionConfigOverrides, SessionConfigRequest, SessionCoordinator, SessionPatch,
    SessionWakeupHooks, VirtualDisplayInput,
};
pub use defaults::*;
pub use generated_protocol as protocol;
pub use hub::{DeviceHubState, HubCommand, HubEffect, TrackWakeupHooks};
pub use profile_store::{
    is_valid_hardware_serial, DeviceProfile, GlobalPrefs, LegacyMigrationReport, ProfileStore,
    SavedWifiEndpoint, PROFILE_SCHEMA_VERSION, PROFILE_SCHEMA_VERSION_V1,
};

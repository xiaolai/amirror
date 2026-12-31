//! `aMirror` v2 kernel foundation (`amirror-core`): Spina defaults, `ro.serialno`-keyed
//! atomic profile store, and `DeviceHubState` command reducer over `amirror-adb` + `amirror-proto`.

pub mod app_controller;
pub mod coordinators;
pub mod defaults;
pub mod generated_protocol;
pub mod hub;
pub mod profile_store;

pub use app_controller::AppController;
pub use coordinators::{
    connect_with_retry, distinct_connectable_devices, evaluate_launch_route,
    friendly_device_scan_message, select_wlan_ip_from_outputs, snapshot_row_from_adb,
    DeviceCoordinator, DeviceEnableWifiResult, DeviceWakeupHooks,
};
pub use defaults::*;
pub use generated_protocol as protocol;
pub use hub::{DeviceHubState, HubCommand, HubEffect, TrackWakeupHooks};
pub use profile_store::{
    is_valid_hardware_serial, DeviceProfile, GlobalPrefs, ProfileStore, SavedWifiEndpoint,
};

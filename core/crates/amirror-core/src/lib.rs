//! `aMirror` v2 kernel foundation (`amirror-core`): Spina defaults, `ro.serialno`-keyed
//! atomic profile store, and `DeviceHubState` command reducer over `amirror-adb` + `amirror-proto`.

pub mod defaults;
pub mod generated_protocol;
pub mod hub;
pub mod profile_store;

pub use defaults::*;
pub use generated_protocol as protocol;
pub use hub::{DeviceHubState, HubCommand, HubEffect, TrackWakeupHooks};
pub use profile_store::{
    is_valid_hardware_serial, DeviceProfile, GlobalPrefs, ProfileStore, SavedWifiEndpoint,
};

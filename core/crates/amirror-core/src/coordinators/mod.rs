//! Per-handle single-owner domain coordinators managed by `AppController`.

pub mod device;

pub use device::{
    connect_with_retry, distinct_connectable_devices, evaluate_launch_route,
    friendly_device_scan_message, select_wlan_ip_from_outputs, snapshot_row_from_adb,
    DeviceCoordinator, DeviceEnableWifiResult, DeviceWakeupHooks,
};

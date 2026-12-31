//! Per-handle single-owner domain coordinators managed by `AppController`.

pub mod cast;
pub mod clipboard;
pub mod device;
pub mod files;
pub mod input;
pub mod notify;
pub mod session;

pub use cast::CastCoordinator;
pub use clipboard::{
    AgentStartTicket, ClipboardCapability, ClipboardCoordinator, HostClipboardChangeRequest,
    HostClipboardChangeResult,
};
pub use device::{
    connect_with_retry, distinct_connectable_devices, evaluate_launch_route,
    friendly_device_scan_message, select_wlan_ip_from_outputs, snapshot_row_from_adb,
    DeviceCoordinator, DeviceEnableWifiResult, DeviceWakeupHooks,
};
pub use files::{
    DisplayCaptureResult, DisplayTarget, DropAction, DropBatchOutcome, DropItemOutcome,
    FilesCoordinator,
};
pub use notify::{NotifyCoordinator, NotifyPollingConfig};
pub use session::{
    build_session_config, next_reconnect_delay_ms, normalize_audio_source,
    normalize_clipboard_mode, normalize_video_codec, parse_android_major, quality_preset_params,
    sanitize_session_gain,
    BuiltSessionConfig, CameraConfigInput, NormalizedAudioSource, SessionConfigOverrides,
    SessionConfigRequest, SessionCoordinator, SessionPatch, SessionWakeupHooks,
    VirtualDisplayInput,
};

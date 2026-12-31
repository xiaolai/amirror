//! Thin per-handle `AppController` facade (`<= 350` LOC) owning single-owner coordinators,
//! shared `AdbClient`, revision/dirty-mask atomics, and wakeup emission.

use crate::coordinators::cast::CastCoordinator;
use crate::coordinators::clipboard::ClipboardCoordinator;
use crate::coordinators::device::{DeviceCoordinator, DeviceEnableWifiResult, DeviceWakeupHooks};
use crate::coordinators::files::FilesCoordinator;
use crate::coordinators::notify::NotifyCoordinator;
use crate::coordinators::session::{SessionCoordinator, SessionWakeupHooks};
use crate::effects::{AppEffect, CoordinatorWakeupHooks};
use crate::generated_protocol::{
    AppsSlice, ClipboardSlice, DevicesSlice, FilesSlice, LaunchRoute, NotifySlice, SessionsSlice,
    DIRTY_ALL, DIRTY_DEVICES,
};
use crate::hub::{DeviceHubState, HubCommand, HubEffect};
use amirror_adb::AdbClient;
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

const MAX_APP_EFFECTS: usize = 128;

pub struct AppController {
    pub session_id: u64,
    pub adb: Arc<AdbClient>,
    devices: DeviceCoordinator,
    sessions: SessionCoordinator,
    files: FilesCoordinator,
    notify: NotifyCoordinator,
    clipboard: ClipboardCoordinator,
    cast: CastCoordinator,
    hub: Mutex<DeviceHubState>,
    app_effects: Arc<Mutex<VecDeque<AppEffect>>>,
    state_rev: Arc<AtomicU64>,
    dirty_mask: Arc<AtomicU64>,
    notify_wakeup: Arc<dyn Fn(u64, u64) + Send + Sync>,
}

impl AppController {
    pub fn new(
        session_id: u64,
        profile_path: Option<PathBuf>,
        notify_wakeup: Arc<dyn Fn(u64, u64) + Send + Sync>,
    ) -> Result<Self, String> {
        let adb = Arc::new(AdbClient::new()?);
        let state_rev = Arc::new(AtomicU64::new(0));
        let dirty_mask = Arc::new(AtomicU64::new(0));
        let rev_hook = Arc::clone(&state_rev);
        let mask_hook = Arc::clone(&dirty_mask);
        let mark_dirty: Arc<dyn Fn(u64) -> (u64, u64) + Send + Sync> = Arc::new(move |bits| {
            let rev = rev_hook.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
            let mask = if bits != 0 {
                mask_hook.fetch_or(bits, Ordering::AcqRel) | bits
            } else {
                mask_hook.load(Ordering::Acquire)
            };
            (rev, mask)
        });
        let app_effects: Arc<Mutex<VecDeque<AppEffect>>> = Arc::new(Mutex::new(VecDeque::new()));
        let effects_sink = Arc::clone(&app_effects);
        let push_effect: Arc<dyn Fn(AppEffect) + Send + Sync> = Arc::new(move |eff| {
            if let Ok(mut q) = effects_sink.lock() {
                while q.len() >= MAX_APP_EFFECTS {
                    q.pop_front();
                }
                q.push_back(eff);
            }
        });
        let coord_hooks = CoordinatorWakeupHooks {
            mark_dirty: Arc::clone(&mark_dirty),
            notify_wakeup: Arc::clone(&notify_wakeup),
            push_effect,
        };
        let devices = DeviceCoordinator::new(
            Arc::clone(&adb),
            DeviceWakeupHooks {
                mark_dirty: Arc::clone(&mark_dirty),
                notify_wakeup: Arc::clone(&notify_wakeup),
            },
        );
        let sessions = SessionCoordinator::new(SessionWakeupHooks {
            mark_dirty: Arc::clone(&mark_dirty),
            notify_wakeup: Arc::clone(&notify_wakeup),
        });
        let files = FilesCoordinator::new(Arc::clone(&adb), coord_hooks.clone());
        let notify = NotifyCoordinator::new(Arc::clone(&adb), coord_hooks.clone());
        let clipboard = ClipboardCoordinator::new(Arc::clone(&adb), coord_hooks.clone());
        let cast = CastCoordinator::new(coord_hooks);
        let hub = DeviceHubState::new_with_adb(session_id, Arc::clone(&adb), profile_path)?;
        Ok(Self {
            session_id,
            adb,
            devices,
            sessions,
            files,
            notify,
            clipboard,
            cast,
            hub: Mutex::new(hub),
            app_effects,
            state_rev,
            dirty_mask,
            notify_wakeup,
        })
    }

    pub fn devices(&self) -> &DeviceCoordinator {
        &self.devices
    }

    pub fn sessions(&self) -> &SessionCoordinator {
        &self.sessions
    }

    pub fn files(&self) -> &FilesCoordinator {
        &self.files
    }

    pub fn notify(&self) -> &NotifyCoordinator {
        &self.notify
    }

    pub fn clipboard(&self) -> &ClipboardCoordinator {
        &self.clipboard
    }

    pub fn cast(&self) -> &CastCoordinator {
        &self.cast
    }

    pub fn hub(&self) -> &Mutex<DeviceHubState> {
        &self.hub
    }

    pub fn files_slice(&self) -> FilesSlice {
        self.files.snapshot_files_slice()
    }

    pub fn apps_slice(&self) -> AppsSlice {
        self.files.snapshot_apps_slice()
    }

    pub fn notify_slice(&self) -> NotifySlice {
        self.notify.snapshot_slice()
    }

    pub fn clipboard_slice(&self) -> ClipboardSlice {
        self.clipboard.snapshot_slice()
    }

    pub fn sessions_slice(&self, audio_codec: &str, opus_supported: bool) -> SessionsSlice {
        let (_, suppress) = self.devices.header_state();
        self.sessions
            .snapshot_slice(audio_codec, opus_supported, suppress)
    }

    pub fn state_rev(&self) -> u64 {
        self.state_rev.load(Ordering::Acquire)
    }

    pub fn dirty_mask(&self) -> u64 {
        self.dirty_mask.load(Ordering::Acquire)
    }

    pub fn clear_dirty_bits(&self, req_mask: u64) -> (u64, u64) {
        let masked = req_mask & DIRTY_ALL;
        if masked == 0 {
            return (self.dirty_mask.load(Ordering::Acquire), 0);
        }
        let prev = self.dirty_mask.fetch_and(!masked, Ordering::AcqRel);
        (prev, prev & masked)
    }

    /// Advances `state_rev`, ORs `bits` into `dirty_mask`, and invokes the wakeup callback
    /// strictly outside all mutexes.
    pub fn bump_state(&self, bits: u64) -> (u64, u64) {
        let rev = self.state_rev.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
        let mask = if bits != 0 {
            self.dirty_mask.fetch_or(bits, Ordering::AcqRel) | bits
        } else {
            self.dirty_mask.load(Ordering::Acquire)
        };
        (self.notify_wakeup)(rev, mask);
        (rev, mask)
    }

    pub fn devices_slice(&self) -> DevicesSlice {
        self.devices.snapshot_slice()
    }

    pub fn device_header_state(&self) -> (u64, bool) {
        self.devices.header_state()
    }

    pub fn poll_effects(&self, max_items: usize) -> Vec<HubEffect> {
        let mut out = self.devices.poll_effects(max_items);
        let cap = if max_items == 0 { 64 } else { max_items };
        if out.len() < cap {
            if let Ok(mut hub) = self.hub.lock() {
                let remain = cap - out.len();
                out.extend(hub.poll_effects(remain));
            }
        }
        out
    }

    pub fn poll_app_effects(&self, max_items: usize) -> Vec<AppEffect> {
        let cap = if max_items == 0 { 64 } else { max_items };
        let mut out = Vec::new();
        if let Ok(mut q) = self.app_effects.lock() {
            while out.len() < cap {
                let Some(eff) = q.pop_front() else { break };
                out.push(eff);
            }
        }
        out
    }

    pub fn poll_effects_json(&self, max_items: usize) -> Vec<serde_json::Value> {
        let cap = if max_items == 0 { 64 } else { max_items };
        let mut out: Vec<serde_json::Value> = self
            .poll_effects(cap)
            .into_iter()
            .filter_map(|e| serde_json::to_value(e).ok())
            .collect();
        if out.len() < cap {
            let remain = cap - out.len();
            out.extend(
                self.poll_app_effects(remain)
                    .into_iter()
                    .filter_map(|e| serde_json::to_value(e).ok()),
            );
        }
        out
    }

    pub fn device_refresh(
        &self,
        adb_path: PathBuf,
        port: u16,
        timeout: Duration,
        enrich_serial: bool,
        enrich_battery: bool,
    ) -> (bool, DevicesSlice) {
        self.devices
            .refresh(adb_path, port, timeout, enrich_serial, enrich_battery)
    }

    pub fn device_start_tracking(&self, adb_path: PathBuf, port: u16, battery_poll_secs: u64) -> DevicesSlice {
        self.devices.start_tracking(adb_path, port, battery_poll_secs);
        self.devices.snapshot_slice()
    }

    pub fn device_stop_tracking(&self) -> DevicesSlice {
        self.devices.stop_tracking();
        self.devices.snapshot_slice()
    }

    pub fn device_select(&self, serial: Option<String>) -> (Option<String>, bool) {
        self.devices.select_device(serial)
    }

    pub fn device_enable_wifi(
        &self,
        adb_path: PathBuf,
        port: u16,
        usb_serial: &str,
        tcp_port: u16,
        retry_delays_ms: Option<Vec<u64>>,
    ) -> DeviceEnableWifiResult {
        self.devices
            .enable_wifi(adb_path, port, usb_serial, tcp_port, retry_delays_ms)
    }

    pub fn launch_route_eval(
        &self,
        initial_view: Option<&str>,
        is_reopen: bool,
        suppress_override: Option<bool>,
        override_devices: Option<&[crate::generated_protocol::DeviceSnapshotRow]>,
    ) -> (LaunchRoute, usize) {
        self.devices.evaluate_launch_route_current(
            initial_view,
            is_reopen,
            suppress_override,
            override_devices,
        )
    }

    pub fn apply_hub_command(&self, cmd: HubCommand) -> Result<serde_json::Value, String> {
        match cmd {
            HubCommand::Ping => {
                let (epoch, suppress) = self.devices.header_state();
                Ok(serde_json::json!({
                    "ok": true,
                    "session_id": self.session_id,
                    "adb_server_epoch": epoch,
                    "suppress_auto_mirror": suppress,
                }))
            }
            HubCommand::TrackReset => {
                self.devices.reset_track_state();
                Ok(serde_json::json!({ "ok": true, "epoch": 0, "suppress_auto_mirror": false }))
            }
            HubCommand::TrackStep {
                buf_len,
                header_valid,
                payload_len,
                eof_or_restart,
                frame_device_count,
            } => Ok(self.devices.track_step(
                buf_len,
                header_valid,
                payload_len,
                eof_or_restart,
                frame_device_count,
            )),
            HubCommand::TrackStreamStart { adb_path, port } => {
                let slice = self.device_start_tracking(PathBuf::from(adb_path), port, 30);
                Ok(serde_json::json!({
                    "ok": true,
                    "epoch": slice.adb_server_epoch,
                    "suppress_auto_mirror": slice.suppress_auto_mirror,
                }))
            }
            HubCommand::TrackStreamStop => {
                self.devices.stop_tracking();
                Ok(serde_json::json!({ "ok": true }))
            }
            other => {
                let mut hub = self.hub.lock().map_err(|_| "hub lock poisoned".to_string())?;
                Ok(hub.apply(other))
            }
        }
    }

    pub fn shutdown(&self) {
        self.devices.stop_tracking();
        self.notify.shutdown();
        self.clipboard.shutdown();
        self.cast.shutdown();
        self.files.shutdown();
        if let Ok(mut hub) = self.hub.lock() {
            hub.stop_track_relay();
        }
        self.adb.shutdown_all();
    }

    pub fn mark_devices_dirty(&self) -> (u64, u64) {
        self.bump_state(DIRTY_DEVICES)
    }
}

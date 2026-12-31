//! `DeviceHubState` command reducer over `amirror-adb` and `amirror-proto`.

use crate::profile_store::{DeviceProfile, ProfileStore};
use amirror_adb::{AdbClient, TrackNotification};
use amirror_proto::dedup::dedup_select_transport;
use amirror_proto::geometry::{
    fold_parity_width, zoom_clamp_axis_origin, zoom_clamp_content_height,
    zoom_effective_short_floor, zoom_next_step, zoom_step_accepted,
};
use amirror_proto::reverse::{reverse_cleanup_decision, stale_am_reverses};
use amirror_proto::route::{route_select_pair, select_wlan_route_ip};
use amirror_proto::track::{
    track_allow_auto_mirror, track_frame_status, track_next_epoch, track_next_suppress,
};
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use tokio::sync::mpsc;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct HubEffect {
    pub event: String,
    pub epoch: u64,
    pub suppress_auto_mirror: bool,
    pub allow_auto_mirror: bool,
    pub device_count: u64,
    pub restarted: bool,
    pub snapshot: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum HubCommand {
    Ping,
    TrackStep {
        buf_len: u64,
        header_valid: u64,
        payload_len: u64,
        eof_or_restart: u64,
        frame_device_count: u64,
    },
    TrackReset,
    TrackStreamStart {
        adb_path: String,
        port: u16,
    },
    TrackStreamStop,
    DedupSelect {
        same_serial: u64,
        a_online: u64,
        a_is_usb: u64,
        a_active_mirror: u64,
        a_pinned: u64,
        b_online: u64,
        b_is_usb: u64,
        b_active_mirror: u64,
        b_pinned: u64,
    },
    RouteSelectPair {
        iface_a: u64,
        ip_a: u64,
        iface_b: u64,
        ip_b: u64,
    },
    RouteSelectWlan {
        ip_route_output: String,
    },
    ReverseCleanupDecision {
        is_scrcpy_localabstract: u64,
        has_am_prefix: u64,
        is_valid_scid_suffix: u64,
        same_device_scope: u64,
        in_live_scids: u64,
    },
    ReverseFilterStale {
        listing: String,
        target_scope: String,
        live_scids: Vec<String>,
    },
    ZoomNextStep {
        direction: u64,
        current_pm: u64,
    },
    ZoomStepAccepted {
        direction: u64,
        candidate_long: u64,
        current_long: u64,
        min_long: u64,
        max_long: u64,
    },
    ZoomEffectiveShortFloor {
        avail_short: u64,
        toolbar_min_short: u64,
    },
    ZoomClampAxisOrigin {
        desired_origin: u64,
        win_size: u64,
        vis_min: u64,
        vis_len: u64,
    },
    ZoomClampContentHeight {
        proposed_h: u64,
        chrome_h: u64,
        vis_h: u64,
    },
    FoldParityWidth {
        avail_w: u64,
        avail_h: u64,
        inner_px_w: u64,
        inner_px_h: u64,
        inner_in_w_milli: u64,
        cur_px_w: u64,
        cur_px_h: u64,
        cur_in_w_milli: u64,
        saved_scale_milli: u64,
    },
    ProfileGet {
        serial: String,
    },
    ProfileSet {
        serial: String,
        profile: DeviceProfile,
    },
}

/// Separates state-revision/dirty-mask marking (run before enqueueing the notification so
/// no racing `snapshot_slice` can observe new device state with an old revision) from the
/// external wakeup callback (run after enqueueing, strictly outside all mutexes).
pub struct TrackWakeupHooks {
    pub mark_dirty: Arc<dyn Fn(u64) -> (u64, u64) + Send + Sync>,
    pub notify_wakeup: Arc<dyn Fn(u64, u64) + Send + Sync>,
}

pub struct DeviceHubState {
    pub session_id: u64,
    pub adb_server_epoch: u64,
    pub prev_device_count: u64,
    pub suppress_auto_mirror: u64,
    pub adb: Arc<AdbClient>,
    pub profiles: ProfileStore,
    effects: Arc<Mutex<VecDeque<HubEffect>>>,
    track_rx: Option<mpsc::Receiver<TrackNotification>>,
    wakeup_hooks: Option<TrackWakeupHooks>,
    relay_task: Option<tokio::task::JoinHandle<()>>,
    track_relayed: bool,
}

impl Drop for DeviceHubState {
    fn drop(&mut self) {
        self.stop_track_relay();
    }
}

impl DeviceHubState {
    pub fn new(session_id: u64, profile_path: Option<PathBuf>) -> Result<Self, String> {
        let adb = Arc::new(AdbClient::new()?);
        Self::new_with_adb(session_id, adb, profile_path)
    }

    pub fn new_with_adb(
        session_id: u64,
        adb: Arc<AdbClient>,
        profile_path: Option<PathBuf>,
    ) -> Result<Self, String> {
        let profiles = match profile_path {
            Some(p) => ProfileStore::open(p)?,
            None => ProfileStore::in_memory(),
        };
        Ok(Self {
            session_id,
            adb_server_epoch: 0,
            prev_device_count: 0,
            suppress_auto_mirror: 0,
            adb,
            profiles,
            effects: Arc::new(Mutex::new(VecDeque::new())),
            track_rx: None,
            wakeup_hooks: None,
            relay_task: None,
            track_relayed: false,
        })
    }

    /// Registers split dirty-mark and wakeup hooks invoked strictly outside all mutexes
    /// whenever an asynchronous `TrackNotification` arrives from the ADB tracker stream.
    pub fn set_wakeup_hooks(&mut self, hooks: TrackWakeupHooks) {
        self.wakeup_hooks = Some(hooks);
    }

    pub fn is_track_relayed(&self) -> bool {
        self.track_relayed
    }

    pub fn stop_track_relay(&mut self) {
        if let Some(handle) = self.relay_task.take() {
            handle.abort();
        }
        self.track_rx = None;
        self.track_relayed = false;
    }

    fn spawn_track_relay(&mut self) -> mpsc::Sender<TrackNotification> {
        self.stop_track_relay();
        let (tx, rx) = mpsc::channel(64);
        self.track_rx = Some(rx);
        if let Some(hooks) = self.wakeup_hooks.as_ref() {
            let mark_dirty = Arc::clone(&hooks.mark_dirty);
            let notify_wakeup = Arc::clone(&hooks.notify_wakeup);
            let (raw_tx, mut raw_rx) = mpsc::channel(64);
            self.track_relayed = true;
            self.relay_task = Some(self.adb.runtime().spawn(async move {
                while let Some(note) = raw_rx.recv().await {
                    if tx.is_closed() {
                        break;
                    }
                    let (rev, mask) = mark_dirty(crate::protocol::DIRTY_DEVICES);
                    if tx.send(note).await.is_err() {
                        break;
                    }
                    notify_wakeup(rev, mask);
                }
            }));
            raw_tx
        } else {
            tx
        }
    }

    pub fn drain_track_notifications(&mut self) -> usize {
        let mut drained = 0usize;
        if let Some(rx) = self.track_rx.as_mut() {
            while let Ok(note) = rx.try_recv() {
                self.adb_server_epoch = note.epoch;
                self.suppress_auto_mirror = u64::from(note.suppress_auto_mirror);
                self.prev_device_count = note.device_count;
                if let Ok(mut q) = self.effects.lock() {
                    q.push_back(HubEffect {
                        event: if note.restarted {
                            "adb_restarted".to_string()
                        } else {
                            "devices_changed".to_string()
                        },
                        epoch: note.epoch,
                        suppress_auto_mirror: note.suppress_auto_mirror,
                        allow_auto_mirror: note.allow_auto_mirror,
                        device_count: note.device_count,
                        restarted: note.restarted,
                        snapshot: note.snapshot,
                    });
                    drained = drained.saturating_add(1);
                }
            }
        }
        drained
    }

    pub fn effect_count(&self) -> usize {
        self.effects.lock().map(|q| q.len()).unwrap_or(0)
    }

    /// Drains queued track notifications exactly once and pops up to `max_items` effects.
    /// Returns `(drained_count, effects)`.
    pub fn poll_effects_with_drain(&mut self, max_items: usize) -> (usize, Vec<HubEffect>) {
        let drained = self.drain_track_notifications();
        let cap = if max_items == 0 { 64 } else { max_items };
        let mut out = Vec::new();
        if let Ok(mut q) = self.effects.lock() {
            while out.len() < cap {
                let Some(item) = q.pop_front() else {
                    break;
                };
                out.push(item);
            }
        }
        (drained, out)
    }

    pub fn poll_effects(&mut self, max_items: usize) -> Vec<HubEffect> {
        self.poll_effects_with_drain(max_items).1
    }

    pub fn apply(&mut self, cmd: HubCommand) -> serde_json::Value {
        match cmd {
            HubCommand::Ping => serde_json::json!({
                "ok": true,
                "session_id": self.session_id,
                "adb_server_epoch": self.adb_server_epoch,
                "suppress_auto_mirror": self.suppress_auto_mirror != 0,
            }),
            HubCommand::TrackReset => {
                self.adb.reset_track_state();
                self.stop_track_relay();
                self.adb_server_epoch = 0;
                self.prev_device_count = 0;
                self.suppress_auto_mirror = 0;
                serde_json::json!({ "ok": true, "epoch": 0, "suppress_auto_mirror": false })
            }
            HubCommand::TrackStep {
                buf_len,
                header_valid,
                payload_len,
                eof_or_restart,
                frame_device_count,
            } => {
                let status = track_frame_status(buf_len, header_valid, payload_len, eof_or_restart);
                let allow = track_allow_auto_mirror(
                    status,
                    self.prev_device_count,
                    frame_device_count,
                    self.suppress_auto_mirror,
                );
                let next_epoch = track_next_epoch(
                    status,
                    self.prev_device_count,
                    frame_device_count,
                    self.adb_server_epoch,
                );
                let next_suppress = track_next_suppress(
                    status,
                    self.prev_device_count,
                    frame_device_count,
                    self.suppress_auto_mirror,
                );
                self.adb_server_epoch = next_epoch;
                self.suppress_auto_mirror = next_suppress;
                if status == 1 {
                    self.prev_device_count = frame_device_count;
                } else if status >= 2 {
                    self.prev_device_count = 0;
                }
                serde_json::json!({
                    "ok": true,
                    "status": status,
                    "epoch": next_epoch,
                    "suppress_auto_mirror": next_suppress != 0,
                    "allow_auto_mirror": allow != 0,
                })
            }
            HubCommand::TrackStreamStart { adb_path, port } => {
                let persisted = self.adb.track_state();
                self.adb_server_epoch = persisted.epoch;
                self.prev_device_count = persisted.prev_device_count;
                self.suppress_auto_mirror = u64::from(persisted.suppress_auto_mirror);
                let tx = self.spawn_track_relay();
                self.adb
                    .start_track_devices(PathBuf::from(adb_path), port, tx);
                serde_json::json!({
                    "ok": true,
                    "epoch": persisted.epoch,
                    "suppress_auto_mirror": persisted.suppress_auto_mirror,
                })
            }
            HubCommand::TrackStreamStop => {
                self.adb.stop_track_devices();
                self.stop_track_relay();
                serde_json::json!({ "ok": true })
            }
            HubCommand::DedupSelect {
                same_serial,
                a_online,
                a_is_usb,
                a_active_mirror,
                a_pinned,
                b_online,
                b_is_usb,
                b_active_mirror,
                b_pinned,
            } => serde_json::json!({
                "ok": true,
                "decision": dedup_select_transport(
                    same_serial, a_online, a_is_usb, a_active_mirror, a_pinned,
                    b_online, b_is_usb, b_active_mirror, b_pinned,
                )
            }),
            HubCommand::RouteSelectPair {
                iface_a,
                ip_a,
                iface_b,
                ip_b,
            } => serde_json::json!({
                "ok": true,
                "decision": route_select_pair(iface_a, ip_a, iface_b, ip_b)
            }),
            HubCommand::RouteSelectWlan { ip_route_output } => serde_json::json!({
                "ok": true,
                "ip": select_wlan_route_ip(&ip_route_output)
            }),
            HubCommand::ReverseCleanupDecision {
                is_scrcpy_localabstract,
                has_am_prefix,
                is_valid_scid_suffix,
                same_device_scope,
                in_live_scids,
            } => serde_json::json!({
                "ok": true,
                "decision": reverse_cleanup_decision(
                    is_scrcpy_localabstract, has_am_prefix, is_valid_scid_suffix,
                    same_device_scope, in_live_scids,
                )
            }),
            HubCommand::ReverseFilterStale {
                listing,
                target_scope,
                live_scids,
            } => serde_json::json!({
                "ok": true,
                "remove": stale_am_reverses(&listing, &target_scope, &live_scids)
            }),
            HubCommand::ZoomNextStep {
                direction,
                current_pm,
            } => serde_json::json!({
                "ok": true,
                "step_pm": zoom_next_step(direction, current_pm)
            }),
            HubCommand::ZoomStepAccepted {
                direction,
                candidate_long,
                current_long,
                min_long,
                max_long,
            } => serde_json::json!({
                "ok": true,
                "accepted": zoom_step_accepted(direction, candidate_long, current_long, min_long, max_long) != 0
            }),
            HubCommand::ZoomEffectiveShortFloor {
                avail_short,
                toolbar_min_short,
            } => serde_json::json!({
                "ok": true,
                "min_short": zoom_effective_short_floor(avail_short, toolbar_min_short)
            }),
            HubCommand::ZoomClampAxisOrigin {
                desired_origin,
                win_size,
                vis_min,
                vis_len,
            } => serde_json::json!({
                "ok": true,
                "origin": zoom_clamp_axis_origin(desired_origin, win_size, vis_min, vis_len)
            }),
            HubCommand::ZoomClampContentHeight {
                proposed_h,
                chrome_h,
                vis_h,
            } => serde_json::json!({
                "ok": true,
                "height": zoom_clamp_content_height(proposed_h, chrome_h, vis_h)
            }),
            HubCommand::FoldParityWidth {
                avail_w,
                avail_h,
                inner_px_w,
                inner_px_h,
                inner_in_w_milli,
                cur_px_w,
                cur_px_h,
                cur_in_w_milli,
                saved_scale_milli,
            } => serde_json::json!({
                "ok": true,
                "width": fold_parity_width(
                    avail_w, avail_h, inner_px_w, inner_px_h, inner_in_w_milli,
                    cur_px_w, cur_px_h, cur_in_w_milli, saved_scale_milli,
                )
            }),
            HubCommand::ProfileGet { serial } => match self.profiles.get(&serial) {
                Ok(profile) => serde_json::json!({ "ok": true, "profile": profile }),
                Err(err) => serde_json::json!({ "ok": false, "error": err }),
            },
            HubCommand::ProfileSet { serial, profile } => {
                match self.profiles.set_preserving_extended(&serial, profile) {
                    Ok(()) => serde_json::json!({ "ok": true }),
                    Err(err) => serde_json::json!({ "ok": false, "error": err }),
                }
            }
        }
    }
}

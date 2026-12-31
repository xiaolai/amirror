//! Single-owner `DeviceCoordinator`: owns live `adb track-devices -l`, background
//! `ro.serialno` + battery enrichment, USB > Wi-Fi deduplication, friendly scan error
//! classification, Wi-Fi ADB enable/connect retry, and `LaunchRoutingPolicy`.
//!
//! Locking invariant:
//! - All blocking `adb` subprocess calls execute strictly OUTSIDE `inner`.
//! - `mark_dirty` performs lock-free `AtomicU64` updates just before releasing `inner`
//!   so no racing `snapshot_slice` can observe new device state with an old `state_rev`.
//! - `notify_wakeup` is invoked strictly AFTER releasing `inner`.

use crate::generated_protocol::{
    DeviceBatteryInfo, DeviceSnapshotRow, DevicesSlice, LaunchRoute, DIRTY_DEVICES, DIRTY_SESSIONS,
};
use crate::hub::HubEffect;
use crate::profile_store::is_valid_hardware_serial;
use amirror_adb::{
    classify_adb_connect_output, normalize_wifi_adb_endpoint_opts, parse_adb_devices,
    parse_battery_dumpsys, validate_adb_serial_arg, AdbClient, AdbDeviceRow, AdbRequest,
    BatteryInfo, TrackNotification, WifiConnectStatus, DEFAULT_WIFI_ADB_PORT,
};
use amirror_proto::dedup::{dedup_select_transport, DEDUP_SELECT_B};
use amirror_proto::route::{classify_ipv4, select_wlan_route_ip, IP_RFC1918_PRIVATE};
use amirror_proto::track::{
    track_allow_auto_mirror, track_frame_status, track_next_epoch, track_next_suppress,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet, VecDeque};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::sync::{mpsc, watch};

const MAX_EFFECTS: usize = 64;
const DEFAULT_ENRICH_TIMEOUT_MS: u64 = 3_000;
const DEFAULT_FAST_HW_TIMEOUT_MS: u64 = 1_500;
const DEFAULT_WIFI_RETRY_DELAYS_MS: &[u64] = &[400, 800, 1_200];

pub struct DeviceWakeupHooks {
    pub mark_dirty: Arc<dyn Fn(u64) -> (u64, u64) + Send + Sync>,
    pub notify_wakeup: Arc<dyn Fn(u64, u64) + Send + Sync>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceEnableWifiResult {
    pub ok: bool,
    pub status: String,
    pub endpoint: Option<String>,
    pub hardware_serial: Option<String>,
    pub attempts: u64,
    pub message: String,
}

#[derive(Default)]
struct CachedMeta {
    hw_queried: bool,
    hardware_serial: Option<String>,
    android_version: Option<String>,
    battery: Option<DeviceBatteryInfo>,
}

struct DeviceInner {
    generation: u64,
    track_seq: u64,
    devices: Vec<DeviceSnapshotRow>,
    selected_serial: Option<String>,
    adb_server_epoch: u64,
    prev_device_count: u64,
    suppress_auto_mirror: bool,
    last_allow_auto_mirror: bool,
    scan_error: Option<String>,
    tracking_active: bool,
    tracking_adb_path: Option<PathBuf>,
    tracking_port: u16,
    has_scanned: bool,
    scan_waiting_for_hw: bool,
    pending_hw_serials: HashSet<String>,
    enriched_cache: HashMap<String, CachedMeta>,
    effects: VecDeque<HubEffect>,
}

impl Default for DeviceInner {
    fn default() -> Self {
        Self {
            generation: 0,
            track_seq: 0,
            devices: Vec::new(),
            selected_serial: None,
            adb_server_epoch: 0,
            prev_device_count: 0,
            suppress_auto_mirror: false,
            last_allow_auto_mirror: true,
            scan_error: None,
            tracking_active: false,
            tracking_adb_path: None,
            tracking_port: 5037,
            has_scanned: false,
            scan_waiting_for_hw: false,
            pending_hw_serials: HashSet::new(),
            enriched_cache: HashMap::new(),
            effects: VecDeque::new(),
        }
    }
}

pub struct DeviceCoordinator {
    adb: Arc<AdbClient>,
    inner: Arc<Mutex<DeviceInner>>,
    wakeup: DeviceWakeupHooks,
    tasks: Mutex<DeviceTasks>,
}

#[derive(Default)]
struct DeviceTasks {
    relay_task: Option<tokio::task::JoinHandle<()>>,
    battery_task: Option<tokio::task::JoinHandle<()>>,
    stop_tx: Option<watch::Sender<bool>>,
}

impl Drop for DeviceCoordinator {
    fn drop(&mut self) {
        self.stop_tracking_inner(false);
    }
}

impl DeviceCoordinator {
    pub fn new(adb: Arc<AdbClient>, wakeup: DeviceWakeupHooks) -> Self {
        Self {
            adb,
            inner: Arc::new(Mutex::new(DeviceInner::default())),
            wakeup,
            tasks: Mutex::new(DeviceTasks::default()),
        }
    }

    pub fn stop_tracking(&self) {
        self.stop_tracking_inner(true);
    }

    fn stop_tracking_inner(&self, notify: bool) {
        let (relay, battery, stop_tx) = {
            let Ok(mut t) = self.tasks.lock() else {
                return;
            };
            (t.relay_task.take(), t.battery_task.take(), t.stop_tx.take())
        };
        if let Some(tx) = stop_tx {
            let _ = tx.send(true);
        }
        if let Some(h) = relay {
            h.abort();
        }
        if let Some(h) = battery {
            h.abort();
        }
        self.adb.stop_track_devices();
        let pending_wake = {
            let Ok(mut st) = self.inner.lock() else {
                return;
            };
            st.generation = st.generation.wrapping_add(1);
            let was_active = st.tracking_active;
            st.tracking_active = false;
            st.tracking_adb_path = None;
            st.pending_hw_serials.clear();
            st.scan_waiting_for_hw = false;
            if notify && was_active {
                Some((self.wakeup.mark_dirty)(DIRTY_DEVICES))
            } else {
                None
            }
        };
        if let Some((rev, mask)) = pending_wake {
            (self.wakeup.notify_wakeup)(rev, mask);
        }
    }

    pub fn start_tracking(&self, adb_path: PathBuf, port: u16, battery_poll_secs: u64) {
        self.stop_tracking_inner(false);
        let persisted = self.adb.track_state();
        let (my_gen, pending_wake) = {
            let Ok(mut st) = self.inner.lock() else {
                return;
            };
            st.generation = st.generation.wrapping_add(1);
            let prev_suppress = st.suppress_auto_mirror;
            st.adb_server_epoch = persisted.epoch;
            st.prev_device_count = persisted.prev_device_count;
            st.suppress_auto_mirror = persisted.suppress_auto_mirror;
            st.tracking_active = true;
            st.tracking_adb_path = Some(adb_path.clone());
            st.tracking_port = port;
            let bits = if prev_suppress != persisted.suppress_auto_mirror {
                DIRTY_DEVICES | DIRTY_SESSIONS
            } else {
                DIRTY_DEVICES
            };
            let wm = (self.wakeup.mark_dirty)(bits);
            (st.generation, wm)
        };
        (self.wakeup.notify_wakeup)(pending_wake.0, pending_wake.1);

        let (stop_tx, stop_rx) = watch::channel(false);
        let (tx, mut rx) = mpsc::channel::<TrackNotification>(64);
        let inner = Arc::clone(&self.inner);
        let adb = Arc::clone(&self.adb);
        let mark_dirty = Arc::clone(&self.wakeup.mark_dirty);
        let notify_wakeup = Arc::clone(&self.wakeup.notify_wakeup);
        let relay_adb_path = adb_path.clone();

        let relay_task = self.adb.runtime().spawn(async move {
            while let Some(note) = rx.recv().await {
                if *stop_rx.borrow() {
                    break;
                }
                // Resolve ro.serialno for newly seen online devices BEFORE publishing has_scanned
                // so USB > Wi-Fi dedup and hardware-keyed profiles are accurate on the first frame.
                let mut pre_hw: FreshMetaMap = HashMap::new();
                let mut pre_android_ver: Vec<(String, String)> = Vec::new();
                if !note.restarted {
                    let parsed_for_hw = parse_adb_devices(&note.snapshot);
                    let need_hw_serials: Vec<String> = {
                        let Ok(st) = inner.lock() else {
                            break;
                        };
                        if st.generation != my_gen {
                            break;
                        }
                        parsed_for_hw
                            .iter()
                            .filter(|r| {
                                r.online
                                    && !st
                                        .enriched_cache
                                        .get(&r.serial)
                                        .is_some_and(|c| c.hw_queried)
                            })
                            .map(|r| r.serial.clone())
                            .collect()
                    };
                    for serial in need_hw_serials {
                        if *stop_rx.borrow() {
                            return;
                        }
                        let adb_c = Arc::clone(&adb);
                        let path_c = relay_adb_path.clone();
                        let ser_c = serial.clone();
                        let hw = tokio::task::spawn_blocking(move || {
                            query_hardware_serial_with_timeout(
                                &adb_c,
                                &path_c,
                                port,
                                &ser_c,
                                DEFAULT_FAST_HW_TIMEOUT_MS,
                            )
                        })
                        .await
                        .ok()
                        .flatten();
                        if *stop_rx.borrow() {
                            return;
                        }
                        let need_ver = inner.lock().ok().is_some_and(|st| {
                            st.generation == my_gen
                                && st
                                    .enriched_cache
                                    .get(&serial)
                                    .is_none_or(|c| c.android_version.is_none())
                        });
                        if need_ver {
                            let adb_c = Arc::clone(&adb);
                            let path_c = relay_adb_path.clone();
                            let ser_c = serial.clone();
                            if let Some(ver) = tokio::task::spawn_blocking(move || {
                                query_android_version_with_timeout(
                                    &adb_c,
                                    &path_c,
                                    port,
                                    &ser_c,
                                    DEFAULT_FAST_HW_TIMEOUT_MS,
                                )
                            })
                            .await
                            .ok()
                            .flatten()
                            {
                                pre_android_ver.push((serial.clone(), ver));
                            }
                        }
                        pre_hw.insert(serial, (hw, None, true));
                    }
                }
                if *stop_rx.borrow() {
                    break;
                }
                let (wake, enrich_targets) = {
                    let Ok(mut st) = inner.lock() else {
                        break;
                    };
                    if st.generation != my_gen {
                        break;
                    }
                    for (serial, ver) in pre_android_ver {
                        let entry = st.enriched_cache.entry(serial).or_default();
                        if entry.android_version.is_none() {
                            entry.android_version = Some(ver);
                        }
                    }
                    let prev_suppress = st.suppress_auto_mirror;
                    let targets = apply_track_notification(
                        &mut st,
                        &note,
                        if pre_hw.is_empty() { None } else { Some(&pre_hw) },
                    );
                    let bits = if prev_suppress != st.suppress_auto_mirror {
                        DIRTY_DEVICES | DIRTY_SESSIONS
                    } else {
                        DIRTY_DEVICES
                    };
                    let wm = mark_dirty(bits);
                    (wm, targets)
                };
                notify_wakeup(wake.0, wake.1);
                if !enrich_targets.is_empty() {
                    spawn_enrichment_task(
                        Arc::clone(&adb),
                        Arc::clone(&inner),
                        Arc::clone(&mark_dirty),
                        Arc::clone(&notify_wakeup),
                        my_gen,
                        relay_adb_path.clone(),
                        port,
                        enrich_targets,
                        stop_rx.clone(),
                    );
                }
            }
        });

        let battery_task = if battery_poll_secs > 0 {
            let inner = Arc::clone(&self.inner);
            let adb = Arc::clone(&self.adb);
            let mark_dirty = Arc::clone(&self.wakeup.mark_dirty);
            let notify_wakeup = Arc::clone(&self.wakeup.notify_wakeup);
            let mut bat_stop_rx = stop_tx.subscribe();
            let interval = Duration::from_secs(battery_poll_secs.max(5));
            Some(self.adb.runtime().spawn(async move {
                loop {
                    tokio::select! {
                        _ = tokio::time::sleep(interval) => {}
                        _ = bat_stop_rx.changed() => break,
                    }
                    if *bat_stop_rx.borrow() {
                        break;
                    }
                    let targets: Vec<(String, bool, bool)> = {
                        let Ok(st) = inner.lock() else {
                            break;
                        };
                        if st.generation != my_gen || !st.tracking_active {
                            break;
                        }
                        st.devices
                            .iter()
                            .filter(|d| d.online)
                            .map(|d| {
                                let need_hw = !st
                                    .enriched_cache
                                    .get(&d.serial)
                                    .is_some_and(|c| c.hw_queried);
                                (d.serial.clone(), need_hw, true)
                            })
                            .collect()
                    };
                    if !targets.is_empty() {
                        spawn_enrichment_task(
                            Arc::clone(&adb),
                            Arc::clone(&inner),
                            Arc::clone(&mark_dirty),
                            Arc::clone(&notify_wakeup),
                            my_gen,
                            adb_path.clone(),
                            port,
                            targets,
                            bat_stop_rx.clone(),
                        );
                    }
                }
            }))
        } else {
            None
        };

        if let Ok(mut t) = self.tasks.lock() {
            t.relay_task = Some(relay_task);
            t.battery_task = battery_task;
            t.stop_tx = Some(stop_tx);
        }
        self.adb.start_track_devices(relay_adb_path_for_start(&self.inner), port, tx);
    }

    pub fn reset_track_state(&self) {
        self.stop_tracking_inner(false);
        self.adb.reset_track_state();
        let wake = {
            let Ok(mut st) = self.inner.lock() else {
                return;
            };
            let prev_suppress = st.suppress_auto_mirror;
            st.adb_server_epoch = 0;
            st.prev_device_count = 0;
            st.suppress_auto_mirror = false;
            st.last_allow_auto_mirror = true;
            st.devices.clear();
            st.enriched_cache.clear();
            st.selected_serial = None;
            st.effects.clear();
            let bits = if prev_suppress {
                DIRTY_DEVICES | DIRTY_SESSIONS
            } else {
                DIRTY_DEVICES
            };
            (self.wakeup.mark_dirty)(bits)
        };
        (self.wakeup.notify_wakeup)(wake.0, wake.1);
    }

    pub fn track_step(
        &self,
        buf_len: u64,
        header_valid: u64,
        payload_len: u64,
        eof_or_restart: u64,
        frame_device_count: u64,
    ) -> serde_json::Value {
        let (status, next_epoch, next_suppress, allow, wake) = {
            let Ok(mut st) = self.inner.lock() else {
                return serde_json::json!({ "ok": false, "error": "device coordinator poisoned" });
            };
            let prev_suppress = u64::from(st.suppress_auto_mirror);
            let status = track_frame_status(buf_len, header_valid, payload_len, eof_or_restart);
            let allow = track_allow_auto_mirror(
                status,
                st.prev_device_count,
                frame_device_count,
                prev_suppress,
            );
            let next_epoch = track_next_epoch(
                status,
                st.prev_device_count,
                frame_device_count,
                st.adb_server_epoch,
            );
            let next_suppress = track_next_suppress(
                status,
                st.prev_device_count,
                frame_device_count,
                prev_suppress,
            );
            st.adb_server_epoch = next_epoch;
            st.suppress_auto_mirror = next_suppress != 0;
            st.last_allow_auto_mirror = allow != 0;
            if status == 1 {
                st.prev_device_count = frame_device_count;
            } else if status >= 2 {
                st.prev_device_count = 0;
            }
            let bits = if prev_suppress != next_suppress {
                DIRTY_DEVICES | DIRTY_SESSIONS
            } else {
                DIRTY_DEVICES
            };
            let wm = (self.wakeup.mark_dirty)(bits);
            (status, next_epoch, next_suppress, allow, wm)
        };
        (self.wakeup.notify_wakeup)(wake.0, wake.1);
        serde_json::json!({
            "ok": true,
            "status": status,
            "epoch": next_epoch,
            "suppress_auto_mirror": next_suppress != 0,
            "allow_auto_mirror": allow != 0,
        })
    }

    pub fn refresh(
        &self,
        adb_path: PathBuf,
        port: u16,
        timeout: Duration,
        enrich_serial: bool,
        enrich_battery: bool,
    ) -> (bool, DevicesSlice) {
        let start_track_seq = self.inner.lock().map(|st| st.track_seq).unwrap_or(0);
        let mut req = AdbRequest::new(
            adb_path.clone(),
            port,
            vec!["devices".to_string(), "-l".to_string()],
        );
        req.timeout = timeout;
        let resp = self.adb.exec_blocking(&req);
        if !resp.success() {
            let err_raw = resp
                .error
                .unwrap_or_else(|| String::from_utf8_lossy(&resp.stderr).into_owned());
            let friendly = friendly_device_scan_message(&err_raw);
            let (slice, wake) = {
                let Ok(mut st) = self.inner.lock() else {
                    return (false, empty_slice());
                };
                // Preserve healthy live tracking rows on transient manual-refresh failure.
                if !(st.tracking_active && !st.devices.is_empty()) {
                    st.devices.clear();
                    st.enriched_cache.clear();
                    st.selected_serial = None;
                    st.pending_hw_serials.clear();
                    st.scan_waiting_for_hw = false;
                    st.has_scanned = true;
                }
                st.scan_error = Some(friendly);
                let wm = (self.wakeup.mark_dirty)(DIRTY_DEVICES);
                (build_slice(&st), wm)
            };
            (self.wakeup.notify_wakeup)(wake.0, wake.1);
            return (false, slice);
        }

        let parsed = parse_adb_devices(&resp.stdout_lossy());
        let mut sync_enriched: FreshMetaMap = HashMap::new();
        if enrich_serial || enrich_battery {
            for row in &parsed {
                if !row.online {
                    continue;
                }
                let hw = if enrich_serial {
                    query_hardware_serial_blocking(&self.adb, &adb_path, port, &row.serial)
                } else {
                    None
                };
                if enrich_serial && self.cached_android_version(&row.serial, hw.as_deref()).is_none() {
                    if let Some(ver) =
                        query_android_version_blocking(&self.adb, &adb_path, port, &row.serial)
                    {
                        if let Ok(mut st) = self.inner.lock() {
                            let entry = st.enriched_cache.entry(row.serial.clone()).or_default();
                            if entry.android_version.is_none() {
                                entry.android_version = Some(ver);
                            }
                        }
                    }
                }
                let bat = if enrich_battery {
                    query_battery_blocking(&self.adb, &adb_path, port, &row.serial)
                } else {
                    None
                };
                sync_enriched.insert(row.serial.clone(), (hw, bat, enrich_serial));
            }
        }

        let (slice, wake, bg_targets, my_gen) = {
            let Ok(mut st) = self.inner.lock() else {
                return (false, empty_slice());
            };
            // Never let a slower manual refresh overwrite a newer live track-devices snapshot.
            if st.track_seq != start_track_seq {
                return (true, build_slice(&st));
            }
            let bg = apply_parsed_rows(&mut st, &parsed, Some(&sync_enriched));
            st.scan_error = None;
            if enrich_serial {
                st.pending_hw_serials.clear();
                st.scan_waiting_for_hw = false;
                st.has_scanned = true;
            } else {
                update_pending_hw_state(&mut st, Some(&bg));
            }
            let wm = (self.wakeup.mark_dirty)(DIRTY_DEVICES);
            (build_slice(&st), wm, bg, st.generation)
        };
        (self.wakeup.notify_wakeup)(wake.0, wake.1);

        if !bg_targets.is_empty() && !(enrich_serial && enrich_battery) {
            let (_, rx) = watch::channel(false);
            spawn_enrichment_task(
                Arc::clone(&self.adb),
                Arc::clone(&self.inner),
                Arc::clone(&self.wakeup.mark_dirty),
                Arc::clone(&self.wakeup.notify_wakeup),
                my_gen,
                adb_path,
                port,
                bg_targets,
                rx,
            );
        }
        (true, slice)
    }

    pub fn select_device(&self, serial: Option<String>) -> (Option<String>, bool) {
        let normalized = serial
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let (selected, changed, wake) = {
            let Ok(mut st) = self.inner.lock() else {
                return (None, false);
            };
            if st.selected_serial == normalized {
                (st.selected_serial.clone(), false, None)
            } else {
                st.selected_serial = normalized;
                let wm = (self.wakeup.mark_dirty)(DIRTY_DEVICES);
                (st.selected_serial.clone(), true, Some(wm))
            }
        };
        if let Some((rev, mask)) = wake {
            (self.wakeup.notify_wakeup)(rev, mask);
        }
        (selected, changed)
    }

    pub fn enable_wifi(
        &self,
        adb_path: PathBuf,
        port: u16,
        usb_serial: &str,
        tcp_port: u16,
        retry_delays_ms: Option<Vec<u64>>,
    ) -> DeviceEnableWifiResult {
        let serial = match validate_adb_serial_arg(usb_serial) {
            Ok(s) => s,
            Err(err) => {
                return DeviceEnableWifiResult {
                    ok: false,
                    status: "failed".to_string(),
                    endpoint: None,
                    hardware_serial: None,
                    attempts: 0,
                    message: err,
                };
            }
        };
        if tcp_port == 0 {
            return DeviceEnableWifiResult {
                ok: false,
                status: "failed".to_string(),
                endpoint: None,
                hardware_serial: None,
                attempts: 0,
                message: "TCP/IP port must be between 1 and 65535.".to_string(),
            };
        }

        let mut wlan_req = AdbRequest::new(
            adb_path.clone(),
            port,
            vec![
                "-s".to_string(),
                serial.clone(),
                "shell".to_string(),
                "ip".to_string(),
                "-f".to_string(),
                "inet".to_string(),
                "addr".to_string(),
                "show".to_string(),
                "wlan0".to_string(),
            ],
        );
        wlan_req.timeout = Duration::from_secs(5);
        let wlan_out = self.adb.exec_blocking(&wlan_req).stdout_lossy();
        let mut resolved_ip = select_wlan_ip_from_outputs(&wlan_out, "");
        if resolved_ip.is_none() {
            let mut route_req = AdbRequest::new(
                adb_path.clone(),
                port,
                vec![
                    "-s".to_string(),
                    serial.clone(),
                    "shell".to_string(),
                    "ip".to_string(),
                    "route".to_string(),
                ],
            );
            route_req.timeout = Duration::from_secs(5);
            let route_out = self.adb.exec_blocking(&route_req).stdout_lossy();
            resolved_ip = select_wlan_ip_from_outputs(&wlan_out, &route_out);
        }
        let Some(ip) = resolved_ip else {
            return DeviceEnableWifiResult {
                ok: false,
                status: "failed".to_string(),
                endpoint: None,
                hardware_serial: None,
                attempts: 0,
                message: "Could not find a Wi-Fi IPv4 address on wlan0. Connect the phone to Wi-Fi and try again.".to_string(),
            };
        };

        let hw = query_hardware_serial_blocking(&self.adb, &adb_path, port, &serial);
        let mut tcpip_req = AdbRequest::new(
            adb_path.clone(),
            port,
            vec![
                "-s".to_string(),
                serial.clone(),
                "tcpip".to_string(),
                tcp_port.to_string(),
            ],
        );
        tcpip_req.timeout = Duration::from_secs(8);
        let tcp_resp = self.adb.exec_blocking(&tcpip_req);
        if !tcp_resp.success() {
            let msg = tcp_resp
                .error
                .unwrap_or_else(|| String::from_utf8_lossy(&tcp_resp.stderr).into_owned());
            return DeviceEnableWifiResult {
                ok: false,
                status: "failed".to_string(),
                endpoint: None,
                hardware_serial: hw,
                attempts: 0,
                message: if msg.trim().is_empty() {
                    format!("adb tcpip failed (exit {:?})", tcp_resp.status)
                } else {
                    msg.trim().to_string()
                },
            };
        }

        let raw_endpoint = format!("{ip}:{tcp_port}");
        let endpoint = match normalize_wifi_adb_endpoint_opts(&raw_endpoint, DEFAULT_WIFI_ADB_PORT, true) {
            Ok(ep) => ep,
            Err(err) => {
                return DeviceEnableWifiResult {
                    ok: false,
                    status: "failed".to_string(),
                    endpoint: Some(raw_endpoint),
                    hardware_serial: hw,
                    attempts: 0,
                    message: err,
                };
            }
        };

        let delays: Vec<u64> = retry_delays_ms
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| DEFAULT_WIFI_RETRY_DELAYS_MS.to_vec())
            .into_iter()
            .take(5)
            .map(|d| d.min(5_000))
            .collect();

        let adb = Arc::clone(&self.adb);
        let ep_clone = endpoint.clone();
        let (ok, status, message, attempts) = self.adb.runtime().block_on(connect_with_retry(
            &delays,
            |ms| tokio::time::sleep(Duration::from_millis(ms)),
            move || {
                let adb = Arc::clone(&adb);
                let adb_path = adb_path.clone();
                let ep = ep_clone.clone();
                async move {
                    let mut req = AdbRequest::new(
                        adb_path,
                        port,
                        vec!["connect".to_string(), ep],
                    );
                    req.timeout = Duration::from_secs(10);
                    let resp = adb.exec(&req).await;
                    if resp.timed_out || resp.cancelled || resp.error.is_some() {
                        let msg = resp.error.unwrap_or_else(|| "adb connect did not complete".to_string());
                        return Err(("failed".to_string(), msg));
                    }
                    let out = resp.stdout_lossy();
                    let err = String::from_utf8_lossy(&resp.stderr).into_owned();
                    let code = resp.status.unwrap_or(-1);
                    let classified = classify_adb_connect_output(&out, &err, code);
                    match classified.status {
                        WifiConnectStatus::Connected => Ok(classified.message),
                        WifiConnectStatus::Unauthorized => Err(("unauthorized".to_string(), classified.message)),
                        WifiConnectStatus::Failed => Err(("failed".to_string(), classified.message)),
                    }
                }
            },
        ));

        let wake = if ok {
            self.inner
                .lock()
                .ok()
                .map(|_guard| (self.wakeup.mark_dirty)(DIRTY_DEVICES))
        } else {
            None
        };
        if let Some((rev, mask)) = wake {
            (self.wakeup.notify_wakeup)(rev, mask);
        }

        DeviceEnableWifiResult {
            ok,
            status,
            endpoint: Some(endpoint),
            hardware_serial: hw,
            attempts,
            message,
        }
    }

    pub fn evaluate_launch_route_current(
        &self,
        initial_view: Option<&str>,
        is_reopen: bool,
        suppress_override: Option<bool>,
        override_devices: Option<&[DeviceSnapshotRow]>,
    ) -> (LaunchRoute, usize) {
        let Ok(st) = self.inner.lock() else {
            return (
                LaunchRoute {
                    kind: LaunchRoute::STAY_IN_TRAY.to_string(),
                    serial: None,
                    suppressed: false,
                },
                0,
            );
        };
        let list = override_devices.unwrap_or(&st.devices);
        let suppress = suppress_override.unwrap_or(st.suppress_auto_mirror || !st.last_allow_auto_mirror);
        let distinct = distinct_connectable_devices(list, &[], &[]);
        if override_devices.is_none() && !st.pending_hw_serials.is_empty() {
            return (pending_launch_route(), distinct.len());
        }
        let route = evaluate_launch_route(list, initial_view, is_reopen, suppress);
        (route, distinct.len())
    }

    pub fn snapshot_slice(&self) -> DevicesSlice {
        let Ok(st) = self.inner.lock() else {
            return empty_slice();
        };
        build_slice(&st)
    }

    pub fn header_state(&self) -> (u64, bool) {
        self.inner
            .lock()
            .map(|st| (st.adb_server_epoch, st.suppress_auto_mirror))
            .unwrap_or((0, false))
    }

    pub fn poll_effects(&self, max_items: usize) -> Vec<HubEffect> {
        let cap = if max_items == 0 { 64 } else { max_items };
        let mut out = Vec::new();
        if let Ok(mut st) = self.inner.lock() {
            while out.len() < cap {
                let Some(item) = st.effects.pop_front() else {
                    break;
                };
                out.push(item);
            }
        }
        out
    }

    pub fn effect_count(&self) -> usize {
        self.inner.lock().map(|st| st.effects.len()).unwrap_or(0)
    }

    pub fn cached_android_version(
        &self,
        serial: &str,
        hardware_serial: Option<&str>,
    ) -> Option<String> {
        let Ok(st) = self.inner.lock() else {
            return None;
        };
        if let Some(ver) = st
            .enriched_cache
            .get(serial)
            .and_then(|c| c.android_version.as_deref())
        {
            return Some(ver.to_string());
        }
        let hw = hardware_serial
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                st.enriched_cache
                    .get(serial)
                    .and_then(|c| c.hardware_serial.as_deref())
            });
        hw.and_then(|target_hw| {
            st.enriched_cache
                .values()
                .find(|c| {
                    c.hardware_serial.as_deref() == Some(target_hw)
                        && c.android_version.is_some()
                })
                .and_then(|c| c.android_version.clone())
        })
    }

    pub fn resolve_android_version_blocking(
        &self,
        adb_path: &Path,
        port: u16,
        serial: &str,
        hardware_serial: Option<&str>,
        timeout_ms: u64,
    ) -> Option<String> {
        if let Some(ver) = self.cached_android_version(serial, hardware_serial) {
            return Some(ver);
        }
        if adb_path.as_os_str().is_empty() || validate_adb_serial_arg(serial).is_err() {
            return None;
        }
        let ver = query_android_version_with_timeout(&self.adb, adb_path, port, serial, timeout_ms)?;
        if let Ok(mut st) = self.inner.lock() {
            let entry = st.enriched_cache.entry(serial.to_string()).or_default();
            if entry.android_version.is_none() {
                entry.android_version = Some(ver.clone());
            }
        }
        Some(ver)
    }
}

fn relay_adb_path_for_start(inner: &Arc<Mutex<DeviceInner>>) -> PathBuf {
    inner
        .lock()
        .ok()
        .and_then(|st| st.tracking_adb_path.clone())
        .unwrap_or_else(|| PathBuf::from("adb"))
}

fn empty_slice() -> DevicesSlice {
    DevicesSlice {
        devices: Vec::new(),
        selected_serial: None,
        adb_server_epoch: 0,
        suppress_auto_mirror: false,
        launch_route: LaunchRoute {
            kind: LaunchRoute::STAY_IN_TRAY.to_string(),
            serial: None,
            suppressed: false,
        },
        scan_error: None,
        tracking_active: false,
        has_scanned: false,
        prev_device_count: 0,
        pending_effects: 0,
    }
}

fn pending_launch_route() -> LaunchRoute {
    LaunchRoute {
        kind: LaunchRoute::STAY_IN_TRAY.to_string(),
        serial: None,
        suppressed: false,
    }
}

fn needs_hw_resolution_before_scan(row: &DeviceSnapshotRow) -> bool {
    row.online && !row.is_emulator && row.hardware_serial.is_none()
}

fn update_pending_hw_state(st: &mut DeviceInner, queued_targets: Option<&[(String, bool, bool)]>) {
    let unresolved: HashSet<String> = st
        .devices
        .iter()
        .filter(|d| needs_hw_resolution_before_scan(d))
        .filter(|d| {
            queued_targets.is_none_or(|targets| {
                targets.iter().any(|(s, need_hw, _)| *need_hw && s == &d.serial)
            })
        })
        .map(|d| d.serial.clone())
        .collect();
    if unresolved.is_empty() {
        st.pending_hw_serials.clear();
        st.scan_waiting_for_hw = false;
        st.has_scanned = true;
    } else {
        st.pending_hw_serials = unresolved;
        st.scan_waiting_for_hw = true;
        st.has_scanned = false;
    }
}

fn build_slice(st: &DeviceInner) -> DevicesSlice {
    let launch_route = if !st.pending_hw_serials.is_empty() {
        pending_launch_route()
    } else {
        evaluate_launch_route(
            &st.devices,
            None,
            false,
            st.suppress_auto_mirror || !st.last_allow_auto_mirror,
        )
    };
    DevicesSlice {
        devices: st.devices.clone(),
        selected_serial: st.selected_serial.clone(),
        adb_server_epoch: st.adb_server_epoch,
        suppress_auto_mirror: st.suppress_auto_mirror,
        launch_route,
        scan_error: st.scan_error.clone(),
        tracking_active: st.tracking_active,
        has_scanned: st.has_scanned,
        prev_device_count: st.prev_device_count,
        pending_effects: st.effects.len() as u64,
    }
}

fn push_effect(st: &mut DeviceInner, effect: HubEffect) {
    if st.effects.len() >= MAX_EFFECTS {
        let _ = st.effects.pop_front();
    }
    st.effects.push_back(effect);
}

pub fn snapshot_row_from_adb(
    row: &AdbDeviceRow,
    hardware_serial: Option<String>,
    battery: Option<DeviceBatteryInfo>,
) -> DeviceSnapshotRow {
    let meta = CachedMeta {
        hw_queried: hardware_serial.is_some(),
        hardware_serial,
        android_version: None,
        battery,
    };
    row_from_adb(row, Some(&meta))
}

fn row_from_adb(row: &AdbDeviceRow, cached: Option<&CachedMeta>) -> DeviceSnapshotRow {
    let is_emulator = row.serial.starts_with("emulator-");
    let transport_label = if row.online {
        if is_emulator {
            "Emulator".to_string()
        } else if row.is_wifi {
            "Wi-Fi".to_string()
        } else {
            "USB".to_string()
        }
    } else if row.state.eq_ignore_ascii_case("no permissions") {
        "No Permissions".to_string()
    } else {
        let mut chars = row.state.chars();
        match chars.next() {
            Some(first) => format!("{}{}", first.to_ascii_uppercase(), chars.as_str()),
            None => "Offline".to_string(),
        }
    };
    let hardware_serial = cached
        .and_then(|c| c.hardware_serial.clone())
        .or_else(|| is_valid_hardware_serial(&row.serial).then(|| row.serial.clone()));
    let battery = if row.online {
        cached.and_then(|c| c.battery)
    } else {
        None
    };
    DeviceSnapshotRow {
        serial: row.serial.clone(),
        state: row.state.clone(),
        online: row.online,
        unauthorized: row.unauthorized,
        model: row.model.clone(),
        product: row.product.clone(),
        transport_id: row.transport_id.clone(),
        display_name: row.display_name.clone(),
        is_wifi: row.is_wifi,
        is_emulator,
        transport_label,
        resolution: if row.online {
            "Auto".to_string()
        } else {
            row.state.clone()
        },
        hardware_serial,
        battery,
    }
}

fn apply_track_notification(
    st: &mut DeviceInner,
    note: &TrackNotification,
    pre_hw: Option<&FreshMetaMap>,
) -> Vec<(String, bool, bool)> {
    st.track_seq = st.track_seq.wrapping_add(1);
    st.adb_server_epoch = note.epoch;
    st.prev_device_count = note.device_count;
    st.suppress_auto_mirror = note.suppress_auto_mirror;
    st.last_allow_auto_mirror = note.allow_auto_mirror;
    let targets = if note.restarted {
        st.devices.clear();
        st.enriched_cache.clear();
        st.selected_serial = None;
        st.pending_hw_serials.clear();
        st.scan_waiting_for_hw = false;
        Vec::new()
    } else {
        let parsed = parse_adb_devices(&note.snapshot);
        st.scan_error = None;
        let bg = apply_parsed_rows(st, &parsed, pre_hw);
        update_pending_hw_state(st, None);
        bg
    };
    push_effect(
        st,
        HubEffect {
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
            snapshot: note.snapshot.clone(),
        },
    );
    targets
}

type FreshMetaMap = HashMap<String, (Option<String>, Option<DeviceBatteryInfo>, bool)>;

fn apply_parsed_rows(
    st: &mut DeviceInner,
    parsed: &[AdbDeviceRow],
    fresh: Option<&FreshMetaMap>,
) -> Vec<(String, bool, bool)> {
    let mut next_cache: HashMap<String, CachedMeta> = HashMap::new();
    let mut rows = Vec::with_capacity(parsed.len());
    let mut targets = Vec::new();
    for row in parsed {
        let mut meta = st
            .enriched_cache
            .remove(&row.serial)
            .unwrap_or_default();
        if !row.online {
            meta.battery = None;
            meta.android_version = None;
        }
        if let Some(fmap) = fresh {
            if let Some((hw, bat, _hw_was_queried)) = fmap.get(&row.serial) {
                // Only latch hw_queried=true on a valid resolved ro.serialno so transient failures retry.
                if let Some(h) = hw {
                    meta.hw_queried = true;
                    meta.hardware_serial = Some(h.clone());
                }
                if let Some(b) = bat {
                    meta.battery = Some(*b);
                }
            }
        }
        let need_hw = row.online && !meta.hw_queried;
        let need_bat = row.online && meta.battery.is_none();
        if need_hw || need_bat {
            targets.push((row.serial.clone(), need_hw, need_bat));
        }
        rows.push(row_from_adb(row, Some(&meta)));
        next_cache.insert(row.serial.clone(), meta);
    }
    st.enriched_cache = next_cache;
    st.devices = rows;
    if let Some(sel) = st.selected_serial.as_deref() {
        if !st.devices.iter().any(|d| d.serial == sel) {
            st.selected_serial = st.devices.first().map(|d| d.serial.clone());
        }
    } else {
        st.selected_serial = st.devices.first().map(|d| d.serial.clone());
    }
    targets
}

type EnrichmentUpdate = (
    String,
    bool,
    Option<String>,
    Option<String>,
    Option<DeviceBatteryInfo>,
);

#[allow(clippy::too_many_arguments)]
fn spawn_enrichment_task(
    adb: Arc<AdbClient>,
    inner: Arc<Mutex<DeviceInner>>,
    mark_dirty: Arc<dyn Fn(u64) -> (u64, u64) + Send + Sync>,
    notify_wakeup: Arc<dyn Fn(u64, u64) + Send + Sync>,
    my_gen: u64,
    adb_path: PathBuf,
    port: u16,
    targets: Vec<(String, bool, bool)>,
    stop_rx: watch::Receiver<bool>,
) {
    let adb_rt = Arc::clone(&adb);
    adb_rt.runtime().spawn(async move {
        let mut updates: Vec<EnrichmentUpdate> = Vec::new();
        for (serial, need_hw, need_bat) in targets {
            if *stop_rx.borrow() {
                return;
            }
            let hw = if need_hw {
                let adb_c = Arc::clone(&adb);
                let path_c = adb_path.clone();
                let ser_c = serial.clone();
                let queried = tokio::task::spawn_blocking(move || {
                    query_hardware_serial_blocking(&adb_c, &path_c, port, &ser_c)
                })
                .await
                .ok()
                .flatten();
                queried
            } else {
                None
            };
            if *stop_rx.borrow() {
                return;
            }
            let need_ver = inner.lock().ok().is_some_and(|st| {
                st.generation == my_gen
                    && st
                        .enriched_cache
                        .get(&serial)
                        .is_none_or(|c| c.android_version.is_none())
            });
            if need_ver {
                let adb_c = Arc::clone(&adb);
                let path_c = adb_path.clone();
                let ser_c = serial.clone();
                if let Some(ver) = tokio::task::spawn_blocking(move || {
                    query_android_version_blocking(&adb_c, &path_c, port, &ser_c)
                })
                .await
                .ok()
                .flatten()
                {
                    if let Ok(mut st) = inner.lock() {
                        if st.generation == my_gen {
                            let entry = st.enriched_cache.entry(serial.clone()).or_default();
                            if entry.android_version.is_none() {
                                entry.android_version = Some(ver);
                            }
                        }
                    }
                }
            }
            if *stop_rx.borrow() {
                return;
            }
            let bat = if need_bat {
                let adb_c = Arc::clone(&adb);
                let path_c = adb_path.clone();
                let ser_c = serial.clone();
                tokio::task::spawn_blocking(move || {
                    query_battery_blocking(&adb_c, &path_c, port, &ser_c)
                })
                .await
                .ok()
                .flatten()
            } else {
                None
            };
            updates.push((serial, need_hw, hw, None, bat));
        }

        if updates.is_empty() {
            return;
        }
        let wake = {
            let Ok(mut st) = inner.lock() else {
                return;
            };
            if st.generation != my_gen {
                return;
            }
            let mut changed = false;
            let st_inner = &mut *st;
            for (serial, hw_queried, hw, android_ver, bat) in updates {
                if hw_queried {
                    st_inner.pending_hw_serials.remove(&serial);
                }
                let Some(row) = st_inner.devices.iter_mut().find(|d| d.serial == serial && d.online) else {
                    continue;
                };
                let entry = st_inner.enriched_cache.entry(serial).or_default();
                if hw_queried {
                    if let Some(h) = hw {
                        entry.hw_queried = true;
                        if entry.hardware_serial.as_deref() != Some(h.as_str()) {
                            entry.hardware_serial = Some(h.clone());
                        }
                        if row.hardware_serial.as_deref() != Some(h.as_str()) {
                            row.hardware_serial = Some(h);
                            changed = true;
                        }
                    }
                }
                if let Some(ver) = android_ver {
                    if entry.android_version.is_none() {
                        entry.android_version = Some(ver);
                    }
                }
                if let Some(b) = bat {
                    if row.battery != Some(b) {
                        entry.battery = Some(b);
                        row.battery = Some(b);
                        changed = true;
                    }
                }
            }
            st_inner.pending_hw_serials.retain(|s| {
                st_inner
                    .devices
                    .iter()
                    .any(|d| d.serial == *s && needs_hw_resolution_before_scan(d))
            });
            if st_inner.scan_waiting_for_hw && st_inner.pending_hw_serials.is_empty() {
                st_inner.scan_waiting_for_hw = false;
                st_inner.has_scanned = true;
                changed = true;
            }
            if changed {
                Some(mark_dirty(DIRTY_DEVICES))
            } else {
                None
            }
        };
        if let Some((rev, mask)) = wake {
            notify_wakeup(rev, mask);
        }
    });
}

fn query_hardware_serial_blocking(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
) -> Option<String> {
    query_hardware_serial_with_timeout(adb, adb_path, port, serial, DEFAULT_ENRICH_TIMEOUT_MS)
}

fn query_hardware_serial_with_timeout(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    timeout_ms: u64,
) -> Option<String> {
    let mut req = AdbRequest::new(
        adb_path.to_path_buf(),
        port,
        vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "getprop".to_string(),
            "ro.serialno".to_string(),
        ],
    );
    req.timeout = Duration::from_millis(timeout_ms);
    req.max_output_bytes = 4 * 1024;
    let resp = adb.exec_blocking(&req);
    if !resp.success() || resp.stdout_truncated {
        return None;
    }
    let candidate = resp.stdout_lossy().trim().to_string();
    is_valid_hardware_serial(&candidate).then_some(candidate)
}

fn query_android_version_blocking(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
) -> Option<String> {
    query_android_version_with_timeout(adb, adb_path, port, serial, DEFAULT_ENRICH_TIMEOUT_MS)
}

fn query_android_version_with_timeout(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    timeout_ms: u64,
) -> Option<String> {
    let mut req = AdbRequest::new(
        adb_path.to_path_buf(),
        port,
        vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "getprop".to_string(),
            "ro.build.version.release".to_string(),
        ],
    );
    req.timeout = Duration::from_millis(timeout_ms);
    req.max_output_bytes = 1024;
    let resp = adb.exec_blocking(&req);
    if !resp.success() || resp.stdout_truncated {
        return None;
    }
    let trimmed = resp.stdout_lossy().trim().to_string();
    (!trimmed.is_empty()).then_some(trimmed)
}

fn to_proto_battery(info: BatteryInfo) -> DeviceBatteryInfo {
    DeviceBatteryInfo {
        level: info.level,
        charging: info.charging,
        status: info.status,
        wireless_powered: info.wireless_powered,
    }
}

fn query_battery_blocking(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
) -> Option<DeviceBatteryInfo> {
    let mut req = AdbRequest::new(
        adb_path.to_path_buf(),
        port,
        vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "dumpsys".to_string(),
            "battery".to_string(),
        ],
    );
    req.timeout = Duration::from_millis(DEFAULT_ENRICH_TIMEOUT_MS);
    req.max_output_bytes = 64 * 1024;
    let resp = adb.exec_blocking(&req);
    if !resp.success() || resp.stdout_truncated {
        return None;
    }
    let parsed = parse_battery_dumpsys(&resp.stdout_lossy());
    if parsed.level.is_some() {
        Some(to_proto_battery(parsed))
    } else {
        None
    }
}

/// Classifies raw ADB scan failures into concise user-facing guidance.
pub fn friendly_device_scan_message(raw: &str) -> String {
    let lower = raw.to_ascii_lowercase();
    if lower.contains("5037")
        || lower.contains("connection refused")
        || lower.contains("cannot connect to daemon")
        || lower.contains("cannot start server")
        || lower.contains("failed to check server version")
        || lower.contains("protocol fault")
    {
        return "ADB daemon is not running. Connect an Android device via USB or run 'adb start-server', then click Refresh.".to_string();
    }
    if lower.contains("no such file") || lower.contains("not found") || lower.contains("executable") {
        return "ADB executable could not be found. Check aMirror's bundled tools or reinstall the app.".to_string();
    }
    "Device scan failed. Check USB debugging or restart ADB, then click Refresh.".to_string()
}

/// Extracts a valid RFC1918 IPv4 address from `ip -f inet addr show wlan0` or `ip route`.
pub fn select_wlan_ip_from_outputs(ip_addr_output: &str, ip_route_output: &str) -> Option<String> {
    for raw_line in ip_addr_output.lines() {
        let line = raw_line.trim();
        if let Some((_, rest)) = line.split_once("inet ") {
            let token = rest
                .split(|c: char| c == '/' || c.is_whitespace())
                .next()
                .unwrap_or("");
            if classify_ipv4(token) == IP_RFC1918_PRIVATE {
                return Some(token.to_string());
            }
        }
    }
    select_wlan_route_ip(ip_route_output)
}

/// Deduplicates online devices by `hardware_serial` (falling back to `serial`),
/// preferring active > pinned > USB > Wi-Fi via `amirror_proto::dedup::dedup_select_transport`.
pub fn distinct_connectable_devices(
    devices: &[DeviceSnapshotRow],
    active_serials: &[String],
    pinned_serials: &[String],
) -> Vec<DeviceSnapshotRow> {
    let mut result: Vec<DeviceSnapshotRow> = Vec::new();
    let mut index_by_key: HashMap<String, usize> = HashMap::new();
    for dev in devices {
        if !dev.online {
            continue;
        }
        let key = dev
            .hardware_serial
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&dev.serial)
            .to_string();
        if let Some(&idx) = index_by_key.get(&key) {
            let cur = &result[idx];
            let pick = dedup_select_transport(
                1,
                u64::from(cur.online),
                u64::from(!cur.is_wifi),
                u64::from(active_serials.iter().any(|s| s == &cur.serial)),
                u64::from(pinned_serials.iter().any(|s| s == &cur.serial)),
                u64::from(dev.online),
                u64::from(!dev.is_wifi),
                u64::from(active_serials.iter().any(|s| s == &dev.serial)),
                u64::from(pinned_serials.iter().any(|s| s == &dev.serial)),
            );
            if pick == DEDUP_SELECT_B {
                result[idx] = dev.clone();
            }
        } else {
            index_by_key.insert(key, result.len());
            result.push(dev.clone());
        }
    }
    result
}

/// Evaluates `LaunchRoutingPolicy` (`0 -> tray`, `1 -> auto-mirror`, `2+ -> hub`),
/// respecting explicit `initial_view`, `is_reopen`, and `suppress_auto_mirror`.
pub fn evaluate_launch_route(
    devices: &[DeviceSnapshotRow],
    initial_view: Option<&str>,
    is_reopen: bool,
    suppress_auto_mirror: bool,
) -> LaunchRoute {
    if !is_reopen {
        if let Some(view) = initial_view.map(str::trim).filter(|s| !s.is_empty()) {
            return LaunchRoute {
                kind: if view == "mirror_cast" {
                    LaunchRoute::STAY_IN_TRAY
                } else {
                    LaunchRoute::SHOW_HUB
                }
                .to_string(),
                serial: None,
                suppressed: false,
            };
        }
    }
    let connectable = distinct_connectable_devices(devices, &[], &[]);
    if is_reopen {
        return match connectable.len() {
            1 => LaunchRoute {
                kind: LaunchRoute::MIRROR_DEVICE.to_string(),
                serial: Some(connectable[0].serial.clone()),
                suppressed: false,
            },
            _ => LaunchRoute {
                kind: LaunchRoute::SHOW_HUB.to_string(),
                serial: None,
                suppressed: false,
            },
        };
    }
    match connectable.len() {
        0 => LaunchRoute {
            kind: LaunchRoute::STAY_IN_TRAY.to_string(),
            serial: None,
            suppressed: false,
        },
        1 if suppress_auto_mirror => LaunchRoute {
            kind: LaunchRoute::SHOW_HUB.to_string(),
            serial: None,
            suppressed: true,
        },
        1 => LaunchRoute {
            kind: LaunchRoute::MIRROR_DEVICE.to_string(),
            serial: Some(connectable[0].serial.clone()),
            suppressed: false,
        },
        _ => LaunchRoute {
            kind: LaunchRoute::SHOW_HUB.to_string(),
            serial: None,
            suppressed: false,
        },
    }
}

/// Bounded retry loop for post-`adb tcpip` wireless connection attempts.
pub async fn connect_with_retry<S, SFut, C, CFut>(
    delays_ms: &[u64],
    mut sleep_fn: S,
    mut connect_fn: C,
) -> (bool, String, String, u64)
where
    S: FnMut(u64) -> SFut,
    SFut: Future<Output = ()>,
    C: FnMut() -> CFut,
    CFut: Future<Output = Result<String, (String, String)>>,
{
    let total = delays_ms.len().max(1);
    let mut last_status = "failed".to_string();
    let mut last_msg = "Wireless ADB connection failed.".to_string();
    for idx in 0..total {
        let delay = delays_ms.get(idx).copied().unwrap_or(0);
        if delay > 0 {
            sleep_fn(delay).await;
        }
        match connect_fn().await {
            Ok(msg) => return (true, "connected".to_string(), msg, (idx + 1) as u64),
            Err((status, msg)) => {
                last_status = status;
                last_msg = msg;
            }
        }
    }
    (false, last_status, last_msg, total as u64)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn make_row(serial: &str, online: bool, is_wifi: bool, hw: Option<&str>) -> DeviceSnapshotRow {
        DeviceSnapshotRow {
            serial: serial.to_string(),
            state: if online { "device" } else { "offline" }.to_string(),
            online,
            unauthorized: false,
            model: None,
            product: None,
            transport_id: None,
            display_name: serial.to_string(),
            is_wifi,
            is_emulator: serial.starts_with("emulator-"),
            transport_label: if online {
                if is_wifi { "Wi-Fi" } else { "USB" }
            } else {
                "Offline"
            }
            .to_string(),
            resolution: if online { "Auto" } else { "offline" }.to_string(),
            hardware_serial: hw.map(ToString::to_string),
            battery: None,
        }
    }

    fn test_coord() -> (DeviceCoordinator, Arc<AtomicU64>, Arc<AtomicU64>) {
        let rev = Arc::new(AtomicU64::new(0));
        let wakes = Arc::new(AtomicU64::new(0));
        let rev_m = Arc::clone(&rev);
        let wakes_n = Arc::clone(&wakes);
        let adb = Arc::new(AdbClient::new().expect("adb client"));
        let coord = DeviceCoordinator::new(
            adb,
            DeviceWakeupHooks {
                mark_dirty: Arc::new(move |bits| (rev_m.fetch_add(1, Ordering::AcqRel) + 1, bits)),
                notify_wakeup: Arc::new(move |_, _| {
                    wakes_n.fetch_add(1, Ordering::AcqRel);
                }),
            },
        );
        (coord, rev, wakes)
    }

    #[test]
    fn dedup_prefers_usb_over_wifi_regardless_of_order() {
        let usb = make_row("R3CR123", true, false, Some("HW1"));
        let wifi = make_row("192.0.2.10:5555", true, true, Some("HW1"));
        let other = make_row("R3CR999", true, false, Some("HW2"));

        let d1 = distinct_connectable_devices(&[wifi.clone(), usb.clone()], &[], &[]);
        assert_eq!(d1.len(), 1);
        assert_eq!(d1[0].serial, "R3CR123");

        let d2 = distinct_connectable_devices(&[usb.clone(), wifi.clone()], &[], &[]);
        assert_eq!(d2.len(), 1);
        assert_eq!(d2[0].serial, "R3CR123");

        let d3 = distinct_connectable_devices(&[wifi, usb, other], &[], &[]);
        assert_eq!(d3.len(), 2);
    }

    #[test]
    fn launch_route_covers_zero_one_two_and_suppress() {
        let usb = make_row("R3CR123", true, false, Some("HW1"));
        let wifi = make_row("192.0.2.10:5555", true, true, Some("HW1"));
        let second = make_row("R3CR999", true, false, Some("HW2"));
        let offline = make_row("OFF1", false, false, None);

        assert_eq!(evaluate_launch_route(&[], None, false, false).kind, "stay_in_tray");
        assert_eq!(evaluate_launch_route(&[offline], None, false, false).kind, "stay_in_tray");
        let one = evaluate_launch_route(&[wifi.clone(), usb.clone()], None, false, false);
        assert_eq!(one.kind, "mirror_device");
        assert_eq!(one.serial.as_deref(), Some("R3CR123"));
        assert!(!one.suppressed);

        let suppressed = evaluate_launch_route(std::slice::from_ref(&usb), None, false, true);
        assert_eq!(suppressed.kind, "show_hub");
        assert!(suppressed.suppressed);

        assert_eq!(evaluate_launch_route(&[usb.clone(), second], None, false, false).kind, "show_hub");
        assert_eq!(evaluate_launch_route(std::slice::from_ref(&usb), Some("files"), false, false).kind, "show_hub");
        assert_eq!(evaluate_launch_route(&[usb], Some("mirror_cast"), false, false).kind, "stay_in_tray");
    }

    #[test]
    fn track_eof_and_restart_bump_epoch_and_suppress() {
        let (coord, rev, wakes) = test_coord();
        let step1 = coord.track_step(4, 1, 0, 0, 1);
        assert_eq!(step1["epoch"], 0);
        assert_eq!(step1["suppress_auto_mirror"], false);

        let step_eof = coord.track_step(0, 0, 0, 1, 0);
        assert_eq!(step_eof["epoch"], 1);
        assert_eq!(step_eof["suppress_auto_mirror"], true);
        assert_eq!(step_eof["allow_auto_mirror"], false);

        let slice = coord.snapshot_slice();
        assert_eq!(slice.adb_server_epoch, 1);
        assert!(slice.suppress_auto_mirror);
        assert_eq!(rev.load(Ordering::Acquire), 2);
        assert_eq!(wakes.load(Ordering::Acquire), 2);

        coord.reset_track_state();
        let after = coord.snapshot_slice();
        assert_eq!(after.adb_server_epoch, 0);
        assert!(!after.suppress_auto_mirror);
    }

    #[test]
    fn friendly_scan_messages_and_connect_with_retry_work() {
        assert!(friendly_device_scan_message("connection refused 5037").contains("ADB daemon is not running"));
        assert!(friendly_device_scan_message("adb: No such file or directory").contains("ADB executable could not be found"));
        assert!(friendly_device_scan_message("unknown error").contains("Device scan failed."));

        let rt = tokio::runtime::Runtime::new().unwrap();
        let attempt = Arc::new(AtomicU64::new(0));
        let a_c = Arc::clone(&attempt);
        let sleeps = Arc::new(Mutex::new(Vec::new()));
        let s_c = Arc::clone(&sleeps);
        let (ok, status, msg, count) = rt.block_on(connect_with_retry(
            &[400, 800, 1_200],
            move |d| {
                let s = Arc::clone(&s_c);
                async move {
                    s.lock().unwrap().push(d);
                }
            },
            move || {
                let n = a_c.fetch_add(1, Ordering::AcqRel) + 1;
                async move {
                    if n < 3 {
                        Err(("failed".to_string(), "refused".to_string()))
                    } else {
                        Ok("connected to 192.0.2.5:5555".to_string())
                    }
                }
            },
        ));
        assert!(ok);
        assert_eq!(status, "connected");
        assert!(msg.contains("connected"));
        assert_eq!(count, 3);
        assert_eq!(attempt.load(Ordering::Acquire), 3);
        assert_eq!(*sleeps.lock().unwrap(), vec![400, 800, 1_200]);

        // 1st-attempt success returns immediately after the initial backoff without extra attempts.
        let a1 = Arc::new(AtomicU64::new(0));
        let a1_c = Arc::clone(&a1);
        let sleeps1 = Arc::new(Mutex::new(Vec::new()));
        let s1_c = Arc::clone(&sleeps1);
        let (ok1, st1, _, n1) = rt.block_on(connect_with_retry(
            &[10, 20, 30],
            move |d| {
                let s = Arc::clone(&s1_c);
                async move {
                    s.lock().unwrap().push(d);
                }
            },
            move || {
                a1_c.fetch_add(1, Ordering::AcqRel);
                async { Ok("connected to 192.0.2.5:5555".to_string()) }
            },
        ));
        assert!(ok1);
        assert_eq!(st1, "connected");
        assert_eq!(n1, 1);
        assert_eq!(a1.load(Ordering::Acquire), 1);
        assert_eq!(*sleeps1.lock().unwrap(), vec![10]);

        // Persistent refusal stops at bounded 3 attempts and returns final error.
        let a_fail = Arc::new(AtomicU64::new(0));
        let af_c = Arc::clone(&a_fail);
        let sleeps_f = Arc::new(Mutex::new(Vec::new()));
        let sf_c = Arc::clone(&sleeps_f);
        let (ok_f, st_f, msg_f, n_f) = rt.block_on(connect_with_retry(
            &[50, 100, 150],
            move |d| {
                let s = Arc::clone(&sf_c);
                async move {
                    s.lock().unwrap().push(d);
                }
            },
            move || {
                let n = af_c.fetch_add(1, Ordering::AcqRel) + 1;
                async move { Err(("failed".to_string(), format!("fail {n}"))) }
            },
        ));
        assert!(!ok_f);
        assert_eq!(st_f, "failed");
        assert_eq!(msg_f, "fail 3");
        assert_eq!(n_f, 3);
        assert_eq!(a_fail.load(Ordering::Acquire), 3);
        assert_eq!(*sleeps_f.lock().unwrap(), vec![50, 100, 150]);
    }

    #[test]
    fn hw_queried_retries_and_eof_allow_false_suppresses_route() {
        let mut st = DeviceInner::default();
        let parsed = parse_adb_devices("192.0.2.10:5555\tdevice model:Pixel\n");
        let mut fail_hw: FreshMetaMap = HashMap::new();
        fail_hw.insert("192.0.2.10:5555".to_string(), (None, None, true));
        let targets = apply_parsed_rows(&mut st, &parsed, Some(&fail_hw));
        assert_eq!(targets.len(), 1);
        assert!(targets[0].1, "transient None hw lookup must keep need_hw=true");
        assert!(!st.enriched_cache["192.0.2.10:5555"].hw_queried);

        let mut ok_hw: FreshMetaMap = HashMap::new();
        ok_hw.insert("192.0.2.10:5555".to_string(), (Some("HW-123".to_string()), None, true));
        let targets2 = apply_parsed_rows(&mut st, &parsed, Some(&ok_hw));
        assert!(!targets2.iter().any(|t| t.1));
        assert!(st.enriched_cache["192.0.2.10:5555"].hw_queried);

        // EOF before first scan produces allow_auto_mirror=false even when suppress_auto_mirror=false.
        let note = TrackNotification {
            snapshot: "R3CR123\tdevice model:Pixel\n".to_string(),
            device_count: 1,
            epoch: 1,
            suppress_auto_mirror: false,
            allow_auto_mirror: false,
            restarted: false,
        };
        let _ = apply_track_notification(&mut st, &note, None);
        let slice = build_slice(&st);
        assert_eq!(slice.launch_route.kind, "show_hub");
        assert!(slice.launch_route.suppressed);
    }

    #[test]
    fn unresolved_wifi_holds_has_scanned_and_launch_route_until_settled() {
        let (coord, _, _) = test_coord();
        let note = TrackNotification {
            snapshot: "R3CR123\tdevice model:Pixel\n192.0.2.10:5555\tdevice model:Pixel\n".to_string(),
            device_count: 2,
            epoch: 0,
            suppress_auto_mirror: false,
            allow_auto_mirror: true,
            restarted: false,
        };
        {
            let mut st = coord.inner.lock().unwrap();
            let _ = apply_track_notification(&mut st, &note, None);
            assert!(!st.has_scanned);
            assert!(st.scan_waiting_for_hw);
            assert!(st.pending_hw_serials.contains("192.0.2.10:5555"));
            let slice = build_slice(&st);
            assert!(!slice.has_scanned);
            assert_eq!(slice.launch_route.kind, LaunchRoute::STAY_IN_TRAY);
        }
        let (cur_route, _) = coord.evaluate_launch_route_current(None, false, None, None);
        assert_eq!(cur_route.kind, LaunchRoute::STAY_IN_TRAY);

        // Once ro.serialno resolves to match USB, dedup collapses to 1 USB device and publishes.
        let mut pre_hw: FreshMetaMap = HashMap::new();
        pre_hw.insert(
            "192.0.2.10:5555".to_string(),
            (Some("R3CR123".to_string()), None, true),
        );
        {
            let mut st = coord.inner.lock().unwrap();
            let _ = apply_track_notification(&mut st, &note, Some(&pre_hw));
            assert!(st.has_scanned);
            assert!(!st.scan_waiting_for_hw);
            assert!(st.pending_hw_serials.is_empty());
            let slice = build_slice(&st);
            assert!(slice.has_scanned);
            assert_eq!(slice.launch_route.kind, LaunchRoute::MIRROR_DEVICE);
            assert_eq!(slice.launch_route.serial.as_deref(), Some("R3CR123"));
        }

        // Clean settlement with None (e.g. broken device after retry) clears pending and sets has_scanned=true.
        {
            let mut st = coord.inner.lock().unwrap();
            let note_wifi_only = TrackNotification {
                snapshot: "192.0.2.99:5555\tdevice model:Pixel\n".to_string(),
                device_count: 1,
                epoch: 0,
                suppress_auto_mirror: false,
                allow_auto_mirror: true,
                restarted: false,
            };
            let _ = apply_track_notification(&mut st, &note_wifi_only, None);
            assert!(!st.has_scanned);
            st.pending_hw_serials.remove("192.0.2.99:5555");
            let st_inner = &mut *st;
            st_inner.pending_hw_serials.retain(|s| {
                st_inner
                    .devices
                    .iter()
                    .any(|d| d.serial == *s && needs_hw_resolution_before_scan(d))
            });
            if st_inner.scan_waiting_for_hw && st_inner.pending_hw_serials.is_empty() {
                st_inner.scan_waiting_for_hw = false;
                st_inner.has_scanned = true;
            }
            assert!(st.has_scanned);
            assert!(!st.scan_waiting_for_hw);
        }
    }

    #[test]
    fn concurrent_coordinators_stay_isolated() {
        let (c1, _, w1) = test_coord();
        let (c2, _, w2) = test_coord();
        let c1 = Arc::new(c1);
        let c2 = Arc::new(c2);
        let c1_t = Arc::clone(&c1);
        let c2_t = Arc::clone(&c2);
        let t1 = std::thread::spawn(move || {
            let _ = c1_t.select_device(Some("SER_A".to_string()));
            let _ = c1_t.track_step(0, 0, 0, 1, 0);
        });
        let t2 = std::thread::spawn(move || {
            let _ = c2_t.select_device(Some("SER_B".to_string()));
            let _ = c2_t.snapshot_slice();
        });
        t1.join().unwrap();
        t2.join().unwrap();

        let s1 = c1.snapshot_slice();
        let s2 = c2.snapshot_slice();
        assert_eq!(s1.selected_serial.as_deref(), Some("SER_A"));
        assert_eq!(s2.selected_serial.as_deref(), Some("SER_B"));
        assert_eq!(s1.adb_server_epoch, 1);
        assert_eq!(s2.adb_server_epoch, 0);
        assert_eq!(w1.load(Ordering::Acquire), 2);
        assert_eq!(w2.load(Ordering::Acquire), 1);
    }
}

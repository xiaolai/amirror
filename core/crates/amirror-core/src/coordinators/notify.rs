//! Per-handle `NotifyCoordinator`: owns notification policy, 15s lease renewal, 2s background
//! poll loop (strictly paused while mirror window is open), `cached_catalog`, 120s TTL
//! `delivered_tokens` map, reply validation, and structured `AppEffect` emission.

use crate::effects::{AppEffect, CoordinatorWakeupHooks, ToastSeverity};
use crate::generated_protocol::{NotifyAlertSnapshotRow, NotifySlice, DIRTY_NOTIFY};
use amirror_adb::AdbClient;
use amirror_notify::{
    notify_catalog_via_adb, notify_pause_via_adb, notify_poll_via_adb, notify_reply_via_adb,
    BridgeCatalog, BridgePollResponse, NotificationLease, NotificationPolicy, ReplyRecipient,
    LEASE_DURATION_SECS, REPLY_TTL_SECS,
};
use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use uuid::Uuid;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NotifyPollingConfig {
    pub adb_path: PathBuf,
    pub port: u16,
    pub serial: String,
    pub hw_serial: Option<String>,
    pub apk_sha256: String,
    pub enabled: bool,
    pub replies_enabled: bool,
    pub mirror_window_open: bool,
    pub allowed_apps: BTreeSet<String>,
}

#[derive(Clone, Debug)]
struct PendingTokenInfo {
    app: String,
    title: String,
    issued_at_secs: u64,
    serial: String,
    hw_serial: Option<String>,
    instance: String,
    session: String,
    apk_sha256: String,
    can_reply: bool,
    audible: bool,
}

#[derive(Clone, Debug)]
struct PauseTarget {
    adb_path: PathBuf,
    port: u16,
    serial: String,
    hw_serial: Option<String>,
    apk_sha256: String,
    instance: String,
    session: String,
}

struct NotifyInner {
    generation: u64,
    polling_active: bool,
    enabled: bool,
    replies_enabled: bool,
    mirror_window_open: bool,
    session_id: String,
    lease_granted_at_secs: Option<u64>,
    allowed_apps: BTreeSet<String>,
    status_i18n_key: String,
    active_cfg: Option<NotifyPollingConfig>,
    cached_catalog: BTreeMap<String, BridgeCatalog>,
    last_known_instance: BTreeMap<String, String>,
    stale_pause_allowed: BTreeMap<u64, bool>,
    delivered_tokens: BTreeMap<String, PendingTokenInfo>,
}

impl Default for NotifyInner {
    fn default() -> Self {
        Self {
            generation: 0,
            polling_active: false,
            enabled: false,
            replies_enabled: false,
            mirror_window_open: false,
            session_id: Uuid::new_v4().to_string(),
            lease_granted_at_secs: None,
            allowed_apps: BTreeSet::new(),
            status_i18n_key: "notify.status.off".to_string(),
            active_cfg: None,
            cached_catalog: BTreeMap::new(),
            last_known_instance: BTreeMap::new(),
            stale_pause_allowed: BTreeMap::new(),
            delivered_tokens: BTreeMap::new(),
        }
    }
}

pub struct NotifyCoordinator {
    adb: Arc<AdbClient>,
    hooks: CoordinatorWakeupHooks,
    inner: Arc<Mutex<NotifyInner>>,
    poll_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl Drop for NotifyCoordinator {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn now_epoch_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

impl NotifyCoordinator {
    pub fn new(adb: Arc<AdbClient>, hooks: CoordinatorWakeupHooks) -> Self {
        Self {
            adb,
            hooks,
            inner: Arc::new(Mutex::new(NotifyInner::default())),
            poll_task: Mutex::new(None),
        }
    }

    pub fn shutdown(&self) {
        let task = self.poll_task.lock().ok().and_then(|mut s| s.take());
        if let Some(t) = task {
            t.abort();
        }
        if let Ok(mut st) = self.inner.lock() {
            st.generation = st.generation.wrapping_add(1);
            st.polling_active = false;
            st.lease_granted_at_secs = None;
            st.active_cfg = None;
            st.cached_catalog.clear();
            st.last_known_instance.clear();
            st.delivered_tokens.clear();
            st.status_i18n_key = "notify.status.off".to_string();
        }
    }

    pub fn start_polling(&self, cfg: NotifyPollingConfig) -> (bool, String, Option<String>) {
        // Idempotent fast-path: keep the active loop and Android session UUID intact when
        // configuration is unchanged so device refreshes never churn sessions or wake loops.
        if let Ok(st) = self.inner.lock() {
            if st.polling_active && st.active_cfg.as_ref() == Some(&cfg) {
                return (true, st.status_i18n_key.clone(), Some(st.session_id.clone()));
            }
        }

        // Cancel any previous loop cleanly before evaluating the new state.
        let prev_task = self.poll_task.lock().ok().and_then(|mut s| s.take());
        let had_prev_task = prev_task.is_some();
        if let Some(t) = prev_task {
            t.abort();
        }

        let now = now_epoch_secs();
        let (active, status_key, session_opt, gen_opt, should_emit) = {
            let Ok(mut st) = self.inner.lock() else {
                return (false, "notify.status.error".to_string(), None);
            };
            let prev_active = st.polling_active;
            let prev_status = st.status_i18n_key.clone();
            let prev_enabled = st.enabled;
            let prev_mirror_open = st.mirror_window_open;
            let prev_allowed = st.allowed_apps.clone();
            st.generation = st.generation.wrapping_add(1);
            st.enabled = cfg.enabled;
            st.replies_enabled = cfg.replies_enabled;
            st.mirror_window_open = cfg.mirror_window_open;
            st.allowed_apps = cfg.allowed_apps.clone();

            if !cfg.enabled {
                st.polling_active = false;
                st.lease_granted_at_secs = None;
                st.active_cfg = None;
                st.status_i18n_key = "notify.status.off".to_string();
                let changed = had_prev_task
                    || prev_active
                    || prev_status != st.status_i18n_key
                    || prev_enabled != cfg.enabled
                    || prev_mirror_open != cfg.mirror_window_open
                    || prev_allowed != cfg.allowed_apps;
                (false, st.status_i18n_key.clone(), None, None, changed)
            } else if cfg.mirror_window_open {
                st.polling_active = false;
                st.lease_granted_at_secs = None;
                st.active_cfg = None;
                st.status_i18n_key = "notify.status.paused_mirror_open".to_string();
                let changed = had_prev_task
                    || prev_active
                    || prev_status != st.status_i18n_key
                    || prev_enabled != cfg.enabled
                    || prev_mirror_open != cfg.mirror_window_open;
                (false, st.status_i18n_key.clone(), None, None, changed)
            } else if cfg.apk_sha256.trim().is_empty() {
                st.polling_active = false;
                st.lease_granted_at_secs = None;
                st.active_cfg = None;
                st.status_i18n_key = "notify.status.no_companion".to_string();
                let changed = had_prev_task || prev_active || prev_status != st.status_i18n_key;
                (false, st.status_i18n_key.clone(), None, None, changed)
            } else if cfg.allowed_apps.is_empty() {
                st.polling_active = false;
                st.lease_granted_at_secs = None;
                st.active_cfg = None;
                st.status_i18n_key = "notify.status.allowlist_empty".to_string();
                let changed = had_prev_task
                    || prev_active
                    || prev_status != st.status_i18n_key
                    || prev_allowed != cfg.allowed_apps;
                (false, st.status_i18n_key.clone(), None, None, changed)
            } else {
                let sid = Uuid::new_v4().to_string();
                st.session_id = sid.clone();
                st.lease_granted_at_secs = Some(now);
                st.polling_active = true;
                st.status_i18n_key = "notify.status.active".to_string();
                st.active_cfg = Some(cfg.clone());
                (
                    true,
                    st.status_i18n_key.clone(),
                    Some(sid),
                    Some(st.generation),
                    true,
                )
            }
        };

        if let Some(expected_gen) = gen_opt {
            let adb = Arc::clone(&self.adb);
            let inner = Arc::clone(&self.inner);
            let hooks = self.hooks.clone();
            let handle = self.adb.runtime().spawn(async move {
                loop {
                    let adb_c = Arc::clone(&adb);
                    let inner_c = Arc::clone(&inner);
                    let hooks_c = hooks.clone();
                    let cfg_c = cfg.clone();
                    let keep_going = tokio::task::spawn_blocking(move || {
                        poll_once_blocking(&adb_c, &inner_c, &hooks_c, expected_gen, &cfg_c, now_epoch_secs())
                    })
                    .await
                    .unwrap_or(false);
                    if !keep_going {
                        break;
                    }
                    tokio::time::sleep(Duration::from_secs(2)).await;
                }
            });
            if let Ok(mut slot) = self.poll_task.lock() {
                *slot = Some(handle);
            }
        }

        if should_emit {
            let _ = self.hooks.emit_dirty(DIRTY_NOTIFY);
        }
        (active, status_key, session_opt)
    }

    pub fn stop_polling(
        &self,
        send_pause: bool,
        override_target: Option<(PathBuf, u16, String, Option<String>, String)>,
        mirror_window_open: Option<bool>,
    ) -> (bool, String) {
        self.stop_polling_with_enabled(send_pause, override_target, mirror_window_open, None)
    }

    pub fn stop_polling_with_enabled(
        &self,
        send_pause: bool,
        override_target: Option<(PathBuf, u16, String, Option<String>, String)>,
        mirror_window_open: Option<bool>,
        enabled_override: Option<bool>,
    ) -> (bool, String) {
        let task = self.poll_task.lock().ok().and_then(|mut s| s.take());
        let had_task = task.is_some();
        if let Some(t) = task {
            t.abort();
        }
        let (status_key, pause_target, should_emit) = {
            let Ok(mut st) = self.inner.lock() else {
                return (false, "notify.status.off".to_string());
            };
            let prev_active = st.polling_active;
            let prev_status = st.status_i18n_key.clone();
            let prev_mirror_open = st.mirror_window_open;
            let prev_enabled = st.enabled;
            let next_mirror_open = mirror_window_open.unwrap_or(st.mirror_window_open);
            let next_enabled = enabled_override.unwrap_or(st.enabled);
            let next_status = if next_mirror_open && next_enabled {
                "notify.status.paused_mirror_open".to_string()
            } else {
                "notify.status.off".to_string()
            };
            let changed = had_task
                || prev_active
                || prev_status != next_status
                || prev_mirror_open != next_mirror_open
                || prev_enabled != next_enabled;
            if changed {
                let old_gen = st.generation;
                st.stale_pause_allowed.insert(old_gen, send_pause);
                st.stale_pause_allowed.retain(|&g, _| old_gen.saturating_sub(g) < 64);
                st.generation = st.generation.wrapping_add(1);
            }
            st.polling_active = false;
            st.enabled = next_enabled;
            st.lease_granted_at_secs = None;
            st.mirror_window_open = next_mirror_open;
            st.status_i18n_key = next_status.clone();

            let pause = if send_pause {
                let prev_cfg = st.active_cfg.take();
                let target = override_target.or_else(|| {
                    prev_cfg.map(|c| (c.adb_path, c.port, c.serial, c.hw_serial, c.apk_sha256))
                });
                target.and_then(|(adb_path, port, serial, hw_serial, apk_sha256)| {
                    let instance = st
                        .cached_catalog
                        .get(&serial)
                        .map(|c| c.instance.clone())
                        .or_else(|| st.last_known_instance.remove(&serial))?;
                    Some(PauseTarget {
                        adb_path,
                        port,
                        serial,
                        hw_serial,
                        apk_sha256,
                        instance,
                        session: st.session_id.clone(),
                    })
                })
            } else {
                st.active_cfg = None;
                None
            };
            (next_status, pause, changed)
        };

        // Run blocking ADB pause off the caller thread so macOS @MainActor never stalls.
        if let Some(p) = pause_target {
            let adb = Arc::clone(&self.adb);
            self.adb.runtime().spawn_blocking(move || {
                let _ = notify_pause_via_adb(
                    &adb,
                    &p.adb_path,
                    p.port,
                    &p.serial,
                    p.hw_serial.as_deref(),
                    &p.apk_sha256,
                    &p.instance,
                    &p.session,
                );
            });
        }

        if should_emit {
            let _ = self.hooks.emit_dirty(DIRTY_NOTIFY);
        }
        (false, status_key)
    }

    pub fn validate_reply_text(
        &self,
        token: &str,
        text: &str,
        replies_enabled: bool,
        now_secs: u64,
    ) -> Result<(), &'static str> {
        let info = {
            let Ok(st) = self.inner.lock() else {
                return Err("notify.reply.token_missing");
            };
            st.delivered_tokens.get(token).cloned()
        }
        .ok_or("notify.reply.token_missing")?;
        let rec = ReplyRecipient {
            app: info.app,
            title: info.title,
            token_issued_at_secs: info.issued_at_secs,
        };
        if rec.can_reply(replies_enabled, text, now_secs) {
            Ok(())
        } else {
            Err("notify.reply.denied")
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub fn ingest_poll_response(
        &self,
        serial: &str,
        hw_serial: Option<&str>,
        apk_sha256: &str,
        catalog: BridgeCatalog,
        session_id: &str,
        poll: BridgePollResponse,
        replies_enabled: bool,
        now_secs: u64,
    ) -> Vec<AppEffect> {
        let mut effects = Vec::new();
        {
            let Ok(mut st) = self.inner.lock() else {
                return effects;
            };
            let app_names: BTreeMap<String, String> = catalog
                .apps
                .iter()
                .map(|a| {
                    let display = if a.name.is_empty() {
                        a.id.clone()
                    } else {
                        a.name.clone()
                    };
                    (a.id.clone(), display)
                })
                .collect();
            st.cached_catalog.insert(serial.to_string(), catalog.clone());
            for ev in poll.events {
                let app_name = app_names
                    .get(&ev.app)
                    .cloned()
                    .unwrap_or_else(|| ev.app.clone());
                let can_reply = ev.reply && replies_enabled;
                let id = format!("amirror-{}", ev.token);
                st.delivered_tokens.insert(
                    ev.token.clone(),
                    PendingTokenInfo {
                        app: ev.app.clone(),
                        title: app_name.clone(),
                        issued_at_secs: now_secs,
                        serial: serial.to_string(),
                        hw_serial: hw_serial.map(ToString::to_string),
                        instance: catalog.instance.clone(),
                        session: session_id.to_string(),
                        apk_sha256: apk_sha256.to_string(),
                        can_reply,
                        audible: ev.audible,
                    },
                );
                effects.push(AppEffect::ShowOsNotification {
                    id,
                    serial: serial.to_string(),
                    app_id: ev.app,
                    app_name,
                    body_i18n_key: "notify.privacy_safe_body".to_string(),
                    token: ev.token,
                    can_reply,
                    audible: ev.audible,
                });
            }
            prune_expired_tokens(&mut st.delivered_tokens, now_secs);
            st.status_i18n_key = "notify.status.active".to_string();
        }
        if !effects.is_empty() {
            self.hooks.emit_effects_and_dirty(effects.clone(), DIRTY_NOTIFY);
        } else {
            let _ = self.hooks.emit_dirty(DIRTY_NOTIFY);
        }
        effects
    }

    #[allow(clippy::too_many_arguments)]
    pub fn submit_reply(
        &self,
        adb_path: &Path,
        port: u16,
        token: &str,
        text: &str,
        replies_enabled: bool,
        now_secs: u64,
    ) -> Result<String, String> {
        let info = self
            .inner
            .lock()
            .ok()
            .and_then(|st| st.delivered_tokens.get(token).cloned())
            .ok_or_else(|| "notification reply token no longer available".to_string())?;
        let recipient = ReplyRecipient {
            app: info.app.clone(),
            title: info.title.clone(),
            token_issued_at_secs: info.issued_at_secs,
        };
        let res = notify_reply_via_adb(
            &self.adb,
            adb_path,
            port,
            &info.serial,
            info.hw_serial.as_deref(),
            &info.apk_sha256,
            &info.instance,
            &info.session,
            token,
            &recipient,
            replies_enabled,
            now_secs,
            text,
        );
        match res {
            Ok(status) => {
                if let Ok(mut st) = self.inner.lock() {
                    st.delivered_tokens.remove(token);
                }
                self.hooks.emit_effects_and_dirty(
                    vec![
                        AppEffect::DismissOsNotification {
                            id: format!("amirror-{token}"),
                        },
                        AppEffect::toast_with(
                            "notify.reply.sent",
                            ToastSeverity::Success,
                            [("app", info.title)],
                        ),
                    ],
                    DIRTY_NOTIFY,
                );
                Ok(status)
            }
            Err(err) => {
                self.hooks.emit_effect_and_dirty(
                    AppEffect::toast("notify.reply.failed", ToastSeverity::Error),
                    DIRTY_NOTIFY,
                );
                Err(err)
            }
        }
    }

    pub fn record_token_for_test(
        &self,
        token: &str,
        app: &str,
        title: &str,
        serial: &str,
        issued_at_secs: u64,
    ) {
        if let Ok(mut st) = self.inner.lock() {
            let session = st.session_id.clone();
            st.delivered_tokens.insert(
                token.to_string(),
                PendingTokenInfo {
                    app: app.to_string(),
                    title: title.to_string(),
                    issued_at_secs,
                    serial: serial.to_string(),
                    hw_serial: None,
                    instance: "11111111-1111-4111-8111-111111111111".to_string(),
                    session,
                    apk_sha256: "a".repeat(64),
                    can_reply: true,
                    audible: true,
                },
            );
        }
        let _ = self.hooks.emit_dirty(DIRTY_NOTIFY);
    }

    pub fn snapshot_slice(&self) -> NotifySlice {
        let now = now_epoch_secs();
        let Ok(mut st) = self.inner.lock() else {
            return NotifySlice::default();
        };
        prune_expired_tokens(&mut st.delivered_tokens, now);
        let alerts: Vec<NotifyAlertSnapshotRow> = st
            .delivered_tokens
            .iter()
            .map(|(token, info)| NotifyAlertSnapshotRow {
                id: format!("amirror-{token}"),
                app_id: info.app.clone(),
                app_name: info.title.clone(),
                token: token.clone(),
                can_reply: info.can_reply,
                audible: info.audible,
                issued_at_secs: info.issued_at_secs,
            })
            .collect();
        NotifySlice {
            polling_active: st.polling_active,
            enabled: st.enabled,
            replies_enabled: st.replies_enabled,
            mirror_window_open: st.mirror_window_open,
            status_i18n_key: st.status_i18n_key.clone(),
            pending_count: alerts.len() as u64,
            alerts,
        }
    }
}

fn prune_expired_tokens(map: &mut BTreeMap<String, PendingTokenInfo>, now_secs: u64) {
    map.retain(|_, info| {
        now_secs
            .checked_sub(info.issued_at_secs)
            .is_some_and(|age| age < REPLY_TTL_SECS)
    });
}

fn poll_once_blocking(
    adb: &AdbClient,
    inner: &Arc<Mutex<NotifyInner>>,
    hooks: &CoordinatorWakeupHooks,
    expected_gen: u64,
    cfg: &NotifyPollingConfig,
    now_secs: u64,
) -> bool {
    let (session_id, lease_granted, existing_catalog) = {
        let Ok(mut st) = inner.lock() else {
            return false;
        };
        if st.generation != expected_gen
            || !st.polling_active
            || !st.enabled
            || st.mirror_window_open
        {
            return false;
        }
        let granted = st.lease_granted_at_secs.unwrap_or(now_secs);
        let next_granted = if now_secs
            .checked_sub(granted)
            .is_some_and(|age| age >= LEASE_DURATION_SECS)
        {
            now_secs
        } else {
            granted
        };
        st.lease_granted_at_secs = Some(next_granted);
        (
            st.session_id.clone(),
            next_granted,
            st.cached_catalog.get(&cfg.serial).cloned(),
        )
    };

    let catalog = match existing_catalog {
        Some(c) => c,
        None => match notify_catalog_via_adb(
            adb,
            &cfg.adb_path,
            cfg.port,
            &cfg.serial,
            cfg.hw_serial.as_deref(),
            &cfg.apk_sha256,
        ) {
            Ok(c) => c,
            Err(_) => {
                let changed = if let Ok(mut st) = inner.lock() {
                    if st.generation == expected_gen {
                        let prev = st.status_i18n_key.clone();
                        st.status_i18n_key = "notify.status.no_companion".to_string();
                        prev != st.status_i18n_key
                    } else {
                        false
                    }
                } else {
                    false
                };
                if changed {
                    let _ = hooks.emit_dirty(DIRTY_NOTIFY);
                }
                return true;
            }
        },
    };

    if !catalog.access {
        let changed = if let Ok(mut st) = inner.lock() {
            if st.generation == expected_gen {
                // Never cache a denied catalog so polling recovers once access is granted.
                st.cached_catalog.remove(&cfg.serial);
                let prev = st.status_i18n_key.clone();
                st.status_i18n_key = "notify.status.listener_denied".to_string();
                prev != st.status_i18n_key
            } else {
                false
            }
        } else {
            false
        };
        if changed {
            let _ = hooks.emit_dirty(DIRTY_NOTIFY);
        }
        return true;
    }

    // Recheck generation after the blocking catalog lookup so a stop/mirror-open race
    // never establishes a new Android notification lease.
    {
        let Ok(st) = inner.lock() else {
            return false;
        };
        if st.generation != expected_gen
            || !st.polling_active
            || !st.enabled
            || st.mirror_window_open
        {
            return false;
        }
    }

    let policy = NotificationPolicy {
        enabled: cfg.enabled,
        replies_enabled: cfg.replies_enabled,
        instance_id: Some(catalog.instance.clone()),
        allowed_apps: cfg.allowed_apps.clone(),
    };
    let lease = NotificationLease {
        granted_at_secs: lease_granted,
    };
    let poll_res = notify_poll_via_adb(
        adb,
        &cfg.adb_path,
        cfg.port,
        &cfg.serial,
        cfg.hw_serial.as_deref(),
        &cfg.apk_sha256,
        &catalog.instance,
        &session_id,
        &policy,
        cfg.mirror_window_open,
        true,
        &lease,
        now_secs,
    );

    // Single lock acquisition for stale check + commit eliminates the race window where
    // `stop_polling` sees no cached catalog while the first blocking poll finishes.
    let mut effects = Vec::new();
    let (stale_pause, keep_going, should_emit) = {
        let Ok(mut st) = inner.lock() else {
            return false;
        };
        if st.generation != expected_gen
            || !st.polling_active
            || !st.enabled
            || st.mirror_window_open
        {
            let allow_pause = st.stale_pause_allowed.get(&expected_gen).copied().unwrap_or(true);
            (poll_res.is_ok() && allow_pause, false, false)
        } else {
            let prev_status = st.status_i18n_key.clone();
            let prev_tokens = st.delivered_tokens.len();
            match poll_res {
                Ok(poll) if !poll.access || !poll.ready => {
                    st.cached_catalog.remove(&cfg.serial);
                    st.last_known_instance.remove(&cfg.serial);
                    st.status_i18n_key = if !poll.access {
                        "notify.status.listener_denied".to_string()
                    } else {
                        "notify.status.not_ready".to_string()
                    };
                }
                Ok(poll) => {
                    let app_names: BTreeMap<String, String> = catalog
                        .apps
                        .iter()
                        .map(|a| {
                            let nm = if a.name.is_empty() {
                                a.id.clone()
                            } else {
                                a.name.clone()
                            };
                            (a.id.clone(), nm)
                        })
                        .collect();
                    st.cached_catalog
                        .insert(cfg.serial.clone(), catalog.clone());
                    st.last_known_instance
                        .insert(cfg.serial.clone(), catalog.instance.clone());
                    for ev in poll.events {
                        let app_name = app_names
                            .get(&ev.app)
                            .cloned()
                            .unwrap_or_else(|| ev.app.clone());
                        let can_reply = ev.reply && cfg.replies_enabled;
                        let id = format!("amirror-{}", ev.token);
                        st.delivered_tokens.insert(
                            ev.token.clone(),
                            PendingTokenInfo {
                                app: ev.app.clone(),
                                title: app_name.clone(),
                                issued_at_secs: now_secs,
                                serial: cfg.serial.clone(),
                                hw_serial: cfg.hw_serial.clone(),
                                instance: catalog.instance.clone(),
                                session: session_id.clone(),
                                apk_sha256: cfg.apk_sha256.clone(),
                                can_reply,
                                audible: ev.audible,
                            },
                        );
                        effects.push(AppEffect::ShowOsNotification {
                            id,
                            serial: cfg.serial.clone(),
                            app_id: ev.app,
                            app_name,
                            body_i18n_key: "notify.privacy_safe_body".to_string(),
                            token: ev.token,
                            can_reply,
                            audible: ev.audible,
                        });
                    }
                    prune_expired_tokens(&mut st.delivered_tokens, now_secs);
                    st.status_i18n_key = "notify.status.active".to_string();
                }
                Err(_) => {
                    // Refresh catalog on next poll to heal reinstalls, while keeping
                    // `last_known_instance` intact so `stop_polling` can still pause a live lease.
                    st.cached_catalog.remove(&cfg.serial);
                    st.status_i18n_key = "notify.status.poll_failed".to_string();
                }
            }
            let dirty = !effects.is_empty()
                || st.status_i18n_key != prev_status
                || st.delivered_tokens.len() != prev_tokens;
            (false, true, dirty)
        }
    };
    if stale_pause {
        let _ = notify_pause_via_adb(
            adb,
            &cfg.adb_path,
            cfg.port,
            &cfg.serial,
            cfg.hw_serial.as_deref(),
            &cfg.apk_sha256,
            &catalog.instance,
            &session_id,
        );
        return false;
    }

    if !effects.is_empty() {
        hooks.emit_effects_and_dirty(effects, DIRTY_NOTIFY);
    } else if should_emit {
        let _ = hooks.emit_dirty(DIRTY_NOTIFY);
    }
    keep_going
}

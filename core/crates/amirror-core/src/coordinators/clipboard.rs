//! Per-handle `ClipboardCoordinator`: owns `ClipboardArbitrator`, host clipboard capability
//! handshake (`ReadAlways | ReadFocusedOnly | WriteOnly | Unavailable` for fail-closed Wayland
//! honesty), per-handle `ClipboardAgentSession` registry (preserving `#4040` atomic
//! `expected_gen` / `expected_epoch` / `stop_epoch` race guarantees), and outbound image push
//! via `UploadProvider`.

use crate::effects::{AppEffect, CoordinatorWakeupHooks, ToastSeverity};
use crate::generated_protocol::{ClipboardAgentSnapshotRow, ClipboardSlice, DIRTY_CLIPBOARD};
use amirror_adb::AdbClient;
use amirror_clipboard::{
    push_image_via_adb, sha256_hex, validate_png_bytes, ArbitrationVerdict, ClipboardAgentConfig,
    ClipboardAgentEvent, ClipboardAgentSession, ClipboardAgentStatus, ClipboardArbitrator,
    ClipboardPrivacyPolicy, ClipboardSyncMode, PushImageReceipt, DEFAULT_ECHO_SUPPRESSION_MS,
};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ClipboardCapability {
    ReadAlways,
    ReadFocusedOnly,
    WriteOnly,
    Unavailable,
}

impl ClipboardCapability {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ReadAlways => ClipboardSlice::CAP_READ_ALWAYS,
            Self::ReadFocusedOnly => ClipboardSlice::CAP_READ_FOCUSED_ONLY,
            Self::WriteOnly => ClipboardSlice::CAP_WRITE_ONLY,
            Self::Unavailable => ClipboardSlice::CAP_UNAVAILABLE,
        }
    }

    pub fn from_str_name(s: &str) -> Self {
        match s {
            "read_always" | "readAlways" => Self::ReadAlways,
            "read_focused_only" | "readFocusedOnly" => Self::ReadFocusedOnly,
            "write_only" | "writeOnly" => Self::WriteOnly,
            _ => Self::Unavailable,
        }
    }

    pub fn allow_host_read(self, window_focused: bool, manual_trigger: bool) -> bool {
        match self {
            Self::ReadAlways => true,
            Self::ReadFocusedOnly => window_focused || manual_trigger,
            Self::WriteOnly | Self::Unavailable => false,
        }
    }
}

pub type AgentStartOutcome = Result<(u64, u64, ClipboardAgentStatus), (bool, String)>;
pub type AgentFinishOutcome = Result<(u64, u64, ClipboardAgentStatus), String>;
pub type AgentStatusOutcome = (Option<ClipboardAgentStatus>, Vec<ClipboardAgentStatus>);

pub struct AgentStartTicket {
    pub stop_epoch: u64,
    pub epoch: u64,
    pub gen: u64,
    pub prev: Option<Arc<ClipboardAgentSession>>,
}

#[derive(Clone, Debug)]
pub struct HostClipboardChangeRequest {
    pub text: Option<String>,
    pub png_bytes: Option<Vec<u8>>,
    pub types: Vec<String>,
    pub source_app: Option<String>,
    pub is_screen_locked: Option<bool>,
    pub is_sensitive: bool,
    pub window_focused: Option<bool>,
    pub sync_mode: Option<ClipboardSyncMode>,
    pub manual_trigger: bool,
    pub serial: Option<String>,
    pub hw_serial: Option<String>,
    pub adb_path: Option<PathBuf>,
    pub port: u16,
    pub apk_sha256: Option<String>,
    pub apk_path: Option<PathBuf>,
    pub expected_gen: Option<u64>,
    pub now_ms: u64,
}

#[derive(Clone, Debug)]
pub struct HostClipboardChangeResult {
    pub ok: bool,
    pub allowed: bool,
    pub forwarded: bool,
    pub reason_i18n_key: &'static str,
    pub error: Option<String>,
}

struct ClipboardState {
    capability: ClipboardCapability,
    sync_mode: ClipboardSyncMode,
    device_modes: BTreeMap<String, ClipboardSyncMode>,
    is_screen_locked: bool,
    window_focused: bool,
    last_error_i18n_key: Option<String>,
    // Per-handle #4040 agent registry (zero global static singleton).
    next_gen: u64,
    epoch: u64,
    stop_epoch: u64,
    stop_client_seq: u64,
    client_seq: BTreeMap<String, u64>,
    last_gen: Option<u64>,
    key_gen: BTreeMap<String, u64>,
    key_seq: BTreeMap<String, u64>,
    allow_images: BTreeMap<String, bool>,
    sessions: BTreeMap<String, Arc<ClipboardAgentSession>>,
}

impl Default for ClipboardState {
    fn default() -> Self {
        Self {
            capability: ClipboardCapability::ReadAlways,
            sync_mode: ClipboardSyncMode::Off,
            device_modes: BTreeMap::new(),
            is_screen_locked: false,
            window_focused: true,
            last_error_i18n_key: None,
            next_gen: 0,
            epoch: 0,
            stop_epoch: 0,
            stop_client_seq: 0,
            client_seq: BTreeMap::new(),
            last_gen: None,
            key_gen: BTreeMap::new(),
            key_seq: BTreeMap::new(),
            allow_images: BTreeMap::new(),
            sessions: BTreeMap::new(),
        }
    }
}

pub struct ClipboardCoordinator {
    adb: Arc<AdbClient>,
    hooks: CoordinatorWakeupHooks,
    arbitrator: Mutex<ClipboardArbitrator>,
    state: Mutex<ClipboardState>,
}

impl Drop for ClipboardCoordinator {
    fn drop(&mut self) {
        self.shutdown();
    }
}

fn sync_mode_name(mode: ClipboardSyncMode) -> &'static str {
    match mode {
        ClipboardSyncMode::Off => "off",
        ClipboardSyncMode::TextOnly => "textOnly",
        ClipboardSyncMode::TextAndImages => "textAndImages",
    }
}

fn now_ms_default() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

impl ClipboardCoordinator {
    pub fn new(adb: Arc<AdbClient>, hooks: CoordinatorWakeupHooks) -> Self {
        Self {
            adb,
            hooks,
            arbitrator: Mutex::new(ClipboardArbitrator::default()),
            state: Mutex::new(ClipboardState::default()),
        }
    }

    pub fn shutdown(&self) {
        let removed = self.drain_all_sessions();
        for session in removed {
            session.stop();
        }
    }

    pub fn set_capability(
        &self,
        capability: ClipboardCapability,
        sync_mode: Option<ClipboardSyncMode>,
        window_focused: Option<bool>,
        is_screen_locked: Option<bool>,
    ) -> (ClipboardCapability, ClipboardSyncMode, bool, bool) {
        self.set_capability_for_serial(None, capability, sync_mode, window_focused, is_screen_locked)
    }

    pub fn set_capability_for_serial(
        &self,
        serial: Option<&str>,
        capability: ClipboardCapability,
        sync_mode: Option<ClipboardSyncMode>,
        window_focused: Option<bool>,
        is_screen_locked: Option<bool>,
    ) -> (ClipboardCapability, ClipboardSyncMode, bool, bool) {
        let out = {
            let Ok(mut st) = self.state.lock() else {
                return (
                    ClipboardCapability::Unavailable,
                    ClipboardSyncMode::Off,
                    false,
                    true,
                );
            };
            st.capability = capability;
            if let Some(m) = sync_mode {
                if let Some(ser) = serial.filter(|s| !s.is_empty()) {
                    st.device_modes.insert(ser.to_string(), m);
                } else {
                    st.sync_mode = m;
                }
            }
            if let Some(f) = window_focused {
                st.window_focused = f;
            }
            if let Some(l) = is_screen_locked {
                st.is_screen_locked = l;
            }
            let effective_mode = serial
                .filter(|s| !s.is_empty())
                .and_then(|ser| st.device_modes.get(ser).copied())
                .unwrap_or(st.sync_mode);
            (st.capability, effective_mode, st.window_focused, st.is_screen_locked)
        };
        let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
        out
    }

    pub fn arbitrate_incoming(
        &self,
        sha256: &str,
        device_id: &str,
        is_sensitive: bool,
        now_ms: u64,
    ) -> Result<ArbitrationVerdict, String> {
        let mut arb = self
            .arbitrator
            .lock()
            .map_err(|_| "clipboard arbitrator poisoned".to_string())?;
        Ok(arb.arbitrate_incoming(sha256, device_id, is_sensitive, now_ms))
    }

    pub fn arbitrate_remote_poll(
        &self,
        sha256: &str,
        device_id: &str,
        is_sensitive: bool,
        now_ms: u64,
    ) -> Result<ArbitrationVerdict, String> {
        let mut arb = self
            .arbitrator
            .lock()
            .map_err(|_| "clipboard arbitrator poisoned".to_string())?;
        Ok(arb.arbitrate_remote_poll(sha256, device_id, is_sensitive, now_ms))
    }

    pub fn record_sent_to(&self, sha256: &str, target_device_id: &str, now_ms: u64) -> Result<(), String> {
        let mut arb = self
            .arbitrator
            .lock()
            .map_err(|_| "clipboard arbitrator poisoned".to_string())?;
        arb.record_sent_to(sha256, target_device_id, now_ms);
        Ok(())
    }

    pub fn suppress_echo(
        &self,
        sha256: &str,
        device_id: Option<&str>,
        duration_ms: u64,
        now_ms: u64,
    ) -> Result<(), String> {
        {
            let mut arb = self
                .arbitrator
                .lock()
                .map_err(|_| "clipboard arbitrator poisoned".to_string())?;
            arb.suppress_echo(sha256, device_id, duration_ms, now_ms);
        }
        let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
        Ok(())
    }

    // -----------------------------------------------------------------------
    // #4040 Atomic per-handle ClipboardAgent lifecycle
    // -----------------------------------------------------------------------

    pub fn begin_agent_start(&self, serial: &str) -> Result<AgentStartTicket, String> {
        self.begin_agent_start_with_seq(serial, None)?
            .ok_or_else(|| "ClipboardAgent start unexpectedly rejected".to_string())
    }

    pub fn begin_agent_start_with_seq(
        &self,
        serial: &str,
        client_seq: Option<u64>,
    ) -> Result<Option<AgentStartTicket>, String> {
        let mut st = self
            .state
            .lock()
            .map_err(|_| "clipboard state poisoned".to_string())?;
        if let Some(seq) = client_seq {
            let cur = st.client_seq.get(serial).copied().unwrap_or(0).max(st.stop_client_seq);
            if seq <= cur {
                return Ok(None);
            }
            st.client_seq.insert(serial.to_string(), seq);
            st.key_seq.insert(serial.to_string(), seq);
        } else {
            st.key_seq.remove(serial);
        }
        let stop_epoch = st.stop_epoch;
        st.epoch = st.epoch.wrapping_add(1);
        let epoch = st.epoch;
        st.next_gen = st.next_gen.wrapping_add(1);
        let gen = st.next_gen;
        st.key_gen.insert(serial.to_string(), gen);
        st.last_gen = Some(gen);
        let prev = st.sessions.remove(serial);
        Ok(Some(AgentStartTicket {
            stop_epoch,
            epoch,
            gen,
            prev,
        }))
    }

    pub fn finish_agent_start(
        &self,
        serial: String,
        start_stop_epoch: u64,
        start_epoch: u64,
        start_gen: u64,
        allow_images: bool,
        session: ClipboardAgentSession,
    ) -> Result<AgentFinishOutcome, String> {
        let aborted = {
            let mut st = self
                .state
                .lock()
                .map_err(|_| "clipboard state poisoned".to_string())?;
            if st.stop_epoch != start_stop_epoch
                || st.key_gen.get(&serial).copied() != Some(start_gen)
            {
                true
            } else {
                let status = session.status();
                st.allow_images.insert(serial.clone(), allow_images);
                st.sessions.insert(serial, Arc::new(session));
                drop(st);
                let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
                return Ok(Ok((start_gen, start_epoch, status)));
            }
        };
        if aborted {
            session.stop();
        }
        Ok(Err(
            "ClipboardAgent start aborted by concurrent stop or restart".to_string(),
        ))
    }

    pub fn start_agent(&self, cfg: ClipboardAgentConfig) -> Result<AgentStartOutcome, String> {
        self.start_agent_with_seq(cfg, None)
    }

    pub fn start_agent_with_seq(
        &self,
        cfg: ClipboardAgentConfig,
        client_seq: Option<u64>,
    ) -> Result<AgentStartOutcome, String> {
        let serial = cfg.serial.clone();
        let allow_images = cfg.allow_images;
        let Some(ticket) = self.begin_agent_start_with_seq(&serial, client_seq)? else {
            return Ok(Err((
                true,
                "ClipboardAgent start superseded by newer client_seq".to_string(),
            )));
        };
        let had_prev = ticket.prev.is_some();
        if let Some(old) = ticket.prev {
            old.stop();
        }
        match ClipboardAgentSession::start(Arc::clone(&self.adb), cfg) {
            Ok(session) => {
                match self.finish_agent_start(
                    serial,
                    ticket.stop_epoch,
                    ticket.epoch,
                    ticket.gen,
                    allow_images,
                    session,
                )? {
                    Ok(ok) => Ok(Ok(ok)),
                    Err(err) => {
                        if had_prev {
                            let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
                        }
                        Ok(Err((true, err)))
                    }
                }
            }
            Err(err) => {
                if had_prev {
                    let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
                }
                Ok(Err((false, err)))
            }
        }
    }

    pub fn insert_session_for_test(&self, serial: &str, session: Arc<ClipboardAgentSession>) {
        if let Ok(mut st) = self.state.lock() {
            st.sessions.insert(serial.to_string(), session);
            st.allow_images.insert(serial.to_string(), false);
        }
    }

    pub fn stop_agent_with_hook(
        &self,
        serial: Option<&str>,
        expected_gen: Option<u64>,
        expected_epoch: Option<u64>,
        under_lock_hook: Option<Box<dyn FnOnce()>>,
    ) -> Result<(usize, bool), String> {
        self.stop_agent_with_seq_and_hook(serial, expected_gen, expected_epoch, None, under_lock_hook)
    }

    pub fn stop_agent_with_seq_and_hook(
        &self,
        serial: Option<&str>,
        expected_gen: Option<u64>,
        expected_epoch: Option<u64>,
        client_seq: Option<u64>,
        under_lock_hook: Option<Box<dyn FnOnce()>>,
    ) -> Result<(usize, bool), String> {
        let (removed, stale) = {
            let mut st = self
                .state
                .lock()
                .map_err(|_| "clipboard state poisoned".to_string())?;
            let cur_epoch = st.epoch;
            if expected_epoch.is_some_and(|exp_ep| cur_epoch != exp_ep) {
                (Vec::new(), true)
            } else if let Some(ser) = serial.filter(|s| !s.is_empty()) {
                let cur_seq = st.client_seq.get(ser).copied().unwrap_or(0).max(st.stop_client_seq);
                if expected_gen.is_some_and(|exp_gen| st.key_gen.get(ser).copied() != Some(exp_gen))
                    || client_seq.is_some_and(|seq| seq <= cur_seq)
                {
                    (Vec::new(), true)
                } else {
                    if let Some(hook) = under_lock_hook {
                        hook();
                    }
                    if let Some(seq) = client_seq {
                        st.client_seq.insert(ser.to_string(), seq);
                        st.key_seq.insert(ser.to_string(), seq);
                    }
                    st.next_gen = st.next_gen.wrapping_add(1);
                    let gen = st.next_gen;
                    st.key_gen.insert(ser.to_string(), gen);
                    st.last_gen = Some(gen);
                    st.allow_images.remove(ser);
                    (st.sessions.remove(ser).into_iter().collect(), false)
                }
            } else if expected_gen.is_some_and(|exp_gen| st.last_gen != Some(exp_gen))
                || client_seq.is_some_and(|seq| seq <= st.stop_client_seq)
            {
                (Vec::new(), true)
            } else {
                if let Some(hook) = under_lock_hook {
                    hook();
                }
                if let Some(seq) = client_seq {
                    st.stop_client_seq = st.stop_client_seq.max(seq);
                    // Only stop active OR pending starts at or before `seq`; preserve newer in-flight starts.
                    let mut all_keys: Vec<String> = st.key_gen.keys().cloned().collect();
                    for k in st.sessions.keys() {
                        if !all_keys.contains(k) {
                            all_keys.push(k.clone());
                        }
                    }
                    let mut list = Vec::new();
                    for key in all_keys {
                        let start_seq = st.key_seq.get(&key).copied().unwrap_or(0);
                        if start_seq <= seq {
                            st.key_gen.remove(&key);
                            st.key_seq.remove(&key);
                            st.allow_images.remove(&key);
                            if let Some(s) = st.sessions.remove(&key) {
                                list.push(s);
                            }
                        }
                    }
                    if st.key_gen.is_empty() && st.sessions.is_empty() {
                        st.stop_epoch = st.stop_epoch.wrapping_add(1);
                        st.epoch = cur_epoch.wrapping_add(1);
                        st.last_gen = None;
                        st.key_gen.clear();
                        st.key_seq.clear();
                        st.allow_images.clear();
                    }
                    (list, false)
                } else {
                    st.stop_epoch = st.stop_epoch.wrapping_add(1);
                    st.epoch = cur_epoch.wrapping_add(1);
                    st.last_gen = None;
                    st.key_gen.clear();
                    st.key_seq.clear();
                    st.allow_images.clear();
                    let list: Vec<Arc<ClipboardAgentSession>> =
                        st.sessions.values().cloned().collect();
                    st.sessions.clear();
                    (list, false)
                }
            }
        };
        let count = removed.len();
        for session in removed {
            session.stop();
        }
        if !stale && count > 0 {
            let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
        }
        Ok((count, stale))
    }

    pub fn try_lock_state_would_block(&self) -> bool {
        matches!(self.state.try_lock(), Err(std::sync::TryLockError::WouldBlock))
    }

    pub fn agent_status(&self, serial: Option<&str>) -> Result<AgentStatusOutcome, String> {
        let st = self
            .state
            .lock()
            .map_err(|_| "clipboard state poisoned".to_string())?;
        if let Some(ser) = serial {
            let one = st.sessions.get(ser).map(|s| s.status());
            Ok((one, Vec::new()))
        } else {
            Ok((None, st.sessions.values().map(|s| s.status()).collect()))
        }
    }

    pub fn lookup_agent(&self, serial: &str) -> Result<Option<Arc<ClipboardAgentSession>>, String> {
        let st = self
            .state
            .lock()
            .map_err(|_| "clipboard state poisoned".to_string())?;
        Ok(st.sessions.get(serial).cloned())
    }

    pub fn poll_agent_events(
        &self,
        serial: &str,
        max_items: usize,
    ) -> Result<(Vec<ClipboardAgentEvent>, ClipboardAgentStatus), String> {
        let (sess, expected_gen, allow_images, locked, effective_mode) = {
            let st = self
                .state
                .lock()
                .map_err(|_| "clipboard state poisoned".to_string())?;
            let Some(sess) = st.sessions.get(serial).cloned() else {
                return Err(format!("no ClipboardAgent session for {serial}"));
            };
            let effective_mode = st
                .device_modes
                .get(serial)
                .copied()
                .unwrap_or(st.sync_mode);
            (
                sess,
                st.key_gen.get(serial).copied(),
                st.allow_images.get(serial).copied().unwrap_or(false),
                st.is_screen_locked,
                effective_mode,
            )
        };
        let raw_events = sess.poll_events(max_items);
        let status = sess.status();
        let ts = now_ms_default();
        let mut accepted_events = Vec::new();
        let mut effects = Vec::new();
        if !locked && effective_mode != ClipboardSyncMode::Off {
            for evt in raw_events {
                match evt {
                    ClipboardAgentEvent::Text(text) => {
                        let sha = sha256_hex(text.as_bytes());
                        if self.arbitrate_remote_poll(&sha, serial, false, ts)?
                            == ArbitrationVerdict::Accept
                        {
                            effects.push(AppEffect::WriteHostClipboard {
                                serial: serial.to_string(),
                                text: Some(text.clone()),
                                png_b64: None,
                            });
                            accepted_events.push(ClipboardAgentEvent::Text(text));
                        }
                    }
                    ClipboardAgentEvent::ImagePng(png) => {
                        if !allow_images || effective_mode != ClipboardSyncMode::TextAndImages {
                            continue;
                        }
                        if validate_png_bytes(&png).is_err() {
                            continue;
                        }
                        let sha = sha256_hex(&png);
                        if self.arbitrate_remote_poll(&sha, serial, false, ts)?
                            == ArbitrationVerdict::Accept
                        {
                            effects.push(AppEffect::WriteHostClipboard {
                                serial: serial.to_string(),
                                text: None,
                                png_b64: Some(encode_b64(&png)),
                            });
                            accepted_events.push(ClipboardAgentEvent::ImagePng(png));
                        }
                    }
                    ClipboardAgentEvent::UriClip(uri) => {
                        accepted_events.push(ClipboardAgentEvent::UriClip(uri));
                    }
                }
            }
        }
        // Re-verify generation, lock state, and per-kind mode strictly under lock before emitting host writes.
        let (still_valid, images_allowed_now) = {
            let st = self
                .state
                .lock()
                .map_err(|_| "clipboard state poisoned".to_string())?;
            let mode_now = st.device_modes.get(serial).copied().unwrap_or(st.sync_mode);
            let ok = st.key_gen.get(serial).copied() == expected_gen
                && st.sessions.contains_key(serial)
                && !st.is_screen_locked
                && mode_now != ClipboardSyncMode::Off;
            let img_ok = mode_now == ClipboardSyncMode::TextAndImages
                && st.allow_images.get(serial).copied().unwrap_or(false);
            (ok, img_ok)
        };
        if !still_valid {
            return Ok((Vec::new(), status));
        }
        if !images_allowed_now {
            effects.retain(|eff| match eff {
                AppEffect::WriteHostClipboard { png_b64, .. } => png_b64.is_none(),
                _ => true,
            });
            accepted_events.retain(|ev| !matches!(ev, ClipboardAgentEvent::ImagePng(_)));
        }
        if !effects.is_empty() {
            self.hooks.emit_effects_and_dirty(effects, DIRTY_CLIPBOARD);
        }
        Ok((accepted_events, status))
    }

    // -----------------------------------------------------------------------
    // Host clipboard changed + UploadProvider image push
    // -----------------------------------------------------------------------

    pub fn push_image(
        &self,
        adb_path: &Path,
        port: u16,
        serial: &str,
        hw_serial: Option<&str>,
        apk_sha256: &str,
        png_bytes: &[u8],
    ) -> Result<PushImageReceipt, String> {
        let receipt = push_image_via_adb(
            &self.adb,
            adb_path,
            port,
            serial,
            hw_serial,
            apk_sha256,
            png_bytes,
        )?;
        let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
        Ok(receipt)
    }

    pub fn host_clipboard_changed(&self, req: HostClipboardChangeRequest) -> HostClipboardChangeResult {
        let is_image = req.png_bytes.is_some();
        let (cap, mode, locked, focused, targets) = {
            let Ok(st) = self.state.lock() else {
                return HostClipboardChangeResult {
                    ok: false,
                    allowed: false,
                    forwarded: false,
                    reason_i18n_key: "clipboard.error.unavailable",
                    error: Some("clipboard state poisoned".to_string()),
                };
            };
            // Never let a queued clipboard event clear an authoritative screen lock.
            let effective_locked = st.is_screen_locked || req.is_screen_locked.unwrap_or(false);
            let effective_focused = req.window_focused.unwrap_or(st.window_focused);
            let mode = if req.manual_trigger {
                req.sync_mode
                    .or_else(|| {
                        req.serial
                            .as_deref()
                            .and_then(|ser| st.device_modes.get(ser).copied())
                    })
                    .unwrap_or(st.sync_mode)
            } else {
                req.serial
                    .as_deref()
                    .and_then(|ser| st.device_modes.get(ser).copied())
                    .unwrap_or(st.sync_mode)
            };
            let targets: Vec<(String, Arc<ClipboardAgentSession>)> = match req.serial.as_deref() {
                Some(ser) => {
                    if req
                        .expected_gen
                        .is_some_and(|exp| st.key_gen.get(ser).copied() != Some(exp))
                    {
                        return HostClipboardChangeResult {
                            ok: true,
                            allowed: true,
                            forwarded: false,
                            reason_i18n_key: "clipboard.stale_session",
                            error: None,
                        };
                    }
                    st.sessions
                        .get(ser)
                        .map(|s| vec![(ser.to_string(), Arc::clone(s))])
                        .unwrap_or_default()
                }
                None => st
                    .sessions
                    .iter()
                    .filter(|(k, _)| {
                        let dm = st.device_modes.get(*k).copied().unwrap_or(st.sync_mode);
                        if is_image {
                            dm == ClipboardSyncMode::TextAndImages
                        } else {
                            dm != ClipboardSyncMode::Off
                        }
                    })
                    .map(|(k, v)| (k.clone(), Arc::clone(v)))
                    .collect(),
            };
            (st.capability, mode, effective_locked, effective_focused, targets)
        };

        if !cap.allow_host_read(focused, req.manual_trigger) {
            let key = if cap == ClipboardCapability::ReadFocusedOnly {
                "clipboard.error.unfocused_wayland"
            } else {
                "clipboard.error.capability_blocked"
            };
            self.set_last_error(Some(key));
            return HostClipboardChangeResult {
                ok: true,
                allowed: false,
                forwarded: false,
                reason_i18n_key: key,
                error: None,
            };
        }

        if !ClipboardPrivacyPolicy::allow_read(
            mode,
            &req.types,
            req.source_app.as_deref(),
            locked,
            req.is_sensitive,
            is_image,
        ) {
            let key = "clipboard.error.privacy_blocked";
            self.set_last_error(Some(key));
            if req.manual_trigger {
                self.hooks.emit_effect_and_dirty(
                    AppEffect::toast(key, ToastSeverity::Warning),
                    DIRTY_CLIPBOARD,
                );
            }
            return HostClipboardChangeResult {
                ok: true,
                allowed: false,
                forwarded: false,
                reason_i18n_key: key,
                error: None,
            };
        }

        if let Some(png_bytes) = req.png_bytes {
            if let Err(err) = validate_png_bytes(&png_bytes) {
                self.set_last_error(Some("clipboard.error.invalid_png"));
                self.hooks.emit_effect_and_dirty(
                    AppEffect::toast("clipboard.error.invalid_png", ToastSeverity::Error),
                    DIRTY_CLIPBOARD,
                );
                return HostClipboardChangeResult {
                    ok: false,
                    allowed: true,
                    forwarded: false,
                    reason_i18n_key: "clipboard.error.invalid_png",
                    error: Some(err),
                };
            }
            let (Some(adb_path), Some(serial)) = (req.adb_path.as_deref(), req.serial.as_deref()) else {
                return HostClipboardChangeResult {
                    ok: false,
                    allowed: true,
                    forwarded: false,
                    reason_i18n_key: "clipboard.error.missing_target",
                    error: Some("adb_path and serial are required for image push".to_string()),
                };
            };
            let apk_sha = if let Some(s) = req.apk_sha256.filter(|s| !s.is_empty()) {
                s
            } else if let Some(apk_path) = req.apk_path {
                match std::fs::read(&apk_path) {
                    Ok(bytes) => sha256_hex(&bytes),
                    Err(e) => {
                        self.set_last_error(Some("clipboard.error.helper_unreadable"));
                        return HostClipboardChangeResult {
                            ok: false,
                            allowed: true,
                            forwarded: false,
                            reason_i18n_key: "clipboard.error.helper_unreadable",
                            error: Some(format!("could not read helper APK: {e}")),
                        };
                    }
                }
            } else {
                return HostClipboardChangeResult {
                    ok: false,
                    allowed: true,
                    forwarded: false,
                    reason_i18n_key: "clipboard.error.missing_helper",
                    error: Some("apk_sha256 or apk_path is required".to_string()),
                };
            };
            let img_sha = sha256_hex(&png_bytes);
            let _ = self.suppress_echo(
                &img_sha,
                Some(serial),
                DEFAULT_ECHO_SUPPRESSION_MS,
                req.now_ms,
            );
            let _ = self.record_sent_to(&img_sha, serial, req.now_ms);
            match push_image_via_adb(
                &self.adb,
                adb_path,
                req.port,
                serial,
                req.hw_serial.as_deref(),
                &apk_sha,
                &png_bytes,
            ) {
                Ok(_) => {
                    self.set_last_error(None);
                    self.hooks.emit_effect_and_dirty(
                        AppEffect::toast("clipboard.image.sent", ToastSeverity::Success),
                        DIRTY_CLIPBOARD,
                    );
                    return HostClipboardChangeResult {
                        ok: true,
                        allowed: true,
                        forwarded: true,
                        reason_i18n_key: "clipboard.image.sent",
                        error: None,
                    };
                }
                Err(err) => {
                    self.set_last_error(Some("clipboard.image.failed"));
                    self.hooks.emit_effect_and_dirty(
                        AppEffect::toast("clipboard.image.failed", ToastSeverity::Error),
                        DIRTY_CLIPBOARD,
                    );
                    return HostClipboardChangeResult {
                        ok: false,
                        allowed: true,
                        forwarded: false,
                        reason_i18n_key: "clipboard.image.failed",
                        error: Some(err),
                    };
                }
            }
        }

        if let Some(text) = req.text {
            let sha = sha256_hex(text.as_bytes());
            let _ = self.suppress_echo(&sha, req.serial.as_deref(), DEFAULT_ECHO_SUPPRESSION_MS, req.now_ms);
            let mut forwarded = false;
            let mut last_err = None;
            for (ser, sess) in targets {
                match sess.send_text(&text) {
                    Ok(()) => {
                        let _ = self.record_sent_to(&sha, &ser, req.now_ms);
                        forwarded = true;
                    }
                    Err(e) => last_err = Some(e),
                }
            }
            self.set_last_error(if last_err.is_some() && !forwarded {
                Some("clipboard.text.failed")
            } else {
                None
            });
            let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
            return HostClipboardChangeResult {
                ok: last_err.is_none() || forwarded,
                allowed: true,
                forwarded,
                reason_i18n_key: if forwarded {
                    "clipboard.text.sent"
                } else {
                    "clipboard.text.allowed"
                },
                error: if forwarded { None } else { last_err },
            };
        }

        self.set_last_error(None);
        HostClipboardChangeResult {
            ok: true,
            allowed: true,
            forwarded: false,
            reason_i18n_key: "clipboard.ok",
            error: None,
        }
    }

    pub fn snapshot_slice(&self) -> ClipboardSlice {
        let Ok(st) = self.state.lock() else {
            return ClipboardSlice::default();
        };
        let agents = st
            .sessions
            .iter()
            .map(|(serial, sess)| {
                let status = sess.status();
                ClipboardAgentSnapshotRow {
                    serial: serial.clone(),
                    active: status.active,
                    allow_images: st.allow_images.get(serial).copied().unwrap_or(false),
                    dropped_events: status.dropped_events,
                    gen: st.key_gen.get(serial).copied(),
                    epoch: Some(st.epoch),
                }
            })
            .collect();
        ClipboardSlice {
            capability: st.capability.as_str().to_string(),
            sync_mode: sync_mode_name(st.sync_mode).to_string(),
            is_screen_locked: st.is_screen_locked,
            window_focused: st.window_focused,
            last_error_i18n_key: st.last_error_i18n_key.clone(),
            agents,
        }
    }

    fn set_last_error(&self, key: Option<&str>) {
        let changed = if let Ok(mut st) = self.state.lock() {
            let next = key.map(ToString::to_string);
            let diff = st.last_error_i18n_key != next;
            st.last_error_i18n_key = next;
            diff
        } else {
            false
        };
        if changed {
            let _ = self.hooks.emit_dirty(DIRTY_CLIPBOARD);
        }
    }

    fn drain_all_sessions(&self) -> Vec<Arc<ClipboardAgentSession>> {
        let Ok(mut st) = self.state.lock() else {
            return Vec::new();
        };
        st.stop_epoch = st.stop_epoch.wrapping_add(1);
        st.epoch = st.epoch.wrapping_add(1);
        st.last_gen = None;
        st.key_gen.clear();
        st.allow_images.clear();
        let list: Vec<Arc<ClipboardAgentSession>> = st.sessions.values().cloned().collect();
        st.sessions.clear();
        list
    }
}

fn encode_b64(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((triple >> 6) & 0x3f) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(triple & 0x3f) as usize] as char
        } else {
            '='
        });
    }
    out
}

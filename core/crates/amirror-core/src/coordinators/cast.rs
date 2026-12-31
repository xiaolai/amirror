//! Per-handle `CastCoordinator`: owns Helper Cast `rustls` TLS listener registry,
//! `CastTrustStore`, `HandoffCoordinator` table, and out-of-band media sink bindings
//! strictly scoped to a single `AppController` / `SpinaKernelHandle`.
//! Zero static `OnceLock` singletons live here or in `phase3_cast_ops.rs`.

use crate::effects::CoordinatorWakeupHooks;
use crate::generated_protocol::DIRTY_CAST;
use amirror_cast::{
    control_allowed_for_mode, event_name_to_code, parse_pairing_url, CastGesture,
    CastListenerSnapshot, CastMediaSink, CastSessionRegistry, CastTrustOutcome, CastTrustStore,
    HandoffCoordinator, HandoffTransition, ParsedPairing,
};
use std::collections::{BTreeMap, BTreeSet};
use std::net::Ipv4Addr;
use std::sync::{Arc, Mutex};

pub struct CastCoordinator {
    hooks: CoordinatorWakeupHooks,
    registry: Mutex<Option<Arc<CastSessionRegistry>>>,
    trust_store: Mutex<CastTrustStore>,
    handoffs: Mutex<BTreeMap<String, HandoffCoordinator>>,
    owned_listeners: Mutex<BTreeSet<u64>>,
}

impl Drop for CastCoordinator {
    fn drop(&mut self) {
        self.shutdown();
    }
}

impl CastCoordinator {
    pub fn new(hooks: CoordinatorWakeupHooks) -> Self {
        Self {
            hooks,
            registry: Mutex::new(None),
            trust_store: Mutex::new(CastTrustStore::default()),
            handoffs: Mutex::new(BTreeMap::new()),
            owned_listeners: Mutex::new(BTreeSet::new()),
        }
    }

    fn ensure_registry(&self) -> Result<Arc<CastSessionRegistry>, String> {
        let mut slot = self
            .registry
            .lock()
            .map_err(|_| "cast registry lock poisoned".to_string())?;
        if let Some(reg) = slot.as_ref() {
            return Ok(Arc::clone(reg));
        }
        let reg = Arc::new(CastSessionRegistry::new()?);
        *slot = Some(Arc::clone(&reg));
        Ok(reg)
    }

    fn existing_registry(&self) -> Option<Arc<CastSessionRegistry>> {
        self.registry.lock().ok().and_then(|s| s.clone())
    }

    pub fn owns_listener(&self, cast_session_id: u64) -> bool {
        self.owned_listeners
            .lock()
            .ok()
            .is_some_and(|s| s.contains(&cast_session_id))
    }

    pub fn active_listener_ids(&self) -> Vec<u64> {
        self.owned_listeners
            .lock()
            .map(|s| s.iter().copied().collect())
            .unwrap_or_default()
    }

    pub fn start_listener(
        &self,
        advertise_ip: Ipv4Addr,
        port: u16,
        ttl_secs: Option<u64>,
        media_sink: Option<CastMediaSink>,
    ) -> Result<CastListenerSnapshot, String> {
        let reg = self.ensure_registry()?;
        let hooks = self.hooks.clone();
        let on_event = Arc::new(move || {
            let _ = hooks.emit_dirty(DIRTY_CAST);
        });
        let snap = reg.start_listener_with_hooks(advertise_ip, port, ttl_secs, media_sink, Some(on_event))?;
        if let Ok(mut ids) = self.owned_listeners.lock() {
            ids.insert(snap.session_id);
        }
        Ok(snap)
    }

    pub fn attach_media_sink(
        &self,
        cast_session_id: u64,
        media_sink: Option<CastMediaSink>,
    ) -> Result<bool, String> {
        if !self.owns_listener(cast_session_id) {
            return Ok(false);
        }
        let Some(reg) = self.existing_registry() else {
            return Ok(false);
        };
        reg.attach_media_sink(cast_session_id, media_sink)?;
        Ok(true)
    }

    pub fn stop_listener(&self, cast_session_id: u64) -> Result<Option<bool>, String> {
        if !self.owns_listener(cast_session_id) {
            return Ok(None);
        }
        let stopped = match self.existing_registry() {
            Some(reg) => reg.stop_listener(cast_session_id)?,
            None => false,
        };
        if let Ok(mut ids) = self.owned_listeners.lock() {
            ids.remove(&cast_session_id);
        }
        Ok(Some(stopped))
    }

    pub fn listener_status(
        &self,
        cast_session_id: u64,
        drain_events: bool,
    ) -> Result<Option<CastListenerSnapshot>, String> {
        if !self.owns_listener(cast_session_id) {
            return Ok(None);
        }
        let Some(reg) = self.existing_registry() else {
            return Ok(None);
        };
        reg.listener_status(cast_session_id, drain_events).map(Some)
    }

    pub fn send_gesture(
        &self,
        cast_session_id: u64,
        gesture: CastGesture,
        x0: u32,
        y0: u32,
        x1: u32,
        y1: u32,
    ) -> Result<Option<()>, String> {
        if !self.owns_listener(cast_session_id) {
            return Ok(None);
        }
        let Some(reg) = self.existing_registry() else {
            return Ok(None);
        };
        reg.send_gesture(cast_session_id, gesture, x0, y0, x1, y1)
            .map(Some)
    }

    pub fn send_clipboard_text(
        &self,
        cast_session_id: u64,
        text: &str,
    ) -> Result<Option<()>, String> {
        if !self.owns_listener(cast_session_id) {
            return Ok(None);
        }
        let Some(reg) = self.existing_registry() else {
            return Ok(None);
        };
        reg.send_clipboard_text(cast_session_id, text).map(Some)
    }

    pub fn parse_pairing(qr: &str) -> Result<ParsedPairing, String> {
        parse_pairing_url(qr)
    }

    pub fn trust_validate(
        &self,
        device_id: &str,
        expected_target: Option<&str>,
    ) -> Result<CastTrustOutcome, String> {
        let mut store = self
            .trust_store
            .lock()
            .map_err(|_| "cast trust store poisoned".to_string())?;
        Ok(store.validate_and_trust(device_id, expected_target))
    }

    pub fn trust_seed(&self, bindings: Vec<(String, String)>) -> Result<usize, String> {
        let mut store = self
            .trust_store
            .lock()
            .map_err(|_| "cast trust store poisoned".to_string())?;
        store.seed_bindings(bindings);
        Ok(store.list_bindings().len())
    }

    pub fn trust_forget(&self, device_id: &str) -> Result<bool, String> {
        let mut store = self
            .trust_store
            .lock()
            .map_err(|_| "cast trust store poisoned".to_string())?;
        Ok(store.forget(device_id))
    }

    pub fn trust_list(&self) -> Result<Vec<(String, String)>, String> {
        let store = self
            .trust_store
            .lock()
            .map_err(|_| "cast trust store poisoned".to_string())?;
        Ok(store.list_bindings())
    }

    pub fn handoff_step(
        &self,
        session_key: &str,
        adb_ready: bool,
        helper_live: bool,
        event_code: u64,
    ) -> Result<HandoffTransition, String> {
        let mut map = self
            .handoffs
            .lock()
            .map_err(|_| "cast handoffs poisoned".to_string())?;
        Ok(map
            .entry(session_key.to_string())
            .or_default()
            .apply(adb_ready, helper_live, event_code))
    }

    pub fn handoff_event_code(name: &str) -> Result<u64, String> {
        event_name_to_code(name)
    }

    pub fn control_check(
        is_jpeg_mode: bool,
        hmac_ok: bool,
        tls_pinned: bool,
        controls_active: bool,
        screen_locked: bool,
    ) -> bool {
        control_allowed_for_mode(is_jpeg_mode, hmac_ok, tls_pinned, controls_active, screen_locked)
    }

    pub fn insert_listener_id_for_test(&self, cast_session_id: u64) {
        if let Ok(mut ids) = self.owned_listeners.lock() {
            ids.insert(cast_session_id);
        }
    }

    pub fn has_handoff_for_test(&self, key: &str) -> bool {
        self.handoffs
            .lock()
            .ok()
            .is_some_and(|m| m.contains_key(key))
    }

    pub fn shutdown(&self) {
        let ids: Vec<u64> = self
            .owned_listeners
            .lock()
            .map(|mut s| std::mem::take(&mut *s).into_iter().collect())
            .unwrap_or_default();
        if let Ok(mut hf) = self.handoffs.lock() {
            hf.clear();
        }
        let reg = self.registry.lock().ok().and_then(|mut s| s.take());
        if let Some(reg) = reg {
            for id in ids {
                let _ = reg.stop_listener(id);
            }
            drop(reg);
        }
    }
}

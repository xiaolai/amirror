//! Real Helper Cast (`rustls` TLS listener registry, `Pairing.java` URL contract,
//! `CastTrustStore`, and `HandoffCoordinator`) JSON dispatch ops.

use crate::ERR_INVALID_ARG;
use amirror_cast::{
    control_allowed_for_mode, event_name_to_code, parse_pairing_url, CastGesture,
    CastSessionRegistry, CastTrustOutcome, CastTrustStore, HandoffCoordinator,
};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::net::Ipv4Addr;
use std::sync::{Mutex, OnceLock};

fn cast_registry() -> Result<&'static CastSessionRegistry, i32> {
    static REG: OnceLock<Result<CastSessionRegistry, String>> = OnceLock::new();
    match REG.get_or_init(CastSessionRegistry::new) {
        Ok(reg) => Ok(reg),
        Err(_) => Err(crate::media::ERR_IO),
    }
}

fn trust_store() -> &'static Mutex<CastTrustStore> {
    static STORE: OnceLock<Mutex<CastTrustStore>> = OnceLock::new();
    STORE.get_or_init(|| Mutex::new(CastTrustStore::default()))
}

fn handoffs() -> &'static Mutex<BTreeMap<(u64, String), HandoffCoordinator>> {
    static MAP: OnceLock<Mutex<BTreeMap<(u64, String), HandoffCoordinator>>> = OnceLock::new();
    MAP.get_or_init(|| Mutex::new(BTreeMap::new()))
}

fn handle_listeners() -> &'static Mutex<BTreeMap<u64, Vec<u64>>> {
    static MAP: OnceLock<Mutex<BTreeMap<u64, Vec<u64>>>> = OnceLock::new();
    MAP.get_or_init(|| Mutex::new(BTreeMap::new()))
}

fn owns_listener(kernel_session_id: u64, cast_sid: u64) -> bool {
    handle_listeners()
        .lock()
        .ok()
        .is_some_and(|m| m.get(&kernel_session_id).is_some_and(|v| v.contains(&cast_sid)))
}

pub(crate) fn stop_cast_listeners_for_handle(kernel_session_id: u64) {
    let ids = handle_listeners()
        .lock()
        .ok()
        .and_then(|mut m| m.remove(&kernel_session_id))
        .unwrap_or_default();
    if let Ok(mut hf) = handoffs().lock() {
        hf.retain(|(kid, _), _| *kid != kernel_session_id);
    }
    if ids.is_empty() {
        return;
    }
    if let Ok(reg) = cast_registry() {
        for id in ids {
            let _ = reg.stop_listener(id);
        }
    }
}

pub(crate) fn dispatch_cast_op(
    kernel_session_id: u64,
    op: &str,
    raw: &Value,
) -> Option<Result<Value, i32>> {
    let res = match op {
        "cast_start_listener" => handle_start_listener(kernel_session_id, raw),
        "cast_stop_listener" => handle_stop_listener(kernel_session_id, raw),
        "cast_listener_status" => handle_listener_status(kernel_session_id, raw),
        "cast_send_gesture" => handle_send_gesture(kernel_session_id, raw),
        "cast_send_clipboard_text" => handle_send_clipboard_text(kernel_session_id, raw),
        "cast_pairing_parse" => handle_pairing_parse(raw),
        "cast_trust_validate" => handle_trust_validate(raw),
        "cast_trust_seed" => handle_trust_seed(raw),
        "cast_trust_forget" => handle_trust_forget(raw),
        "cast_trust_list" => handle_trust_list(),
        "cast_handoff_step" => handle_handoff_step(kernel_session_id, raw),
        "cast_control_check" => handle_control_check(raw),
        _ => return None,
    };
    Some(res)
}

fn handle_start_listener(kernel_session_id: u64, raw: &Value) -> Result<Value, i32> {
    let ip_str = raw
        .get("advertise_ip")
        .or_else(|| raw.get("host"))
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let advertise_ip: Ipv4Addr = match ip_str.parse() {
        Ok(ip) => ip,
        Err(_) => return Ok(json!({ "ok": false, "error": "invalid IPv4 address" })),
    };
    let port = raw.get("port").and_then(Value::as_u64).unwrap_or(0) as u16;
    let ttl_secs = raw.get("ttl_secs").and_then(Value::as_u64);
    let reg = cast_registry()?;
    match reg.start_listener(advertise_ip, port, ttl_secs) {
        Ok(snap) => {
            if let Ok(mut m) = handle_listeners().lock() {
                m.entry(kernel_session_id).or_default().push(snap.session_id);
            }
            Ok(json!({ "ok": true, "session": snap }))
        }
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_stop_listener(kernel_session_id: u64, raw: &Value) -> Result<Value, i32> {
    let sid = raw.get("session_id").and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    if !owns_listener(kernel_session_id, sid) {
        return Err(crate::media::ERR_NOT_FOUND);
    }
    let reg = cast_registry()?;
    let stopped = reg.stop_listener(sid);
    if let Ok(mut m) = handle_listeners().lock() {
        if let Some(v) = m.get_mut(&kernel_session_id) {
            v.retain(|&id| id != sid);
        }
    }
    match stopped {
        Ok(s) => Ok(json!({ "ok": true, "stopped": s })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_listener_status(kernel_session_id: u64, raw: &Value) -> Result<Value, i32> {
    let sid = raw.get("session_id").and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    if !owns_listener(kernel_session_id, sid) {
        return Err(crate::media::ERR_NOT_FOUND);
    }
    let drain = raw.get("drain_events").and_then(Value::as_bool).unwrap_or(false);
    let reg = cast_registry()?;
    match reg.listener_status(sid, drain) {
        Ok(snap) => Ok(json!({ "ok": true, "session": snap })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn req_coord(raw: &Value, key: &str) -> Result<u32, i32> {
    let n = raw.get(key).and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    u32::try_from(n).map_err(|_| ERR_INVALID_ARG)
}

fn handle_send_gesture(kernel_session_id: u64, raw: &Value) -> Result<Value, i32> {
    let sid = raw.get("session_id").and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    if !owns_listener(kernel_session_id, sid) {
        return Err(crate::media::ERR_NOT_FOUND);
    }
    let action = raw.get("action").and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)? as u8;
    let gesture = match CastGesture::from_u8(action) {
        Ok(g) => g,
        Err(e) => return Ok(json!({ "ok": false, "error": e })),
    };
    let x0 = req_coord(raw, "x0")?;
    let y0 = req_coord(raw, "y0")?;
    let x1 = req_coord(raw, "x1")?;
    let y1 = req_coord(raw, "y1")?;
    let reg = cast_registry()?;
    match reg.send_gesture(sid, gesture, x0, y0, x1, y1) {
        Ok(()) => Ok(json!({ "ok": true })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_send_clipboard_text(kernel_session_id: u64, raw: &Value) -> Result<Value, i32> {
    let sid = raw.get("session_id").and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    if !owns_listener(kernel_session_id, sid) {
        return Err(crate::media::ERR_NOT_FOUND);
    }
    let text = raw.get("text").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let reg = cast_registry()?;
    match reg.send_clipboard_text(sid, text) {
        Ok(()) => Ok(json!({ "ok": true })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_pairing_parse(raw: &Value) -> Result<Value, i32> {
    let qr = raw.get("qr").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    match parse_pairing_url(qr) {
        Ok(p) => Ok(json!({
            "ok": true,
            "host": p.host.to_string(),
            "port": p.port,
            "pin_hex": p.pin_hex,
            "token_hex": p.token_hex,
        })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_trust_validate(raw: &Value) -> Result<Value, i32> {
    let device_id = raw.get("device_id").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let expected_target = raw.get("expected_target").and_then(Value::as_str);
    let mut store = trust_store().lock().map_err(|_| crate::ERR_PANIC)?;
    let outcome = store.validate_and_trust(device_id, expected_target);
    let (allowed, code) = match outcome {
        CastTrustOutcome::Allowed => (true, "allowed"),
        CastTrustOutcome::RejectedEmptyId => (false, "rejected_empty_id"),
        CastTrustOutcome::RejectedHijackOtherOwns => (false, "rejected_hijack_other_owns"),
        CastTrustOutcome::RejectedBoundOtherTarget => (false, "rejected_bound_other_target"),
    };
    Ok(json!({ "ok": allowed, "outcome": code }))
}

fn handle_trust_seed(raw: &Value) -> Result<Value, i32> {
    let entries = raw
        .get("bindings")
        .and_then(Value::as_array)
        .ok_or(ERR_INVALID_ARG)?;
    let mut parsed = Vec::with_capacity(entries.len());
    for pair in entries {
        let arr = pair.as_array().ok_or(ERR_INVALID_ARG)?;
        if arr.len() != 2 {
            return Err(ERR_INVALID_ARG);
        }
        let id = arr[0].as_str().ok_or(ERR_INVALID_ARG)?.to_string();
        let tgt = arr[1].as_str().ok_or(ERR_INVALID_ARG)?.to_string();
        parsed.push((id, tgt));
    }
    let mut store = trust_store().lock().map_err(|_| crate::ERR_PANIC)?;
    store.seed_bindings(parsed);
    Ok(json!({ "ok": true, "count": store.list_bindings().len() }))
}

fn handle_trust_forget(raw: &Value) -> Result<Value, i32> {
    let device_id = raw.get("device_id").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let mut store = trust_store().lock().map_err(|_| crate::ERR_PANIC)?;
    let removed = store.forget(device_id);
    Ok(json!({ "ok": true, "removed": removed }))
}

fn handle_trust_list() -> Result<Value, i32> {
    let store = trust_store().lock().map_err(|_| crate::ERR_PANIC)?;
    Ok(json!({ "ok": true, "bindings": store.list_bindings() }))
}

fn handle_handoff_step(kernel_session_id: u64, raw: &Value) -> Result<Value, i32> {
    let key = raw
        .get("session_key")
        .or_else(|| raw.get("device_id"))
        .and_then(Value::as_str)
        .unwrap_or("default");
    let adb_ready = raw.get("adb_ready").and_then(Value::as_bool).unwrap_or(false);
    let helper_live = raw.get("helper_live").and_then(Value::as_bool).unwrap_or(false);
    let event_code = if let Some(ev_name) = raw.get("event").and_then(Value::as_str) {
        event_name_to_code(ev_name).map_err(|_| ERR_INVALID_ARG)?
    } else if let Some(ev_num) = raw.get("event").and_then(Value::as_u64) {
        ev_num
    } else {
        return Err(ERR_INVALID_ARG);
    };
    let mut map = handoffs().lock().map_err(|_| crate::ERR_PANIC)?;
    let coord = map.entry((kernel_session_id, key.to_string())).or_default();
    let t = coord.apply(adb_ready, helper_live, event_code);
    Ok(json!({
        "ok": true,
        "next_owner": t.next_owner,
        "active_sessions": t.active_sessions,
        "keep_helper_live": t.keep_helper_live,
        "reset_modifiers": t.reset_modifiers,
    }))
}

fn handle_control_check(raw: &Value) -> Result<Value, i32> {
    let allowed = control_allowed_for_mode(
        raw.get("is_jpeg_mode").and_then(Value::as_bool).unwrap_or(false),
        raw.get("hmac_ok").and_then(Value::as_bool).unwrap_or(false),
        raw.get("tls_pinned").and_then(Value::as_bool).unwrap_or(false),
        raw.get("controls_active").and_then(Value::as_bool).unwrap_or(false),
        raw.get("screen_locked").and_then(Value::as_bool).unwrap_or(true),
    );
    Ok(json!({ "ok": true, "allowed": allowed }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cast_ops_enforce_kernel_handle_ownership_and_cleanup_handoffs() {
        let h1 = 910_001u64;
        let h2 = 910_002u64;
        handle_listeners().lock().unwrap().insert(h1, vec![777_001]);
        assert_eq!(
            dispatch_cast_op(h2, "cast_listener_status", &json!({ "session_id": 777_001 })).unwrap(),
            Err(crate::media::ERR_NOT_FOUND)
        );
        assert_eq!(
            dispatch_cast_op(h2, "cast_stop_listener", &json!({ "session_id": 777_001 })).unwrap(),
            Err(crate::media::ERR_NOT_FOUND)
        );
        assert_eq!(
            dispatch_cast_op(h2, "cast_send_gesture", &json!({ "session_id": 777_001, "action": 1 })).unwrap(),
            Err(crate::media::ERR_NOT_FOUND)
        );
        assert_eq!(
            dispatch_cast_op(h2, "cast_send_clipboard_text", &json!({ "session_id": 777_001, "text": "x" })).unwrap(),
            Err(crate::media::ERR_NOT_FOUND)
        );
        // Reject negative, non-numeric, and missing coordinates on owned listener.
        for bad in [
            json!({ "session_id": 777_001, "action": 1, "x0": -1, "y0": 0, "x1": 0, "y1": 0 }),
            json!({ "session_id": 777_001, "action": 1, "x0": 1.5, "y0": 0, "x1": 0, "y1": 0 }),
            json!({ "session_id": 777_001, "action": 1, "x0": 0, "y0": 0, "x1": 0 }),
        ] {
            assert_eq!(dispatch_cast_op(h1, "cast_send_gesture", &bad).unwrap(), Err(ERR_INVALID_ARG));
        }
        let _ = dispatch_cast_op(
            h1,
            "cast_handoff_step",
            &json!({ "session_key": "k1", "adb_ready": false, "helper_live": true, "event": "helper_connected" }),
        );
        stop_cast_listeners_for_handle(h1);
        assert!(!owns_listener(h1, 777_001));
        assert!(!handoffs().lock().unwrap().contains_key(&(h1, "k1".to_string())));
    }
}

//! Real Helper Cast (`rustls` TLS listener registry, `Pairing.java` URL contract,
//! `CastTrustStore`, and `HandoffCoordinator`) JSON dispatch ops routed strictly to
//! each handle's `AppController::cast()` (`CastCoordinator`).
//! Zero static `OnceLock` singletons remain in this module.

use crate::media::{
    AMIRROR_CODEC_H264, AMIRROR_CODEC_JPEG, AMIRROR_VIDEO_FLAG_CAST_CONTROL,
    AMIRROR_VIDEO_FLAG_CONFIG, AMIRROR_VIDEO_FLAG_KEYFRAME,
};
use crate::media_callbacks::emit_raw_video_packet;
use crate::{SpinaKernelHandle, ERR_INVALID_ARG, ERR_PANIC};
use amirror_cast::{
    CastGesture, CastMediaPacket, CastMediaSink, CastTrustOutcome, AMV_FLAG_CONFIG,
    AMV_FLAG_KEYFRAME,
};
use amirror_core::CastCoordinator;
use serde_json::{json, Value};
use std::net::Ipv4Addr;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

fn now_us() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_micros() as u64)
        .unwrap_or(0)
}

fn make_media_sink(media_session_id: u64) -> CastMediaSink {
    Arc::new(move |pkt| {
        let pts = now_us();
        match pkt {
            CastMediaPacket::H264 {
                flags,
                width,
                height,
                frame_seq,
                payload,
            } => {
                let mut pkt_flags = 0u8;
                if (flags & AMV_FLAG_CONFIG) != 0 {
                    pkt_flags |= AMIRROR_VIDEO_FLAG_CONFIG;
                }
                if (flags & AMV_FLAG_KEYFRAME) != 0 {
                    pkt_flags |= AMIRROR_VIDEO_FLAG_KEYFRAME;
                }
                // H.264 Helper Cast mode is strictly view-only (never sets CAST_CONTROL).
                emit_raw_video_packet(
                    media_session_id,
                    pts,
                    frame_seq,
                    u32::from(width),
                    u32::from(height),
                    0,
                    0,
                    0,
                    0,
                    AMIRROR_CODEC_H264,
                    pkt_flags,
                    1, // BT.709
                    0, // limited
                    &payload,
                );
            }
            CastMediaPacket::Jpeg {
                frame_seq,
                controls_active,
                screen_locked,
                payload,
            } => {
                let pkt_flags = if controls_active && !screen_locked {
                    AMIRROR_VIDEO_FLAG_CAST_CONTROL
                } else {
                    0
                };
                emit_raw_video_packet(
                    media_session_id,
                    pts,
                    frame_seq,
                    0,
                    0,
                    0,
                    0,
                    0,
                    0,
                    AMIRROR_CODEC_JPEG,
                    pkt_flags,
                    1, // BT.709
                    1, // full range JPEG
                    &payload,
                );
            }
        }
    })
}

pub(crate) fn dispatch_cast_op(
    h: &SpinaKernelHandle,
    op: &str,
    raw: &Value,
) -> Option<Result<Value, i32>> {
    let cast = h.controller.cast();
    let res = match op {
        "cast_start_listener" => handle_start_listener(h.session_id, cast, raw),
        "cast_attach_media" => handle_attach_media(h.session_id, cast, raw),
        "cast_stop_listener" => handle_stop_listener(cast, raw),
        "cast_listener_status" => handle_listener_status(cast, raw),
        "cast_send_gesture" => handle_send_gesture(cast, raw),
        "cast_send_clipboard_text" => handle_send_clipboard_text(cast, raw),
        "cast_pairing_parse" => handle_pairing_parse(raw),
        "cast_trust_validate" => handle_trust_validate(cast, raw),
        "cast_trust_seed" => handle_trust_seed(cast, raw),
        "cast_trust_forget" => handle_trust_forget(cast, raw),
        "cast_trust_list" => handle_trust_list(cast),
        "cast_handoff_step" => handle_handoff_step(cast, raw),
        "cast_control_check" => handle_control_check(raw),
        _ => return None,
    };
    Some(res)
}

fn handle_start_listener(
    handle_session_id: u64,
    cast: &CastCoordinator,
    raw: &Value,
) -> Result<Value, i32> {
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
    let media_sid = raw
        .get("media_session_id")
        .and_then(Value::as_u64)
        .filter(|&id| id != 0);
    if let Some(msid) = media_sid {
        if !crate::media::session_belongs_to_handle(handle_session_id, msid) {
            return Err(crate::media::ERR_NOT_FOUND);
        }
    }
    let sink = media_sid.map(make_media_sink);
    match cast.start_listener(advertise_ip, port, ttl_secs, sink) {
        Ok(snap) => Ok(json!({ "ok": true, "session": snap })),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_attach_media(
    handle_session_id: u64,
    cast: &CastCoordinator,
    raw: &Value,
) -> Result<Value, i32> {
    let sid = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    let media_sid = raw
        .get("media_session_id")
        .and_then(Value::as_u64)
        .filter(|&id| id != 0);
    if let Some(msid) = media_sid {
        if !crate::media::session_belongs_to_handle(handle_session_id, msid) {
            return Err(crate::media::ERR_NOT_FOUND);
        }
    }
    let sink = media_sid.map(make_media_sink);
    match cast.attach_media_sink(sid, sink) {
        Ok(true) => Ok(json!({ "ok": true })),
        Ok(false) => Err(crate::media::ERR_NOT_FOUND),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_stop_listener(cast: &CastCoordinator, raw: &Value) -> Result<Value, i32> {
    let sid = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    match cast.stop_listener(sid) {
        Ok(Some(stopped)) => Ok(json!({ "ok": true, "stopped": stopped })),
        Ok(None) => Err(crate::media::ERR_NOT_FOUND),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_listener_status(cast: &CastCoordinator, raw: &Value) -> Result<Value, i32> {
    let sid = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    let drain = raw
        .get("drain_events")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    match cast.listener_status(sid, drain) {
        Ok(Some(snap)) => Ok(json!({ "ok": true, "session": snap })),
        Ok(None) => Err(crate::media::ERR_NOT_FOUND),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn req_coord(raw: &Value, key: &str) -> Result<u32, i32> {
    let n = raw.get(key).and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    u32::try_from(n).map_err(|_| ERR_INVALID_ARG)
}

fn handle_send_gesture(cast: &CastCoordinator, raw: &Value) -> Result<Value, i32> {
    let sid = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    if !cast.owns_listener(sid) {
        return Err(crate::media::ERR_NOT_FOUND);
    }
    let action = raw
        .get("action")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)? as u8;
    let gesture = match CastGesture::from_u8(action) {
        Ok(g) => g,
        Err(e) => return Ok(json!({ "ok": false, "error": e })),
    };
    let x0 = req_coord(raw, "x0")?;
    let y0 = req_coord(raw, "y0")?;
    let x1 = req_coord(raw, "x1")?;
    let y1 = req_coord(raw, "y1")?;
    match cast.send_gesture(sid, gesture, x0, y0, x1, y1) {
        Ok(Some(())) => Ok(json!({ "ok": true })),
        Ok(None) => Err(crate::media::ERR_NOT_FOUND),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_send_clipboard_text(cast: &CastCoordinator, raw: &Value) -> Result<Value, i32> {
    let sid = raw
        .get("session_id")
        .and_then(Value::as_u64)
        .ok_or(ERR_INVALID_ARG)?;
    if !cast.owns_listener(sid) {
        return Err(crate::media::ERR_NOT_FOUND);
    }
    let text = raw
        .get("text")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    match cast.send_clipboard_text(sid, text) {
        Ok(Some(())) => Ok(json!({ "ok": true })),
        Ok(None) => Err(crate::media::ERR_NOT_FOUND),
        Err(e) => Ok(json!({ "ok": false, "error": e })),
    }
}

fn handle_pairing_parse(raw: &Value) -> Result<Value, i32> {
    let qr = raw.get("qr").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    match CastCoordinator::parse_pairing(qr) {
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

fn handle_trust_validate(cast: &CastCoordinator, raw: &Value) -> Result<Value, i32> {
    let device_id = raw
        .get("device_id")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let expected_target = raw.get("expected_target").and_then(Value::as_str);
    let outcome = cast
        .trust_validate(device_id, expected_target)
        .map_err(|_| ERR_PANIC)?;
    let (allowed, code) = match outcome {
        CastTrustOutcome::Allowed => (true, "allowed"),
        CastTrustOutcome::RejectedEmptyId => (false, "rejected_empty_id"),
        CastTrustOutcome::RejectedHijackOtherOwns => (false, "rejected_hijack_other_owns"),
        CastTrustOutcome::RejectedBoundOtherTarget => (false, "rejected_bound_other_target"),
    };
    Ok(json!({ "ok": allowed, "outcome": code }))
}

fn handle_trust_seed(cast: &CastCoordinator, raw: &Value) -> Result<Value, i32> {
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
    let count = cast.trust_seed(parsed).map_err(|_| ERR_PANIC)?;
    Ok(json!({ "ok": true, "count": count }))
}

fn handle_trust_forget(cast: &CastCoordinator, raw: &Value) -> Result<Value, i32> {
    let device_id = raw
        .get("device_id")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let removed = cast.trust_forget(device_id).map_err(|_| ERR_PANIC)?;
    Ok(json!({ "ok": true, "removed": removed }))
}

fn handle_trust_list(cast: &CastCoordinator) -> Result<Value, i32> {
    let bindings = cast.trust_list().map_err(|_| ERR_PANIC)?;
    Ok(json!({ "ok": true, "bindings": bindings }))
}

fn handle_handoff_step(cast: &CastCoordinator, raw: &Value) -> Result<Value, i32> {
    let key = raw
        .get("session_key")
        .or_else(|| raw.get("device_id"))
        .and_then(Value::as_str)
        .unwrap_or("default");
    let adb_ready = raw
        .get("adb_ready")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let helper_live = raw
        .get("helper_live")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let event_code = if let Some(ev_name) = raw.get("event").and_then(Value::as_str) {
        CastCoordinator::handoff_event_code(ev_name).map_err(|_| ERR_INVALID_ARG)?
    } else if let Some(ev_num) = raw.get("event").and_then(Value::as_u64) {
        ev_num
    } else {
        return Err(ERR_INVALID_ARG);
    };
    let t = cast
        .handoff_step(key, adb_ready, helper_live, event_code)
        .map_err(|_| ERR_PANIC)?;
    Ok(json!({
        "ok": true,
        "next_owner": t.next_owner,
        "active_sessions": t.active_sessions,
        "keep_helper_live": t.keep_helper_live,
        "reset_modifiers": t.reset_modifiers,
    }))
}

fn handle_control_check(raw: &Value) -> Result<Value, i32> {
    let allowed = CastCoordinator::control_check(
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
    use crate::{spina_buf_free, spina_kernel_close, spina_kernel_dispatch, spina_kernel_open, SpinaBuf, OK};
    use std::ptr;

    unsafe fn call_dispatch(h: *mut SpinaKernelHandle, payload: &Value) -> Value {
        let bytes = payload.to_string().into_bytes();
        let mut buf = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
        let rc = spina_kernel_dispatch(h, bytes.as_ptr(), bytes.len(), &mut buf);
        assert_eq!(rc, OK, "dispatch failed for {payload}");
        let s = String::from_utf8(std::slice::from_raw_parts(buf.ptr, buf.len).to_vec()).unwrap();
        spina_buf_free(buf);
        serde_json::from_str(&s).unwrap()
    }

    #[test]
    fn cast_coordinator_isolates_trust_handoffs_and_listeners_per_handle() {
        let mut h1: *mut SpinaKernelHandle = ptr::null_mut();
        let mut h2: *mut SpinaKernelHandle = ptr::null_mut();
        let mut b1 = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
        let mut b2 = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut h1, &mut b1), OK);
            spina_buf_free(b1);
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut h2, &mut b2), OK);
            spina_buf_free(b2);

            // Trust store is strictly per-handle.
            assert_eq!(
                call_dispatch(h1, &json!({ "op": "cast_trust_validate", "device_id": "d1", "expected_target": "SER1" }))["ok"],
                true
            );
            assert_eq!(
                call_dispatch(h1, &json!({ "op": "cast_trust_validate", "device_id": "d2", "expected_target": "SER1" }))["ok"],
                false
            );
            // Handle 2 must NOT see Handle 1's binding.
            assert_eq!(
                call_dispatch(h2, &json!({ "op": "cast_trust_validate", "device_id": "d2", "expected_target": "SER1" }))["ok"],
                true
            );

            // Loopback listener rejected.
            assert_eq!(
                call_dispatch(h1, &json!({ "op": "cast_start_listener", "advertise_ip": "127.0.0.1" }))["ok"],
                false
            );

            // Cross-handle listener AND foreign media destination operations return ERR_NOT_FOUND.
            let h2_media = crate::media::amirror_session_alloc((*h2).session_id);
            assert_ne!(h2_media, 0);
            (*h1).controller.cast().insert_listener_id_for_test(777_001);
            assert_eq!(
                dispatch_cast_op(&*h1, "cast_attach_media", &json!({ "session_id": 777_001, "media_session_id": h2_media })).unwrap(),
                Err(crate::media::ERR_NOT_FOUND)
            );
            assert_eq!(
                dispatch_cast_op(&*h1, "cast_start_listener", &json!({ "advertise_ip": "198.51.100.42", "media_session_id": h2_media })).unwrap(),
                Err(crate::media::ERR_NOT_FOUND)
            );
            assert_eq!(crate::media::amirror_session_release(h2_media), OK);
            assert_eq!(
                dispatch_cast_op(&*h2, "cast_listener_status", &json!({ "session_id": 777_001 })).unwrap(),
                Err(crate::media::ERR_NOT_FOUND)
            );
            assert_eq!(
                dispatch_cast_op(&*h2, "cast_attach_media", &json!({ "session_id": 777_001, "media_session_id": 1 })).unwrap(),
                Err(crate::media::ERR_NOT_FOUND)
            );
            assert_eq!(
                dispatch_cast_op(&*h2, "cast_stop_listener", &json!({ "session_id": 777_001 })).unwrap(),
                Err(crate::media::ERR_NOT_FOUND)
            );
            for bad in [
                json!({ "session_id": 777_001, "action": 1, "x0": -1, "y0": 0, "x1": 0, "y1": 0 }),
                json!({ "session_id": 777_001, "action": 1, "x0": 1.5, "y0": 0, "x1": 0, "y1": 0 }),
                json!({ "session_id": 777_001, "action": 1, "x0": 0, "y0": 0, "x1": 0 }),
            ] {
                assert_eq!(dispatch_cast_op(&*h1, "cast_send_gesture", &bad).unwrap(), Err(ERR_INVALID_ARG));
            }
            let _ = call_dispatch(
                h1,
                &json!({ "op": "cast_handoff_step", "session_key": "k1", "adb_ready": false, "helper_live": true, "event": "helper_connected" }),
            );
            assert!((*h1).controller.cast().has_handoff_for_test("k1"));
            assert!(!(*h2).controller.cast().has_handoff_for_test("k1"));

            (*h1).controller.cast().shutdown();
            assert!(!(*h1).controller.cast().owns_listener(777_001));
            assert!(!(*h1).controller.cast().has_handoff_for_test("k1"));

            spina_kernel_close(h1);
            spina_kernel_close(h2);
        }
    }
}

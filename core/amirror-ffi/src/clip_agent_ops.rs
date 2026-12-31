//! Additive JSON dispatch ops for `ClipboardWireCodec` and `ClipboardAgentSession`.
//!
//! All blocking ADB/push/forward/socket operations execute strictly outside the hub mutex.
//! Keeps C-ABI v1 unchanged.

use crate::{b64, SpinaKernelHandle, ERR_INVALID_ARG, ERR_PANIC};
use amirror_clipboard::{
    ClipboardAgentConfig, ClipboardAgentEvent, ClipboardAgentSession, ClipboardWireCodec,
    CLIP_WIRE_TYPE_ACK, CLIP_WIRE_TYPE_TEXT, CLIP_WIRE_TYPE_URI_CLIP, DEFAULT_ECHO_SUPPRESSION_MS,
};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

const DEFAULT_ADB_PATH: &str = "adb";
const DEFAULT_ADB_PORT: u16 = 5037;

type AgentKey = (u64, String);

#[derive(Default)]
struct AgentRegistry {
    next_gen: u64,
    handle_epoch: BTreeMap<u64, u64>,
    handle_stop_epoch: BTreeMap<u64, u64>,
    handle_last_gen: BTreeMap<u64, u64>,
    key_gen: BTreeMap<AgentKey, u64>,
    sessions: BTreeMap<AgentKey, Arc<ClipboardAgentSession>>,
}

#[cfg(test)]
std::thread_local! {
    static STOP_UNDER_LOCK_HOOK: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
}

fn agent_registry() -> &'static Mutex<AgentRegistry> {
    static REG: OnceLock<Mutex<AgentRegistry>> = OnceLock::new();
    REG.get_or_init(|| Mutex::new(AgentRegistry::default()))
}

struct StartTicket {
    stop_epoch: u64,
    epoch: u64,
    gen: u64,
    prev: Option<Arc<ClipboardAgentSession>>,
}

fn begin_agent_start(key: &AgentKey) -> Result<StartTicket, i32> {
    let mut reg = agent_registry().lock().map_err(|_| ERR_PANIC)?;
    let stop_epoch = reg.handle_stop_epoch.get(&key.0).copied().unwrap_or(0);
    let epoch = reg
        .handle_epoch
        .get(&key.0)
        .copied()
        .unwrap_or(0)
        .wrapping_add(1);
    reg.handle_epoch.insert(key.0, epoch);
    reg.next_gen = reg.next_gen.wrapping_add(1);
    let gen = reg.next_gen;
    reg.key_gen.insert(key.clone(), gen);
    reg.handle_last_gen.insert(key.0, gen);
    let prev = reg.sessions.remove(key);
    Ok(StartTicket {
        stop_epoch,
        epoch,
        gen,
        prev,
    })
}

fn finish_agent_start(
    key: AgentKey,
    start_stop_epoch: u64,
    start_epoch: u64,
    start_gen: u64,
    session: ClipboardAgentSession,
) -> Result<Result<Value, String>, i32> {
    let mut reg = agent_registry().lock().map_err(|_| ERR_PANIC)?;
    let cur_stop_epoch = reg.handle_stop_epoch.get(&key.0).copied().unwrap_or(0);
    let cur_gen = reg.key_gen.get(&key).copied();
    if cur_stop_epoch != start_stop_epoch || cur_gen != Some(start_gen) {
        drop(reg);
        session.stop();
        return Ok(Err(
            "ClipboardAgent start aborted by concurrent stop or restart".to_string(),
        ));
    }
    let status = session.status();
    reg.sessions.insert(key, Arc::new(session));
    Ok(Ok(json!({ "ok": true, "gen": start_gen, "epoch": start_epoch, "status": status })))
}

pub(crate) fn stop_agents_for_handle(handle_session_id: u64) {
    let removed: Vec<Arc<ClipboardAgentSession>> = match agent_registry().lock() {
        Ok(mut reg) => {
            let next_stop_epoch = reg
                .handle_stop_epoch
                .get(&handle_session_id)
                .copied()
                .unwrap_or(0)
                .wrapping_add(1);
            reg.handle_stop_epoch
                .insert(handle_session_id, next_stop_epoch);
            let next_epoch = reg
                .handle_epoch
                .get(&handle_session_id)
                .copied()
                .unwrap_or(0)
                .wrapping_add(1);
            reg.handle_epoch.insert(handle_session_id, next_epoch);
            reg.handle_last_gen.remove(&handle_session_id);
            reg.key_gen.retain(|(sid, _), _| *sid != handle_session_id);
            let keys: Vec<AgentKey> = reg
                .sessions
                .keys()
                .filter(|(sid, _)| *sid == handle_session_id)
                .cloned()
                .collect();
            keys.into_iter()
                .filter_map(|k| reg.sessions.remove(&k))
                .collect()
        }
        Err(_) => return,
    };
    for session in removed {
        session.stop();
    }
}

pub(crate) fn dispatch_clip_agent_op(
    h: &SpinaKernelHandle,
    op: &str,
    raw: &Value,
) -> Option<Result<Value, i32>> {
    let res = match op {
        "clip_wire_encode" => handle_clip_wire_encode(raw),
        "clip_wire_decode" => handle_clip_wire_decode(raw),
        "clip_agent_start" => handle_clip_agent_start(h, raw),
        "clip_agent_stop" => handle_clip_agent_stop(h, raw),
        "clip_agent_status" => handle_clip_agent_status(h, raw),
        "clip_agent_send_text" => handle_clip_agent_send_text(h, raw),
        "clip_agent_send_image" => handle_clip_agent_send_image(h, raw),
        "clip_agent_poll" => handle_clip_agent_poll(h, raw),
        _ => return None,
    };
    Some(res)
}

fn handle_clip_wire_encode(raw: &Value) -> Result<Value, i32> {
    let ty_u64 = raw.get("type").and_then(Value::as_u64).ok_or(ERR_INVALID_ARG)?;
    let frame_type = u8::try_from(ty_u64).map_err(|_| ERR_INVALID_ARG)?;
    let payload: Vec<u8> = if let Some(text) = raw.get("text").and_then(Value::as_str) {
        text.as_bytes().to_vec()
    } else if let Some(payload_b64) = raw.get("payload_b64").and_then(Value::as_str) {
        match b64::decode(payload_b64) {
            Ok(bytes) => bytes,
            Err(error) => return Ok(json!({ "ok": false, "error": error })),
        }
    } else {
        Vec::new()
    };

    match ClipboardWireCodec::encode(frame_type, &payload) {
        Ok(frame) => Ok(json!({
            "ok": true,
            "type": frame_type,
            "len": payload.len(),
            "frame_b64": b64::encode(&frame),
        })),
        Err(err) => Ok(json!({ "ok": false, "error": err.to_string() })),
    }
}

fn handle_clip_wire_decode(raw: &Value) -> Result<Value, i32> {
    let frame_b64 = raw
        .get("frame_b64")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let bytes = match b64::decode(frame_b64) {
        Ok(b) => b,
        Err(error) => return Ok(json!({ "ok": false, "error": error })),
    };

    match ClipboardWireCodec::decode(&bytes) {
        Ok((frame, consumed)) => {
            let mut out = json!({
                "ok": true,
                "type": frame.frame_type,
                "len": frame.payload.len(),
                "consumed": consumed,
                "payload_b64": b64::encode(&frame.payload),
            });
            if let Some(map) = out.as_object_mut() {
                if matches!(
                    frame.frame_type,
                    CLIP_WIRE_TYPE_TEXT | CLIP_WIRE_TYPE_URI_CLIP
                ) {
                    if let Some(text) = frame.text() {
                        map.insert("text".to_string(), json!(text));
                    }
                }
                if frame.frame_type == CLIP_WIRE_TYPE_ACK {
                    let ack_ok = frame.payload.first().copied().unwrap_or(0) != 0;
                    map.insert("ack_ok".to_string(), json!(ack_ok));
                }
            }
            Ok(out)
        }
        Err(err) => Ok(json!({ "ok": false, "error": err.to_string() })),
    }
}

fn handle_clip_agent_start(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(ERR_INVALID_ARG)?
        .to_string();
    let jar_path = raw
        .get("jar_path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(ERR_INVALID_ARG)?;
    let adb_path = raw
        .get("adb_path")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_ADB_PATH);
    let adb_port = match raw.get("port") {
        None | Some(Value::Null) => DEFAULT_ADB_PORT,
        Some(v) => u16::try_from(v.as_u64().ok_or(ERR_INVALID_ARG)?).map_err(|_| ERR_INVALID_ARG)?,
    };
    let expected_jar_sha256 = raw
        .get("expected_jar_sha256")
        .and_then(Value::as_str)
        .map(ToString::to_string);
    let allow_images = raw
        .get("allow_images")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let suppression_ms = raw
        .get("suppression_ms")
        .and_then(Value::as_u64)
        .unwrap_or(DEFAULT_ECHO_SUPPRESSION_MS);

    let key = (h.session_id, serial.clone());
    let StartTicket {
        stop_epoch: start_stop_epoch,
        epoch: start_epoch,
        gen: start_gen,
        prev,
    } = begin_agent_start(&key)?;
    if let Some(old) = prev {
        old.stop();
    }

    let cfg = ClipboardAgentConfig {
        serial,
        adb_path: PathBuf::from(adb_path),
        adb_port,
        jar_path: PathBuf::from(jar_path),
        expected_jar_sha256,
        allow_images,
        suppression_ms,
    };
    match ClipboardAgentSession::start(Arc::clone(&h.adb), cfg) {
        Ok(session) => {
            match finish_agent_start(key, start_stop_epoch, start_epoch, start_gen, session)? {
                Ok(val) => Ok(val),
                Err(error) => Ok(json!({ "ok": false, "aborted": true, "error": error })),
            }
        }
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn opt_u64_strict(raw: &Value, key: &str) -> Result<Option<u64>, i32> {
    match raw.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => v.as_u64().map(Some).ok_or(ERR_INVALID_ARG),
    }
}

fn handle_clip_agent_stop(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let serial_opt = raw.get("serial").and_then(Value::as_str).map(str::trim);
    let expected_gen = opt_u64_strict(raw, "expected_gen")?;
    let expected_epoch = opt_u64_strict(raw, "expected_epoch")?;
    let (removed, stale): (Vec<Arc<ClipboardAgentSession>>, bool) = {
        let mut reg = agent_registry().lock().map_err(|_| ERR_PANIC)?;
        let cur_epoch = reg.handle_epoch.get(&h.session_id).copied().unwrap_or(0);
        let res = if expected_epoch.is_some_and(|exp_ep| cur_epoch != exp_ep) {
            (Vec::new(), true)
        } else if let Some(serial) = serial_opt.filter(|s| !s.is_empty()) {
            let key = (h.session_id, serial.to_string());
            if expected_gen.is_some_and(|exp_gen| reg.key_gen.get(&key).copied() != Some(exp_gen)) {
                (Vec::new(), true)
            } else {
                #[cfg(test)]
                if let Some(hook) = STOP_UNDER_LOCK_HOOK.with(|slot| slot.borrow_mut().take()) {
                    hook();
                }
                reg.next_gen = reg.next_gen.wrapping_add(1);
                let gen = reg.next_gen;
                reg.key_gen.insert(key.clone(), gen);
                reg.handle_last_gen.insert(h.session_id, gen);
                (reg.sessions.remove(&key).into_iter().collect(), false)
            }
        } else if expected_gen
            .is_some_and(|exp_gen| reg.handle_last_gen.get(&h.session_id).copied() != Some(exp_gen))
        {
            (Vec::new(), true)
        } else {
            #[cfg(test)]
            if let Some(hook) = STOP_UNDER_LOCK_HOOK.with(|slot| slot.borrow_mut().take()) {
                hook();
            }
            let next_stop_epoch = reg
                .handle_stop_epoch
                .get(&h.session_id)
                .copied()
                .unwrap_or(0)
                .wrapping_add(1);
            reg.handle_stop_epoch
                .insert(h.session_id, next_stop_epoch);
            let next_epoch = cur_epoch.wrapping_add(1);
            reg.handle_epoch.insert(h.session_id, next_epoch);
            reg.handle_last_gen.remove(&h.session_id);
            reg.key_gen.retain(|(sid, _), _| *sid != h.session_id);
            let keys: Vec<AgentKey> = reg
                .sessions
                .keys()
                .filter(|(sid, _)| *sid == h.session_id)
                .cloned()
                .collect();
            (
                keys.into_iter()
                    .filter_map(|k| reg.sessions.remove(&k))
                    .collect(),
                false,
            )
        };
        res
    };
    let count = removed.len();
    for session in removed {
        session.stop();
    }
    Ok(json!({ "ok": true, "stopped_count": count, "stale": stale }))
}

fn handle_clip_agent_status(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    if let Some(serial) = raw.get("serial").and_then(Value::as_str).map(str::trim) {
        let sess = agent_registry()
            .lock()
            .map_err(|_| ERR_PANIC)?
            .sessions
            .get(&(h.session_id, serial.to_string()))
            .cloned();
        return match sess {
            Some(s) => {
                let st = s.status();
                Ok(json!({ "ok": true, "active": st.active, "status": st }))
            }
            None => Ok(json!({ "ok": true, "active": false, "status": Value::Null })),
        };
    }
    let sessions: Vec<_> = agent_registry()
        .lock()
        .map_err(|_| ERR_PANIC)?
        .sessions
        .iter()
        .filter(|((sid, _), _)| *sid == h.session_id)
        .map(|(_, s)| s.status())
        .collect();
    Ok(json!({ "ok": true, "sessions": sessions }))
}

fn lookup_session(h: &SpinaKernelHandle, raw: &Value) -> Result<Result<Arc<ClipboardAgentSession>, Value>, i32> {
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(ERR_INVALID_ARG)?;
    let sess = agent_registry()
        .lock()
        .map_err(|_| ERR_PANIC)?
        .sessions
        .get(&(h.session_id, serial.to_string()))
        .cloned();
    match sess {
        Some(s) => Ok(Ok(s)),
        None => Ok(Err(json!({
            "ok": false,
            "error": format!("no ClipboardAgent session for {serial}"),
        }))),
    }
}

fn handle_clip_agent_send_text(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let text = raw.get("text").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let sess = match lookup_session(h, raw)? {
        Ok(s) => s,
        Err(v) => return Ok(v),
    };
    match sess.send_text(text) {
        Ok(()) => Ok(json!({ "ok": true })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_clip_agent_send_image(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let png_b64 = raw
        .get("png_b64")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let png_bytes = match b64::decode(png_b64) {
        Ok(b) => b,
        Err(error) => return Ok(json!({ "ok": false, "error": error })),
    };
    let sess = match lookup_session(h, raw)? {
        Ok(s) => s,
        Err(v) => return Ok(v),
    };
    match sess.send_image_png(&png_bytes) {
        Ok(()) => Ok(json!({ "ok": true })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_clip_agent_poll(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let max_items = raw
        .get("max_items")
        .and_then(Value::as_u64)
        .unwrap_or(64) as usize;
    let sess = match lookup_session(h, raw)? {
        Ok(s) => s,
        Err(v) => return Ok(v),
    };
    let events: Vec<Value> = sess
        .poll_events(max_items)
        .into_iter()
        .map(|evt| match evt {
            ClipboardAgentEvent::Text(text) => json!({ "type": "text", "text": text }),
            ClipboardAgentEvent::ImagePng(png) => json!({ "type": "image_png", "png_b64": b64::encode(&png) }),
            ClipboardAgentEvent::UriClip(uri) => json!({ "type": "uri_clip", "uri": uri }),
        })
        .collect();
    let st = sess.status();
    Ok(json!({
        "ok": true,
        "events": events,
        "active": st.active,
        "dropped_events": st.dropped_events,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{spina_buf_free, spina_kernel_close, spina_kernel_dispatch, spina_kernel_open, SpinaBuf, OK};
    use std::ptr;

    unsafe fn call_dispatch(handle: *mut SpinaKernelHandle, payload: &Value) -> Value {
        let bytes = payload.to_string().into_bytes();
        let mut buf = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let rc = spina_kernel_dispatch(handle, bytes.as_ptr(), bytes.len(), &mut buf);
        assert_eq!(rc, OK, "dispatch failed for {payload}");
        let s = String::from_utf8(std::slice::from_raw_parts(buf.ptr, buf.len).to_vec())
            .expect("utf8");
        spina_buf_free(buf);
        serde_json::from_str(&s).expect("json")
    }

    #[test]
    fn dispatch_clip_wire_encode_decode_and_agent_ops() {
        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut open_buf = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle, &mut open_buf), OK);
            spina_buf_free(open_buf);

            let enc_txt = call_dispatch(
                handle,
                &json!({ "op": "clip_wire_encode", "type": 1, "text": "hello world" }),
            );
            assert_eq!(enc_txt["ok"], true);
            assert_eq!(enc_txt["len"], 11);

            let dec_txt = call_dispatch(
                handle,
                &json!({ "op": "clip_wire_decode", "frame_b64": enc_txt["frame_b64"] }),
            );
            assert_eq!(dec_txt["ok"], true);
            assert_eq!(dec_txt["type"], 1);
            assert_eq!(dec_txt["text"], "hello world");

            let enc_ack = call_dispatch(
                handle,
                &json!({ "op": "clip_wire_encode", "type": 4, "payload_b64": b64::encode(&[1]) }),
            );
            let dec_ack = call_dispatch(
                handle,
                &json!({ "op": "clip_wire_decode", "frame_b64": enc_ack["frame_b64"] }),
            );
            assert_eq!(dec_ack["ok"], true);
            assert_eq!(dec_ack["ack_ok"], true);

            let bad_png = call_dispatch(
                handle,
                &json!({ "op": "clip_wire_encode", "type": 2, "payload_b64": b64::encode(b"NOTPNG1234") }),
            );
            assert_eq!(bad_png["ok"], false);

            // Inject a mock loopback session directly under handle.session_id and test
            // status, send_text, poll, and stop ops through dispatch_json.
            let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
            let port = listener.local_addr().expect("addr").port();
            let srv = std::thread::spawn(move || {
                let (mut sock, _) = listener.accept().expect("accept");
                sock.set_read_timeout(Some(std::time::Duration::from_secs(3))).unwrap();
                let ping = ClipboardWireCodec::read_from(&mut sock).expect("ping");
                assert_eq!(ping.frame_type, 5);
                ClipboardWireCodec::write_to(&mut sock, 5, &[]).expect("echo ping");
                let sent = ClipboardWireCodec::read_from(&mut sock).expect("sent text");
                assert_eq!(sent.text(), Some("ffi-out"));
                ClipboardWireCodec::write_to(&mut sock, 4, &[1]).expect("ack");
                ClipboardWireCodec::write_to(&mut sock, 1, b"ffi-in").expect("push in");
                std::thread::sleep(std::time::Duration::from_millis(80));
            });

            let sess = Arc::new(
                ClipboardAgentSession::connect_loopback(port, false, 2_500).expect("connect"),
            );
            let sid = (*handle).session_id;
            agent_registry()
                .lock()
                .unwrap()
                .sessions
                .insert((sid, "SER_MOCK".to_string()), sess);

            let st = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_status", "serial": "SER_MOCK" }),
            );
            assert_eq!(st["ok"], true);
            assert_eq!(st["active"], true);

            let send_ok = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_send_text", "serial": "SER_MOCK", "text": "ffi-out" }),
            );
            assert_eq!(send_ok["ok"], true);

            // Outbound images are unsupported by ClipboardAgent.java and must fail closed.
            let send_img = call_dispatch(
                handle,
                &json!({
                    "op": "clip_agent_send_image",
                    "serial": "SER_MOCK",
                    "png_b64": b64::encode(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
                }),
            );
            assert_eq!(send_img["ok"], false);
            assert!(
                send_img["error"]
                    .as_str()
                    .is_some_and(|e| e.contains("UploadProvider")),
                "unexpected send_img error: {send_img}"
            );

            let mut polled_events = Vec::new();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            while std::time::Instant::now() < deadline && polled_events.is_empty() {
                let p = call_dispatch(
                    handle,
                    &json!({ "op": "clip_agent_poll", "serial": "SER_MOCK", "max_items": 8 }),
                );
                assert_eq!(p["ok"], true);
                if let Some(arr) = p["events"].as_array() {
                    polled_events.extend(arr.iter().cloned());
                }
                if polled_events.is_empty() {
                    std::thread::sleep(std::time::Duration::from_millis(15));
                }
            }
            assert_eq!(polled_events.len(), 1);
            assert_eq!(polled_events[0]["type"], "text");
            assert_eq!(polled_events[0]["text"], "ffi-in");

            let stopped = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_stop", "serial": "SER_MOCK" }),
            );
            assert_eq!(stopped["ok"], true);
            assert_eq!(stopped["stopped_count"], 1);

            let after = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_status", "serial": "SER_MOCK" }),
            );
            assert_eq!(after["active"], false);
            assert_eq!(
                after.as_object().and_then(|m| m.get("status")),
                Some(&Value::Null)
            );

            // Stop-during-start must abort publication and stop the newly connected session.
            let l2 = std::net::TcpListener::bind("127.0.0.1:0").expect("bind2");
            let p2 = l2.local_addr().expect("addr2").port();
            let srv2 = std::thread::spawn(move || {
                let (mut sock, _) = l2.accept().expect("accept2");
                sock.set_read_timeout(Some(std::time::Duration::from_secs(2))).unwrap();
                let ping = ClipboardWireCodec::read_from(&mut sock).expect("ping2");
                assert_eq!(ping.frame_type, 5);
                ClipboardWireCodec::write_to(&mut sock, 5, &[]).expect("echo ping2");
                std::thread::sleep(std::time::Duration::from_millis(80));
            });
            let race_key = (sid, "SER_RACE".to_string());
            let StartTicket {
                stop_epoch: sep1,
                epoch: ep1,
                gen: gen1,
                ..
            } = begin_agent_start(&race_key).expect("begin1");
            let race_sess = ClipboardAgentSession::connect_loopback(p2, false, 2_500).expect("conn2");
            // Concurrent stop for SER_RACE bumps key_gen before finish_agent_start.
            let stop_race = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_stop", "serial": "SER_RACE" }),
            );
            assert_eq!(stop_race["ok"], true);
            let aborted = finish_agent_start(race_key.clone(), sep1, ep1, gen1, race_sess)
                .expect("finish ok");
            assert!(aborted.is_err(), "concurrent stop must abort start publication");
            let after_race = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_status", "serial": "SER_RACE" }),
            );
            assert_eq!(after_race["active"], false);
            assert_eq!(
                after_race.as_object().and_then(|m| m.get("status")),
                Some(&Value::Null)
            );
            srv2.join().expect("srv2 join");

            // Handle-wide stop (e.g. spina_kernel_close) must also abort in-flight start.
            let l3 = std::net::TcpListener::bind("127.0.0.1:0").expect("bind3");
            let p3 = l3.local_addr().expect("addr3").port();
            let srv3 = std::thread::spawn(move || {
                let (mut sock, _) = l3.accept().expect("accept3");
                sock.set_read_timeout(Some(std::time::Duration::from_secs(2))).unwrap();
                let _ = ClipboardWireCodec::read_from(&mut sock).expect("ping3");
                ClipboardWireCodec::write_to(&mut sock, 5, &[]).expect("echo ping3");
                std::thread::sleep(std::time::Duration::from_millis(80));
            });
            let StartTicket {
                stop_epoch: sep2,
                epoch: ep2,
                gen: gen2,
                ..
            } = begin_agent_start(&race_key).expect("begin2");
            let race_sess2 = ClipboardAgentSession::connect_loopback(p3, false, 2_500).expect("conn3");
            stop_agents_for_handle(sid);
            let aborted2 = finish_agent_start(race_key, sep2, ep2, gen2, race_sess2)
                .expect("finish2 ok");
            assert!(aborted2.is_err(), "handle-wide stop must abort in-flight start");
            srv3.join().expect("srv3 join");

            srv.join().expect("srv join");
            spina_kernel_close(handle);
        }
    }

    fn spawn_ping_echo_server() -> (u16, std::thread::JoinHandle<()>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("addr").port();
        let thr = std::thread::spawn(move || {
            let (mut sock, _) = listener.accept().expect("accept");
            sock.set_read_timeout(Some(std::time::Duration::from_secs(2)))
                .unwrap();
            let ping = ClipboardWireCodec::read_from(&mut sock).expect("ping");
            assert_eq!(ping.frame_type, 5);
            ClipboardWireCodec::write_to(&mut sock, 5, &[]).expect("echo ping");
            std::thread::sleep(std::time::Duration::from_millis(120));
        });
        (port, thr)
    }

    #[test]
    fn clip_agent_stop_rejects_stale_expected_gen_atomically() {
        use std::sync::{Barrier, TryLockError};

        let mut handle: *mut SpinaKernelHandle = ptr::null_mut();
        let mut open_buf = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        unsafe {
            assert_eq!(
                spina_kernel_open(ptr::null(), 0, &mut handle, &mut open_buf),
                OK
            );
            spina_buf_free(open_buf);

            let sid = (*handle).session_id;
            let key = (sid, "SER_ATOMIC".to_string());

            let bad_arg = json!({
                "op": "clip_agent_stop",
                "serial": "SER_ATOMIC",
                "expected_gen": "invalid"
            })
            .to_string()
            .into_bytes();
            let mut out = SpinaBuf {
                ptr: ptr::null_mut(),
                len: 0,
                cap: 0,
            };
            assert_eq!(
                spina_kernel_dispatch(handle, bad_arg.as_ptr(), bad_arg.len(), &mut out),
                ERR_INVALID_ARG
            );
            spina_buf_free(out);

            // Start generation g1, verify validate->mutate holds agent_registry() mutex deterministically,
            // then prove concurrent stop(g1) vs restart(g2) keeps g2 active regardless of ordering.
            let (p0, s0) = spawn_ping_echo_server();
            let StartTicket {
                stop_epoch: sep0,
                epoch: ep0,
                gen: g0,
                ..
            } = begin_agent_start(&key).expect("begin g0");
            let sess0 = ClipboardAgentSession::connect_loopback(p0, false, 2_500).expect("conn g0");
            assert!(finish_agent_start(key.clone(), sep0, ep0, g0, sess0)
                .expect("fin0 ok")
                .is_ok());
            let hook_ran = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
            let hook_flag = Arc::clone(&hook_ran);
            STOP_UNDER_LOCK_HOOK.with(|slot| {
                *slot.borrow_mut() = Some(Box::new(move || {
                    assert!(
                        matches!(agent_registry().try_lock(), Err(TryLockError::WouldBlock)),
                        "agent_registry mutex must stay locked between validation and removal"
                    );
                    hook_flag.store(true, std::sync::atomic::Ordering::SeqCst);
                }));
            });
            let det_stop = call_dispatch(
                handle,
                &json!({
                    "op": "clip_agent_stop",
                    "serial": "SER_ATOMIC",
                    "expected_gen": g0
                }),
            );
            assert_eq!(det_stop["stopped_count"], 1);
            assert_eq!(det_stop["stale"], false);
            assert!(hook_ran.load(std::sync::atomic::Ordering::SeqCst));
            s0.join().expect("s0 join");

            let (p1, s1) = spawn_ping_echo_server();
            let StartTicket {
                stop_epoch: sep1,
                epoch: ep1,
                gen: g1,
                ..
            } = begin_agent_start(&key).expect("begin g1");
            let sess1 = ClipboardAgentSession::connect_loopback(p1, false, 2_500).expect("conn g1");
            let fin1 = finish_agent_start(key.clone(), sep1, ep1, g1, sess1)
                .expect("fin1 ok")
                .expect("fin1 published");
            assert_eq!(fin1["gen"].as_u64(), Some(g1));
            assert_eq!(fin1["epoch"].as_u64(), Some(ep1));

            let (p2, s2) = spawn_ping_echo_server();
            let sess2 = ClipboardAgentSession::connect_loopback(p2, false, 2_500).expect("conn g2");
            let race_barrier = Arc::new(Barrier::new(2));
            let b_stop = Arc::clone(&race_barrier);
            let handle_addr = handle as usize;
            let stop_thr = std::thread::spawn(move || {
                STOP_UNDER_LOCK_HOOK.with(|slot| {
                    *slot.borrow_mut() = Some(Box::new(|| {
                        assert!(
                            matches!(agent_registry().try_lock(), Err(TryLockError::WouldBlock)),
                            "agent_registry mutex must stay locked between validation and removal"
                        );
                    }));
                });
                b_stop.wait();
                call_dispatch(
                    handle_addr as *mut SpinaKernelHandle,
                    &json!({
                        "op": "clip_agent_stop",
                        "serial": "SER_ATOMIC",
                        "expected_gen": g1
                    }),
                )
            });

            race_barrier.wait();
            let StartTicket {
                stop_epoch: sep2,
                epoch: ep2,
                gen: g2,
                prev,
            } = begin_agent_start(&key).expect("begin g2");
            if let Some(old) = prev {
                old.stop();
            }
            assert_ne!(g1, g2);
            assert_ne!(ep1, ep2);
            let fin2 = finish_agent_start(key.clone(), sep2, ep2, g2, sess2)
                .expect("fin2 ok")
                .expect("fin2 published");
            assert_eq!(fin2["gen"].as_u64(), Some(g2));

            let race_res = stop_thr.join().expect("stop_thr join");
            assert_eq!(race_res["ok"], true);
            if race_res["stale"] == true {
                assert_eq!(race_res["stopped_count"], 0);
            } else {
                assert_eq!(race_res["stopped_count"], 1);
            }

            // Regardless of race winner, g2 MUST remain active.
            let still_active = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_status", "serial": "SER_ATOMIC" }),
            );
            assert_eq!(still_active["active"], true);

            // Explicit stale stop(g1) after g2 is published must be rejected without mutating g2.
            let stale_res = call_dispatch(
                handle,
                &json!({
                    "op": "clip_agent_stop",
                    "serial": "SER_ATOMIC",
                    "expected_gen": g1
                }),
            );
            assert_eq!(stale_res["ok"], true);
            assert_eq!(stale_res["stopped_count"], 0);
            assert_eq!(stale_res["stale"], true);
            assert_eq!(
                call_dispatch(
                    handle,
                    &json!({ "op": "clip_agent_status", "serial": "SER_ATOMIC" }),
                )["active"],
                true
            );

            // Matching expected_gen stops g2 cleanly.
            let stop_g2 = call_dispatch(
                handle,
                &json!({
                    "op": "clip_agent_stop",
                    "serial": "SER_ATOMIC",
                    "expected_gen": g2
                }),
            );
            assert_eq!(stop_g2["ok"], true);
            assert_eq!(stop_g2["stopped_count"], 1);
            assert_eq!(stop_g2["stale"], false);

            let after = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_status", "serial": "SER_ATOMIC" }),
            );
            assert_eq!(after["active"], false);

            s1.join().expect("s1 join");
            s2.join().expect("s2 join");
            spina_kernel_close(handle);
        }
    }

    #[test]
    fn clip_agent_stop_all_rejects_stale_expected_epoch_and_gen_atomically() {
        use std::sync::{Barrier, TryLockError};

        let mut handle_a: *mut SpinaKernelHandle = ptr::null_mut();
        let mut handle_b: *mut SpinaKernelHandle = ptr::null_mut();
        let mut open_a = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let mut open_b = SpinaBuf {
            ptr: ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        unsafe {
            assert_eq!(
                spina_kernel_open(ptr::null(), 0, &mut handle_a, &mut open_a),
                OK
            );
            spina_buf_free(open_a);
            assert_eq!(
                spina_kernel_open(ptr::null(), 0, &mut handle_b, &mut open_b),
                OK
            );
            spina_buf_free(open_b);

            let sid_a = (*handle_a).session_id;
            let sid_b = (*handle_b).session_id;
            let bad_arg = json!({
                "op": "clip_agent_stop",
                "expected_epoch": -1
            })
            .to_string()
            .into_bytes();
            let mut out = SpinaBuf {
                ptr: ptr::null_mut(),
                len: 0,
                cap: 0,
            };
            assert_eq!(
                spina_kernel_dispatch(handle_a, bad_arg.as_ptr(), bad_arg.len(), &mut out),
                ERR_INVALID_ARG
            );
            spina_buf_free(out);

            // 1. Epoch-only stale stopAll must be rejected after a restart WITHOUT an intervening stopAll.
            let (p1, s1) = spawn_ping_echo_server();
            let key_a1 = (sid_a, "SER_ALL_A".to_string());
            let StartTicket {
                stop_epoch: sep_a1,
                epoch: ep_a1,
                gen: gen_a1,
                ..
            } = begin_agent_start(&key_a1).expect("begin a1");
            let sess_a1 = ClipboardAgentSession::connect_loopback(p1, false, 2_500).expect("conn a1");
            let fin_a1 = finish_agent_start(key_a1.clone(), sep_a1, ep_a1, gen_a1, sess_a1)
                .expect("fin a1 ok")
                .expect("fin a1 published");
            assert_eq!(fin_a1["epoch"].as_u64(), Some(ep_a1));
            assert_eq!(fin_a1["gen"].as_u64(), Some(gen_a1));

            // Concurrent start on another serial of the same handle must not abort in-flight a1.
            let (p_conc_1, s_conc_1) = spawn_ping_echo_server();
            let (p_conc_2, s_conc_2) = spawn_ping_echo_server();
            let key_c1 = (sid_a, "SER_CONC_1".to_string());
            let key_c2 = (sid_a, "SER_CONC_2".to_string());
            let StartTicket {
                stop_epoch: sep_c1,
                epoch: ep_c1,
                gen: gen_c1,
                ..
            } = begin_agent_start(&key_c1).expect("begin c1");
            let StartTicket {
                stop_epoch: sep_c2,
                epoch: ep_c2,
                gen: gen_c2,
                ..
            } = begin_agent_start(&key_c2).expect("begin c2");
            let sess_c1 =
                ClipboardAgentSession::connect_loopback(p_conc_1, false, 2_500).expect("conn c1");
            let sess_c2 =
                ClipboardAgentSession::connect_loopback(p_conc_2, false, 2_500).expect("conn c2");
            assert!(finish_agent_start(key_c1, sep_c1, ep_c1, gen_c1, sess_c1)
                .expect("fin c1")
                .is_ok());
            assert!(finish_agent_start(key_c2, sep_c2, ep_c2, gen_c2, sess_c2)
                .expect("fin c2")
                .is_ok());
            assert_ne!(ep_c1, ep_c2);

            // Epoch-only stopAll(ep_a1) must be stale because c1/c2 started after a1 with no stopAll.
            let stale_ep_only = call_dispatch(
                handle_a,
                &json!({ "op": "clip_agent_stop", "expected_epoch": ep_a1 }),
            );
            assert_eq!(stale_ep_only["ok"], true);
            assert_eq!(stale_ep_only["stopped_count"], 0);
            assert_eq!(stale_ep_only["stale"], true);
            assert_eq!(
                call_dispatch(
                    handle_a,
                    &json!({ "op": "clip_agent_status", "serial": "SER_CONC_2" }),
                )["active"],
                true
            );

            // 2. Independent handle B activity must NOT stale handle A's matching stopAll(expected_gen).
            let (p_b, s_b) = spawn_ping_echo_server();
            let key_b = (sid_b, "SER_OTHER_HANDLE".to_string());
            let StartTicket {
                stop_epoch: sep_b,
                epoch: ep_b,
                gen: gen_b,
                ..
            } = begin_agent_start(&key_b).expect("begin b");
            let sess_b = ClipboardAgentSession::connect_loopback(p_b, false, 2_500).expect("conn b");
            assert!(finish_agent_start(key_b, sep_b, ep_b, gen_b, sess_b)
                .expect("fin b")
                .is_ok());
            let stop_b_serial = call_dispatch(
                handle_b,
                &json!({ "op": "clip_agent_stop", "serial": "SER_OTHER_HANDLE" }),
            );
            assert_eq!(stop_b_serial["stopped_count"], 1);

            let all_hook_ran = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let all_hook_flag = Arc::clone(&all_hook_ran);
            STOP_UNDER_LOCK_HOOK.with(|slot| {
                *slot.borrow_mut() = Some(Box::new(move || {
                    assert!(
                        matches!(agent_registry().try_lock(), Err(TryLockError::WouldBlock)),
                        "agent_registry mutex must stay locked during wildcard stop"
                    );
                    all_hook_flag.store(true, std::sync::atomic::Ordering::SeqCst);
                }));
            });
            let matching_gen_stop_a = call_dispatch(
                handle_a,
                &json!({ "op": "clip_agent_stop", "expected_gen": gen_c2 }),
            );
            assert_eq!(matching_gen_stop_a["ok"], true);
            assert_eq!(matching_gen_stop_a["stopped_count"], 3);
            assert_eq!(matching_gen_stop_a["stale"], false);
            assert!(all_hook_ran.load(std::sync::atomic::Ordering::SeqCst));

            // 3. Seed a live session with matching ep_live / gen_live; assert stale expected_gen
            // is rejected without touching it, then race matching stopAll(ep_live) against restart A2.
            let (p_live, s_live) = spawn_ping_echo_server();
            let key_live = (sid_a, "SER_LIVE".to_string());
            let StartTicket {
                stop_epoch: sep_live,
                epoch: ep_live,
                gen: gen_live,
                ..
            } = begin_agent_start(&key_live).expect("begin live");
            let sess_live =
                ClipboardAgentSession::connect_loopback(p_live, false, 2_500).expect("conn live");
            assert!(finish_agent_start(key_live, sep_live, ep_live, gen_live, sess_live)
                .expect("fin live")
                .is_ok());

            let stale_gen_stop_a = call_dispatch(
                handle_a,
                &json!({ "op": "clip_agent_stop", "expected_gen": gen_a1 }),
            );
            assert_eq!(stale_gen_stop_a["ok"], true);
            assert_eq!(stale_gen_stop_a["stopped_count"], 0);
            assert_eq!(stale_gen_stop_a["stale"], true);
            assert_eq!(
                call_dispatch(
                    handle_a,
                    &json!({ "op": "clip_agent_status", "serial": "SER_LIVE" }),
                )["active"],
                true
            );

            let (p2, s2) = spawn_ping_echo_server();
            let sess_a2 = ClipboardAgentSession::connect_loopback(p2, false, 2_500).expect("conn a2");
            let race_barrier = Arc::new(Barrier::new(2));
            let b_thr = Arc::clone(&race_barrier);
            let ha_addr = handle_a as usize;
            let stop_all_thr = std::thread::spawn(move || {
                STOP_UNDER_LOCK_HOOK.with(|slot| {
                    *slot.borrow_mut() = Some(Box::new(|| {
                        assert!(
                            matches!(agent_registry().try_lock(), Err(TryLockError::WouldBlock)),
                            "agent_registry mutex must stay locked during wildcard stop"
                        );
                    }));
                });
                b_thr.wait();
                call_dispatch(
                    ha_addr as *mut SpinaKernelHandle,
                    &json!({ "op": "clip_agent_stop", "expected_epoch": ep_live }),
                )
            });

            race_barrier.wait();
            let StartTicket {
                stop_epoch: sep_a2,
                epoch: ep_a2,
                gen: gen_a2,
                ..
            } = begin_agent_start(&key_a1).expect("begin a2");
            let fin_a2 = finish_agent_start(key_a1, sep_a2, ep_a2, gen_a2, sess_a2)
                .expect("fin a2 ok")
                .expect("fin a2 published");
            assert_eq!(fin_a2["epoch"].as_u64(), Some(ep_a2));

            let race_all_res = stop_all_thr.join().expect("stop_all_thr join");
            assert_eq!(race_all_res["ok"], true);
            if race_all_res["stale"] == true {
                assert_eq!(race_all_res["stopped_count"], 0);
            } else {
                assert_eq!(race_all_res["stopped_count"], 1);
            }
            assert_eq!(
                call_dispatch(
                    handle_a,
                    &json!({ "op": "clip_agent_status", "serial": "SER_ALL_A" }),
                )["active"],
                true
            );

            // Matching expected_epoch stops all remaining sessions on handle_a cleanly.
            let stop_a2 = call_dispatch(
                handle_a,
                &json!({ "op": "clip_agent_stop", "expected_epoch": ep_a2 }),
            );
            assert_eq!(stop_a2["ok"], true);
            assert!(stop_a2["stopped_count"].as_u64().unwrap_or(0) >= 1);
            assert_eq!(stop_a2["stale"], false);

            let after_a2 = call_dispatch(
                handle_a,
                &json!({ "op": "clip_agent_status", "serial": "SER_ALL_A" }),
            );
            assert_eq!(after_a2["active"], false);

            s1.join().expect("s1 join");
            s_conc_1.join().expect("s_conc_1 join");
            s_conc_2.join().expect("s_conc_2 join");
            s_b.join().expect("s_b join");
            s_live.join().expect("s_live join");
            s2.join().expect("s2 join");
            spina_kernel_close(handle_a);
            spina_kernel_close(handle_b);
        }
    }
}

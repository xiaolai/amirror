//! Additive JSON dispatch ops for `ClipboardWireCodec` and per-handle `ClipboardAgentSession`
//! management routed strictly through `h.controller.clipboard()` (zero static `OnceLock` state).
//!
//! All blocking ADB/push/forward/socket operations execute strictly outside mutexes.
//! Keeps C-ABI v1 unchanged.

use crate::{b64, SpinaKernelHandle, ERR_INVALID_ARG, ERR_PANIC};
use amirror_clipboard::{
    ClipboardAgentConfig, ClipboardAgentEvent, ClipboardWireCodec, CLIP_WIRE_TYPE_ACK,
    CLIP_WIRE_TYPE_TEXT, CLIP_WIRE_TYPE_URI_CLIP, DEFAULT_ECHO_SUPPRESSION_MS,
};
use serde_json::{json, Value};
use std::path::PathBuf;

const DEFAULT_ADB_PATH: &str = "adb";
const DEFAULT_ADB_PORT: u16 = 5037;

#[cfg(test)]
std::thread_local! {
    static STOP_UNDER_LOCK_HOOK: std::cell::RefCell<Option<Box<dyn FnOnce()>>> =
        const { std::cell::RefCell::new(None) };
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
    let client_seq = opt_u64_strict(raw, "client_seq")?;

    let cfg = ClipboardAgentConfig {
        serial,
        adb_path: PathBuf::from(adb_path),
        adb_port,
        jar_path: PathBuf::from(jar_path),
        expected_jar_sha256,
        allow_images,
        suppression_ms,
    };
    match h
        .controller
        .clipboard()
        .start_agent_with_seq(cfg, client_seq)
        .map_err(|_| ERR_PANIC)?
    {
        Ok((gen, epoch, status)) => {
            Ok(json!({ "ok": true, "gen": gen, "epoch": epoch, "status": status }))
        }
        Err((true, error)) => Ok(json!({ "ok": false, "aborted": true, "error": error })),
        Err((false, error)) => Ok(json!({ "ok": false, "error": error })),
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
    let client_seq = opt_u64_strict(raw, "client_seq")?;
    #[cfg(test)]
    let hook = STOP_UNDER_LOCK_HOOK.with(|slot| slot.borrow_mut().take());
    #[cfg(not(test))]
    let hook: Option<Box<dyn FnOnce()>> = None;
    let (count, stale) = h
        .controller
        .clipboard()
        .stop_agent_with_seq_and_hook(serial_opt, expected_gen, expected_epoch, client_seq, hook)
        .map_err(|_| ERR_PANIC)?;
    Ok(json!({ "ok": true, "stopped_count": count, "stale": stale }))
}

fn handle_clip_agent_status(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let serial_opt = raw.get("serial").and_then(Value::as_str).map(str::trim);
    let (one, all) = h
        .controller
        .clipboard()
        .agent_status(serial_opt)
        .map_err(|_| ERR_PANIC)?;
    if serial_opt.is_some() {
        return match one {
            Some(st) => Ok(json!({ "ok": true, "active": st.active, "status": st })),
            None => Ok(json!({ "ok": true, "active": false, "status": Value::Null })),
        };
    }
    Ok(json!({ "ok": true, "sessions": all }))
}

fn handle_clip_agent_send_text(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(ERR_INVALID_ARG)?;
    let text = raw.get("text").and_then(Value::as_str).ok_or(ERR_INVALID_ARG)?;
    let Some(sess) = h.controller.clipboard().lookup_agent(serial).map_err(|_| ERR_PANIC)? else {
        return Ok(json!({
            "ok": false,
            "error": format!("no ClipboardAgent session for {serial}"),
        }));
    };
    match sess.send_text(text) {
        Ok(()) => Ok(json!({ "ok": true })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_clip_agent_send_image(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(ERR_INVALID_ARG)?;
    let png_b64 = raw
        .get("png_b64")
        .and_then(Value::as_str)
        .ok_or(ERR_INVALID_ARG)?;
    let png_bytes = match b64::decode(png_b64) {
        Ok(b) => b,
        Err(error) => return Ok(json!({ "ok": false, "error": error })),
    };
    let Some(sess) = h.controller.clipboard().lookup_agent(serial).map_err(|_| ERR_PANIC)? else {
        return Ok(json!({
            "ok": false,
            "error": format!("no ClipboardAgent session for {serial}"),
        }));
    };
    match sess.send_image_png(&png_bytes) {
        Ok(()) => Ok(json!({ "ok": true })),
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

fn handle_clip_agent_poll(h: &SpinaKernelHandle, raw: &Value) -> Result<Value, i32> {
    let serial = raw
        .get("serial")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or(ERR_INVALID_ARG)?;
    let max_items = raw
        .get("max_items")
        .and_then(Value::as_u64)
        .unwrap_or(64) as usize;
    match h.controller.clipboard().poll_agent_events(serial, max_items) {
        Ok((raw_events, st)) => {
            let events: Vec<Value> = raw_events
                .into_iter()
                .map(|evt| match evt {
                    ClipboardAgentEvent::Text(text) => json!({ "type": "text", "text": text }),
                    ClipboardAgentEvent::ImagePng(png) => {
                        json!({ "type": "image_png", "png_b64": b64::encode(&png) })
                    }
                    ClipboardAgentEvent::UriClip(uri) => json!({ "type": "uri_clip", "uri": uri }),
                })
                .collect();
            Ok(json!({
                "ok": true,
                "events": events,
                "active": st.active,
                "dropped_events": st.dropped_events,
            }))
        }
        Err(error) => Ok(json!({ "ok": false, "error": error })),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        spina_buf_free, spina_kernel_close, spina_kernel_dispatch, spina_kernel_open, SpinaBuf, OK,
    };
    use amirror_clipboard::ClipboardAgentSession;
    use amirror_core::AgentStartTicket;
    use std::ptr;
    use std::sync::{Arc, Barrier};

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
            assert_eq!(dec_txt["type"], 1);
            assert_eq!(dec_txt["text"], "hello world");

            let enc_ack = call_dispatch(
                handle,
                &json!({ "op": "clip_wire_encode", "type": 4, "payload_b64": b64::encode(&[1]) }),
            );
            assert_eq!(
                call_dispatch(
                    handle,
                    &json!({ "op": "clip_wire_decode", "frame_b64": enc_ack["frame_b64"] }),
                )["ack_ok"],
                true
            );
            assert_eq!(
                call_dispatch(
                    handle,
                    &json!({ "op": "clip_wire_encode", "type": 2, "payload_b64": b64::encode(b"NOTPNG1234") }),
                )["ok"],
                false
            );

            let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind");
            let port = listener.local_addr().expect("addr").port();
            let srv = std::thread::spawn(move || {
                let (mut sock, _) = listener.accept().expect("accept");
                sock.set_read_timeout(Some(std::time::Duration::from_secs(3)))
                    .unwrap();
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
            (*handle)
                .controller
                .clipboard()
                .insert_session_for_test("SER_MOCK", sess);

            assert_eq!(
                call_dispatch(handle, &json!({ "op": "clip_agent_status", "serial": "SER_MOCK" }))["active"],
                true
            );
            assert_eq!(
                call_dispatch(
                    handle,
                    &json!({ "op": "clip_agent_send_text", "serial": "SER_MOCK", "text": "ffi-out" }),
                )["ok"],
                true
            );
            let send_img = call_dispatch(
                handle,
                &json!({
                    "op": "clip_agent_send_image",
                    "serial": "SER_MOCK",
                    "png_b64": b64::encode(&[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
                }),
            );
            assert_eq!(send_img["ok"], false);
            assert!(send_img["error"].as_str().is_some_and(|e| e.contains("UploadProvider")));

            let _ = call_dispatch(
                handle,
                &json!({
                    "op": "clipboard_set_capability",
                    "serial": "SER_MOCK",
                    "capability": "read_always",
                    "sync_mode": "textAndImages",
                    "window_focused": true,
                    "is_screen_locked": false,
                }),
            );
            let mut polled_events = Vec::new();
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            while std::time::Instant::now() < deadline && polled_events.is_empty() {
                let p = call_dispatch(
                    handle,
                    &json!({ "op": "clip_agent_poll", "serial": "SER_MOCK", "max_items": 8 }),
                );
                if let Some(arr) = p["events"].as_array() {
                    polled_events.extend(arr.iter().cloned());
                }
                if polled_events.is_empty() {
                    std::thread::sleep(std::time::Duration::from_millis(15));
                }
            }
            assert_eq!(polled_events.len(), 1);
            assert_eq!(polled_events[0]["text"], "ffi-in");

            // Coordinator also emitted WriteHostClipboard effect!
            let effs = (*handle).controller.poll_app_effects(8);
            assert!(effs.iter().any(|e| matches!(
                e,
                amirror_core::AppEffect::WriteHostClipboard { serial, text: Some(t), .. }
                    if serial == "SER_MOCK" && t == "ffi-in"
            )));

            let stopped = call_dispatch(
                handle,
                &json!({ "op": "clip_agent_stop", "serial": "SER_MOCK" }),
            );
            assert_eq!(stopped["stopped_count"], 1);
            assert_eq!(
                call_dispatch(handle, &json!({ "op": "clip_agent_status", "serial": "SER_MOCK" }))["active"],
                false
            );

            // Stop-during-start aborts publication and stops the new session.
            let (p2, srv2) = spawn_ping_echo_server();
            let clip = (*handle).controller.clipboard();
            let AgentStartTicket { stop_epoch: sep1, epoch: ep1, gen: gen1, .. } =
                clip.begin_agent_start("SER_RACE").expect("begin1");
            let race_sess = ClipboardAgentSession::connect_loopback(p2, false, 2_500).expect("conn2");
            assert_eq!(
                call_dispatch(handle, &json!({ "op": "clip_agent_stop", "serial": "SER_RACE" }))["ok"],
                true
            );
            assert!(clip
                .finish_agent_start("SER_RACE".to_string(), sep1, ep1, gen1, false, race_sess)
                .unwrap()
                .is_err());

            // Handle-wide shutdown aborts in-flight start.
            let (p3, srv3) = spawn_ping_echo_server();
            let AgentStartTicket { stop_epoch: sep2, epoch: ep2, gen: gen2, .. } =
                clip.begin_agent_start("SER_RACE").expect("begin2");
            let race_sess2 = ClipboardAgentSession::connect_loopback(p3, false, 2_500).expect("conn3");
            clip.shutdown();
            assert!(clip
                .finish_agent_start("SER_RACE".to_string(), sep2, ep2, gen2, false, race_sess2)
                .unwrap()
                .is_err());

            srv.join().expect("srv");
            srv2.join().expect("srv2");
            srv3.join().expect("srv3");
            spina_kernel_close(handle);
        }
    }

    #[test]
    fn clip_agent_stop_rejects_stale_expected_gen_and_epoch_atomically() {
        let mut handle_a: *mut SpinaKernelHandle = ptr::null_mut();
        let mut handle_b: *mut SpinaKernelHandle = ptr::null_mut();
        let mut open_a = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
        let mut open_b = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
        unsafe {
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle_a, &mut open_a), OK);
            spina_buf_free(open_a);
            assert_eq!(spina_kernel_open(ptr::null(), 0, &mut handle_b, &mut open_b), OK);
            spina_buf_free(open_b);

            let bad_arg = json!({ "op": "clip_agent_stop", "serial": "SER_ATOMIC", "expected_gen": "invalid" })
                .to_string()
                .into_bytes();
            let mut out = SpinaBuf { ptr: ptr::null_mut(), len: 0, cap: 0 };
            assert_eq!(
                spina_kernel_dispatch(handle_a, bad_arg.as_ptr(), bad_arg.len(), &mut out),
                ERR_INVALID_ARG
            );
            spina_buf_free(out);

            let clip_a = (*handle_a).controller.clipboard();
            let clip_b = (*handle_b).controller.clipboard();

            let (p0, s0) = spawn_ping_echo_server();
            let t0 = clip_a.begin_agent_start("SER_ATOMIC").unwrap();
            let sess0 = ClipboardAgentSession::connect_loopback(p0, false, 2_500).unwrap();
            assert!(clip_a
                .finish_agent_start("SER_ATOMIC".into(), t0.stop_epoch, t0.epoch, t0.gen, false, sess0)
                .unwrap()
                .is_ok());

            let hook_ran = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let hook_flag = Arc::clone(&hook_ran);
            let ha_addr = handle_a as usize;
            STOP_UNDER_LOCK_HOOK.with(|slot| {
                *slot.borrow_mut() = Some(Box::new(move || {
                    assert!((*(ha_addr as *mut SpinaKernelHandle)).controller.clipboard().try_lock_state_would_block());
                    hook_flag.store(true, std::sync::atomic::Ordering::SeqCst);
                }));
            });
            let det = call_dispatch(
                handle_a,
                &json!({ "op": "clip_agent_stop", "serial": "SER_ATOMIC", "expected_gen": t0.gen }),
            );
            assert_eq!(det["stopped_count"], 1);
            assert_eq!(det["stale"], false);
            assert!(hook_ran.load(std::sync::atomic::Ordering::SeqCst));

            // Race stop(g1) against restart(g2): g2 MUST survive regardless of order.
            let (p1, s1) = spawn_ping_echo_server();
            let t1 = clip_a.begin_agent_start("SER_ATOMIC").unwrap();
            let sess1 = ClipboardAgentSession::connect_loopback(p1, false, 2_500).unwrap();
            assert!(clip_a
                .finish_agent_start("SER_ATOMIC".into(), t1.stop_epoch, t1.epoch, t1.gen, false, sess1)
                .unwrap()
                .is_ok());
            let (p2, s2) = spawn_ping_echo_server();
            let sess2 = ClipboardAgentSession::connect_loopback(p2, false, 2_500).unwrap();
            let barrier = Arc::new(Barrier::new(2));
            let b_thr = Arc::clone(&barrier);
            let stop_thr = std::thread::spawn(move || {
                b_thr.wait();
                call_dispatch(
                    ha_addr as *mut SpinaKernelHandle,
                    &json!({ "op": "clip_agent_stop", "serial": "SER_ATOMIC", "expected_gen": t1.gen }),
                )
            });
            barrier.wait();
            let t2 = clip_a.begin_agent_start("SER_ATOMIC").unwrap();
            if let Some(old) = t2.prev { old.stop(); }
            assert!(clip_a
                .finish_agent_start("SER_ATOMIC".into(), t2.stop_epoch, t2.epoch, t2.gen, false, sess2)
                .unwrap()
                .is_ok());
            let race = stop_thr.join().unwrap();
            assert_eq!(race["ok"], true);
            assert_eq!(
                call_dispatch(handle_a, &json!({ "op": "clip_agent_status", "serial": "SER_ATOMIC" }))["active"],
                true
            );

            // Handle B activity must NEVER affect handle A's matching stopAll(expected_epoch).
            let (pb, sb) = spawn_ping_echo_server();
            let tb = clip_b.begin_agent_start("SER_B").unwrap();
            let sess_b = ClipboardAgentSession::connect_loopback(pb, false, 2_500).unwrap();
            assert!(clip_b
                .finish_agent_start("SER_B".into(), tb.stop_epoch, tb.epoch, tb.gen, false, sess_b)
                .unwrap()
                .is_ok());
            let stale_ep_a = call_dispatch(
                handle_a,
                &json!({ "op": "clip_agent_stop", "expected_epoch": t1.epoch }),
            );
            assert_eq!(stale_ep_a["stale"], true);
            assert_eq!(stale_ep_a["stopped_count"], 0);

            let stop_all_a = call_dispatch(
                handle_a,
                &json!({ "op": "clip_agent_stop", "expected_epoch": t2.epoch }),
            );
            assert_eq!(stop_all_a["stale"], false);
            assert_eq!(stop_all_a["stopped_count"], 1);
            // Handle B MUST remain active!
            assert_eq!(
                call_dispatch(handle_b, &json!({ "op": "clip_agent_status", "serial": "SER_B" }))["active"],
                true
            );

            spina_kernel_close(handle_a);
            assert_eq!(
                call_dispatch(handle_b, &json!({ "op": "clip_agent_status", "serial": "SER_B" }))["active"],
                true
            );
            spina_kernel_close(handle_b);

            s0.join().unwrap();
            s1.join().unwrap();
            s2.join().unwrap();
            sb.join().unwrap();
        }
    }
}

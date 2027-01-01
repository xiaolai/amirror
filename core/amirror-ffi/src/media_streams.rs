//! Async `scrcpy-server` 5.0.1 video, audio, and control reader tasks.

use crate::media::{
    is_token_live, kill_and_remove_remote_scrcpy, live_scids, record_runtime_uhid_failure,
    remove_reverse_tunnel, spawn_reconnect_loop, take_session_for_teardown, ReconnectContext,
    SessionStartConfig, AMIRROR_STATUS_AUDIO_UNSUPPORTED, AMIRROR_STATUS_CLIPBOARD,
    AMIRROR_STATUS_DISCONNECTED, AMIRROR_STATUS_NO_DATA, AMIRROR_STATUS_RECORDING_CORRUPT,
    AMIRROR_STATUS_TEARDOWN_ERROR, AMIRROR_STATUS_UNDECODABLE, ERR_IO, FIRST_FRAME_TIMEOUT,
};
use crate::media_callbacks::{clear_rt_audio_ring, emit_status, emit_video_frame, rt_audio_producer_for_session};
use crate::media_input::{handle_incoming_clipboard_with_meta, probe_device_uhid, ClipboardSync};
use crate::media_recording::{
    finalize_recording_arc, finalize_recording_owned_tracked, record_finalized_status,
    update_cache_and_recording_locked, RecordingSlot, StreamCache,
};
use amirror_adb::AdbClient;
use amirror_proto::keyboard::{KeyboardModeFsm, KB_MODE_UHID};
use amirror_proto::scrcpy_msg::ScrcpyDeviceMessage;
use amirror_scrcpy::{
    push_raw_pcm_i16le_with, run_device_msg_reader, run_video_reader_with_watchdog, AudioCodecKind,
    ControlReaderHalf, ControlWriterHandle, DeviceReaderExit, LiveScidGuard, OpusRingDecoder,
    VideoReaderExit, CODEC_ID_OPUS, CODEC_ID_RAW,
};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tokio::net::TcpStream;
use tokio::task::JoinHandle;

#[derive(Default)]
struct OpusDecodeErrorTracker {
    total_errors: u64,
    consecutive_errors: u64,
}

impl OpusDecodeErrorTracker {
    const REPORT_EVERY: u64 = 50; // ~1s at 20ms Opus frames

    fn on_ok(&mut self) {
        self.consecutive_errors = 0;
    }

    fn on_error(&mut self) -> Option<(u64, u64)> {
        self.total_errors += 1;
        self.consecutive_errors += 1;
        if self.total_errors == 1 || self.total_errors.is_multiple_of(Self::REPORT_EVERY) {
            Some((self.total_errors, self.consecutive_errors))
        } else {
            None
        }
    }
}

pub(crate) struct StreamSpawnContext {
    pub(crate) session_id: u64,
    pub(crate) token: u64,
    pub(crate) adb: Arc<AdbClient>,
    pub(crate) scid_guard: LiveScidGuard,
    pub(crate) video_sock: TcpStream,
    pub(crate) audio_sock: Option<TcpStream>,
    pub(crate) audio_codec: AudioCodecKind,
    pub(crate) ctrl_reader: Option<ControlReaderHalf>,
    pub(crate) writer: Option<ControlWriterHandle>,
    pub(crate) rec_arc: RecordingSlot,
    pub(crate) stream_cache: Arc<Mutex<StreamCache>>,
    pub(crate) keyboard_fsm: Arc<Mutex<KeyboardModeFsm>>,
    pub(crate) clip_sync: ClipboardSync,
    pub(crate) decoded_frames: Arc<AtomicU64>,
    pub(crate) cancelled: Arc<AtomicBool>,
    pub(crate) hw_serial: Option<String>,
    pub(crate) remote_jar_path: String,
    pub(crate) cfg: SessionStartConfig,
    pub(crate) reconnect_attempts: u64,
    pub(crate) reconnect_started_at: Instant,
    pub(crate) publish_rx: tokio::sync::oneshot::Receiver<()>,
    #[cfg(test)]
    pub(crate) gate_entered: Option<Arc<AtomicBool>>,
}

pub(crate) fn spawn_session_streams(ctx: StreamSpawnContext) -> Vec<JoinHandle<()>> {
    let StreamSpawnContext {
        session_id,
        token,
        adb,
        scid_guard,
        video_sock,
        audio_sock,
        audio_codec,
        ctrl_reader,
        writer,
        rec_arc,
        stream_cache,
        keyboard_fsm,
        clip_sync,
        decoded_frames,
        cancelled,
        hw_serial,
        remote_jar_path,
        cfg,
        reconnect_attempts,
        reconnect_started_at,
        publish_rx,
        #[cfg(test)]
        gate_entered,
    } = ctx;
    let uhid_fallback_pending = Arc::new(AtomicBool::new(false));
    let uhid_probe_in_flight = Arc::new(AtomicBool::new(false));
    let uhid_probe_handled = Arc::new(AtomicBool::new(false));
    let (uhid_probe_tx, uhid_probe_rx) =
        tokio::sync::watch::channel::<Option<Option<bool>>>(None);
    let uhid_fb_for_video = Arc::clone(&uhid_fallback_pending);
    let uhid_fb_for_ctrl = Arc::clone(&uhid_fallback_pending);
    let uhid_in_flight_for_video = Arc::clone(&uhid_probe_in_flight);
    let uhid_in_flight_for_ctrl = Arc::clone(&uhid_probe_in_flight);
    let uhid_handled_for_video = Arc::clone(&uhid_probe_handled);
    let uhid_handled_for_ctrl = Arc::clone(&uhid_probe_handled);
    let mut uhid_rx_for_video = uhid_probe_rx.clone();
    let mut uhid_rx_for_ctrl = uhid_probe_rx;
    let rec_for_video = Arc::clone(&rec_arc);
    let cache_for_video = Arc::clone(&stream_cache);
    let decoded_for_video = Arc::clone(&decoded_frames);
    let cancelled_for_video = Arc::clone(&cancelled);
    let kb_for_ctrl = Arc::clone(&keyboard_fsm);
    let kb_for_video = Arc::clone(&keyboard_fsm);
    let hw_serial_for_video = hw_serial.clone();
    let adb_for_ctrl = Arc::clone(&adb);
    let cfg_for_ctrl = cfg.clone();
    let decoded_for_ctrl = Arc::clone(&decoded_frames);
    let cancelled_for_ctrl = Arc::clone(&cancelled);
    let cfg_for_video = cfg;
    let serial_for_clip = cfg_for_ctrl.serial.clone();
    let mut tasks = Vec::new();
    let video_task = adb.runtime().spawn(async move {
        let _guard = scid_guard;
        // Gate startup until `publish_session_tasks` stores task handles in `ACTIVE_SESSIONS`
        // so an early disconnect/EOF can never cause orphan cleanup to abort mid-teardown.
        #[cfg(test)]
        if let Some(ref flag) = gate_entered {
            flag.store(true, Ordering::Release);
        }
        if publish_rx.await.is_err() {
            return;
        }
        let exit = run_video_reader_with_watchdog(
            session_id,
            video_sock,
            decoded_for_video.clone(),
            Some(FIRST_FRAME_TIMEOUT),
            |meta, data| {
                let locked = update_cache_and_recording_locked(
                    &rec_for_video,
                    &cache_for_video,
                    &meta,
                    data,
                );
                if let Some(mut rec) = locked.finish_reconfigured {
                    let _ = finalize_recording_owned_tracked(
                        &rec_for_video,
                        rec.recording_id,
                        rec.path,
                        rec.temp_path,
                        &mut rec.sink,
                        session_id,
                        rec.suffix,
                    );
                }
                if locked.write_failed {
                    if let Some(rec_id) = locked.failed_recording_id {
                        record_finalized_status(
                            &rec_for_video,
                            rec_id,
                            AMIRROR_STATUS_RECORDING_CORRUPT,
                            "recording write failed",
                        );
                    }
                    emit_status(
                        session_id,
                        AMIRROR_STATUS_RECORDING_CORRUPT,
                        ERR_IO,
                        "recording write failed",
                    );
                }
                emit_video_frame(meta, data);
            },
        )
        .await;

        match exit {
            VideoReaderExit::NoData => {
                emit_status(session_id, AMIRROR_STATUS_NO_DATA, ERR_IO, "no video packets");
            }
            VideoReaderExit::Undecodable => {
                emit_status(
                    session_id,
                    AMIRROR_STATUS_UNDECODABLE,
                    ERR_IO,
                    "video packets received but zero frames decoded",
                );
            }
            _ => {}
        }

        // Remove & clean up ONLY if this task still owns the active session token, and
        // register the pending recording-finalization signal under the same lock.
        if let Some((mut sess, finalize_guard)) = take_session_for_teardown(session_id, token) {
            let had_decoded = decoded_for_video.load(Ordering::Acquire) > 0;
            // Finalize recording immediately on a dedicated OS thread without blocking behind
            // writer shutdown, an in-flight `/dev/uhid` probe, or `adb stop_background_blocking`.
            let rec_c = Arc::clone(&sess.recording);
            let rec_thread = std::thread::spawn(move || {
                let _finalize_guard = finalize_guard;
                let _ = finalize_recording_arc(&rec_c, session_id, "", true);
            });
            if let Some(ref w) = sess.writer {
                let _ = w.shutdown().await;
            }
            // Await any in-flight `/dev/uhid` probe BEFORE aborting sibling tasks, and never
            // abort this `video_task` from inside itself.
            if !cancelled_for_video.load(Ordering::Acquire) {
                if let Some(Some(false)) = await_uhid_probe_result(
                    &uhid_in_flight_for_video,
                    &mut uhid_rx_for_video,
                    std::time::Duration::from_secs(5),
                )
                .await
                {
                    if !uhid_handled_for_video.swap(true, Ordering::AcqRel) {
                        let cache_key = hw_serial_for_video
                            .as_deref()
                            .unwrap_or(&cfg_for_video.serial);
                        if record_runtime_uhid_failure(
                            if hw_serial_for_video.is_some() {
                                Some(cache_key)
                            } else {
                                None
                            },
                            &kb_for_video,
                        ) {
                            uhid_fb_for_video.store(true, Ordering::Release);
                        }
                    }
                }
            }
            let other_tasks: Vec<JoinHandle<()>> = take_other_tasks(&mut sess.tasks);
            for t in &other_tasks {
                t.abort();
            }
            if !other_tasks.is_empty() {
                let _ = tokio::time::timeout(std::time::Duration::from_millis(100), async {
                    for t in other_tasks {
                        let _ = t.await;
                    }
                })
                .await;
            }
            let adb_c = Arc::clone(&sess.adb);
            let bg_id = sess.bg_id;
            let ap = sess.adb_path.clone();
            let port = sess.port;
            let serial = sess.serial.clone();
            let scid = sess.scid;
            let jar_path = remote_jar_path;
            std::thread::spawn(move || {
                adb_c.stop_background_blocking(bg_id);
                // Ensure recording finalization completes before emitting DISCONNECTED / reconnecting.
                let _ = rec_thread.join();
                kill_and_remove_remote_scrcpy(
                    &adb_c,
                    &ap,
                    port,
                    &serial,
                    scid,
                    &jar_path,
                    &live_scids().active_hex_ids(),
                );
                remove_reverse_tunnel(&adb_c, &ap, port, &serial, scid);
                // Guard shared session_id mutations against a newer restarted session, while
                // preserving any one-shot UHID-fallback retry scheduled on this session token.
                let is_uhid_fb = uhid_fb_for_video.swap(false, Ordering::AcqRel);
                if !is_token_live(session_id, token) && !(is_uhid_fb && !cancelled_for_video.load(Ordering::Acquire)) {
                    return;
                }
                clear_rt_audio_ring(session_id);
                emit_status(
                    session_id,
                    AMIRROR_STATUS_DISCONNECTED,
                    0,
                    &format!("video_exit:{exit:?}"),
                );
                spawn_reconnect_loop(ReconnectContext {
                    session_id,
                    cfg: cfg_for_video,
                    token,
                    cancelled: cancelled_for_video,
                    had_decoded_frame: had_decoded && !is_uhid_fb,
                    initial_attempts: reconnect_attempts,
                    initial_started_at: reconnect_started_at,
                    uhid_fallback: is_uhid_fb,
                });
            });
        }
    });
    tasks.push(video_task);

    if let Some(mut asock) = audio_sock {
        let producer_opt = rt_audio_producer_for_session(session_id);
        if let Some(producer) = producer_opt {
            tasks.push(adb.runtime().spawn(async move {
                use tokio::io::AsyncReadExt;
                let mut cid = [0u8; 4];
                if asock.read_exact(&mut cid).await.is_err() {
                    emit_status(
                        session_id,
                        AMIRROR_STATUS_AUDIO_UNSUPPORTED,
                        0,
                        "audio stream closed before codec header",
                    );
                    return;
                }
                let codec_id = u32::from_be_bytes(cid);
                let mut hdr = [0u8; 12];
                let mut pkt = Vec::<u8>::with_capacity(4096);
                match codec_id {
                    CODEC_ID_OPUS if audio_codec == AudioCodecKind::Opus => {
                        let Ok(mut decoder) = OpusRingDecoder::new(std::sync::Arc::clone(producer.ring())) else {
                            emit_status(
                                session_id,
                                AMIRROR_STATUS_AUDIO_UNSUPPORTED,
                                0,
                                "opus decoder initialization failed; continuing video-only",
                            );
                            return;
                        };
                        let mut opus_err_tracker = OpusDecodeErrorTracker::default();
                        while asock.read_exact(&mut hdr).await.is_ok() {
                            match amirror_proto::reconnect::parse_scrcpy_v5_video_header(hdr) {
                                amirror_proto::reconnect::ScrcpyV5VideoHeader::Packet {
                                    size,
                                    config,
                                    ..
                                } => {
                                    pkt.resize(size as usize, 0);
                                    if asock.read_exact(&mut pkt).await.is_err() {
                                        break;
                                    }
                                    if !config {
                                        match decoder.decode_packet_with(&pkt, |pcm| {
                                            producer.write_interleaved(pcm)
                                        }) {
                                            Ok(_) => opus_err_tracker.on_ok(),
                                            Err(err) => {
                                                if let Some((total, consecutive)) =
                                                    opus_err_tracker.on_error()
                                                {
                                                    let msg = format!(
                                                        "opus decode error ({total} total, {consecutive} consecutive): {err}"
                                                    );
                                                    eprintln!(
                                                        "[amirror-ffi] session {session_id}: {msg}"
                                                    );
                                                    emit_status(
                                                        session_id,
                                                        AMIRROR_STATUS_AUDIO_UNSUPPORTED,
                                                        0,
                                                        &msg,
                                                    );
                                                }
                                            }
                                        }
                                    }
                                }
                                amirror_proto::reconnect::ScrcpyV5VideoHeader::SessionMeta {
                                    ..
                                } => {}
                                amirror_proto::reconnect::ScrcpyV5VideoHeader::InvalidSize(_) => {
                                    break
                                }
                            }
                        }
                    }
                    CODEC_ID_RAW => {
                        while asock.read_exact(&mut hdr).await.is_ok() {
                            match amirror_proto::reconnect::parse_scrcpy_v5_video_header(hdr) {
                                amirror_proto::reconnect::ScrcpyV5VideoHeader::Packet {
                                    size,
                                    config,
                                    ..
                                } => {
                                    pkt.resize(size as usize, 0);
                                    if asock.read_exact(&mut pkt).await.is_err() {
                                        break;
                                    }
                                    if !config {
                                        let _ = push_raw_pcm_i16le_with(&pkt, |pcm| {
                                            producer.write_interleaved(pcm)
                                        });
                                    }
                                }
                                amirror_proto::reconnect::ScrcpyV5VideoHeader::SessionMeta {
                                    ..
                                } => {}
                                amirror_proto::reconnect::ScrcpyV5VideoHeader::InvalidSize(_) => {
                                    break
                                }
                            }
                        }
                    }
                    _ => {
                        emit_status(
                            session_id,
                            AMIRROR_STATUS_AUDIO_UNSUPPORTED,
                            0,
                            "audio stream disabled or unsupported codec",
                        );
                    }
                }
            }));
        }
    }

    if let (Some(ctrl_reader), Some(ctrl_writer_for_teardown)) = (ctrl_reader, writer) {
        let clip_for_ctrl = Arc::clone(&clip_sync);
        let ctrl_task = adb.runtime().spawn(async move {
            let mut saw_uhid_output = false;
            let exit = run_device_msg_reader(ctrl_reader, |msg| match msg {
                ScrcpyDeviceMessage::Clipboard(text) => {
                    // Stock scrcpy-server 5.0.1 wire packets carry no IS_SENSITIVE metadata;
                    // the Android clipboard companion reports lock/sensitive state via
                    // `amirror_session_set_clipboard_privacy`.
                    if handle_incoming_clipboard_with_meta(
                        &clip_for_ctrl,
                        &text,
                        &serial_for_clip,
                        &[],
                        None,
                        false,
                    ) {
                        emit_status(session_id, AMIRROR_STATUS_CLIPBOARD, 0, &text);
                    }
                }
                ScrcpyDeviceMessage::UhidOutput { .. } => {
                    saw_uhid_output = true;
                }
                ScrcpyDeviceMessage::AckClipboard { .. } => {}
            })
            .await;
            if !cancelled_for_ctrl.load(Ordering::Acquire)
                && !saw_uhid_output
                && decoded_for_ctrl.load(Ordering::Acquire) == 0
                && kb_for_ctrl.lock().map(|g| g.mode == KB_MODE_UHID).unwrap_or(false)
            {
                // Control socket dropped before any UHID output or decoded frame: run `/dev/uhid`
                // probe on a blocking worker broadcasting via `watch` so aborting `ctrl_task` on
                // early video EOF never kills or loses the in-flight probe result.
                let adb_p = cfg_for_ctrl.adb_path.clone();
                let port = cfg_for_ctrl.port;
                let serial = cfg_for_ctrl.serial.clone();
                let adb_c = Arc::clone(&adb_for_ctrl);
                let kb_c = Arc::clone(&kb_for_ctrl);
                let tx_c = uhid_probe_tx.clone();
                uhid_in_flight_for_ctrl.store(true, Ordering::Release);
                tokio::task::spawn_blocking(move || {
                    let r = probe_device_uhid(&adb_c, std::path::Path::new(&adb_p), port, &serial);
                    let _ = tx_c.send(Some(r));
                });
                let mut can_uhid = *uhid_rx_for_ctrl.borrow();
                if can_uhid.is_none() && uhid_rx_for_ctrl.changed().await.is_ok() {
                    can_uhid = *uhid_rx_for_ctrl.borrow();
                }
                if can_uhid == Some(Some(false))
                    && !uhid_handled_for_ctrl.swap(true, Ordering::AcqRel)
                {
                    let cache_key = hw_serial.as_deref().unwrap_or(&cfg_for_ctrl.serial);
                    let should_retry_sdk = record_runtime_uhid_failure(
                        if hw_serial.is_some() { Some(cache_key) } else { None },
                        &kb_c,
                    );
                    if should_retry_sdk {
                        uhid_fb_for_ctrl.store(true, Ordering::Release);
                    }
                    ctrl_writer_for_teardown.shutdown().await;
                }
            }
            if !matches!(exit, DeviceReaderExit::Eof) {
                emit_status(
                    session_id,
                    AMIRROR_STATUS_TEARDOWN_ERROR,
                    ERR_IO,
                    &format!("control_fail_closed:{exit:?}"),
                );
                ctrl_writer_for_teardown.shutdown().await;
            }
        });
        tasks.push(ctrl_task);
    }
    tasks
}

async fn await_uhid_probe_result(
    uhid_in_flight: &AtomicBool,
    uhid_rx: &mut tokio::sync::watch::Receiver<Option<Option<bool>>>,
    timeout: std::time::Duration,
) -> Option<Option<bool>> {
    if !uhid_in_flight.load(Ordering::Acquire) {
        return None;
    }
    let mut res = *uhid_rx.borrow();
    if res.is_none() && tokio::time::timeout(timeout, uhid_rx.changed()).await.is_ok() {
        res = *uhid_rx.borrow();
    }
    res
}

fn take_other_tasks(tasks: &mut Vec<JoinHandle<()>>) -> Vec<JoinHandle<()>> {
    let my_id = tokio::task::id();
    let mut others = Vec::new();
    for t in tasks.drain(..) {
        if t.id() != my_id {
            others.push(t);
        }
    }
    others
}

#[cfg(test)]
fn abort_other_tasks(tasks: &mut Vec<JoinHandle<()>>) {
    for t in take_other_tasks(tasks) {
        t.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opus_decode_error_tracker_throttles_without_spam() {
        let mut tracker = OpusDecodeErrorTracker::default();
        assert_eq!(tracker.on_error(), Some((1, 1)));
        for _ in 2..50 {
            assert_eq!(tracker.on_error(), None);
        }
        assert_eq!(tracker.on_error(), Some((50, 50)));
        tracker.on_ok();
        for _ in 51..100 {
            assert_eq!(tracker.on_error(), None);
        }
        assert_eq!(tracker.on_error(), Some((100, 50)));
    }

    #[test]
    fn early_video_eof_observes_uhid_probe_without_self_abort() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let observed = rt.block_on(async {
            let (tx, rx) = tokio::sync::watch::channel::<Option<Option<bool>>>(None);
            let in_flight = Arc::new(AtomicBool::new(true));
            let tasks: Arc<tokio::sync::Mutex<Vec<JoinHandle<()>>>> =
                Arc::new(tokio::sync::Mutex::new(Vec::new()));
            let sibling_aborted = Arc::new(AtomicBool::new(false));
            let sib_flag = Arc::clone(&sibling_aborted);
            let sib = tokio::spawn(async move {
                struct DropFlag(Arc<AtomicBool>);
                impl Drop for DropFlag {
                    fn drop(&mut self) {
                        self.0.store(true, Ordering::Release);
                    }
                }
                let _g = DropFlag(sib_flag);
                std::future::pending::<()>().await;
            });
            tasks.lock().await.push(sib);
            let tasks_c = Arc::clone(&tasks);
            let mut rx_v = rx;
            let in_flight_v = Arc::clone(&in_flight);
            let video = tokio::spawn(async move {
                let probe_sender = tokio::spawn(async move {
                    tokio::time::sleep(std::time::Duration::from_millis(30)).await;
                    let _ = tx.send(Some(Some(false)));
                });
                let res = await_uhid_probe_result(
                    &in_flight_v,
                    &mut rx_v,
                    std::time::Duration::from_secs(2),
                )
                .await;
                let mut list = tasks_c.lock().await;
                abort_other_tasks(&mut list);
                let _ = probe_sender.await;
                // Must still run after abort_other_tasks (never aborted itself).
                res
            });
            let r = video.await.expect("video task must not self-abort");
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
            (r, sibling_aborted.load(Ordering::Acquire))
        });
        assert_eq!(observed, (Some(Some(false)), true));
    }

    #[allow(clippy::too_many_arguments)]
    fn test_spawn_context(
        sid: u64,
        token: u64,
        adb: Arc<AdbClient>,
        video_sock: TcpStream,
        ctrl_reader: Option<ControlReaderHalf>,
        writer: Option<ControlWriterHandle>,
        cancelled: Arc<AtomicBool>,
        publish_rx: tokio::sync::oneshot::Receiver<()>,
        gate_entered: Arc<AtomicBool>,
    ) -> StreamSpawnContext {
        let cfg: SessionStartConfig = serde_json::from_str(
            r#"{"adb_path":"/usr/bin/true","serial":"TEST","server_jar_path":"/nope"}"#,
        )
        .expect("cfg");
        StreamSpawnContext {
            session_id: sid,
            token,
            adb,
            scid_guard: live_scids().register(0x414D_7700 + (sid as u32 & 0xFF)),
            video_sock,
            audio_sock: None,
            audio_codec: AudioCodecKind::Opus,
            ctrl_reader,
            writer,
            rec_arc: crate::media_recording::new_recording_slot(),
            stream_cache: Arc::new(Mutex::new(StreamCache::new(
                amirror_scrcpy::StreamCodec::H264,
                60,
            ))),
            keyboard_fsm: Arc::new(Mutex::new(KeyboardModeFsm::from_cached(
                amirror_proto::keyboard::UHID_CACHE_UNKNOWN,
            ))),
            clip_sync: Arc::new((
                Mutex::new(crate::media_input::ClipboardSyncState::default()),
                std::sync::Condvar::new(),
            )),
            decoded_frames: Arc::new(AtomicU64::new(0)),
            cancelled,
            hw_serial: None,
            remote_jar_path: String::new(),
            cfg,
            reconnect_attempts: 0,
            reconnect_started_at: Instant::now(),
            publish_rx,
            gate_entered: Some(gate_entered),
        }
    }

    #[test]
    fn video_task_waits_for_tasks_published_before_early_eof_teardown() {
        static SAW_DISCONNECTED: AtomicBool = AtomicBool::new(false);
        static SAW_NO_DATA: AtomicBool = AtomicBool::new(false);
        SAW_DISCONNECTED.store(false, Ordering::Release);
        SAW_NO_DATA.store(false, Ordering::Release);
        unsafe extern "C" fn cb(
            _sid: u64,
            ev: u32,
            _code: i32,
            _msg: *const u8,
            _len: usize,
            _ud: *mut core::ffi::c_void,
        ) {
            if ev == AMIRROR_STATUS_DISCONNECTED {
                SAW_DISCONNECTED.store(true, Ordering::Release);
            } else if ev == AMIRROR_STATUS_NO_DATA {
                SAW_NO_DATA.store(true, Ordering::Release);
            }
        }

        let sid = 881_001u64;
        crate::media_callbacks::amirror_set_status_callback(sid, Some(cb), std::ptr::null_mut());
        let rec = crate::media_recording::new_recording_slot();
        let cache = Arc::new(Mutex::new(StreamCache::new(
            amirror_scrcpy::StreamCodec::H264,
            60,
        )));
        crate::media::tests::insert_dummy_session_for_test(sid, Arc::clone(&rec), cache);
        let (token, adb) = {
            let m = crate::media::active_sessions().lock().unwrap();
            let s = m.get(&sid).expect("session inserted");
            (s.token, Arc::clone(&s.adb))
        };
        let _adb_keepalive = Arc::clone(&adb);
        let (video_sock, ctrl_reader, writer) = adb.runtime().block_on(async {
            let v_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let v_addr = v_listener.local_addr().unwrap();
            let v_client = TcpStream::connect(v_addr).await.unwrap();
            let (v_srv, _) = v_listener.accept().await.unwrap();
            drop(v_srv); // Immediate video EOF.

            let c_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let c_addr = c_listener.local_addr().unwrap();
            let c_client = TcpStream::connect(c_addr).await.unwrap();
            let (c_srv, _) = c_listener.accept().await.unwrap();
            drop(c_srv); // Immediate control disconnect.
            let (w, r) = amirror_scrcpy::split_control_stream(c_client);
            (v_client, r, w)
        });
        let cancelled = Arc::new(AtomicBool::new(false));
        let gate_entered = Arc::new(AtomicBool::new(false));
        let (publish_tx, publish_rx) = tokio::sync::oneshot::channel();
        let tasks = spawn_session_streams(test_spawn_context(
            sid,
            token,
            adb,
            video_sock,
            Some(ctrl_reader),
            Some(writer),
            cancelled,
            publish_rx,
            Arc::clone(&gate_entered),
        ));

        // Wait deterministically until video_task has actually been polled and reached the gate.
        let gate_deadline = Instant::now() + std::time::Duration::from_secs(2);
        while !gate_entered.load(Ordering::Acquire) && Instant::now() < gate_deadline {
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        assert!(
            gate_entered.load(Ordering::Acquire),
            "video_task must be polled and reach the publication gate"
        );
        std::thread::sleep(std::time::Duration::from_millis(40));
        assert!(
            crate::media::active_sessions().lock().unwrap().contains_key(&sid),
            "video_task must not remove session before task handles are published"
        );
        assert!(!SAW_NO_DATA.load(Ordering::Acquire));
        assert!(!SAW_DISCONNECTED.load(Ordering::Acquire));

        assert!(crate::media::publish_session_tasks(sid, token, tasks, publish_tx));

        // After publishing, video_task completes EOF teardown cleanly without being aborted.
        let deadline = Instant::now() + std::time::Duration::from_secs(5);
        while !SAW_DISCONNECTED.load(Ordering::Acquire) && Instant::now() < deadline {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        assert!(
            SAW_DISCONNECTED.load(Ordering::Acquire),
            "expected video_task to complete teardown and emit DISCONNECTED without self-abort"
        );
        assert!(!crate::media::active_sessions().lock().unwrap().contains_key(&sid));
        let _ = crate::media_callbacks::amirror_set_status_callback(sid, None, std::ptr::null_mut());
        crate::media::tests::remove_dummy_session_for_test(sid);
    }

    #[test]
    fn orphan_session_before_publish_never_runs_video_teardown() {
        static SAW_NO_DATA: AtomicBool = AtomicBool::new(false);
        static SAW_DISCONNECTED: AtomicBool = AtomicBool::new(false);
        SAW_NO_DATA.store(false, Ordering::Release);
        SAW_DISCONNECTED.store(false, Ordering::Release);
        unsafe extern "C" fn cb(
            _sid: u64,
            ev: u32,
            _code: i32,
            _msg: *const u8,
            _len: usize,
            _ud: *mut core::ffi::c_void,
        ) {
            if ev == AMIRROR_STATUS_NO_DATA {
                SAW_NO_DATA.store(true, Ordering::Release);
            } else if ev == AMIRROR_STATUS_DISCONNECTED {
                SAW_DISCONNECTED.store(true, Ordering::Release);
            }
        }

        let sid = 881_002u64;
        crate::media_callbacks::amirror_set_status_callback(sid, Some(cb), std::ptr::null_mut());
        let rec = crate::media_recording::new_recording_slot();
        let cache = Arc::new(Mutex::new(StreamCache::new(
            amirror_scrcpy::StreamCodec::H264,
            60,
        )));
        crate::media::tests::insert_dummy_session_for_test(sid, Arc::clone(&rec), Arc::clone(&cache));
        let (stale_token, adb) = {
            let mut m = crate::media::active_sessions().lock().unwrap();
            let s = m.remove(&sid).expect("remove stale session");
            (s.token, Arc::clone(&s.adb))
        };
        // Keep the Tokio runtime alive throughout the entire test so video_task genuinely runs.
        let _adb_keepalive = Arc::clone(&adb);
        let video_sock = adb.runtime().block_on(async {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let sock = TcpStream::connect(addr).await.unwrap();
            let (srv, _) = listener.accept().await.unwrap();
            drop(srv);
            sock
        });
        let gate_entered = Arc::new(AtomicBool::new(false));
        let (publish_tx, publish_rx) = tokio::sync::oneshot::channel();
        let tasks = spawn_session_streams(test_spawn_context(
            sid,
            stale_token,
            adb,
            video_sock,
            None,
            None,
            Arc::new(AtomicBool::new(false)),
            publish_rx,
            Arc::clone(&gate_entered),
        ));
        let gate_deadline = Instant::now() + std::time::Duration::from_secs(2);
        while !gate_entered.load(Ordering::Acquire) && Instant::now() < gate_deadline {
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
        assert!(gate_entered.load(Ordering::Acquire), "video_task must reach gate");
        assert!(!crate::media::publish_session_tasks(
            sid,
            stale_token,
            tasks,
            publish_tx
        ));

        // Insert a replacement session and confirm the dropped orphan gate never runs video reader
        // (NO_DATA fires before the token check, so absence of NO_DATA proves the gate blocked it).
        crate::media::tests::insert_dummy_session_for_test(sid, rec, cache);
        std::thread::sleep(std::time::Duration::from_millis(50));
        assert!(!SAW_NO_DATA.load(Ordering::Acquire));
        assert!(!SAW_DISCONNECTED.load(Ordering::Acquire));
        assert!(crate::media::active_sessions().lock().unwrap().contains_key(&sid));
        let _ = crate::media_callbacks::amirror_set_status_callback(sid, None, std::ptr::null_mut());
        crate::media::tests::remove_dummy_session_for_test(sid);
    }
}

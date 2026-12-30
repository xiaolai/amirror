//! Async `scrcpy-server` 5.0.1 video, audio, and control reader tasks.

use crate::media::{
    active_sessions, remove_reverse_tunnel, spawn_reconnect_loop, ReconnectContext,
    SessionStartConfig, AMIRROR_STATUS_AUDIO_UNSUPPORTED, AMIRROR_STATUS_CLIPBOARD,
    AMIRROR_STATUS_DISCONNECTED, AMIRROR_STATUS_NO_DATA, AMIRROR_STATUS_RECORDING_CORRUPT,
    AMIRROR_STATUS_TEARDOWN_ERROR, AMIRROR_STATUS_UNDECODABLE, ERR_IO, FIRST_FRAME_TIMEOUT,
};
use crate::media_callbacks::{clear_rt_audio_ring, emit_status, emit_video_frame, rt_audio_ring_for_session};
use crate::media_input::ClipboardSync;
use crate::media_recording::{finalize_recording_arc, finalize_recording_owned, RecordingSlot, StreamCache};
use amirror_adb::AdbClient;
use amirror_proto::scrcpy_msg::ScrcpyDeviceMessage;
use amirror_scrcpy::{
    push_raw_pcm_i16le, run_device_msg_reader, run_video_reader_with_watchdog, AudioCodecKind,
    ControlWriterHandle, DeviceReaderExit, LiveScidGuard, OpusRingDecoder, RecordingEvent,
    RecordingSink, VideoReaderExit, CODEC_ID_OPUS, CODEC_ID_RAW, VIDEO_FLAG_CONFIG,
    VIDEO_FLAG_KEYFRAME,
};
use std::fs::File;
use std::io::BufWriter;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;
use tokio::net::tcp::OwnedReadHalf;
use tokio::net::TcpStream;
use tokio::task::JoinHandle;

pub(crate) struct StreamSpawnContext {
    pub(crate) session_id: u64,
    pub(crate) token: u64,
    pub(crate) adb: Arc<AdbClient>,
    pub(crate) scid_guard: LiveScidGuard,
    pub(crate) video_sock: TcpStream,
    pub(crate) audio_sock: Option<TcpStream>,
    pub(crate) audio_codec: AudioCodecKind,
    pub(crate) ctrl_reader: OwnedReadHalf,
    pub(crate) writer: ControlWriterHandle,
    pub(crate) rec_arc: RecordingSlot,
    pub(crate) stream_cache: Arc<Mutex<StreamCache>>,
    pub(crate) clip_sync: ClipboardSync,
    pub(crate) decoded_frames: Arc<AtomicU64>,
    pub(crate) cancelled: Arc<AtomicBool>,
    pub(crate) cfg: SessionStartConfig,
    pub(crate) reconnect_attempts: u64,
    pub(crate) reconnect_started_at: Instant,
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
        clip_sync,
        decoded_frames,
        cancelled,
        cfg,
        reconnect_attempts,
        reconnect_started_at,
    } = ctx;
    let rec_for_video = Arc::clone(&rec_arc);
    let cache_for_video = Arc::clone(&stream_cache);
    let decoded_for_video = Arc::clone(&decoded_frames);
    let cancelled_for_video = Arc::clone(&cancelled);
    let cfg_for_video = cfg;
    let mut tasks = Vec::new();
    let video_task = adb.runtime().spawn(async move {
        let _guard = scid_guard;
        let exit = run_video_reader_with_watchdog(
            session_id,
            video_sock,
            decoded_for_video.clone(),
            Some(FIRST_FRAME_TIMEOUT),
            |meta, data| {
                let is_config = (meta.flags & VIDEO_FLAG_CONFIG) != 0;
                let is_key = (meta.flags & VIDEO_FLAG_KEYFRAME) != 0;
                if let Ok(mut c) = cache_for_video.lock() {
                    c.codec = meta.codec;
                    if meta.width > 0 {
                        c.width = meta.width;
                    }
                    if meta.height > 0 {
                        c.height = meta.height;
                    }
                    if is_config {
                        c.last_config = Some(data.to_vec());
                    } else {
                        c.last_pts_us = meta.pts_us;
                    }
                }
                let mut finish_reconfigured: Option<(PathBuf, RecordingSink<BufWriter<File>>)> =
                    None;
                let mut write_failed = false;
                if let Ok(mut g) = rec_for_video.lock() {
                    if let Some((_, sink)) = g.as_mut() {
                        match sink.push_packet_ext(meta.codec, data, meta.pts_us, is_config, is_key)
                        {
                            Ok(RecordingEvent::Continue) => {}
                            Ok(RecordingEvent::ConfigChanged) => {
                                finish_reconfigured = g.take();
                            }
                            Err(_) => {
                                write_failed = true;
                            }
                        }
                    }
                }
                if let Some((path, mut sink)) = finish_reconfigured {
                    let _ = finalize_recording_owned(
                        path,
                        &mut sink,
                        session_id,
                        " (stopped on config change)",
                    );
                }
                if write_failed {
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

        // Remove & clean up ONLY if this task still owns the active session token.
        let taken = active_sessions().lock().ok().and_then(|mut m| {
            if m.get(&session_id).map(|s| s.token) == Some(token) {
                m.remove(&session_id)
            } else {
                None
            }
        });
        if let Some(mut sess) = taken {
            let had_decoded = decoded_for_video.load(Ordering::Acquire) > 0;
            let _ = sess.writer.shutdown().await;
            for t in sess.tasks.drain(..) {
                t.abort();
            }
            let adb_c = Arc::clone(&sess.adb);
            let bg_id = sess.bg_id;
            let rec_c = Arc::clone(&sess.recording);
            let ap = sess.adb_path.clone();
            let port = sess.port;
            let serial = sess.serial.clone();
            let scid = sess.scid;
            std::thread::spawn(move || {
                adb_c.stop_background_blocking(bg_id);
                let _ = finalize_recording_arc(&rec_c, session_id, "");
                remove_reverse_tunnel(&adb_c, &ap, port, &serial, scid);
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
                    had_decoded_frame: had_decoded,
                    initial_attempts: reconnect_attempts,
                    initial_started_at: reconnect_started_at,
                    uhid_fallback: false,
                });
            });
        }
    });
    tasks.push(video_task);

    if let Some(mut asock) = audio_sock {
        let ring_opt = rt_audio_ring_for_session(session_id);
        if let Some(ring) = ring_opt {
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
                        let Ok(mut decoder) = OpusRingDecoder::new(ring) else {
                            emit_status(
                                session_id,
                                AMIRROR_STATUS_AUDIO_UNSUPPORTED,
                                0,
                                "opus decoder initialization failed; continuing video-only",
                            );
                            return;
                        };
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
                                        let _ = decoder.decode_packet(&pkt);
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
                                        let _ = push_raw_pcm_i16le(&ring, &pkt);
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

    let ctrl_writer_for_teardown = writer.clone();
    let clip_for_ctrl = Arc::clone(&clip_sync);
    let ctrl_task = adb.runtime().spawn(async move {
        let exit = run_device_msg_reader(ctrl_reader, |msg| {
            if let ScrcpyDeviceMessage::Clipboard(text) = msg {
                let (mu, cv) = &*clip_for_ctrl;
                if let Ok(mut g) = mu.lock() {
                    g.0 = g.0.wrapping_add(1);
                    g.1 = Some(text.clone());
                    cv.notify_all();
                }
                emit_status(session_id, AMIRROR_STATUS_CLIPBOARD, 0, &text);
            }
        })
        .await;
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
    tasks
}

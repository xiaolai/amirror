//! Streaming fMP4 recording cache, finalization, and `amirror_session_*_recording` C-ABI.

use crate::media::{
    active_sessions, ERR_INVALID_ARG, ERR_IO, ERR_NOT_FOUND, ERR_NULL_PTR, ERR_PANIC,
    ERR_RESOURCE_EXHAUSTED, OK, AMIRROR_STATUS_RECORDING_CORRUPT,
    AMIRROR_STATUS_RECORDING_PARTIAL, AMIRROR_STATUS_RECORDING_SAVED,
};
use crate::media_callbacks::emit_status;
use amirror_proto::scrcpy_msg::encode_reset_video;
use amirror_scrcpy::{RecordingEvent, RecordingSink, StreamCodec, VideoFrameMeta, VIDEO_FLAG_CONFIG, VIDEO_FLAG_KEYFRAME};
use std::fs::File;
use std::io::BufWriter;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

static NEXT_REC_TMP: AtomicU64 = AtomicU64::new(1);
static NEXT_RECORDING_ID: AtomicU64 = AtomicU64::new(1);

fn next_recording_id() -> u64 {
    NEXT_RECORDING_ID.fetch_add(1, Ordering::Relaxed)
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct RecordingStatusSnapshot {
    pub(crate) found: bool,
    pub(crate) active: bool,
    pub(crate) recording_id: u64,
    pub(crate) last_finalized_id: u64,
    pub(crate) last_event: Option<u32>,
    pub(crate) last_message: Option<String>,
}

pub(crate) fn recording_status_snapshot(session_id: u64) -> RecordingStatusSnapshot {
    let rec_arc = active_sessions()
        .lock()
        .ok()
        .and_then(|m| m.get(&session_id).map(|s| Arc::clone(&s.recording)));
    let Some(rec_arc) = rec_arc else {
        return RecordingStatusSnapshot::default();
    };
    let Ok(g) = rec_arc.lock() else {
        return RecordingStatusSnapshot::default();
    };
    let (active, recording_id) = match g.entry.as_ref() {
        Some(RecordingEntry::Pending { recording_id, .. })
        | Some(RecordingEntry::Active { recording_id, .. }) => (true, *recording_id),
        None => (false, 0),
    };
    RecordingStatusSnapshot {
        found: true,
        active,
        recording_id,
        last_finalized_id: g.last_finalized_id,
        last_event: g.last_event,
        last_message: g.last_message.clone(),
    }
}

pub(crate) fn record_finalized_status(
    rec_arc: &RecordingSlot,
    recording_id: u64,
    event: u32,
    message: &str,
) {
    if let Ok(mut g) = rec_arc.lock() {
        if recording_id >= g.last_finalized_id {
            g.last_finalized_id = recording_id;
            g.last_event = Some(event);
            g.last_message = Some(message.to_string());
        }
    }
}

fn temp_recording_path(dest: &Path) -> PathBuf {
    let fname = dest
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("recording.mp4");
    let seq = NEXT_REC_TMP.fetch_add(1, Ordering::Relaxed);
    dest.with_file_name(format!("{fname}.amirror-tmp-{}-{seq}", std::process::id()))
}

pub(crate) const MAX_GOP_CACHE_PACKETS: usize = 120;
pub(crate) const MAX_GOP_CACHE_BYTES: usize = 8 * 1024 * 1024;

#[derive(Clone, Debug)]
pub(crate) struct StreamCache {
    pub(crate) codec: StreamCodec,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) fps: u32,
    pub(crate) last_config: Option<Vec<u8>>,
    pub(crate) config_gen: u64,
    pub(crate) gop_packets: Vec<(Vec<u8>, u64, bool)>,
    pub(crate) gop_bytes: usize,
    pub(crate) gop_complete: bool,
    pub(crate) gop_config_gen: u64,
    pub(crate) last_pts_us: u64,
}

impl StreamCache {
    pub(crate) fn new(codec: StreamCodec, fps: u32) -> Self {
        Self {
            codec,
            width: 0,
            height: 0,
            fps: fps.max(1),
            last_config: None,
            config_gen: 0,
            gop_packets: Vec::new(),
            gop_bytes: 0,
            gop_complete: false,
            gop_config_gen: 0,
            last_pts_us: 0,
        }
    }

    pub(crate) fn clear_gop(&mut self) {
        self.gop_packets.clear();
        self.gop_bytes = 0;
        self.gop_complete = false;
    }

    pub(crate) fn record_config(&mut self, data: &[u8]) {
        self.config_gen = self.config_gen.wrapping_add(1);
        self.last_config = Some(data.to_vec());
        self.clear_gop();
    }

    pub(crate) fn record_frame(&mut self, data: &[u8], pts_us: u64, is_key: bool) {
        self.last_pts_us = pts_us;
        if self.last_config.is_none() {
            return;
        }
        if is_key {
            self.clear_gop();
            if data.len() <= MAX_GOP_CACHE_BYTES {
                self.gop_packets.push((data.to_vec(), pts_us, true));
                self.gop_bytes = data.len();
                self.gop_complete = true;
                self.gop_config_gen = self.config_gen;
            }
            return;
        }
        if self.gop_complete && self.gop_config_gen == self.config_gen {
            let next_bytes = self.gop_bytes.saturating_add(data.len());
            if self.gop_packets.len() < MAX_GOP_CACHE_PACKETS && next_bytes <= MAX_GOP_CACHE_BYTES {
                self.gop_packets.push((data.to_vec(), pts_us, false));
                self.gop_bytes = next_bytes;
            } else {
                // Drop incomplete GOP rather than risking orphan delta frames.
                self.clear_gop();
            }
        }
    }
}

pub(crate) enum RecordingEntry {
    Pending {
        recording_id: u64,
        path: PathBuf,
    },
    Active {
        recording_id: u64,
        path: PathBuf,
        temp_path: PathBuf,
        sink: Box<RecordingSink<BufWriter<File>>>,
    },
}

#[derive(Default)]
pub(crate) struct RecordingSlotState {
    pub(crate) closed: bool,
    pub(crate) entry: Option<RecordingEntry>,
    pub(crate) last_finalized_id: u64,
    pub(crate) last_event: Option<u32>,
    pub(crate) last_message: Option<String>,
}

pub(crate) type RecordingSlot = Arc<Mutex<RecordingSlotState>>;

pub(crate) fn new_recording_slot() -> RecordingSlot {
    Arc::new(Mutex::new(RecordingSlotState::default()))
}

pub(crate) fn activate_pending_recording(
    dest_path: PathBuf,
    cache: &StreamCache,
    seed_cached_config: bool,
) -> Result<(PathBuf, RecordingSink<BufWriter<File>>), String> {
    let w = cache.width.min(u16::MAX as u32) as u16;
    let h = cache.height.min(u16::MAX as u32) as u16;
    let tmp = temp_recording_path(&dest_path);
    let file = File::create(&tmp).map_err(|e| e.to_string())?;
    let mut sink = RecordingSink::new(cache.codec, w, h, cache.fps, BufWriter::new(file));
    if seed_cached_config {
        if let Some(cfg_bytes) = cache.last_config.as_deref() {
            if let Err(e) = sink.seed_config(cache.codec, cfg_bytes) {
                let _ = std::fs::remove_file(&tmp);
                return Err(e.to_string());
            }
            if cache.gop_complete && cache.gop_config_gen == cache.config_gen {
                sink.seed_fallback_gop(&cache.gop_packets);
            }
        }
    }
    Ok((tmp, sink))
}

pub(crate) fn finalize_recording_arc(
    rec_arc: &RecordingSlot,
    session_id: u64,
    suffix: &str,
    mark_closed: bool,
) -> i32 {
    let taken = rec_arc.lock().ok().and_then(|mut g| {
        if mark_closed {
            g.closed = true;
        }
        g.entry.take()
    });
    match taken {
        None => OK,
        Some(RecordingEntry::Pending { recording_id, .. }) => {
            let msg = "recording ended before video dimensions were known";
            record_finalized_status(rec_arc, recording_id, AMIRROR_STATUS_RECORDING_CORRUPT, msg);
            emit_status(session_id, AMIRROR_STATUS_RECORDING_CORRUPT, ERR_IO, msg);
            ERR_IO
        }
        Some(RecordingEntry::Active {
            recording_id,
            path,
            temp_path,
            mut sink,
        }) => {
            finalize_recording_inner(
                path,
                temp_path,
                &mut sink,
                session_id,
                suffix,
                Some((rec_arc, recording_id)),
            )
            .0
        }
    }
}

#[cfg(test)]
pub(crate) fn finalize_recording_owned(
    dest_path: PathBuf,
    temp_path: PathBuf,
    sink: &mut RecordingSink<BufWriter<File>>,
    session_id: u64,
    suffix: &str,
) -> i32 {
    finalize_recording_inner(dest_path, temp_path, sink, session_id, suffix, None).0
}

pub(crate) fn finalize_recording_owned_tracked(
    rec_arc: &RecordingSlot,
    recording_id: u64,
    dest_path: PathBuf,
    temp_path: PathBuf,
    sink: &mut RecordingSink<BufWriter<File>>,
    session_id: u64,
    suffix: &str,
) -> i32 {
    finalize_recording_inner(
        dest_path,
        temp_path,
        sink,
        session_id,
        suffix,
        Some((rec_arc, recording_id)),
    )
    .0
}

fn finalize_recording_inner(
    dest_path: PathBuf,
    temp_path: PathBuf,
    sink: &mut RecordingSink<BufWriter<File>>,
    session_id: u64,
    suffix: &str,
    track: Option<(&RecordingSlot, u64)>,
) -> (i32, u32, String) {
    let fail = |msg: &str| {
        let _ = std::fs::remove_file(&temp_path);
        if let Some((rec_arc, recording_id)) = track {
            record_finalized_status(rec_arc, recording_id, AMIRROR_STATUS_RECORDING_CORRUPT, msg);
        }
        emit_status(session_id, AMIRROR_STATUS_RECORDING_CORRUPT, ERR_IO, msg);
        (ERR_IO, AMIRROR_STATUS_RECORDING_CORRUPT, msg.to_string())
    };
    let finish_res = sink.finish();
    let finish_err = finish_res.as_ref().err().map(|e| e.to_string());
    let had_err = sink.had_io_error() || finish_res.is_err();
    // Always inspect temp_path even after a write error so already-flushed fragments can be
    // recovered as PARTIAL_RECOVERABLE (never overwriting dest_path if corrupt/empty).
    let mut file = match File::open(&temp_path) {
        Ok(f) => f,
        Err(e) => return fail(&finish_err.unwrap_or_else(|| e.to_string())),
    };
    let mut label = format!("{}{suffix}", dest_path.to_string_lossy());
    let rep = match amirror_proto::mp4::verify_mp4_reader(&mut file) {
        Ok(r) => r,
        Err(e) => return fail(&finish_err.unwrap_or_else(|| e.to_string())),
    };
    let (ev, code) = match rep.class {
        amirror_proto::mp4::RecordingClass::Complete
            if !had_err && sink.live_sample_count() > 0 =>
        {
            (AMIRROR_STATUS_RECORDING_SAVED, 0)
        }
        amirror_proto::mp4::RecordingClass::Complete if !had_err => {
            if !suffix.contains("no new frames") {
                label.push_str(" (no new frames captured)");
            }
            (AMIRROR_STATUS_RECORDING_PARTIAL, 1)
        }
        amirror_proto::mp4::RecordingClass::PartialRecoverable
        | amirror_proto::mp4::RecordingClass::Complete => {
            (AMIRROR_STATUS_RECORDING_PARTIAL, 1)
        }
        amirror_proto::mp4::RecordingClass::Empty => {
            return fail(&finish_err.unwrap_or_else(|| "empty recording".into()));
        }
        _ => return fail(&finish_err.unwrap_or(label)),
    };
    if let Err(e) = std::fs::rename(&temp_path, &dest_path) {
        return fail(&e.to_string());
    }
    // Publish finalized status BEFORE emitting callback so observers querying
    // `recording_status` inside the callback see the committed snapshot.
    if let Some((rec_arc, recording_id)) = track {
        record_finalized_status(rec_arc, recording_id, ev, &label);
    }
    emit_status(session_id, ev, code, &label);
    (OK, ev, label)
}

/// Updates the GOP cache and active recording slot under the global lock order
/// `recording` -> `stream_cache` so mid-session `amirror_session_start_recording` can
/// never miss or duplicate packets straddling the snapshot/activation handoff.
pub(crate) struct ReconfiguredRecording {
    pub(crate) recording_id: u64,
    pub(crate) path: PathBuf,
    pub(crate) temp_path: PathBuf,
    pub(crate) sink: RecordingSink<BufWriter<File>>,
    pub(crate) suffix: &'static str,
}

pub(crate) struct VideoPacketLockedOutcome {
    pub(crate) finish_reconfigured: Option<ReconfiguredRecording>,
    pub(crate) failed_recording_id: Option<u64>,
    pub(crate) write_failed: bool,
}

pub(crate) fn update_cache_and_recording_locked(
    rec_arc: &RecordingSlot,
    cache_arc: &Arc<Mutex<StreamCache>>,
    meta: &VideoFrameMeta,
    data: &[u8],
) -> VideoPacketLockedOutcome {
    let is_config = (meta.flags & VIDEO_FLAG_CONFIG) != 0;
    let is_key = (meta.flags & VIDEO_FLAG_KEYFRAME) != 0;
    let mut outcome = VideoPacketLockedOutcome {
        finish_reconfigured: None,
        failed_recording_id: None,
        write_failed: false,
    };
    if let Ok(mut g) = rec_arc.lock() {
        let need_snap = matches!(g.entry.as_ref(), Some(RecordingEntry::Pending { .. }));
        let cache_snap = cache_arc.lock().ok().and_then(|mut c| {
            c.codec = meta.codec;
            if meta.width > 0 {
                c.width = meta.width;
            }
            if meta.height > 0 {
                c.height = meta.height;
            }
            if is_config {
                c.record_config(data);
            } else {
                c.record_frame(data, meta.pts_us, is_key);
            }
            need_snap.then(|| c.clone())
        });
        if let Some(RecordingEntry::Pending { recording_id, path }) = g.entry.as_ref() {
            let rec_id = *recording_id;
            if let Some(ref snap) = cache_snap {
                if snap.width > 0 && snap.height > 0 {
                    let p = path.clone();
                    match activate_pending_recording(p.clone(), snap, !is_config) {
                        Ok((temp_path, sink)) => {
                            g.entry = Some(RecordingEntry::Active {
                                recording_id: rec_id,
                                path: p,
                                temp_path,
                                sink: Box::new(sink),
                            });
                        }
                        Err(_) => {
                            g.entry = None;
                            outcome.failed_recording_id = Some(rec_id);
                            outcome.write_failed = true;
                        }
                    }
                }
            }
        }
        if let Some(RecordingEntry::Active { sink, .. }) = g.entry.as_mut() {
            match sink.push_packet_ext(meta.codec, data, meta.pts_us, is_config, is_key) {
                Ok(RecordingEvent::Continue) => {}
                Ok(RecordingEvent::ConfigChanged) => {
                    if let Some(RecordingEntry::Active {
                        recording_id,
                        path,
                        temp_path,
                        sink,
                    }) = g.entry.take()
                    {
                        outcome.finish_reconfigured = Some(ReconfiguredRecording {
                            recording_id,
                            path,
                            temp_path,
                            sink: *sink,
                            suffix: " (stopped on config change)",
                        });
                    }
                }
                Err(_) => {
                    if let Some(RecordingEntry::Active {
                        recording_id,
                        path,
                        temp_path,
                        sink,
                    }) = g.entry.take()
                    {
                        outcome.finish_reconfigured = Some(ReconfiguredRecording {
                            recording_id,
                            path,
                            temp_path,
                            sink: *sink,
                            suffix: " (stopped on write error)",
                        });
                    } else {
                        outcome.write_failed = true;
                    }
                }
            }
        }
    }
    outcome
}

/// Starts streaming fMP4 recording to the UTF-8 path at `(path_utf8, path_len)`.
/// Enforces global lock order `recording` -> `stream_cache` so the GOP snapshot and
/// slot activation execute atomically relative to the video reader callback.
///
/// # Safety
/// `path_utf8` must be valid for reading `path_len` bytes when `path_len > 0`.
#[no_mangle]
pub unsafe extern "C" fn amirror_session_start_recording(
    session_id: u64,
    path_utf8: *const u8,
    path_len: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if path_utf8.is_null() || path_len == 0 {
            return ERR_NULL_PTR;
        }
        let Ok(path_str) = std::str::from_utf8(std::slice::from_raw_parts(path_utf8, path_len))
        else {
            return ERR_INVALID_ARG;
        };
        let session_refs = active_sessions().lock().ok().and_then(|m| {
            m.get(&session_id).map(|s| {
                (
                    s.token,
                    Arc::clone(&s.recording),
                    Arc::clone(&s.stream_cache),
                    s.writer.clone(),
                )
            })
        });
        let Some((token, rec_arc, cache_arc, writer_opt)) = session_refs else {
            return ERR_NOT_FOUND;
        };
        let path = PathBuf::from(path_str);
        let activated_mid_stream = {
            let Ok(mut state) = rec_arc.lock() else {
                return ERR_PANIC;
            };
            if state.closed || !crate::media::is_token_live(session_id, token) {
                return ERR_NOT_FOUND;
            }
            if state.entry.is_some() {
                return ERR_RESOURCE_EXHAUSTED;
            }
            let Some(cache) = cache_arc.lock().ok().map(|g| g.clone()) else {
                return ERR_PANIC;
            };
            let recording_id = next_recording_id();
            if cache.width == 0 || cache.height == 0 {
                state.entry = Some(RecordingEntry::Pending { recording_id, path });
                false
            } else {
                let (temp_path, sink) = match activate_pending_recording(path.clone(), &cache, true)
                {
                    Ok(pair) => pair,
                    Err(_) => return ERR_IO,
                };
                state.entry = Some(RecordingEntry::Active {
                    recording_id,
                    path,
                    temp_path,
                    sink: Box::new(sink),
                });
                true
            }
        };
        // Ask scrcpy-server 5.0.1 for an immediate fresh IDR on mid-stream start so live
        // multi-frame recordings begin cleanly without starving on static screens.
        if activated_mid_stream {
            if let Some(writer) = writer_opt {
                let _ = writer.try_send(encode_reset_video().to_vec());
            }
        }
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_session_stop_recording(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let rec_arc = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| Arc::clone(&s.recording)));
        let Some(rec_arc) = rec_arc else {
            return ERR_NOT_FOUND;
        };
        finalize_recording_arc(&rec_arc, session_id, "", false)
    }))
    .unwrap_or(ERR_PANIC)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn start_recording_missing_occupied_unknown_dims_and_closed_preserve_files() {
        let base = std::env::temp_dir().join(format!("amirror-rec-guard-{}", std::process::id()));
        std::fs::write(&base, b"keep-existing-bytes").expect("seed");
        let path_bytes = base.to_string_lossy().into_owned().into_bytes();

        // 1. Missing session -> ERR_NOT_FOUND, file untouched.
        let rc_missing = unsafe {
            amirror_session_start_recording(999_999_991, path_bytes.as_ptr(), path_bytes.len())
        };
        assert_eq!(rc_missing, ERR_NOT_FOUND);
        assert_eq!(std::fs::read(&base).expect("read"), b"keep-existing-bytes");

        // 2. Active session with unknown dims -> Pending (OK), existing file untouched.
        let sid = 999_999_993u64;
        let rec_slot = new_recording_slot();
        let cache = Arc::new(Mutex::new(StreamCache::new(StreamCodec::H264, 60)));
        crate::media::tests::insert_dummy_session_for_test(sid, Arc::clone(&rec_slot), Arc::clone(&cache));

        let rc_pending = unsafe {
            amirror_session_start_recording(sid, path_bytes.as_ptr(), path_bytes.len())
        };
        assert_eq!(rc_pending, OK);
        assert_eq!(std::fs::read(&base).expect("read"), b"keep-existing-bytes");

        // 3. Occupied slot -> ERR_RESOURCE_EXHAUSTED, existing file untouched.
        let second = std::env::temp_dir().join(format!("amirror-rec-second-{}", std::process::id()));
        std::fs::write(&second, b"second-untouched").expect("seed2");
        let second_bytes = second.to_string_lossy().into_owned().into_bytes();
        let rc_busy = unsafe {
            amirror_session_start_recording(sid, second_bytes.as_ptr(), second_bytes.len())
        };
        assert_eq!(rc_busy, ERR_RESOURCE_EXHAUSTED);
        assert_eq!(std::fs::read(&second).expect("read2"), b"second-untouched");

        // 4. Finalize (marks closed) -> subsequent start with known dims returns ERR_NOT_FOUND, untouched!
        assert_eq!(finalize_recording_arc(&rec_slot, sid, "", true), ERR_IO);
        if let Ok(mut c) = cache.lock() {
            c.width = 1280;
            c.height = 720;
        }
        let rc_closed = unsafe {
            amirror_session_start_recording(sid, second_bytes.as_ptr(), second_bytes.len())
        };
        assert_eq!(rc_closed, ERR_NOT_FOUND);
        assert_eq!(std::fs::read(&second).expect("read2"), b"second-untouched");

        crate::media::tests::remove_dummy_session_for_test(sid);
        let _ = std::fs::remove_file(&base);
        let _ = std::fs::remove_file(&second);
    }

    #[test]
    fn finalize_recording_reports_corrupt_on_io_error_never_saved() {
        struct FailWriter;
        impl std::io::Write for FailWriter {
            fn write(&mut self, _buf: &[u8]) -> std::io::Result<usize> {
                Err(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "disk full",
                ))
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Err(std::io::Error::new(
                    std::io::ErrorKind::BrokenPipe,
                    "disk full",
                ))
            }
        }
        let mut sink = RecordingSink::new(StreamCodec::H264, 1280, 720, 60, FailWriter);
        let sps_pps = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
        assert!(sink.seed_config(StreamCodec::H264, &sps_pps).is_err());
        assert!(sink.had_io_error());
        assert!(sink.finish().is_err());

    let dest = std::env::temp_dir().join(format!("amirror-rec-atomic-{}.mp4", std::process::id()));
    std::fs::write(&dest, b"original-movie").expect("seed dest");
    let tmp = temp_recording_path(&dest);
    let mut real_sink = RecordingSink::new(StreamCodec::H264, 1280, 720, 60, BufWriter::new(File::create(&tmp).expect("tmp")));
    real_sink.seed_config(StreamCodec::H264, &sps_pps).expect("seed");
    static LAST_EV: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    unsafe extern "C" fn cb(_: u64, ev: u32, _: i32, _: *const u8, _: usize, _: *mut core::ffi::c_void) { LAST_EV.store(ev, Ordering::Release); }
    let sid = 999_999_994u64;
    crate::media_callbacks::amirror_set_status_callback(sid, Some(cb), std::ptr::null_mut());
    assert_eq!(finalize_recording_owned(dest.clone(), tmp.clone(), &mut real_sink, sid, ""), ERR_IO);
    crate::media_callbacks::amirror_set_status_callback(sid, None, std::ptr::null_mut());
    assert_eq!(LAST_EV.load(Ordering::Acquire), AMIRROR_STATUS_RECORDING_CORRUPT);
    assert_eq!(std::fs::read(&dest).expect("dest kept"), b"original-movie");
    assert!(!tmp.exists());
    let _ = std::fs::remove_file(&dest);
    }

    #[test]
    fn mid_session_recording_triggers_reset_video_and_reports_partial_without_live_frames() {
        let rt = tokio::runtime::Runtime::new().expect("rt");
        let _g = rt.enter();
        let listener = rt
            .block_on(tokio::net::TcpListener::bind("127.0.0.1:0"))
            .expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = rt.spawn(async move {
            use tokio::io::AsyncReadExt;
            let (mut sock, _) = listener.accept().await.expect("accept");
            let mut b = [0u8; 1];
            sock.read_exact(&mut b).await.expect("TYPE_RESET_VIDEO");
            b[0]
        });

        let sid = 999_999_995u64;
        let rec_slot = new_recording_slot();
        let sps_pps = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
        let idr = [0, 0, 0, 1, 0x65, 0x88, 0x44];
        let mut sc = StreamCache::new(StreamCodec::H264, 30);
        sc.width = 1280;
        sc.height = 720;
        sc.record_config(&sps_pps);
        sc.record_frame(&idr, 100_000, true);
        let cache = Arc::new(Mutex::new(sc));
        crate::media::tests::insert_dummy_session_for_test_with_addr(
            sid,
            Arc::clone(&rec_slot),
            Arc::clone(&cache),
            addr,
        );

        let dest = std::env::temp_dir().join(format!("amirror-rec-mid-{}.mp4", std::process::id()));
        let _ = std::fs::remove_file(&dest);
        let dest_bytes = dest.to_string_lossy().into_owned().into_bytes();
        static LAST_MID_EV: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        unsafe extern "C" fn cb(_: u64, ev: u32, _: i32, _: *const u8, _: usize, _: *mut core::ffi::c_void) {
            LAST_MID_EV.store(ev, Ordering::Release);
        }
        crate::media_callbacks::amirror_set_status_callback(sid, Some(cb), std::ptr::null_mut());
        let rc_start = unsafe {
            amirror_session_start_recording(sid, dest_bytes.as_ptr(), dest_bytes.len())
        };
        assert_eq!(rc_start, OK);
        let opcode = rt
            .block_on(tokio::time::timeout(std::time::Duration::from_secs(2), server))
            .expect("timeout")
            .expect("server");
        assert_eq!(opcode, amirror_proto::scrcpy_msg::CTRL_TYPE_RESET_VIDEO);

        // Zero live frames arrived -> must honestly report RECORDING_PARTIAL (never SAVED).
        let rc_stop = amirror_session_stop_recording(sid);
        assert_eq!(rc_stop, OK);
        crate::media_callbacks::amirror_set_status_callback(sid, None, std::ptr::null_mut());
        assert_eq!(LAST_MID_EV.load(Ordering::Acquire), AMIRROR_STATUS_RECORDING_PARTIAL);
        let mut f = File::open(&dest).expect("partial fallback mp4");
        let rep = amirror_proto::mp4::verify_mp4_reader(&mut f).expect("verify");
        assert_eq!(rep.class, amirror_proto::mp4::RecordingClass::Complete);

        crate::media::tests::remove_dummy_session_for_test(sid);
        let _ = std::fs::remove_file(&dest);
    }

    #[test]
    fn camera_mid_gop_recording_captures_live_deltas_and_gop_overflow_fails_closed() {
        let sps_pps = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
        let idr = [0, 0, 0, 1, 0x65, 0x88, 0x01];
        let p1 = [0, 0, 0, 1, 0x41, 0x88, 0x02];
        let live_p2 = [0, 0, 0, 1, 0x41, 0x99, 0x03];
        let live_p3 = [0, 0, 0, 1, 0x41, 0x99, 0x04];

        let mut cache = StreamCache::new(StreamCodec::H264, 30);
        cache.width = 1280;
        cache.height = 720;
        cache.record_config(&sps_pps);
        cache.record_frame(&idr, 100_000, true);
        cache.record_frame(&p1, 133_333, false);
        assert!(cache.gop_complete);
        assert_eq!(cache.gop_packets.len(), 2);

        let dest = std::env::temp_dir().join(format!("amirror-rec-cam-gop-{}.mp4", std::process::id()));
        let (tmp, mut sink) = activate_pending_recording(dest.clone(), &cache, true).expect("activate");
        sink.push_packet(StreamCodec::H264, &live_p2, 166_667, false, false).expect("p2");
        sink.push_packet(StreamCodec::H264, &live_p3, 200_000, false, false).expect("p3");
        assert_eq!(sink.live_sample_count(), 2);

        static LAST_CAM_EV: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
        unsafe extern "C" fn cb(_: u64, ev: u32, _: i32, _: *const u8, _: usize, _: *mut core::ffi::c_void) {
            LAST_CAM_EV.store(ev, Ordering::Release);
        }
        let sid = 999_999_996u64;
        crate::media_callbacks::amirror_set_status_callback(sid, Some(cb), std::ptr::null_mut());
        assert_eq!(finalize_recording_owned(dest.clone(), tmp, &mut sink, sid, ""), OK);
        crate::media_callbacks::amirror_set_status_callback(sid, None, std::ptr::null_mut());
        assert_eq!(LAST_CAM_EV.load(Ordering::Acquire), AMIRROR_STATUS_RECORDING_SAVED);
        let bytes = std::fs::read(&dest).expect("saved bytes");
        assert!(bytes.windows(2).any(|w| w == [0x99, 0x03]));
        assert!(bytes.windows(2).any(|w| w == [0x99, 0x04]));
        let _ = std::fs::remove_file(&dest);

        // Overflow past MAX_GOP_CACHE_PACKETS must clear gop_complete so orphan P-frames are dropped.
        for i in 0..MAX_GOP_CACHE_PACKETS {
            cache.record_frame(&p1, 200_000 + (i as u64) * 16_000, false);
        }
        assert!(!cache.gop_complete);
        assert!(cache.gop_packets.is_empty());
    }

    #[test]
    fn interleaved_gop_cache_and_recording_activation_never_drops_or_duplicates_deltas() {
        let sps_pps = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
        let total_frames: u8 = 32;
        let sid = 999_999_997u64;

        let parse_mdat_samples = |bytes: &[u8]| -> Vec<Vec<u8>> {
            let mut out = Vec::new();
            let mut cur = 0usize;
            let mut last_moof = 0usize;
            let mut pending: Option<(i32, Vec<usize>)> = None;
            while cur + 8 <= bytes.len() {
                let sz = u32::from_be_bytes(bytes[cur..cur + 4].try_into().unwrap()) as usize;
                let ty = &bytes[cur + 4..cur + 8];
                let body = &bytes[cur + 8..cur + sz];
                if ty == b"moof" {
                    last_moof = cur;
                    let mut mcur = 0usize;
                    while mcur + 8 <= body.len() {
                        let msz = u32::from_be_bytes(body[mcur..mcur + 4].try_into().unwrap()) as usize;
                        if &body[mcur + 4..mcur + 8] == b"traf" {
                            let tbody = &body[mcur + 8..mcur + msz];
                            let mut tcur = 0usize;
                            while tcur + 8 <= tbody.len() {
                                let tsz = u32::from_be_bytes(tbody[tcur..tcur + 4].try_into().unwrap()) as usize;
                                if &tbody[tcur + 4..tcur + 8] == b"trun" {
                                    let trun = &tbody[tcur + 8..tcur + tsz];
                                    let count = u32::from_be_bytes(trun[4..8].try_into().unwrap()) as usize;
                                    let data_off = i32::from_be_bytes(trun[8..12].try_into().unwrap());
                                    let mut sizes = Vec::with_capacity(count);
                                    for i in 0..count {
                                        let e = &trun[12 + i * 12..12 + (i + 1) * 12];
                                        sizes.push(u32::from_be_bytes(e[4..8].try_into().unwrap()) as usize);
                                    }
                                    pending = Some((data_off, sizes));
                                }
                                tcur += tsz;
                            }
                        }
                        mcur += msz;
                    }
                } else if ty == b"mdat" {
                    let (data_off, sizes) = pending.take().expect("trun before mdat");
                    let mut p = (last_moof as isize + data_off as isize) as usize;
                    for slen in sizes {
                        out.push(bytes[p..p + slen].to_vec());
                        p += slen;
                    }
                }
                cur += sz;
            }
            out
        };

        let mut prev_finalized_id = 0u64;
        for round in 0..4u64 {
            let rec_slot = new_recording_slot();
            let cache_arc = Arc::new(Mutex::new(StreamCache::new(StreamCodec::H264, 30)));
            crate::media::tests::insert_dummy_session_for_test(
                sid,
                Arc::clone(&rec_slot),
                Arc::clone(&cache_arc),
            );

            let dest = std::env::temp_dir().join(format!(
                "amirror-rec-atomic-gop-{}-{round}.mp4",
                std::process::id()
            ));
            let _ = std::fs::remove_file(&dest);

            let produced = Arc::new(AtomicU64::new(0));
            let started_recording = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let prod_c = Arc::clone(&produced);
            let started_c = Arc::clone(&started_recording);
            let rec_c = Arc::clone(&rec_slot);
            let cache_c = Arc::clone(&cache_arc);
            let trigger_at = (4 + (round * 5)).min((total_frames - 1) as u64);

            // Real multi-threaded producer synchronized on trigger_at so every round deterministically
            // delivers cached GOP frames pre-start AND live delta frames post-activation.
            let producer = std::thread::spawn(move || {
                let mk_meta = |pts_us: u64, flags: u8| VideoFrameMeta {
                    session_id: sid,
                    pts_us,
                    frame_seq: 0,
                    width: 1280,
                    height: 720,
                    crop_left: 0,
                    crop_top: 0,
                    crop_right: 0,
                    crop_bottom: 0,
                    codec: StreamCodec::H264,
                    flags,
                    color_space: amirror_proto::vui::ColorSpaceTag::default(),
                };
                let _ = update_cache_and_recording_locked(
                    &rec_c,
                    &cache_c,
                    &mk_meta(0, VIDEO_FLAG_CONFIG),
                    &sps_pps,
                );
                for idx in 0..total_frames {
                    if (idx as u64) == trigger_at {
                        while !started_c.load(Ordering::Acquire) {
                            std::thread::yield_now();
                        }
                    }
                    let is_key = idx == 0;
                    let nal = if is_key { 0x65 } else { 0x41 };
                    let pkt = [0, 0, 0, 1, nal, 0xA1, idx];
                    let pts = 100_000 + (idx as u64) * 33_333;
                    let flags = if is_key { VIDEO_FLAG_KEYFRAME } else { 0 };
                    let outcome = update_cache_and_recording_locked(
                        &rec_c,
                        &cache_c,
                        &mk_meta(pts, flags),
                        &pkt,
                    );
                    assert!(!outcome.write_failed);
                    prod_c.store((idx + 1) as u64, Ordering::Release);
                    if idx < total_frames - 1 {
                        std::thread::sleep(std::time::Duration::from_millis(1));
                    }
                }
            });

            while produced.load(Ordering::Acquire) < trigger_at {
                std::thread::yield_now();
            }
            let dest_bytes = dest.to_string_lossy().into_owned().into_bytes();
            let rc_start = unsafe {
                amirror_session_start_recording(sid, dest_bytes.as_ptr(), dest_bytes.len())
            };
            assert_eq!(rc_start, OK);
            let active_status = recording_status_snapshot(sid);
            assert!(active_status.found && active_status.active);
            assert!(active_status.recording_id > prev_finalized_id);
            started_recording.store(true, Ordering::Release);

            producer.join().expect("producer join");
            let expected_id = active_status.recording_id;
            let cb_seen_id = Arc::new(AtomicU64::new(0));
            let cb_seen_ev = Arc::new(std::sync::atomic::AtomicU32::new(0));
            let cb_active = Arc::new(std::sync::atomic::AtomicBool::new(true));
            let cb_has_msg = Arc::new(std::sync::atomic::AtomicBool::new(false));
            let cb_state = Box::new((
                Arc::clone(&cb_seen_id),
                Arc::clone(&cb_seen_ev),
                Arc::clone(&cb_active),
                Arc::clone(&cb_has_msg),
            ));
            unsafe extern "C" fn status_cb(
                session_id: u64,
                _ev: u32,
                _code: i32,
                _msg: *const u8,
                _len: usize,
                ud: *mut core::ffi::c_void,
            ) {
                let st = &*(ud
                    as *const (
                        Arc<AtomicU64>,
                        Arc<std::sync::atomic::AtomicU32>,
                        Arc<std::sync::atomic::AtomicBool>,
                        Arc<std::sync::atomic::AtomicBool>,
                    ));
                let snap = recording_status_snapshot(session_id);
                st.0.store(snap.last_finalized_id, Ordering::Release);
                st.1.store(snap.last_event.unwrap_or(0), Ordering::Release);
                st.2.store(snap.active, Ordering::Release);
                st.3.store(snap.last_message.is_some(), Ordering::Release);
            }
            crate::media_callbacks::amirror_set_status_callback(
                sid,
                Some(status_cb),
                &*cb_state as *const _ as *mut _,
            );
            assert_eq!(amirror_session_stop_recording(sid), OK);
            crate::media_callbacks::amirror_set_status_callback(sid, None, std::ptr::null_mut());
            // Callback must observe finalized snapshot immediately upon firing.
            assert_eq!(cb_seen_id.load(Ordering::Acquire), expected_id);
            assert_eq!(cb_seen_ev.load(Ordering::Acquire), AMIRROR_STATUS_RECORDING_SAVED);
            assert!(!cb_active.load(Ordering::Acquire));
            assert!(cb_has_msg.load(Ordering::Acquire));

            let done_status = recording_status_snapshot(sid);
            assert!(done_status.found && !done_status.active);
            assert_eq!(done_status.recording_id, 0);
            assert_eq!(done_status.last_finalized_id, expected_id);
            assert_eq!(done_status.last_event, Some(AMIRROR_STATUS_RECORDING_SAVED));
            prev_finalized_id = done_status.last_finalized_id;

            let bytes = std::fs::read(&dest).expect("saved mp4");
            let samples = parse_mdat_samples(&bytes);
            assert_eq!(
                samples.len(),
                total_frames as usize,
                "round {round}: expected exact {total_frames} samples without drops or duplicates"
            );
            for (expected_idx, sample) in samples.iter().enumerate() {
                assert!(
                    sample.len() >= 2 && sample[sample.len() - 2..] == [0xA1, expected_idx as u8],
                    "round {round}: sample {expected_idx} out of order or corrupted: {sample:?}"
                );
            }

            crate::media::tests::remove_dummy_session_for_test(sid);
            let _ = std::fs::remove_file(&dest);
        }
    }
}

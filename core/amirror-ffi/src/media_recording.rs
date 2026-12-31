//! Streaming fMP4 recording cache, finalization, and `amirror_session_*_recording` C-ABI.

use crate::media::{
    active_sessions, ERR_INVALID_ARG, ERR_IO, ERR_NOT_FOUND, ERR_NULL_PTR, ERR_PANIC,
    ERR_RESOURCE_EXHAUSTED, OK, AMIRROR_STATUS_RECORDING_CORRUPT,
    AMIRROR_STATUS_RECORDING_PARTIAL, AMIRROR_STATUS_RECORDING_SAVED,
};
use crate::media_callbacks::emit_status;
use amirror_proto::scrcpy_msg::encode_reset_video;
use amirror_scrcpy::{RecordingSink, StreamCodec};
use std::fs::File;
use std::io::BufWriter;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

static NEXT_REC_TMP: AtomicU64 = AtomicU64::new(1);

fn temp_recording_path(dest: &Path) -> PathBuf {
    let fname = dest
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("recording.mp4");
    let seq = NEXT_REC_TMP.fetch_add(1, Ordering::Relaxed);
    dest.with_file_name(format!("{fname}.amirror-tmp-{}-{seq}", std::process::id()))
}

#[derive(Clone, Debug)]
pub(crate) struct StreamCache {
    pub(crate) codec: StreamCodec,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) fps: u32,
    pub(crate) last_config: Option<Vec<u8>>,
    pub(crate) config_gen: u64,
    pub(crate) last_keyframe: Option<Vec<u8>>,
    pub(crate) last_keyframe_pts_us: u64,
    pub(crate) last_keyframe_config_gen: u64,
    pub(crate) last_pts_us: u64,
}

pub(crate) enum RecordingEntry {
    Pending {
        path: PathBuf,
    },
    Active {
        path: PathBuf,
        temp_path: PathBuf,
        sink: Box<RecordingSink<BufWriter<File>>>,
    },
}

#[derive(Default)]
pub(crate) struct RecordingSlotState {
    pub(crate) closed: bool,
    pub(crate) entry: Option<RecordingEntry>,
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
            if cache.last_keyframe_config_gen == cache.config_gen {
                if let Some(kf_bytes) = cache.last_keyframe.as_deref() {
                    sink.seed_fallback_keyframe(kf_bytes, cache.last_keyframe_pts_us);
                }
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
        Some(RecordingEntry::Pending { .. }) => {
            emit_status(
                session_id,
                AMIRROR_STATUS_RECORDING_CORRUPT,
                ERR_IO,
                "recording ended before video dimensions were known",
            );
            ERR_IO
        }
        Some(RecordingEntry::Active {
            path,
            temp_path,
            mut sink,
        }) => finalize_recording_owned(path, temp_path, &mut sink, session_id, suffix),
    }
}

pub(crate) fn finalize_recording_owned(
    dest_path: PathBuf,
    temp_path: PathBuf,
    sink: &mut RecordingSink<BufWriter<File>>,
    session_id: u64,
    suffix: &str,
) -> i32 {
    let fail = |msg: &str| {
        let _ = std::fs::remove_file(&temp_path);
        emit_status(session_id, AMIRROR_STATUS_RECORDING_CORRUPT, ERR_IO, msg);
        ERR_IO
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
    let label = format!("{}{suffix}", dest_path.to_string_lossy());
    let rep = match amirror_proto::mp4::verify_mp4_reader(&mut file) {
        Ok(r) => r,
        Err(e) => return fail(&finish_err.unwrap_or_else(|| e.to_string())),
    };
    let (ev, code) = match rep.class {
        amirror_proto::mp4::RecordingClass::Complete if !had_err => {
            (AMIRROR_STATUS_RECORDING_SAVED, 0)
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
    emit_status(session_id, ev, code, &label);
    OK
}

/// Starts streaming fMP4 recording to the UTF-8 path at `(path_utf8, path_len)`.
/// Holds the per-session `RecordingSlot` mutex across `closed` check, occupancy check, and
/// `File::create` so a concurrent session teardown cannot finalize/remove the slot between lookup
/// and file creation (never truncating a destination file after teardown).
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
        let cache = cache_arc.lock().ok().map(|g| g.clone());
        let Some(cache) = cache else {
            return ERR_PANIC;
        };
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
            if cache.width == 0 || cache.height == 0 {
                state.entry = Some(RecordingEntry::Pending { path });
                false
            } else {
                let (temp_path, sink) = match activate_pending_recording(path.clone(), &cache, true)
                {
                    Ok(pair) => pair,
                    Err(_) => return ERR_IO,
                };
                state.entry = Some(RecordingEntry::Active {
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
        let cache = Arc::new(Mutex::new(StreamCache {
            codec: StreamCodec::H264,
            width: 0,
            height: 0,
            fps: 60,
            last_config: None,
            config_gen: 0,
            last_keyframe: None,
            last_keyframe_pts_us: 0,
            last_keyframe_config_gen: 0,
            last_pts_us: 0,
        }));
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
    fn mid_session_recording_triggers_reset_video_and_finalizes_static_fallback() {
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
        let cache = Arc::new(Mutex::new(StreamCache {
            codec: StreamCodec::H264,
            width: 1280,
            height: 720,
            fps: 30,
            last_config: Some(sps_pps.to_vec()),
            config_gen: 1,
            last_keyframe: Some(idr.to_vec()),
            last_keyframe_pts_us: 100_000,
            last_keyframe_config_gen: 1,
            last_pts_us: 500_000,
        }));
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

        let rc_stop = amirror_session_stop_recording(sid);
        assert_eq!(rc_stop, OK, "mid-session static recording must succeed");
        crate::media_callbacks::amirror_set_status_callback(sid, None, std::ptr::null_mut());
        assert_eq!(LAST_MID_EV.load(Ordering::Acquire), AMIRROR_STATUS_RECORDING_SAVED);
        let mut f = File::open(&dest).expect("saved mp4");
        let rep = amirror_proto::mp4::verify_mp4_reader(&mut f).expect("verify");
        assert_eq!(rep.class, amirror_proto::mp4::RecordingClass::Complete);

        crate::media::tests::remove_dummy_session_for_test(sid);
        let _ = std::fs::remove_file(&dest);
    }
}

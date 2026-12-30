//! Streaming fMP4 recording cache, finalization, and `amirror_session_*_recording` C-ABI.

use crate::media::{
    active_sessions, ERR_INVALID_ARG, ERR_IO, ERR_NOT_FOUND, ERR_NULL_PTR, ERR_PANIC,
    ERR_RESOURCE_EXHAUSTED, OK, AMIRROR_STATUS_RECORDING_CORRUPT,
    AMIRROR_STATUS_RECORDING_PARTIAL, AMIRROR_STATUS_RECORDING_SAVED,
};
use crate::media_callbacks::emit_status;
use amirror_scrcpy::{RecordingSink, StreamCodec};
use std::fs::File;
use std::io::BufWriter;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

#[derive(Clone, Debug)]
pub(crate) struct StreamCache {
    pub(crate) codec: StreamCodec,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) fps: u32,
    pub(crate) last_config: Option<Vec<u8>>,
    pub(crate) last_pts_us: u64,
}

pub(crate) enum RecordingEntry {
    Pending {
        path: PathBuf,
    },
    Active {
        path: PathBuf,
        sink: Box<RecordingSink<BufWriter<File>>>,
    },
}

pub(crate) type RecordingSlot = Arc<Mutex<Option<RecordingEntry>>>;

pub(crate) fn activate_pending_recording(
    path: PathBuf,
    cache: &StreamCache,
    seed_cached_config: bool,
) -> Result<RecordingSink<BufWriter<File>>, String> {
    let w = cache.width.min(u16::MAX as u32) as u16;
    let h = cache.height.min(u16::MAX as u32) as u16;
    let file = File::create(&path).map_err(|e| e.to_string())?;
    let mut sink = RecordingSink::new(cache.codec, w, h, cache.fps, BufWriter::new(file));
    if seed_cached_config {
        if let Some(cfg_bytes) = cache.last_config.as_deref() {
            sink.seed_config(cache.codec, cfg_bytes)
                .map_err(|e| e.to_string())?;
        }
    }
    Ok(sink)
}

pub(crate) fn finalize_recording_arc(rec_arc: &RecordingSlot, session_id: u64, suffix: &str) -> i32 {
    let taken = rec_arc.lock().ok().and_then(|mut g| g.take());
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
        Some(RecordingEntry::Active { path, mut sink }) => {
            finalize_recording_owned(path, &mut sink, session_id, suffix)
        }
    }
}

pub(crate) fn finalize_recording_owned(
    path: PathBuf,
    sink: &mut RecordingSink<BufWriter<File>>,
    session_id: u64,
    suffix: &str,
) -> i32 {
    let finish_res = sink.finish();
    let had_err = sink.had_io_error() || finish_res.is_err();
    if had_err {
        let msg = finish_res
            .err()
            .map(|e| e.to_string())
            .unwrap_or_else(|| "recording write failed".to_string());
        emit_status(session_id, AMIRROR_STATUS_RECORDING_CORRUPT, ERR_IO, &msg);
        return ERR_IO;
    }
    let mut file = match File::open(&path) {
        Ok(f) => f,
        Err(e) => {
            emit_status(
                session_id,
                AMIRROR_STATUS_RECORDING_CORRUPT,
                ERR_IO,
                &e.to_string(),
            );
            return ERR_IO;
        }
    };
    let label = format!("{}{suffix}", path.to_string_lossy());
    match amirror_proto::mp4::verify_mp4_reader(&mut file) {
        Ok(rep) => match rep.class {
            amirror_proto::mp4::RecordingClass::Complete => {
                emit_status(session_id, AMIRROR_STATUS_RECORDING_SAVED, 0, &label);
                OK
            }
            amirror_proto::mp4::RecordingClass::PartialRecoverable => {
                emit_status(session_id, AMIRROR_STATUS_RECORDING_PARTIAL, 1, &label);
                OK
            }
            amirror_proto::mp4::RecordingClass::Empty => {
                let _ = std::fs::remove_file(&path);
                emit_status(
                    session_id,
                    AMIRROR_STATUS_RECORDING_CORRUPT,
                    ERR_IO,
                    "empty recording",
                );
                ERR_IO
            }
            _ => {
                emit_status(session_id, AMIRROR_STATUS_RECORDING_CORRUPT, ERR_IO, &label);
                ERR_IO
            }
        },
        Err(e) => {
            emit_status(
                session_id,
                AMIRROR_STATUS_RECORDING_CORRUPT,
                ERR_IO,
                &e.to_string(),
            );
            ERR_IO
        }
    }
}

/// Starts streaming fMP4 recording to the UTF-8 path at `(path_utf8, path_len)`.
/// Verifies active session existence and unoccupied recording slot BEFORE opening/truncating
/// the destination file, and defers `RecordingSink` creation until real non-zero video
/// dimensions arrive (never hardcoding `1920x1080`).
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
            m.get(&session_id)
                .map(|s| (Arc::clone(&s.recording), Arc::clone(&s.stream_cache)))
        });
        let Some((rec_arc, cache_arc)) = session_refs else {
            return ERR_NOT_FOUND;
        };
        let path = PathBuf::from(path_str);
        let cache = cache_arc.lock().ok().map(|g| g.clone());
        let Some(cache) = cache else {
            return ERR_PANIC;
        };
        let Ok(mut slot) = rec_arc.lock() else {
            return ERR_PANIC;
        };
        if slot.is_some() {
            return ERR_RESOURCE_EXHAUSTED;
        }
        if cache.width == 0 || cache.height == 0 {
            *slot = Some(RecordingEntry::Pending { path });
            return OK;
        }
        let sink = match activate_pending_recording(path.clone(), &cache, true) {
            Ok(s) => s,
            Err(_) => return ERR_IO,
        };
        *slot = Some(RecordingEntry::Active {
            path,
            sink: Box::new(sink),
        });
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
        finalize_recording_arc(&rec_arc, session_id, "")
    }))
    .unwrap_or(ERR_PANIC)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn start_recording_missing_session_does_not_truncate_existing_file() {
        let tmp =
            std::env::temp_dir().join(format!("amirror-rec-guard-{}.mp4", std::process::id()));
        std::fs::write(&tmp, b"keep-existing-bytes").expect("seed");
        let path_bytes = tmp.to_string_lossy().into_owned().into_bytes();
        let rc = unsafe {
            amirror_session_start_recording(999_999_991, path_bytes.as_ptr(), path_bytes.len())
        };
        assert_eq!(rc, ERR_NOT_FOUND);
        assert_eq!(std::fs::read(&tmp).expect("read"), b"keep-existing-bytes");
        let _ = std::fs::remove_file(&tmp);
    }

    #[test]
    fn occupied_recording_slot_and_unknown_dims_preserve_existing_file() {
        let tmp =
            std::env::temp_dir().join(format!("amirror-rec-busy-{}.mp4", std::process::id()));
        std::fs::write(&tmp, b"do-not-truncate").expect("seed");
        let slot: RecordingSlot = Arc::new(Mutex::new(Some(RecordingEntry::Pending {
            path: tmp.clone(),
        })));
        assert!(slot.lock().unwrap().is_some());
        assert_eq!(finalize_recording_arc(&slot, 999_999_992, ""), ERR_IO);
        assert_eq!(std::fs::read(&tmp).expect("read"), b"do-not-truncate");
        let _ = std::fs::remove_file(&tmp);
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
    }
}

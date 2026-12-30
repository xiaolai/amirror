//! Zero-copy `amirror_media_*` data-plane runtime, lock-free RT audio slots,
//! zero-deadlock callback drain slots, cancellable direct `scrcpy-server` 5.0.1 session
//! controller, and iterative reconnect supervisor.

use amirror_adb::{AdbClient, AdbRequest};
use amirror_proto::keyboard::{
    KeyboardModeFsm, UhidSupportCache, BOOT_KEYBOARD_REPORT_DESC, DEFAULT_UHID_KEYBOARD_ID,
    KB_EVENT_PROBE_FAIL, KB_EVENT_PROBE_OK, KB_EVENT_RUNTIME_UHID_ERR, KB_MODE_SDK, KB_MODE_UHID,
    UHID_CACHE_UNKNOWN,
};
use amirror_proto::reconnect::{
    reconnect_backoff_secs, reconnect_decision, reconnect_next_attempts,
    RECONNECT_EVENT_FIRST_DECODED_FRAME, RECONNECT_EVENT_RETRY_FAILED,
    RECONNECT_EVENT_UHID_FALLBACK_RETRY, RECONNECT_RETRY_UHID_FALLBACK,
    RECONNECT_STOP_DEADLINE_EXCEEDED,
};
use amirror_proto::scrcpy_msg::{
    encode_back_or_screen_on, encode_collapse_panels, encode_expand_notification_panel,
    encode_get_clipboard, encode_inject_keycode, encode_inject_scroll, encode_inject_touch,
    encode_rotate_device, encode_set_display_power, encode_uhid_create, encode_uhid_input,
    ScrcpyDeviceMessage, COPY_KEY_NONE,
};
use amirror_scrcpy::{
    active_audio_codec, encode_text_commit_frames, is_direct_inject_text_safe,
    parse_active_builtin_display, push_raw_pcm_i16le, run_device_msg_reader,
    run_video_reader_with_watchdog, split_control_stream, verify_file_sha256, AudioCodecKind,
    ControlWriterHandle, DeviceReaderExit, LiveScidSet, OpusRingDecoder, RecordingEvent,
    RecordingSink, ServerLaunchConfig, StreamCodec, VideoCodecArg, VideoFrameMeta, VideoReaderExit,
    CODEC_ID_OPUS, CODEC_ID_RAW, PINNED_SCRCPY_SERVER_SHA256, VIDEO_FLAG_CONFIG,
    VIDEO_FLAG_KEYFRAME,
};
use core_rt::{SpscAudioRing, DEFAULT_RAMP_FRAMES, DEFAULT_STEREO_SAMPLES};
use serde::Deserialize;
use std::cell::RefCell;
use std::collections::BTreeMap;
use std::fs::File;
use std::io::BufWriter;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicPtr, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::net::TcpListener;
use tokio::task::JoinHandle;

pub const OK: i32 = 0;
pub const ERR_NULL_PTR: i32 = -1;
pub const ERR_PANIC: i32 = -2;
pub const ERR_INVALID_ARG: i32 = -3;
pub const ERR_NOT_FOUND: i32 = -4;
pub const ERR_RESOURCE_EXHAUSTED: i32 = -5;
pub const ERR_IO: i32 = -6;

pub const AMIRROR_CODEC_H264: u8 = 0;
pub const AMIRROR_CODEC_HEVC: u8 = 1;

pub const AMIRROR_INPUT_TOUCH: u32 = 0;
pub const AMIRROR_INPUT_SCROLL: u32 = 1;
pub const AMIRROR_INPUT_KEYCODE: u32 = 2;
pub const AMIRROR_INPUT_UHID: u32 = 3;
pub const AMIRROR_INPUT_TEXT_COMMIT: u32 = 4;
pub const AMIRROR_INPUT_DISPLAY_ACTION: u32 = 5;

pub const AMIRROR_STATUS_CONNECTING: u32 = 0;
pub const AMIRROR_STATUS_CONNECTED: u32 = 1;
pub const AMIRROR_STATUS_CLIPBOARD: u32 = 2;
pub const AMIRROR_STATUS_NO_DATA: u32 = 3;
pub const AMIRROR_STATUS_UNDECODABLE: u32 = 4;
pub const AMIRROR_STATUS_TEARDOWN_ERROR: u32 = 5;
pub const AMIRROR_STATUS_AUDIO_UNSUPPORTED: u32 = 6;
pub const AMIRROR_STATUS_DISCONNECTED: u32 = 7;
pub const AMIRROR_STATUS_RECORDING_SAVED: u32 = 8;
pub const AMIRROR_STATUS_RECORDING_PARTIAL: u32 = 9;
pub const AMIRROR_STATUS_RECORDING_CORRUPT: u32 = 10;
pub const AMIRROR_STATUS_RECONNECTING: u32 = 11;

const FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(10);
const CLIPBOARD_RESTORE_DELAY: Duration = Duration::from_millis(150);
const CLIPBOARD_FETCH_TIMEOUT: Duration = Duration::from_millis(250);

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AmirrorVideoPacket {
    pub session_id: u64,
    pub pts_us: u64,
    pub frame_seq: u64,
    pub width: u32,
    pub height: u32,
    pub crop_left: u32,
    pub crop_top: u32,
    pub crop_right: u32,
    pub crop_bottom: u32,
    pub codec: u8,
    pub flags: u8,
    pub color_matrix: u8,
    pub color_range: u8,
    pub data: *const u8,
    pub len: usize,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct AmirrorInputEvent {
    pub session_id: u64,
    pub kind: u32,
    pub action: u32,
    pub arg0: i32,
    pub arg1: i32,
    pub x: f64,
    pub y: f64,
    pub data: *const u8,
    pub len: usize,
}

pub type AmirrorVideoCallback =
    Option<unsafe extern "C" fn(*const AmirrorVideoPacket, *mut core::ffi::c_void)>;
pub type AmirrorStatusCallback =
    Option<unsafe extern "C" fn(u64, u32, i32, *const u8, usize, *mut core::ffi::c_void)>;

#[derive(Clone, Copy)]
struct VideoCbEntry {
    cb: AmirrorVideoCallback,
    user_data: usize,
}

#[derive(Clone, Copy)]
struct StatusCbEntry {
    cb: AmirrorStatusCallback,
    user_data: usize,
}

// ---------------------------------------------------------------------------
// Zero-deadlock per-session callback drain slots
// ---------------------------------------------------------------------------

thread_local! {
    static ACTIVE_CALLBACK_SIDS: RefCell<Vec<u64>> = const { RefCell::new(Vec::new()) };
}

struct CallbackGuard<'a, T: Copy> {
    session_id: u64,
    slot: &'a CallbackSlot<T>,
}

impl<T: Copy> Drop for CallbackGuard<'_, T> {
    fn drop(&mut self) {
        ACTIVE_CALLBACK_SIDS.with(|sids| {
            let mut v = sids.borrow_mut();
            if let Some(pos) = v.iter().rposition(|&id| id == self.session_id) {
                v.remove(pos);
            }
        });
        if self.slot.in_flight.fetch_sub(1, Ordering::AcqRel) == 1 {
            if let Ok(_g) = self.slot.wait_mu.lock() {
                self.slot.wait_cv.notify_all();
            }
        }
    }
}

struct CallbackSlot<T: Copy> {
    entry: T,
    unregistered: AtomicBool,
    in_flight: AtomicUsize,
    wait_mu: Mutex<()>,
    wait_cv: Condvar,
}

impl<T: Copy> CallbackSlot<T> {
    fn new(entry: T) -> Self {
        Self {
            entry,
            unregistered: AtomicBool::new(false),
            in_flight: AtomicUsize::new(0),
            wait_mu: Mutex::new(()),
            wait_cv: Condvar::new(),
        }
    }

    fn enter(&self, session_id: u64) -> Option<CallbackGuard<'_, T>> {
        if self.unregistered.load(Ordering::Acquire) {
            return None;
        }
        self.in_flight.fetch_add(1, Ordering::AcqRel);
        if self.unregistered.load(Ordering::Acquire) {
            if self.in_flight.fetch_sub(1, Ordering::AcqRel) == 1 {
                if let Ok(_g) = self.wait_mu.lock() {
                    self.wait_cv.notify_all();
                }
            }
            return None;
        }
        ACTIVE_CALLBACK_SIDS.with(|sids| sids.borrow_mut().push(session_id));
        Some(CallbackGuard {
            session_id,
            slot: self,
        })
    }

    fn unregister_and_drain(&self, session_id: u64) {
        self.unregistered.store(true, Ordering::Release);
        let reentrant = ACTIVE_CALLBACK_SIDS.with(|sids| sids.borrow().contains(&session_id));
        if reentrant {
            return;
        }
        let Ok(mut guard) = self.wait_mu.lock() else {
            return;
        };
        while self.in_flight.load(Ordering::Acquire) > 0 {
            match self.wait_cv.wait(guard) {
                Ok(g) => guard = g,
                Err(poisoned) => guard = poisoned.into_inner(),
            }
        }
    }
}

fn replace_callback_slot<T: Copy>(
    map_mu: &Mutex<BTreeMap<u64, Arc<CallbackSlot<T>>>>,
    session_id: u64,
    next: Option<T>,
) {
    let old = map_mu.lock().ok().and_then(|mut m| match next {
        Some(entry) => m.insert(session_id, Arc::new(CallbackSlot::new(entry))),
        None => m.remove(&session_id),
    });
    if let Some(slot) = old {
        slot.unregister_and_drain(session_id);
    }
}

// ---------------------------------------------------------------------------
// Lock-free RT audio slot table (zero mutex, zero alloc, zero UAF)
// ---------------------------------------------------------------------------

pub const MAX_RT_AUDIO_SLOTS: usize = 16;

struct RtAudioSlot {
    session_id: AtomicU64,
    ring_ptr: AtomicPtr<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>,
    storage: OnceLock<Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>>,
}

impl RtAudioSlot {
    const fn empty() -> Self {
        Self {
            session_id: AtomicU64::new(0),
            ring_ptr: AtomicPtr::new(ptr::null_mut()),
            storage: OnceLock::new(),
        }
    }
}

static RT_AUDIO_SLOTS: [RtAudioSlot; MAX_RT_AUDIO_SLOTS] = [
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
    RtAudioSlot::empty(),
];

pub fn claim_rt_audio_slot(
    session_id: u64,
) -> Option<(usize, Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>)> {
    if session_id == 0 {
        return None;
    }
    for (idx, slot) in RT_AUDIO_SLOTS.iter().enumerate() {
        if slot
            .session_id
            .compare_exchange(0, session_id, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            let ring = slot
                .storage
                .get_or_init(|| {
                    Arc::new(
                        SpscAudioRing::<DEFAULT_STEREO_SAMPLES>::new(DEFAULT_RAMP_FRAMES)
                            .expect("valid power-of-two ring"),
                    )
                })
                .clone();
            ring.clear();
            ring.set_gain(1.0);
            ring.set_muted(false);
            slot.ring_ptr
                .store(Arc::as_ptr(&ring) as *mut _, Ordering::Release);
            return Some((idx, ring));
        }
    }
    None
}

pub fn clear_rt_audio_ring(session_id: u64) {
    if session_id == 0 {
        return;
    }
    for slot in &RT_AUDIO_SLOTS {
        if slot.session_id.load(Ordering::Acquire) == session_id {
            if let Some(ring) = slot.storage.get() {
                ring.clear();
            }
            return;
        }
    }
}

pub fn release_rt_audio_slot(slot_idx: usize, session_id: u64) {
    if let Some(slot) = RT_AUDIO_SLOTS.get(slot_idx) {
        if slot.session_id.load(Ordering::Acquire) == session_id {
            if let Some(ring) = slot.storage.get() {
                ring.clear();
            }
            slot.session_id.store(0, Ordering::Release);
        }
    }
}

/// Strictly lock-free, allocation-free audio pull for CoreAudio / WASAPI / PipeWire RT threads.
pub fn rt_audio_read_lockfree(session_id: u64, out: &mut [f32]) -> u32 {
    if session_id == 0 {
        out.fill(0.0);
        return 0;
    }
    for slot in &RT_AUDIO_SLOTS {
        if slot.session_id.load(Ordering::Acquire) == session_id {
            let ptr = slot.ring_ptr.load(Ordering::Acquire);
            if !ptr.is_null() {
                // SAFETY: `ring_ptr` always points to an immutable `Arc` allocation owned by
                // `slot.storage` (`OnceLock`, never dropped for process lifetime).
                let ring = unsafe { &*ptr };
                let live_samples = ring.read_interleaved(out);
                return (live_samples >> 1) as u32;
            }
        }
    }
    out.fill(0.0);
    0
}

// ---------------------------------------------------------------------------
// Per-session registries, cancellation tokens, stream cache & UHID FSM
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct StreamCache {
    codec: StreamCodec,
    width: u32,
    height: u32,
    fps: u32,
    last_config: Option<Vec<u8>>,
    last_pts_us: u64,
}

type RecordingSlot = Arc<Mutex<Option<(PathBuf, RecordingSink<BufWriter<File>>)>>>;
type ClipboardSync = Arc<(Mutex<(u64, Option<String>)>, Condvar)>;

struct ActiveSession {
    token: u64,
    writer: ControlWriterHandle,
    scid: u32,
    bg_id: u64,
    adb_path: PathBuf,
    port: u16,
    serial: String,
    adb: Arc<AdbClient>,
    live_scids: LiveScidSet,
    tasks: Vec<JoinHandle<()>>,
    recording: RecordingSlot,
    stream_cache: Arc<Mutex<StreamCache>>,
    keyboard_fsm: Arc<Mutex<KeyboardModeFsm>>,
    clip_sync: ClipboardSync,
    decoded_frames: Arc<AtomicU64>,
}

type CancelFlagMap = Mutex<BTreeMap<u64, (u64, Arc<AtomicBool>)>>;

struct ReconnectContext {
    session_id: u64,
    cfg: SessionStartConfig,
    token: u64,
    cancelled: Arc<AtomicBool>,
    had_decoded_frame: bool,
    initial_attempts: u64,
    initial_started_at: Instant,
    uhid_fallback: bool,
}

static VIDEO_CBS: OnceLock<Mutex<BTreeMap<u64, Arc<CallbackSlot<VideoCbEntry>>>>> = OnceLock::new();
static STATUS_CBS: OnceLock<Mutex<BTreeMap<u64, Arc<CallbackSlot<StatusCbEntry>>>>> =
    OnceLock::new();
static ACTIVE_SESSIONS: OnceLock<Mutex<BTreeMap<u64, ActiveSession>>> = OnceLock::new();
static CANCEL_FLAGS: OnceLock<CancelFlagMap> = OnceLock::new();
static CHILD_AUDIO_SLOTS: OnceLock<Mutex<BTreeMap<u64, usize>>> = OnceLock::new();
static UHID_CACHE: OnceLock<Mutex<UhidSupportCache>> = OnceLock::new();
static LIVE_SCIDS: OnceLock<LiveScidSet> = OnceLock::new();
static NEXT_SCID: AtomicU64 = AtomicU64::new(0x414D_0001);
static NEXT_SESSION_TOKEN: AtomicU64 = AtomicU64::new(1);
static NEXT_CLIP_SEQ: AtomicU64 = AtomicU64::new(1);

fn video_cbs() -> &'static Mutex<BTreeMap<u64, Arc<CallbackSlot<VideoCbEntry>>>> {
    VIDEO_CBS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn status_cbs() -> &'static Mutex<BTreeMap<u64, Arc<CallbackSlot<StatusCbEntry>>>> {
    STATUS_CBS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn active_sessions() -> &'static Mutex<BTreeMap<u64, ActiveSession>> {
    ACTIVE_SESSIONS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn cancel_flags() -> &'static CancelFlagMap {
    CANCEL_FLAGS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn child_audio_slots() -> &'static Mutex<BTreeMap<u64, usize>> {
    CHILD_AUDIO_SLOTS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn uhid_cache() -> &'static Mutex<UhidSupportCache> {
    UHID_CACHE.get_or_init(|| Mutex::new(UhidSupportCache::default()))
}
fn live_scids() -> &'static LiveScidSet {
    LIVE_SCIDS.get_or_init(LiveScidSet::default)
}

fn begin_session_token(session_id: u64) -> (u64, Arc<AtomicBool>) {
    let token = NEXT_SESSION_TOKEN.fetch_add(1, Ordering::Relaxed);
    let flag = Arc::new(AtomicBool::new(false));
    let prev = cancel_flags()
        .lock()
        .ok()
        .and_then(|mut m| m.insert(session_id, (token, Arc::clone(&flag))));
    if let Some((_, old_flag)) = prev {
        old_flag.store(true, Ordering::Release);
    }
    clear_rt_audio_ring(session_id);
    (token, flag)
}

fn cancel_session_token(session_id: u64) {
    let prev = cancel_flags()
        .lock()
        .ok()
        .and_then(|mut m| m.remove(&session_id));
    if let Some((_, flag)) = prev {
        flag.store(true, Ordering::Release);
    }
}

fn emit_status(session_id: u64, kind: u32, code: i32, msg: &str) {
    let slot = status_cbs()
        .lock()
        .ok()
        .and_then(|m| m.get(&session_id).cloned());
    let Some(slot) = slot else {
        return;
    };
    let Some(_guard) = slot.enter(session_id) else {
        return;
    };
    if let Some(func) = slot.entry.cb {
        let bytes = msg.as_bytes();
        unsafe {
            func(
                session_id,
                kind,
                code,
                if bytes.is_empty() {
                    ptr::null()
                } else {
                    bytes.as_ptr()
                },
                bytes.len(),
                slot.entry.user_data as *mut core::ffi::c_void,
            );
        }
    }
}

fn emit_video_frame(meta: VideoFrameMeta, payload: &[u8]) {
    let slot = video_cbs()
        .lock()
        .ok()
        .and_then(|m| m.get(&meta.session_id).cloned());
    let Some(slot) = slot else {
        return;
    };
    let Some(_guard) = slot.enter(meta.session_id) else {
        return;
    };
    if let Some(func) = slot.entry.cb {
        let pkt = AmirrorVideoPacket {
            session_id: meta.session_id,
            pts_us: meta.pts_us,
            frame_seq: meta.frame_seq,
            width: meta.width,
            height: meta.height,
            crop_left: meta.crop_left,
            crop_top: meta.crop_top,
            crop_right: meta.crop_right,
            crop_bottom: meta.crop_bottom,
            codec: match meta.codec {
                StreamCodec::H264 => AMIRROR_CODEC_H264,
                StreamCodec::Hevc => AMIRROR_CODEC_HEVC,
            },
            flags: meta.flags,
            color_matrix: meta.color_space.matrix as u8,
            color_range: u8::from(meta.color_space.full_range),
            data: payload.as_ptr(),
            len: payload.len(),
        };
        unsafe {
            func(&pkt, slot.entry.user_data as *mut core::ffi::c_void);
        }
    }
}

fn remove_reverse_tunnel(adb: &AdbClient, adb_path: &Path, port: u16, serial: &str, scid: u32) {
    let abstract_name = format!("localabstract:scrcpy_{scid:08x}");
    let req = AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "reverse".to_string(),
            "--remove".to_string(),
            abstract_name,
        ],
        stdin_data: None,
        timeout: Duration::from_secs(5),
        max_output_bytes: 8 * 1024,
    };
    let _ = adb.exec_blocking(&req);
}

fn probe_device_uhid(adb: &AdbClient, adb_path: &Path, port: u16, serial: &str) -> bool {
    let req = AdbRequest {
        adb_path: adb_path.to_path_buf(),
        host: "127.0.0.1".to_string(),
        port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            serial.to_string(),
            "shell".to_string(),
            "test".to_string(),
            "-c".to_string(),
            "/dev/uhid".to_string(),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(4),
        max_output_bytes: 4 * 1024,
    };
    adb.exec_blocking(&req).status == Some(0)
}

fn build_nav_display_action_frames(action: u32) -> Result<Vec<Vec<u8>>, i32> {
    match action {
        0 => Ok(vec![
            encode_back_or_screen_on(0).to_vec(),
            encode_back_or_screen_on(1).to_vec(),
        ]),
        1 => Ok(vec![
            encode_inject_keycode(0, 3, 0, 0).to_vec(),
            encode_inject_keycode(1, 3, 0, 0).to_vec(),
        ]),
        2 => Ok(vec![
            encode_inject_keycode(0, 187, 0, 0).to_vec(),
            encode_inject_keycode(1, 187, 0, 0).to_vec(),
        ]),
        3 => Ok(vec![encode_expand_notification_panel().to_vec()]),
        4 => Ok(vec![encode_collapse_panels().to_vec()]),
        5 => Ok(vec![encode_rotate_device().to_vec()]),
        _ => Err(ERR_INVALID_ARG),
    }
}

pub fn cleanup_session_media(session_id: u64) {
    let _ = stop_session_internal(session_id);
    replace_callback_slot(video_cbs(), session_id, None);
    replace_callback_slot(status_cbs(), session_id, None);
    clear_rt_audio_ring(session_id);
}

#[derive(Clone, Deserialize)]
struct SessionStartConfig {
    adb_path: String,
    #[serde(default = "default_port")]
    port: u16,
    serial: String,
    server_jar_path: String,
    #[serde(default)]
    expected_jar_sha256: Option<String>,
    #[serde(default = "default_codec")]
    video_codec: String,
    #[serde(default = "default_max_size")]
    max_size: u32,
    #[serde(default = "default_fps")]
    max_fps: u32,
    #[serde(default = "default_bitrate")]
    video_bit_rate: u32,
    #[serde(default)]
    audio_enabled: bool,
    #[serde(default)]
    clipboard_autosync: bool,
    #[serde(default)]
    display_id: u32,
    #[serde(default)]
    stay_awake: bool,
    #[serde(default)]
    power_off_on_close: bool,
    #[serde(default)]
    auto_reconnect: bool,
}

fn default_port() -> u16 {
    5037
}
fn default_codec() -> String {
    "h264".to_string()
}
fn default_max_size() -> u32 {
    1920
}
fn default_fps() -> u32 {
    60
}
fn default_bitrate() -> u32 {
    8_000_000
}

fn teardown_session_owned(mut sess: ActiveSession, session_id: u64, emit_disconnected: bool) {
    let rt = sess.adb.runtime();
    rt.block_on(sess.writer.shutdown());
    for task in sess.tasks.drain(..) {
        task.abort();
    }
    sess.adb.stop_background_blocking(sess.bg_id);
    let _ = finalize_recording_arc(&sess.recording, session_id, "");
    remove_reverse_tunnel(&sess.adb, &sess.adb_path, sess.port, &sess.serial, sess.scid);
    clear_rt_audio_ring(session_id);
    let _ = sess.live_scids.contains(sess.scid);
    if emit_disconnected {
        emit_status(session_id, AMIRROR_STATUS_DISCONNECTED, 0, "disconnected");
    }
}

fn stop_session_internal(session_id: u64) -> i32 {
    // Cancel pending connect AND any sleeping reconnect loop BEFORE inspecting ACTIVE_SESSIONS.
    cancel_session_token(session_id);
    clear_rt_audio_ring(session_id);
    let taken = active_sessions()
        .lock()
        .ok()
        .and_then(|mut m| m.remove(&session_id));
    if let Some(sess) = taken {
        teardown_session_owned(sess, session_id, true);
    }
    OK
}

fn finalize_recording_arc(rec_arc: &RecordingSlot, session_id: u64, suffix: &str) -> i32 {
    let taken = rec_arc.lock().ok().and_then(|mut g| g.take());
    let Some((path, mut sink)) = taken else {
        return OK;
    };
    finalize_recording_owned(path, &mut sink, session_id, suffix)
}

fn finalize_recording_owned(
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

pub fn lookup_adb_client(session_id: u64) -> Option<Arc<AdbClient>> {
    crate::adb_registry()
        .lock()
        .ok()
        .and_then(|m| m.get(&session_id).cloned())
}

/// Computes next reconnect state; healthy streams (at least one decoded frame) reset BOTH
/// `attempts = 0` and `started_at = now` so a 601s session receives a fresh 600s window.
fn next_reconnect_state(
    had_decoded_frame: bool,
    attempts: u64,
    started_at: Instant,
    now: Instant,
    uhid_fallback: bool,
) -> (u64, Instant, u64, bool) {
    let (base_attempts, base_started) = if had_decoded_frame {
        (
            reconnect_next_attempts(attempts, RECONNECT_EVENT_FIRST_DECODED_FRAME),
            now,
        )
    } else {
        (attempts, started_at)
    };
    let elapsed_secs = now.saturating_duration_since(base_started).as_secs();
    let event = if uhid_fallback {
        RECONNECT_EVENT_UHID_FALLBACK_RETRY
    } else {
        RECONNECT_EVENT_RETRY_FAILED
    };
    let decision = reconnect_decision(elapsed_secs, event);
    if decision == RECONNECT_STOP_DEADLINE_EXCEEDED {
        return (base_attempts, base_started, 0, false);
    }
    let delay = if decision == RECONNECT_RETRY_UHID_FALLBACK {
        1
    } else {
        reconnect_backoff_secs(base_attempts)
    };
    let next_attempts = reconnect_next_attempts(base_attempts, event);
    (next_attempts, base_started, delay, true)
}

/// Allocates a unique monotonic child mirror `session_id` sharing `parent_session_id`'s `AdbClient`
/// and owning an isolated lock-free RT audio ring slot. Returns `0` on failure.
#[no_mangle]
pub extern "C" fn amirror_session_alloc(parent_session_id: u64) -> u64 {
    catch_unwind(AssertUnwindSafe(|| {
        let Some(adb) = lookup_adb_client(parent_session_id) else {
            return 0;
        };
        let sid = crate::next_session_id();
        let Some((slot_idx, _ring)) = claim_rt_audio_slot(sid) else {
            return 0;
        };
        if let Ok(mut reg) = crate::adb_registry().lock() {
            reg.insert(sid, adb);
        } else {
            release_rt_audio_slot(slot_idx, sid);
            return 0;
        }
        if let Ok(mut slots) = child_audio_slots().lock() {
            slots.insert(sid, slot_idx);
        }
        sid
    }))
    .unwrap_or(0)
}

/// Stops, drains callbacks, clears/releases the RT audio slot, and frees a child mirror `session_id`.
#[no_mangle]
pub extern "C" fn amirror_session_release(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        cleanup_session_media(session_id);
        let slot_opt = child_audio_slots()
            .lock()
            .ok()
            .and_then(|mut m| m.remove(&session_id));
        if let Some(slot_idx) = slot_opt {
            release_rt_audio_slot(slot_idx, session_id);
            if let Ok(mut reg) = crate::adb_registry().lock() {
                reg.remove(&session_id);
            }
        }
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

/// Parses `dumpsys display` (+ optional `cmd device_state state`) to resolve the active built-in
/// display ID (`>= 0`), or returns `-1` when unknown or ambiguous.
///
/// # Safety
/// When `len > 0`, `utf8` must be valid for reading `len` bytes.
#[no_mangle]
pub unsafe extern "C" fn amirror_parse_active_display(utf8: *const u8, len: usize) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if len == 0 || utf8.is_null() {
            return -1;
        }
        let Ok(text) = std::str::from_utf8(std::slice::from_raw_parts(utf8, len)) else {
            return -1;
        };
        parse_active_builtin_display(text)
            .map(|id| id as i32)
            .unwrap_or(-1)
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn amirror_set_video_callback(
    session_id: u64,
    cb: AmirrorVideoCallback,
    user_data: *mut core::ffi::c_void,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let entry = cb.map(|_| VideoCbEntry {
            cb,
            user_data: user_data as usize,
        });
        replace_callback_slot(video_cbs(), session_id, entry);
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_set_status_callback(
    session_id: u64,
    cb: AmirrorStatusCallback,
    user_data: *mut core::ffi::c_void,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let entry = cb.map(|_| StatusCbEntry {
            cb,
            user_data: user_data as usize,
        });
        replace_callback_slot(status_cbs(), session_id, entry);
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

/// Returns active keyboard mode (`0` = UHID, `1` = SDK fallback, `<0` on error).
#[no_mangle]
pub extern "C" fn amirror_session_keyboard_mode(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let fsm = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| Arc::clone(&s.keyboard_fsm)));
        let Some(fsm) = fsm else {
            return ERR_NOT_FOUND;
        };
        let mode = fsm.lock().map(|g| g.mode).unwrap_or(KB_MODE_SDK);
        mode as i32
    }))
    .unwrap_or(ERR_PANIC)
}

/// Notifies the session's first-frame watchdog that a video frame finished decoding.
#[no_mangle]
pub extern "C" fn amirror_session_notify_frame_decoded(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let counter = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| Arc::clone(&s.decoded_frames)));
        let Some(counter) = counter else {
            return ERR_NOT_FOUND;
        };
        counter.fetch_add(1, Ordering::Release);
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

fn sleep_cancellable(total_secs: u64, cancelled: &AtomicBool) -> bool {
    let steps = total_secs.saturating_mul(10);
    for _ in 0..steps {
        if cancelled.load(Ordering::Acquire) {
            return false;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
    !cancelled.load(Ordering::Acquire)
}

fn spawn_reconnect_loop(ctx: ReconnectContext) {
    if !ctx.cfg.auto_reconnect || ctx.cancelled.load(Ordering::Acquire) {
        return;
    }
    std::thread::spawn(move || {
        let mut attempts = ctx.initial_attempts;
        let mut started_at = ctx.initial_started_at;
        let mut first_had_decoded = ctx.had_decoded_frame;
        let mut next_is_uhid_fb = ctx.uhid_fallback;

        loop {
            if ctx.cancelled.load(Ordering::Acquire) {
                return;
            }
            let (next_attempts, next_started, delay_secs, should_retry) = next_reconnect_state(
                first_had_decoded,
                attempts,
                started_at,
                Instant::now(),
                next_is_uhid_fb,
            );
            first_had_decoded = false;
            next_is_uhid_fb = false;
            if !should_retry {
                emit_status(
                    ctx.session_id,
                    AMIRROR_STATUS_DISCONNECTED,
                    ERR_IO,
                    "reconnect_deadline_exceeded",
                );
                return;
            }
            attempts = next_attempts;
            started_at = next_started;
            emit_status(
                ctx.session_id,
                AMIRROR_STATUS_RECONNECTING,
                delay_secs as i32,
                &format!("reconnecting_in_{delay_secs}s"),
            );
            if !sleep_cancellable(delay_secs, &ctx.cancelled) {
                return;
            }
            let rc = start_session_attempt(
                ctx.session_id,
                ctx.cfg.clone(),
                ctx.token,
                Arc::clone(&ctx.cancelled),
                attempts,
                started_at,
            );
            if rc == OK || ctx.cancelled.load(Ordering::Acquire) {
                return;
            }
            // Retry failed before video reader started; continue looping until 600s deadline.
        }
    });
}

fn accept_cancellable(
    listener: &TcpListener,
    timeout: Duration,
    cancelled: &AtomicBool,
) -> Result<tokio::net::TcpStream, Result<(), String>> {
    let deadline = tokio::time::Instant::now() + timeout;
    let rt_accept = async {
        loop {
            if cancelled.load(Ordering::Acquire) {
                return Err(Ok(()));
            }
            let now = tokio::time::Instant::now();
            if now >= deadline {
                return Err(Err("accept timeout".to_string()));
            }
            let slice = (deadline - now).min(Duration::from_millis(100));
            match tokio::time::timeout(slice, listener.accept()).await {
                Ok(Ok((sock, _))) => return Ok(sock),
                Ok(Err(e)) => return Err(Err(e.to_string())),
                Err(_) => continue,
            }
        }
    };
    tokio::runtime::Handle::current().block_on(rt_accept)
}

fn start_session_attempt(
    session_id: u64,
    cfg: SessionStartConfig,
    token: u64,
    cancelled: Arc<AtomicBool>,
    reconnect_attempts: u64,
    reconnect_started_at: Instant,
) -> i32 {
    if cancelled.load(Ordering::Acquire) {
        return OK;
    }
    let Some(adb) = lookup_adb_client(session_id) else {
        return ERR_NOT_FOUND;
    };
    let expected_sha = cfg
        .expected_jar_sha256
        .as_deref()
        .unwrap_or(PINNED_SCRCPY_SERVER_SHA256);
    if let Err(err) = verify_file_sha256(Path::new(&cfg.server_jar_path), expected_sha) {
        emit_status(
            session_id,
            AMIRROR_STATUS_TEARDOWN_ERROR,
            ERR_INVALID_ARG,
            &err,
        );
        return ERR_INVALID_ARG;
    }
    let video_codec = match cfg.video_codec.as_str() {
        "h265" | "hevc" => VideoCodecArg::H265,
        _ => VideoCodecArg::H264,
    };
    let stream_codec = match video_codec {
        VideoCodecArg::H264 => StreamCodec::H264,
        VideoCodecArg::H265 => StreamCodec::Hevc,
    };
    let audio_codec = active_audio_codec();
    let scid = (NEXT_SCID.fetch_add(1, Ordering::Relaxed) & 0x7FFF_FFFF) as u32;
    let mut launch = ServerLaunchConfig::new(scid);
    launch.video_codec = video_codec;
    launch.audio_codec = audio_codec;
    launch.max_size = cfg.max_size;
    launch.max_fps = cfg.max_fps;
    launch.video_bit_rate = cfg.video_bit_rate;
    launch.audio_enabled = cfg.audio_enabled;
    launch.clipboard_autosync = cfg.clipboard_autosync;
    launch.display_id = cfg.display_id;
    launch.stay_awake = cfg.stay_awake;
    launch.power_off_on_close = cfg.power_off_on_close;
    if let Err(e) = launch.validate() {
        emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_INVALID_ARG, e);
        return ERR_INVALID_ARG;
    }
    let shell_args = match launch.to_adb_shell_args(&cfg.serial) {
        Ok(a) => a,
        Err(e) => {
            emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_INVALID_ARG, e);
            return ERR_INVALID_ARG;
        }
    };

    clear_rt_audio_ring(session_id);
    emit_status(session_id, AMIRROR_STATUS_CONNECTING, 0, "connecting");

    let adb_path = PathBuf::from(&cfg.adb_path);
    let cached_uhid = uhid_cache()
        .lock()
        .map(|c| c.get(&cfg.serial))
        .unwrap_or(UHID_CACHE_UNKNOWN);
    let effective_cached = if cached_uhid == UHID_CACHE_UNKNOWN {
        if cancelled.load(Ordering::Acquire) {
            return OK;
        }
        let ev = if probe_device_uhid(&adb, &adb_path, cfg.port, &cfg.serial) {
            KB_EVENT_PROBE_OK
        } else {
            KB_EVENT_PROBE_FAIL
        };
        uhid_cache()
            .lock()
            .map(|mut c| c.record_event(&cfg.serial, ev))
            .unwrap_or(cached_uhid)
    } else {
        cached_uhid
    };
    let keyboard_fsm = Arc::new(Mutex::new(KeyboardModeFsm::from_cached(effective_cached)));

    if cancelled.load(Ordering::Acquire) {
        return OK;
    }
    let push_req = AdbRequest {
        adb_path: adb_path.clone(),
        host: "127.0.0.1".to_string(),
        port: cfg.port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            cfg.serial.clone(),
            "push".to_string(),
            cfg.server_jar_path.clone(),
            launch.remote_jar_path.clone(),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(20),
        max_output_bytes: 64 * 1024,
    };
    let push_res = adb.exec_blocking(&push_req);
    if push_res.status != Some(0) {
        emit_status(
            session_id,
            AMIRROR_STATUS_TEARDOWN_ERROR,
            ERR_IO,
            &push_res.combined_lossy(),
        );
        return ERR_IO;
    }
    if cancelled.load(Ordering::Acquire) {
        return OK;
    }

    let listener = match adb.runtime().block_on(TcpListener::bind("127.0.0.1:0")) {
        Ok(l) => l,
        Err(e) => {
            emit_status(
                session_id,
                AMIRROR_STATUS_TEARDOWN_ERROR,
                ERR_IO,
                &e.to_string(),
            );
            return ERR_IO;
        }
    };
    let local_port = match listener.local_addr() {
        Ok(a) => a.port(),
        Err(e) => {
            emit_status(
                session_id,
                AMIRROR_STATUS_TEARDOWN_ERROR,
                ERR_IO,
                &e.to_string(),
            );
            return ERR_IO;
        }
    };

    let rev_req = AdbRequest {
        adb_path: adb_path.clone(),
        host: "127.0.0.1".to_string(),
        port: cfg.port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            cfg.serial.clone(),
            "reverse".to_string(),
            launch.socket_abstract_name(),
            format!("tcp:{local_port}"),
        ],
        stdin_data: None,
        timeout: Duration::from_secs(10),
        max_output_bytes: 16 * 1024,
    };
    if adb.exec_blocking(&rev_req).status != Some(0) {
        emit_status(
            session_id,
            AMIRROR_STATUS_TEARDOWN_ERROR,
            ERR_IO,
            "adb reverse failed",
        );
        return ERR_IO;
    }

    let scid_guard = live_scids().register(scid);
    if cancelled.load(Ordering::Acquire) {
        remove_reverse_tunnel(&adb, &adb_path, cfg.port, &cfg.serial, scid);
        drop(scid_guard);
        return OK;
    }

    let svr_req = AdbRequest {
        adb_path: adb_path.clone(),
        host: "127.0.0.1".to_string(),
        port: cfg.port,
        pin_host: true,
        args: shell_args,
        stdin_data: None,
        timeout: Duration::from_secs(86_400),
        max_output_bytes: 64 * 1024,
    };
    let bg_id = match adb.spawn_background_blocking(&svr_req) {
        Ok(id) => id,
        Err(e) => {
            remove_reverse_tunnel(&adb, &adb_path, cfg.port, &cfg.serial, scid);
            drop(scid_guard);
            emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_IO, &e);
            return ERR_IO;
        }
    };

    let want_audio = cfg.audio_enabled;
    let accept_res = {
        let _rt_guard = adb.runtime().enter();
        (|| {
            let video_sock = accept_cancellable(&listener, Duration::from_secs(12), &cancelled)?;
            let audio_sock = if want_audio {
                Some(accept_cancellable(&listener, Duration::from_secs(5), &cancelled)?)
            } else {
                None
            };
            let ctrl_sock = accept_cancellable(&listener, Duration::from_secs(5), &cancelled)?;
            Ok::<_, Result<(), String>>((video_sock, audio_sock, ctrl_sock))
        })()
    };

    let (video_sock, audio_sock, ctrl_sock) = match accept_res {
        Ok(s) => s,
        Err(Ok(())) => {
            adb.stop_background_blocking(bg_id);
            remove_reverse_tunnel(&adb, &adb_path, cfg.port, &cfg.serial, scid);
            drop(scid_guard);
            return OK;
        }
        Err(Err(e)) => {
            adb.stop_background_blocking(bg_id);
            remove_reverse_tunnel(&adb, &adb_path, cfg.port, &cfg.serial, scid);
            drop(scid_guard);
            emit_status(session_id, AMIRROR_STATUS_NO_DATA, ERR_IO, &e);
            return ERR_IO;
        }
    };

    if cancelled.load(Ordering::Acquire) {
        adb.stop_background_blocking(bg_id);
        remove_reverse_tunnel(&adb, &adb_path, cfg.port, &cfg.serial, scid);
        drop(scid_guard);
        return OK;
    }

    let _rt_guard = adb.runtime().enter();
    let (writer, ctrl_reader) = split_control_stream(ctrl_sock);

    // Register virtual UHID boot keyboard before any UHID_INPUT frame.
    let should_create_uhid = keyboard_fsm
        .lock()
        .map(|g| g.mode == KB_MODE_UHID)
        .unwrap_or(false);
    let mut uhid_failed_retry = false;
    if should_create_uhid {
        let sent_ok = encode_uhid_create(
            DEFAULT_UHID_KEYBOARD_ID,
            0x18D1,
            0x4EE7,
            "aMirror Keyboard",
            BOOT_KEYBOARD_REPORT_DESC,
        )
        .is_ok_and(|frame| writer.try_send(frame).is_ok());
        if !sent_ok {
            if let Ok(mut g) = keyboard_fsm.lock() {
                let tr = g.apply(KB_EVENT_RUNTIME_UHID_ERR);
                uhid_failed_retry = tr.schedule_uhid_reconnect;
            }
            if let Ok(mut c) = uhid_cache().lock() {
                let _ = c.record_event(&cfg.serial, KB_EVENT_RUNTIME_UHID_ERR);
            }
            if uhid_failed_retry && cfg.auto_reconnect {
                adb.runtime().block_on(writer.shutdown());
                adb.stop_background_blocking(bg_id);
                remove_reverse_tunnel(&adb, &adb_path, cfg.port, &cfg.serial, scid);
                drop(scid_guard);
                spawn_reconnect_loop(ReconnectContext {
                    session_id,
                    cfg,
                    token,
                    cancelled,
                    had_decoded_frame: false,
                    initial_attempts: reconnect_attempts,
                    initial_started_at: reconnect_started_at,
                    uhid_fallback: true,
                });
                return OK;
            }
        }
    }

    let rec_arc: RecordingSlot = Arc::new(Mutex::new(None));
    let stream_cache = Arc::new(Mutex::new(StreamCache {
        codec: stream_codec,
        width: 0,
        height: 0,
        fps: cfg.max_fps.max(1),
        last_config: None,
        last_pts_us: 0,
    }));
    let clip_sync: ClipboardSync = Arc::new((Mutex::new((0u64, None)), Condvar::new()));
    let decoded_frames = Arc::new(AtomicU64::new(0));

    let rec_for_video = Arc::clone(&rec_arc);
    let cache_for_video = Arc::clone(&stream_cache);
    let decoded_for_video = Arc::clone(&decoded_frames);
    let cancelled_for_video = Arc::clone(&cancelled);
    let cfg_for_video = cfg.clone();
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
        let ring_opt = RT_AUDIO_SLOTS.iter().find_map(|slot| {
            if slot.session_id.load(Ordering::Acquire) == session_id {
                slot.storage.get().cloned()
            } else {
                None
            }
        });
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

    // Final cancel check right before publishing ActiveSession (and drop lock BEFORE emitting!).
    let mut abort_session = false;
    let published = if let Ok(mut sessions) = active_sessions().lock() {
        if cancelled.load(Ordering::Acquire) {
            abort_session = true;
            true
        } else {
            sessions.insert(
                session_id,
                ActiveSession {
                    token,
                    writer,
                    scid,
                    bg_id,
                    adb_path,
                    port: cfg.port,
                    serial: cfg.serial,
                    adb,
                    live_scids: live_scids().clone(),
                    tasks,
                    recording: rec_arc,
                    stream_cache,
                    keyboard_fsm,
                    clip_sync,
                    decoded_frames,
                },
            );
            true
        }
    } else {
        false
    };
    if !published {
        return ERR_PANIC;
    }
    if abort_session {
        // Cancel won the race: tear down spawned tasks and tunnel cleanly.
        let taken = active_sessions().lock().ok().and_then(|mut m| {
            if m.get(&session_id).map(|s| s.token) == Some(token) {
                m.remove(&session_id)
            } else {
                None
            }
        });
        if let Some(sess) = taken {
            teardown_session_owned(sess, session_id, false);
        }
        return OK;
    }
    emit_status(session_id, AMIRROR_STATUS_CONNECTED, 0, "connected");
    OK
}

/// Starts a direct `scrcpy-server` 5.0.1 session for `session_id` using the JSON config bytes.
///
/// # Safety
/// `cfg_json` must be valid for reading `cfg_len` bytes when `cfg_len > 0`.
#[no_mangle]
pub unsafe extern "C" fn amirror_session_start(
    session_id: u64,
    cfg_json: *const u8,
    cfg_len: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if cfg_json.is_null() || cfg_len == 0 {
            return ERR_NULL_PTR;
        }
        let Ok(cfg_str) = std::str::from_utf8(std::slice::from_raw_parts(cfg_json, cfg_len)) else {
            return ERR_INVALID_ARG;
        };
        let Ok(cfg) = serde_json::from_str::<SessionStartConfig>(cfg_str) else {
            return ERR_INVALID_ARG;
        };
        let _ = stop_session_internal(session_id);
        let (token, cancelled) = begin_session_token(session_id);
        start_session_attempt(session_id, cfg, token, cancelled, 0, Instant::now())
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_session_stop(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| stop_session_internal(session_id))).unwrap_or(ERR_PANIC)
}

fn fetch_or_snapshot_clipboard(
    writer: &ControlWriterHandle,
    clip_sync: &ClipboardSync,
    timeout: Duration,
) -> Option<String> {
    let (mu, cv) = &**clip_sync;
    let start_seq = {
        let g = mu.lock().ok()?;
        if let Some(ref existing) = g.1 {
            return Some(existing.clone());
        }
        g.0
    };
    if writer
        .try_send(encode_get_clipboard(COPY_KEY_NONE).to_vec())
        .is_err()
    {
        return None;
    }
    let deadline = Instant::now() + timeout;
    let mut g = mu.lock().ok()?;
    while g.0 == start_seq {
        let rem = deadline.saturating_duration_since(Instant::now());
        if rem.is_zero() {
            return None;
        }
        let (next_g, timed_out) = cv.wait_timeout(g, rem).ok()?;
        g = next_g;
        if timed_out.timed_out() && g.0 == start_seq {
            return None;
        }
    }
    g.1.clone()
}

fn dispatch_text_commit(session_id: u64, text: &str) -> i32 {
    let entry = active_sessions().lock().ok().and_then(|m| {
        m.get(&session_id)
            .map(|s| (s.writer.clone(), Arc::clone(&s.clip_sync), Arc::clone(&s.adb)))
    });
    let Some((writer, clip_sync, adb)) = entry else {
        return ERR_NOT_FOUND;
    };
    // For non-ASCII/CJK/>300B, refuse to overwrite an unknown phone clipboard; fetch with 250ms wait.
    let prior = if is_direct_inject_text_safe(text) {
        None
    } else {
        match fetch_or_snapshot_clipboard(&writer, &clip_sync, CLIPBOARD_FETCH_TIMEOUT) {
            Some(p) => Some(p),
            None => {
                emit_status(
                    session_id,
                    AMIRROR_STATUS_TEARDOWN_ERROR,
                    ERR_IO,
                    "Cannot safely paste Unicode text: failed to snapshot existing device clipboard",
                );
                return ERR_IO;
            }
        }
    };
    let seq = NEXT_CLIP_SEQ.fetch_add(2, Ordering::Relaxed);
    let Ok((primary, restore)) = encode_text_commit_frames(text, seq, prior.as_deref()) else {
        return ERR_INVALID_ARG;
    };
    if writer.try_send(primary).is_err() {
        return ERR_RESOURCE_EXHAUSTED;
    }
    if let Some(restore_frame) = restore {
        let _rt_guard = adb.runtime().enter();
        adb.runtime().spawn(async move {
            tokio::time::sleep(CLIPBOARD_RESTORE_DELAY).await;
            let _ = writer.send(restore_frame).await;
        });
    }
    OK
}

/// Submits a POD input event to the session's single-writer control socket.
///
/// # Safety
/// `evt` must be null or point to a valid initialized `AmirrorInputEvent`. For `UHID` and
/// `TEXT_COMMIT` events, `evt.data` must be valid for reading `evt.len` bytes.
#[no_mangle]
pub unsafe extern "C" fn amirror_send_input(evt: *const AmirrorInputEvent) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if evt.is_null() {
            return ERR_NULL_PTR;
        }
        let e = *evt;
        if e.kind == AMIRROR_INPUT_TEXT_COMMIT {
            if e.data.is_null() || e.len == 0 {
                return ERR_INVALID_ARG;
            }
            let Ok(text) = std::str::from_utf8(std::slice::from_raw_parts(e.data, e.len)) else {
                return ERR_INVALID_ARG;
            };
            return dispatch_text_commit(e.session_id, text);
        }
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&e.session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        if e.kind == AMIRROR_INPUT_DISPLAY_ACTION {
            let Ok(frames) = build_nav_display_action_frames(e.action) else {
                return ERR_INVALID_ARG;
            };
            for frame in frames {
                if writer.try_send(frame).is_err() {
                    return ERR_RESOURCE_EXHAUSTED;
                }
            }
            return OK;
        }
        let frame = match e.kind {
            AMIRROR_INPUT_TOUCH => {
                let w = e.arg0.max(1) as u16;
                let h = e.arg1.max(1) as u16;
                let px = (e.x.clamp(0.0, 1.0) * (w as f64)).round() as i32;
                let py = (e.y.clamp(0.0, 1.0) * (h as f64)).round() as i32;
                let pressure = if e.action == 1 { 0.0 } else { 1.0 };
                encode_inject_touch(
                    e.action as u8,
                    0,
                    px,
                    py,
                    w,
                    h,
                    pressure,
                    1,
                    u32::from(e.action != 1),
                )
                .to_vec()
            }
            AMIRROR_INPUT_SCROLL => {
                let w = e.arg0.max(1) as u16;
                let h = e.arg1.max(1) as u16;
                let (px, py) = if !e.data.is_null() && e.len >= 8 {
                    let b = std::slice::from_raw_parts(e.data, 8);
                    let rx = i32::from_le_bytes([b[0], b[1], b[2], b[3]]).clamp(0, w as i32);
                    let ry = i32::from_le_bytes([b[4], b[5], b[6], b[7]]).clamp(0, h as i32);
                    (rx, ry)
                } else {
                    ((w as i32) / 2, (h as i32) / 2)
                };
                encode_inject_scroll(px, py, w, h, e.x as f32, e.y as f32, 0).to_vec()
            }
            AMIRROR_INPUT_KEYCODE => {
                encode_inject_keycode(e.action as u8, e.arg0 as u32, 0, e.arg1 as u32).to_vec()
            }
            AMIRROR_INPUT_UHID => {
                if e.data.is_null() || e.len == 0 {
                    return ERR_INVALID_ARG;
                }
                let report = std::slice::from_raw_parts(e.data, e.len);
                match encode_uhid_input(e.arg0 as u16, report) {
                    Ok(v) => v,
                    Err(_) => return ERR_INVALID_ARG,
                }
            }
            _ => return ERR_INVALID_ARG,
        };
        if writer.try_send(frame).is_ok() {
            OK
        } else {
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_session_set_screen_power(session_id: u64, on: u8) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        if writer.try_send(encode_set_display_power(on != 0).to_vec()).is_ok() {
            OK
        } else {
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

/// Starts streaming fMP4 recording to the UTF-8 path at `(path_utf8, path_len)`.
/// Verifies active session existence BEFORE opening/truncating the destination file.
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
        let file = match File::create(&path) {
            Ok(f) => f,
            Err(_) => return ERR_IO,
        };
        let cache = cache_arc
            .lock()
            .map(|g| g.clone())
            .unwrap_or(StreamCache {
                codec: StreamCodec::H264,
                width: 1920,
                height: 1080,
                fps: 60,
                last_config: None,
                last_pts_us: 0,
            });
        let w = if cache.width > 0 {
            cache.width.min(u16::MAX as u32) as u16
        } else {
            1920
        };
        let h = if cache.height > 0 {
            cache.height.min(u16::MAX as u32) as u16
        } else {
            1080
        };
        let mut sink = RecordingSink::new(cache.codec, w, h, cache.fps, BufWriter::new(file));
        if let Some(cfg_bytes) = cache.last_config.as_deref() {
            if sink.seed_config(cache.codec, cfg_bytes).is_err() {
                return ERR_IO;
            }
        }
        let rc = if let Ok(mut g) = rec_arc.lock() {
            *g = Some((path, sink));
            OK
        } else {
            ERR_PANIC
        };
        rc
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

/// Sends `SET_CLIPBOARD` over the active session's in-process control socket.
///
/// # Safety
/// When `len > 0`, `utf8` must be valid for reading `len` bytes.
#[no_mangle]
pub unsafe extern "C" fn amirror_session_set_clipboard(
    session_id: u64,
    seq: u64,
    paste: u8,
    utf8: *const u8,
    len: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if len > 0 && utf8.is_null() {
            return ERR_NULL_PTR;
        }
        let bytes = if len == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(utf8, len)
        };
        let Ok(text) = std::str::from_utf8(bytes) else {
            return ERR_INVALID_ARG;
        };
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        let Ok(frame) = amirror_proto::scrcpy_msg::encode_set_clipboard(seq, paste != 0, text)
        else {
            return ERR_INVALID_ARG;
        };
        if writer.try_send(frame).is_ok() {
            OK
        } else {
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_session_get_clipboard(session_id: u64, copy_key: u8) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        let frame = encode_get_clipboard(copy_key).to_vec();
        if writer.try_send(frame).is_ok() {
            OK
        } else {
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

/// Sends Unicode/CJK-safe text over the active session's in-process control socket.
///
/// # Safety
/// When `len > 0`, `utf8` must be valid for reading `len` bytes.
#[no_mangle]
pub unsafe extern "C" fn amirror_session_inject_text(
    session_id: u64,
    utf8: *const u8,
    len: usize,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if len > 0 && utf8.is_null() {
            return ERR_NULL_PTR;
        }
        let bytes = if len == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(utf8, len)
        };
        let Ok(text) = std::str::from_utf8(bytes) else {
            return ERR_INVALID_ARG;
        };
        dispatch_text_commit(session_id, text)
    }))
    .unwrap_or(ERR_PANIC)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Barrier;

    #[test]
    fn nav_display_actions_emit_down_then_up() {
        let back = build_nav_display_action_frames(0).expect("back");
        assert_eq!(back.len(), 2);
        assert_eq!(back[0][1], 0);
        assert_eq!(back[1][1], 1);

        let home = build_nav_display_action_frames(1).expect("home");
        assert_eq!(home.len(), 2);
        assert_eq!(home[0][1], 0);
        assert_eq!(home[1][1], 1);
        assert_eq!(u32::from_be_bytes(home[0][2..6].try_into().unwrap()), 3);

        let recents = build_nav_display_action_frames(2).expect("recents");
        assert_eq!(recents.len(), 2);
        assert_eq!(recents[0][1], 0);
        assert_eq!(recents[1][1], 1);
        assert_eq!(u32::from_be_bytes(recents[0][2..6].try_into().unwrap()), 187);
    }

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

    #[test]
    fn callback_drain_waits_for_in_flight_and_allows_reentrant_unregister() {
        let sid = 880_001u64;
        let entered = Arc::new(Barrier::new(2));
        let cb_exited = Arc::new(AtomicBool::new(false));
        let drain_done = Arc::new(AtomicBool::new(false));

        unsafe extern "C" fn blocking_cb(
            sid: u64,
            _ev: u32,
            _code: i32,
            _msg: *const u8,
            _len: usize,
            ud: *mut core::ffi::c_void,
        ) {
            let state = &*(ud as *const (Arc<Barrier>, Arc<AtomicBool>, bool));
            state.0.wait();
            if state.2 {
                // Re-entrant unregister inside callback MUST NOT deadlock!
                amirror_set_status_callback(sid, None, ptr::null_mut());
            } else {
                std::thread::sleep(Duration::from_millis(80));
            }
            state.1.store(true, Ordering::Release);
        }

        // Case A: unregister waits until in-flight callback exits
        let state_a = Box::new((Arc::clone(&entered), Arc::clone(&cb_exited), false));
        let ud_a = &*state_a as *const _ as *mut core::ffi::c_void;
        assert_eq!(amirror_set_status_callback(sid, Some(blocking_cb), ud_a), OK);
        let t = std::thread::spawn(move || emit_status(sid, 1, 0, "hi"));
        entered.wait();
        let d_flag = Arc::clone(&drain_done);
        let u = std::thread::spawn(move || {
            amirror_set_status_callback(sid, None, ptr::null_mut());
            d_flag.store(true, Ordering::Release);
        });
        u.join().expect("unregister join");
        assert!(
            cb_exited.load(Ordering::Acquire),
            "unregister MUST wait for in-flight callback exit"
        );
        assert!(drain_done.load(Ordering::Acquire));
        t.join().expect("emitter join");

        // Case B: re-entrant unregister inside callback returns immediately without deadlock
        let entered_b = Arc::new(Barrier::new(2));
        let exited_b = Arc::new(AtomicBool::new(false));
        let state_b = Box::new((Arc::clone(&entered_b), Arc::clone(&exited_b), true));
        let ud_b = &*state_b as *const _ as *mut core::ffi::c_void;
        assert_eq!(amirror_set_status_callback(sid, Some(blocking_cb), ud_b), OK);
        let t2 = std::thread::spawn(move || emit_status(sid, 1, 0, "reenter"));
        entered_b.wait();
        t2.join().expect("reentrant callback must not deadlock");
        assert!(exited_b.load(Ordering::Acquire));
    }

    #[test]
    fn close_during_connect_cancels_before_publishing_session() {
        let rt = tokio::runtime::Runtime::new().expect("rt");
        let listener = rt.block_on(TcpListener::bind("127.0.0.1:0")).expect("bind");
        let (_token, flag) = begin_session_token(880_002);
        let f_cancel = Arc::clone(&flag);
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(50));
            cancel_session_token(880_002);
        });
        let _guard = rt.enter();
        let res = accept_cancellable(&listener, Duration::from_secs(5), &f_cancel);
        assert!(matches!(res, Err(Ok(()))), "expected immediate cancellation");
        assert!(flag.load(Ordering::Acquire));
        assert!(active_sessions().lock().unwrap().get(&880_002).is_none());
    }

    #[test]
    fn stale_pending_reconnect_cancelled_on_stop() {
        let sid = 880_003u64;
        let (_token, flag) = begin_session_token(sid);
        let f2 = Arc::clone(&flag);
        let start = Instant::now();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(50));
            stop_session_internal(sid);
        });
        let completed = sleep_cancellable(15, &f2);
        assert!(!completed);
        assert!(start.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn healthy_601s_session_resets_reconnect_deadline_window() {
        let t0 = Instant::now();
        let t_601 = t0 + Duration::from_secs(601);
        // Unhealthy session past 600s stops reconnecting
        let (_, _, _, retry_unhealthy) = next_reconnect_state(false, 4, t0, t_601, false);
        assert!(!retry_unhealthy);
        // Healthy session (decoded at least 1 frame) that drops at 601s gets a fresh 600s window & attempts=0->1
        let (next_attempts, next_started, delay, retry_healthy) =
            next_reconnect_state(true, 4, t0, t_601, false);
        assert!(retry_healthy);
        assert_eq!(next_attempts, 1);
        assert_eq!(delay, 1);
        assert_eq!(next_started, t_601);
    }

    #[test]
    fn audio_ring_cleared_on_session_stop_and_start() {
        let sid = 880_004u64;
        let (slot_idx, ring) = claim_rt_audio_slot(sid).expect("slot");
        ring.write_interleaved(&[0.5, -0.5, 0.25, -0.25]);
        assert_eq!(ring.available_samples(), 4);
        stop_session_internal(sid);
        assert_eq!(ring.available_samples(), 0);
        ring.write_interleaved(&[0.75, -0.75]);
        assert_eq!(ring.available_samples(), 2);
        let _ = begin_session_token(sid);
        assert_eq!(ring.available_samples(), 0);
        release_rt_audio_slot(slot_idx, sid);
    }

    #[test]
    fn cjk_commit_waits_for_clipboard_snapshot_and_aborts_if_unavailable() {
        let rt = tokio::runtime::Runtime::new().expect("rt");
        let _g = rt.enter();
        let listener = rt.block_on(TcpListener::bind("127.0.0.1:0")).expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = rt.spawn(async move {
            let (mut sock, _) = listener.accept().await.expect("accept");
            use tokio::io::AsyncReadExt;
            let mut got = [0u8; 2];
            sock.read_exact(&mut got).await.expect("GET_CLIPBOARD");
            assert_eq!(got, [8, 0]);
            tokio::time::sleep(Duration::from_millis(400)).await;
        });
        let client = rt.block_on(tokio::net::TcpStream::connect(addr)).expect("connect");
        let (writer, _reader) = split_control_stream(client);
        let clip_sync: ClipboardSync = Arc::new((Mutex::new((0u64, None)), Condvar::new()));
        // Timeout -> returns None (must NOT overwrite device clipboard silently!)
        assert!(fetch_or_snapshot_clipboard(&writer, &clip_sync, Duration::from_millis(80)).is_none());

        // When device replies promptly -> returns exact prior clipboard!
        let sync2: ClipboardSync = Arc::new((Mutex::new((0u64, None)), Condvar::new()));
        let sync_reply = Arc::clone(&sync2);
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(30));
            let (mu, cv) = &*sync_reply;
            let mut g = mu.lock().unwrap();
            g.0 += 1;
            g.1 = Some("existing-clip".to_string());
            cv.notify_all();
        });
        assert_eq!(
            fetch_or_snapshot_clipboard(&writer, &sync2, Duration::from_millis(250)).as_deref(),
            Some("existing-clip")
        );
        rt.block_on(writer.shutdown());
        server.abort();
    }
}

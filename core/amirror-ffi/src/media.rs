//! Zero-copy `amirror_media_*` data-plane runtime, lock-free RT audio slots,
//! and direct `scrcpy-server` 5.0.1 session controller.

use amirror_adb::{AdbClient, AdbRequest};
use amirror_proto::scrcpy_msg::{
    encode_back_or_screen_on, encode_collapse_panels, encode_expand_notification_panel,
    encode_inject_keycode, encode_inject_scroll, encode_inject_touch, encode_rotate_device,
    encode_set_display_power, encode_uhid_input, ScrcpyDeviceMessage,
};
use amirror_scrcpy::{
    audio_support_status, run_device_msg_reader, run_video_reader, split_control_stream,
    verify_file_sha256, AudioStatus, ControlWriterHandle, DeviceReaderExit, LiveScidSet,
    RecordingSink, ServerLaunchConfig, StreamCodec, VideoCodecArg, VideoFrameMeta,
    PINNED_SCRCPY_SERVER_SHA256,
};
use core_rt::{SpscAudioRing, DEFAULT_RAMP_FRAMES, DEFAULT_STEREO_SAMPLES};
use serde::Deserialize;
use std::collections::BTreeMap;
use std::fs::File;
use std::io::BufWriter;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicPtr, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;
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

pub type AmirrorVideoCallback = Option<unsafe extern "C" fn(*const AmirrorVideoPacket, *mut core::ffi::c_void)>;
pub type AmirrorStatusCallback = Option<
    unsafe extern "C" fn(u64, u32, i32, *const u8, usize, *mut core::ffi::c_void),
>;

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

pub fn claim_rt_audio_slot(session_id: u64) -> Option<(usize, Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>)> {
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
// Per-session callback & active direct-scrcpy session registry
// ---------------------------------------------------------------------------

type RecordingSlot = Arc<Mutex<Option<(PathBuf, RecordingSink<BufWriter<File>>)>>>;

struct ActiveSession {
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
}

static VIDEO_CBS: OnceLock<Mutex<BTreeMap<u64, VideoCbEntry>>> = OnceLock::new();
static STATUS_CBS: OnceLock<Mutex<BTreeMap<u64, StatusCbEntry>>> = OnceLock::new();
static ACTIVE_SESSIONS: OnceLock<Mutex<BTreeMap<u64, ActiveSession>>> = OnceLock::new();
static LIVE_SCIDS: OnceLock<LiveScidSet> = OnceLock::new();
static NEXT_SCID: AtomicU64 = AtomicU64::new(0x414D_0001);

fn video_cbs() -> &'static Mutex<BTreeMap<u64, VideoCbEntry>> {
    VIDEO_CBS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn status_cbs() -> &'static Mutex<BTreeMap<u64, StatusCbEntry>> {
    STATUS_CBS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn active_sessions() -> &'static Mutex<BTreeMap<u64, ActiveSession>> {
    ACTIVE_SESSIONS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn live_scids() -> &'static LiveScidSet {
    LIVE_SCIDS.get_or_init(LiveScidSet::default)
}

fn emit_status(session_id: u64, kind: u32, code: i32, msg: &str) {
    let entry = status_cbs()
        .lock()
        .ok()
        .and_then(|m| m.get(&session_id).copied());
    if let Some(StatusCbEntry { cb: Some(func), user_data }) = entry {
        let bytes = msg.as_bytes();
        unsafe {
            func(
                session_id,
                kind,
                code,
                if bytes.is_empty() { ptr::null() } else { bytes.as_ptr() },
                bytes.len(),
                user_data as *mut core::ffi::c_void,
            );
        }
    }
}

fn emit_video_frame(meta: VideoFrameMeta, payload: &[u8]) {
    let entry = video_cbs()
        .lock()
        .ok()
        .and_then(|m| m.get(&meta.session_id).copied());
    if let Some(VideoCbEntry { cb: Some(func), user_data }) = entry {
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
            func(&pkt, user_data as *mut core::ffi::c_void);
        }
    }
}

pub fn cleanup_session_media(session_id: u64) {
    let _ = stop_session_internal(session_id);
    if let Ok(mut vc) = video_cbs().lock() {
        vc.remove(&session_id);
    }
    if let Ok(mut sc) = status_cbs().lock() {
        sc.remove(&session_id);
    }
}

#[derive(Deserialize)]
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
    display_id: u32,
    #[serde(default)]
    stay_awake: bool,
    #[serde(default)]
    power_off_on_close: bool,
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

fn stop_session_internal(session_id: u64) -> i32 {
    let taken = active_sessions()
        .lock()
        .ok()
        .and_then(|mut m| m.remove(&session_id));
    let Some(mut sess) = taken else {
        return OK;
    };
    let rt = sess.adb.runtime();
    rt.block_on(sess.writer.shutdown());
    for task in sess.tasks.drain(..) {
        task.abort();
    }
    sess.adb.stop_background_blocking(sess.bg_id);
    let _ = finalize_recording_arc(&sess.recording, session_id);
    let abstract_name = format!("localabstract:scrcpy_{:08x}", sess.scid);
    let req = AdbRequest {
        adb_path: sess.adb_path,
        host: "127.0.0.1".to_string(),
        port: sess.port,
        pin_host: true,
        args: vec![
            "-s".to_string(),
            sess.serial,
            "reverse".to_string(),
            "--remove".to_string(),
            abstract_name,
        ],
        stdin_data: None,
        timeout: Duration::from_secs(5),
        max_output_bytes: 8 * 1024,
    };
    let _ = sess.adb.exec_blocking(&req);
    let _ = sess.live_scids.contains(sess.scid);
    emit_status(session_id, AMIRROR_STATUS_DISCONNECTED, 0, "disconnected");
    OK
}

fn finalize_recording_arc(rec_arc: &RecordingSlot, session_id: u64) -> i32 {
    let taken = rec_arc.lock().ok().and_then(|mut g| g.take());
    let Some((path, mut sink)) = taken else {
        return OK;
    };
    let _ = sink.finish();
    drop(sink);
    let mut file = match File::open(&path) {
        Ok(f) => f,
        Err(e) => {
            emit_status(session_id, AMIRROR_STATUS_RECORDING_CORRUPT, ERR_IO, &e.to_string());
            return ERR_IO;
        }
    };
    match amirror_proto::mp4::verify_mp4_reader(&mut file) {
        Ok(rep) => match rep.class {
            amirror_proto::mp4::RecordingClass::Complete => {
                emit_status(session_id, AMIRROR_STATUS_RECORDING_SAVED, 0, &path.to_string_lossy());
                OK
            }
            amirror_proto::mp4::RecordingClass::PartialRecoverable => {
                emit_status(
                    session_id,
                    AMIRROR_STATUS_RECORDING_PARTIAL,
                    1,
                    &path.to_string_lossy(),
                );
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
                emit_status(
                    session_id,
                    AMIRROR_STATUS_RECORDING_CORRUPT,
                    ERR_IO,
                    &path.to_string_lossy(),
                );
                ERR_IO
            }
        },
        Err(e) => {
            emit_status(session_id, AMIRROR_STATUS_RECORDING_CORRUPT, ERR_IO, &e.to_string());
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

#[no_mangle]
pub extern "C" fn amirror_set_video_callback(
    session_id: u64,
    cb: AmirrorVideoCallback,
    user_data: *mut core::ffi::c_void,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if let Ok(mut m) = video_cbs().lock() {
            if cb.is_some() {
                m.insert(
                    session_id,
                    VideoCbEntry {
                        cb,
                        user_data: user_data as usize,
                    },
                );
            } else {
                m.remove(&session_id);
            }
            OK
        } else {
            ERR_PANIC
        }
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
        if let Ok(mut m) = status_cbs().lock() {
            if cb.is_some() {
                m.insert(
                    session_id,
                    StatusCbEntry {
                        cb,
                        user_data: user_data as usize,
                    },
                );
            } else {
                m.remove(&session_id);
            }
            OK
        } else {
            ERR_PANIC
        }
    }))
    .unwrap_or(ERR_PANIC)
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
        let Some(adb) = lookup_adb_client(session_id) else {
            return ERR_NOT_FOUND;
        };
        let expected_sha = cfg
            .expected_jar_sha256
            .as_deref()
            .unwrap_or(PINNED_SCRCPY_SERVER_SHA256);
        if let Err(err) = verify_file_sha256(Path::new(&cfg.server_jar_path), expected_sha) {
            emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_INVALID_ARG, &err);
            return ERR_INVALID_ARG;
        }
        let video_codec = match cfg.video_codec.as_str() {
            "h265" | "hevc" => VideoCodecArg::H265,
            _ => VideoCodecArg::H264,
        };
        let scid = (NEXT_SCID.fetch_add(1, Ordering::Relaxed) & 0x7FFF_FFFF) as u32;
        let mut launch = ServerLaunchConfig::new(scid);
        launch.video_codec = video_codec;
        launch.max_size = cfg.max_size;
        launch.max_fps = cfg.max_fps;
        launch.video_bit_rate = cfg.video_bit_rate;
        let want_audio = cfg.audio_enabled && matches!(audio_support_status(), AudioStatus::Supported);
        if cfg.audio_enabled && !want_audio {
            emit_status(
                session_id,
                AMIRROR_STATUS_AUDIO_UNSUPPORTED,
                0,
                "audio-opus feature disabled; continuing video-only",
            );
        }
        launch.audio_enabled = want_audio;
        launch.display_id = cfg.display_id;
        launch.stay_awake = cfg.stay_awake;
        launch.power_off_on_close = cfg.power_off_on_close;
        if let Err(e) = launch.validate() {
            emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_INVALID_ARG, e);
            return ERR_INVALID_ARG;
        }
        let shell_args = match launch.to_adb_shell_args(&cfg.serial) {
            Ok(a) => a,
            Err(e) => return {
                emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_INVALID_ARG, e);
                ERR_INVALID_ARG
            },
        };

        let _ = stop_session_internal(session_id);
        emit_status(session_id, AMIRROR_STATUS_CONNECTING, 0, "connecting");

        let push_req = AdbRequest {
            adb_path: PathBuf::from(&cfg.adb_path),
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

        let listener = match adb.runtime().block_on(TcpListener::bind("127.0.0.1:0")) {
            Ok(l) => l,
            Err(e) => {
                emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_IO, &e.to_string());
                return ERR_IO;
            }
        };
        let local_port = match listener.local_addr() {
            Ok(a) => a.port(),
            Err(e) => {
                emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_IO, &e.to_string());
                return ERR_IO;
            }
        };

        let rev_req = AdbRequest {
            adb_path: PathBuf::from(&cfg.adb_path),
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
            emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_IO, "adb reverse failed");
            return ERR_IO;
        }

        let scid_guard = live_scids().register(scid);
        let svr_req = AdbRequest {
            adb_path: PathBuf::from(&cfg.adb_path),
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
                drop(scid_guard);
                emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_IO, &e);
                return ERR_IO;
            }
        };

        let accept_res = adb.runtime().block_on(async {
            let v = tokio::time::timeout(Duration::from_secs(12), listener.accept()).await;
            let video_sock = v.map_err(|_| "video accept timeout")?.map_err(|e| e.to_string())?.0;
            let audio_sock = if want_audio {
                Some(
                    tokio::time::timeout(Duration::from_secs(5), listener.accept())
                        .await
                        .map_err(|_| "audio accept timeout")?
                        .map_err(|e| e.to_string())?
                        .0,
                )
            } else {
                None
            };
            let ctrl_sock = tokio::time::timeout(Duration::from_secs(5), listener.accept())
                .await
                .map_err(|_| "control accept timeout")?
                .map_err(|e| e.to_string())?
                .0;
            Ok::<_, String>((video_sock, audio_sock, ctrl_sock))
        });

        let (video_sock, audio_sock, ctrl_sock) = match accept_res {
            Ok(s) => s,
            Err(e) => {
                adb.stop_background_blocking(bg_id);
                drop(scid_guard);
                emit_status(session_id, AMIRROR_STATUS_NO_DATA, ERR_IO, &e);
                return ERR_IO;
            }
        };

        let _rt_guard = adb.runtime().enter();
        let (writer, ctrl_reader) = split_control_stream(ctrl_sock);
        let rec_arc: RecordingSlot = Arc::new(Mutex::new(None));
        let rec_for_video = Arc::clone(&rec_arc);
        let mut tasks = Vec::new();
        let video_task = adb.runtime().spawn(async move {
            let _guard = scid_guard;
            let exit = run_video_reader(session_id, video_sock, |meta, data| {
                if let Ok(mut g) = rec_for_video.lock() {
                    if let Some((_, sink)) = g.as_mut() {
                        let _ = sink.push_packet(
                            meta.codec,
                            data,
                            (meta.flags & 1) != 0,
                            (meta.flags & 2) != 0,
                        );
                    }
                }
                emit_video_frame(meta, data);
            })
            .await;
            emit_status(
                session_id,
                AMIRROR_STATUS_DISCONNECTED,
                0,
                &format!("video_exit:{exit:?}"),
            );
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
                    let Ok(mut decoder) = amirror_scrcpy::OpusRingDecoder::new(ring) else {
                        emit_status(
                            session_id,
                            AMIRROR_STATUS_AUDIO_UNSUPPORTED,
                            0,
                            "opus decoder initialization failed; continuing video-only",
                        );
                        return;
                    };
                    let mut cid = [0u8; 4];
                    if asock.read_exact(&mut cid).await.is_err()
                        || u32::from_be_bytes(cid) != amirror_scrcpy::CODEC_ID_OPUS
                    {
                        emit_status(
                            session_id,
                            AMIRROR_STATUS_AUDIO_UNSUPPORTED,
                            0,
                            "audio stream disabled or non-Opus codec",
                        );
                        return;
                    }
                    let mut hdr = [0u8; 12];
                    let mut pkt = Vec::<u8>::with_capacity(2048);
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
                            amirror_proto::reconnect::ScrcpyV5VideoHeader::SessionMeta { .. } => {}
                            amirror_proto::reconnect::ScrcpyV5VideoHeader::InvalidSize(_) => break,
                        }
                    }
                }));
            }
        }

        let ctrl_writer_for_teardown = writer.clone();
        let ctrl_task = adb.runtime().spawn(async move {
            let exit = run_device_msg_reader(ctrl_reader, |msg| {
                if let ScrcpyDeviceMessage::Clipboard(text) = msg {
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

        if let Ok(mut sessions) = active_sessions().lock() {
            sessions.insert(
                session_id,
                ActiveSession {
                    writer,
                    scid,
                    bg_id,
                    adb_path: PathBuf::from(cfg.adb_path),
                    port: cfg.port,
                    serial: cfg.serial,
                    adb,
                    live_scids: live_scids().clone(),
                    tasks,
                    recording: rec_arc,
                },
            );
            emit_status(session_id, AMIRROR_STATUS_CONNECTED, 0, "connected");
            OK
        } else {
            ERR_PANIC
        }
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_session_stop(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| stop_session_internal(session_id))).unwrap_or(ERR_PANIC)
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
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&e.session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        let frame = match e.kind {
            AMIRROR_INPUT_TOUCH => {
                let w = e.arg0.max(1) as u16;
                let h = e.arg1.max(1) as u16;
                let px = (e.x.clamp(0.0, 1.0) * (w as f64)).round() as i32;
                let py = (e.y.clamp(0.0, 1.0) * (h as f64)).round() as i32;
                let pressure = if e.action == 1 { 0.0 } else { 1.0 };
                encode_inject_touch(e.action as u8, 0, px, py, w, h, pressure, 1, u32::from(e.action != 1))
                    .to_vec()
            }
            AMIRROR_INPUT_SCROLL => {
                let w = e.arg0.max(1) as u16;
                let h = e.arg1.max(1) as u16;
                let px = (w as i32) / 2;
                let py = (h as i32) / 2;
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
            AMIRROR_INPUT_TEXT_COMMIT => {
                if e.data.is_null() || e.len == 0 {
                    return ERR_INVALID_ARG;
                }
                let Ok(text) = std::str::from_utf8(std::slice::from_raw_parts(e.data, e.len)) else {
                    return ERR_INVALID_ARG;
                };
                match amirror_proto::scrcpy_msg::encode_inject_text(text) {
                    Ok(v) => v,
                    Err(_) => return ERR_INVALID_ARG,
                }
            }
            AMIRROR_INPUT_DISPLAY_ACTION => match e.action {
                0 => encode_back_or_screen_on(0).to_vec(),
                1 => encode_inject_keycode(0, 3, 0, 0).to_vec(), // HOME down
                2 => encode_inject_keycode(0, 187, 0, 0).to_vec(), // APP_SWITCH down
                3 => encode_expand_notification_panel().to_vec(),
                4 => encode_collapse_panels().to_vec(),
                5 => encode_rotate_device().to_vec(),
                _ => return ERR_INVALID_ARG,
            },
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
        let Ok(path_str) = std::str::from_utf8(std::slice::from_raw_parts(path_utf8, path_len)) else {
            return ERR_INVALID_ARG;
        };
        let path = PathBuf::from(path_str);
        let file = match File::create(&path) {
            Ok(f) => f,
            Err(_) => return ERR_IO,
        };
        let rec_arc = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| Arc::clone(&s.recording)));
        let Some(rec_arc) = rec_arc else {
            return ERR_NOT_FOUND;
        };
        let sink = RecordingSink::new(StreamCodec::H264, 1920, 1080, 60, BufWriter::new(file));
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
        finalize_recording_arc(&rec_arc, session_id)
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
        let Ok(frame) = amirror_proto::scrcpy_msg::encode_set_clipboard(seq, paste != 0, text) else {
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
        let frame = amirror_proto::scrcpy_msg::encode_get_clipboard(copy_key).to_vec();
        if writer.try_send(frame).is_ok() {
            OK
        } else {
            ERR_RESOURCE_EXHAUSTED
        }
    }))
    .unwrap_or(ERR_PANIC)
}

/// Sends `INJECT_TEXT` over the active session's in-process control socket.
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
        let writer = active_sessions()
            .lock()
            .ok()
            .and_then(|m| m.get(&session_id).map(|s| s.writer.clone()));
        let Some(writer) = writer else {
            return ERR_NOT_FOUND;
        };
        let Ok(frame) = amirror_proto::scrcpy_msg::encode_inject_text(text) else {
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

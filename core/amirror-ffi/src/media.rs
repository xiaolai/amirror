//! Direct `scrcpy-server` 5.0.1 session lifecycle, cancellable connect, and reconnect loop.

pub use crate::media_callbacks::{
    amirror_audio_set_gain, amirror_audio_set_muted, amirror_set_effect_wakeup,
    amirror_set_status_callback, amirror_set_video_callback, claim_rt_audio_slot,
    clear_rt_audio_ring, release_rt_audio_slot, rt_audio_read_lockfree,
    rt_audio_set_gain_lockfree, rt_audio_set_muted_lockfree, AmirrorEffectWakeup,
    AmirrorInputEvent, AmirrorStatusCallback, AmirrorVideoCallback, AmirrorVideoPacket,
    MAX_RT_AUDIO_SLOTS,
};
use crate::media_callbacks::{clear_session_callbacks, emit_status};
pub use crate::media_input::{
    amirror_send_input, amirror_session_get_clipboard, amirror_session_inject_text,
    amirror_session_keyboard_mode, amirror_session_set_clipboard,
    amirror_session_set_clipboard_privacy, amirror_session_set_screen_power,
};
use crate::media_input::{probe_device_uhid, ClipboardSync, ClipboardSyncState};
pub use crate::media_recording::{amirror_session_start_recording, amirror_session_stop_recording};
use crate::media_recording::{finalize_recording_arc, new_recording_slot, RecordingSlot, StreamCache};
use amirror_adb::{AdbClient, AdbRequest};
use amirror_proto::keyboard::{
    KeyboardModeFsm, UhidSupportCache, BOOT_KEYBOARD_REPORT_DESC, DEFAULT_UHID_KEYBOARD_ID,
    KB_EVENT_PROBE_FAIL, KB_EVENT_PROBE_OK, KB_EVENT_RUNTIME_UHID_ERR, KB_MODE_UHID,
    UHID_CACHE_UNKNOWN,
};
use amirror_proto::reconnect::{
    reconnect_backoff_secs, reconnect_decision, reconnect_next_attempts,
    RECONNECT_EVENT_FIRST_DECODED_FRAME, RECONNECT_EVENT_RETRY_FAILED,
    RECONNECT_EVENT_UHID_FALLBACK_RETRY, RECONNECT_RETRY_UHID_FALLBACK,
    RECONNECT_STOP_DEADLINE_EXCEEDED,
};
use amirror_proto::scrcpy_msg::encode_uhid_create;
use amirror_scrcpy::{
    active_audio_codec, split_control_stream, verify_file_sha256, CameraFacingArg,
    ControlWriterHandle, LiveScidSet, ServerLaunchConfig, StreamCodec, VideoCodecArg,
    VideoSourceArg, PINNED_SCRCPY_SERVER_SHA256, WATCHDOG_HEARTBEAT_INTERVAL_SECS,
    WATCHDOG_HEARTBEAT_PAYLOAD, WATCHDOG_TIMEOUT_SECS,
};
use serde::Deserialize;
use std::collections::BTreeMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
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
pub const AMIRROR_CODEC_JPEG: u8 = 2;

pub const AMIRROR_VIDEO_FLAG_NONE: u8 = 0;
pub const AMIRROR_VIDEO_FLAG_CONFIG: u8 = 1 << 0;
pub const AMIRROR_VIDEO_FLAG_KEYFRAME: u8 = 1 << 1;
pub const AMIRROR_VIDEO_FLAG_CAST_CONTROL: u8 = 1 << 2;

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

pub(crate) const FIRST_FRAME_TIMEOUT: Duration = Duration::from_secs(10);

pub(crate) struct ActiveSession {
    pub(crate) token: u64,
    pub(crate) writer: Option<ControlWriterHandle>,
    pub(crate) scid: u32,
    pub(crate) bg_id: u64,
    pub(crate) adb_path: PathBuf,
    pub(crate) port: u16,
    pub(crate) serial: String,
    pub(crate) remote_jar_path: String,
    pub(crate) adb: Arc<AdbClient>,
    live_scids: LiveScidSet,
    pub(crate) tasks: Vec<JoinHandle<()>>,
    pub(crate) recording: RecordingSlot,
    pub(crate) stream_cache: Arc<Mutex<StreamCache>>,
    pub(crate) keyboard_fsm: Arc<Mutex<KeyboardModeFsm>>,
    pub(crate) clip_sync: ClipboardSync,
    pub(crate) flex_resize_gen: Arc<AtomicU64>,
    decoded_frames: Arc<AtomicU64>,
}

struct SessionLifecycle {
    token: u64,
    cancelled: Arc<AtomicBool>,
    released: bool,
}

type CancelFlagMap = Mutex<BTreeMap<u64, SessionLifecycle>>;

pub(crate) struct ReconnectContext {
    pub(crate) session_id: u64,
    pub(crate) cfg: SessionStartConfig,
    pub(crate) token: u64,
    pub(crate) cancelled: Arc<AtomicBool>,
    pub(crate) had_decoded_frame: bool,
    pub(crate) initial_attempts: u64,
    pub(crate) initial_started_at: Instant,
    pub(crate) uhid_fallback: bool,
}

struct PendingFinalize {
    id: u64,
    done: Arc<(Mutex<bool>, Condvar)>,
}

pub(crate) struct PendingFinalizeGuard {
    session_id: u64,
    id: u64,
    done: Arc<(Mutex<bool>, Condvar)>,
    finished: bool,
}

impl PendingFinalizeGuard {
    #[cfg(test)]
    pub(crate) fn waiter_count(&self) -> usize {
        // Subtract the guard itself and the map entry; remaining refs belong to active waiters.
        Arc::strong_count(&self.done).saturating_sub(2)
    }

    #[cfg(test)]
    pub(crate) fn finish(mut self) {
        self.complete();
    }

    fn complete(&mut self) {
        if self.finished {
            return;
        }
        self.finished = true;
        {
            let mut map = pending_finalizations()
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(list) = map.get_mut(&self.session_id) {
                list.retain(|e| e.id != self.id);
                if list.is_empty() {
                    map.remove(&self.session_id);
                }
            }
        }
        // `done.0` is a leaf lock; never hold registry locks when notifying waiters.
        let mut flag = self.done.0.lock().unwrap_or_else(|e| e.into_inner());
        *flag = true;
        self.done.1.notify_all();
    }
}

impl Drop for PendingFinalizeGuard {
    fn drop(&mut self) {
        self.complete();
    }
}

static ACTIVE_SESSIONS: OnceLock<Mutex<BTreeMap<u64, ActiveSession>>> = OnceLock::new();
static CANCEL_FLAGS: OnceLock<CancelFlagMap> = OnceLock::new();
static PENDING_FINALIZATIONS: OnceLock<Mutex<BTreeMap<u64, Vec<PendingFinalize>>>> =
    OnceLock::new();
static CHILD_AUDIO_SLOTS: OnceLock<Mutex<BTreeMap<u64, usize>>> = OnceLock::new();
static UHID_CACHE: OnceLock<Mutex<UhidSupportCache>> = OnceLock::new();
static LIVE_SCIDS: OnceLock<LiveScidSet> = OnceLock::new();
static NEXT_SCID: OnceLock<AtomicU64> = OnceLock::new();
static NEXT_SESSION_TOKEN: AtomicU64 = AtomicU64::new(1);
static NEXT_FINALIZE_ID: AtomicU64 = AtomicU64::new(1);

// Global lock order: `cancel_flags()` -> `active_sessions()` -> `pending_finalizations()`.
// Waiters MUST join `done` condvars strictly outside all three registry locks.
pub(crate) fn active_sessions() -> &'static Mutex<BTreeMap<u64, ActiveSession>> {
    ACTIVE_SESSIONS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn cancel_flags() -> &'static CancelFlagMap {
    CANCEL_FLAGS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
fn pending_finalizations() -> &'static Mutex<BTreeMap<u64, Vec<PendingFinalize>>> {
    PENDING_FINALIZATIONS.get_or_init(|| Mutex::new(BTreeMap::new()))
}

fn register_pending_finalize_locked(session_id: u64) -> Option<PendingFinalizeGuard> {
    let id = NEXT_FINALIZE_ID.fetch_add(1, Ordering::Relaxed);
    let done = Arc::new((Mutex::new(false), Condvar::new()));
    let mut map = pending_finalizations().lock().ok()?;
    map.entry(session_id).or_default().push(PendingFinalize {
        id,
        done: Arc::clone(&done),
    });
    Some(PendingFinalizeGuard {
        session_id,
        id,
        done,
        finished: false,
    })
}

fn snapshot_pending_finalizations_locked(
    session_id: u64,
) -> Vec<Arc<(Mutex<bool>, Condvar)>> {
    pending_finalizations()
        .lock()
        .ok()
        .and_then(|m| {
            m.get(&session_id)
                .map(|v| v.iter().map(|e| Arc::clone(&e.done)).collect())
        })
        .unwrap_or_default()
}

pub(crate) fn take_session_for_teardown(
    session_id: u64,
    token: u64,
) -> Option<(ActiveSession, Option<PendingFinalizeGuard>)> {
    let mut sessions = active_sessions().lock().ok()?;
    if sessions.get(&session_id).map(|s| s.token) != Some(token) {
        return None;
    }
    let sess = sessions.remove(&session_id)?;
    let guard = register_pending_finalize_locked(session_id);
    Some((sess, guard))
}

type TeardownTakeResult = (Option<ActiveSession>, Vec<Arc<(Mutex<bool>, Condvar)>>);

fn take_active_session_and_pending(session_id: u64) -> Result<TeardownTakeResult, i32> {
    let in_cb = crate::media_callbacks::in_any_callback();
    match active_sessions().lock() {
        Ok(mut m) => {
            let pending = snapshot_pending_finalizations_locked(session_id);
            if !pending.is_empty() && in_cb {
                return Err(ERR_INVALID_ARG);
            }
            let sess = m.remove(&session_id);
            Ok((sess, pending))
        }
        Err(_) => {
            let pending = snapshot_pending_finalizations_locked(session_id);
            if !pending.is_empty() && in_cb {
                return Err(ERR_INVALID_ARG);
            }
            Ok((None, pending))
        }
    }
}

pub(crate) fn wait_pending_finalizations(waiters: &[Arc<(Mutex<bool>, Condvar)>]) {
    // Join EOF-triggered local recording finalization to completion (matching synchronous
    // `teardown_session_owned`), strictly outside all registry locks.
    for done in waiters {
        let mut flag = done.0.lock().unwrap_or_else(|e| e.into_inner());
        while !*flag {
            flag = done.1.wait(flag).unwrap_or_else(|e| e.into_inner());
        }
    }
}

pub(crate) fn publish_session_tasks(
    session_id: u64,
    token: u64,
    tasks: Vec<JoinHandle<()>>,
    publish_tx: tokio::sync::oneshot::Sender<()>,
) -> bool {
    let orphans = match active_sessions().lock() {
        Ok(mut m) => {
            if let Some(s) = m.get_mut(&session_id) {
                if s.token == token {
                    s.tasks = tasks;
                    None
                } else {
                    Some(tasks)
                }
            } else {
                Some(tasks)
            }
        }
        Err(_) => Some(tasks),
    };
    if let Some(orphans) = orphans {
        drop(publish_tx);
        for t in orphans {
            t.abort();
        }
        return false;
    }
    let _ = publish_tx.send(());
    true
}
fn child_audio_slots() -> &'static Mutex<BTreeMap<u64, usize>> {
    CHILD_AUDIO_SLOTS.get_or_init(|| Mutex::new(BTreeMap::new()))
}

fn session_owners() -> &'static Mutex<BTreeMap<u64, u64>> {
    static MAP: OnceLock<Mutex<BTreeMap<u64, u64>>> = OnceLock::new();
    MAP.get_or_init(|| Mutex::new(BTreeMap::new()))
}

/// Returns true strictly when `media_session_id` is the handle's own ID or a child
/// mirror session allocated with `amirror_session_alloc(handle_session_id)`.
pub(crate) fn session_belongs_to_handle(handle_session_id: u64, media_session_id: u64) -> bool {
    if media_session_id == 0 || handle_session_id == 0 {
        return false;
    }
    media_session_id == handle_session_id
        || session_owners()
            .lock()
            .ok()
            .is_some_and(|m| m.get(&media_session_id).copied() == Some(handle_session_id))
}
fn uhid_cache() -> &'static Mutex<UhidSupportCache> {
    UHID_CACHE.get_or_init(|| Mutex::new(UhidSupportCache::default()))
}
pub(crate) fn live_scids() -> &'static LiveScidSet {
    LIVE_SCIDS.get_or_init(LiveScidSet::default)
}

fn begin_session_token(session_id: u64) -> Option<(u64, Arc<AtomicBool>)> {
    let mut map = cancel_flags().lock().ok()?;
    if let Some(prev) = map.get(&session_id) {
        if prev.released {
            return None;
        }
        prev.cancelled.store(true, Ordering::Release);
    }
    let token = NEXT_SESSION_TOKEN.fetch_add(1, Ordering::Relaxed);
    let flag = Arc::new(AtomicBool::new(false));
    map.insert(
        session_id,
        SessionLifecycle {
            token,
            cancelled: Arc::clone(&flag),
            released: false,
        },
    );
    clear_rt_audio_ring(session_id);
    Some((token, flag))
}

fn cancel_session_token(session_id: u64) {
    if let Ok(mut map) = cancel_flags().lock() {
        if let Some(prev) = map.get(&session_id) {
            prev.cancelled.store(true, Ordering::Release);
            if prev.released {
                // Keep released tombstone intact so queued starts fail closed forever.
                return;
            }
        }
        map.remove(&session_id);
    }
}

fn mark_session_released(session_id: u64) {
    if let Ok(mut map) = cancel_flags().lock() {
        if let Some(prev) = map.get_mut(&session_id) {
            prev.released = true;
            prev.cancelled.store(true, Ordering::Release);
            return;
        }
        map.insert(
            session_id,
            SessionLifecycle {
                token: 0,
                cancelled: Arc::new(AtomicBool::new(true)),
                released: true,
            },
        );
    }
}

pub(crate) fn is_token_live(session_id: u64, token: u64) -> bool {
    cancel_flags().lock().ok().is_some_and(|m| {
        m.get(&session_id)
            .is_some_and(|st| st.token == token && !st.released && !st.cancelled.load(Ordering::Acquire))
    })
}

pub(crate) fn alloc_next_scid() -> u32 {
    use std::collections::hash_map::RandomState;
    use std::hash::{BuildHasher, Hasher};

    let counter = NEXT_SCID.get_or_init(|| {
        let mut h = RandomState::new().build_hasher();
        h.write_u32(std::process::id());
        // Keep a 31-bit non-negative seed so independent aMirror processes do not collide on scid.
        let seed = (h.finish() as u32) & 0x7FFF_FFFF;
        AtomicU64::new(if seed == 0 { 1 } else { seed as u64 })
    });
    let next = (counter.fetch_add(1, Ordering::Relaxed) & 0x7FFF_FFFF) as u32;
    if next == 0 {
        (counter.fetch_add(1, Ordering::Relaxed) & 0x7FFF_FFFF) as u32
    } else {
        next
    }
}

pub(crate) fn record_runtime_uhid_failure(
    hw_serial: Option<&str>,
    fsm: &Mutex<KeyboardModeFsm>,
) -> bool {
    let schedule = fsm
        .lock()
        .map(|mut g| g.apply(KB_EVENT_RUNTIME_UHID_ERR).schedule_uhid_reconnect)
        .unwrap_or(false);
    if let Some(serial) = hw_serial {
        if let Ok(mut c) = uhid_cache().lock() {
            let _ = c.record_event(serial, KB_EVENT_RUNTIME_UHID_ERR);
        }
    }
    schedule
}

pub use crate::app_launch::amirror_parse_active_display;
pub(crate) use crate::app_launch::{
    kill_and_remove_remote_scrcpy, query_hardware_serial, query_scrcpy_virtual_display_ids,
    remove_remote_jar, remove_reverse_tunnel,
};


pub fn cleanup_session_media(session_id: u64) {
    let _ = stop_session_internal(session_id);
    // Called solely from void handle destructor `spina_kernel_close` (outside callbacks).
    let _ = clear_session_callbacks(session_id);
    clear_rt_audio_ring(session_id);
}

#[derive(Clone, Deserialize)]
pub(crate) struct NewDisplayConfig {
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) dpi: u32,
    #[serde(default)]
    pub(crate) flex_display: bool,
    #[serde(default)]
    pub(crate) no_vd_destroy_content: bool,
}

#[derive(Clone, Deserialize)]
pub(crate) struct SessionStartConfig {
    pub(crate) adb_path: String,
    #[serde(default = "default_port")]
    pub(crate) port: u16,
    pub(crate) serial: String,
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
    audio_source: Option<String>,
    #[serde(default)]
    audio_dup: bool,
    #[serde(default)]
    clipboard_autosync: bool,
    #[serde(default)]
    display_id: u32,
    #[serde(default)]
    new_display: Option<NewDisplayConfig>,
    #[serde(default)]
    start_app: Option<String>,
    #[serde(default)]
    video_source: Option<String>,
    #[serde(default)]
    camera_facing: Option<String>,
    #[serde(default)]
    camera_size: Option<String>,
    #[serde(default)]
    camera_fps: Option<u32>,
    #[serde(default)]
    camera_torch: bool,
    #[serde(default)]
    camera_zoom: Option<f32>,
    #[serde(default)]
    stay_awake: bool,
    #[serde(default)]
    power_off_on_close: bool,
    #[serde(default)]
    auto_reconnect: bool,
    #[serde(default)]
    adb_push_timeout_ms: Option<u64>,
}

fn effective_adb_push_timeout(adb_push_timeout_ms: Option<u64>) -> Duration {
    Duration::from_millis(adb_push_timeout_ms.unwrap_or(20_000).clamp(5_000, 120_000))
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

fn cleanup_spawned_server(
    adb: &AdbClient,
    adb_path: &Path,
    port: u16,
    serial: &str,
    bg_id: u64,
    scid: u32,
    remote_jar_path: &str,
) {
    adb.stop_background_blocking(bg_id);
    kill_and_remove_remote_scrcpy(
        adb,
        adb_path,
        port,
        serial,
        scid,
        remote_jar_path,
        &live_scids().active_hex_ids(),
    );
    remove_reverse_tunnel(adb, adb_path, port, serial, scid);
}

fn teardown_session_owned(mut sess: ActiveSession, session_id: u64, emit_disconnected: bool) {
    let rt = sess.adb.runtime();
    if let Some(ref writer) = sess.writer {
        crate::media_input::flush_pending_paste_restore(&sess.clip_sync, writer, rt);
        rt.block_on(writer.shutdown());
    }
    let aborted: Vec<JoinHandle<()>> = std::mem::take(&mut sess.tasks);
    for task in &aborted {
        task.abort();
    }
    if !aborted.is_empty() {
        // Bound task drain so video_sock, audio_sock, and LiveScidGuard drop before adb teardown.
        // Wrap `tokio::time::timeout` inside `async {}` so it executes inside the Tokio reactor.
        let _ = rt.block_on(async {
            tokio::time::timeout(Duration::from_millis(100), async {
                for task in aborted {
                    let _ = task.await;
                }
            })
            .await
        });
    }
    sess.adb.stop_background_blocking(sess.bg_id);
    let _ = finalize_recording_arc(&sess.recording, session_id, "", true);
    kill_and_remove_remote_scrcpy(
        &sess.adb,
        &sess.adb_path,
        sess.port,
        &sess.serial,
        sess.scid,
        &sess.remote_jar_path,
        &sess.live_scids.active_hex_ids(),
    );
    remove_reverse_tunnel(&sess.adb, &sess.adb_path, sess.port, &sess.serial, sess.scid);
    clear_rt_audio_ring(session_id);
    if emit_disconnected {
        emit_status(session_id, AMIRROR_STATUS_DISCONNECTED, 0, "disconnected");
    }
}

fn stop_session_internal(session_id: u64) -> i32 {
    // Cancel pending connect AND any sleeping reconnect loop BEFORE inspecting ACTIVE_SESSIONS.
    cancel_session_token(session_id);
    clear_rt_audio_ring(session_id);
    let (taken, pending) = match take_active_session_and_pending(session_id) {
        Ok(pair) => pair,
        Err(code) => return code,
    };
    // Join any detached recording finalization outside all registry locks.
    wait_pending_finalizations(&pending);
    if let Some(sess) = taken {
        teardown_session_owned(sess, session_id, true);
    }
    OK
}


pub fn lookup_adb_client(session_id: u64) -> Option<Arc<AdbClient>> {
    crate::adb_registry()
        .lock()
        .ok()
        .and_then(|m| m.get(&session_id).cloned())
}

/// Computes next reconnect state; healthy streams reset both attempts and deadline window.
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

fn active_session_token_live(session_id: u64, token: u64) -> bool {
    is_token_live(session_id, token)
        && active_sessions()
            .lock()
            .ok()
            .is_some_and(|m| m.get(&session_id).is_some_and(|s| s.token == token))
}

/// Allocates a child mirror `session_id` sharing `parent_session_id`'s `AdbClient` and RT audio slot.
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
        if let Ok(mut owners) = session_owners().lock() {
            owners.insert(sid, parent_session_id);
        }
        sid
    }))
    .unwrap_or(0)
}

/// Stops, drains callbacks, releases the RT audio slot, and frees a child mirror `session_id`.
#[no_mangle]
pub extern "C" fn amirror_session_release(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if crate::media_callbacks::in_any_callback() {
            return ERR_INVALID_ARG;
        }
        // Tombstone session BEFORE tearing down so a concurrent start cannot publish an orphan.
        mark_session_released(session_id);
        let (taken, pending) = match take_active_session_and_pending(session_id) {
            Ok(pair) => pair,
            Err(code) => return code,
        };
        // Join any detached recording finalization outside registry locks before clearing callbacks.
        wait_pending_finalizations(&pending);
        if let Some(sess) = taken {
            teardown_session_owned(sess, session_id, true);
        }
        if let Err(code) = clear_session_callbacks(session_id) {
            return code;
        }
        clear_rt_audio_ring(session_id);
        let slot_opt = child_audio_slots()
            .lock()
            .ok()
            .and_then(|mut m| m.remove(&session_id));
        if let Ok(mut owners) = session_owners().lock() {
            owners.remove(&session_id);
        }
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
    (0..total_secs.saturating_mul(10)).all(|_| {
        if cancelled.load(Ordering::Acquire) {
            return false;
        }
        std::thread::sleep(Duration::from_millis(100));
        true
    }) && !cancelled.load(Ordering::Acquire)
}

pub(crate) fn should_start_reconnect_attempt(started_at: Instant, now: Instant) -> bool {
    let elapsed_secs = now.saturating_duration_since(started_at).as_secs();
    reconnect_decision(elapsed_secs, RECONNECT_EVENT_RETRY_FAILED) != RECONNECT_STOP_DEADLINE_EXCEEDED
}

pub(crate) fn spawn_reconnect_loop(ctx: ReconnectContext) {
    if !ctx.cfg.auto_reconnect || ctx.cancelled.load(Ordering::Acquire) {
        return;
    }
    let is_suppressed = |sid: u64| {
        lookup_adb_client(sid).is_some_and(|adb| adb.track_state().suppress_auto_mirror)
    };
    std::thread::spawn(move || {
        let mut attempts = ctx.initial_attempts;
        let mut started_at = ctx.initial_started_at;
        let mut first_had_decoded = ctx.had_decoded_frame;
        let mut next_is_uhid_fb = ctx.uhid_fallback;

        loop {
            if ctx.cancelled.load(Ordering::Acquire) {
                return;
            }
            if amirror_core::next_reconnect_delay_ms(
                attempts as u32,
                ctx.cfg.auto_reconnect,
                is_suppressed(ctx.session_id),
            )
            .is_none()
            {
                emit_status(
                    ctx.session_id,
                    AMIRROR_STATUS_DISCONNECTED,
                    ERR_IO,
                    "reconnect_suppressed",
                );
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
            if is_suppressed(ctx.session_id) {
                emit_status(
                    ctx.session_id,
                    AMIRROR_STATUS_DISCONNECTED,
                    ERR_IO,
                    "reconnect_suppressed",
                );
                return;
            }
            // Re-check 600s deadline immediately after sleep before starting the attempt (e.g. 595s+15s=610s).
            if !should_start_reconnect_attempt(started_at, Instant::now()) {
                emit_status(
                    ctx.session_id,
                    AMIRROR_STATUS_DISCONNECTED,
                    ERR_IO,
                    "reconnect_deadline_exceeded",
                );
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
    let video_source = match cfg.video_source.as_deref() {
        None | Some("display") => VideoSourceArg::Display,
        Some("camera") => VideoSourceArg::Camera,
        Some(_) => {
            emit_status(
                session_id,
                AMIRROR_STATUS_TEARDOWN_ERROR,
                ERR_INVALID_ARG,
                "invalid video_source (expected display or camera)",
            );
            return ERR_INVALID_ARG;
        }
    };
    let camera_facing = match cfg.camera_facing.as_deref() {
        None => None,
        Some("back") => Some(CameraFacingArg::Back),
        Some("front") => Some(CameraFacingArg::Front),
        Some(_) => {
            emit_status(
                session_id,
                AMIRROR_STATUS_TEARDOWN_ERROR,
                ERR_INVALID_ARG,
                "invalid camera_facing (expected back or front)",
            );
            return ERR_INVALID_ARG;
        }
    };
    let is_camera = video_source == VideoSourceArg::Camera;
    if is_camera && cfg.start_app.is_some() {
        emit_status(
            session_id,
            AMIRROR_STATUS_TEARDOWN_ERROR,
            ERR_INVALID_ARG,
            "start_app cannot be combined with video_source=camera",
        );
        return ERR_INVALID_ARG;
    }

    let scid = alloc_next_scid();
    let mut launch = ServerLaunchConfig::new(scid);
    launch.video_source = video_source;
    launch.video_codec = video_codec;
    launch.audio_codec = audio_codec;
    launch.max_size = cfg.max_size;
    launch.max_fps = cfg.max_fps;
    launch.video_bit_rate = cfg.video_bit_rate;
    launch.audio_enabled = cfg.audio_enabled;
    launch.audio_source = cfg.audio_source.clone();
    launch.audio_dup = cfg.audio_dup;
    launch.control_enabled = !is_camera;
    launch.clipboard_autosync = !is_camera && cfg.clipboard_autosync;
    if is_camera {
        launch.camera_facing = Some(camera_facing.unwrap_or(CameraFacingArg::Back));
        launch.camera_size = cfg.camera_size.clone();
        launch.camera_fps = cfg.camera_fps;
        launch.camera_torch = cfg.camera_torch;
        launch.camera_zoom = cfg.camera_zoom;
    }
    if let Some(ref pkg) = cfg.start_app {
        if !amirror_scrcpy::is_valid_android_package(pkg) {
            emit_status(
                session_id,
                AMIRROR_STATUS_TEARDOWN_ERROR,
                ERR_INVALID_ARG,
                "invalid start_app package identifier",
            );
            return ERR_INVALID_ARG;
        }
    }
    launch.display_id = cfg.display_id;
    launch.new_display = cfg.new_display.as_ref().map(|nd| amirror_scrcpy::VirtualDisplaySpec {
        width: nd.width,
        height: nd.height,
        dpi: nd.dpi,
        flex_display: nd.flex_display,
        no_vd_destroy_content: nd.no_vd_destroy_content,
    });
    launch.stay_awake = cfg.stay_awake;
    launch.power_off_on_close = cfg.power_off_on_close;
    if let Err(e) = launch.validate() {
        emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_INVALID_ARG, e);
        return ERR_INVALID_ARG;
    }
    let shell_args = match launch.to_adb_watchdog_shell_args(&cfg.serial, WATCHDOG_TIMEOUT_SECS) {
        Ok(a) => a,
        Err(e) => {
            emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_INVALID_ARG, e);
            return ERR_INVALID_ARG;
        }
    };

    clear_rt_audio_ring(session_id);
    emit_status(session_id, AMIRROR_STATUS_CONNECTING, 0, "connecting");

    let adb_path = PathBuf::from(&cfg.adb_path);
    let want_control = launch.effective_control_enabled();
    let hw_serial = if want_control {
        query_hardware_serial(&adb, &adb_path, cfg.port, &cfg.serial)
    } else {
        None
    };
    let effective_cached = if want_control {
        let cached_uhid = hw_serial
            .as_deref()
            .and_then(|s| uhid_cache().lock().ok().map(|c| c.get(s)))
            .unwrap_or(UHID_CACHE_UNKNOWN);
        if cached_uhid == UHID_CACHE_UNKNOWN {
            if cancelled.load(Ordering::Acquire) {
                return OK;
            }
            match probe_device_uhid(&adb, &adb_path, cfg.port, &cfg.serial) {
                Some(ok) => {
                    let ev = if ok { KB_EVENT_PROBE_OK } else { KB_EVENT_PROBE_FAIL };
                    if let Some(ref hs) = hw_serial {
                        uhid_cache()
                            .lock()
                            .map(|mut c| c.record_event(hs, ev))
                            .unwrap_or(cached_uhid)
                    } else if ok {
                        amirror_proto::keyboard::UHID_CACHE_SUPPORTED
                    } else {
                        amirror_proto::keyboard::UHID_CACHE_UNSUPPORTED
                    }
                }
                None => amirror_proto::keyboard::UHID_CACHE_UNSUPPORTED,
            }
        } else {
            cached_uhid
        }
    } else {
        amirror_proto::keyboard::UHID_CACHE_UNSUPPORTED
    };
    let keyboard_fsm = Arc::new(Mutex::new(KeyboardModeFsm::from_cached(effective_cached)));

    if cancelled.load(Ordering::Acquire) {
        return OK;
    }
    // Register scid BEFORE `adb push` so concurrent orphan-jar sweeps never delete this jar.
    let scid_guard = live_scids().register(scid);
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
        timeout: effective_adb_push_timeout(cfg.adb_push_timeout_ms),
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
        remove_remote_jar(&adb, &adb_path, cfg.port, &cfg.serial, &launch.remote_jar_path);
        return OK;
    }

    let emit_err = |msg: &str| emit_status(session_id, AMIRROR_STATUS_TEARDOWN_ERROR, ERR_IO, msg);
    let listener = match adb.runtime().block_on(TcpListener::bind("127.0.0.1:0")) {
        Ok(l) => l,
        Err(e) => {
            remove_remote_jar(&adb, &adb_path, cfg.port, &cfg.serial, &launch.remote_jar_path);
            emit_err(&e.to_string());
            return ERR_IO;
        }
    };
    let local_port = match listener.local_addr() {
        Ok(a) => a.port(),
        Err(e) => {
            remove_remote_jar(&adb, &adb_path, cfg.port, &cfg.serial, &launch.remote_jar_path);
            emit_err(&e.to_string());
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
        remove_remote_jar(&adb, &adb_path, cfg.port, &cfg.serial, &launch.remote_jar_path);
        emit_status(
            session_id,
            AMIRROR_STATUS_TEARDOWN_ERROR,
            ERR_IO,
            "adb reverse failed",
        );
        return ERR_IO;
    }

    if cancelled.load(Ordering::Acquire) {
        remove_reverse_tunnel(&adb, &adb_path, cfg.port, &cfg.serial, scid);
        remove_remote_jar(&adb, &adb_path, cfg.port, &cfg.serial, &launch.remote_jar_path);
        drop(scid_guard);
        return OK;
    }

    let prior_virtual_displays = if cfg.new_display.is_some() && cfg.start_app.is_some() {
        Some(query_scrcpy_virtual_display_ids(&adb, &adb_path, cfg.port, &cfg.serial))
    } else {
        None
    };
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
    let bg_id = match adb.spawn_background_with_heartbeat_blocking(
        &svr_req,
        WATCHDOG_HEARTBEAT_PAYLOAD,
        Duration::from_secs(WATCHDOG_HEARTBEAT_INTERVAL_SECS),
    ) {
        Ok(id) => id,
        Err(e) => {
            remove_reverse_tunnel(&adb, &adb_path, cfg.port, &cfg.serial, scid);
            remove_remote_jar(&adb, &adb_path, cfg.port, &cfg.serial, &launch.remote_jar_path);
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
            let ctrl_sock = if want_control {
                Some(accept_cancellable(&listener, Duration::from_secs(5), &cancelled)?)
            } else {
                None
            };
            Ok::<_, Result<(), String>>((video_sock, audio_sock, ctrl_sock))
        })()
    };

    let (video_sock, audio_sock, ctrl_sock) = match accept_res {
        Ok(s) => s,
        Err(Ok(())) => {
            cleanup_spawned_server(&adb, &adb_path, cfg.port, &cfg.serial, bg_id, scid, &launch.remote_jar_path);
            drop(scid_guard);
            return OK;
        }
        Err(Err(e)) => {
            cleanup_spawned_server(&adb, &adb_path, cfg.port, &cfg.serial, bg_id, scid, &launch.remote_jar_path);
            drop(scid_guard);
            emit_status(session_id, AMIRROR_STATUS_NO_DATA, ERR_IO, &e);
            return ERR_IO;
        }
    };

    if cancelled.load(Ordering::Acquire) {
        drop(video_sock);
        drop(audio_sock);
        drop(ctrl_sock);
        cleanup_spawned_server(&adb, &adb_path, cfg.port, &cfg.serial, bg_id, scid, &launch.remote_jar_path);
        drop(scid_guard);
        return OK;
    }

    let _rt_guard = adb.runtime().enter();
    let (writer, ctrl_reader) = match ctrl_sock {
        Some(sock) => {
            let (w, r) = split_control_stream(sock);
            (Some(w), Some(r))
        }
        None => (None, None),
    };

    // Register virtual UHID boot keyboard only when control channel is active.
    if let Some(ref w) = writer {
        let should_create_uhid = keyboard_fsm
            .lock()
            .map(|g| g.mode == KB_MODE_UHID)
            .unwrap_or(false);
        if should_create_uhid {
            let sent_ok = encode_uhid_create(
                DEFAULT_UHID_KEYBOARD_ID,
                0x18D1,
                0x4EE7,
                "aMirror Keyboard",
                BOOT_KEYBOARD_REPORT_DESC,
            )
            .is_ok_and(|frame| w.try_send(frame).is_ok());
            if !sent_ok {
                let uhid_failed_retry =
                    record_runtime_uhid_failure(hw_serial.as_deref(), &keyboard_fsm);
                if uhid_failed_retry && cfg.auto_reconnect {
                    adb.runtime().block_on(w.shutdown());
                    drop(video_sock);
                    drop(audio_sock);
                    drop(ctrl_reader);
                    cleanup_spawned_server(&adb, &adb_path, cfg.port, &cfg.serial, bg_id, scid, &launch.remote_jar_path);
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
    }

    let rec_arc: RecordingSlot = new_recording_slot();
    let stream_cache = Arc::new(Mutex::new(StreamCache::new(stream_codec, cfg.max_fps.max(1))));
    let clip_sync: ClipboardSync = Arc::new((
        Mutex::new(ClipboardSyncState::new(!is_camera && cfg.clipboard_autosync)),
        Condvar::new(),
    ));
    let flex_resize_gen = Arc::new(AtomicU64::new(0));
    let decoded_frames = Arc::new(AtomicU64::new(0));

    // Lock order ALWAYS `cancel_flags()` -> `active_sessions()` so concurrent release cannot
    // race a pending start into publishing a live orphan session.
    let jar_path = launch.remote_jar_path.clone();
    let inserted = {
        let Ok(lc) = cancel_flags().lock() else {
            if let Some(ref w) = writer {
                adb.runtime().block_on(w.shutdown());
            }
            drop(video_sock);
            drop(audio_sock);
            drop(ctrl_reader);
            cleanup_spawned_server(&adb, &adb_path, cfg.port, &cfg.serial, bg_id, scid, &jar_path);
            drop(scid_guard);
            return ERR_PANIC;
        };
        let live = lc.get(&session_id).is_some_and(|st| {
            st.token == token && !st.released && !st.cancelled.load(Ordering::Acquire)
        });
        let Ok(mut sessions) = active_sessions().lock() else {
            drop(lc);
            if let Some(ref w) = writer {
                adb.runtime().block_on(w.shutdown());
            }
            drop(video_sock);
            drop(audio_sock);
            drop(ctrl_reader);
            cleanup_spawned_server(&adb, &adb_path, cfg.port, &cfg.serial, bg_id, scid, &jar_path);
            drop(scid_guard);
            return ERR_PANIC;
        };
        if !live {
            false
        } else {
            sessions.insert(
                session_id,
                ActiveSession {
                    token,
                    writer: writer.clone(),
                    scid,
                    bg_id,
                    adb_path: adb_path.clone(),
                    port: cfg.port,
                    serial: cfg.serial.clone(),
                    remote_jar_path: jar_path.clone(),
                    adb: Arc::clone(&adb),
                    live_scids: live_scids().clone(),
                    tasks: Vec::new(),
                    recording: Arc::clone(&rec_arc),
                    stream_cache: Arc::clone(&stream_cache),
                    keyboard_fsm: Arc::clone(&keyboard_fsm),
                    clip_sync: Arc::clone(&clip_sync),
                    flex_resize_gen,
                    decoded_frames: Arc::clone(&decoded_frames),
                },
            );
            true
        }
    };
    if !inserted {
        if let Some(ref w) = writer {
            adb.runtime().block_on(w.shutdown());
        }
        drop(video_sock);
        drop(audio_sock);
        drop(ctrl_reader);
        cleanup_spawned_server(&adb, &adb_path, cfg.port, &cfg.serial, bg_id, scid, &jar_path);
        drop(scid_guard);
        return OK;
    }

    let start_app_pkg = cfg.start_app.clone();
    let launch_adb = Arc::clone(&adb);
    let launch_adb_path = adb_path.clone();
    let launch_port = cfg.port;
    let launch_serial = cfg.serial.clone();
    let launch_display_id = cfg.display_id;
    let launch_prior_vds = prior_virtual_displays;
    let (publish_tx, publish_rx) = tokio::sync::oneshot::channel::<()>();
    let tasks = crate::media_streams::spawn_session_streams(crate::media_streams::StreamSpawnContext {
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
        cancelled: Arc::clone(&cancelled),
        hw_serial,
        remote_jar_path: jar_path,
        cfg,
        reconnect_attempts,
        reconnect_started_at,
        publish_rx,
        #[cfg(test)]
        gate_entered: None,
    });

    if !publish_session_tasks(session_id, token, tasks, publish_tx) {
        return OK;
    }
    if cancelled.load(Ordering::Acquire) {
        if is_token_live(session_id, token) {
            let _ = stop_session_internal(session_id);
        }
        return OK;
    }
    let still_active = active_session_token_live(session_id, token);
    if still_active {
        emit_status(session_id, AMIRROR_STATUS_CONNECTED, 0, "connected");
        if let Some(pkg) = start_app_pkg {
            crate::app_launch::spawn_start_app_task(
                session_id,
                token,
                launch_adb,
                launch_adb_path,
                launch_port,
                launch_serial,
                pkg,
                launch_display_id,
                launch_prior_vds,
            );
        }
    }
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
        let Some((token, cancelled)) = begin_session_token(session_id) else {
            return ERR_NOT_FOUND;
        };
        start_session_attempt(session_id, cfg, token, cancelled, 0, Instant::now())
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_session_stop(session_id: u64) -> i32 {
    catch_unwind(AssertUnwindSafe(|| stop_session_internal(session_id))).unwrap_or(ERR_PANIC)
}


#[cfg(test)]
#[path = "media_tests.rs"]
pub(crate) mod tests;

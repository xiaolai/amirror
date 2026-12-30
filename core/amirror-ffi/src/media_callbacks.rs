//! Zero-deadlock per-session callback drain slots, lock-free RT audio slot table,
//! and media POD callback types.

use crate::media::{OK, ERR_PANIC, AMIRROR_CODEC_H264, AMIRROR_CODEC_HEVC};
use amirror_scrcpy::{StreamCodec, VideoFrameMeta};
use core_rt::{SpscAudioRing, DEFAULT_RAMP_FRAMES, DEFAULT_STEREO_SAMPLES};
use std::cell::RefCell;
use std::collections::BTreeMap;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use std::sync::atomic::{AtomicBool, AtomicPtr, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};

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
pub(crate) struct VideoCbEntry {
    cb: AmirrorVideoCallback,
    user_data: usize,
}

#[derive(Clone, Copy)]
pub(crate) struct StatusCbEntry {
    cb: AmirrorStatusCallback,
    user_data: usize,
}

// ---------------------------------------------------------------------------
// Zero-deadlock per-session callback drain slots
// ---------------------------------------------------------------------------

const CB_VIDEO: u8 = 0;
const CB_STATUS: u8 = 1;

thread_local! {
    static ACTIVE_CALLBACK_SIDS: RefCell<Vec<(u64, u8)>> = const { RefCell::new(Vec::new()) };
}

struct CallbackGuard<'a, T: Copy> {
    session_id: u64,
    kind: u8,
    slot: &'a CallbackSlot<T>,
}

impl<T: Copy> Drop for CallbackGuard<'_, T> {
    fn drop(&mut self) {
        ACTIVE_CALLBACK_SIDS.with(|sids| {
            let mut v = sids.borrow_mut();
            if let Some(pos) = v.iter().rposition(|&k| k == (self.session_id, self.kind)) {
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

pub(crate) struct CallbackSlot<T: Copy> {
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

    fn enter(&self, session_id: u64, kind: u8) -> Option<CallbackGuard<'_, T>> {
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
        ACTIVE_CALLBACK_SIDS.with(|sids| sids.borrow_mut().push((session_id, kind)));
        Some(CallbackGuard { session_id, kind, slot: self })
    }

    fn unregister_and_drain(&self, session_id: u64, kind: u8) {
        self.unregistered.store(true, Ordering::Release);
        let reentrant = ACTIVE_CALLBACK_SIDS.with(|sids| sids.borrow().contains(&(session_id, kind)));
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
    kind: u8,
    next: Option<T>,
) {
    let old = map_mu.lock().ok().and_then(|mut m| match next {
        Some(entry) => m.insert(session_id, Arc::new(CallbackSlot::new(entry))),
        None => m.remove(&session_id),
    });
    if let Some(slot) = old {
        slot.unregister_and_drain(session_id, kind);
    }
}

// ---------------------------------------------------------------------------
// Lock-free RT audio slot table (zero mutex, zero alloc, zero UAF)
// ---------------------------------------------------------------------------

pub const MAX_RT_AUDIO_SLOTS: usize = 16;

struct RtAudioSlot {
    session_id: AtomicU64,
    generation: AtomicU64,
    ring_ptr: AtomicPtr<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>,
    storage: OnceLock<Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>>,
}

impl RtAudioSlot {
    const fn empty() -> Self {
        Self {
            session_id: AtomicU64::new(0),
            generation: AtomicU64::new(0),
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
            slot.generation.fetch_add(1, Ordering::AcqRel);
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
            slot.generation.fetch_add(1, Ordering::AcqRel);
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
            let gen0 = slot.generation.load(Ordering::Acquire);
            let ptr = slot.ring_ptr.load(Ordering::Acquire);
            if !ptr.is_null() && slot.session_id.load(Ordering::Acquire) == session_id {
                let ring = unsafe { &*ptr };
                let live_samples = ring.read_interleaved(out);
                if slot.generation.load(Ordering::Acquire) != gen0 || slot.session_id.load(Ordering::Acquire) != session_id {
                    out.fill(0.0);
                    return 0;
                }
                return (live_samples >> 1) as u32;
            }
        }
    }
    out.fill(0.0);
    0
}

static VIDEO_CBS: OnceLock<Mutex<BTreeMap<u64, Arc<CallbackSlot<VideoCbEntry>>>>> = OnceLock::new();
static STATUS_CBS: OnceLock<Mutex<BTreeMap<u64, Arc<CallbackSlot<StatusCbEntry>>>>> = OnceLock::new();

pub(crate) fn video_cbs() -> &'static Mutex<BTreeMap<u64, Arc<CallbackSlot<VideoCbEntry>>>> {
    VIDEO_CBS.get_or_init(|| Mutex::new(BTreeMap::new()))
}
pub(crate) fn status_cbs() -> &'static Mutex<BTreeMap<u64, Arc<CallbackSlot<StatusCbEntry>>>> {
    STATUS_CBS.get_or_init(|| Mutex::new(BTreeMap::new()))
}

pub(crate) fn emit_status(session_id: u64, kind: u32, code: i32, msg: &str) {
    let slot = status_cbs()
        .lock()
        .ok()
        .and_then(|m| m.get(&session_id).cloned());
    let Some(slot) = slot else {
        return;
    };
    let Some(_guard) = slot.enter(session_id, CB_STATUS) else {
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

pub(crate) fn emit_video_frame(meta: VideoFrameMeta, payload: &[u8]) {
    let slot = video_cbs()
        .lock()
        .ok()
        .and_then(|m| m.get(&meta.session_id).cloned());
    let Some(slot) = slot else {
        return;
    };
    let Some(_guard) = slot.enter(meta.session_id, CB_VIDEO) else {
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


pub(crate) fn clear_session_callbacks(session_id: u64) {
    replace_callback_slot(video_cbs(), session_id, CB_VIDEO, None);
    replace_callback_slot(status_cbs(), session_id, CB_STATUS, None);
}

pub(crate) fn rt_audio_ring_for_session(session_id: u64) -> Option<Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>> {
    RT_AUDIO_SLOTS.iter().find_map(|slot| {
        if slot.session_id.load(Ordering::Acquire) == session_id {
            slot.storage.get().cloned()
        } else {
            None
        }
    })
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
        replace_callback_slot(video_cbs(), session_id, CB_VIDEO, entry);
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
        replace_callback_slot(status_cbs(), session_id, CB_STATUS, entry);
        OK
    }))
    .unwrap_or(ERR_PANIC)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Barrier;
    use std::time::Duration;

    #[cfg(target_pointer_width = "64")]
    #[test]
    fn video_packet_c_abi_layout_matches_header() {
        use core::mem::{offset_of, size_of};
        assert_eq!(offset_of!(AmirrorVideoPacket, session_id), 0);
        assert_eq!(offset_of!(AmirrorVideoPacket, pts_us), 8);
        assert_eq!(offset_of!(AmirrorVideoPacket, frame_seq), 16);
        assert_eq!(offset_of!(AmirrorVideoPacket, width), 24);
        assert_eq!(offset_of!(AmirrorVideoPacket, height), 28);
        assert_eq!(offset_of!(AmirrorVideoPacket, crop_left), 32);
        assert_eq!(offset_of!(AmirrorVideoPacket, crop_top), 36);
        assert_eq!(offset_of!(AmirrorVideoPacket, crop_right), 40);
        assert_eq!(offset_of!(AmirrorVideoPacket, crop_bottom), 44);
        assert_eq!(offset_of!(AmirrorVideoPacket, codec), 48);
        assert_eq!(offset_of!(AmirrorVideoPacket, flags), 49);
        assert_eq!(offset_of!(AmirrorVideoPacket, color_matrix), 50);
        assert_eq!(offset_of!(AmirrorVideoPacket, color_range), 51);
        assert_eq!(offset_of!(AmirrorVideoPacket, data), 56);
        assert_eq!(offset_of!(AmirrorVideoPacket, len), 64);
        assert_eq!(size_of::<AmirrorVideoPacket>(), 72);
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

}

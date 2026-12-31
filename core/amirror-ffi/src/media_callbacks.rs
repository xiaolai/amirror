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
pub type AmirrorEffectWakeup =
    Option<unsafe extern "C" fn(u64, u64, *mut core::ffi::c_void)>;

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

#[derive(Clone, Copy)]
pub(crate) struct EffectWakeupEntry {
    cb: AmirrorEffectWakeup,
    user_data: usize,
}

// ---------------------------------------------------------------------------
// Zero-deadlock per-session callback drain slots
// ---------------------------------------------------------------------------

const CB_VIDEO: u8 = 0;
const CB_STATUS: u8 = 1;
const CB_EFFECT_WAKEUP: u8 = 2;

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
        if self.unregistered.load(Ordering::SeqCst) {
            return None;
        }
        self.in_flight.fetch_add(1, Ordering::SeqCst);
        if self.unregistered.load(Ordering::SeqCst) {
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

    fn unregister_and_drain(&self) {
        self.unregistered.store(true, Ordering::SeqCst);
        let Ok(mut guard) = self.wait_mu.lock() else {
            return;
        };
        while self.in_flight.load(Ordering::SeqCst) > 0 {
            match self.wait_cv.wait(guard) {
                Ok(g) => guard = g,
                Err(poisoned) => guard = poisoned.into_inner(),
            }
        }
    }
}

pub(crate) fn in_any_callback() -> bool {
    ACTIVE_CALLBACK_SIDS.with(|sids| !sids.borrow().is_empty())
}

pub(crate) struct CallbackMap<T: Copy> {
    live: BTreeMap<u64, Arc<CallbackSlot<T>>>,
    draining: BTreeMap<u64, Vec<Arc<CallbackSlot<T>>>>,
}

impl<T: Copy> Default for CallbackMap<T> {
    fn default() -> Self {
        Self {
            live: BTreeMap::new(),
            draining: BTreeMap::new(),
        }
    }
}

fn replace_callback_slot<T: Copy>(
    map_mu: &Mutex<CallbackMap<T>>,
    session_id: u64,
    next: Option<T>,
) -> Result<(), i32> {
    // Reject unregister/replace from inside ANY callback on this thread before touching map_mu
    // or waiting (eliminates reciprocal video<->status ABBA deadlock and premature user_data free).
    if in_any_callback() {
        return Err(crate::media::ERR_INVALID_ARG);
    }
    // Track removed slots in `draining[session_id]` until `in_flight == 0` so a concurrent
    // second unregister or `spina_kernel_close` also waits instead of returning early (P0 zero-UAF).
    let to_drain: Vec<Arc<CallbackSlot<T>>> = {
        let Ok(mut m) = map_mu.lock() else {
            return Err(ERR_PANIC);
        };
        let old = match next {
            Some(entry) => m.live.insert(session_id, Arc::new(CallbackSlot::new(entry))),
            None => m.live.remove(&session_id),
        };
        if let Some(slot) = old {
            slot.unregistered.store(true, Ordering::SeqCst);
            m.draining.entry(session_id).or_default().push(slot);
        }
        m.draining.get(&session_id).cloned().unwrap_or_default()
    };
    for slot in &to_drain {
        slot.unregister_and_drain();
    }
    if !to_drain.is_empty() {
        if let Ok(mut m) = map_mu.lock() {
            if let Some(list) = m.draining.get_mut(&session_id) {
                list.retain(|entry| !to_drain.iter().any(|done| Arc::ptr_eq(entry, done)));
                if list.is_empty() {
                    m.draining.remove(&session_id);
                }
            }
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Lock-free RT audio slot table (zero mutex, zero alloc, zero UAF)
// ---------------------------------------------------------------------------

pub const MAX_RT_AUDIO_SLOTS: usize = 16;

struct RtAudioSlot {
    session_id: AtomicU64,
    generation: AtomicU64,
    active_writers: AtomicUsize,
    active_readers: AtomicUsize,
    ring_ptr: AtomicPtr<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>,
    storage: OnceLock<Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>>,
}

impl RtAudioSlot {
    const fn empty() -> Self {
        Self {
            session_id: AtomicU64::new(0),
            generation: AtomicU64::new(0),
            active_writers: AtomicUsize::new(0),
            active_readers: AtomicUsize::new(0),
            ring_ptr: AtomicPtr::new(ptr::null_mut()),
            storage: OnceLock::new(),
        }
    }
}

/// Generation-guarded audio ring producer retained by decoder tasks.
/// Checks slot `generation` AND `session_id` on EVERY write so a retained producer
/// from an ended session can never push PCM into a reused slot.
#[derive(Clone)]
pub struct RtAudioProducer {
    slot_idx: usize,
    session_id: u64,
    expected_gen: u64,
    ring: Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>,
}

impl RtAudioProducer {
    pub fn write_interleaved(&self, samples: &[f32]) -> usize {
        if self.session_id == 0 || (self.expected_gen & 1) != 0 {
            return 0;
        }
        let Some(slot) = RT_AUDIO_SLOTS.get(self.slot_idx) else {
            return 0;
        };
        if slot.generation.load(Ordering::Acquire) != self.expected_gen
            || slot.session_id.load(Ordering::Acquire) != self.session_id
        {
            return 0;
        }
        slot.active_writers.fetch_add(1, Ordering::AcqRel);
        let written = if slot.generation.load(Ordering::Acquire) == self.expected_gen
            && slot.session_id.load(Ordering::Acquire) == self.session_id
        {
            self.ring.write_interleaved(samples)
        } else {
            0
        };
        slot.active_writers.fetch_sub(1, Ordering::AcqRel);
        written
    }

    pub fn generation(&self) -> u64 {
        self.expected_gen
    }

    pub fn ring(&self) -> &Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>> {
        &self.ring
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

/// Claims an empty RT audio slot using an even-stable `generation` seqlock transition
/// (`even -> odd (init) -> even (live)`), preventing claimants from ever observing an odd
/// generation or racing a concurrent release.
pub fn claim_rt_audio_slot(
    session_id: u64,
) -> Option<(usize, Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>)> {
    if session_id == 0 {
        return None;
    }
    for (idx, slot) in RT_AUDIO_SLOTS.iter().enumerate() {
        let gen = slot.generation.load(Ordering::Acquire);
        if (gen & 1) != 0 || slot.session_id.load(Ordering::Acquire) != 0 {
            continue;
        }
        if slot
            .generation
            .compare_exchange(gen, gen.wrapping_add(1), Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            continue;
        }
        if slot.session_id.load(Ordering::Acquire) != 0 {
            slot.generation.store(gen.wrapping_add(2), Ordering::Release);
            continue;
        }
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
        ring.reset_gain_and_mute();
        slot.session_id.store(session_id, Ordering::Release);
        slot.ring_ptr
            .store(Arc::as_ptr(&ring) as *mut _, Ordering::Release);
        slot.generation.store(gen.wrapping_add(2), Ordering::Release);
        return Some((idx, ring));
    }
    None
}

pub fn clear_rt_audio_ring(session_id: u64) {
    if session_id == 0 {
        return;
    }
    for slot in &RT_AUDIO_SLOTS {
        let gen = slot.generation.load(Ordering::Acquire);
        if (gen & 1) != 0 || slot.session_id.load(Ordering::Acquire) != session_id {
            continue;
        }
        if slot
            .generation
            .compare_exchange(gen, gen.wrapping_add(1), Ordering::AcqRel, Ordering::Acquire)
            .is_err()
        {
            continue;
        }
        if slot.session_id.load(Ordering::Acquire) == session_id {
            while slot.active_writers.load(Ordering::Acquire) > 0 {
                std::hint::spin_loop();
            }
            if let Some(ring) = slot.storage.get() {
                ring.clear();
            }
        }
        // Restore the original even generation so active producers stay valid and a
        // restarted session's generation is never bumped.
        slot.generation.store(gen, Ordering::Release);
        return;
    }
}

/// Releases an RT audio slot by transitioning `generation` `even -> odd -> clear -> session_id=0 -> even`,
/// waiting for all active generation-guarded writers to drain before clearing and freeing the slot.
pub fn release_rt_audio_slot(slot_idx: usize, session_id: u64) {
    let Some(slot) = RT_AUDIO_SLOTS.get(slot_idx) else {
        return;
    };
    let mut spins = 0u32;
    loop {
        let gen = slot.generation.load(Ordering::Acquire);
        if (gen & 1) != 0 {
            spins = spins.saturating_add(1);
            if spins > 64 {
                std::thread::yield_now();
            } else {
                std::hint::spin_loop();
            }
            continue;
        }
        if slot.session_id.load(Ordering::Acquire) != session_id {
            return;
        }
        if slot
            .generation
            .compare_exchange(gen, gen.wrapping_add(1), Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            continue;
        }
        if slot.session_id.load(Ordering::Acquire) != session_id {
            slot.generation.store(gen.wrapping_add(2), Ordering::Release);
            return;
        }
        slot.ring_ptr.store(ptr::null_mut(), Ordering::SeqCst);
        let mut wspins = 0u32;
        while slot.active_writers.load(Ordering::SeqCst) > 0
            || slot.active_readers.load(Ordering::SeqCst) > 0
        {
            wspins = wspins.saturating_add(1);
            if wspins > 64 {
                std::thread::yield_now();
            } else {
                std::hint::spin_loop();
            }
        }
        if let Some(ring) = slot.storage.get() {
            ring.clear();
        }
        slot.session_id.store(0, Ordering::Release);
        slot.generation.store(gen.wrapping_add(2), Ordering::Release);
        return;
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
            let gen0 = slot.generation.load(Ordering::SeqCst);
            if (gen0 & 1) != 0 {
                out.fill(0.0);
                return 0;
            }
            let ptr = slot.ring_ptr.load(Ordering::Acquire);
            if !ptr.is_null() && slot.session_id.load(Ordering::Acquire) == session_id {
                slot.active_readers.fetch_add(1, Ordering::SeqCst);
                if slot.generation.load(Ordering::SeqCst) != gen0
                    || slot.session_id.load(Ordering::SeqCst) != session_id
                {
                    slot.active_readers.fetch_sub(1, Ordering::Release);
                    out.fill(0.0);
                    return 0;
                }
                let ring = unsafe { &*ptr };
                let live_samples = ring.read_interleaved(out);
                let valid = slot.generation.load(Ordering::SeqCst) == gen0
                    && slot.session_id.load(Ordering::SeqCst) == session_id;
                slot.active_readers.fetch_sub(1, Ordering::Release);
                if !valid {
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

/// Strictly lock-free, allocation-free gain setter for any thread.
/// Rejects `session_id == 0` and non-finite (`NaN`/`Inf`) gains; clamps finite gains to `0.0..=2.0`.
pub fn rt_audio_set_gain_lockfree(session_id: u64, gain: f32) -> i32 {
    if session_id == 0 || !gain.is_finite() {
        return crate::media::ERR_INVALID_ARG;
    }
    let clamped = gain.clamp(0.0, 2.0);
    for slot in &RT_AUDIO_SLOTS {
        if slot.session_id.load(Ordering::Acquire) != session_id {
            continue;
        }
        let gen0 = slot.generation.load(Ordering::SeqCst);
        if (gen0 & 1) != 0 {
            continue;
        }
        let ptr = slot.ring_ptr.load(Ordering::Acquire);
        if ptr.is_null() {
            continue;
        }
        slot.active_writers.fetch_add(1, Ordering::SeqCst);
        let ok = slot.generation.load(Ordering::SeqCst) == gen0
            && slot.session_id.load(Ordering::SeqCst) == session_id;
        if ok {
            let ring = unsafe { &*ptr };
            ring.set_gain(clamped);
        }
        slot.active_writers.fetch_sub(1, Ordering::Release);
        return if ok { OK } else { crate::media::ERR_NOT_FOUND };
    }
    crate::media::ERR_NOT_FOUND
}

/// Strictly lock-free, allocation-free mute toggle for any thread.
pub fn rt_audio_set_muted_lockfree(session_id: u64, muted: bool) -> i32 {
    if session_id == 0 {
        return crate::media::ERR_INVALID_ARG;
    }
    for slot in &RT_AUDIO_SLOTS {
        if slot.session_id.load(Ordering::Acquire) != session_id {
            continue;
        }
        let gen0 = slot.generation.load(Ordering::SeqCst);
        if (gen0 & 1) != 0 {
            continue;
        }
        let ptr = slot.ring_ptr.load(Ordering::Acquire);
        if ptr.is_null() {
            continue;
        }
        slot.active_writers.fetch_add(1, Ordering::SeqCst);
        let ok = slot.generation.load(Ordering::SeqCst) == gen0
            && slot.session_id.load(Ordering::SeqCst) == session_id;
        if ok {
            let ring = unsafe { &*ptr };
            ring.set_muted(muted);
        }
        slot.active_writers.fetch_sub(1, Ordering::Release);
        return if ok { OK } else { crate::media::ERR_NOT_FOUND };
    }
    crate::media::ERR_NOT_FOUND
}

#[no_mangle]
pub extern "C" fn amirror_audio_set_gain(session_id: u64, gain: f32) -> i32 {
    catch_unwind(AssertUnwindSafe(|| rt_audio_set_gain_lockfree(session_id, gain)))
        .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_audio_set_muted(session_id: u64, muted: u8) -> i32 {
    catch_unwind(AssertUnwindSafe(|| rt_audio_set_muted_lockfree(session_id, muted != 0)))
        .unwrap_or(ERR_PANIC)
}

static VIDEO_CBS: OnceLock<Mutex<CallbackMap<VideoCbEntry>>> = OnceLock::new();
static STATUS_CBS: OnceLock<Mutex<CallbackMap<StatusCbEntry>>> = OnceLock::new();
static EFFECT_WAKEUP_CBS: OnceLock<Mutex<CallbackMap<EffectWakeupEntry>>> = OnceLock::new();

pub(crate) fn video_cbs() -> &'static Mutex<CallbackMap<VideoCbEntry>> {
    VIDEO_CBS.get_or_init(|| Mutex::new(CallbackMap::default()))
}
pub(crate) fn status_cbs() -> &'static Mutex<CallbackMap<StatusCbEntry>> {
    STATUS_CBS.get_or_init(|| Mutex::new(CallbackMap::default()))
}
pub(crate) fn effect_wakeup_cbs() -> &'static Mutex<CallbackMap<EffectWakeupEntry>> {
    EFFECT_WAKEUP_CBS.get_or_init(|| Mutex::new(CallbackMap::default()))
}

/// Fires the session's effect wakeup callback strictly outside all mutexes.
pub(crate) fn emit_effect_wakeup(session_id: u64, state_rev: u64, dirty_mask: u64) {
    let slot = effect_wakeup_cbs()
        .lock()
        .ok()
        .and_then(|m| m.live.get(&session_id).cloned());
    let Some(slot) = slot else {
        return;
    };
    let Some(_guard) = slot.enter(session_id, CB_EFFECT_WAKEUP) else {
        return;
    };
    if let Some(func) = slot.entry.cb {
        unsafe {
            func(
                state_rev,
                dirty_mask,
                slot.entry.user_data as *mut core::ffi::c_void,
            );
        }
    }
}

pub(crate) fn emit_status(session_id: u64, kind: u32, code: i32, msg: &str) {
    let slot = status_cbs()
        .lock()
        .ok()
        .and_then(|m| m.live.get(&session_id).cloned());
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
    let codec = match meta.codec {
        StreamCodec::H264 => AMIRROR_CODEC_H264,
        StreamCodec::Hevc => AMIRROR_CODEC_HEVC,
    };
    emit_raw_video_packet(
        meta.session_id,
        meta.pts_us,
        meta.frame_seq,
        meta.width,
        meta.height,
        meta.crop_left,
        meta.crop_top,
        meta.crop_right,
        meta.crop_bottom,
        codec,
        meta.flags,
        meta.color_space.matrix as u8,
        u8::from(meta.color_space.full_range),
        payload,
    );
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn emit_raw_video_packet(
    session_id: u64,
    pts_us: u64,
    frame_seq: u64,
    width: u32,
    height: u32,
    crop_left: u32,
    crop_top: u32,
    crop_right: u32,
    crop_bottom: u32,
    codec: u8,
    flags: u8,
    color_matrix: u8,
    color_range: u8,
    payload: &[u8],
) {
    let slot = video_cbs()
        .lock()
        .ok()
        .and_then(|m| m.live.get(&session_id).cloned());
    let Some(slot) = slot else {
        return;
    };
    let Some(_guard) = slot.enter(session_id, CB_VIDEO) else {
        return;
    };
    if let Some(func) = slot.entry.cb {
        let pkt = AmirrorVideoPacket {
            session_id,
            pts_us,
            frame_seq,
            width,
            height,
            crop_left,
            crop_top,
            crop_right,
            crop_bottom,
            codec,
            flags,
            color_matrix,
            color_range,
            data: payload.as_ptr(),
            len: payload.len(),
        };
        unsafe {
            func(&pkt, slot.entry.user_data as *mut core::ffi::c_void);
        }
    }
}


pub(crate) fn clear_session_callbacks(session_id: u64) -> Result<(), i32> {
    if in_any_callback() {
        return Err(crate::media::ERR_INVALID_ARG);
    }
    replace_callback_slot(video_cbs(), session_id, None)?;
    replace_callback_slot(status_cbs(), session_id, None)?;
    replace_callback_slot(effect_wakeup_cbs(), session_id, None)?;
    Ok(())
}

pub(crate) fn rt_audio_producer_for_session(session_id: u64) -> Option<RtAudioProducer> {
    if session_id == 0 {
        return None;
    }
    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(200);
    RT_AUDIO_SLOTS.iter().enumerate().find_map(|(idx, slot)| {
        let mut spins = 0u32;
        loop {
            let gen0 = slot.generation.load(Ordering::Acquire);
            if slot.session_id.load(Ordering::Acquire) != session_id {
                return None;
            }
            if (gen0 & 1) != 0 {
                // Retry briefly while clear_rt_audio_ring or release_rt_audio_slot completes.
                if std::time::Instant::now() >= deadline {
                    return None;
                }
                spins = spins.saturating_add(1);
                if spins > 64 {
                    std::thread::yield_now();
                } else {
                    std::hint::spin_loop();
                }
                continue;
            }
            let ring = slot.storage.get()?.clone();
            if slot.generation.load(Ordering::Acquire) == gen0
                && slot.session_id.load(Ordering::Acquire) == session_id
            {
                return Some(RtAudioProducer {
                    slot_idx: idx,
                    session_id,
                    expected_gen: gen0,
                    ring,
                });
            }
            if std::time::Instant::now() >= deadline {
                return None;
            }
        }
    })
}

#[cfg(test)]
#[allow(dead_code)]
pub(crate) fn rt_audio_ring_for_session(session_id: u64) -> Option<Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>> {
    rt_audio_producer_for_session(session_id).map(|p| p.ring)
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
        match replace_callback_slot(video_cbs(), session_id, entry) {
            Ok(()) => OK,
            Err(code) => code,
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
        let entry = cb.map(|_| StatusCbEntry {
            cb,
            user_data: user_data as usize,
        });
        match replace_callback_slot(status_cbs(), session_id, entry) {
            Ok(()) => OK,
            Err(code) => code,
        }
    }))
    .unwrap_or(ERR_PANIC)
}

#[no_mangle]
pub extern "C" fn amirror_set_effect_wakeup(
    session_id: u64,
    cb: AmirrorEffectWakeup,
    user_data: *mut core::ffi::c_void,
) -> i32 {
    catch_unwind(AssertUnwindSafe(|| {
        if session_id == 0 {
            return crate::media::ERR_INVALID_ARG;
        }
        let entry = cb.map(|_| EffectWakeupEntry {
            cb,
            user_data: user_data as usize,
        });
        match replace_callback_slot(effect_wakeup_cbs(), session_id, entry) {
            Ok(()) => OK,
            Err(code) => code,
        }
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
    fn callback_drain_and_reciprocal_unregister_never_deadlock() {
        use std::sync::atomic::AtomicI32;
        let sid = 880_001u64;
        // (a) Reciprocal video <-> status unregister returns ERR_INVALID_ARG with zero deadlock.
        let sync_bar = Arc::new(Barrier::new(2));
        let video_rc = Arc::new(AtomicI32::new(99));
        let status_rc = Arc::new(AtomicI32::new(99));

        unsafe extern "C" fn recip_video_cb(pkt: *const AmirrorVideoPacket, ud: *mut core::ffi::c_void) {
            let st = &*(ud as *const (Arc<Barrier>, Arc<AtomicI32>));
            st.0.wait();
            st.1.store(amirror_set_status_callback((*pkt).session_id, None, ptr::null_mut()), Ordering::Release);
        }
        unsafe extern "C" fn recip_status_cb(sid: u64, _ev: u32, _c: i32, _m: *const u8, _l: usize, ud: *mut core::ffi::c_void) {
            let st = &*(ud as *const (Arc<Barrier>, Arc<AtomicI32>));
            st.0.wait();
            st.1.store(amirror_set_video_callback(sid, None, ptr::null_mut()), Ordering::Release);
        }
        let v_st = Box::new((Arc::clone(&sync_bar), Arc::clone(&video_rc)));
        let s_st = Box::new((Arc::clone(&sync_bar), Arc::clone(&status_rc)));
        assert_eq!(amirror_set_video_callback(sid, Some(recip_video_cb), &*v_st as *const _ as *mut _), OK);
        assert_eq!(amirror_set_status_callback(sid, Some(recip_status_cb), &*s_st as *const _ as *mut _), OK);
        let meta = VideoFrameMeta {
            session_id: sid, pts_us: 0, frame_seq: 0, width: 16, height: 16,
            crop_left: 0, crop_top: 0, crop_right: 0, crop_bottom: 0,
            codec: StreamCodec::H264, flags: 0, color_space: Default::default(),
        };
        let tv = std::thread::spawn(move || emit_video_frame(meta, &[1, 2]));
        let ts = std::thread::spawn(move || emit_status(sid, 1, 0, "x"));
        tv.join().expect("video join");
        ts.join().expect("status join");
        assert_eq!(video_rc.load(Ordering::Acquire), crate::media::ERR_INVALID_ARG);
        assert_eq!(status_rc.load(Ordering::Acquire), crate::media::ERR_INVALID_ARG);
        assert_eq!(amirror_set_video_callback(sid, None, ptr::null_mut()), OK);
        assert_eq!(amirror_set_status_callback(sid, None, ptr::null_mut()), OK);

        // (b) Off-callback thread unregistering video drains in-flight video callback to completion.
        let entered = Arc::new(Barrier::new(2));
        let exited = Arc::new(AtomicBool::new(false));
        unsafe extern "C" fn slow_video_cb(_pkt: *const AmirrorVideoPacket, ud: *mut core::ffi::c_void) {
            let st = &*(ud as *const (Arc<Barrier>, Arc<AtomicBool>));
            st.0.wait();
            std::thread::sleep(Duration::from_millis(80));
            st.1.store(true, Ordering::Release);
        }
        let slow_st = Box::new((Arc::clone(&entered), Arc::clone(&exited)));
        assert_eq!(amirror_set_video_callback(sid, Some(slow_video_cb), &*slow_st as *const _ as *mut _), OK);
        let t_emit = std::thread::spawn(move || emit_video_frame(meta, &[3, 4]));
        entered.wait();
        let t_unreg = std::thread::spawn(move || amirror_set_video_callback(sid, None, ptr::null_mut()));
        assert_eq!(t_unreg.join().expect("unreg join"), OK);
        assert!(exited.load(Ordering::Acquire), "unregister MUST drain in-flight video callback");
        t_emit.join().expect("emit join");

        // (c) amirror_session_release from inside callback fails atomically (ERR_INVALID_ARG),
        // keeping both callbacks installed and avoiding premature teardown/tombstone.
        // Unique ID 880_202 avoids collision with media_tests.rs:68 (880_002).
        let rsid = 880_202u64;
        let rel_rc = Arc::new(AtomicI32::new(99));
        let v_hits = Arc::new(AtomicI32::new(0));
        unsafe extern "C" fn rel_in_cb(sid: u64, _ev: u32, _c: i32, _m: *const u8, _l: usize, ud: *mut core::ffi::c_void) {
            let rc = &*(ud as *const AtomicI32);
            rc.store(crate::media::amirror_session_release(sid), Ordering::Release);
        }
        unsafe extern "C" fn count_video_cb(_pkt: *const AmirrorVideoPacket, ud: *mut core::ffi::c_void) {
            (&*(ud as *const AtomicI32)).fetch_add(1, Ordering::AcqRel);
        }
        assert_eq!(amirror_set_video_callback(rsid, Some(count_video_cb), &*v_hits as *const _ as *mut _), OK);
        assert_eq!(amirror_set_status_callback(rsid, Some(rel_in_cb), &*rel_rc as *const _ as *mut _), OK);
        emit_status(rsid, 1, 0, "rel");
        assert_eq!(rel_rc.load(Ordering::Acquire), crate::media::ERR_INVALID_ARG);
        assert!(video_cbs().lock().unwrap().live.contains_key(&rsid));
        assert!(status_cbs().lock().unwrap().live.contains_key(&rsid));
        emit_video_frame(VideoFrameMeta { session_id: rsid, ..meta }, &[9]);
        assert_eq!(v_hits.load(Ordering::Acquire), 1);
        assert_eq!(crate::media::amirror_session_release(rsid), OK);
        assert!(!video_cbs().lock().unwrap().live.contains_key(&rsid));
        assert!(!status_cbs().lock().unwrap().live.contains_key(&rsid));
    }

    #[test]
    fn stale_rt_audio_producer_cannot_write_into_reused_slot() {
        let sid_a = 880_301u64;
        let sid_b = 880_302u64;
        let (slot_a, _ring_a) = claim_rt_audio_slot(sid_a).expect("claim A");
        let producer_a = rt_audio_producer_for_session(sid_a).expect("producer A");
        assert_eq!(producer_a.generation() & 1, 0);
        assert_eq!(producer_a.write_interleaved(&[0.25, -0.25]), 2);

        release_rt_audio_slot(slot_a, sid_a);
        // Reclaim slots until sid_b lands on slot_a (or claim directly).
        let (slot_b, _ring_b) = claim_rt_audio_slot(sid_b).expect("claim B");
        let producer_b = rt_audio_producer_for_session(sid_b).expect("producer B");
        assert_eq!(producer_b.generation() & 1, 0);
        if slot_b == slot_a {
            assert_ne!(producer_a.generation(), producer_b.generation());
        }

        // Retained producer_a MUST drop every write after release & reuse!
        assert_eq!(producer_a.write_interleaved(&[0.9, -0.9, 0.8, -0.8]), 0);
        let mut out_b = [0.0_f32; 4];
        assert_eq!(rt_audio_read_lockfree(sid_b, &mut out_b), 0);
        assert_eq!(out_b, [0.0; 4]);

        // Producer B still writes live PCM cleanly.
        assert_eq!(producer_b.write_interleaved(&[0.5, -0.5]), 2);
        assert_eq!(rt_audio_read_lockfree(sid_b, &mut out_b), 1);
        assert_eq!(out_b[0..2], [0.5, -0.5]);

        release_rt_audio_slot(slot_b, sid_b);
    }

    #[test]
    fn synchronized_same_slot_writer_release_reclaim_drains_cleanly() {
        let sid_a = 880_351u64;
        let sid_b = 880_352u64;
        let (slot_a, _) = claim_rt_audio_slot(sid_a).expect("claim A");
        let prod_a = rt_audio_producer_for_session(sid_a).expect("prod A");
        let slot_ref = &RT_AUDIO_SLOTS[slot_a];

        // Hold active_writers=1 to simulate an in-flight writer mid-copy during release.
        let entered = Arc::new(Barrier::new(2));
        let entered_c = Arc::clone(&entered);
        slot_ref.active_writers.fetch_add(1, Ordering::AcqRel);
        let rel_thread = std::thread::spawn(move || {
            entered_c.wait();
            release_rt_audio_slot(slot_a, sid_a);
        });
        entered.wait();
        // Wait briefly until release enters odd generation and spins on active_writers.
        std::thread::sleep(Duration::from_millis(15));
        assert_eq!(slot_ref.generation.load(Ordering::Acquire) & 1, 1);
        assert_eq!(prod_a.write_interleaved(&[0.7, -0.7]), 0);
        slot_ref.active_writers.fetch_sub(1, Ordering::AcqRel);
        rel_thread.join().expect("release drained");
        assert_eq!(slot_ref.generation.load(Ordering::Acquire) & 1, 0);

        let (slot_b, _) = claim_rt_audio_slot(sid_b).expect("claim B");
        assert_eq!(prod_a.write_interleaved(&[0.9, -0.9]), 0);
        let mut out = [0.0_f32; 4];
        assert_eq!(rt_audio_read_lockfree(sid_b, &mut out), 0);
        release_rt_audio_slot(slot_b, sid_b);
    }

    #[test]
    fn release_waits_for_active_audio_reader_before_reclaim() {
        let sid_a = 880_361u64;
        let sid_b = 880_362u64;
        let (slot_a, ring_a) = claim_rt_audio_slot(sid_a).expect("claim A");
        let slot_ref = &RT_AUDIO_SLOTS[slot_a];
        ring_a.set_muted(true);

        // Hold active_readers=1 to simulate an in-flight amirror_audio_read during release.
        let entered = Arc::new(Barrier::new(2));
        let entered_c = Arc::clone(&entered);
        let release_done = Arc::new(AtomicBool::new(false));
        let release_done_c = Arc::clone(&release_done);
        slot_ref.active_readers.fetch_add(1, Ordering::SeqCst);
        let rel_thread = std::thread::spawn(move || {
            entered_c.wait();
            release_rt_audio_slot(slot_a, sid_a);
            release_done_c.store(true, Ordering::Release);
        });
        entered.wait();
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while (slot_ref.generation.load(Ordering::SeqCst) & 1) == 0 {
            assert!(std::time::Instant::now() < deadline, "release never entered odd generation");
            std::thread::yield_now();
        }
        std::thread::sleep(Duration::from_millis(25));
        assert!(
            !release_done.load(Ordering::Acquire),
            "release_rt_audio_slot MUST wait for active_readers == 0"
        );
        // New reader entering during odd generation must observe silence immediately.
        let mut stale_out = [0.5_f32; 4];
        assert_eq!(rt_audio_read_lockfree(sid_a, &mut stale_out), 0);
        assert_eq!(stale_out, [0.0; 4]);

        slot_ref.active_readers.fetch_sub(1, Ordering::Release);
        rel_thread.join().expect("release drained");
        assert!(release_done.load(Ordering::Acquire));

        let (slot_b, ring_b) = claim_rt_audio_slot(sid_b).expect("claim B");
        assert_eq!(ring_b.write_interleaved(&[0.5, -0.5, 0.5, -0.5]), 4);
        let mut out = [0.0_f32; 4];
        assert_eq!(rt_audio_read_lockfree(sid_b, &mut out), 2);
        assert!((out[0] - 0.5).abs() < 1e-5, "reclaimed slot must start at unity unmuted");
        release_rt_audio_slot(slot_b, sid_b);
    }

    #[test]
    fn concurrent_rt_audio_claim_release_always_observes_even_generation() {
        let mut handles = Vec::new();
        for tid in 0..4u64 {
            handles.push(std::thread::spawn(move || {
                for i in 0..200u64 {
                    let sid = 880_400 + tid * 1000 + i;
                    if let Some((slot, _)) = claim_rt_audio_slot(sid) {
                        if let Some(p) = rt_audio_producer_for_session(sid) {
                            assert_eq!(p.generation() & 1, 0, "claimed slot MUST have even gen");
                            let _ = p.write_interleaved(&[0.1, -0.1]);
                        }
                        release_rt_audio_slot(slot, sid);
                    }
                }
            }));
        }
        for h in handles {
            h.join().expect("stress join");
        }
    }

}

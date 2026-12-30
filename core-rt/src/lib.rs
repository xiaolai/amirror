#![no_std]
#![deny(
    clippy::panic,
    clippy::unwrap_used,
    clippy::expect_used,
    clippy::indexing_slicing,
    clippy::integer_division
)]

//! Real-time safe (`#![no_std]`, zero-allocation, lock-free) stereo PCM audio ring
//! with click-free linear gain/mute ramping, underrun silence fade-out, and peak metering.

use core::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};

/// Default stereo interleaved sample capacity (~170 ms at 48 kHz * 2 channels).
pub const DEFAULT_STEREO_SAMPLES: usize = 16_384;

/// Default ramp length in stereo frames (~5 ms at 48 kHz) to prevent clicks on gain/mute transitions.
pub const DEFAULT_RAMP_FRAMES: usize = 240;

#[inline]
fn sanitize_sample(x: f32) -> f32 {
    if x.is_finite() {
        x.clamp(-1.0, 1.0)
    } else {
        0.0
    }
}

#[inline]
fn sanitize_gain(g: f32) -> f32 {
    if g.is_finite() {
        g.clamp(0.0, 2.0)
    } else {
        0.0
    }
}

/// Single-producer, single-consumer lock-free ring buffer for interleaved stereo `f32` PCM.
///
/// `SAMPLES` must be a power of two and at least 2 (one stereo L/R frame).
/// Audio threads only call `read_interleaved`; the decoder worker thread calls `write_interleaved`.
pub struct SpscAudioRing<const SAMPLES: usize> {
    slots: [AtomicU32; SAMPLES],
    read_idx: AtomicUsize,
    write_idx: AtomicUsize,
    target_gain_bits: AtomicU32,
    muted: AtomicBool,
    current_gain_bits: AtomicU32,
    ramp_step_frames: AtomicUsize,
    peak_bits: AtomicU32,
    underrun_count: AtomicUsize,
}

impl<const SAMPLES: usize> SpscAudioRing<SAMPLES> {
    /// Creates an empty ring buffer, returning `None` if `SAMPLES` is not an even power of two.
    pub fn new(ramp_frames: usize) -> Option<Self> {
        if SAMPLES < 2 || !SAMPLES.is_power_of_two() {
            return None;
        }
        Some(Self {
            slots: [const { AtomicU32::new(0) }; SAMPLES],
            read_idx: AtomicUsize::new(0),
            write_idx: AtomicUsize::new(0),
            target_gain_bits: AtomicU32::new(1.0_f32.to_bits()),
            muted: AtomicBool::new(false),
            current_gain_bits: AtomicU32::new(1.0_f32.to_bits()),
            ramp_step_frames: AtomicUsize::new(ramp_frames.max(1)),
            peak_bits: AtomicU32::new(0),
            underrun_count: AtomicUsize::new(0),
        })
    }

    /// Total interleaved sample capacity.
    #[inline]
    pub const fn capacity_samples(&self) -> usize {
        SAMPLES
    }

    /// Total stereo frame capacity (`SAMPLES / 2`).
    #[inline]
    pub const fn capacity_frames(&self) -> usize {
        SAMPLES >> 1
    }

    /// Sets target linear gain (clamped to `[0.0, 2.0]`). Non-blocking, safe from any thread.
    #[inline]
    pub fn set_gain(&self, gain: f32) {
        self.target_gain_bits
            .store(sanitize_gain(gain).to_bits(), Ordering::Release);
    }

    /// Sets mute state. Effective gain ramps smoothly to `0.0` or back to target gain.
    #[inline]
    pub fn set_muted(&self, muted: bool) {
        self.muted.store(muted, Ordering::Release);
    }

    /// Returns the peak absolute output amplitude observed since the last `take_peak`.
    #[inline]
    pub fn take_peak(&self) -> f32 {
        f32::from_bits(self.peak_bits.swap(0, Ordering::AcqRel))
    }

    /// Returns cumulative underrun events recorded by `read_interleaved`.
    #[inline]
    pub fn underrun_count(&self) -> usize {
        self.underrun_count.load(Ordering::Acquire)
    }

    /// Returns the number of readable interleaved samples currently buffered.
    #[inline]
    pub fn available_samples(&self) -> usize {
        let w = self.write_idx.load(Ordering::Acquire);
        let r = self.read_idx.load(Ordering::Acquire);
        w.wrapping_sub(r).min(SAMPLES)
    }

    /// Clears queued audio by advancing the read pointer to the current write pointer.
    /// Intended for producer-side or quiesced resets only.
    #[inline]
    pub fn clear(&self) {
        let w = self.write_idx.load(Ordering::Acquire);
        self.read_idx.store(w, Ordering::Release);
    }

    /// Producer side: pushes as many complete stereo sample pairs as fit without blocking.
    /// Returns the number of interleaved samples written (always even).
    pub fn write_interleaved(&self, input: &[f32]) -> usize {
        let pair_samples = input.len() & !1usize;
        if pair_samples == 0 {
            return 0;
        }
        let w = self.write_idx.load(Ordering::Relaxed);
        let r = self.read_idx.load(Ordering::Acquire);
        let used = w.wrapping_sub(r).min(SAMPLES);
        let free = SAMPLES.saturating_sub(used) & !1usize;
        let to_write = pair_samples.min(free);
        let mask = SAMPLES.wrapping_sub(1);

        let mut written = 0usize;
        while written < to_write {
            let Some(&sample) = input.get(written) else {
                break;
            };
            let slot_idx = w.wrapping_add(written) & mask;
            let Some(slot) = self.slots.get(slot_idx) else {
                break;
            };
            slot.store(sanitize_sample(sample).to_bits(), Ordering::Relaxed);
            written = written.wrapping_add(1);
        }

        if written > 0 {
            self.write_idx.store(w.wrapping_add(written), Ordering::Release);
        }
        written
    }

    /// Consumer (RT audio thread): reads interleaved stereo samples into `out`, applying
    /// click-free linear gain/mute ramping, updating the peak meter, and filling any underrun
    /// tail with silence (`0.0`). Always fills `out` completely.
    /// Returns the number of live (non-underrun) samples pulled from the ring.
    pub fn read_interleaved(&self, out: &mut [f32]) -> usize {
        let r = self.read_idx.load(Ordering::Relaxed);
        let w = self.write_idx.load(Ordering::Acquire);
        let available = w.wrapping_sub(r).min(SAMPLES) & !1usize;
        let total = out.len() & !1usize;
        let live = available.min(total);
        let mask = SAMPLES.wrapping_sub(1);

        let target_gain = if self.muted.load(Ordering::Acquire) {
            0.0
        } else {
            sanitize_gain(f32::from_bits(self.target_gain_bits.load(Ordering::Acquire)))
        };
        let mut cur_gain = sanitize_gain(f32::from_bits(self.current_gain_bits.load(Ordering::Relaxed)));
        let ramp_frames = self.ramp_step_frames.load(Ordering::Acquire).max(1) as f32;
        let inv_ramp = 1.0 / ramp_frames;
        let max_delta = (target_gain - cur_gain).abs();
        let step_per_frame = if max_delta > 0.0 {
            (1.0_f32 * inv_ramp).max(max_delta * inv_ramp)
        } else {
            0.0
        };

        let mut peak = 0.0_f32;
        let mut pos = 0usize;

        while pos < live {
            cur_gain = advance_gain(cur_gain, target_gain, step_per_frame);
            if let (Some(slot_l), Some(out_l)) = (self.slots.get(r.wrapping_add(pos) & mask), out.get_mut(pos)) {
                let s = sanitize_sample(f32::from_bits(slot_l.load(Ordering::Relaxed))) * cur_gain;
                *out_l = s;
                let a = s.abs();
                if a > peak {
                    peak = a;
                }
            }
            let pos_r = pos.wrapping_add(1);
            if let (Some(slot_r), Some(out_r)) = (self.slots.get(r.wrapping_add(pos_r) & mask), out.get_mut(pos_r)) {
                let s = sanitize_sample(f32::from_bits(slot_r.load(Ordering::Relaxed))) * cur_gain;
                *out_r = s;
                let a = s.abs();
                if a > peak {
                    peak = a;
                }
            }
            pos = pos.wrapping_add(2);
        }

        if live > 0 {
            self.read_idx.store(r.wrapping_add(live), Ordering::Release);
        }

        if live < out.len() {
            if let Some(tail) = out.get_mut(live..) {
                for sample in tail.iter_mut() {
                    *sample = 0.0;
                }
            }
            if live < total {
                self.underrun_count.fetch_add(1, Ordering::Release);
            }
        }

        self.current_gain_bits.store(cur_gain.to_bits(), Ordering::Release);
        // IEEE-754 finite non-negative f32 preserves order under unsigned bit comparison.
        if peak.is_finite() && peak > 0.0 {
            self.peak_bits.fetch_max(peak.to_bits(), Ordering::AcqRel);
        }
        live
    }
}

#[inline]
fn advance_gain(current: f32, target: f32, step: f32) -> f32 {
    if step <= 0.0 {
        return target;
    }
    if current < target {
        (current + step).min(target)
    } else if current > target {
        (current - step).max(target)
    } else {
        target
    }
}

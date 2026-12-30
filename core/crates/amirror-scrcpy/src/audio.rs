//! Opus audio decode bridge pushing stereo 48 kHz `f32` PCM into `core-rt::SpscAudioRing`.
//!
//! When built with `--features audio-opus`, links system BSD-3 `libopus` dynamically.
//! When disabled, fails closed with `AudioStatus::Unsupported` rather than faking audio capture.

use core_rt::{SpscAudioRing, DEFAULT_STEREO_SAMPLES};
use std::sync::Arc;

pub const OPUS_SAMPLE_RATE: i32 = 48_000;
pub const OPUS_CHANNELS: i32 = 2;
pub const MAX_FRAME_SAMPLES_PER_CH: usize = 5_760; // 120 ms at 48 kHz

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AudioStatus {
    Supported,
    Unsupported { reason: &'static str },
}

pub fn audio_support_status() -> AudioStatus {
    #[cfg(feature = "audio-opus")]
    {
        AudioStatus::Supported
    }
    #[cfg(not(feature = "audio-opus"))]
    {
        AudioStatus::Unsupported {
            reason: "libopus feature disabled at build time (audio-opus)",
        }
    }
}

#[cfg(feature = "audio-opus")]
mod sys {
    use std::ffi::c_int;
    pub enum OpusDecoder {}
    extern "C" {
        pub fn opus_decoder_create(fs: i32, channels: c_int, error: *mut c_int) -> *mut OpusDecoder;
        pub fn opus_decode_float(
            st: *mut OpusDecoder,
            data: *const u8,
            len: i32,
            pcm: *mut f32,
            frame_size: c_int,
            decode_fec: c_int,
        ) -> c_int;
        pub fn opus_decoder_destroy(st: *mut OpusDecoder);
    }
}

pub struct OpusRingDecoder {
    #[cfg(feature = "audio-opus")]
    decoder: *mut sys::OpusDecoder,
    ring: Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>,
    #[cfg(feature = "audio-opus")]
    scratch: Vec<f32>,
}

#[cfg(feature = "audio-opus")]
unsafe impl Send for OpusRingDecoder {}

impl OpusRingDecoder {
    pub fn new(ring: Arc<SpscAudioRing<DEFAULT_STEREO_SAMPLES>>) -> Result<Self, String> {
        #[cfg(feature = "audio-opus")]
        {
            let mut err = 0;
            let decoder = unsafe { sys::opus_decoder_create(OPUS_SAMPLE_RATE, OPUS_CHANNELS, &mut err) };
            if decoder.is_null() || err != 0 {
                return Err(format!("opus_decoder_create failed (err={err})"));
            }
            Ok(Self {
                decoder,
                ring,
                scratch: vec![0.0_f32; MAX_FRAME_SAMPLES_PER_CH * OPUS_CHANNELS as usize],
            })
        }
        #[cfg(not(feature = "audio-opus"))]
        {
            let _ = ring;
            Err("UNSUPPORTED: audio-opus feature not enabled".to_string())
        }
    }

    pub fn decode_packet(&mut self, opus_bytes: &[u8]) -> Result<usize, String> {
        #[cfg(feature = "audio-opus")]
        {
            if opus_bytes.is_empty() || opus_bytes.len() > i32::MAX as usize {
                return Err("invalid Opus packet length".to_string());
            }
            let frames = unsafe {
                sys::opus_decode_float(
                    self.decoder,
                    opus_bytes.as_ptr(),
                    opus_bytes.len() as i32,
                    self.scratch.as_mut_ptr(),
                    MAX_FRAME_SAMPLES_PER_CH as i32,
                    0,
                )
            };
            if frames < 0 {
                return Err(format!("opus_decode_float failed (code={frames})"));
            }
            let samples = (frames as usize) * OPUS_CHANNELS as usize;
            Ok(self.ring.write_interleaved(&self.scratch[..samples]))
        }
        #[cfg(not(feature = "audio-opus"))]
        {
            let _ = opus_bytes;
            let _ = &self.ring;
            Err("UNSUPPORTED: audio-opus feature not enabled".to_string())
        }
    }
}

#[cfg(feature = "audio-opus")]
impl Drop for OpusRingDecoder {
    fn drop(&mut self) {
        if !self.decoder.is_null() {
            unsafe {
                sys::opus_decoder_destroy(self.decoder);
            }
            self.decoder = std::ptr::null_mut();
        }
    }
}

//! Audio decode bridge pushing stereo 48 kHz `f32` PCM into `core-rt::SpscAudioRing`.
//!
//! - When built with `--features audio-opus` (default on macOS/Linux): links BSD-3 `libopus`
//!   (statically via `libopus.a` on macOS so packaged `.app` bundles need no Homebrew dylib;
//!   dynamically via `pkg-config` on Linux) and decodes `scrcpy-server` Opus packets.
//! - When built with `--no-default-features` (e.g., cross-compiled Windows ARM64 or hosts
//!   without `libopus`): `active_audio_codec()` selects `AudioCodecKind::Raw` (`audio_codec=raw`,
//!   48 kHz stereo `i16` LE -> `f32`) so real device audio still streams without faking capture.

use core_rt::{SpscAudioRing, DEFAULT_STEREO_SAMPLES};
use std::sync::Arc;

pub const OPUS_SAMPLE_RATE: i32 = 48_000;
pub const OPUS_CHANNELS: i32 = 2;
pub const MAX_FRAME_SAMPLES_PER_CH: usize = 5_760; // 120 ms at 48 kHz

pub const CODEC_ID_OPUS: u32 = 0x6f70_7573; // "opus"
pub const CODEC_ID_RAW: u32 = 0x0072_6177; // "\0raw" per scrcpy 5.0.1 AudioCodec.java

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AudioCodecKind {
    Opus,
    Raw,
}

impl AudioCodecKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Opus => "opus",
            Self::Raw => "raw",
        }
    }

    pub fn codec_id(self) -> u32 {
        match self {
            Self::Opus => CODEC_ID_OPUS,
            Self::Raw => CODEC_ID_RAW,
        }
    }
}

pub fn active_audio_codec() -> AudioCodecKind {
    #[cfg(feature = "audio-opus")]
    {
        AudioCodecKind::Opus
    }
    #[cfg(not(feature = "audio-opus"))]
    {
        AudioCodecKind::Raw
    }
}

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
        AudioStatus::Supported
    }
}

pub fn opus_support_status() -> AudioStatus {
    #[cfg(feature = "audio-opus")]
    {
        AudioStatus::Supported
    }
    #[cfg(not(feature = "audio-opus"))]
    {
        AudioStatus::Unsupported {
            reason: "libopus feature disabled at build time (using audio_codec=raw fallback)",
        }
    }
}

/// Converts interleaved 48 kHz stereo `i16` LE PCM bytes (`audio_codec=raw`) into `f32`
/// samples and feeds complete stereo frames to `write_batch` (enabling generation-checked
/// producers to guard every single write). Returns total samples written.
pub fn push_raw_pcm_i16le_with<F>(bytes: &[u8], mut write_batch: F) -> usize
where
    F: FnMut(&[f32]) -> usize,
{
    let mut batch = [0.0_f32; 512];
    let mut total_written = 0usize;
    let mut offset = 0usize;
    let usable = bytes.len() & !3usize; // 4 bytes per stereo frame (L i16 LE, R i16 LE)

    while offset < usable {
        let mut count = 0usize;
        while offset < usable && count + 1 < batch.len() {
            let l = i16::from_le_bytes([bytes[offset], bytes[offset + 1]]);
            let r = i16::from_le_bytes([bytes[offset + 2], bytes[offset + 3]]);
            batch[count] = (l as f32) / 32768.0;
            batch[count + 1] = (r as f32) / 32768.0;
            count += 2;
            offset += 4;
        }
        if count > 0 {
            let wrote = write_batch(&batch[..count]);
            total_written += wrote;
            if wrote < count {
                break;
            }
        }
    }
    total_written
}

/// Converts interleaved 48 kHz stereo `i16` LE PCM bytes (`audio_codec=raw`) into `f32`
/// samples and writes complete stereo frames into `ring`. Returns samples written.
pub fn push_raw_pcm_i16le(ring: &SpscAudioRing<DEFAULT_STEREO_SAMPLES>, bytes: &[u8]) -> usize {
    push_raw_pcm_i16le_with(bytes, |batch| ring.write_interleaved(batch))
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
            let decoder =
                unsafe { sys::opus_decoder_create(OPUS_SAMPLE_RATE, OPUS_CHANNELS, &mut err) };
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
            let ring = Arc::clone(&self.ring);
            self.decode_packet_with(opus_bytes, |pcm| ring.write_interleaved(pcm))
        }
        #[cfg(not(feature = "audio-opus"))]
        {
            self.decode_packet_with(opus_bytes, |_| 0)
        }
    }

    /// Decodes an Opus packet directly into scratch storage and passes the decoded interleaved
    /// stereo `f32` PCM slice to `write_pcm`, letting generation-checked producers drop stale writes.
    pub fn decode_packet_with<F>(&mut self, opus_bytes: &[u8], mut write_pcm: F) -> Result<usize, String>
    where
        F: FnMut(&[f32]) -> usize,
    {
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
            Ok(write_pcm(&self.scratch[..samples]))
        }
        #[cfg(not(feature = "audio-opus"))]
        {
            let _ = opus_bytes;
            let _ = &mut write_pcm;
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

#[cfg(test)]
mod tests {
    use super::*;
    use core_rt::DEFAULT_RAMP_FRAMES;

    #[test]
    fn raw_pcm_i16le_pushes_stereo_f32_into_ring() {
        let ring = SpscAudioRing::<DEFAULT_STEREO_SAMPLES>::new(DEFAULT_RAMP_FRAMES).expect("ring");
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&16384i16.to_le_bytes()); // +0.5
        bytes.extend_from_slice(&(-16384i16).to_le_bytes()); // -0.5
        bytes.extend_from_slice(&i16::MIN.to_le_bytes()); // -1.0
        bytes.extend_from_slice(&i16::MAX.to_le_bytes()); // ~+1.0
        bytes.push(0xAA); // trailing incomplete frame ignored
        let wrote = push_raw_pcm_i16le(&ring, &bytes);
        assert_eq!(wrote, 4);
        let mut out = [0.0_f32; 4];
        let live = ring.read_interleaved(&mut out);
        assert_eq!(live, 4);
        assert!((out[0] - 0.5).abs() < 1e-4);
        assert!((out[1] + 0.5).abs() < 1e-4);
        assert!((out[2] + 1.0).abs() < 1e-4);
        assert!(out[3] > 0.99 && out[3] <= 1.0);
    }

    #[cfg(feature = "audio-opus")]
    #[test]
    fn opus_decoder_decodes_real_rfc6716_packet_into_nonzero_ring_pcm() {
        use std::ffi::c_int;
        const OPUS_APPLICATION_AUDIO: c_int = 2049;
        enum OpusEncoder {}
        extern "C" {
            fn opus_encoder_create(
                fs: i32,
                channels: c_int,
                application: c_int,
                error: *mut c_int,
            ) -> *mut OpusEncoder;
            fn opus_encode_float(
                st: *mut OpusEncoder,
                pcm: *const f32,
                frame_size: c_int,
                data: *mut u8,
                max_data_bytes: i32,
            ) -> i32;
            fn opus_encoder_destroy(st: *mut OpusEncoder);
        }

        let frame_size = 960usize; // 20 ms at 48 kHz
        let mut sine = vec![0.0_f32; frame_size * 2];
        for i in 0..frame_size {
            let phase = 2.0 * std::f32::consts::PI * 440.0 * (i as f32) / (OPUS_SAMPLE_RATE as f32);
            let s = 0.5 * phase.sin();
            sine[i * 2] = s;
            sine[i * 2 + 1] = -s;
        }

        let mut enc_err = 0;
        let enc = unsafe {
            opus_encoder_create(OPUS_SAMPLE_RATE, OPUS_CHANNELS, OPUS_APPLICATION_AUDIO, &mut enc_err)
        };
        assert!(!enc.is_null() && enc_err == 0, "opus_encoder_create err={enc_err}");
        let mut pkt = [0u8; 4000];
        let encoded_len = unsafe {
            opus_encode_float(
                enc,
                sine.as_ptr(),
                frame_size as c_int,
                pkt.as_mut_ptr(),
                pkt.len() as i32,
            )
        };
        unsafe { opus_encoder_destroy(enc) };
        assert!(encoded_len > 2, "expected real Opus packet, got {encoded_len}");

        let ring = Arc::new(
            SpscAudioRing::<DEFAULT_STEREO_SAMPLES>::new(DEFAULT_RAMP_FRAMES).expect("ring"),
        );
        let mut dec = OpusRingDecoder::new(Arc::clone(&ring)).expect("decoder");
        let written = dec
            .decode_packet(&pkt[..encoded_len as usize])
            .expect("decode_packet");
        assert_eq!(written, frame_size * 2);

        let mut out = vec![0.0_f32; frame_size * 2];
        let live = ring.read_interleaved(&mut out);
        assert_eq!(live, frame_size * 2);
        let max_abs = out
            .iter()
            .copied()
            .map(|v| {
                assert!(v.is_finite());
                v.abs()
            })
            .fold(0.0_f32, f32::max);
        assert!(max_abs > 0.05, "expected non-zero decoded PCM, max_abs={max_abs}");
    }
}

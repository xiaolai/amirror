//! Safe Rust wrapper over the shared FFmpeg 9 H.264/H.265 Annex-B decode shim.

use std::ffi::CStr;
use std::os::raw::{c_char, c_int};
use std::path::Path;
use std::ptr;
use std::slice;

#[repr(C)]
pub struct FfmpegDecoderHandle {
    _private: [u8; 0],
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
#[allow(dead_code)]
pub struct DmabufPlane {
    pub fd: c_int,
    pub offset: u32,
    pub stride: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug)]
struct RawFfmpegFrame {
    width: u32,
    height: u32,
    bgra_stride: u32,
    bgra_data: *const u8,
    bgra_len: usize,
    hw_accel_active: c_int,
    has_dmabuf: c_int,
    drm_fourcc: u32,
    drm_modifier: u64,
    num_planes: c_int,
    planes: [DmabufPlane; 4],
    pts_us: i64,
}

impl Default for RawFfmpegFrame {
    fn default() -> Self {
        Self {
            width: 0,
            height: 0,
            bgra_stride: 0,
            bgra_data: ptr::null(),
            bgra_len: 0,
            hw_accel_active: 0,
            has_dmabuf: 0,
            drm_fourcc: 0,
            drm_modifier: 0,
            num_planes: 0,
            planes: [DmabufPlane {
                fd: -1,
                offset: 0,
                stride: 0,
            }; 4],
            pts_us: 0,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VideoCodecKind {
    H264 = 0,
    Hevc = 1,
}

extern "C" {
    fn amirror_ff_available() -> i32;
    fn amirror_ff_decoder_create(codec: c_int, prefer_vaapi: c_int) -> *mut FfmpegDecoderHandle;
    fn amirror_ff_decoder_destroy(dec: *mut FfmpegDecoderHandle);
    #[allow(dead_code)]
    fn amirror_ff_decoder_reset(dec: *mut FfmpegDecoderHandle, codec: c_int) -> i32;
    fn amirror_ff_decoder_decode(
        dec: *mut FfmpegDecoderHandle,
        codec: c_int,
        data: *const u8,
        len: usize,
        pts_us: i64,
        is_config: c_int,
        want_bgra: c_int,
        out_frame: *mut RawFfmpegFrame,
    ) -> i32;
    fn amirror_ff_decoder_flush(
        dec: *mut FfmpegDecoderHandle,
        want_bgra: c_int,
        out_frame: *mut RawFfmpegFrame,
    ) -> i32;
    fn amirror_ff_decoder_ensure_bgra(
        dec: *mut FfmpegDecoderHandle,
        frame: *mut RawFfmpegFrame,
    ) -> i32;
    fn amirror_ff_frame_release_dmabuf(frame: *mut RawFfmpegFrame);
    fn amirror_ff_decoder_hw_accel(dec: *const FfmpegDecoderHandle) -> i32;
    fn amirror_ff_decoder_backend_name(dec: *const FfmpegDecoderHandle) -> *const c_char;
    fn amirror_ff_decoder_last_error(dec: *const FfmpegDecoderHandle) -> *const c_char;
}

pub fn ffmpeg_available() -> bool {
    unsafe { amirror_ff_available() != 0 }
}

#[allow(dead_code)]
pub struct DmabufPlanes {
    pub fourcc: u32,
    pub modifier: u64,
    pub planes: Vec<DmabufPlane>,
}

#[allow(dead_code)]
impl DmabufPlanes {
    /// Closes all owned DMABuf file descriptors at most once (idempotent).
    pub fn close_once(&mut self) {
        if self.planes.is_empty() {
            return;
        }
        let mut raw = RawFfmpegFrame::default();
        raw.has_dmabuf = 1;
        raw.num_planes = self.planes.len().min(4) as i32;
        for (i, p) in self.planes.iter_mut().enumerate().take(4) {
            raw.planes[i] = *p;
            p.fd = -1;
        }
        unsafe { amirror_ff_frame_release_dmabuf(&mut raw) };
        self.planes.clear();
    }
}

impl Drop for DmabufPlanes {
    fn drop(&mut self) {
        self.close_once();
    }
}

/// Thread-safe single-close guard bridging `DmabufPlanes` ownership into GTK's
/// `GDestroyNotify` callback so FDs close exactly once on both success and error paths.
#[allow(dead_code)]
pub struct DmabufFdGuard {
    inner: std::sync::Mutex<Option<DmabufPlanes>>,
}

#[allow(dead_code)]
impl DmabufFdGuard {
    pub fn new(planes: DmabufPlanes) -> Self {
        Self {
            inner: std::sync::Mutex::new(Some(planes)),
        }
    }

    pub fn release_now(&self) -> bool {
        if let Ok(mut slot) = self.inner.lock() {
            if let Some(mut planes) = slot.take() {
                planes.close_once();
                return true;
            }
        }
        false
    }
}

impl Drop for DmabufFdGuard {
    fn drop(&mut self) {
        let _ = self.release_now();
    }
}

pub struct DecodedFrame {
    pub width: u32,
    pub height: u32,
    pub bgra_stride: u32,
    pub bgra: Vec<u8>,
    #[allow(dead_code)]
    pub dmabuf: Option<DmabufPlanes>,
    #[allow(dead_code)]
    pub hw_accel_active: bool,
    pub backend_name: String,
    #[allow(dead_code)]
    pub pts_us: i64,
}

pub struct FfmpegDecoder {
    raw: *mut FfmpegDecoderHandle,
}

unsafe impl Send for FfmpegDecoder {}

impl FfmpegDecoder {
    pub fn new(codec: VideoCodecKind, prefer_vaapi: bool) -> Result<Self, String> {
        if !ffmpeg_available() {
            return Err("FFmpeg decoder was not compiled into this binary".to_string());
        }
        let raw = unsafe { amirror_ff_decoder_create(codec as c_int, c_int::from(prefer_vaapi)) };
        if raw.is_null() {
            return Err("Failed to initialize FFmpeg decoder context".to_string());
        }
        Ok(Self { raw })
    }

    #[allow(dead_code)]
    pub fn reset(&mut self, codec: VideoCodecKind) -> Result<(), String> {
        let rc = unsafe { amirror_ff_decoder_reset(self.raw, codec as c_int) };
        if rc < 0 {
            Err(self.last_error())
        } else {
            Ok(())
        }
    }

    pub fn backend_name(&self) -> String {
        unsafe {
            let ptr = amirror_ff_decoder_backend_name(self.raw);
            if ptr.is_null() {
                "unknown".to_string()
            } else {
                CStr::from_ptr(ptr).to_string_lossy().into_owned()
            }
        }
    }

    #[allow(dead_code)]
    pub fn hw_accel_active(&self) -> bool {
        unsafe { amirror_ff_decoder_hw_accel(self.raw) != 0 }
    }

    pub fn last_error(&self) -> String {
        unsafe {
            let ptr = amirror_ff_decoder_last_error(self.raw);
            if ptr.is_null() {
                "unknown FFmpeg error".to_string()
            } else {
                CStr::from_ptr(ptr).to_string_lossy().into_owned()
            }
        }
    }

    fn take_frame(&mut self, mut raw_frame: RawFfmpegFrame) -> Result<DecodedFrame, String> {
        let backend_name = self.backend_name();
        let hw_accel_active = raw_frame.hw_accel_active != 0;

        // Always keep BGRA bytes available as a safe fallback for software/Broadway rendering.
        if raw_frame.bgra_data.is_null() || raw_frame.bgra_len == 0 {
            let rc = unsafe { amirror_ff_decoder_ensure_bgra(self.raw, &mut raw_frame) };
            if rc < 0 {
                unsafe { amirror_ff_frame_release_dmabuf(&mut raw_frame) };
                return Err(self.last_error());
            }
        }

        let bgra = if !raw_frame.bgra_data.is_null() && raw_frame.bgra_len > 0 {
            unsafe { slice::from_raw_parts(raw_frame.bgra_data, raw_frame.bgra_len) }.to_vec()
        } else {
            Vec::new()
        };

        let dmabuf = if raw_frame.has_dmabuf != 0 && raw_frame.num_planes > 0 {
            let count = (raw_frame.num_planes as usize).min(4);
            let mut planes = Vec::with_capacity(count);
            for i in 0..count {
                planes.push(raw_frame.planes[i]);
                raw_frame.planes[i].fd = -1;
            }
            Some(DmabufPlanes {
                fourcc: raw_frame.drm_fourcc,
                modifier: raw_frame.drm_modifier,
                planes,
            })
        } else {
            unsafe { amirror_ff_frame_release_dmabuf(&mut raw_frame) };
            None
        };

        Ok(DecodedFrame {
            width: raw_frame.width,
            height: raw_frame.height,
            bgra_stride: raw_frame.bgra_stride,
            bgra,
            dmabuf,
            hw_accel_active,
            backend_name,
            pts_us: raw_frame.pts_us,
        })
    }

    pub fn decode(
        &mut self,
        codec: VideoCodecKind,
        data: &[u8],
        pts_us: i64,
        is_config: bool,
        want_bgra: bool,
    ) -> Result<Option<DecodedFrame>, String> {
        let mut raw_frame = RawFfmpegFrame::default();
        let rc = unsafe {
            amirror_ff_decoder_decode(
                self.raw,
                codec as c_int,
                if data.is_empty() { ptr::null() } else { data.as_ptr() },
                data.len(),
                pts_us,
                c_int::from(is_config),
                c_int::from(want_bgra),
                &mut raw_frame,
            )
        };
        if rc < 0 {
            unsafe { amirror_ff_frame_release_dmabuf(&mut raw_frame) };
            return Err(self.last_error());
        }
        if rc == 0 {
            unsafe { amirror_ff_frame_release_dmabuf(&mut raw_frame) };
            return Ok(None);
        }
        self.take_frame(raw_frame).map(Some)
    }

    pub fn flush(&mut self, want_bgra: bool) -> Result<Option<DecodedFrame>, String> {
        let mut raw_frame = RawFfmpegFrame::default();
        let rc = unsafe { amirror_ff_decoder_flush(self.raw, c_int::from(want_bgra), &mut raw_frame) };
        if rc < 0 {
            unsafe { amirror_ff_frame_release_dmabuf(&mut raw_frame) };
            return Err(self.last_error());
        }
        if rc == 0 {
            unsafe { amirror_ff_frame_release_dmabuf(&mut raw_frame) };
            return Ok(None);
        }
        self.take_frame(raw_frame).map(Some)
    }
}

impl Drop for FfmpegDecoder {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { amirror_ff_decoder_destroy(self.raw) };
            self.raw = ptr::null_mut();
        }
    }
}

/// Decodes the first frame from an Annex-B `.h264` or `.hevc` file for smoke preview / tests.
pub fn decode_annexb_file(path: &Path, codec: VideoCodecKind, prefer_vaapi: bool) -> Result<DecodedFrame, String> {
    let bytes = std::fs::read(path)
        .map_err(|e| format!("read Annex-B file {}: {e}", path.display()))?;
    let mut dec = FfmpegDecoder::new(codec, prefer_vaapi)?;
    if let Some(frame) = dec.decode(codec, &bytes, 0, false, true)? {
        return Ok(frame);
    }
    if let Some(frame) = dec.flush(true)? {
        return Ok(frame);
    }
    Err(format!("No decodable video frame found in {}", path.display()))
}

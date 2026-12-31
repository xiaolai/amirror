//! Direct `scrcpy-server` 5.0.1 session transport:
//! - Single-writer control socket (`mpsc` -> `write_all` raced against `shutdown_rx`
//!   + `Shutdown::Both` before drop).
//! - Fail-closed device-message reader (never `buf.clear()`).
//! - Video socket reader emitting immutable `VideoFrameMeta` + borrowed Annex-B slices
//!   with VUI `ColorSpaceTag` extraction, live first-frame watchdog (`NoData` vs `Undecodable`),
//!   and optional streaming fMP4 recording tee gated on post-init keyframes with exact
//!   previous-sample `pts_us` duration assignment and mid-recording config-change finalization.
//! - In-process `GET_CLIPBOARD` / `SET_CLIPBOARD` / `INJECT_TEXT` replacing `send-text.pl`
//!   (Unicode/CJK and `>300B` routed via `SET_CLIPBOARD(paste=true)` with prior-clipboard restore).

pub use crate::audio::{CODEC_ID_OPUS, CODEC_ID_RAW};
use amirror_proto::mp4::{Fmp4Muxer, MuxVideoCodec};
use amirror_proto::reconnect::{
    first_frame_watchdog, parse_scrcpy_v5_video_header, ScrcpyV5VideoHeader,
    MAX_VIDEO_PACKET_BYTES, WATCHDOG_NO_DATA, WATCHDOG_UNDECODABLE,
};
use amirror_proto::scrcpy_msg::{
    encode_get_clipboard, encode_inject_text, encode_set_clipboard, parse_device_message,
    ParseDeviceMsgOutcome, ScrcpyDeviceMessage, COPY_KEY_NONE,
};
use amirror_proto::vui::{
    parse_h264_sps_from_annexb, parse_hevc_sps_from_annexb, split_annexb_nalus, ColorSpaceTag,
    VideoSpsInfo,
};
use std::future::Future;
use std::io::Write;
use std::net::Shutdown;
use std::pin::Pin;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt, ReadBuf};
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot};

pub const CODEC_ID_H264: u32 = 0x6832_3634; // "h264"
pub const CODEC_ID_H265: u32 = 0x6832_3635; // "h265"

pub const VIDEO_FLAG_CONFIG: u8 = 1 << 0;
pub const VIDEO_FLAG_KEYFRAME: u8 = 1 << 1;

/// Maximum UTF-8 byte length sent directly via `INJECT_TEXT` (printable ASCII only).
/// Non-ASCII/CJK or longer strings route through `SET_CLIPBOARD(paste=true)` with restore.
pub const MAX_DIRECT_INJECT_TEXT_BYTES: usize = 300;

/// Returns `true` iff `text` is short printable ASCII safe for `INJECT_TEXT`.
pub fn is_direct_inject_text_safe(text: &str) -> bool {
    !text.is_empty()
        && text.len() <= MAX_DIRECT_INJECT_TEXT_BYTES
        && text.bytes().all(|b| (0x20..=0x7E).contains(&b))
}

/// Builds primary + optional restore control frames for Unicode/CJK-safe text injection.
///
/// - Short printable ASCII (`<= 300B`): `(INJECT_TEXT, None)`.
/// - Non-ASCII/CJK/control/`> 300B`: `(SET_CLIPBOARD(seq, paste=true, text), optional restore)`.
pub fn encode_text_commit_frames(
    text: &str,
    seq: u64,
    prior_clipboard: Option<&str>,
) -> Result<(Vec<u8>, Option<Vec<u8>>), &'static str> {
    if is_direct_inject_text_safe(text) {
        return Ok((encode_inject_text(text)?, None));
    }
    let primary = encode_set_clipboard(seq, true, text)?;
    let restore = match prior_clipboard {
        Some(prev) if prev != text => Some(encode_set_clipboard(seq.wrapping_add(1), false, prev)?),
        _ => None,
    };
    Ok((primary, restore))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StreamCodec {
    H264,
    Hevc,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VideoFrameMeta {
    pub session_id: u64,
    pub pts_us: u64,
    pub frame_seq: u64,
    pub width: u32,
    pub height: u32,
    pub crop_left: u32,
    pub crop_top: u32,
    pub crop_right: u32,
    pub crop_bottom: u32,
    pub codec: StreamCodec,
    pub flags: u8,
    pub color_space: ColorSpaceTag,
}

enum ControlCmd {
    Frame(Vec<u8>),
    Batch(Vec<Vec<u8>>),
    FrameAck(Vec<u8>, oneshot::Sender<bool>),
}

/// Read half paired with `ControlWriterHandle`.
///
/// On Windows Winsock, `shutdown(SD_BOTH)` on a duplicated socket handle does not reliably wake
/// a pending Tokio/mio `OwnedReadHalf::read` when the peer is stalled and the send buffer is full.
/// Polling a oneshot shutdown channel alongside `inner` guarantees prompt EOF on explicit
/// `ControlWriterHandle::shutdown()` across macOS, Linux, and Windows, while dropping the writer
/// handle without calling `shutdown()` lets `inner` drain subsequent peer bytes until real EOF.
pub struct ControlReaderHalf {
    inner: OwnedReadHalf,
    shutdown_rx: oneshot::Receiver<()>,
    shutdown_seen: bool,
    shutdown_rx_closed: bool,
}

impl AsyncRead for ControlReaderHalf {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<std::io::Result<()>> {
        if self.shutdown_seen {
            return Poll::Ready(Ok(()));
        }
        if !self.shutdown_rx_closed {
            match Pin::new(&mut self.shutdown_rx).poll(cx) {
                Poll::Ready(Ok(())) => {
                    self.shutdown_seen = true;
                    return Poll::Ready(Ok(()));
                }
                Poll::Ready(Err(_)) => {
                    // Writer handle was dropped without explicit shutdown(); keep reading until EOF.
                    self.shutdown_rx_closed = true;
                }
                Poll::Pending => {}
            }
        }
        Pin::new(&mut self.inner).poll_read(cx, buf)
    }
}

/// Single-writer handle owning the send side of the `scrcpy` control socket.
#[derive(Clone)]
pub struct ControlWriterHandle {
    tx: mpsc::Sender<ControlCmd>,
    shutdown_tx: Arc<tokio::sync::Mutex<Option<oneshot::Sender<()>>>>,
    reader_shutdown_tx: Arc<Mutex<Option<oneshot::Sender<()>>>>,
    killer: Arc<Mutex<Option<std::net::TcpStream>>>,
}

impl ControlWriterHandle {
    pub fn spawn(writer: OwnedWriteHalf) -> Self {
        Self::spawn_with_killer_and_cap(writer, None, 256, None)
    }

    fn spawn_with_killer(
        writer: OwnedWriteHalf,
        killer: Option<std::net::TcpStream>,
        reader_shutdown_tx: Option<oneshot::Sender<()>>,
    ) -> Self {
        Self::spawn_with_killer_and_cap(writer, killer, 256, reader_shutdown_tx)
    }

    fn spawn_with_killer_and_cap(
        mut writer: OwnedWriteHalf,
        killer: Option<std::net::TcpStream>,
        cap: usize,
        reader_shutdown_tx: Option<oneshot::Sender<()>>,
    ) -> Self {
        let (tx, mut rx) = mpsc::channel::<ControlCmd>(cap);
        let (shutdown_tx, mut shutdown_rx) = oneshot::channel::<()>();
        let killer_arc = Arc::new(Mutex::new(killer));
        let killer_for_task = Arc::clone(&killer_arc);

        tokio::spawn(async move {
            let mut explicit_shutdown = false;
            let mut shutdown_rx_open = true;
            loop {
                let maybe_msg = if shutdown_rx_open {
                    tokio::select! {
                        biased;
                        res = &mut shutdown_rx => {
                            if res.is_ok() {
                                explicit_shutdown = true;
                                break;
                            }
                            // Writer handle dropped without explicit shutdown(): drain queued frames
                            // and close only the write half cleanly (SHUT_WR).
                            shutdown_rx_open = false;
                            rx.recv().await
                        }
                        m = rx.recv() => m,
                    }
                } else {
                    rx.recv().await
                };
                let Some(cmd) = maybe_msg else {
                    break;
                };
                let write_fut = async {
                    match cmd {
                        ControlCmd::Frame(bytes) => {
                            writer.write_all(&bytes).await?;
                            writer.flush().await
                        }
                        ControlCmd::Batch(frames) => {
                            for bytes in frames {
                                writer.write_all(&bytes).await?;
                            }
                            writer.flush().await
                        }
                        ControlCmd::FrameAck(bytes, ack) => {
                            let w = match writer.write_all(&bytes).await {
                                Ok(()) => writer.flush().await,
                                Err(e) => Err(e),
                            };
                            let _ = ack.send(w.is_ok());
                            w
                        }
                    }
                };
                tokio::pin!(write_fut);
                let write_res = if shutdown_rx_open {
                    tokio::select! {
                        biased;
                        res = &mut shutdown_rx => {
                            if res.is_ok() {
                                explicit_shutdown = true;
                                break;
                            }
                            shutdown_rx_open = false;
                            write_fut.await
                        }
                        res = &mut write_fut => res,
                    }
                } else {
                    write_fut.await
                };
                if write_res.is_err() {
                    explicit_shutdown = true;
                    break;
                }
            }
            if explicit_shutdown {
                if let Ok(mut k) = killer_for_task.lock() {
                    if let Some(sock) = k.take() {
                        let _ = sock.shutdown(Shutdown::Both);
                    }
                }
            }
            let _ = writer.shutdown().await;
            drop(writer);
        });
        Self {
            tx,
            shutdown_tx: Arc::new(tokio::sync::Mutex::new(Some(shutdown_tx))),
            reader_shutdown_tx: Arc::new(Mutex::new(reader_shutdown_tx)),
            killer: killer_arc,
        }
    }

    pub async fn send(&self, bytes: Vec<u8>) -> Result<(), &'static str> {
        self.tx
            .send(ControlCmd::Frame(bytes))
            .await
            .map_err(|_| "control channel closed")
    }

    /// Sends a frame and waits until the writer task finishes `write_all` + `flush`.
    /// Call before `shutdown()` when a final frame (e.g. clipboard restore) must precede EOF.
    pub async fn send_and_wait(&self, bytes: Vec<u8>, timeout: Duration) -> Result<(), &'static str> {
        let (ack_tx, ack_rx) = oneshot::channel();
        tokio::time::timeout(timeout, self.tx.send(ControlCmd::FrameAck(bytes, ack_tx)))
            .await
            .map_err(|_| "control send timeout")?
            .map_err(|_| "control channel closed")?;
        match tokio::time::timeout(timeout, ack_rx).await {
            Ok(Ok(true)) => Ok(()),
            Ok(Ok(false)) => Err("control write failed"),
            _ => Err("control ack timeout"),
        }
    }

    pub fn try_send(&self, bytes: Vec<u8>) -> Result<(), &'static str> {
        self.tx
            .try_send(ControlCmd::Frame(bytes))
            .map_err(|_| "control channel full or closed")
    }

    /// Atomically reserves a single channel slot for an ordered multi-frame control batch
    /// (e.g. navigation `ACTION_DOWN` + `ACTION_UP`), so `DOWN` can never enqueue without `UP`.
    pub fn try_send_batch(&self, frames: Vec<Vec<u8>>) -> Result<(), &'static str> {
        self.tx
            .try_send(ControlCmd::Batch(frames))
            .map_err(|_| "control channel full or closed")
    }

    pub async fn get_clipboard(&self, copy_key: u8) -> Result<(), &'static str> {
        self.send(encode_get_clipboard(copy_key).to_vec()).await
    }

    pub async fn get_clipboard_none(&self) -> Result<(), &'static str> {
        self.get_clipboard(COPY_KEY_NONE).await
    }

    pub async fn set_clipboard(
        &self,
        sequence: u64,
        paste: bool,
        text: &str,
    ) -> Result<(), &'static str> {
        let frame = encode_set_clipboard(sequence, paste, text)?;
        self.send(frame).await
    }

    pub async fn inject_text(&self, text: &str) -> Result<(), &'static str> {
        let frame = encode_inject_text(text)?;
        self.send(frame).await
    }

    pub async fn send_text_safe(
        &self,
        text: &str,
        seq: u64,
        prior_clipboard: Option<&str>,
        restore_delay: Duration,
    ) -> Result<(), &'static str> {
        let (primary, restore) = encode_text_commit_frames(text, seq, prior_clipboard)?;
        self.send(primary).await?;
        if let Some(restore_frame) = restore {
            let tx = self.tx.clone();
            tokio::spawn(async move {
                if !restore_delay.is_zero() {
                    tokio::time::sleep(restore_delay).await;
                }
                let _ = tx.send(ControlCmd::Frame(restore_frame)).await;
            });
        }
        Ok(())
    }

    pub async fn shutdown(&self) {
        if let Some(sig) = self.shutdown_tx.lock().await.take() {
            let _ = sig.send(());
        }
        if let Ok(mut r) = self.reader_shutdown_tx.lock() {
            if let Some(sig) = r.take() {
                let _ = sig.send(());
            }
        }
        if let Ok(mut k) = self.killer.lock() {
            if let Some(sock) = k.take() {
                let _ = sock.shutdown(Shutdown::Both);
            }
        }
    }
}

/// Splits a connected `scrcpy` control `TcpStream` into a single-writer handle and strict reader.
/// Clones a std handle solely for `Shutdown::Both` teardown and wires a oneshot shutdown signal
/// so blocked reads/writes unblock immediately on macOS, Linux, and Windows Winsock.
pub fn split_control_stream(stream: TcpStream) -> (ControlWriterHandle, ControlReaderHalf) {
    let (stream, killer) = match stream.into_std() {
        Ok(std_stream) => {
            let cloned = std_stream.try_clone().ok();
            match TcpStream::from_std(std_stream) {
                Ok(ts) => (ts, cloned),
                Err(_) => unreachable!("tokio TcpStream round-trip inside runtime"),
            }
        }
        Err(_) => unreachable!("fresh TcpStream converts to std"),
    };
    let (r, w) = stream.into_split();
    let (reader_shutdown_tx, reader_shutdown_rx) = oneshot::channel::<()>();
    (
        ControlWriterHandle::spawn_with_killer(w, killer, Some(reader_shutdown_tx)),
        ControlReaderHalf {
            inner: r,
            shutdown_rx: reader_shutdown_rx,
            shutdown_seen: false,
            shutdown_rx_closed: false,
        },
    )
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DeviceReaderExit {
    Eof,
    IoError(String),
    InvalidLength { msg_type: u8, len: u64 },
    UnknownType(u8),
    InvalidUtf8,
}

/// Reads `scrcpy-server` 5.0.1 device messages fail-closed: NEVER clears unknown bytes!
pub async fn run_device_msg_reader<R, F>(mut reader: R, mut on_msg: F) -> DeviceReaderExit
where
    R: tokio::io::AsyncRead + Unpin,
    F: FnMut(ScrcpyDeviceMessage),
{
    let mut buf = Vec::<u8>::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    const MAX_READ_BUF: usize = 300_000;

    loop {
        loop {
            match parse_device_message(&buf) {
                ParseDeviceMsgOutcome::Incomplete => break,
                ParseDeviceMsgOutcome::Message { msg, consumed } => {
                    on_msg(msg);
                    buf.drain(..consumed);
                }
                ParseDeviceMsgOutcome::InvalidLength { msg_type, len } => {
                    return DeviceReaderExit::InvalidLength { msg_type, len };
                }
                ParseDeviceMsgOutcome::UnknownType(t) => {
                    return DeviceReaderExit::UnknownType(t);
                }
                ParseDeviceMsgOutcome::InvalidUtf8 => {
                    return DeviceReaderExit::InvalidUtf8;
                }
            }
        }
        if buf.len() > MAX_READ_BUF {
            return DeviceReaderExit::InvalidLength {
                msg_type: buf.first().copied().unwrap_or(0),
                len: buf.len() as u64,
            };
        }
        match reader.read(&mut tmp).await {
            Ok(0) => return DeviceReaderExit::Eof,
            Ok(n) => buf.extend_from_slice(&tmp[..n]),
            Err(e) => return DeviceReaderExit::IoError(e.to_string()),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum VideoReaderExit {
    Eof,
    NoData,
    Undecodable,
    StreamDisabled,
    StreamConfigError,
    UnsupportedCodec(u32),
    InvalidPacketSize(u32),
    IoError(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RecordingEvent {
    Continue,
    ConfigChanged,
}

/// Optional streaming fMP4 recording sink fed directly from Annex-B video packets.
/// - Gates sample recording on the first sync/keyframe *after* `init_segment`.
/// - Holds `pending_sample` so each sample receives the exact delta to the *next* sample's `pts_us`.
/// - Flags `RecordingEvent::ConfigChanged` if SPS/PPS/VPS changes mid-recording (e.g. rotation).
pub struct RecordingSink<W: Write> {
    mux: Fmp4Muxer,
    writer: W,
    init_written: bool,
    has_keyframe: bool,
    sps: Option<Vec<u8>>,
    pps: Option<Vec<u8>>,
    vps: Option<Vec<u8>>,
    last_config_bytes: Option<Vec<u8>>,
    default_duration: u32,
    last_duration: u32,
    pending_sample: Option<(Vec<u8>, u64, bool)>,
    fallback_gop: Option<Vec<(Vec<u8>, u64, bool)>>,
    live_sample_count: u64,
    committed_sample_count: u64,
    captured_duration_ticks: u64,
    had_io_error: bool,
}

impl<W: Write> RecordingSink<W> {
    pub fn new(codec: StreamCodec, width: u16, height: u16, fps: u32, writer: W) -> Self {
        let mux_codec = match codec {
            StreamCodec::H264 => MuxVideoCodec::H264,
            StreamCodec::Hevc => MuxVideoCodec::Hevc,
        };
        let timescale = 90_000u32;
        let default_duration = (timescale / fps.max(1)).max(1);
        Self {
            mux: Fmp4Muxer::new(mux_codec, width, height, timescale),
            writer,
            init_written: false,
            has_keyframe: false,
            sps: None,
            pps: None,
            vps: None,
            last_config_bytes: None,
            default_duration,
            last_duration: default_duration,
            pending_sample: None,
            fallback_gop: None,
            live_sample_count: 0,
            committed_sample_count: 0,
            captured_duration_ticks: 0,
            had_io_error: false,
        }
    }

    pub fn had_io_error(&self) -> bool {
        self.had_io_error
    }

    pub fn has_keyframe(&self) -> bool {
        self.has_keyframe
    }

    /// Number of live (post-start) video packets accepted into this recording.
    pub fn live_sample_count(&self) -> u64 {
        self.live_sample_count
    }

    pub fn committed_sample_count(&self) -> u64 {
        self.committed_sample_count
    }

    /// Total committed media duration in 90 kHz ticks.
    pub fn captured_duration_ticks(&self) -> u64 {
        self.captured_duration_ticks
    }

    pub fn seed_config(&mut self, codec: StreamCodec, annexb: &[u8]) -> std::io::Result<()> {
        let _ = self.ingest_config(codec, annexb)?;
        Ok(())
    }

    /// Registers an intact post-config GOP (`[IDR, P1, ...]`) so mid-GOP starts (e.g.
    /// `control=false` camera streams) can prepend the active reference chain when live
    /// delta frames arrive before the next IDR, without corrupting playback.
    /// Never pushed unless live delta frames arrive or `finish()` runs with zero live frames.
    pub fn seed_fallback_gop(&mut self, packets: &[(Vec<u8>, u64, bool)]) {
        if !self.init_written || self.has_keyframe {
            return;
        }
        let Some(first) = packets.first() else {
            return;
        };
        if !first.2 || first.0.is_empty() {
            return;
        }
        self.fallback_gop = Some(packets.to_vec());
    }

    fn ingest_config(&mut self, codec: StreamCodec, annexb: &[u8]) -> std::io::Result<RecordingEvent> {
        if self.init_written {
            if self.last_config_bytes.as_deref() != Some(annexb) {
                self.fallback_gop = None;
                return Ok(RecordingEvent::ConfigChanged);
            }
            return Ok(RecordingEvent::Continue);
        }
        for nalu in split_annexb_nalus(annexb) {
            if nalu.is_empty() {
                continue;
            }
            match codec {
                StreamCodec::H264 => match nalu[0] & 0x1F {
                    7 => self.sps = Some(nalu.to_vec()),
                    8 => self.pps = Some(nalu.to_vec()),
                    _ => {}
                },
                StreamCodec::Hevc => match (nalu[0] >> 1) & 0x3F {
                    32 => self.vps = Some(nalu.to_vec()),
                    33 => self.sps = Some(nalu.to_vec()),
                    34 => self.pps = Some(nalu.to_vec()),
                    _ => {}
                },
            }
        }
        if let (Some(sps), Some(pps)) = (&self.sps, &self.pps) {
            let init = self.mux.init_segment(sps, pps, self.vps.as_deref());
            if let Err(e) = self.writer.write_all(&init).and_then(|_| self.writer.flush()) {
                self.had_io_error = true;
                return Err(e);
            }
            self.init_written = true;
            self.last_config_bytes = Some(annexb.to_vec());
        }
        Ok(RecordingEvent::Continue)
    }

    fn commit_sample(&mut self, data: &[u8], duration: u32, is_sync: bool) -> std::io::Result<()> {
        if is_sync {
            if let Some(frag) = self.mux.flush_fragment() {
                if let Err(e) = self.writer.write_all(&frag).and_then(|_| self.writer.flush()) {
                    self.had_io_error = true;
                    return Err(e);
                }
            }
        }
        self.mux.push_annexb_sample(data, duration, is_sync);
        self.committed_sample_count = self.committed_sample_count.saturating_add(1);
        self.captured_duration_ticks = self.captured_duration_ticks.saturating_add(duration as u64);
        Ok(())
    }

    fn queue_sample(&mut self, data: Vec<u8>, pts_us: u64, keyframe: bool) -> std::io::Result<()> {
        if let Some((prev_data, prev_pts, prev_sync)) =
            self.pending_sample.replace((data, pts_us, keyframe))
        {
            // Cumulative 90 kHz tick subtraction eliminates per-frame truncation drift (e.g. 0.8s/hr at 60fps).
            let prev_tick = ((prev_pts as u128) * 90_000) / 1_000_000;
            let curr_tick = ((pts_us as u128) * 90_000) / 1_000_000;
            let duration_ticks = if curr_tick > prev_tick {
                let delta = curr_tick - prev_tick;
                delta.min(u32::MAX as u128) as u32
            } else {
                self.last_duration.max(1)
            };
            self.last_duration = duration_ticks;
            self.commit_sample(&prev_data, duration_ticks, prev_sync)?;
        }
        Ok(())
    }

    pub fn push_packet_ext(
        &mut self,
        codec: StreamCodec,
        annexb: &[u8],
        pts_us: u64,
        config: bool,
        keyframe: bool,
    ) -> std::io::Result<RecordingEvent> {
        if config {
            return self.ingest_config(codec, annexb);
        }
        if !self.init_written {
            return Ok(RecordingEvent::Continue);
        }
        if !self.has_keyframe {
            if keyframe {
                self.has_keyframe = true;
                self.fallback_gop = None;
            } else if let Some(gop) = self.fallback_gop.take() {
                // Prepend the intact active GOP so live delta frames decode cleanly.
                self.has_keyframe = true;
                for (gop_data, gop_pts, gop_sync) in gop {
                    self.queue_sample(gop_data, gop_pts, gop_sync)?;
                }
            } else {
                return Ok(RecordingEvent::Continue);
            }
        }
        self.live_sample_count = self.live_sample_count.saturating_add(1);
        self.queue_sample(annexb.to_vec(), pts_us, keyframe)?;
        Ok(RecordingEvent::Continue)
    }

    pub fn push_packet(
        &mut self,
        codec: StreamCodec,
        annexb: &[u8],
        pts_us: u64,
        config: bool,
        keyframe: bool,
    ) -> std::io::Result<()> {
        let _ = self.push_packet_ext(codec, annexb, pts_us, config, keyframe)?;
        Ok(())
    }

    pub fn finish(&mut self) -> std::io::Result<()> {
        if self.had_io_error {
            return Err(std::io::Error::other("recording encountered earlier I/O error"));
        }
        if !self.init_written {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                "recording received no codec config",
            ));
        }
        if !self.has_keyframe {
            if let Some((kf_data, kf_pts, _)) = self
                .fallback_gop
                .take()
                .and_then(|mut gop| gop.drain(..1).next())
            {
                self.has_keyframe = true;
                self.pending_sample = Some((kf_data, kf_pts, true));
            } else {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::InvalidData,
                    "recording received no keyframe after initialization",
                ));
            }
        }
        if let Some((last_data, _, last_sync)) = self.pending_sample.take() {
            // Cap trailing synthetic duration at 1 frame (~33ms) so long pauses aren't doubled.
            let dur = self.last_duration.clamp(1, 90_000 / 30);
            self.commit_sample(&last_data, dur, last_sync)?;
        }
        if let Some(frag) = self.mux.flush_fragment() {
            if let Err(e) = self.writer.write_all(&frag) {
                self.had_io_error = true;
                return Err(e);
            }
        }
        if let Err(e) = self.writer.flush() {
            self.had_io_error = true;
            return Err(e);
        }
        let _ = self.default_duration;
        Ok(())
    }
}

/// Reads the `scrcpy-server` 5.0.1 video stream (4B codec ID + 12B headers + Annex-B payload)
/// without a first-frame timeout (useful for deterministic EOF replay tests).
pub async fn run_video_reader<R, F>(
    session_id: u64,
    reader: R,
    on_packet: F,
) -> VideoReaderExit
where
    R: tokio::io::AsyncRead + Unpin,
    F: FnMut(VideoFrameMeta, &[u8]),
{
    let decoded = Arc::new(AtomicU64::new(1));
    run_video_reader_with_watchdog(session_id, reader, decoded, None, on_packet).await
}

/// Reads `buf[filled..]` up to `buf.len()`, preserving any already-received bytes across
/// first-frame watchdog deadline checks so cancelling a timeout wait never corrupts framing.
async fn read_exact_with_deadline<R: tokio::io::AsyncRead + Unpin>(
    reader: &mut R,
    buf: &mut [u8],
    deadline: Option<tokio::time::Instant>,
    decoded_frames: &AtomicU64,
    packets_received: u64,
) -> Result<(), VideoReaderExit> {
    let mut filled = 0usize;
    while filled < buf.len() {
        // Explicitly check deadline BEFORE polling/reading so buffered bytes or EOF cannot mask
        // an expired first-frame watchdog timeout.
        if let Some(dl) = deadline {
            if decoded_frames.load(Ordering::Acquire) == 0 && tokio::time::Instant::now() >= dl {
                let live_decoded = decoded_frames.load(Ordering::Acquire);
                match first_frame_watchdog(packets_received, live_decoded, 1) {
                    WATCHDOG_NO_DATA => return Err(VideoReaderExit::NoData),
                    WATCHDOG_UNDECODABLE => return Err(VideoReaderExit::Undecodable),
                    _ => {}
                }
            }
        }
        let step = match (deadline, decoded_frames.load(Ordering::Acquire)) {
            (Some(dl), 0) => {
                match tokio::time::timeout_at(dl, reader.read(&mut buf[filled..])).await {
                    Ok(r) => r,
                    Err(_) => {
                        let live_decoded = decoded_frames.load(Ordering::Acquire);
                        match first_frame_watchdog(packets_received, live_decoded, 1) {
                            WATCHDOG_NO_DATA => return Err(VideoReaderExit::NoData),
                            WATCHDOG_UNDECODABLE => return Err(VideoReaderExit::Undecodable),
                            _ => continue,
                        }
                    }
                }
            }
            _ => reader.read(&mut buf[filled..]).await,
        };
        match step {
            Ok(0) => return Err(VideoReaderExit::Eof),
            Ok(n) => filled += n,
            Err(e) => return Err(VideoReaderExit::IoError(e.to_string())),
        }
    }
    Ok(())
}

/// Reads the `scrcpy-server` 5.0.1 video stream with an active first-frame watchdog
/// distinguishing `VideoReaderExit::NoData` (0 packets) vs `VideoReaderExit::Undecodable`
/// (>0 packets received, 0 decoded frames before timeout). Always reads live `decoded_frames`.
pub async fn run_video_reader_with_watchdog<R, F>(
    session_id: u64,
    mut reader: R,
    decoded_frames: Arc<AtomicU64>,
    first_frame_timeout: Option<Duration>,
    mut on_packet: F,
) -> VideoReaderExit
where
    R: tokio::io::AsyncRead + Unpin,
    F: FnMut(VideoFrameMeta, &[u8]),
{
    let deadline = first_frame_timeout.map(|d| tokio::time::Instant::now() + d);

    let mut codec_buf = [0u8; 4];
    if let Err(exit) =
        read_exact_with_deadline(&mut reader, &mut codec_buf, deadline, &decoded_frames, 0).await
    {
        return match exit {
            VideoReaderExit::Eof => VideoReaderExit::IoError("unexpected eof".to_string()),
            other => other,
        };
    }
    let codec_id = u32::from_be_bytes(codec_buf);
    let codec = match codec_id {
        0 => return VideoReaderExit::StreamDisabled,
        1 => return VideoReaderExit::StreamConfigError,
        CODEC_ID_H264 => StreamCodec::H264,
        CODEC_ID_H265 => StreamCodec::Hevc,
        other => return VideoReaderExit::UnsupportedCodec(other),
    };

    let mut hdr = [0u8; 12];
    let mut payload = Vec::<u8>::with_capacity(64 * 1024);
    let mut width = 0u32;
    let mut height = 0u32;
    let mut session_meta_size: Option<(u32, u32)> = None;
    let mut sps_info: Option<VideoSpsInfo> = None;
    let mut frame_seq = 0u64;
    let mut packets_received = 0u64;

    loop {
        if let Err(exit) = read_exact_with_deadline(
            &mut reader,
            &mut hdr,
            deadline,
            &decoded_frames,
            packets_received,
        )
        .await
        {
            return exit;
        }
        match parse_scrcpy_v5_video_header(hdr) {
            ScrcpyV5VideoHeader::SessionMeta {
                width: w,
                height: h,
                client_resize: _,
            } => {
                if w > 0 && h > 0 {
                    width = w;
                    height = h;
                    session_meta_size = Some((w, h));
                }
            }
            ScrcpyV5VideoHeader::InvalidSize(sz) => {
                return VideoReaderExit::InvalidPacketSize(sz);
            }
            ScrcpyV5VideoHeader::Packet {
                pts_us,
                size,
                config,
                keyframe,
            } => {
                if size as u64 > MAX_VIDEO_PACKET_BYTES {
                    return VideoReaderExit::InvalidPacketSize(size);
                }
                payload.resize(size as usize, 0);
                if let Err(exit) = read_exact_with_deadline(
                    &mut reader,
                    &mut payload,
                    deadline,
                    &decoded_frames,
                    packets_received,
                )
                .await
                {
                    return exit;
                }
                packets_received = packets_received.saturating_add(1);
                if config {
                    let parsed = match codec {
                        StreamCodec::H264 => parse_h264_sps_from_annexb(&payload),
                        StreamCodec::Hevc => parse_hevc_sps_from_annexb(&payload),
                    };
                    if let Some(info) = parsed {
                        // Keep non-zero SessionMeta dimensions authoritative over encoder SPS crop quirks.
                        if session_meta_size.is_none() {
                            width = info.width;
                            height = info.height;
                        }
                        sps_info = Some(info);
                    }
                }
                let mut flags = 0u8;
                if config {
                    flags |= VIDEO_FLAG_CONFIG;
                }
                if keyframe {
                    flags |= VIDEO_FLAG_KEYFRAME;
                }
                let info = sps_info.unwrap_or(VideoSpsInfo {
                    width,
                    height,
                    crop_left: 0,
                    crop_top: 0,
                    crop_right: 0,
                    crop_bottom: 0,
                    color_space: ColorSpaceTag::default(),
                });
                let (meta_width, meta_height) = session_meta_size.unwrap_or((
                    if width > 0 { width } else { info.width },
                    if height > 0 { height } else { info.height },
                ));
                let meta = VideoFrameMeta {
                    session_id,
                    pts_us,
                    frame_seq,
                    width: meta_width,
                    height: meta_height,
                    crop_left: info.crop_left,
                    crop_top: info.crop_top,
                    crop_right: info.crop_right,
                    crop_bottom: info.crop_bottom,
                    codec,
                    flags,
                    color_space: info.color_space,
                };
                frame_seq = frame_seq.wrapping_add(1);
                on_packet(meta, &payload);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use amirror_proto::reconnect::{SCRCPY_V5_FLAG_CONFIG_BIT62, SCRCPY_V5_FLAG_KEYFRAME_BIT61};
    use amirror_proto::scrcpy_msg::{
        CTRL_TYPE_INJECT_TEXT, CTRL_TYPE_SET_CLIPBOARD, DEVICE_MSG_TYPE_CLIPBOARD,
    };
    use tokio::net::TcpListener;

    #[test]
    fn text_commit_routes_cjk_via_clipboard_paste_and_ascii_via_inject_text() {
        let (ascii, restore) =
            encode_text_commit_frames("hello world", 10, Some("old")).expect("ascii");
        assert_eq!(ascii[0], CTRL_TYPE_INJECT_TEXT);
        assert!(restore.is_none());

        let (cjk, restore) =
            encode_text_commit_frames("你好世界", 42, Some("old clip")).expect("cjk");
        assert_eq!(cjk[0], CTRL_TYPE_SET_CLIPBOARD);
        assert_eq!(u64::from_be_bytes(cjk[1..9].try_into().unwrap()), 42);
        assert_eq!(cjk[9], 1); // paste = true
        assert_eq!(&cjk[14..], "你好世界".as_bytes());
        let rest = restore.expect("restore prior clipboard");
        assert_eq!(rest[0], CTRL_TYPE_SET_CLIPBOARD);
        assert_eq!(u64::from_be_bytes(rest[1..9].try_into().unwrap()), 43);
        assert_eq!(rest[9], 0); // paste = false
        assert_eq!(&rest[14..], b"old clip");

        let long_ascii = "a".repeat(301);
        let (long_frame, _) = encode_text_commit_frames(&long_ascii, 7, None).expect("long");
        assert_eq!(long_frame[0], CTRL_TYPE_SET_CLIPBOARD);
    }

    #[tokio::test]
    async fn control_single_writer_and_fail_closed_device_reader() {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.expect("accept");
            let mut got = [0u8; 2];
            sock.read_exact(&mut got).await.expect("read get_clipboard");
            assert_eq!(got, [8, 0]);
            let mut reply = vec![DEVICE_MSG_TYPE_CLIPBOARD];
            reply.extend_from_slice(&2u32.to_be_bytes());
            reply.extend_from_slice(b"ok");
            reply.push(9);
            sock.write_all(&reply).await.expect("write reply");
        });

        let client = TcpStream::connect(addr).await.expect("connect");
        let (writer, reader) = split_control_stream(client);
        writer.get_clipboard_none().await.expect("send");
        let mut msgs = Vec::new();
        let exit = run_device_msg_reader(reader, |m| msgs.push(m)).await;
        assert_eq!(msgs, vec![ScrcpyDeviceMessage::Clipboard("ok".to_string())]);
        assert_eq!(exit, DeviceReaderExit::UnknownType(9));
        writer.shutdown().await;
        server.await.expect("server join");
    }

    #[tokio::test]
    async fn control_writer_shutdown_unblocks_stalled_peer() {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr");
        let _server = tokio::spawn(async move {
            let (_sock, _) = listener.accept().await.expect("accept");
            tokio::time::sleep(Duration::from_secs(5)).await;
        });

        let client = TcpStream::connect(addr).await.expect("connect");
        let (writer, mut reader) = split_control_stream(client);
        // Use `send().await` with a short timeout so the writer task genuinely fills the TCP send
        // buffer and parks inside `write_all` before shutdown cancels it.
        let big = vec![0xAAu8; 256 * 1024];
        let mut backpressured = false;
        for _ in 0..1024 {
            match tokio::time::timeout(Duration::from_millis(50), writer.send(big.clone())).await {
                Ok(Ok(())) => continue,
                Err(_) => {
                    backpressured = true;
                    break;
                }
                Ok(Err(_)) => break,
            }
        }
        assert!(backpressured, "expected writer task parked inside write_all before shutdown");
        tokio::time::timeout(Duration::from_secs(2), writer.shutdown())
            .await
            .expect("shutdown must cancel parked write_all without hanging");
        let mut b = [0u8; 1];
        let r = tokio::time::timeout(Duration::from_secs(2), reader.read(&mut b))
            .await
            .expect("reader must unblock on Shutdown::Both");
        assert!(matches!(r, Ok(0) | Err(_)));
    }

    #[tokio::test]
    async fn control_reader_survives_writer_drop_without_shutdown_until_real_eof() {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr");
        let (peer_go_tx, peer_go_rx) = oneshot::channel::<()>();
        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.expect("accept");
            // Wait until the client drops ControlWriterHandle without calling shutdown().
            let _ = peer_go_rx.await;
            let mut eof_buf = [0u8; 1];
            let n = sock.read(&mut eof_buf).await.expect("read client FIN");
            assert_eq!(n, 0, "dropping writer handle should send clean write FIN");
            sock.write_all(b"after-drop").await.expect("write after drop");
            drop(sock);
        });

        let client = TcpStream::connect(addr).await.expect("connect");
        let (writer, mut reader) = split_control_stream(client);
        drop(writer);
        let _ = peer_go_tx.send(());

        let mut received = Vec::new();
        tokio::time::timeout(Duration::from_secs(2), reader.read_to_end(&mut received))
            .await
            .expect("read_to_end must complete cleanly")
            .expect("read_to_end ok");
        assert_eq!(received, b"after-drop");
        server.await.expect("server join");
    }

    #[tokio::test]
    async fn video_reader_parses_v5_and_watchdog_distinguishes_no_data_vs_undecodable() {
        let mut stream = Vec::new();
        stream.extend_from_slice(&CODEC_ID_H264.to_be_bytes());
        stream.extend_from_slice(&0x8000_0000u32.to_be_bytes());
        stream.extend_from_slice(&1080u32.to_be_bytes());
        stream.extend_from_slice(&2400u32.to_be_bytes());
        let cfg = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F];
        stream.extend_from_slice(&SCRCPY_V5_FLAG_CONFIG_BIT62.to_be_bytes());
        stream.extend_from_slice(&(cfg.len() as u32).to_be_bytes());
        stream.extend_from_slice(&cfg);
        let idr = [0, 0, 0, 1, 0x65, 0x88];
        stream.extend_from_slice(&(SCRCPY_V5_FLAG_KEYFRAME_BIT61 | 16_666).to_be_bytes());
        stream.extend_from_slice(&(idr.len() as u32).to_be_bytes());
        stream.extend_from_slice(&idr);

        let mut seen = Vec::new();
        let exit = run_video_reader(42, std::io::Cursor::new(stream), |meta, data| {
            seen.push((meta, data.to_vec()));
        })
        .await;
        assert_eq!(exit, VideoReaderExit::Eof);
        assert_eq!(seen.len(), 2);
        assert_eq!(seen[0].0.flags & VIDEO_FLAG_CONFIG, VIDEO_FLAG_CONFIG);
        assert_eq!(seen[1].0.flags & VIDEO_FLAG_KEYFRAME, VIDEO_FLAG_KEYFRAME);
        assert_eq!(seen[1].0.pts_us, 16_666);

        let (r1, _w1) = tokio::io::duplex(64);
        let ex1 = run_video_reader_with_watchdog(
            1,
            r1,
            Arc::new(AtomicU64::new(0)),
            Some(Duration::from_millis(40)),
            |_, _| {},
        )
        .await;
        assert_eq!(ex1, VideoReaderExit::NoData);

        let (r2, mut w2) = tokio::io::duplex(1024);
        tokio::spawn(async move {
            let mut pkt = Vec::new();
            pkt.extend_from_slice(&CODEC_ID_H264.to_be_bytes());
            pkt.extend_from_slice(&SCRCPY_V5_FLAG_CONFIG_BIT62.to_be_bytes());
            pkt.extend_from_slice(&(cfg.len() as u32).to_be_bytes());
            pkt.extend_from_slice(&cfg);
            let _ = w2.write_all(&pkt).await;
            tokio::time::sleep(Duration::from_secs(2)).await;
        });
        let ex2 = run_video_reader_with_watchdog(
            2,
            r2,
            Arc::new(AtomicU64::new(0)),
            Some(Duration::from_millis(60)),
            |_, _| {},
        )
        .await;
        assert_eq!(ex2, VideoReaderExit::Undecodable);
    }

    #[test]
    fn recording_sink_assigns_delta_to_previous_sample_gates_keyframe_and_detects_config_change() {
        // 1. Keyframe gate: only delta frames -> finish() MUST return Err (never SAVED!)
        let mut no_kf_buf = Vec::new();
        {
            let mut sink = RecordingSink::new(StreamCodec::H264, 1280, 720, 60, &mut no_kf_buf);
            let sps_pps = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
            sink.seed_config(StreamCodec::H264, &sps_pps).expect("seed");
            sink.push_packet(StreamCodec::H264, &[0, 0, 0, 1, 0x41, 0x9A], 0, false, false)
                .expect("ignored delta");
            assert!(!sink.has_keyframe());
            assert!(sink.finish().is_err());
        }

        // 2. Exact ordering: [0, 1_000_000, 1_016_667] us -> sample 0 duration = 90_000 (1.0s!), sample 1 = 1_500 (16.7ms!)
        let mut buf = Vec::new();
        {
            let mut sink = RecordingSink::new(StreamCodec::H264, 1280, 720, 60, &mut buf);
            let sps_pps = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
            sink.seed_config(StreamCodec::H264, &sps_pps).expect("seed");
            // Leading delta before first keyframe must be ignored
            sink.push_packet(StreamCodec::H264, &[0, 0, 0, 1, 0x41, 0x01], 0, false, false)
                .expect("leading delta");
            sink.push_packet(StreamCodec::H264, &[0, 0, 0, 1, 0x65, 0x88], 0, false, true)
                .expect("kf0");
            sink.push_packet(StreamCodec::H264, &[0, 0, 0, 1, 0x41, 0x9A], 1_000_000, false, false)
                .expect("p1");
            sink.push_packet(StreamCodec::H264, &[0, 0, 0, 1, 0x41, 0x9B], 1_016_667, false, false)
                .expect("p2");
            // Mid-recording config change must signal ConfigChanged instead of dropping silently!
            let rotated_cfg = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x28, 0, 0, 0, 1, 0x68, 0xCE];
            let ev = sink
                .push_packet_ext(StreamCodec::H264, &rotated_cfg, 1_033_333, true, false)
                .expect("cfg change");
            assert_eq!(ev, RecordingEvent::ConfigChanged);
            sink.finish().expect("finish");
        }
        let rep = amirror_proto::mp4::verify_mp4_bytes(&buf);
        assert_eq!(rep.class, amirror_proto::mp4::RecordingClass::Complete);
        // Parse trun box sample durations directly from output fMP4
        let trun_pos = buf.windows(4).position(|w| w == b"trun").expect("trun box");
        let sample_count = u32::from_be_bytes(buf[trun_pos + 8..trun_pos + 12].try_into().unwrap());
        assert_eq!(sample_count, 3);
        let d0 = u32::from_be_bytes(buf[trun_pos + 16..trun_pos + 20].try_into().unwrap());
        let d1 = u32::from_be_bytes(buf[trun_pos + 28..trun_pos + 32].try_into().unwrap());
        let d2 = u32::from_be_bytes(buf[trun_pos + 40..trun_pos + 44].try_into().unwrap());
        assert_eq!(d0, 90_000, "sample 0 MUST get 1.0s duration (90_000 ticks), not 16.7ms");
        assert_eq!(d1, 1_500, "sample 1 MUST get 16.7ms duration (1_500 ticks)");
        assert_eq!(d2, 1_500, "trailing sample inherits last valid duration");
    }

    #[test]
    fn recording_sink_cumulative_90khz_ticks_zero_one_hour_drift() {
        let mut buf = Vec::new();
        {
            let mut sink = RecordingSink::new(StreamCodec::H264, 1280, 720, 60, &mut buf);
            let sps_pps = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
            sink.seed_config(StreamCodec::H264, &sps_pps).expect("seed");
            // 216,000 frames at exact 60fps over 3600s (1 hour) -> exact 324,000,000 ticks at 90kHz.
            // (Per-delta truncation would lose ~0.8s!)
            for i in 0..=216_000u64 {
                let pts_us = (i * 1_000_000) / 60;
                sink.push_packet(StreamCodec::H264, &[0, 0, 0, 1, 0x65, 0x88], pts_us, false, i == 0)
                    .expect("push");
            }
            // Test >5s gap isn't silently clamped (10.0s = 900_000 ticks).
            let after_10s = 3_600_000_000u64 + 10_000_000u64;
            sink.push_packet(StreamCodec::H264, &[0, 0, 0, 1, 0x41, 0x02], after_10s, false, false)
                .expect("10s gap");
            sink.finish().expect("finish");
        }
        // Sum all durations in trun across all samples except the trailing synthetic duplicate.
        let trun_pos = buf.windows(4).position(|w| w == b"trun").expect("trun");
        let count = u32::from_be_bytes(buf[trun_pos + 8..trun_pos + 12].try_into().unwrap()) as usize;
        assert_eq!(count, 216_002);
        let mut total_one_hour_ticks = 0u64;
        for i in 0..216_000usize {
            let off = trun_pos + 16 + i * 12;
            total_one_hour_ticks += u32::from_be_bytes(buf[off..off + 4].try_into().unwrap()) as u64;
        }
        assert_eq!(total_one_hour_ticks, 324_000_000, "zero 1-hour drift at 90 kHz");
        let gap_off = trun_pos + 16 + 216_000 * 12;
        let gap_ticks = u32::from_be_bytes(buf[gap_off..gap_off + 4].try_into().unwrap());
        assert_eq!(gap_ticks, 900_000, "10s gap must NOT be silently clamped to 5s");
    }

    #[tokio::test]
    async fn nav_pair_batch_atomic_under_backpressure() {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.expect("accept");
            let mut got = Vec::new();
            let _ = sock.read_to_end(&mut got).await;
            got
        });
        let client = TcpStream::connect(addr).await.expect("connect");
        let (_, w) = client.into_split();
        // Capacity = 1 slot: batch of [DOWN, UP] fits atomically in 1 slot, and second batch is
        // rejected completely before either frame enters the channel!
        let handle = ControlWriterHandle::spawn_with_killer_and_cap(w, None, 1, None);
        let down = vec![0u8, 0, 0, 0, 3];
        let up = vec![0u8, 1, 0, 0, 3];
        assert!(handle.try_send_batch(vec![down.clone(), up.clone()]).is_ok());
        // Channel has 0 free slots right now (or writer already drained); verify we never get half a pair.
        let mut received_ok = 1usize;
        for _ in 0..8 {
            if handle.try_send_batch(vec![down.clone(), up.clone()]).is_ok() {
                received_ok += 1;
            }
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
        handle.shutdown().await;
        let got = server.await.expect("server");
        assert_eq!(got.len(), received_ok * 10, "every accepted nav pair must emit both DOWN and UP");
    }

    #[tokio::test]
    async fn watchdog_partial_read_preserves_bytes_across_deadline() {
        let (r, mut w) = tokio::io::duplex(256);
        let decoded = Arc::new(AtomicU64::new(0));
        let dec_clone = Arc::clone(&decoded);
        let writer = tokio::spawn(async move {
            // Send codec header split across deadline boundary while decoded flips 0 -> 1 before
            // the 30ms deadline fires (so timeout handler sees decoded==1 and preserves filled=2!).
            w.write_all(&CODEC_ID_H264.to_be_bytes()[..2]).await.expect("part1");
            tokio::time::sleep(Duration::from_millis(15)).await;
            dec_clone.store(1, Ordering::Release);
            tokio::time::sleep(Duration::from_millis(35)).await;
            w.write_all(&CODEC_ID_H264.to_be_bytes()[2..]).await.expect("part2");
            let cfg = [0u8, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F];
            let mut pkt = Vec::new();
            pkt.extend_from_slice(&SCRCPY_V5_FLAG_CONFIG_BIT62.to_be_bytes());
            pkt.extend_from_slice(&(cfg.len() as u32).to_be_bytes());
            pkt.extend_from_slice(&cfg);
            w.write_all(&pkt[..5]).await.expect("hdr part1");
            tokio::time::sleep(Duration::from_millis(20)).await;
            w.write_all(&pkt[5..]).await.expect("hdr part2");
            drop(w);
        });
        let mut seen = Vec::new();
        let ex = run_video_reader_with_watchdog(
            77,
            r,
            decoded,
            Some(Duration::from_millis(30)),
            |meta, data| seen.push((meta, data.to_vec())),
        )
        .await;
        writer.await.expect("writer");
        assert_eq!(ex, VideoReaderExit::Eof);
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].1, vec![0u8, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F]);
    }

    #[tokio::test]
    async fn watchdog_expired_deadline_returns_undecodable_even_with_buffered_eof() {
        // Pre-buffer codec ID + 1 config packet + immediate EOF; callback pauses past deadline
        // while decoded_frames stays 0 -> MUST return Undecodable (not Eof)!
        let cfg = [0u8, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F];
        let mut stream = Vec::new();
        stream.extend_from_slice(&CODEC_ID_H264.to_be_bytes());
        stream.extend_from_slice(&SCRCPY_V5_FLAG_CONFIG_BIT62.to_be_bytes());
        stream.extend_from_slice(&(cfg.len() as u32).to_be_bytes());
        stream.extend_from_slice(&cfg);

        let ex = run_video_reader_with_watchdog(
            88,
            std::io::Cursor::new(stream),
            Arc::new(AtomicU64::new(0)),
            Some(Duration::from_millis(15)),
            |_, _| {
                std::thread::sleep(Duration::from_millis(35));
            },
        )
        .await;
        assert_eq!(ex, VideoReaderExit::Undecodable);
    }

    fn build_test_h264_sps_annexb(pic_w_in_mbs: u32, pic_h_in_map_units: u32) -> Vec<u8> {
        struct BitWriter {
            bytes: Vec<u8>,
            cur: u8,
            bits: u8,
        }
        impl BitWriter {
            fn new() -> Self {
                Self { bytes: Vec::new(), cur: 0, bits: 0 }
            }
            fn bit(&mut self, v: u32) {
                self.cur = (self.cur << 1) | ((v & 1) as u8);
                self.bits += 1;
                if self.bits == 8 {
                    self.bytes.push(self.cur);
                    self.cur = 0;
                    self.bits = 0;
                }
            }
            fn bits_u(&mut self, val: u32, n: usize) {
                for i in (0..n).rev() {
                    self.bit((val >> i) & 1);
                }
            }
            fn ue(&mut self, val: u32) {
                let code = val + 1;
                let len = 32 - code.leading_zeros() as usize;
                for _ in 0..(len - 1) {
                    self.bit(0);
                }
                self.bits_u(code, len);
            }
            fn finish(mut self) -> Vec<u8> {
                if self.bits > 0 {
                    self.bytes.push(self.cur << (8 - self.bits));
                }
                self.bytes
            }
        }
        let mut w = BitWriter::new();
        w.bits_u(100, 8); // High profile
        w.bits_u(0, 8);
        w.bits_u(40, 8);
        w.ue(0); // sps_id
        w.ue(1); // chroma_format_idc = 4:2:0
        w.ue(0); // bit_depth_luma_minus8
        w.ue(0); // bit_depth_chroma_minus8
        w.bit(0); // qpprime_y_zero_transform_bypass_flag
        w.bit(0); // seq_scaling_matrix_present_flag
        w.ue(0); // log2_max_frame_num_minus4
        w.ue(0); // pic_order_cnt_type
        w.ue(0); // log2_max_pic_order_cnt_lsb_minus4
        w.ue(1); // max_num_ref_frames
        w.bit(0); // gaps_in_frame_num_value_allowed_flag
        w.ue(pic_w_in_mbs - 1);
        w.ue(pic_h_in_map_units - 1);
        w.bit(1); // frame_mbs_only_flag
        w.bit(1); // direct_8x8_inference_flag
        w.bit(0); // frame_cropping_flag
        w.bit(0); // vui_parameters_present_flag
        let mut out = vec![0, 0, 0, 1, 0x67];
        out.extend_from_slice(&w.finish());
        out
    }

    #[tokio::test]
    async fn session_meta_dimensions_stay_authoritative_over_sps_and_update_on_new_meta() {
        // SPS advertises 1920x1088 while SessionMeta declares 854x1920.
        let sps = build_test_h264_sps_annexb(120, 68);
        let parsed = parse_h264_sps_from_annexb(&sps).expect("valid test H.264 SPS");
        assert_eq!((parsed.width, parsed.height), (1920, 1088));

        let mut stream = Vec::new();
        stream.extend_from_slice(&CODEC_ID_H264.to_be_bytes());
        stream.extend_from_slice(&0x8000_0000u32.to_be_bytes());
        stream.extend_from_slice(&854u32.to_be_bytes());
        stream.extend_from_slice(&1920u32.to_be_bytes());
        stream.extend_from_slice(&SCRCPY_V5_FLAG_CONFIG_BIT62.to_be_bytes());
        stream.extend_from_slice(&(sps.len() as u32).to_be_bytes());
        stream.extend_from_slice(&sps);
        let idr = [0, 0, 0, 1, 0x65, 0x88];
        stream.extend_from_slice(&(SCRCPY_V5_FLAG_KEYFRAME_BIT61 | 16_666).to_be_bytes());
        stream.extend_from_slice(&(idr.len() as u32).to_be_bytes());
        stream.extend_from_slice(&idr);
        // Subsequent SessionMeta (e.g. rotation) updates authoritative dimensions.
        stream.extend_from_slice(&0x8000_0000u32.to_be_bytes());
        stream.extend_from_slice(&1920u32.to_be_bytes());
        stream.extend_from_slice(&854u32.to_be_bytes());
        stream.extend_from_slice(&SCRCPY_V5_FLAG_CONFIG_BIT62.to_be_bytes());
        stream.extend_from_slice(&(sps.len() as u32).to_be_bytes());
        stream.extend_from_slice(&sps);

        let mut seen = Vec::new();
        let exit = run_video_reader(99, std::io::Cursor::new(stream), |meta, _| {
            seen.push((meta.width, meta.height));
        })
        .await;
        assert_eq!(exit, VideoReaderExit::Eof);
        assert_eq!(seen, vec![(854, 1920), (854, 1920), (1920, 854)]);
    }

    fn parse_fmp4_samples(bytes: &[u8]) -> Vec<(u32, Vec<u8>)> {
        let mut out = Vec::new();
        let mut cur = 0usize;
        let mut last_moof = 0usize;
        let mut pending: Option<(i32, Vec<(u32, usize)>)> = None;
        while cur + 8 <= bytes.len() {
            let sz = u32::from_be_bytes(bytes[cur..cur + 4].try_into().unwrap()) as usize;
            let ty = &bytes[cur + 4..cur + 8];
            let body = &bytes[cur + 8..cur + sz];
            if ty == b"moof" {
                last_moof = cur;
                let mut mcur = 0usize;
                while mcur + 8 <= body.len() {
                    let msz = u32::from_be_bytes(body[mcur..mcur + 4].try_into().unwrap()) as usize;
                    if &body[mcur + 4..mcur + 8] == b"traf" {
                        let tbody = &body[mcur + 8..mcur + msz];
                        let mut tcur = 0usize;
                        while tcur + 8 <= tbody.len() {
                            let tsz =
                                u32::from_be_bytes(tbody[tcur..tcur + 4].try_into().unwrap())
                                    as usize;
                            if &tbody[tcur + 4..tcur + 8] == b"trun" {
                                let trun = &tbody[tcur + 8..tcur + tsz];
                                let count =
                                    u32::from_be_bytes(trun[4..8].try_into().unwrap()) as usize;
                                let data_off =
                                    i32::from_be_bytes(trun[8..12].try_into().unwrap());
                                let mut entries = Vec::with_capacity(count);
                                for i in 0..count {
                                    let e = &trun[12 + i * 12..12 + (i + 1) * 12];
                                    let dur = u32::from_be_bytes(e[0..4].try_into().unwrap());
                                    let slen =
                                        u32::from_be_bytes(e[4..8].try_into().unwrap()) as usize;
                                    entries.push((dur, slen));
                                }
                                pending = Some((data_off, entries));
                            }
                            tcur += tsz;
                        }
                    }
                    mcur += msz;
                }
            } else if ty == b"mdat" {
                let (data_off, entries) = pending.take().expect("trun before mdat");
                let mut p = (last_moof as isize + data_off as isize) as usize;
                assert_eq!(p, cur + 8, "trun data_offset must point to mdat payload");
                for (dur, slen) in entries {
                    out.push((dur, bytes[p..p + slen].to_vec()));
                    p += slen;
                }
                assert_eq!(p, cur + sz, "mdat payload must match sum of trun sample sizes");
            }
            cur += sz;
        }
        out
    }

    #[test]
    fn recording_sink_fallback_gop_captures_live_deltas_and_honestly_tracks_zero_live_frames() {
        let sps_pps = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
        let cached_idr = [0, 0, 0, 1, 0x65, 0x88, 0x01];
        let cached_p1 = [0, 0, 0, 1, 0x41, 0x88, 0x02];
        let live_p2 = [0, 0, 0, 1, 0x41, 0x77, 0x03];
        let live_p3 = [0, 0, 0, 1, 0x41, 0x77, 0x04];
        let live_idr = [0, 0, 0, 1, 0x65, 0x99, 0x05];

        // 1. Mid-GOP start with intact GOP [IDR, P1] captures live deltas [P2, P3] with real duration.
        let mut out_gop = Vec::new();
        let mut sink_gop = RecordingSink::new(StreamCodec::H264, 1280, 720, 30, &mut out_gop);
        sink_gop.seed_config(StreamCodec::H264, &sps_pps).expect("seed");
        sink_gop.seed_fallback_gop(&[
            (cached_idr.to_vec(), 100_000, true),
            (cached_p1.to_vec(), 133_333, false),
        ]);
        sink_gop.push_packet(StreamCodec::H264, &live_p2, 166_667, false, false).expect("p2");
        sink_gop.push_packet(StreamCodec::H264, &live_p3, 200_000, false, false).expect("p3");
        assert_eq!(sink_gop.live_sample_count(), 2);
        sink_gop.finish().expect("finish mid-gop");
        assert_eq!(sink_gop.committed_sample_count(), 4);
        assert!(sink_gop.captured_duration_ticks() >= 11_000, "expected >=120ms across 4 frames at 30fps");
        let rep_gop = amirror_proto::mp4::verify_mp4_reader(&mut std::io::Cursor::new(&out_gop))
            .expect("verify gop mp4");
        assert_eq!(rep_gop.class, amirror_proto::mp4::RecordingClass::Complete);
        let gop_samples = parse_fmp4_samples(&out_gop);
        let expected_gop = vec![
            (2_999u32, amirror_proto::mp4::annexb_to_length_prefixed(&cached_idr)),
            (3_001u32, amirror_proto::mp4::annexb_to_length_prefixed(&cached_p1)),
            (3_000u32, amirror_proto::mp4::annexb_to_length_prefixed(&live_p2)),
            (3_000u32, amirror_proto::mp4::annexb_to_length_prefixed(&live_p3)),
        ];
        assert_eq!(gop_samples, expected_gop, "trun durations and ordered mdat payloads must match cached+live order");

        // 2. Zero live frames reports live_sample_count == 0 (caller emits RECORDING_PARTIAL, not SAVED).
        let mut out_static = Vec::new();
        let mut sink_static = RecordingSink::new(StreamCodec::H264, 1280, 720, 30, &mut out_static);
        sink_static.seed_config(StreamCodec::H264, &sps_pps).expect("seed");
        sink_static.seed_fallback_gop(&[
            (cached_idr.to_vec(), 100_000, true),
            (cached_p1.to_vec(), 133_333, false),
        ]);
        sink_static.finish().expect("finish static");
        assert_eq!(sink_static.live_sample_count(), 0);
        assert_eq!(sink_static.committed_sample_count(), 1);
        assert!(sink_static.captured_duration_ticks() <= 3_000);
        let static_samples = parse_fmp4_samples(&out_static);
        assert_eq!(
            static_samples,
            vec![(3_000u32, amirror_proto::mp4::annexb_to_length_prefixed(&cached_idr))]
        );

        // 3. When a live IDR arrives first (e.g. after RESET_VIDEO), fallback GOP is dropped cleanly.
        let mut out_live = Vec::new();
        let mut sink_live = RecordingSink::new(StreamCodec::H264, 1280, 720, 30, &mut out_live);
        sink_live.seed_config(StreamCodec::H264, &sps_pps).expect("seed");
        sink_live.seed_fallback_gop(&[(cached_idr.to_vec(), 100_000, true)]);
        sink_live.push_packet(StreamCodec::H264, &live_idr, 200_000, false, true).expect("live idr");
        assert!(sink_live.fallback_gop.is_none());
        assert_eq!(sink_live.live_sample_count(), 1);
        sink_live.finish().expect("finish live");
        let live_samples = parse_fmp4_samples(&out_live);
        assert_eq!(
            live_samples,
            vec![(3_000u32, amirror_proto::mp4::annexb_to_length_prefixed(&live_idr))]
        );

        // 4. Config change clears fallback_gop so mismatched SPS/PPS + GOP never mix.
        let mut sink_chg = RecordingSink::new(StreamCodec::H264, 1280, 720, 30, Vec::new());
        sink_chg.seed_config(StreamCodec::H264, &sps_pps).expect("seed");
        sink_chg.seed_fallback_gop(&[(cached_idr.to_vec(), 100_000, true)]);
        let new_sps_pps = [0, 0, 0, 1, 0x67, 0x64, 0x00, 0x1F, 0, 0, 0, 1, 0x68, 0xCE];
        let ev = sink_chg.push_packet_ext(StreamCodec::H264, &new_sps_pps, 250_000, true, false).expect("cfg");
        assert_eq!(ev, RecordingEvent::ConfigChanged);
        assert!(sink_chg.fallback_gop.is_none());
    }
}

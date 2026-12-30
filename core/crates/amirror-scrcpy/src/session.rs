//! Direct `scrcpy-server` 5.0.1 session transport:
//! - Single-writer control socket (`mpsc` -> `write_all` + `shutdown(Both)` before drop).
//! - Fail-closed device-message reader (never `buf.clear()`).
//! - Video socket reader emitting immutable `VideoFrameMeta` + borrowed Annex-B slices
//!   with VUI `ColorSpaceTag` extraction and optional streaming fMP4 recording tee.
//! - In-process `GET_CLIPBOARD` / `SET_CLIPBOARD` / `INJECT_TEXT` replacing `send-text.pl`.

use amirror_proto::mp4::{Fmp4Muxer, MuxVideoCodec};
use amirror_proto::reconnect::{parse_scrcpy_v5_video_header, ScrcpyV5VideoHeader, MAX_VIDEO_PACKET_BYTES};
use amirror_proto::scrcpy_msg::{
    encode_get_clipboard, encode_inject_text, encode_set_clipboard, parse_device_message,
    ParseDeviceMsgOutcome, ScrcpyDeviceMessage, COPY_KEY_NONE,
};
use amirror_proto::vui::{
    parse_h264_sps_from_annexb, parse_hevc_sps_from_annexb, split_annexb_nalus, ColorSpaceTag,
    VideoSpsInfo,
};
use std::io::Write;
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::tcp::{OwnedReadHalf, OwnedWriteHalf};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot};

pub const CODEC_ID_H264: u32 = 0x6832_3634; // "h264"
pub const CODEC_ID_H265: u32 = 0x6832_3635; // "h265"
pub const CODEC_ID_OPUS: u32 = 0x6f70_7573; // "opus"

pub const VIDEO_FLAG_CONFIG: u8 = 1 << 0;
pub const VIDEO_FLAG_KEYFRAME: u8 = 1 << 1;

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

/// Single-writer handle owning the send side of the `scrcpy` control socket.
#[derive(Clone)]
pub struct ControlWriterHandle {
    tx: mpsc::Sender<Vec<u8>>,
    shutdown_tx: Arc<tokio::sync::Mutex<Option<oneshot::Sender<()>>>>,
}

impl ControlWriterHandle {
    pub fn spawn(mut writer: OwnedWriteHalf) -> Self {
        let (tx, mut rx) = mpsc::channel::<Vec<u8>>(256);
        let (shutdown_tx, mut shutdown_rx) = oneshot::channel::<()>();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    biased;
                    _ = &mut shutdown_rx => {
                        break;
                    }
                    maybe_msg = rx.recv() => {
                        let Some(bytes) = maybe_msg else {
                            break;
                        };
                        if writer.write_all(&bytes).await.is_err() {
                            break;
                        }
                        if writer.flush().await.is_err() {
                            break;
                        }
                    }
                }
            }
            let _ = writer.shutdown().await;
            drop(writer);
        });
        Self {
            tx,
            shutdown_tx: Arc::new(tokio::sync::Mutex::new(Some(shutdown_tx))),
        }
    }

    pub async fn send(&self, bytes: Vec<u8>) -> Result<(), &'static str> {
        self.tx.send(bytes).await.map_err(|_| "control channel closed")
    }

    pub fn try_send(&self, bytes: Vec<u8>) -> Result<(), &'static str> {
        self.tx.try_send(bytes).map_err(|_| "control channel full or closed")
    }

    pub async fn get_clipboard(&self, copy_key: u8) -> Result<(), &'static str> {
        self.send(encode_get_clipboard(copy_key).to_vec()).await
    }

    pub async fn get_clipboard_none(&self) -> Result<(), &'static str> {
        self.get_clipboard(COPY_KEY_NONE).await
    }

    pub async fn set_clipboard(&self, sequence: u64, paste: bool, text: &str) -> Result<(), &'static str> {
        let frame = encode_set_clipboard(sequence, paste, text)?;
        self.send(frame).await
    }

    pub async fn inject_text(&self, text: &str) -> Result<(), &'static str> {
        let frame = encode_inject_text(text)?;
        self.send(frame).await
    }

    pub async fn shutdown(&self) {
        if let Some(sig) = self.shutdown_tx.lock().await.take() {
            let _ = sig.send(());
        }
    }
}

/// Splits a connected `scrcpy` control `TcpStream` into a single-writer handle and strict reader.
pub fn split_control_stream(stream: TcpStream) -> (ControlWriterHandle, OwnedReadHalf) {
    let (r, w) = stream.into_split();
    (ControlWriterHandle::spawn(w), r)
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
    StreamDisabled,
    StreamConfigError,
    UnsupportedCodec(u32),
    InvalidPacketSize(u32),
    IoError(String),
}

/// Optional streaming fMP4 recording sink fed directly from Annex-B video packets.
pub struct RecordingSink<W: Write> {
    mux: Fmp4Muxer,
    writer: W,
    init_written: bool,
    sps: Option<Vec<u8>>,
    pps: Option<Vec<u8>>,
    vps: Option<Vec<u8>>,
    default_duration: u32,
}

impl<W: Write> RecordingSink<W> {
    pub fn new(codec: StreamCodec, width: u16, height: u16, fps: u32, writer: W) -> Self {
        let mux_codec = match codec {
            StreamCodec::H264 => MuxVideoCodec::H264,
            StreamCodec::Hevc => MuxVideoCodec::Hevc,
        };
        let timescale = 90_000u32;
        Self {
            mux: Fmp4Muxer::new(mux_codec, width, height, timescale),
            writer,
            init_written: false,
            sps: None,
            pps: None,
            vps: None,
            default_duration: (timescale / fps.max(1)).max(1),
        }
    }

    pub fn push_packet(&mut self, codec: StreamCodec, annexb: &[u8], config: bool, keyframe: bool) -> std::io::Result<()> {
        if config {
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
            if !self.init_written {
                if let (Some(sps), Some(pps)) = (&self.sps, &self.pps) {
                    let init = self.mux.init_segment(sps, pps, self.vps.as_deref());
                    self.writer.write_all(&init)?;
                    self.writer.flush()?;
                    self.init_written = true;
                }
            }
            return Ok(());
        }
        if !self.init_written {
            return Ok(());
        }
        if keyframe {
            if let Some(frag) = self.mux.flush_fragment() {
                self.writer.write_all(&frag)?;
                self.writer.flush()?;
            }
        }
        self.mux.push_annexb_sample(annexb, self.default_duration, keyframe);
        Ok(())
    }

    pub fn finish(&mut self) -> std::io::Result<()> {
        if self.init_written {
            if let Some(frag) = self.mux.flush_fragment() {
                self.writer.write_all(&frag)?;
            }
            self.writer.flush()?;
        }
        Ok(())
    }
}

/// Reads the `scrcpy-server` 5.0.1 video stream (4B codec ID + 12B headers + Annex-B payload)
/// and forwards immutable `VideoFrameMeta` + borrowed payload slices zero-copy to `on_packet`.
pub async fn run_video_reader<R, F>(
    session_id: u64,
    mut reader: R,
    mut on_packet: F,
) -> VideoReaderExit
where
    R: tokio::io::AsyncRead + Unpin,
    F: FnMut(VideoFrameMeta, &[u8]),
{
    let mut codec_buf = [0u8; 4];
    if let Err(e) = reader.read_exact(&mut codec_buf).await {
        return VideoReaderExit::IoError(e.to_string());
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
    let mut sps_info: Option<VideoSpsInfo> = None;
    let mut frame_seq = 0u64;

    loop {
        match reader.read_exact(&mut hdr).await {
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => return VideoReaderExit::Eof,
            Err(e) => return VideoReaderExit::IoError(e.to_string()),
        }
        match parse_scrcpy_v5_video_header(hdr) {
            ScrcpyV5VideoHeader::SessionMeta {
                width: w,
                height: h,
                client_resize: _,
            } => {
                width = w;
                height = h;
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
                if let Err(e) = reader.read_exact(&mut payload).await {
                    return if e.kind() == std::io::ErrorKind::UnexpectedEof {
                        VideoReaderExit::Eof
                    } else {
                        VideoReaderExit::IoError(e.to_string())
                    };
                }
                if config {
                    let parsed = match codec {
                        StreamCodec::H264 => parse_h264_sps_from_annexb(&payload),
                        StreamCodec::Hevc => parse_hevc_sps_from_annexb(&payload),
                    };
                    if let Some(info) = parsed {
                        width = info.width;
                        height = info.height;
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
                let meta = VideoFrameMeta {
                    session_id,
                    pts_us,
                    frame_seq,
                    width: if width > 0 { width } else { info.width },
                    height: if height > 0 { height } else { info.height },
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
    use amirror_proto::scrcpy_msg::DEVICE_MSG_TYPE_CLIPBOARD;
    use tokio::net::TcpListener;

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
            reply.push(9); // Unknown type -> must fail closed, never buffer wipe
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
    async fn video_reader_parses_v5_session_and_frames() {
        let mut stream = Vec::new();
        stream.extend_from_slice(&CODEC_ID_H264.to_be_bytes());
        // SessionMeta 1080x2400
        stream.extend_from_slice(&0x8000_0000u32.to_be_bytes());
        stream.extend_from_slice(&1080u32.to_be_bytes());
        stream.extend_from_slice(&2400u32.to_be_bytes());
        // Config packet
        let cfg = [0, 0, 0, 1, 0x67, 0x42, 0xC0, 0x1F];
        stream.extend_from_slice(&SCRCPY_V5_FLAG_CONFIG_BIT62.to_be_bytes());
        stream.extend_from_slice(&(cfg.len() as u32).to_be_bytes());
        stream.extend_from_slice(&cfg);
        // Keyframe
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
    }
}

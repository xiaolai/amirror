//! Byte-exact `ClipboardAgent` wire codec and session client matching
//! `apps/apple/Sources/AmirrorMac/App/ClipboardAgentBridge.swift` and
//! `android/clipboard-agent/src/app/amirror/clipboard/ClipboardWireCodec.java`.
//!
//! Frame layout: 1-byte type + 4-byte big-endian `u32` length + payload bytes.

use crate::png::{MAX_IMAGE_BYTES, PNG_SIGNATURE};
use crate::{sha256_hex, MAX_TEXT_BYTES};
use amirror_adb::{validate_adb_serial_arg, AdbClient, AdbRequest};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::fs::File;
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, Shutdown, SocketAddrV4, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};
use uuid::Uuid;

pub const CLIP_WIRE_TYPE_TEXT: u8 = 1;
pub const CLIP_WIRE_TYPE_IMAGE_PNG: u8 = 2;
pub const CLIP_WIRE_TYPE_URI_CLIP: u8 = 3;
pub const CLIP_WIRE_TYPE_ACK: u8 = 4;
pub const CLIP_WIRE_TYPE_PING: u8 = 5;

pub const MAX_URI_BYTES: usize = 2_048;
pub const REMOTE_CLIPBOARD_AGENT_JAR_PATH: &str = "/data/local/tmp/amirror-clipboard-agent.jar";
pub const DEFAULT_ECHO_SUPPRESSION_MS: u64 = 2_500;
pub const MAX_AGENT_EVENT_QUEUE: usize = 64;

const HANDSHAKE_CONNECT_TIMEOUT: Duration = Duration::from_millis(2_500);
const HANDSHAKE_PING_TIMEOUT: Duration = Duration::from_millis(2_000);
const READ_POLL_TIMEOUT: Duration = Duration::from_millis(200);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClipboardWireFrame {
    pub frame_type: u8,
    pub payload: Vec<u8>,
}

impl ClipboardWireFrame {
    pub fn text(&self) -> Option<&str> {
        std::str::from_utf8(&self.payload).ok()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ClipboardWireError {
    UnknownType(u8),
    InvalidLength { frame_type: u8, length: usize },
    InvalidPngSignature,
    UnexpectedEof,
    Io(String),
}

impl fmt::Display for ClipboardWireError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::UnknownType(t) => write!(f, "Unknown clipboard frame type: {t}"),
            Self::InvalidLength { frame_type, length } => {
                write!(f, "Invalid clipboard frame length {length} for type {frame_type}")
            }
            Self::InvalidPngSignature => write!(f, "Clipboard image payload missing PNG signature"),
            Self::UnexpectedEof => write!(f, "Clipboard stream closed"),
            Self::Io(msg) => f.write_str(msg),
        }
    }
}

impl std::error::Error for ClipboardWireError {}

/// Byte-exact encoder/decoder for `ClipboardAgent` framing.
pub struct ClipboardWireCodec;

impl ClipboardWireCodec {
    pub const TYPE_TEXT: u8 = CLIP_WIRE_TYPE_TEXT;
    pub const TYPE_IMAGE_PNG: u8 = CLIP_WIRE_TYPE_IMAGE_PNG;
    pub const TYPE_URI_CLIP: u8 = CLIP_WIRE_TYPE_URI_CLIP;
    pub const TYPE_ACK: u8 = CLIP_WIRE_TYPE_ACK;
    pub const TYPE_PING: u8 = CLIP_WIRE_TYPE_PING;

    pub const MAX_TEXT_BYTES: usize = MAX_TEXT_BYTES;
    pub const MAX_IMAGE_BYTES: usize = MAX_IMAGE_BYTES;
    pub const MAX_URI_BYTES: usize = MAX_URI_BYTES;

    pub fn validate(frame_type: u8, length: usize) -> Result<(), ClipboardWireError> {
        let valid = match frame_type {
            Self::TYPE_TEXT => (1..=Self::MAX_TEXT_BYTES).contains(&length),
            Self::TYPE_IMAGE_PNG => (1..=Self::MAX_IMAGE_BYTES).contains(&length),
            Self::TYPE_URI_CLIP => (1..=Self::MAX_URI_BYTES).contains(&length),
            Self::TYPE_ACK => length == 1,
            Self::TYPE_PING => length == 0,
            _ => return Err(ClipboardWireError::UnknownType(frame_type)),
        };
        if valid {
            Ok(())
        } else {
            Err(ClipboardWireError::InvalidLength { frame_type, length })
        }
    }

    pub fn has_png_signature(data: &[u8]) -> bool {
        data.len() >= PNG_SIGNATURE.len()
            && data.len() <= Self::MAX_IMAGE_BYTES
            && data[..PNG_SIGNATURE.len()] == PNG_SIGNATURE
    }

    pub fn encode(frame_type: u8, payload: &[u8]) -> Result<Vec<u8>, ClipboardWireError> {
        Self::validate(frame_type, payload.len())?;
        if frame_type == Self::TYPE_IMAGE_PNG && !Self::has_png_signature(payload) {
            return Err(ClipboardWireError::InvalidPngSignature);
        }
        let mut out = Vec::with_capacity(5 + payload.len());
        out.push(frame_type);
        out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        out.extend_from_slice(payload);
        Ok(out)
    }

    pub fn decode(bytes: &[u8]) -> Result<(ClipboardWireFrame, usize), ClipboardWireError> {
        if bytes.len() < 5 {
            return Err(ClipboardWireError::UnexpectedEof);
        }
        let frame_type = bytes[0];
        let raw_len = u32::from_be_bytes([bytes[1], bytes[2], bytes[3], bytes[4]]);
        if raw_len > i32::MAX as u32 {
            return Err(ClipboardWireError::InvalidLength {
                frame_type,
                length: usize::MAX,
            });
        }
        let length = raw_len as usize;
        Self::validate(frame_type, length)?;
        let total = 5usize
            .checked_add(length)
            .ok_or(ClipboardWireError::InvalidLength { frame_type, length })?;
        if bytes.len() < total {
            return Err(ClipboardWireError::UnexpectedEof);
        }
        let payload = bytes[5..total].to_vec();
        if frame_type == Self::TYPE_IMAGE_PNG && !Self::has_png_signature(&payload) {
            return Err(ClipboardWireError::InvalidPngSignature);
        }
        Ok((ClipboardWireFrame { frame_type, payload }, total))
    }

    pub fn read_from<R: Read>(reader: &mut R) -> Result<ClipboardWireFrame, ClipboardWireError> {
        let mut header = [0u8; 5];
        read_exact_mapped(reader, &mut header)?;
        let frame_type = header[0];
        let raw_len = u32::from_be_bytes([header[1], header[2], header[3], header[4]]);
        if raw_len > i32::MAX as u32 {
            return Err(ClipboardWireError::InvalidLength {
                frame_type,
                length: usize::MAX,
            });
        }
        let length = raw_len as usize;
        Self::validate(frame_type, length)?;
        let mut payload = vec![0u8; length];
        if length > 0 {
            read_exact_mapped(reader, &mut payload)?;
        }
        if frame_type == Self::TYPE_IMAGE_PNG && !Self::has_png_signature(&payload) {
            return Err(ClipboardWireError::InvalidPngSignature);
        }
        Ok(ClipboardWireFrame { frame_type, payload })
    }

    pub fn write_to<W: Write>(
        writer: &mut W,
        frame_type: u8,
        payload: &[u8],
    ) -> Result<(), ClipboardWireError> {
        let frame = Self::encode(frame_type, payload)?;
        writer
            .write_all(&frame)
            .map_err(|e| ClipboardWireError::Io(e.to_string()))?;
        writer
            .flush()
            .map_err(|e| ClipboardWireError::Io(e.to_string()))?;
        Ok(())
    }
}

fn read_exact_mapped<R: Read>(reader: &mut R, buf: &mut [u8]) -> Result<(), ClipboardWireError> {
    match reader.read_exact(buf) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => Err(ClipboardWireError::UnexpectedEof),
        Err(e) => Err(ClipboardWireError::Io(e.to_string())),
    }
}

fn is_timeout_error(err: &ClipboardWireError) -> bool {
    matches!(err, ClipboardWireError::Io(msg) if {
        let lower = msg.to_ascii_lowercase();
        lower.contains("timed out") || lower.contains("would block") || lower.contains("resource temporarily unavailable")
    })
}

fn read_frame_pollable(reader: &mut TcpStream, stop: &AtomicBool) -> Result<Option<ClipboardWireFrame>, ClipboardWireError> {
    let mut header = [0u8; 5];
    let mut filled = 0usize;
    while filled < 5 {
        if stop.load(Ordering::Acquire) {
            return Ok(None);
        }
        match reader.read(&mut header[filled..]) {
            Ok(0) => return Err(ClipboardWireError::UnexpectedEof),
            Ok(n) => filled += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e)
                if matches!(e.kind(), io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock) =>
            {
                if filled == 0 {
                    return Ok(None);
                }
            }
            Err(e) => return Err(ClipboardWireError::Io(e.to_string())),
        }
    }
    let frame_type = header[0];
    let raw_len = u32::from_be_bytes([header[1], header[2], header[3], header[4]]);
    if raw_len > i32::MAX as u32 {
        return Err(ClipboardWireError::InvalidLength {
            frame_type,
            length: usize::MAX,
        });
    }
    let length = raw_len as usize;
    ClipboardWireCodec::validate(frame_type, length)?;
    let mut payload = vec![0u8; length];
    let mut pfilled = 0usize;
    while pfilled < length {
        if stop.load(Ordering::Acquire) {
            return Ok(None);
        }
        match reader.read(&mut payload[pfilled..]) {
            Ok(0) => return Err(ClipboardWireError::UnexpectedEof),
            Ok(n) => pfilled += n,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e)
                if matches!(e.kind(), io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock) =>
            {
                continue;
            }
            Err(e) => return Err(ClipboardWireError::Io(e.to_string())),
        }
    }
    if frame_type == ClipboardWireCodec::TYPE_IMAGE_PNG
        && !ClipboardWireCodec::has_png_signature(&payload)
    {
        return Err(ClipboardWireError::InvalidPngSignature);
    }
    Ok(Some(ClipboardWireFrame { frame_type, payload }))
}

fn file_sha256_hex(path: &Path) -> Result<String, String> {
    let mut file = File::open(path).map_err(|e| format!("open clipboard agent jar: {e}"))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 16 * 1024];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("read clipboard agent jar: {e}"))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    let mut out = String::with_capacity(64);
    for b in digest {
        out.push(char::from_digit((b >> 4) as u32, 16).unwrap_or('0'));
        out.push(char::from_digit((b & 0x0f) as u32, 16).unwrap_or('0'));
    }
    Ok(out)
}

fn make_socket_name() -> String {
    let simple = Uuid::new_v4().simple().to_string();
    format!("amirror_clip_{}", &simple[..8])
}

#[derive(Clone, Debug)]
pub struct ClipboardAgentConfig {
    pub serial: String,
    pub adb_path: PathBuf,
    pub adb_port: u16,
    pub jar_path: PathBuf,
    pub expected_jar_sha256: Option<String>,
    pub allow_images: bool,
    pub suppression_ms: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ClipboardAgentEvent {
    Text(String),
    ImagePng(Vec<u8>),
    UriClip(String),
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ClipboardAgentStatus {
    pub active: bool,
    pub stopped: bool,
    pub serial: String,
    pub socket_name: String,
    pub local_port: u16,
    pub allow_images: bool,
    pub ack_count: u64,
    pub last_ack_ok: Option<bool>,
    pub queued_events: usize,
    pub dropped_events: u64,
    pub last_error: Option<String>,
}

struct AgentSharedState {
    serial: String,
    socket_name: String,
    local_port: u16,
    allow_images: bool,
    suppression_ms: u64,
    active: AtomicBool,
    stopped: AtomicBool,
    ack_count: AtomicU64,
    dropped_events: AtomicU64,
    last_ack_ok: Mutex<Option<bool>>,
    last_error: Mutex<Option<String>>,
    suppressions: Mutex<HashMap<String, Instant>>,
    events: Mutex<VecDeque<ClipboardAgentEvent>>,
}

impl AgentSharedState {
    fn suppress_hash(&self, hash: &str) {
        if self.suppression_ms == 0 {
            return;
        }
        let now = Instant::now();
        let expiry = now + Duration::from_millis(self.suppression_ms);
        if let Ok(mut map) = self.suppressions.lock() {
            map.retain(|_, v| *v > now);
            map.insert(hash.to_string(), expiry);
        }
    }

    fn is_suppressed(&self, hash: &str) -> bool {
        let now = Instant::now();
        let Ok(mut map) = self.suppressions.lock() else {
            return false;
        };
        map.retain(|_, v| *v > now);
        map.get(hash).is_some_and(|exp| *exp > now)
    }

    fn push_event(&self, evt: ClipboardAgentEvent) {
        if let Ok(mut q) = self.events.lock() {
            if q.len() >= MAX_AGENT_EVENT_QUEUE {
                let _ = q.pop_front();
                self.dropped_events.fetch_add(1, Ordering::Relaxed);
            }
            q.push_back(evt);
        }
    }

    fn set_error(&self, msg: String) {
        if let Ok(mut e) = self.last_error.lock() {
            *e = Some(msg);
        }
    }

    fn snapshot(&self) -> ClipboardAgentStatus {
        ClipboardAgentStatus {
            active: self.active.load(Ordering::Acquire),
            stopped: self.stopped.load(Ordering::Acquire),
            serial: self.serial.clone(),
            socket_name: self.socket_name.clone(),
            local_port: self.local_port,
            allow_images: self.allow_images,
            ack_count: self.ack_count.load(Ordering::Acquire),
            last_ack_ok: self.last_ack_ok.lock().ok().and_then(|g| *g),
            queued_events: self.events.lock().map(|q| q.len()).unwrap_or(0),
            dropped_events: self.dropped_events.load(Ordering::Acquire),
            last_error: self.last_error.lock().ok().and_then(|g| g.clone()),
        }
    }
}

struct AdbProcessGuard {
    adb: Arc<AdbClient>,
    adb_path: PathBuf,
    adb_port: u16,
    serial: String,
    bg_id: Option<u64>,
    forwarded_port: Option<u16>,
}

impl AdbProcessGuard {
    fn teardown(&mut self) {
        if let Some(bg_id) = self.bg_id.take() {
            self.adb.stop_background_blocking(bg_id);
        }
        if let Some(port) = self.forwarded_port.take() {
            let mut req = AdbRequest::new(
                self.adb_path.clone(),
                self.adb_port,
                vec![
                    "-s".to_string(),
                    self.serial.clone(),
                    "forward".to_string(),
                    "--remove".to_string(),
                    format!("tcp:{port}"),
                ],
            );
            req.timeout = Duration::from_secs(5);
            let _ = self.adb.exec_blocking(&req);
        }
    }
}

impl Drop for AdbProcessGuard {
    fn drop(&mut self) {
        self.teardown();
    }
}

/// Manages a live `ClipboardAgent` session over ADB-forwarded loopback TCP.
pub struct ClipboardAgentSession {
    shared: Arc<AgentSharedState>,
    write_stream: Mutex<Option<TcpStream>>,
    reader_thread: Mutex<Option<JoinHandle<()>>>,
    adb_guard: Mutex<Option<AdbProcessGuard>>,
}

impl ClipboardAgentSession {
    /// Deploys `amirror-clipboard-agent.jar`, verifies local + remote SHA-256,
    /// launches `app_process`, sets up `adb forward tcp:0 localabstract:<sock>`,
    /// completes the `TYPE_PING` handshake, and starts the bounded event loop.
    pub fn start(adb: Arc<AdbClient>, config: ClipboardAgentConfig) -> Result<Self, String> {
        let serial = validate_adb_serial_arg(&config.serial)?;
        let local_sha = file_sha256_hex(&config.jar_path)?;
        if let Some(ref exp) = config.expected_jar_sha256 {
            let trimmed = exp.trim();
            if trimmed.len() != 64 || !trimmed.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err("expected_jar_sha256 must be 64 hex characters".to_string());
            }
            if !local_sha.eq_ignore_ascii_case(trimmed) {
                return Err(format!(
                    "clipboard agent jar SHA-256 mismatch: expected {trimmed}, got {local_sha}"
                ));
            }
        }

        let jar_str = config
            .jar_path
            .to_str()
            .ok_or_else(|| "clipboard agent jar path is not valid UTF-8".to_string())?;
        let mut push_req = AdbRequest::new(
            config.adb_path.clone(),
            config.adb_port,
            vec![
                "-s".to_string(),
                serial.clone(),
                "push".to_string(),
                jar_str.to_string(),
                REMOTE_CLIPBOARD_AGENT_JAR_PATH.to_string(),
            ],
        );
        push_req.timeout = Duration::from_secs(15);
        let push_resp = adb.exec_blocking(&push_req);
        if !push_resp.success() {
            let msg = push_resp.combined_lossy().trim().to_string();
            return Err(if msg.is_empty() {
                format!("adb push failed ({:?})", push_resp.status)
            } else {
                msg
            });
        }

        let mut sha_req = AdbRequest::new(
            config.adb_path.clone(),
            config.adb_port,
            vec![
                "-s".to_string(),
                serial.clone(),
                "shell".to_string(),
                "sha256sum".to_string(),
                REMOTE_CLIPBOARD_AGENT_JAR_PATH.to_string(),
            ],
        );
        sha_req.timeout = Duration::from_secs(10);
        sha_req.max_output_bytes = 4 * 1024;
        let sha_resp = adb.exec_blocking(&sha_req);
        if !sha_resp.success() {
            return Err("failed to verify remote clipboard agent jar SHA-256".to_string());
        }
        let remote_out = sha_resp.stdout_lossy();
        let remote_sha = remote_out
            .split_whitespace()
            .next()
            .unwrap_or_default();
        if !remote_sha.eq_ignore_ascii_case(&local_sha) {
            return Err(format!(
                "remote clipboard agent jar SHA-256 mismatch: expected {local_sha}, got {remote_sha}"
            ));
        }

        let socket_name = make_socket_name();
        let mut guard = AdbProcessGuard {
            adb: Arc::clone(&adb),
            adb_path: config.adb_path.clone(),
            adb_port: config.adb_port,
            serial: serial.clone(),
            bg_id: None,
            forwarded_port: None,
        };

        let mut shell_args = vec![
            "-s".to_string(),
            serial.clone(),
            "shell".to_string(),
            format!("CLASSPATH={REMOTE_CLIPBOARD_AGENT_JAR_PATH}"),
            "app_process".to_string(),
            "/".to_string(),
            "app.amirror.clipboard.ClipboardAgent".to_string(),
            socket_name.clone(),
        ];
        if config.allow_images {
            shell_args.push("images".to_string());
        }
        let bg_req = AdbRequest::new(config.adb_path.clone(), config.adb_port, shell_args);
        let bg_id = adb.spawn_background_blocking(&bg_req)?;
        guard.bg_id = Some(bg_id);

        let mut fwd_req = AdbRequest::new(
            config.adb_path.clone(),
            config.adb_port,
            vec![
                "-s".to_string(),
                serial.clone(),
                "forward".to_string(),
                "tcp:0".to_string(),
                format!("localabstract:{socket_name}"),
            ],
        );
        fwd_req.timeout = Duration::from_secs(10);
        let fwd_resp = adb.exec_blocking(&fwd_req);
        if !fwd_resp.success() {
            let msg = fwd_resp.combined_lossy().trim().to_string();
            return Err(if msg.is_empty() {
                "adb forward failed".to_string()
            } else {
                msg
            });
        }
        let fwd_out = fwd_resp.stdout_lossy();
        let local_port = fwd_out
            .lines()
            .next()
            .and_then(|l| l.trim().parse::<u16>().ok())
            .filter(|&p| p > 0)
            .ok_or_else(|| format!("invalid adb forward port output: {fwd_out:?}"))?;
        guard.forwarded_port = Some(local_port);

        let stream = connect_and_handshake(local_port, Some((&adb, bg_id)))?;
        Self::from_connected_stream(
            serial,
            socket_name,
            local_port,
            config.allow_images,
            config.suppression_ms,
            stream,
            Some(guard),
        )
    }

    /// Connects directly to a loopback TCP `ClipboardAgent` endpoint (for tests and local relays).
    pub fn connect_loopback(
        port: u16,
        allow_images: bool,
        suppression_ms: u64,
    ) -> Result<Self, String> {
        let stream = connect_and_handshake(port, None)?;
        Self::from_connected_stream(
            "loopback".to_string(),
            format!("tcp:{port}"),
            port,
            allow_images,
            suppression_ms,
            stream,
            None,
        )
    }

    fn from_connected_stream(
        serial: String,
        socket_name: String,
        local_port: u16,
        allow_images: bool,
        suppression_ms: u64,
        stream: TcpStream,
        adb_guard: Option<AdbProcessGuard>,
    ) -> Result<Self, String> {
        let _ = stream.set_read_timeout(Some(READ_POLL_TIMEOUT));
        let mut reader = stream
            .try_clone()
            .map_err(|e| format!("clone clipboard tcp stream: {e}"))?;
        let shared = Arc::new(AgentSharedState {
            serial,
            socket_name,
            local_port,
            allow_images,
            suppression_ms,
            active: AtomicBool::new(true),
            stopped: AtomicBool::new(false),
            ack_count: AtomicU64::new(0),
            dropped_events: AtomicU64::new(0),
            last_ack_ok: Mutex::new(None),
            last_error: Mutex::new(None),
            suppressions: Mutex::new(HashMap::new()),
            events: Mutex::new(VecDeque::new()),
        });
        let shared_reader = Arc::clone(&shared);
        let handle = thread::Builder::new()
            .name("amirror-clip-agent".to_string())
            .spawn(move || {
                loop {
                    if shared_reader.stopped.load(Ordering::Acquire) {
                        break;
                    }
                    match read_frame_pollable(&mut reader, &shared_reader.stopped) {
                        Ok(None) => continue,
                        Ok(Some(frame)) => match frame.frame_type {
                            ClipboardWireCodec::TYPE_PING => continue,
                            ClipboardWireCodec::TYPE_ACK => {
                                let ok = frame.payload.first().copied().unwrap_or(0) != 0;
                                if let Ok(mut g) = shared_reader.last_ack_ok.lock() {
                                    *g = Some(ok);
                                }
                                shared_reader.ack_count.fetch_add(1, Ordering::AcqRel);
                            }
                            ClipboardWireCodec::TYPE_TEXT => {
                                let digest = sha256_hex(&frame.payload);
                                if shared_reader.is_suppressed(&digest) {
                                    continue;
                                }
                                if let Ok(text) = String::from_utf8(frame.payload) {
                                    if !text.is_empty() {
                                        shared_reader.push_event(ClipboardAgentEvent::Text(text));
                                    }
                                }
                            }
                            ClipboardWireCodec::TYPE_IMAGE_PNG => {
                                if !shared_reader.allow_images {
                                    continue;
                                }
                                let digest = sha256_hex(&frame.payload);
                                if shared_reader.is_suppressed(&digest) {
                                    continue;
                                }
                                shared_reader
                                    .push_event(ClipboardAgentEvent::ImagePng(frame.payload));
                            }
                            ClipboardWireCodec::TYPE_URI_CLIP => {
                                let digest = sha256_hex(&frame.payload);
                                if shared_reader.is_suppressed(&digest) {
                                    continue;
                                }
                                if let Ok(uri) = String::from_utf8(frame.payload) {
                                    if !uri.is_empty() {
                                        shared_reader.push_event(ClipboardAgentEvent::UriClip(uri));
                                    }
                                }
                            }
                            _ => {}
                        },
                        Err(ClipboardWireError::InvalidPngSignature) => {
                            // Android ClipboardAgent may send JPEG/WebP bytes inside TYPE_IMAGE_PNG;
                            // payload was fully drained, so discard this frame and stay connected.
                            continue;
                        }
                        Err(err) => {
                            if !shared_reader.stopped.load(Ordering::Acquire) {
                                if is_timeout_error(&err) {
                                    continue;
                                }
                                shared_reader.set_error(err.to_string());
                            }
                            break;
                        }
                    }
                }
                shared_reader.active.store(false, Ordering::Release);
            })
            .map_err(|e| format!("spawn clipboard agent thread: {e}"))?;

        Ok(Self {
            shared,
            write_stream: Mutex::new(Some(stream)),
            reader_thread: Mutex::new(Some(handle)),
            adb_guard: Mutex::new(adb_guard),
        })
    }

    pub fn send_text(&self, text: &str) -> Result<(), String> {
        let bytes = text.as_bytes();
        let frame = ClipboardWireCodec::encode(ClipboardWireCodec::TYPE_TEXT, bytes)
            .map_err(|e| e.to_string())?;
        self.shared.suppress_hash(&sha256_hex(bytes));
        self.write_raw(&frame)
    }

    pub fn send_image_png(&self, _png: &[u8]) -> Result<(), String> {
        Err("ClipboardAgent socket does not support outbound images; use UploadProvider via clip_push_image".to_string())
    }

    pub fn send_ping(&self) -> Result<(), String> {
        let frame = ClipboardWireCodec::encode(ClipboardWireCodec::TYPE_PING, &[])
            .map_err(|e| e.to_string())?;
        self.write_raw(&frame)
    }

    pub fn poll_events(&self, max_items: usize) -> Vec<ClipboardAgentEvent> {
        let cap = if max_items == 0 {
            MAX_AGENT_EVENT_QUEUE
        } else {
            max_items
        };
        let mut out = Vec::new();
        if let Ok(mut q) = self.shared.events.lock() {
            while out.len() < cap {
                let Some(evt) = q.pop_front() else {
                    break;
                };
                out.push(evt);
            }
        }
        out
    }

    pub fn status(&self) -> ClipboardAgentStatus {
        self.shared.snapshot()
    }

    pub fn stop(&self) {
        if self.shared.stopped.swap(true, Ordering::AcqRel) {
            return;
        }
        self.shared.active.store(false, Ordering::Release);
        if let Ok(mut g) = self.write_stream.lock() {
            if let Some(stream) = g.take() {
                let _ = stream.shutdown(Shutdown::Both);
            }
        }
        if let Ok(mut t) = self.reader_thread.lock() {
            if let Some(handle) = t.take() {
                let _ = handle.join();
            }
        }
        if let Ok(mut guard) = self.adb_guard.lock() {
            if let Some(mut g) = guard.take() {
                g.teardown();
            }
        }
    }

    fn write_raw(&self, frame: &[u8]) -> Result<(), String> {
        if self.shared.stopped.load(Ordering::Acquire) {
            return Err("ClipboardAgent session is stopped".to_string());
        }
        let mut guard = self
            .write_stream
            .lock()
            .map_err(|_| "clipboard writer mutex poisoned".to_string())?;
        let Some(stream) = guard.as_mut() else {
            return Err("ClipboardAgent stream closed".to_string());
        };
        if let Err(e) = stream.write_all(frame).and_then(|_| stream.flush()) {
            self.shared.active.store(false, Ordering::Release);
            let msg = format!("clipboard write failed: {e}");
            self.shared.set_error(msg.clone());
            return Err(msg);
        }
        Ok(())
    }
}

impl Drop for ClipboardAgentSession {
    fn drop(&mut self) {
        self.stop();
    }
}

fn connect_and_handshake(
    port: u16,
    bg_check: Option<(&Arc<AdbClient>, u64)>,
) -> Result<TcpStream, String> {
    let addr = SocketAddrV4::new(Ipv4Addr::LOCALHOST, port);
    let ping_frame = ClipboardWireCodec::encode(ClipboardWireCodec::TYPE_PING, &[])
        .map_err(|e| e.to_string())?;
    let deadline = Instant::now() + HANDSHAKE_CONNECT_TIMEOUT;
    let mut last_err = "ClipboardAgent did not respond to TYPE_PING".to_string();

    while Instant::now() < deadline {
        if let Some((adb, bg_id)) = bg_check {
            if !adb.background_running_blocking(bg_id) {
                return Err("ClipboardAgent exited before handshake".to_string());
            }
        }
        if let Ok(mut stream) = TcpStream::connect_timeout(&addr.into(), Duration::from_millis(250))
        {
            let _ = stream.set_read_timeout(Some(HANDSHAKE_PING_TIMEOUT));
            let _ = stream.set_write_timeout(Some(HANDSHAKE_PING_TIMEOUT));
            if stream
                .write_all(&ping_frame)
                .and_then(|_| stream.flush())
                .is_ok()
            {
                let ping_deadline = Instant::now() + HANDSHAKE_PING_TIMEOUT;
                while Instant::now() < ping_deadline {
                    match ClipboardWireCodec::read_from(&mut stream) {
                        Ok(reply) if reply.frame_type == ClipboardWireCodec::TYPE_PING => {
                            return Ok(stream);
                        }
                        Ok(_) => continue,
                        Err(e) => {
                            last_err = e.to_string();
                            break;
                        }
                    }
                }
            }
            let _ = stream.shutdown(Shutdown::Both);
        }
        thread::sleep(Duration::from_millis(40));
    }
    Err(last_err)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::png::make_test_png;
    use std::io::Cursor;
    use std::net::TcpListener;

    #[test]
    fn wire_codec_round_trips_all_frame_types_and_rejects_invalid() {
        let cases: Vec<(u8, Vec<u8>)> = vec![
            (CLIP_WIRE_TYPE_TEXT, b"hello \xE4\xBD\xA0\xE5\xA5\xBD".to_vec()),
            (CLIP_WIRE_TYPE_IMAGE_PNG, make_test_png(4, 4)),
            (CLIP_WIRE_TYPE_URI_CLIP, b"content://mirror.clipboard.image.provider/1".to_vec()),
            (CLIP_WIRE_TYPE_ACK, vec![1]),
            (CLIP_WIRE_TYPE_ACK, vec![0]),
            (CLIP_WIRE_TYPE_PING, Vec::new()),
        ];

        for (ty, payload) in cases {
            let encoded = ClipboardWireCodec::encode(ty, &payload).expect("encode");
            assert_eq!(encoded[0], ty);
            assert_eq!(
                u32::from_be_bytes([encoded[1], encoded[2], encoded[3], encoded[4]]) as usize,
                payload.len()
            );
            let (decoded, consumed) = ClipboardWireCodec::decode(&encoded).expect("decode");
            assert_eq!(consumed, encoded.len());
            assert_eq!(decoded.frame_type, ty);
            assert_eq!(decoded.payload, payload);

            let via_reader =
                ClipboardWireCodec::read_from(&mut Cursor::new(&encoded)).expect("read_from");
            assert_eq!(via_reader, decoded);

            let mut buf = Vec::new();
            ClipboardWireCodec::write_to(&mut buf, ty, &payload).expect("write_to");
            assert_eq!(buf, encoded);
        }

        // Invalid type and invalid lengths.
        assert_eq!(
            ClipboardWireCodec::encode(0, &[]),
            Err(ClipboardWireError::UnknownType(0))
        );
        assert_eq!(
            ClipboardWireCodec::encode(99, b"x"),
            Err(ClipboardWireError::UnknownType(99))
        );
        assert!(matches!(
            ClipboardWireCodec::encode(CLIP_WIRE_TYPE_TEXT, &[]),
            Err(ClipboardWireError::InvalidLength { frame_type: 1, length: 0 })
        ));
        assert!(matches!(
            ClipboardWireCodec::encode(CLIP_WIRE_TYPE_TEXT, &vec![b'a'; MAX_TEXT_BYTES + 1]),
            Err(ClipboardWireError::InvalidLength { frame_type: 1, .. })
        ));
        assert!(matches!(
            ClipboardWireCodec::encode(CLIP_WIRE_TYPE_URI_CLIP, &vec![b'u'; MAX_URI_BYTES + 1]),
            Err(ClipboardWireError::InvalidLength { frame_type: 3, .. })
        ));
        assert!(matches!(
            ClipboardWireCodec::encode(CLIP_WIRE_TYPE_ACK, &[]),
            Err(ClipboardWireError::InvalidLength { frame_type: 4, length: 0 })
        ));
        assert!(matches!(
            ClipboardWireCodec::encode(CLIP_WIRE_TYPE_ACK, &[1, 2]),
            Err(ClipboardWireError::InvalidLength { frame_type: 4, length: 2 })
        ));
        assert!(matches!(
            ClipboardWireCodec::encode(CLIP_WIRE_TYPE_PING, &[0]),
            Err(ClipboardWireError::InvalidLength { frame_type: 5, length: 1 })
        ));
        assert!(matches!(
            ClipboardWireCodec::encode(CLIP_WIRE_TYPE_IMAGE_PNG, b"not-a-png-at-all"),
            Err(ClipboardWireError::InvalidPngSignature)
        ));

        // Decode must reject bad PNG signature even with valid length prefix.
        let mut fake_png = vec![CLIP_WIRE_TYPE_IMAGE_PNG];
        fake_png.extend_from_slice(&(12u32).to_be_bytes());
        fake_png.extend_from_slice(b"FAKEPNG12345");
        assert_eq!(
            ClipboardWireCodec::decode(&fake_png),
            Err(ClipboardWireError::InvalidPngSignature)
        );

        // Truncated header & payload -> UnexpectedEof.
        assert_eq!(
            ClipboardWireCodec::decode(&[CLIP_WIRE_TYPE_TEXT, 0, 0]),
            Err(ClipboardWireError::UnexpectedEof)
        );
        assert_eq!(
            ClipboardWireCodec::decode(&[CLIP_WIRE_TYPE_TEXT, 0, 0, 0, 4, b'a']),
            Err(ClipboardWireError::UnexpectedEof)
        );
    }

    #[test]
    fn session_mock_tcp_server_handshake_text_image_ack_ping_and_echo_suppression() {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().expect("addr").port();
        let png = make_test_png(2, 2);
        let (done_tx, done_rx) = std::sync::mpsc::channel::<()>();

        let server = thread::spawn(move || {
            let (mut sock, _) = listener.accept().expect("accept");
            sock.set_read_timeout(Some(Duration::from_secs(3))).unwrap();

            // 1. Handshake PING -> echo PING.
            let hs = ClipboardWireCodec::read_from(&mut sock).expect("hs ping");
            assert_eq!(hs.frame_type, CLIP_WIRE_TYPE_PING);
            ClipboardWireCodec::write_to(&mut sock, CLIP_WIRE_TYPE_PING, &[]).expect("echo ping");

            // 2. Client sends TEXT -> server replies ACK(1), echoes same text (must be suppressed),
            //    then sends distinct TEXT and PNG!
            let t = ClipboardWireCodec::read_from(&mut sock).expect("client text");
            assert_eq!(t.frame_type, CLIP_WIRE_TYPE_TEXT);
            assert_eq!(t.text(), Some("from-host"));
            ClipboardWireCodec::write_to(&mut sock, CLIP_WIRE_TYPE_ACK, &[1]).expect("ack text");
            ClipboardWireCodec::write_to(&mut sock, CLIP_WIRE_TYPE_TEXT, b"from-host")
                .expect("echo text");
            ClipboardWireCodec::write_to(&mut sock, CLIP_WIRE_TYPE_TEXT, b"from-phone")
                .expect("phone text");

            // 3. Server sends a non-PNG image (JPEG magic inside TYPE_IMAGE_PNG) which must be
            //    discarded without killing the session, followed by a valid PNG and keepalive PING.
            let mut jpeg_frame = vec![CLIP_WIRE_TYPE_IMAGE_PNG];
            let jpeg_bytes = b"\xFF\xD8\xFF\xE0\x00\x10JFIF\x00\x01";
            jpeg_frame.extend_from_slice(&(jpeg_bytes.len() as u32).to_be_bytes());
            jpeg_frame.extend_from_slice(jpeg_bytes);
            sock.write_all(&jpeg_frame).expect("send jpeg");
            sock.flush().expect("flush jpeg");

            let phone_png = make_test_png(3, 3);
            ClipboardWireCodec::write_to(&mut sock, CLIP_WIRE_TYPE_IMAGE_PNG, &phone_png)
                .expect("phone png");

            // 4. Extra PING frame from client.
            let p2 = ClipboardWireCodec::read_from(&mut sock).expect("keepalive ping");
            assert_eq!(p2.frame_type, CLIP_WIRE_TYPE_PING);
            ClipboardWireCodec::write_to(&mut sock, CLIP_WIRE_TYPE_PING, &[]).expect("echo p2");
            let _ = done_rx.recv_timeout(Duration::from_secs(2));
        });

        let session =
            ClipboardAgentSession::connect_loopback(port, true, DEFAULT_ECHO_SUPPRESSION_MS)
                .expect("connect");
        assert!(session.status().active);

        session.send_text("from-host").expect("send text");
        // Outbound images are unsupported by ClipboardAgent.java and must fail closed.
        let img_err = session.send_image_png(&png).expect_err("outbound image must fail closed");
        assert!(img_err.contains("UploadProvider"), "unexpected err: {img_err}");
        session.send_ping().expect("send ping");

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut received = Vec::new();
        while Instant::now() < deadline {
            received.extend(session.poll_events(16));
            if received.len() >= 2 && session.status().ack_count >= 1 {
                break;
            }
            thread::sleep(Duration::from_millis(15));
        }

        let st = session.status();
        assert!(st.active, "non-PNG image frame must not terminate session");
        assert!(st.last_error.is_none(), "unexpected error: {:?}", st.last_error);
        let _ = done_tx.send(());
        assert_eq!(st.ack_count, 1);
        assert_eq!(st.last_ack_ok, Some(true));
        // Echoed "from-host" must be suppressed; only "from-phone" and the 3x3 PNG remain.
        assert_eq!(received.len(), 2, "got events: {received:?}");
        assert_eq!(received[0], ClipboardAgentEvent::Text("from-phone".to_string()));
        assert_eq!(received[1], ClipboardAgentEvent::ImagePng(make_test_png(3, 3)));

        session.stop();
        let st_stopped = session.status();
        assert!(!st_stopped.active);
        assert!(st_stopped.stopped);
        // Calling stop twice is idempotent and send after stop fails cleanly.
        session.stop();
        assert!(session.send_text("after-stop").is_err());
        server.join().expect("server join");
    }

    #[cfg(unix)]
    #[test]
    fn start_verifies_local_and_remote_jar_sha256_and_fails_closed() {
        use std::os::unix::fs::PermissionsExt;

        let dir = std::env::temp_dir().join(format!("amirror-clip-start-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("mkdir");
        let jar = dir.join("amirror-clipboard-agent.jar");
        let jar_bytes = b"PK\x03\x04fake-clipboard-agent-jar-bytes";
        std::fs::write(&jar, jar_bytes).expect("write jar");
        let real_sha = sha256_hex(jar_bytes);

        let fake_adb = dir.join("fake-adb");
        let log_file = dir.join("adb.log");
        let bad_remote_flag = dir.join("bad-remote");
        let script = format!(
            r#"#!/bin/sh
printf '%s\n' "$*" >> "{log}"
while [ "$1" = "-H" ] || [ "$1" = "-P" ]; do shift 2; done
if [ "$1" = "-s" ]; then shift 2; fi
if [ "$1" = "push" ]; then
  exit 0
fi
if [ "$1" = "shell" ] && [ "$2" = "sha256sum" ]; then
  if [ -f "{bad}" ]; then
    printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$3"
  else
    printf '%s  %s\n' "{sha}" "$3"
  fi
  exit 0
fi
if [ "$1" = "shell" ]; then
  sleep 2
  exit 0
fi
if [ "$1" = "forward" ] && [ "$2" = "--remove" ]; then
  exit 0
fi
if [ "$1" = "forward" ] && [ "$2" = "tcp:0" ]; then
  printf '1\n'
  exit 0
fi
exit 1
"#,
            log = log_file.display(),
            bad = bad_remote_flag.display(),
            sha = real_sha
        );
        std::fs::write(&fake_adb, script).expect("write fake adb");
        let mut perms = std::fs::metadata(&fake_adb).expect("stat").permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&fake_adb, perms).expect("chmod");

        let adb = Arc::new(AdbClient::new().expect("adb"));

        // 1. Local expected SHA mismatch fails closed before invoking adb push.
        let bad_local = ClipboardAgentSession::start(
            Arc::clone(&adb),
            ClipboardAgentConfig {
                serial: "SER123".to_string(),
                adb_path: fake_adb.clone(),
                adb_port: 5037,
                jar_path: jar.clone(),
                expected_jar_sha256: Some("f".repeat(64)),
                allow_images: false,
                suppression_ms: DEFAULT_ECHO_SUPPRESSION_MS,
            },
        );
        assert!(bad_local.is_err());
        assert!(!log_file.exists(), "local SHA mismatch must not invoke adb");

        // 2. Remote SHA mismatch after push fails closed before launching app_process.
        std::fs::write(&bad_remote_flag, b"1").expect("flag");
        let bad_remote = ClipboardAgentSession::start(
            Arc::clone(&adb),
            ClipboardAgentConfig {
                serial: "SER123".to_string(),
                adb_path: fake_adb.clone(),
                adb_port: 5037,
                jar_path: jar.clone(),
                expected_jar_sha256: Some(real_sha.clone()),
                allow_images: false,
                suppression_ms: DEFAULT_ECHO_SUPPRESSION_MS,
            },
        );
        assert!(bad_remote.is_err());
        let log_txt = std::fs::read_to_string(&log_file).expect("log");
        assert!(log_txt.contains("push "));
        assert!(log_txt.contains("sha256sum "));
        assert!(!log_txt.contains("app_process"));

        let _ = std::fs::remove_file(&bad_remote_flag);
        // 3. Valid SHA match launches app_process, forwards port, fails handshake on port 1,
        //    and tears down forward --remove cleanly.
        let _ = std::fs::remove_file(&log_file);
        let hs_err = ClipboardAgentSession::start(
            Arc::clone(&adb),
            ClipboardAgentConfig {
                serial: "SER123".to_string(),
                adb_path: fake_adb,
                adb_port: 5037,
                jar_path: jar,
                expected_jar_sha256: Some(real_sha),
                allow_images: true,
                suppression_ms: DEFAULT_ECHO_SUPPRESSION_MS,
            },
        );
        assert!(hs_err.is_err());
        let log_after = std::fs::read_to_string(&log_file).expect("log after");
        assert!(log_after.contains("app_process"));
        assert!(log_after.contains("images"));
        assert!(log_after.contains("forward tcp:0 localabstract:amirror_clip_"));
        assert!(log_after.contains("forward --remove tcp:1"));

        let _ = std::fs::remove_dir_all(&dir);
    }
}

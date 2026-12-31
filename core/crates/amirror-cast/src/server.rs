//! Real `rustls` TLS listener & managed session registry for Android Helper Cast.

use crate::tls::{random_token_32, to_lower_hex, CastTlsIdentity};
use crate::{
    build_pairing_url, control_allowed_for_mode, is_private_pairing_ipv4, is_valid_jpeg_frame,
    verify_token_constant_time, CastClipboardPacket, CastGesture, CastStatusPacket,
    CastVideoPacket, DEFAULT_PAIRING_TTL_SECS,
};
use amirror_proto::phase3::CAST_MAX_MEDIA_BYTES;
use serde::Serialize;
use std::collections::{BTreeMap, VecDeque};
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::{mpsc, watch};

const MAX_EVENTS_BUFFERED: usize = 64;
const MAX_EVENT_PAYLOAD_BYTES: usize = 32 * 1024 * 1024;
/// Allow `AMV\x01` (9 B) and `AMC\x01` (5 B) framing overhead above the 8 MiB media cap.
const MAX_WIRE_FRAME_BYTES: u64 = CAST_MAX_MEDIA_BYTES + 9;

fn ser_b64<S: serde::Serializer>(bytes: &[u8], ser: S) -> Result<S::Ok, S::Error> {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for c in bytes.chunks(3) {
        let n = ((c[0] as u32) << 16) | ((*c.get(1).unwrap_or(&0) as u32) << 8) | (*c.get(2).unwrap_or(&0) as u32);
        out.push(T[((n >> 18) & 63) as usize] as char);
        out.push(T[((n >> 12) & 63) as usize] as char);
        out.push(if c.len() > 1 { T[((n >> 6) & 63) as usize] as char } else { '=' });
        out.push(if c.len() > 2 { T[(n & 63) as usize] as char } else { '=' });
    }
    ser.serialize_str(&out)
}

#[derive(Clone, Debug, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CastServerEvent {
    Listening {
        pairing_url: String,
        port: u16,
        pin_hex: String,
    },
    Connected,
    Status {
        status: CastStatusPacket,
    },
    Clipboard {
        clip_kind: u8,
        payload_len: usize,
        text: Option<String>,
        #[serde(serialize_with = "ser_b64")]
        payload: Vec<u8>,
    },
    VideoFrame {
        flags: u8,
        width: u16,
        height: u16,
        payload_len: usize,
        is_config: bool,
        is_keyframe: bool,
        #[serde(serialize_with = "ser_b64")]
        payload: Vec<u8>,
    },
    JpegFrame {
        payload_len: usize,
        #[serde(serialize_with = "ser_b64")]
        payload: Vec<u8>,
    },
    Stopped {
        reason: String,
    },
}

impl CastServerEvent {
    fn payload_bytes(&self) -> usize {
        match self {
            Self::Clipboard { payload, .. }
            | Self::VideoFrame { payload, .. }
            | Self::JpegFrame { payload, .. } => payload.len(),
            _ => 0,
        }
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct CastListenerSnapshot {
    pub session_id: u64,
    pub listening: bool,
    pub connected: bool,
    pub stopped: bool,
    pub port: u16,
    pub advertise_ip: String,
    pub pin_hex: String,
    pub pairing_url: String,
    pub video_mode: String,
    pub controls_active: bool,
    pub screen_locked: bool,
    pub frame_count: u64,
    pub status: Option<CastStatusPacket>,
    pub stop_reason: Option<String>,
    pub events: Vec<CastServerEvent>,
}

/// Optional zero-copy media frame delivered directly to the host video callback
/// without base64 JSON serialization.
#[derive(Clone, Debug)]
pub enum CastMediaPacket {
    H264 {
        flags: u8,
        width: u16,
        height: u16,
        frame_seq: u64,
        payload: Vec<u8>,
    },
    Jpeg {
        frame_seq: u64,
        controls_active: bool,
        screen_locked: bool,
        payload: Vec<u8>,
    },
}

pub type CastMediaSink = Arc<dyn Fn(CastMediaPacket) + Send + Sync>;
pub type CastEventWakeup = Arc<dyn Fn() + Send + Sync>;

struct SessionShared {
    listening: bool,
    connected: bool,
    stopped: bool,
    port: u16,
    advertise_ip: String,
    pin_hex: String,
    pairing_url: String,
    is_jpeg_mode: bool,
    controls_active: bool,
    screen_locked: bool,
    frame_count: u64,
    status: Option<CastStatusPacket>,
    stop_reason: Option<String>,
    events: VecDeque<CastServerEvent>,
    queued_bytes: usize,
    outbound_tx: Option<mpsc::Sender<Vec<u8>>>,
    stream_frames_out_of_band: bool,
    media_sink: Option<CastMediaSink>,
    pending_h264_config: Option<CastMediaPacket>,
    pending_h264_gop: VecDeque<CastMediaPacket>,
    pending_h264_gop_bytes: usize,
    pending_latest_jpeg: Option<CastMediaPacket>,
    on_event: Option<CastEventWakeup>,
}

impl SessionShared {
    fn push_event(&mut self, ev: CastServerEvent) {
        let add = ev.payload_bytes();
        while !self.events.is_empty()
            && (self.events.len() >= MAX_EVENTS_BUFFERED
                || self.queued_bytes.saturating_add(add) > MAX_EVENT_PAYLOAD_BYTES)
        {
            if let Some(old) = self.events.pop_front() {
                self.queued_bytes = self.queued_bytes.saturating_sub(old.payload_bytes());
            }
        }
        self.queued_bytes = self.queued_bytes.saturating_add(add);
        self.events.push_back(ev);
    }
}

struct ManagedCastSession {
    _identity: Arc<CastTlsIdentity>,
    cancel: Arc<AtomicBool>,
    stop_tx: watch::Sender<bool>,
    media_order_mu: Arc<Mutex<()>>,
    shared: Arc<Mutex<SessionShared>>,
    task: Option<tokio::task::JoinHandle<()>>,
}

/// Process-local registry retaining real bound `rustls` listeners and identities.
pub struct CastSessionRegistry {
    next_id: AtomicU64,
    runtime: tokio::runtime::Runtime,
    sessions: Mutex<BTreeMap<u64, ManagedCastSession>>,
}

impl CastSessionRegistry {
    pub fn new() -> Result<Self, String> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("amirror-cast-tls")
            .enable_all()
            .build()
            .map_err(|e| format!("cast tokio runtime failed: {e}"))?;
        Ok(Self {
            next_id: AtomicU64::new(1),
            runtime,
            sessions: Mutex::new(BTreeMap::new()),
        })
    }

    /// Binds a real `rustls` TLS listener on `advertise_ip:port` (rejects loopback/public IPs).
    pub fn start_listener(
        &self,
        advertise_ip: Ipv4Addr,
        port: u16,
        ttl_secs: Option<u64>,
    ) -> Result<CastListenerSnapshot, String> {
        if !is_private_pairing_ipv4(advertise_ip) {
            return Err("bind/advertise IP must be a non-loopback private LAN IPv4 address".to_string());
        }
        self.start_listener_inner_with_secrets(
            advertise_ip,
            advertise_ip,
            port,
            ttl_secs,
            false,
            None,
            None,
        )
        .map(|(snap, _, _)| snap)
    }

    /// Binds a real `rustls` TLS listener with out-of-band media streaming (zero base64 JSON
    /// allocations on the frame hot path) and an event wakeup callback fired strictly outside locks.
    pub fn start_listener_with_hooks(
        &self,
        advertise_ip: Ipv4Addr,
        port: u16,
        ttl_secs: Option<u64>,
        media_sink: Option<CastMediaSink>,
        on_event: Option<CastEventWakeup>,
    ) -> Result<CastListenerSnapshot, String> {
        if !is_private_pairing_ipv4(advertise_ip) {
            return Err("bind/advertise IP must be a non-loopback private LAN IPv4 address".to_string());
        }
        self.start_listener_inner_with_secrets(
            advertise_ip,
            advertise_ip,
            port,
            ttl_secs,
            true,
            media_sink,
            on_event,
        )
        .map(|(snap, _, _)| snap)
    }

    #[cfg(test)]
    pub(crate) fn start_listener_for_loopback_test(
        &self,
        advertise_ip: Ipv4Addr,
        ttl_secs: Option<u64>,
    ) -> Result<(CastListenerSnapshot, Vec<u8>, [u8; 32]), String> {
        self.start_listener_inner_with_secrets(
            Ipv4Addr::LOCALHOST,
            advertise_ip,
            0,
            ttl_secs,
            false,
            None,
            None,
        )
    }

    #[cfg(test)]
    pub(crate) fn start_listener_for_loopback_test_with_hooks(
        &self,
        advertise_ip: Ipv4Addr,
        ttl_secs: Option<u64>,
        media_sink: Option<CastMediaSink>,
        on_event: Option<CastEventWakeup>,
    ) -> Result<(CastListenerSnapshot, Vec<u8>, [u8; 32]), String> {
        self.start_listener_inner_with_secrets(
            Ipv4Addr::LOCALHOST,
            advertise_ip,
            0,
            ttl_secs,
            true,
            media_sink,
            on_event,
        )
    }

    #[allow(clippy::too_many_arguments)]
    fn start_listener_inner_with_secrets(
        &self,
        bind_ip: Ipv4Addr,
        advertise_ip: Ipv4Addr,
        port: u16,
        ttl_secs: Option<u64>,
        stream_frames_out_of_band: bool,
        media_sink: Option<CastMediaSink>,
        on_event: Option<CastEventWakeup>,
    ) -> Result<(CastListenerSnapshot, Vec<u8>, [u8; 32]), String> {
        let identity = Arc::new(CastTlsIdentity::generate(advertise_ip)?);
        let token = random_token_32()?;
        let token_hex = to_lower_hex(&token);
        let listener = self
            .runtime
            .block_on(TcpListener::bind(SocketAddr::from((bind_ip, port))))
            .map_err(|e| format!("cast TLS bind failed on {bind_ip}:{port}: {e}"))?;
        let bound_port = listener
            .local_addr()
            .map_err(|e| format!("local_addr failed: {e}"))?
            .port();
        let pairing_url =
            build_pairing_url(advertise_ip, bound_port, &identity.fingerprint_hex, &token_hex)?;
        let cert_der = identity.cert_der.clone();
        let pin_hex = identity.fingerprint_hex.clone();
        let session_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let ttl = Duration::from_secs(ttl_secs.unwrap_or(DEFAULT_PAIRING_TTL_SECS).clamp(5, 600));
        let cancel = Arc::new(AtomicBool::new(false));
        let (stop_tx, stop_rx) = watch::channel(false);
        let shared = Arc::new(Mutex::new(SessionShared {
            listening: true,
            connected: false,
            stopped: false,
            port: bound_port,
            advertise_ip: advertise_ip.to_string(),
            pin_hex: pin_hex.clone(),
            pairing_url: pairing_url.clone(),
            is_jpeg_mode: false,
            controls_active: false,
            screen_locked: false,
            frame_count: 0,
            status: None,
            stop_reason: None,
            events: VecDeque::from([CastServerEvent::Listening {
                pairing_url: pairing_url.clone(),
                port: bound_port,
                pin_hex,
            }]),
            queued_bytes: 0,
            outbound_tx: None,
            stream_frames_out_of_band,
            media_sink,
            pending_h264_config: None,
            pending_h264_gop: VecDeque::new(),
            pending_h264_gop_bytes: 0,
            pending_latest_jpeg: None,
            on_event,
        }));

        let media_order_mu = Arc::new(Mutex::new(()));
        let acceptor = identity.tls_acceptor();
        let cancel_t = Arc::clone(&cancel);
        let shared_t = Arc::clone(&shared);
        let order_t = Arc::clone(&media_order_mu);
        let task = self.runtime.spawn(async move {
            run_cast_accept_loop(
                listener, acceptor, token, ttl, bind_ip, cancel_t, stop_rx, order_t, shared_t,
            )
            .await;
        });

        let snap = snapshot_from_shared(session_id, &shared, false);
        self.sessions
            .lock()
            .map_err(|_| "cast registry poisoned".to_string())?
            .insert(
                session_id,
                ManagedCastSession {
                    _identity: identity,
                    cancel,
                    stop_tx,
                    media_order_mu,
                    shared,
                    task: Some(task),
                },
            );
        Ok((snap, cert_der, token))
    }

    /// Installs or clears the zero-copy media sink and replays any pre-attach config/IDR/JPEG
    /// serialized by `media_order_mu` (strict lock order: `media_order_mu -> shared`, callbacks
    /// never hold `shared`) so live packets can never overtake buffered replay.
    pub fn attach_media_sink(
        &self,
        session_id: u64,
        sink: Option<CastMediaSink>,
    ) -> Result<(), String> {
        let (order_mu, shared) = self
            .sessions
            .lock()
            .map_err(|_| "cast registry poisoned".to_string())?
            .get(&session_id)
            .map(|s| (Arc::clone(&s.media_order_mu), Arc::clone(&s.shared)))
            .ok_or_else(|| "cast session not found".to_string())?;
        let _order_guard = order_mu
            .lock()
            .map_err(|_| "media order lock poisoned".to_string())?;
        let replay: Vec<CastMediaPacket> = {
            let mut g = shared.lock().map_err(|_| "state poisoned".to_string())?;
            g.stream_frames_out_of_band = true;
            g.media_sink = sink.clone();
            let mut out = Vec::with_capacity(2);
            if sink.is_some() {
                if g.is_jpeg_mode {
                    if let Some(mut jpeg) = g.pending_latest_jpeg.take() {
                        if let CastMediaPacket::Jpeg { controls_active, screen_locked, .. } = &mut jpeg {
                            *controls_active = g.controls_active;
                            *screen_locked = g.screen_locked;
                        }
                        out.push(jpeg);
                    }
                    g.pending_h264_config = None;
                    g.pending_h264_gop.clear();
                    g.pending_h264_gop_bytes = 0;
                } else {
                    if let Some(cfg) = g.pending_h264_config.take() {
                        out.push(cfg);
                    }
                    out.extend(g.pending_h264_gop.drain(..));
                    g.pending_h264_gop_bytes = 0;
                    g.pending_latest_jpeg = None;
                }
            }
            out
        };
        if let Some(cb) = sink {
            for pkt in replay {
                cb(pkt);
            }
        }
        Ok(())
    }

    pub fn listener_status(
        &self,
        session_id: u64,
        drain_events: bool,
    ) -> Result<CastListenerSnapshot, String> {
        let shared = self
            .sessions
            .lock()
            .map_err(|_| "cast registry poisoned".to_string())?
            .get(&session_id)
            .map(|s| Arc::clone(&s.shared))
            .ok_or_else(|| "cast session not found".to_string())?;
        Ok(snapshot_from_shared(session_id, &shared, drain_events))
    }

    pub fn send_gesture(
        &self,
        session_id: u64,
        gesture: CastGesture,
        x0: u32,
        y0: u32,
        x1: u32,
        y1: u32,
    ) -> Result<(), String> {
        let (tx, allowed) = self.control_target(session_id)?;
        if !allowed {
            return Err("remote controls rejected (requires JPEG-25fps, pinned TLS, HMAC ok, unlocked)".to_string());
        }
        let pkt = gesture.encode(x0, y0, x1, y1)?;
        tx.try_send(pkt)
            .map_err(|_| "cast outbound control queue full or closed".to_string())
    }

    pub fn send_clipboard_text(&self, session_id: u64, text: &str) -> Result<(), String> {
        let shared = self
            .sessions
            .lock()
            .map_err(|_| "cast registry poisoned".to_string())?
            .get(&session_id)
            .map(|s| Arc::clone(&s.shared))
            .ok_or_else(|| "cast session not found".to_string())?;
        let tx = {
            let g = shared.lock().map_err(|_| "state poisoned".to_string())?;
            if !g.connected {
                return Err("cast session is not connected".to_string());
            }
            g.outbound_tx
                .clone()
                .ok_or_else(|| "cast outbound channel unavailable".to_string())?
        };
        let pkt = CastClipboardPacket::encode_outgoing_text(text)?;
        tx.try_send(pkt)
            .map_err(|_| "cast outbound queue full or closed".to_string())
    }

    pub fn stop_listener(&self, session_id: u64) -> Result<bool, String> {
        let sess_opt = self
            .sessions
            .lock()
            .map_err(|_| "cast registry poisoned".to_string())?
            .remove(&session_id);
        let Some(mut sess) = sess_opt else {
            return Ok(false);
        };
        sess.cancel.store(true, Ordering::Release);
        let _ = sess.stop_tx.send(true);
        if let Ok(mut g) = sess.shared.lock() {
            g.listening = false;
            g.connected = false;
            g.stopped = true;
            g.outbound_tx = None;
            g.media_sink = None;
            g.pending_h264_config = None;
            g.pending_h264_gop.clear();
            g.pending_h264_gop_bytes = 0;
            g.pending_latest_jpeg = None;
            if g.stop_reason.is_none() {
                g.stop_reason = Some("stopped_by_host".to_string());
            }
            g.push_event(CastServerEvent::Stopped {
                reason: "stopped_by_host".to_string(),
            });
        }
        if let Some(task) = sess.task.take() {
            let _ = self
                .runtime
                .block_on(async move { tokio::time::timeout(Duration::from_secs(2), task).await });
        }
        Ok(true)
    }

    fn control_target(&self, session_id: u64) -> Result<(mpsc::Sender<Vec<u8>>, bool), String> {
        let shared = self
            .sessions
            .lock()
            .map_err(|_| "cast registry poisoned".to_string())?
            .get(&session_id)
            .map(|s| Arc::clone(&s.shared))
            .ok_or_else(|| "cast session not found".to_string())?;
        let g = shared.lock().map_err(|_| "state poisoned".to_string())?;
        let allowed = g.connected
            && control_allowed_for_mode(
                g.is_jpeg_mode,
                true,
                true,
                g.controls_active,
                g.screen_locked,
            );
        let tx = g
            .outbound_tx
            .clone()
            .ok_or_else(|| "cast session is not connected".to_string())?;
        Ok((tx, allowed))
    }
}

impl Drop for CastSessionRegistry {
    fn drop(&mut self) {
        let ids: Vec<u64> = self
            .sessions
            .lock()
            .map(|m| m.keys().copied().collect())
            .unwrap_or_default();
        for id in ids {
            let _ = self.stop_listener(id);
        }
    }
}

fn snapshot_from_shared(
    session_id: u64,
    shared: &Arc<Mutex<SessionShared>>,
    drain_events: bool,
) -> CastListenerSnapshot {
    let mut g = shared.lock().unwrap_or_else(|e| e.into_inner());
    let events = if drain_events {
        g.queued_bytes = 0;
        g.events.drain(..).collect()
    } else {
        g.events.iter().cloned().collect()
    };
    CastListenerSnapshot {
        session_id,
        listening: g.listening,
        connected: g.connected,
        stopped: g.stopped,
        port: g.port,
        advertise_ip: g.advertise_ip.clone(),
        pin_hex: g.pin_hex.clone(),
        pairing_url: g.pairing_url.clone(),
        video_mode: if g.is_jpeg_mode {
            "jpeg".to_string()
        } else if g.frame_count > 0 {
            "h264".to_string()
        } else {
            "pending".to_string()
        },
        controls_active: g.controls_active,
        screen_locked: g.screen_locked,
        frame_count: g.frame_count,
        status: g.status.clone(),
        stop_reason: g.stop_reason.clone(),
        events,
    }
}

fn finish_shared(shared: &Arc<Mutex<SessionShared>>, reason: &str) {
    let wakeup = if let Ok(mut g) = shared.lock() {
        g.listening = false;
        g.connected = false;
        g.stopped = true;
        g.outbound_tx = None;
        g.media_sink = None;
        g.pending_h264_config = None;
        g.pending_h264_gop.clear();
        g.pending_h264_gop_bytes = 0;
        g.pending_latest_jpeg = None;
        if g.stop_reason.is_none() {
            g.stop_reason = Some(reason.to_string());
        }
        g.push_event(CastServerEvent::Stopped {
            reason: reason.to_string(),
        });
        g.on_event.clone()
    } else {
        None
    };
    if let Some(cb) = wakeup {
        cb();
    }
}

fn dispatch_media_packet(
    media_order_mu: &Arc<Mutex<()>>,
    shared: &Arc<Mutex<SessionShared>>,
    pkt: CastMediaPacket,
) -> bool {
    let Ok(_order_guard) = media_order_mu.lock() else {
        return true;
    };
    enum Action {
        Forward(CastMediaSink),
        Deferred,
        LegacyQueue,
    }
    let action = match shared.lock() {
        Ok(mut g) => {
            if !g.stream_frames_out_of_band {
                Action::LegacyQueue
            } else if let Some(cb) = g.media_sink.clone() {
                Action::Forward(cb)
            } else {
                const MAX_PENDING_H264_GOP_FRAMES: usize = 120;
                const MAX_PENDING_H264_GOP_BYTES: usize = 8 * 1024 * 1024;
                match &pkt {
                    CastMediaPacket::H264 { flags, payload, .. } if (*flags & crate::AMV_FLAG_CONFIG) != 0 => {
                        g.pending_h264_config = Some(pkt.clone());
                        g.pending_h264_gop.clear();
                        g.pending_h264_gop_bytes = 0;
                        if (*flags & crate::AMV_FLAG_KEYFRAME) != 0 {
                            g.pending_h264_gop_bytes = payload.len();
                            g.pending_h264_gop.push_back(pkt.clone());
                        }
                    }
                    CastMediaPacket::H264 { flags, payload, .. } if (*flags & crate::AMV_FLAG_KEYFRAME) != 0 => {
                        g.pending_h264_gop.clear();
                        g.pending_h264_gop_bytes = payload.len();
                        g.pending_h264_gop.push_back(pkt.clone());
                    }
                    CastMediaPacket::H264 { payload, .. } => {
                        if !g.pending_h264_gop.is_empty() {
                            let next_bytes = g.pending_h264_gop_bytes.saturating_add(payload.len());
                            if g.pending_h264_gop.len() < MAX_PENDING_H264_GOP_FRAMES
                                && next_bytes <= MAX_PENDING_H264_GOP_BYTES
                            {
                                g.pending_h264_gop_bytes = next_bytes;
                                g.pending_h264_gop.push_back(pkt.clone());
                            } else {
                                g.pending_h264_gop.clear();
                                g.pending_h264_gop_bytes = 0;
                            }
                        }
                    }
                    CastMediaPacket::Jpeg { .. } => {
                        g.pending_h264_config = None;
                        g.pending_h264_gop.clear();
                        g.pending_h264_gop_bytes = 0;
                        g.pending_latest_jpeg = Some(pkt.clone());
                    }
                }
                Action::Deferred
            }
        }
        Err(_) => return true,
    };
    match action {
        Action::Forward(cb) => {
            cb(pkt);
            true
        }
        Action::Deferred => true,
        Action::LegacyQueue => false,
    }
}

async fn wait_for_stop(stop_rx: &mut watch::Receiver<bool>) {
    if *stop_rx.borrow() {
        return;
    }
    let _ = stop_rx.changed().await;
}

#[allow(clippy::too_many_arguments)]
async fn run_cast_accept_loop(
    listener: TcpListener,
    acceptor: tokio_rustls::TlsAcceptor,
    mut token: [u8; 32],
    ttl: Duration,
    bind_ip: Ipv4Addr,
    cancel: Arc<AtomicBool>,
    mut stop_rx: watch::Receiver<bool>,
    media_order_mu: Arc<Mutex<()>>,
    shared: Arc<Mutex<SessionShared>>,
) {
    let deadline = Instant::now() + ttl;
    let mut accepted = None;

    while !cancel.load(Ordering::Acquire) && !*stop_rx.borrow() {
        let now = Instant::now();
        if now >= deadline {
            token.fill(0);
            finish_shared(&shared, "pairing_expired");
            return;
        }
        let remain = deadline - now;
        tokio::select! {
            _ = wait_for_stop(&mut stop_rx) => {
                token.fill(0);
                finish_shared(&shared, "stopped_by_host");
                return;
            }
            _ = tokio::time::sleep(remain) => {
                token.fill(0);
                finish_shared(&shared, "pairing_expired");
                return;
            }
            res = listener.accept() => {
                let Ok((tcp, peer)) = res else {
                    token.fill(0);
                    finish_shared(&shared, "accept_failed");
                    return;
                };
                if bind_ip != Ipv4Addr::LOCALHOST {
                    let allowed_peer = match peer.ip() {
                        std::net::IpAddr::V4(v4) => is_private_pairing_ipv4(v4),
                        std::net::IpAddr::V6(_) => false,
                    };
                    if !allowed_peer {
                        drop(tcp);
                        continue;
                    }
                }
                let _ = tcp.set_nodelay(true);
                let hs_budget = deadline.saturating_duration_since(Instant::now()).min(Duration::from_secs(8));
                if hs_budget.is_zero() {
                    drop(tcp);
                    continue;
                }
                let mut tls_stream = tokio::select! {
                    _ = wait_for_stop(&mut stop_rx) => {
                        token.fill(0);
                        finish_shared(&shared, "stopped_by_host");
                        return;
                    }
                    hs = tokio::time::timeout(hs_budget, acceptor.accept(tcp)) => match hs {
                        Ok(Ok(s)) => s,
                        _ => {
                            tokio::time::sleep(Duration::from_millis(25)).await;
                            continue;
                        }
                    }
                };
                let tok_budget = deadline.saturating_duration_since(Instant::now()).min(Duration::from_secs(8));
                if tok_budget.is_zero() {
                    let _ = tls_stream.shutdown().await;
                    token.fill(0);
                    finish_shared(&shared, "pairing_expired");
                    return;
                }
                let mut recv_tok = [0u8; 32];
                let got_tok = tokio::select! {
                    _ = wait_for_stop(&mut stop_rx) => {
                        let _ = tls_stream.shutdown().await;
                        token.fill(0);
                        finish_shared(&shared, "stopped_by_host");
                        return;
                    }
                    r = tokio::time::timeout(tok_budget, tls_stream.read_exact(&mut recv_tok)) => matches!(r, Ok(Ok(_))),
                };
                if !got_tok {
                    let _ = tls_stream.shutdown().await;
                    continue;
                }
                // Re-check pairing deadline and cancellation strictly before accepting token.
                if cancel.load(Ordering::Acquire) || *stop_rx.borrow() {
                    let _ = tls_stream.shutdown().await;
                    token.fill(0);
                    finish_shared(&shared, "stopped_by_host");
                    return;
                }
                if Instant::now() >= deadline {
                    let _ = tls_stream.write_all(&[0u8]).await;
                    let _ = tls_stream.shutdown().await;
                    token.fill(0);
                    finish_shared(&shared, "pairing_expired");
                    return;
                }
                if !verify_token_constant_time(&recv_tok, &token) {
                    let _ = tls_stream.write_all(&[0u8]).await;
                    let _ = tls_stream.shutdown().await;
                    tokio::time::sleep(Duration::from_millis(25)).await;
                    continue;
                }
                if tls_stream.write_all(&[1u8]).await.is_err()
                    || tls_stream.flush().await.is_err()
                {
                    let _ = tls_stream.shutdown().await;
                    continue;
                }
                accepted = Some(tls_stream);
                break;
            }
        }
    }

    token.fill(0);
    drop(listener);
    let Some(tls_stream) = accepted else {
        finish_shared(&shared, "stopped_by_host");
        return;
    };

    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(16);
    let connected_wakeup = if let Ok(mut g) = shared.lock() {
        g.listening = false;
        g.connected = true;
        g.outbound_tx = Some(tx);
        g.push_event(CastServerEvent::Connected);
        g.on_event.clone()
    } else {
        None
    };
    if let Some(cb) = connected_wakeup {
        cb();
    }

    let (mut reader, mut writer) = tokio::io::split(tls_stream);
    let writer_cancel = Arc::clone(&cancel);
    let writer_task = tokio::spawn(async move {
        while !writer_cancel.load(Ordering::Acquire) {
            let Some(pkt) = rx.recv().await else {
                break;
            };
            if writer.write_all(&pkt).await.is_err() || writer.flush().await.is_err() {
                break;
            }
        }
        let _ = writer.shutdown().await;
    });

    let mut hdr = [0u8; 4];
    let reason;
    loop {
        tokio::select! {
            _ = wait_for_stop(&mut stop_rx) => {
                reason = "stopped_by_host";
                break;
            }
            res = tokio::time::timeout(Duration::from_secs(25), reader.read_exact(&mut hdr)) => {
                match res {
                    Ok(Ok(_)) => {}
                    Ok(Err(_)) => { reason = "disconnected"; break; }
                    Err(_) => { reason = "screen_timeout"; break; }
                }
            }
        }
        let len = u32::from_be_bytes(hdr) as usize;
        if len == 0 || len as u64 > MAX_WIRE_FRAME_BYTES {
            reason = "invalid_frame_length";
            break;
        }
        let mut body = vec![0u8; len];
        let body_ok = tokio::select! {
            _ = wait_for_stop(&mut stop_rx) => {
                reason = "stopped_by_host";
                break;
            }
            res = tokio::time::timeout(Duration::from_secs(25), reader.read_exact(&mut body)) => res,
        };
        match body_ok {
            Ok(Ok(_)) => {}
            Ok(Err(_)) => { reason = "disconnected"; break; }
            Err(_) => { reason = "screen_timeout"; break; }
        }
        let prior_locked = shared.lock().map(|g| g.screen_locked).unwrap_or(false);
        if let Ok(status) = CastStatusPacket::decode_with_prior(&body, prior_locked) {
            let wakeup = if let Ok(mut g) = shared.lock() {
                g.controls_active = status.controls_active;
                g.screen_locked = status.screen_locked;
                if status.video_codec.as_deref() == Some("jpeg") {
                    g.is_jpeg_mode = true;
                } else if status.video_codec.as_deref() == Some("h264") {
                    g.is_jpeg_mode = false;
                }
                g.status = Some(status.clone());
                g.push_event(CastServerEvent::Status { status });
                g.on_event.clone()
            } else {
                None
            };
            if let Some(cb) = wakeup {
                cb();
            }
            continue;
        }
        if let Ok(clip) = CastClipboardPacket::decode(&body) {
            let text = if clip.kind == crate::AMC_KIND_TEXT {
                std::str::from_utf8(&clip.payload).ok().map(str::to_owned)
            } else {
                None
            };
            let payload_len = clip.payload.len();
            let wakeup = if let Ok(mut g) = shared.lock() {
                g.push_event(CastServerEvent::Clipboard {
                    clip_kind: clip.kind,
                    payload_len,
                    text,
                    payload: clip.payload,
                });
                g.on_event.clone()
            } else {
                None
            };
            if let Some(cb) = wakeup {
                cb();
            }
            continue;
        }
        if let Ok(vid) = CastVideoPacket::decode(&body) {
            let (frame_seq, oob) = if let Ok(mut g) = shared.lock() {
                g.is_jpeg_mode = false;
                g.frame_count = g.frame_count.saturating_add(1);
                (g.frame_count, g.stream_frames_out_of_band)
            } else {
                (0, false)
            };
            if oob {
                let _ = dispatch_media_packet(
                    &media_order_mu,
                    &shared,
                    CastMediaPacket::H264 {
                        flags: vid.flags,
                        width: vid.width,
                        height: vid.height,
                        frame_seq,
                        payload: vid.annex_b,
                    },
                );
            } else {
                let payload_len = vid.annex_b.len();
                let is_config = vid.is_config();
                let is_keyframe = vid.is_keyframe();
                if let Ok(mut g) = shared.lock() {
                    g.push_event(CastServerEvent::VideoFrame {
                        flags: vid.flags,
                        width: vid.width,
                        height: vid.height,
                        payload_len,
                        is_config,
                        is_keyframe,
                        payload: vid.annex_b,
                    });
                }
            }
            continue;
        }
        if is_valid_jpeg_frame(&body) {
            let (frame_seq, controls_active, screen_locked, oob) = if let Ok(mut g) = shared.lock() {
                g.is_jpeg_mode = true;
                g.frame_count = g.frame_count.saturating_add(1);
                (
                    g.frame_count,
                    g.controls_active,
                    g.screen_locked,
                    g.stream_frames_out_of_band,
                )
            } else {
                (0, false, true, false)
            };
            if oob {
                let _ = dispatch_media_packet(
                    &media_order_mu,
                    &shared,
                    CastMediaPacket::Jpeg {
                        frame_seq,
                        controls_active,
                        screen_locked,
                        payload: body,
                    },
                );
            } else {
                let payload_len = body.len();
                if let Ok(mut g) = shared.lock() {
                    g.push_event(CastServerEvent::JpegFrame {
                        payload_len,
                        payload: body,
                    });
                }
            }
            continue;
        }
        reason = "invalid_frame";
        break;
    }

    writer_task.abort();
    finish_shared(&shared, reason);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{parse_pairing_url, AMV_FLAG_CONFIG, AMV_FLAG_KEYFRAME};
    use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
    use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
    use rustls::{DigitallySignedStruct, SignatureScheme};
    use sha2::{Digest, Sha256};

    #[derive(Debug)]
    struct PinVerifier {
        expected_pin_hex: String,
    }

    impl ServerCertVerifier for PinVerifier {
        fn verify_server_cert(
            &self,
            end_entity: &CertificateDer<'_>,
            _intermediates: &[CertificateDer<'_>],
            _server_name: &ServerName<'_>,
            _ocsp_response: &[u8],
            _now: UnixTime,
        ) -> Result<ServerCertVerified, rustls::Error> {
            let actual = to_lower_hex(&Sha256::digest(end_entity.as_ref()));
            if actual == self.expected_pin_hex {
                Ok(ServerCertVerified::assertion())
            } else {
                Err(rustls::Error::General("pin mismatch".into()))
            }
        }
        fn verify_tls12_signature(
            &self,
            m: &[u8],
            c: &CertificateDer<'_>,
            d: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            #[allow(deprecated)]
            let algs = &rustls::crypto::ring::default_provider().signature_verification_algorithms;
            rustls::crypto::verify_tls12_signature(m, c, d, algs)
        }
        fn verify_tls13_signature(
            &self,
            m: &[u8],
            c: &CertificateDer<'_>,
            d: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            #[allow(deprecated)]
            let algs = &rustls::crypto::ring::default_provider().signature_verification_algorithms;
            rustls::crypto::verify_tls13_signature(m, c, d, algs)
        }
        fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
            #[allow(deprecated)]
            let algs = &rustls::crypto::ring::default_provider().signature_verification_algorithms;
            algs.supported_schemes()
        }
    }

    #[test]
    fn real_loopback_tls_listener_authenticates_and_exchanges_ams_amc_amv() {
        let reg = CastSessionRegistry::new().expect("registry");
        // Reject loopback in public API.
        assert!(reg.start_listener(Ipv4Addr::LOCALHOST, 0, Some(30)).is_err());

        let advertise_ip = Ipv4Addr::new(192, 168, 1, 42);
        let (snap, _cert_der, token) = reg
            .start_listener_for_loopback_test(advertise_ip, Some(30))
            .expect("bind loopback test listener");
        let parsed = parse_pairing_url(&snap.pairing_url).expect("exact Pairing.java URL");
        assert_eq!(parsed.host, advertise_ip);
        assert_eq!(parsed.port, snap.port);
        assert_eq!(parsed.token_bytes, token);

        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            #[allow(deprecated)]
            let client_cfg = rustls::ClientConfig::builder_with_protocol_versions(&[
                &rustls::version::TLS13,
                &rustls::version::TLS12,
            ])
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinVerifier {
                expected_pin_hex: parsed.pin_hex.clone(),
            }))
            .with_no_client_auth();
            let connector = tokio_rustls::TlsConnector::from(Arc::new(client_cfg));
            let tcp = tokio::net::TcpStream::connect((Ipv4Addr::LOCALHOST, snap.port))
                .await
                .expect("tcp connect");
            let server_name = ServerName::try_from(advertise_ip.to_string()).unwrap();
            let mut tls = connector.connect(server_name, tcp).await.expect("TLS handshake");

            // Send 32-byte pairing token -> expect 1-byte ack `1`.
            tls.write_all(&parsed.token_bytes).await.unwrap();
            tls.flush().await.unwrap();
            let mut ack = [0u8; 1];
            tls.read_exact(&mut ack).await.unwrap();
            assert_eq!(ack, [1u8]);

            // Helper sends AMS status, AMC clipboard text, and AMV H.264 frame.
            let ams = CastStatusPacket {
                controls_active: false,
                blocked_reason: "view_only".to_string(),
                device_id: "pixel-10a".to_string(),
                device_name: "Pixel 10a".to_string(),
                frame_seq: 1,
                screen_locked: false,
                video_codec: Some("h264".to_string()),
            }
            .encode()
            .unwrap();
            let amc = CastClipboardPacket::for_text("hello-from-helper", false)
                .unwrap()
                .encode();
            let amc_png_bytes = vec![0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4];
            let amc_png = CastClipboardPacket {
                kind: crate::AMC_KIND_IMAGE_PNG,
                payload: amc_png_bytes.clone(),
            }
            .encode();
            let annex_b = vec![0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1F];
            let amv = CastVideoPacket {
                flags: AMV_FLAG_CONFIG | AMV_FLAG_KEYFRAME,
                width: 1080,
                height: 2400,
                annex_b: annex_b.clone(),
            }
            .encode()
            .unwrap();
            let jpeg = vec![0xFF, 0xD8, 0xFF, 0xE0, 0, 2, 0x11, 0x22, 0x33, 0x44, 0xFF, 0xD9];
            for pkt in [&ams, &amc, &amc_png, &amv] {
                tls.write_all(&(pkt.len() as u32).to_be_bytes()).await.unwrap();
                tls.write_all(pkt).await.unwrap();
            }
            tls.flush().await.unwrap();

            tokio::time::sleep(Duration::from_millis(80)).await;
            let st = reg.listener_status(snap.session_id, false).unwrap();
            assert!(st.connected);
            assert_eq!(st.video_mode, "h264");
            assert_eq!(st.frame_count, 1);
            assert!(st.events.iter().any(|e| matches!(e, CastServerEvent::Status { .. })));
            assert!(st.events.iter().any(|e| matches!(
                e,
                CastServerEvent::Clipboard { clip_kind: 1, text: Some(t), payload, .. }
                    if t == "hello-from-helper" && payload == b"hello-from-helper"
            )));
            assert!(st.events.iter().any(|e| matches!(
                e,
                CastServerEvent::Clipboard { clip_kind: 2, text: None, payload, .. }
                    if payload == &amc_png_bytes
            )));
            assert!(st.events.iter().any(|e| matches!(
                e,
                CastServerEvent::VideoFrame { width: 1080, height: 2400, is_keyframe: true, payload, .. }
                    if payload == &annex_b
            )));

            // H.264 view-only MUST reject gestures.
            assert!(reg.send_gesture(snap.session_id, CastGesture::Tap, 500, 500, 500, 500).is_err());

            // JPEG control frame payload bytes are retained and drained.
            tls.write_all(&(jpeg.len() as u32).to_be_bytes()).await.unwrap();
            tls.write_all(&jpeg).await.unwrap();
            tls.flush().await.unwrap();
            tokio::time::sleep(Duration::from_millis(60)).await;
            let drained = reg.listener_status(snap.session_id, true).unwrap();
            assert!(drained.events.iter().any(|e| matches!(
                e,
                CastServerEvent::JpegFrame { payload_len: 12, payload } if payload == &jpeg
            )));
            assert!(reg.listener_status(snap.session_id, false).unwrap().events.is_empty());

            // Server sends outgoing clipboard text (action=6) -> client reads exact packet.
            reg.send_clipboard_text(snap.session_id, "mac-clip").unwrap();
            let mut out_hdr = [0u8; 5];
            tls.read_exact(&mut out_hdr).await.unwrap();
            assert_eq!(out_hdr[0], 6);
            let out_len = u32::from_be_bytes(out_hdr[1..5].try_into().unwrap()) as usize;
            let mut out_body = vec![0u8; out_len];
            tls.read_exact(&mut out_body).await.unwrap();
            assert_eq!(out_body, b"mac-clip");
        });

        assert!(reg.stop_listener(snap.session_id).unwrap());
        assert!(reg.listener_status(snap.session_id, false).is_err());
    }

    #[test]
    fn expired_pairing_deadline_rejects_late_token() {
        let reg = CastSessionRegistry::new().expect("registry");
        let advertise_ip = Ipv4Addr::new(192, 168, 1, 42);
        // Directly spawn with 150ms TTL via internal helper to verify token expiry check.
        let identity = Arc::new(CastTlsIdentity::generate(advertise_ip).unwrap());
        let token = random_token_32().unwrap();
        let listener = reg
            .runtime
            .block_on(TcpListener::bind(SocketAddr::from((Ipv4Addr::LOCALHOST, 0))))
            .unwrap();
        let port = listener.local_addr().unwrap().port();
        let (stop_tx, stop_rx) = watch::channel(false);
        let cancel = Arc::new(AtomicBool::new(false));
        let shared = Arc::new(Mutex::new(SessionShared {
            listening: true,
            connected: false,
            stopped: false,
            port,
            advertise_ip: advertise_ip.to_string(),
            pin_hex: identity.fingerprint_hex.clone(),
            pairing_url: String::new(),
            is_jpeg_mode: false,
            controls_active: false,
            screen_locked: false,
            frame_count: 0,
            status: None,
            stop_reason: None,
            events: VecDeque::new(),
            queued_bytes: 0,
            outbound_tx: None,
            stream_frames_out_of_band: false,
            media_sink: None,
            pending_h264_config: None,
            pending_h264_gop: VecDeque::new(),
            pending_h264_gop_bytes: 0,
            pending_latest_jpeg: None,
            on_event: None,
        }));
        let media_order_mu = Arc::new(Mutex::new(()));
        let task = reg.runtime.spawn(run_cast_accept_loop(
            listener,
            identity.tls_acceptor(),
            token,
            Duration::from_millis(200),
            Ipv4Addr::LOCALHOST,
            Arc::clone(&cancel),
            stop_rx,
            media_order_mu,
            Arc::clone(&shared),
        ));
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            #[allow(deprecated)]
            let client_cfg = rustls::ClientConfig::builder_with_protocol_versions(&[
                &rustls::version::TLS13,
                &rustls::version::TLS12,
            ])
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinVerifier {
                expected_pin_hex: identity.fingerprint_hex.clone(),
            }))
            .with_no_client_auth();
            let connector = tokio_rustls::TlsConnector::from(Arc::new(client_cfg));
            let tcp = tokio::net::TcpStream::connect((Ipv4Addr::LOCALHOST, port))
                .await
                .unwrap();
            let mut tls = connector
                .connect(ServerName::try_from(advertise_ip.to_string()).unwrap(), tcp)
                .await
                .unwrap();
            tokio::time::sleep(Duration::from_millis(260)).await;
            let _ = tls.write_all(&token).await;
            let mut ack = [9u8; 1];
            let got = tls.read(&mut ack).await.unwrap_or(0);
            assert!(got == 0 || ack[0] != 1, "expired token MUST be rejected");
        });
        let _ = reg.runtime.block_on(task);
        let _ = stop_tx.send(true);
        assert_eq!(shared.lock().unwrap().stop_reason.as_deref(), Some("pairing_expired"));
    }

    #[test]
    fn out_of_band_media_sink_omits_frames_from_events_and_replays_preattach() {
        use std::sync::atomic::AtomicUsize;
        let reg = CastSessionRegistry::new().expect("registry");
        let advertise_ip = Ipv4Addr::new(192, 168, 1, 42);
        let wakeups = Arc::new(AtomicUsize::new(0));
        let w_cb = Arc::clone(&wakeups);
        let (snap, _cert_der, _token) = reg
            .start_listener_for_loopback_test_with_hooks(
                advertise_ip,
                Some(30),
                None,
                Some(Arc::new(move || {
                    w_cb.fetch_add(1, Ordering::Relaxed);
                })),
            )
            .expect("bind");
        let parsed = parse_pairing_url(&snap.pairing_url).unwrap();
        let received = Arc::new(Mutex::new(Vec::<CastMediaPacket>::new()));
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            #[allow(deprecated)]
            let client_cfg = rustls::ClientConfig::builder_with_protocol_versions(&[
                &rustls::version::TLS13,
                &rustls::version::TLS12,
            ])
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinVerifier {
                expected_pin_hex: parsed.pin_hex.clone(),
            }))
            .with_no_client_auth();
            let connector = tokio_rustls::TlsConnector::from(Arc::new(client_cfg));
            let tcp = tokio::net::TcpStream::connect((Ipv4Addr::LOCALHOST, snap.port))
                .await
                .unwrap();
            let mut tls = connector
                .connect(ServerName::try_from(advertise_ip.to_string()).unwrap(), tcp)
                .await
                .unwrap();
            tls.write_all(&parsed.token_bytes).await.unwrap();
            tls.flush().await.unwrap();
            let mut ack = [0u8; 1];
            tls.read_exact(&mut ack).await.unwrap();
            assert_eq!(ack, [1u8]);

            let ams = CastStatusPacket {
                controls_active: true,
                blocked_reason: String::new(),
                device_id: "pixel-oob".to_string(),
                device_name: "Pixel OOB".to_string(),
                frame_seq: 1,
                screen_locked: false,
                video_codec: Some("jpeg".to_string()),
            }
            .encode()
            .unwrap();
            let jpeg = vec![0xFF, 0xD8, 0xFF, 0xE0, 0, 2, 0x11, 0x22, 0x33, 0x44, 0xFF, 0xD9];
            for pkt in [&ams, &jpeg] {
                tls.write_all(&(pkt.len() as u32).to_be_bytes()).await.unwrap();
                tls.write_all(pkt).await.unwrap();
            }
            tls.flush().await.unwrap();
            tokio::time::sleep(Duration::from_millis(80)).await;

            // Events contain NO JpegFrame or VideoFrame base64 JSON payload.
            let st = reg.listener_status(snap.session_id, true).unwrap();
            assert_eq!(st.frame_count, 1);
            assert!(
                !st.events.iter().any(|e| matches!(
                    e,
                    CastServerEvent::JpegFrame { .. } | CastServerEvent::VideoFrame { .. }
                )),
                "frames must NEVER enter JSON events when out-of-band media stream is enabled"
            );
            assert!(wakeups.load(Ordering::Relaxed) >= 2);

            // Attaching sink replays the pre-attach JPEG with live control flags.
            let r_cb = Arc::clone(&received);
            reg.attach_media_sink(
                snap.session_id,
                Some(Arc::new(move |pkt| {
                    r_cb.lock().unwrap().push(pkt);
                })),
            )
            .unwrap();
            let got = received.lock().unwrap();
            assert_eq!(got.len(), 1);
            assert!(matches!(
                &got[0],
                CastMediaPacket::Jpeg { controls_active: true, screen_locked: false, payload, .. }
                    if payload == &jpeg
            ));
        });
        assert!(reg.stop_listener(snap.session_id).unwrap());
    }

    #[test]
    fn h264_preattach_preserves_config_and_idr_and_serializes_live_after_replay() {
        let reg = Arc::new(CastSessionRegistry::new().expect("registry"));
        let (snap, _, _) = reg
            .start_listener_for_loopback_test_with_hooks(Ipv4Addr::new(192, 168, 1, 42), Some(30), None, None)
            .expect("bind");
        let (order_mu, shared) = {
            let m = reg.sessions.lock().unwrap();
            let s = m.get(&snap.session_id).unwrap();
            (Arc::clone(&s.media_order_mu), Arc::clone(&s.shared))
        };
        shared.lock().unwrap().stream_frames_out_of_band = true;

        let cfg = CastMediaPacket::H264 { flags: crate::AMV_FLAG_CONFIG, width: 1080, height: 2400, frame_seq: 1, payload: vec![0, 0, 0, 1, 0x67] };
        let idr = CastMediaPacket::H264 { flags: crate::AMV_FLAG_KEYFRAME, width: 1080, height: 2400, frame_seq: 2, payload: vec![0, 0, 0, 1, 0x65] };
        let pfr = CastMediaPacket::H264 { flags: 0, width: 1080, height: 2400, frame_seq: 3, payload: vec![0, 0, 0, 1, 0x41] };
        let live = CastMediaPacket::H264 { flags: 0, width: 1080, height: 2400, frame_seq: 4, payload: vec![0, 0, 0, 1, 0x41, 1] };
        assert!(dispatch_media_packet(&order_mu, &shared, cfg));
        assert!(dispatch_media_packet(&order_mu, &shared, idr));
        assert!(dispatch_media_packet(&order_mu, &shared, pfr));

        let delivered = Arc::new(Mutex::new(Vec::<u64>::new()));
        let (in_cb_tx, in_cb_rx) = std::sync::mpsc::channel();
        let (release_tx, release_rx) = std::sync::mpsc::channel::<()>();
        let gate = Arc::new(Mutex::new(Some((in_cb_tx, release_rx))));
        let d1 = Arc::clone(&delivered);
        let g1 = Arc::clone(&gate);
        let reg_attach = Arc::clone(&reg);
        let sid = snap.session_id;
        let attach_thread = std::thread::spawn(move || {
            let sink: CastMediaSink = Arc::new(move |pkt| {
                let seq = match pkt {
                    CastMediaPacket::H264 { frame_seq, .. }
                    | CastMediaPacket::Jpeg { frame_seq, .. } => frame_seq,
                };
                if seq == 1 {
                    if let Some((tx, rx)) = g1.lock().unwrap().take() {
                        let _ = tx.send(());
                        let _ = rx.recv();
                    }
                }
                d1.lock().unwrap().push(seq);
            });
            reg_attach.attach_media_sink(sid, Some(sink)).unwrap();
        });
        in_cb_rx.recv().unwrap();
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let live_thread = std::thread::spawn(move || {
            dispatch_media_packet(&order_mu, &shared, live);
            let _ = done_tx.send(());
        });
        assert!(done_rx.recv_timeout(Duration::from_millis(40)).is_err(), "live packet must block behind replay lock");
        let _ = release_tx.send(());
        attach_thread.join().unwrap();
        live_thread.join().unwrap();
        assert_eq!(*delivered.lock().unwrap(), vec![1, 2, 3, 4]);
        assert!(reg.stop_listener(snap.session_id).unwrap());

        // Replacement config-only packet must clear obsolete keyframe/deltas from prior encoder instance.
        let (snap2, _, _) = reg
            .start_listener_for_loopback_test_with_hooks(Ipv4Addr::new(192, 168, 1, 42), Some(30), None, None)
            .expect("bind2");
        let (o2, s2) = {
            let m = reg.sessions.lock().unwrap();
            let s = m.get(&snap2.session_id).unwrap();
            (Arc::clone(&s.media_order_mu), Arc::clone(&s.shared))
        };
        s2.lock().unwrap().stream_frames_out_of_band = true;
        assert!(dispatch_media_packet(&o2, &s2, CastMediaPacket::H264 { flags: crate::AMV_FLAG_CONFIG, width: 1080, height: 2400, frame_seq: 10, payload: vec![1] }));
        assert!(dispatch_media_packet(&o2, &s2, CastMediaPacket::H264 { flags: crate::AMV_FLAG_KEYFRAME, width: 1080, height: 2400, frame_seq: 11, payload: vec![2] }));
        assert!(dispatch_media_packet(&o2, &s2, CastMediaPacket::H264 { flags: crate::AMV_FLAG_CONFIG, width: 2400, height: 1080, frame_seq: 12, payload: vec![3] }));
        let got2 = Arc::new(Mutex::new(Vec::<u64>::new()));
        let g2 = Arc::clone(&got2);
        reg.attach_media_sink(snap2.session_id, Some(Arc::new(move |pkt| {
            if let CastMediaPacket::H264 { frame_seq, .. } = pkt { g2.lock().unwrap().push(frame_seq); }
        }))).unwrap();
        assert_eq!(*got2.lock().unwrap(), vec![12]);
        assert!(reg.stop_listener(snap2.session_id).unwrap());

        // Buffered JPEG replay must stamp live controls_active/screen_locked rather than stale capture-time flags.
        let (snap3, _, _) = reg
            .start_listener_for_loopback_test_with_hooks(Ipv4Addr::new(192, 168, 1, 42), Some(30), None, None)
            .expect("bind3");
        let (o3, s3) = {
            let m = reg.sessions.lock().unwrap();
            let s = m.get(&snap3.session_id).unwrap();
            (Arc::clone(&s.media_order_mu), Arc::clone(&s.shared))
        };
        {
            let mut g = s3.lock().unwrap();
            g.stream_frames_out_of_band = true;
            g.is_jpeg_mode = true;
            g.controls_active = true;
        }
        assert!(dispatch_media_packet(&o3, &s3, CastMediaPacket::Jpeg { frame_seq: 20, controls_active: true, screen_locked: false, payload: vec![0xFF, 0xD8, 0xFF, 0xD9] }));
        s3.lock().unwrap().controls_active = false;
        let got3 = Arc::new(Mutex::new(Vec::<bool>::new()));
        let g3 = Arc::clone(&got3);
        reg.attach_media_sink(snap3.session_id, Some(Arc::new(move |pkt| {
            if let CastMediaPacket::Jpeg { controls_active, .. } = pkt { g3.lock().unwrap().push(controls_active); }
        }))).unwrap();
        assert_eq!(*got3.lock().unwrap(), vec![false]);
        assert!(reg.stop_listener(snap3.session_id).unwrap());
    }
}

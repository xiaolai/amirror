//! Off-UI-thread live mirroring session controller coordinating `libamirror_core.so`,
//! FFmpeg 9 video decoding, PipeWire audio playback, and latest-frame coalescing onto GTK.

use crate::core_ffi::{
    pipewire_audio_start, pipewire_audio_stop, AmirrorVideoPacket, CoreKernel,
    AMIRROR_CODEC_HEVC, AMIRROR_STATUS_AUDIO_UNSUPPORTED, AMIRROR_STATUS_CLIPBOARD,
    AMIRROR_STATUS_CONNECTED, AMIRROR_STATUS_CONNECTING, AMIRROR_STATUS_DISCONNECTED,
    AMIRROR_STATUS_NO_DATA, AMIRROR_STATUS_RECORDING_CORRUPT, AMIRROR_STATUS_RECORDING_PARTIAL,
    AMIRROR_STATUS_RECORDING_SAVED, AMIRROR_STATUS_RECONNECTING, AMIRROR_STATUS_TEARDOWN_ERROR,
    AMIRROR_STATUS_UNDECODABLE, AMIRROR_VIDEO_FLAG_CONFIG,
};
use crate::ffmpeg::{DecodedFrame, FfmpegDecoder, VideoCodecKind};
use gtk4 as gtk;
use std::ffi::c_void;
use std::slice;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, SyncSender, TrySendError};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

struct RawPacket {
    codec: VideoCodecKind,
    pts_us: i64,
    is_config: bool,
    data: Vec<u8>,
}

#[derive(Clone, Debug)]
pub enum SessionUiEvent {
    Status {
        kind: u32,
        #[allow(dead_code)]
        code: i32,
        message: String,
    },
    DecoderBackend(String),
    DecoderError(String),
    FrameReady,
}

struct SharedSink {
    packet_tx: SyncSender<RawPacket>,
    latest_frame: Mutex<Option<DecodedFrame>>,
    frame_scheduled: AtomicBool,
    event_cb: Mutex<Option<Arc<dyn Fn(SessionUiEvent) + Send + Sync>>>,
    ui_pending_flag: Arc<AtomicBool>,
}

impl SharedSink {
    fn emit(&self, ev: SessionUiEvent) {
        if let Ok(guard) = self.event_cb.lock() {
            if let Some(cb) = guard.as_ref() {
                cb(ev);
            }
        }
    }

    fn push_frame(&self, frame: DecodedFrame) {
        if let Ok(mut slot) = self.latest_frame.lock() {
            *slot = Some(frame);
        }
        if !self.frame_scheduled.swap(true, Ordering::AcqRel) {
            self.emit(SessionUiEvent::FrameReady);
        }
    }

    fn take_latest_frame(&self) -> Option<DecodedFrame> {
        self.frame_scheduled.store(false, Ordering::Release);
        self.latest_frame.lock().ok().and_then(|mut s| s.take())
    }
}

unsafe extern "C" fn on_video_packet(pkt: *const AmirrorVideoPacket, user_data: *mut c_void) {
    if pkt.is_null() || user_data.is_null() {
        return;
    }
    let sink = &*(user_data as *const SharedSink);
    let p = &*pkt;
    if p.data.is_null() || p.len == 0 {
        return;
    }
    let bytes = slice::from_raw_parts(p.data, p.len);
    let raw = RawPacket {
        codec: if p.codec == AMIRROR_CODEC_HEVC {
            VideoCodecKind::Hevc
        } else {
            VideoCodecKind::H264
        },
        pts_us: p.pts_us as i64,
        is_config: (p.flags & AMIRROR_VIDEO_FLAG_CONFIG) != 0,
        data: bytes.to_vec(),
    };
    match sink.packet_tx.try_send(raw) {
        Ok(()) => {}
        Err(TrySendError::Full(item)) => {
            // Preserve SPS/PPS config packets by briefly ignoring dropped non-config frames.
            if item.is_config {
                let _ = sink.packet_tx.send(item);
            }
        }
        Err(TrySendError::Disconnected(_)) => {}
    }
}

unsafe extern "C" fn on_status_event(
    _session_id: u64,
    event_kind: u32,
    code: i32,
    msg_utf8: *const u8,
    msg_len: usize,
    user_data: *mut c_void,
) {
    if user_data.is_null() {
        return;
    }
    let sink = &*(user_data as *const SharedSink);
    let message = if !msg_utf8.is_null() && msg_len > 0 {
        let bytes = slice::from_raw_parts(msg_utf8, msg_len);
        String::from_utf8_lossy(bytes).into_owned()
    } else {
        String::new()
    };
    sink.emit(SessionUiEvent::Status {
        kind: event_kind,
        code,
        message,
    });
}

pub fn describe_status_kind(kind: u32, msg: &str) -> String {
    match kind {
        AMIRROR_STATUS_CONNECTING => "Connecting to Android device...".to_string(),
        AMIRROR_STATUS_CONNECTED => "Live mirroring active".to_string(),
        AMIRROR_STATUS_CLIPBOARD => "Clipboard update received".to_string(),
        AMIRROR_STATUS_NO_DATA => format!("No video data received ({msg})"),
        AMIRROR_STATUS_UNDECODABLE => format!("Video stream undecodable ({msg})"),
        AMIRROR_STATUS_TEARDOWN_ERROR => format!("Session error: {msg}"),
        AMIRROR_STATUS_AUDIO_UNSUPPORTED => format!("Audio unavailable: {msg}"),
        AMIRROR_STATUS_DISCONNECTED => {
            if msg.is_empty() {
                "Disconnected".to_string()
            } else {
                format!("Disconnected ({msg})")
            }
        }
        AMIRROR_STATUS_RECORDING_SAVED => {
            if msg.is_empty() { "Saved recording".to_string() } else { format!("Saved recording: {msg}") }
        }
        AMIRROR_STATUS_RECORDING_PARTIAL => {
            if msg.is_empty() { "Partial recording saved".to_string() } else { format!("Partial recording: {msg}") }
        }
        AMIRROR_STATUS_RECORDING_CORRUPT => {
            if msg.is_empty() { "Recording could not be finalized cleanly".to_string() } else { format!("Recording corrupt: {msg}") }
        }
        AMIRROR_STATUS_RECONNECTING => format!("Reconnecting ({msg})..."),
        _ => msg.to_string(),
    }
}

pub struct LiveMirrorSession {
    kernel: Arc<CoreKernel>,
    sink: Arc<SharedSink>,
    sink_ptr: *const SharedSink,
    decode_thread: Option<JoinHandle<()>>,
    start_thread: Option<JoinHandle<()>>,
    active: Arc<AtomicBool>,
    stopping: bool,
}

impl LiveMirrorSession {
    pub fn start(
        kernel: Arc<CoreKernel>,
        cfg: serde_json::Value,
        audio_enabled: bool,
        on_ui_event: impl Fn(SessionUiEvent) + 'static,
    ) -> Result<Self, String> {
        let (tx, rx) = mpsc::sync_channel::<RawPacket>(32);
        let ui_cb_rc = std::rc::Rc::new(on_ui_event);
        let (ev_tx, ev_rx) = mpsc::channel::<SessionUiEvent>();
        let ui_pending = Arc::new(AtomicBool::new(false));
        let ev_rx_cell = std::rc::Rc::new(std::cell::RefCell::new(Some(ev_rx)));
        let ui_pending_cb = Arc::clone(&ui_pending);
        let event_cb: Arc<dyn Fn(SessionUiEvent) + Send + Sync> = Arc::new(move |ev| {
            let _ = ev_tx.send(ev);
            if !ui_pending_cb.swap(true, Ordering::AcqRel) {
                let pending = Arc::clone(&ui_pending_cb);
                gtk::glib::idle_add_once(move || {
                    pending.store(false, Ordering::Release);
                    let drain_opt = UI_EVENT_DRAIN.with(|slot| slot.borrow().clone());
                    if let Some(drain) = drain_opt {
                        drain();
                    }
                });
            }
        });

        let ev_rx_drain = std::rc::Rc::clone(&ev_rx_cell);
        let ui_cb_drain = std::rc::Rc::clone(&ui_cb_rc);
        UI_EVENT_DRAIN.with(|slot| {
            *slot.borrow_mut() = Some(std::rc::Rc::new(move || {
                if let Some(rx) = ev_rx_drain.borrow().as_ref() {
                    while let Ok(ev) = rx.try_recv() {
                        ui_cb_drain(ev);
                    }
                }
            }));
        });

        let sink = Arc::new(SharedSink {
            packet_tx: tx,
            latest_frame: Mutex::new(None),
            frame_scheduled: AtomicBool::new(false),
            event_cb: Mutex::new(Some(event_cb)),
            ui_pending_flag: ui_pending,
        });
        let sink_ptr = Arc::as_ptr(&sink);

        kernel
            .set_video_callback(Some(on_video_packet), sink_ptr as *mut c_void)
            .map_err(|rc| format!("set_video_callback failed ({rc})"))?;
        if let Err(rc) = kernel.set_status_callback(Some(on_status_event), sink_ptr as *mut c_void) {
            let _ = kernel.set_video_callback(None, std::ptr::null_mut());
            return Err(format!("set_status_callback failed ({rc})"));
        }

        let active = Arc::new(AtomicBool::new(true));
        let sink_for_dec = Arc::clone(&sink);
        let kernel_for_dec = Arc::clone(&kernel);
        let active_for_dec = Arc::clone(&active);
        let decode_thread = std::thread::Builder::new()
            .name("amirror-ff-decode".to_string())
            .spawn(move || {
                let mut decoder = match FfmpegDecoder::new(VideoCodecKind::H264, true) {
                    Ok(d) => d,
                    Err(e) => {
                        sink_for_dec.emit(SessionUiEvent::DecoderError(e));
                        return;
                    }
                };
                sink_for_dec.emit(SessionUiEvent::DecoderBackend(decoder.backend_name()));
                let mut last_backend = decoder.backend_name();
                while active_for_dec.load(Ordering::Acquire) {
                    match rx.recv_timeout(std::time::Duration::from_millis(100)) {
                        Ok(pkt) => {
                            match decoder.decode(
                                pkt.codec,
                                &pkt.data,
                                pkt.pts_us,
                                pkt.is_config,
                                true,
                            ) {
                                Ok(Some(frame)) => {
                                    let backend = decoder.backend_name();
                                    if backend != last_backend {
                                        last_backend = backend.clone();
                                        sink_for_dec.emit(SessionUiEvent::DecoderBackend(backend));
                                    }
                                    kernel_for_dec.notify_frame_decoded();
                                    sink_for_dec.push_frame(frame);
                                }
                                Ok(None) => {}
                                Err(err) => {
                                    sink_for_dec.emit(SessionUiEvent::DecoderError(err));
                                }
                            }
                        }
                        Err(mpsc::RecvTimeoutError::Timeout) => {}
                        Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    }
                }
            })
            .map_err(|e| format!("spawn decode thread: {e}"))?;

        let kernel_for_start = Arc::clone(&kernel);
        let sink_for_start = Arc::clone(&sink);
        let active_for_start = Arc::clone(&active);
        let start_thread = std::thread::Builder::new()
            .name("amirror-session-start".to_string())
            .spawn(move || {
                if !active_for_start.load(Ordering::Acquire) {
                    return;
                }
                if audio_enabled {
                    let _ = pipewire_audio_start(kernel_for_start.session_id);
                }
                if !active_for_start.load(Ordering::Acquire) {
                    pipewire_audio_stop();
                    return;
                }
                match kernel_for_start.session_start(&cfg) {
                    Ok(()) => {
                        if !active_for_start.load(Ordering::Acquire) {
                            pipewire_audio_stop();
                            let _ = kernel_for_start.session_stop();
                        }
                    }
                    Err(rc) => {
                        active_for_start.store(false, Ordering::Release);
                        pipewire_audio_stop();
                        sink_for_start.emit(SessionUiEvent::Status {
                            kind: AMIRROR_STATUS_TEARDOWN_ERROR,
                            code: rc,
                            message: format!("session_start failed (rc={rc})"),
                        });
                    }
                }
            })
            .map_err(|e| format!("spawn session start thread: {e}"))?;

        Ok(Self {
            kernel,
            sink,
            sink_ptr,
            decode_thread: Some(decode_thread),
            start_thread: Some(start_thread),
            active,
            stopping: false,
        })
    }

    pub fn take_latest_frame(&self) -> Option<DecodedFrame> {
        self.sink.take_latest_frame()
    }

    pub fn stop(&mut self) {
        if self.stopping {
            return;
        }
        self.stopping = true;
        self.active.store(false, Ordering::Release);
        pipewire_audio_stop();
        self.kernel.session_focus("close", None, None, None, None);
        let _ = self.kernel.session_stop();
        let _ = self.kernel.set_video_callback(None, std::ptr::null_mut());
        let _ = self.kernel.set_status_callback(None, std::ptr::null_mut());
        if let Some(t) = self.start_thread.take() {
            let _ = t.join();
        }
        if let Some(t) = self.decode_thread.take() {
            let _ = t.join();
        }
        if let Ok(mut cb) = self.sink.event_cb.lock() {
            *cb = None;
        }
        self.sink.ui_pending_flag.store(false, Ordering::Release);
        let _ = self.sink_ptr;
        UI_EVENT_DRAIN.with(|slot| {
            *slot.borrow_mut() = None;
        });
    }
}

impl Drop for LiveMirrorSession {
    fn drop(&mut self) {
        self.stop();
    }
}

thread_local! {
    static UI_EVENT_DRAIN: std::cell::RefCell<Option<std::rc::Rc<dyn Fn()>>> = const { std::cell::RefCell::new(None) };
}

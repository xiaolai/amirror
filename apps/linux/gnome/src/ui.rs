//! Native GNOME Hub & Mirror window (`AdwApplicationWindow` + `AdwOverlaySplitView`
//! + `AdwBreakpoint` + `AdwHeaderBar` + `AdwToastOverlay` + `AdwStatusPage`).

use crate::core_ffi::{
    find_image_clipboard_helper_apk, find_scrcpy_server_jar, locate_adb_path,
    pipewire_audio_available, pipewire_audio_running, pipewire_audio_start, pipewire_audio_stop,
    AmirrorInputEvent, CoreKernel, AMIRROR_INPUT_DISPLAY_ACTION, AMIRROR_INPUT_KEYCODE,
    AMIRROR_INPUT_SCROLL, AMIRROR_INPUT_TOUCH, AMIRROR_STATUS_CLIPBOARD, AMIRROR_STATUS_CONNECTED,
    AMIRROR_STATUS_DISCONNECTED, AMIRROR_STATUS_NO_DATA, AMIRROR_STATUS_RECORDING_CORRUPT,
    AMIRROR_STATUS_RECORDING_PARTIAL, AMIRROR_STATUS_RECORDING_SAVED,
    AMIRROR_STATUS_TEARDOWN_ERROR, AMIRROR_STATUS_UNDECODABLE,
};
use crate::ds_tokens;
use crate::ffmpeg::{decode_annexb_file, VideoCodecKind};
use crate::input::{should_skip_flex_resize, PinchTracker, DISPLAY_ACTION_RESET_VIDEO, DISPLAY_ACTION_RESIZE};
use crate::model::{
    demo_devices, AppPreferences, DeviceRow, LaunchOptions, WifiAdbConnectStatus,
    UNAUTHORIZED_BANNER_MESSAGE,
};
use crate::portal::{
    detect_display_server, evaluate_clipboard_policy, open_file_transfer_dialog,
    ClipboardAccessDecision, DisplayServer,
};
use crate::spina_i18n;
use crate::session::{describe_status_kind, LiveMirrorSession, SessionUiEvent};
use crate::settings_dialog::present_preferences_dialog;
use crate::video_surface::{StageInputEvent, VideoStage};
use gtk4 as gtk;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::path::Path;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;

type MainUiCb<T> = Box<dyn Fn(T)>;
type SharedUiCb<T> = Rc<dyn Fn(T)>;

thread_local! {
    static SLICE_HANDLER: RefCell<Option<MainUiCb<crate::protocol::DevicesSlice>>> = const { RefCell::new(None) };
    static EFFECT_HANDLER: RefCell<Option<MainUiCb<serde_json::Value>>> = const { RefCell::new(None) };
    static PUSH_HANDLER: RefCell<Option<MainUiCb<Result<String, String>>>> = const { RefCell::new(None) };
    static TEXT_HANDLER: RefCell<Option<MainUiCb<Result<(), String>>>> = const { RefCell::new(None) };
    static IMAGE_HANDLER: RefCell<Option<MainUiCb<Result<String, String>>>> = const { RefCell::new(None) };
    static WIFI_CONNECT_HANDLER: RefCell<Option<(u64, SharedUiCb<Result<(WifiAdbConnectStatus, String, String), String>>)>> = const { RefCell::new(None) };
    static WIFI_PAIR_HANDLER: RefCell<Option<(u64, SharedUiCb<Result<String, String>>)>> = const { RefCell::new(None) };
    static FLEX_RESIZE_MEASURER: RefCell<Option<Rc<dyn Fn(u64, bool)>>> = const { RefCell::new(None) };
}

static CLIP_SEQ: AtomicU64 = AtomicU64::new(1);
static CAPTURE_SEQ: AtomicU64 = AtomicU64::new(1);
static FLEX_PROBE_GEN: AtomicU64 = AtomicU64::new(0);
static FLEX_RESIZE_GEN: AtomicU64 = AtomicU64::new(0);
static LAST_FRAME_DIMS: AtomicU64 = AtomicU64::new(0);
static PENDING_FLEX_TARGET: AtomicU64 = AtomicU64::new(0);
static FORCE_FLEX_RESIZE: AtomicBool = AtomicBool::new(false);
static WIFI_DIALOG_GEN: AtomicU64 = AtomicU64::new(0);
static WAKEUP_PENDING: AtomicBool = AtomicBool::new(false);

fn pack_dims(w: u32, h: u32) -> u64 { (u64::from(w) << 32) | u64::from(h) }

fn format_recording_outcome(k: &CoreKernel) -> (u64, bool, Option<String>) {
    let Ok(st) = k.dispatch(&serde_json::json!({ "op": "recording_status", "session_id": k.session_id })) else {
        return (0, false, None);
    };
    let fin_id = st.get("last_finalized_id").and_then(|v| v.as_u64()).unwrap_or(0);
    let active = st.get("active").and_then(|v| v.as_bool()).unwrap_or(false);
    let ev = st.get("last_event").and_then(|v| v.as_u64()).unwrap_or(u64::MAX) as u32;
    let msg = st.get("last_message").and_then(|v| v.as_str()).unwrap_or("");
    let text = match ev {
        AMIRROR_STATUS_RECORDING_SAVED | AMIRROR_STATUS_RECORDING_PARTIAL | AMIRROR_STATUS_RECORDING_CORRUPT => Some(describe_status_kind(ev, msg)),
        _ => None,
    };
    (fin_id, active, text)
}

fn capture_output_path(videos: bool, ext: &str) -> Result<std::path::PathBuf, String> {
    let base = if videos {
        gtk::glib::user_special_dir(gtk::glib::UserDirectory::Videos)
    } else {
        gtk::glib::user_special_dir(gtk::glib::UserDirectory::Pictures)
    }
    .or_else(|| gtk::glib::user_special_dir(gtk::glib::UserDirectory::Downloads))
    .unwrap_or_else(gtk::glib::home_dir);
    let dir = base.join("aMirror");
    std::fs::create_dir_all(&dir).map_err(|e| format!("Failed to create capture folder: {e}"))?;
    let (ts, ms) = gtk::glib::DateTime::now_local()
        .map(|dt| (dt.format("%Y%m%d-%H%M%S").map(|s| s.to_string()).unwrap_or_else(|_| "capture".to_string()), dt.microsecond() / 1000))
        .unwrap_or_else(|_| ("capture".to_string(), 0));
    loop {
        let seq = CAPTURE_SEQ.fetch_add(1, Ordering::Relaxed);
        let candidate = dir.join(format!("aMirror-{ts}-{ms:03}-{seq}.{ext}"));
        if !candidate.exists() {
            return Ok(candidate);
        }
    }
}

fn spawn_device_refresh(kernel: Arc<CoreKernel>) {
    std::thread::spawn(move || {
        if let Err(err) = kernel.device_refresh(4000) {
            gtk::glib::idle_add_once(move || {
                SLICE_HANDLER.with(|slot| {
                    if let Some(cb) = slot.borrow().as_ref() {
                        cb(crate::protocol::DevicesSlice {
                            devices: Vec::new(), selected_serial: None, adb_server_epoch: 0,
                            suppress_auto_mirror: false,
                            launch_route: crate::protocol::LaunchRoute { kind: crate::protocol::LaunchRoute::STAY_IN_TRAY.to_string(), serial: None, suppressed: false },
                            scan_error: Some(err), tracking_active: false, has_scanned: true, prev_device_count: 0, pending_effects: 0,
                        });
                    }
                });
            });
        }
    });
}

fn drain_devices_slice_on_main(kernel: &Arc<CoreKernel>) {
    WAKEUP_PENDING.store(false, Ordering::Release);
    if let Ok(slice) = kernel.snapshot_devices_slice(true) {
        SLICE_HANDLER.with(|slot| if let Some(cb) = slot.borrow().as_ref() { cb(slice); });
    }
    for drained in 1..=32 {
        let batch = kernel.poll_effects(32);
        let n = batch.len();
        EFFECT_HANDLER.with(|slot| if let Some(cb) = slot.borrow().as_ref() { for eff in batch { cb(eff); } });
        if n < 32 { break; }
        if drained == 32 && !WAKEUP_PENDING.swap(true, Ordering::AcqRel) {
            let k_idle = Arc::clone(kernel);
            gtk::glib::idle_add_once(move || drain_devices_slice_on_main(&k_idle));
        }
    }
}

struct AppUiState {
    devices: Vec<DeviceRow>,
    selected_index: Option<usize>,
    pending_initial_select: Option<usize>,
    prefs: Rc<RefCell<AppPreferences>>,
    status_line: String,
    decoder_status: String,
    mirror_active: bool,
    session_connected: bool,
    session_generation: u64,
    active_session_serial: Option<String>,
    active_session_clip_mode: String,
    session_clip_user_overridden: bool,
    active_session_auto_reconnect: bool,
    active_session_audio_enabled: bool,
    session_started_with_audio: bool,
    camera_mode: bool,
    camera_facing: &'static str,
    camera_torch: bool,
    flex_display: bool,
    is_recording: bool,
    last_reported_recording_id: u64,
    last_frame_size: (u32, u32),
    flex_resize_gen: u64,
    session: Option<LiveMirrorSession>,
    last_local_clip: String,
    last_wifi_adb_endpoint: String,
    window_focused: bool,
}

fn plain_toast(msg: &str) -> adw::Toast {
    let toast = adw::Toast::new(msg);
    toast.set_use_markup(false);
    toast
}

pub fn build_main_window(
    app: &adw::Application,
    opts: &LaunchOptions,
    kernel: Option<Arc<CoreKernel>>,
) {
    let style_mgr = adw::StyleManager::default();
    match opts.color_scheme.as_deref() {
        Some("dark") => style_mgr.set_color_scheme(adw::ColorScheme::ForceDark),
        Some("light") => style_mgr.set_color_scheme(adw::ColorScheme::ForceLight),
        _ => style_mgr.set_color_scheme(adw::ColorScheme::Default),
    }

    let mut initial_prefs = AppPreferences::default();
    if opts.all_toggles_on {
        initial_prefs = initial_prefs.with_all_toggles_on();
    }

    let (devices, initial_status) = if opts.demo {
        (
            demo_devices(),
            format!(
                "Core ABI v{} • PipeWire {} • Adw 1.{}",
                kernel.as_ref().map(|k| k.abi_version).unwrap_or(0),
                if pipewire_audio_available() { "linked" } else { "unavailable" },
                adw::minor_version()
            ),
        )
    } else if kernel.is_some() {
        (Vec::new(), "Querying ADB devices asynchronously...".to_string())
    } else {
        (Vec::new(), "Core kernel failed to initialize".to_string())
    };

    let selected_index = opts
        .select_device
        .filter(|&i| i < devices.len())
        .or_else(|| if !devices.is_empty() { Some(0) } else { None });
    let pending_initial_select = if opts.demo { None } else { opts.select_device };

    let initial_last_wifi_endpoint = if !opts.demo {
        kernel
            .as_ref()
            .and_then(|k| k.prefs_get().ok())
            .and_then(|p| {
                p.get("global")
                    .and_then(|g| g.get("last_wifi_adb_endpoint"))
                    .and_then(|v| v.as_str())
                    .map(ToString::to_string)
            })
            .unwrap_or_default()
    } else {
        String::new()
    };

    let state = Rc::new(RefCell::new(AppUiState {
        devices,
        selected_index,
        pending_initial_select,
        prefs: Rc::new(RefCell::new(initial_prefs)),
        status_line: initial_status,
        decoder_status: "Decoder: FFmpeg ready (VA-API / CPU fallback)".to_string(),
        mirror_active: false,
        session_connected: false,
        session_generation: 0,
        active_session_serial: None,
        active_session_clip_mode: "off".to_string(),
        session_clip_user_overridden: false,
        active_session_auto_reconnect: false,
        active_session_audio_enabled: false,
        session_started_with_audio: false,
        camera_mode: false,
        camera_facing: "back",
        camera_torch: false,
        flex_display: false,
        is_recording: false,
        last_reported_recording_id: 0,
        last_frame_size: (0, 0),
        flex_resize_gen: 0,
        session: None,
        last_local_clip: String::new(),
        last_wifi_adb_endpoint: initial_last_wifi_endpoint,
        window_focused: true,
    }));
    let rebuilding = Rc::new(Cell::new(false));
    let suppress_persist = Rc::new(Cell::new(false));

    let window = adw::ApplicationWindow::builder()
        .application(app)
        .title("aMirror")
        .default_width(opts.width)
        .default_height(opts.height)
        .width_request(ds_tokens::WINDOW_MIN_WIDTH)
        .height_request(ds_tokens::WINDOW_MIN_HEIGHT)
        .build();

    let toast_overlay = adw::ToastOverlay::new();
    let split_view = adw::OverlaySplitView::builder()
        .show_sidebar(true)
        .sidebar_width_fraction(0.28)
        .min_sidebar_width(240.0)
        .max_sidebar_width(340.0)
        .build();

    let condition = adw::BreakpointCondition::parse("max-width: 680sp")
        .expect("valid breakpoint condition");
    let breakpoint = adw::Breakpoint::new(condition);
    breakpoint.add_setter(&split_view, "collapsed", Some(&true.to_value()));
    window.add_breakpoint(breakpoint.clone());

    // Sidebar pane
    let sidebar_toolbar = adw::ToolbarView::new();
    let sidebar_header = adw::HeaderBar::new();
    sidebar_header.set_title_widget(Some(&adw::WindowTitle::new(spina_i18n::gettext("nav_devices"), spina_i18n::gettext("app_name"))));
    let sidebar_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(0)
        .build();
    sidebar_box.add_css_class("amirror-sidebar-pane");

    let device_list = gtk::ListBox::builder()
        .selection_mode(gtk::SelectionMode::Single)
        .build();
    device_list.add_css_class("navigation-sidebar");
    let sidebar_scroll = gtk::ScrolledWindow::builder()
        .child(&device_list)
        .vexpand(true)
        .hscrollbar_policy(gtk::PolicyType::Never)
        .build();
    sidebar_box.append(&sidebar_scroll);

    let wayland_note_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(ds_tokens::SPACE_SM)
        .margin_start(ds_tokens::SPACE_MD)
        .margin_end(ds_tokens::SPACE_MD)
        .margin_top(ds_tokens::SPACE_SM)
        .margin_bottom(ds_tokens::SPACE_MD)
        .build();
    let lock_icon = gtk::Image::builder()
        .icon_name("channel-secure-symbolic")
        .pixel_size(14)
        .build();
    lock_icon.add_css_class("dim-label");
    let wayland_note = gtk::Label::builder()
        .label(match detect_display_server() {
            DisplayServer::Wayland => spina_i18n::gettext("wayland_clipboard_notice"),
            DisplayServer::X11 => "X11 session: clipboard privacy rules active.",
            DisplayServer::Unknown => spina_i18n::gettext("wayland_clipboard_notice"),
        })
        .wrap(true)
        .xalign(0.0)
        .build();
    wayland_note.add_css_class("caption");
    wayland_note.add_css_class("dim-label");
    wayland_note_box.append(&lock_icon);
    wayland_note_box.append(&wayland_note);
    sidebar_box.append(&wayland_note_box);

    sidebar_toolbar.add_top_bar(&sidebar_header);
    sidebar_toolbar.set_content(Some(&sidebar_box));
    split_view.set_sidebar(Some(&sidebar_toolbar));

    // Content pane
    let content_toolbar = adw::ToolbarView::new();
    let content_header = adw::HeaderBar::new();

    let sidebar_toggle = gtk::ToggleButton::builder()
        .icon_name("sidebar-show-symbolic")
        .tooltip_text(spina_i18n::gettext("menu_toggle_sidebar"))
        .active(true)
        .build();
    sidebar_toggle.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("menu_toggle_sidebar"))]);
    sidebar_toggle
        .bind_property("active", &split_view, "show-sidebar")
        .bidirectional()
        .sync_create()
        .build();
    content_header.pack_start(&sidebar_toggle);

    let window_title = adw::WindowTitle::new(spina_i18n::gettext("app_name"), spina_i18n::gettext("hub_app_subtitle"));
    content_header.set_title_widget(Some(&window_title));

    let refresh_btn = gtk::Button::builder()
        .icon_name("view-refresh-symbolic")
        .tooltip_text(&format!("{} (Ctrl+R)", spina_i18n::gettext("action_refresh")))
        .build();
    refresh_btn.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("action_refresh"))]);

    let wifi_adb_btn_content = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(ds_tokens::SPACE_SM)
        .build();
    wifi_adb_btn_content.append(
        &gtk::Image::builder()
            .icon_name("network-wireless-symbolic")
            .build(),
    );
    wifi_adb_btn_content.append(&gtk::Label::new(Some(spina_i18n::gettext("action_wifi_adb"))));
    let wifi_adb_btn = gtk::Button::builder()
        .child(&wifi_adb_btn_content)
        .tooltip_text(spina_i18n::gettext("wifi_title"))
        .build();
    wifi_adb_btn.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("action_wifi_adb"))]);

    let send_file_btn = gtk::Button::builder()
        .icon_name("document-send-symbolic")
        .tooltip_text(spina_i18n::gettext("action_transfer_files"))
        .sensitive(false)
        .build();
    send_file_btn.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("action_transfer_files"))]);

    let prefs_btn = gtk::Button::builder()
        .icon_name("preferences-system-symbolic")
        .tooltip_text(&format!("{} (Ctrl+,)", spina_i18n::gettext("menu_preferences")))
        .build();
    prefs_btn.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("menu_preferences"))]);

    let menu = gtk::gio::Menu::new();
    menu.append(Some(spina_i18n::gettext("mirror_send_text_focused_menu")), Some("win.send-text"));
    menu.append(Some(spina_i18n::gettext("mirror_send_image_clipboard")), Some("win.send-image"));
    menu.append(Some(spina_i18n::gettext("action_transfer_files")), Some("win.transfer-file"));
    menu.append(Some(spina_i18n::gettext("menu_preferences")), Some("win.preferences"));
    menu.append(Some(spina_i18n::gettext("nav_help_troubleshooting")), Some("win.help"));
    menu.append(Some(spina_i18n::gettext("menu_export_diagnostics")), Some("win.export-diagnostics"));
    menu.append(Some(spina_i18n::gettext("menu_reset_all_settings")), Some("win.reset-settings"));
    menu.append(Some(spina_i18n::gettext("menu_about")), Some("win.about"));
    let menu_btn = gtk::MenuButton::builder()
        .icon_name("open-menu-symbolic")
        .tooltip_text(spina_i18n::gettext("menu_primary_menu"))
        .menu_model(&menu)
        .build();
    menu_btn.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("menu_primary_menu"))]);

    content_header.pack_end(&menu_btn);
    content_header.pack_end(&prefs_btn);
    content_header.pack_end(&send_file_btn);
    content_header.pack_end(&refresh_btn);
    content_header.pack_end(&wifi_adb_btn);

    // Persistent stack switching between empty AdwStatusPage and live detail view.
    let stack = gtk::Stack::new();
    stack.set_hexpand(true);
    stack.set_vexpand(true);

    let empty_status = adw::StatusPage::builder()
        .icon_name("phone-symbolic")
        .title(spina_i18n::gettext("hub_empty_devices"))
        .description(&state.borrow().status_line)
        .vexpand(true)
        .build();
    let open_prefs_empty = gtk::Button::builder()
        .label(spina_i18n::gettext("menu_open_preferences"))
        .halign(gtk::Align::Center)
        .build();
    open_prefs_empty.add_css_class("pill");
    empty_status.set_child(Some(&open_prefs_empty));
    stack.add_named(&empty_status, Some("empty"));

    // Persistent detail widgets (VideoStage stays mounted across status/prefs updates).
    let detail_body = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(ds_tokens::SPACE_SM)
        .margin_start(ds_tokens::SPACE_LG)
        .margin_end(ds_tokens::SPACE_LG)
        .margin_top(ds_tokens::SPACE_SM)
        .margin_bottom(ds_tokens::SPACE_MD)
        .hexpand(true)
        .vexpand(true)
        .build();

    let chips_box = gtk::FlowBox::builder()
        .selection_mode(gtk::SelectionMode::None)
        .homogeneous(false)
        .column_spacing(ds_tokens::SPACE_SM as u32)
        .row_spacing(ds_tokens::SPACE_SM as u32)
        .max_children_per_line(6)
        .halign(gtk::Align::Center)
        .build();
    detail_body.append(&chips_box);

    let kernel_for_input = kernel.clone();
    let state_for_input = Rc::clone(&state);
    let pinch_tracker = Rc::new(RefCell::new(PinchTracker::default()));
    let video_stage = VideoStage::new(move |ev| {
        if state_for_input.borrow().camera_mode {
            return;
        }
        let Some(ref k) = kernel_for_input else {
            return;
        };
        let sid = k.session_id;
        if let StageInputEvent::Pinch { phase, cx, cy, factor, frame_w, frame_h } = ev {
            let mut tr = pinch_tracker.borrow_mut();
            let pts = match phase {
                0 => tr.begin(cx, cy, frame_w, frame_h, |a, b, s, r, w, h| k.compute_pinch_points(a, b, s, r, w, h)),
                1 => tr.scale(factor, |a, b, s, r, w, h| k.compute_pinch_points(a, b, s, r, w, h)),
                _ => tr.end(|a, b, s, r, w, h| k.compute_pinch_points(a, b, s, r, w, h)),
            };
            for pt in pts {
                let pid_bytes = pt.pointer_id.to_le_bytes();
                let evt = AmirrorInputEvent {
                    session_id: sid, kind: AMIRROR_INPUT_TOUCH, action: pt.action,
                    arg0: frame_w as i32, arg1: frame_h as i32, x: pt.nx, y: pt.ny,
                    data: pid_bytes.as_ptr(), len: pid_bytes.len(),
                };
                let _ = k.send_input(&evt);
            }
            return;
        }
        let mut scroll_pos = [0u8; 8];
        let evt = match ev {
            StageInputEvent::Pinch { .. } => unreachable!(),
            StageInputEvent::Touch {
                action,
                frame_w,
                frame_h,
                nx,
                ny,
            } => AmirrorInputEvent {
                session_id: sid,
                kind: AMIRROR_INPUT_TOUCH,
                action,
                arg0: frame_w as i32,
                arg1: frame_h as i32,
                x: nx,
                y: ny,
                data: std::ptr::null(),
                len: 0,
            },
            StageInputEvent::Scroll {
                frame_w,
                frame_h,
                px,
                py,
                dx,
                dy,
            } => {
                scroll_pos[..4].copy_from_slice(&px.clamp(0, frame_w as i32).to_le_bytes());
                scroll_pos[4..].copy_from_slice(&py.clamp(0, frame_h as i32).to_le_bytes());
                AmirrorInputEvent {
                    session_id: sid,
                    kind: AMIRROR_INPUT_SCROLL,
                    action: 0,
                    arg0: frame_w as i32,
                    arg1: frame_h as i32,
                    x: dx,
                    y: dy,
                    data: scroll_pos.as_ptr(),
                    len: scroll_pos.len(),
                }
            }
            StageInputEvent::DisplayAction { action } => AmirrorInputEvent {
                session_id: sid,
                kind: AMIRROR_INPUT_DISPLAY_ACTION,
                action,
                arg0: 0,
                arg1: 0,
                x: 0.0,
                y: 0.0,
                data: std::ptr::null(),
                len: 0,
            },
            StageInputEvent::Key {
                action,
                android_keycode,
                meta_state,
            } => AmirrorInputEvent {
                session_id: sid,
                kind: AMIRROR_INPUT_KEYCODE,
                action,
                arg0: android_keycode,
                arg1: meta_state,
                x: 0.0,
                y: 0.0,
                data: std::ptr::null(),
                len: 0,
            },
        };
        let _ = k.send_input(&evt);
    });
    detail_body.append(&video_stage.root);

    let actions_box = gtk::FlowBox::builder()
        .selection_mode(gtk::SelectionMode::None)
        .homogeneous(false)
        .column_spacing(ds_tokens::SPACE_SM as u32)
        .row_spacing(ds_tokens::SPACE_SM as u32)
        .max_children_per_line(6)
        .halign(gtk::Align::Center)
        .build();
    breakpoint.add_setter(&actions_box, "max-children-per-line", Some(&3u32.to_value()));

    let start_btn = gtk::Button::builder().label(spina_i18n::gettext("action_start_mirror")).build();
    start_btn.add_css_class("pill");
    start_btn.add_css_class("suggested-action");

    let cam_btn = gtk::Button::builder().label(spina_i18n::gettext("mirror_phone_camera")).build(); cam_btn.add_css_class("pill");
    let flip_btn = gtk::Button::builder().label(spina_i18n::gettext("mirror_flip")).build(); flip_btn.add_css_class("pill");
    let torch_btn = gtk::Button::builder().label(spina_i18n::gettext("mirror_torch")).build(); torch_btn.add_css_class("pill");
    let flex_btn = gtk::Button::builder().label(spina_i18n::gettext("mirror_flex_vd")).build(); flex_btn.add_css_class("pill");
    let record_btn = gtk::Button::builder().label(spina_i18n::gettext("mirror_record")).build();
    record_btn.add_css_class("pill");
    record_btn.set_tooltip_text(Some(spina_i18n::gettext("mirror_record_screen")));
    let shot_btn = gtk::Button::builder().label(spina_i18n::gettext("mirror_screenshot")).build();
    shot_btn.add_css_class("pill");
    shot_btn.set_tooltip_text(Some(spina_i18n::gettext("action_screenshot")));
    let copy_shot_btn = gtk::Button::builder().label(spina_i18n::gettext("mirror_copy_shot")).build();
    copy_shot_btn.add_css_class("pill");
    copy_shot_btn.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("mirror_copy_screenshot"))]);
    copy_shot_btn.set_tooltip_text(Some(spina_i18n::gettext("mirror_copy_screenshot")));

    let files_btn = gtk::Button::builder().label(spina_i18n::gettext("action_transfer_files")).build();
    files_btn.add_css_class("pill");

    let clip_btn = gtk::Button::builder().label(spina_i18n::gettext("action_send_text")).build();
    clip_btn.add_css_class("pill");

    let send_img_btn = gtk::Button::builder().label(spina_i18n::gettext("mirror_send_image")).build();
    send_img_btn.add_css_class("pill");
    send_img_btn.set_tooltip_text(Some(spina_i18n::gettext("mirror_send_image_clipboard")));

    actions_box.insert(&start_btn, -1);
    actions_box.insert(&cam_btn, -1);
    actions_box.insert(&flip_btn, -1);
    actions_box.insert(&torch_btn, -1);
    actions_box.insert(&flex_btn, -1);
    actions_box.insert(&record_btn, -1);
    actions_box.insert(&shot_btn, -1);
    actions_box.insert(&copy_shot_btn, -1);
    actions_box.insert(&files_btn, -1);
    actions_box.insert(&clip_btn, -1);
    actions_box.insert(&send_img_btn, -1);
    detail_body.append(&actions_box);

    let status_label = gtk::Label::builder()
        .label("")
        .wrap(true)
        .justify(gtk::Justification::Center)
        .build();
    status_label.add_css_class("caption");
    status_label.add_css_class("dim-label");
    detail_body.append(&status_label);

    let detail_scroll = gtk::ScrolledWindow::builder()
        .child(&detail_body)
        .hexpand(true)
        .vexpand(true)
        .hscrollbar_policy(gtk::PolicyType::Never)
        .build();
    stack.add_named(&detail_scroll, Some("detail"));

    content_toolbar.add_top_bar(&content_header);
    content_toolbar.set_content(Some(&stack));
    split_view.set_content(Some(&content_toolbar));

    toast_overlay.set_child(Some(&split_view));
    window.set_content(Some(&toast_overlay));

    // Persistence helper
    let persist_current_profile: Rc<dyn Fn()> = {
        let state = Rc::clone(&state);
        let kernel = kernel.clone();
        let suppress = Rc::clone(&suppress_persist);
        Rc::new(move || {
            if suppress.get() {
                return;
            }
            let Some(ref k) = kernel else {
                return;
            };
            let (key, session_matches_selected, session_connected, sync_mode, audio_on, prefs_snapshot) = {
                let st = state.borrow();
                let selected_dev = st.selected_index.and_then(|i| st.devices.get(i));
                let key = selected_dev.and_then(|d| d.profile_key().map(ToString::to_string));
                let matches = st.session.is_some()
                    && selected_dev.map(|d| d.serial.as_str()) == st.active_session_serial.as_deref();
                let prefs = st.prefs.borrow().clone();
                (
                    key,
                    matches,
                    st.session_connected,
                    prefs.clipboard_sync_mode.clone(),
                    prefs.audio_enabled,
                    prefs,
                )
            };
            if let Some(hw) = key {
                let _ = k.prefs_upsert_device_profile(&hw, |existing| {
                    prefs_snapshot.merge_into_profile_json(existing)
                });
            }
            if session_matches_selected {
                {
                    let mut st = state.borrow_mut();
                    if st.active_session_clip_mode != sync_mode {
                        st.session_clip_user_overridden = true;
                    }
                    st.active_session_clip_mode = sync_mode.clone();
                    st.active_session_audio_enabled = audio_on;
                }
                let _ = k.session_set_audio(None, Some(!audio_on));
                if !audio_on {
                    pipewire_audio_stop();
                }
                if session_connected {
                    let _ = k.set_clipboard_privacy(&sync_mode, false);
                }
            }
        })
    };

    // Load persisted profile on device change
    let load_selected_profile: Rc<dyn Fn()> = {
        let state = Rc::clone(&state);
        let kernel = kernel.clone();
        let suppress = Rc::clone(&suppress_persist);
        let demo = opts.demo;
        let all_toggles_on = opts.all_toggles_on;
        Rc::new(move || {
            if demo || all_toggles_on {
                return;
            }
            let Some(ref k) = kernel else {
                return;
            };
            let (key, preserve_override, session_matches_selected, session_connected) = {
                let st = state.borrow();
                let selected_dev = st.selected_index.and_then(|i| st.devices.get(i));
                let key = selected_dev.and_then(|d| d.profile_key().map(ToString::to_string));
                let matches = st.session.is_some()
                    && selected_dev.map(|d| d.serial.as_str()) == st.active_session_serial.as_deref();
                let preserve = (matches && st.session_clip_user_overridden)
                    .then(|| st.active_session_clip_mode.clone());
                (key, preserve, matches, st.session_connected)
            };
            if let Some(hw) = key {
                if let Ok(all) = k.prefs_get() {
                    let prof = all
                        .get("profiles")
                        .and_then(|p| p.get(&hw))
                        .cloned()
                        .unwrap_or_else(|| AppPreferences::default().to_profile_json());
                    suppress.set(true);
                    {
                        let st = state.borrow();
                        let mut prefs = st.prefs.borrow_mut();
                        prefs.apply_profile_json(&prof);
                        if let Some(mode) = preserve_override {
                            prefs.clipboard_sync_mode = mode;
                        }
                    }
                    suppress.set(false);
                } else {
                    suppress.set(true);
                    {
                        let st = state.borrow();
                        let mut prefs = st.prefs.borrow_mut();
                        prefs.clipboard_sync_mode = "off".to_string();
                        prefs.direct_hid_mode = false;
                    }
                    suppress.set(false);
                    if session_matches_selected {
                        state.borrow_mut().active_session_clip_mode = "off".to_string();
                        if session_connected {
                            let _ = k.set_clipboard_privacy("off", false);
                        }
                    }
                }
            } else {
                // Fail closed when switching to an unresolved Wi-Fi ip:port or emulator row
                // so the previous device's clipboard/HID permissions never leak across devices.
                suppress.set(true);
                {
                    let st = state.borrow();
                    let mut prefs = st.prefs.borrow_mut();
                    prefs.clipboard_sync_mode = "off".to_string();
                    prefs.direct_hid_mode = false;
                }
                suppress.set(false);
                if session_matches_selected {
                    state.borrow_mut().active_session_clip_mode = "off".to_string();
                    if session_connected {
                        let _ = k.set_clipboard_privacy("off", false);
                    }
                }
            }
        })
    };

    // Send/transfer action refs updated dynamically inside render_detail
    let send_text_action = gtk::gio::SimpleAction::new("send-text", None);
    let send_image_action = gtk::gio::SimpleAction::new("send-image", None);
    let transfer_action = gtk::gio::SimpleAction::new("transfer-file", None);
    let active_prefs_dialog: Rc<RefCell<Option<gtk::glib::WeakRef<adw::PreferencesDialog>>>> =
        Rc::new(RefCell::new(None));
    let active_prefs_send_image_btn: Rc<RefCell<Option<gtk::glib::WeakRef<gtk::Button>>>> =
        Rc::new(RefCell::new(None));
    let show_toast: Rc<dyn Fn(&str)> = {
        let overlay = toast_overlay.clone();
        let active_prefs = Rc::clone(&active_prefs_dialog);
        Rc::new(move |msg: &str| {
            let toast = plain_toast(msg);
            if let Some(dlg) = active_prefs.borrow().as_ref().and_then(|w| w.upgrade()) {
                dlg.add_toast(toast);
            } else {
                overlay.add_toast(toast);
            }
        })
    };

    let render_detail: Rc<dyn Fn()> = {
        let state = Rc::clone(&state);
        let stack = stack.clone();
        let empty_status = empty_status.clone();
        let window_title = window_title.clone();
        let chips_box = chips_box.clone();
        let video_stage = video_stage.clone();
        let start_btn = start_btn.clone();
        let cam_btn = cam_btn.clone();
        let flip_btn = flip_btn.clone();
        let torch_btn = torch_btn.clone();
        let flex_btn = flex_btn.clone();
        let record_btn = record_btn.clone();
        let shot_btn = shot_btn.clone();
        let copy_shot_btn = copy_shot_btn.clone();
        let files_btn = files_btn.clone();
        let clip_btn = clip_btn.clone();
        let send_img_btn = send_img_btn.clone();
        let send_file_btn = send_file_btn.clone();
        let status_label = status_label.clone();
        let send_text_action = send_text_action.clone();
        let send_image_action = send_image_action.clone();
        let transfer_action = transfer_action.clone();
        let active_prefs_send_image_btn = Rc::clone(&active_prefs_send_image_btn);

        Rc::new(move || {
            let st = state.borrow();
            let selected = st.selected_index.and_then(|i| st.devices.get(i)).cloned();
            let prefs = st.prefs.borrow().clone();

            if let Some(device) = selected {
                stack.set_visible_child_name("detail");
                window_title.set_title(&device.display_name);
                window_title.set_subtitle(&format!(
                    "{} • {} fps • {}",
                    device.transport_label, prefs.target_fps, prefs.video_quality
                ));

                while let Some(child) = chips_box.first_child() {
                    chips_box.remove(&child);
                }
                chips_box.insert(&make_chip(spina_i18n::gettext(if st.mirror_active {
                    "status_mirroring"
                } else if device.online {
                    "status_connected"
                } else {
                    "status_offline"
                })), -1);
                chips_box.insert(&make_chip(&device.transport_label), -1);
                chips_box.insert(&make_chip(&format!("{} fps", prefs.target_fps)), -1);
                if let Some(bat) = device.battery {
                    chips_box.insert(&make_chip(&bat.label()), -1);
                }
                let clip_mode_lbl = spina_i18n::gettext(match prefs.clipboard_sync_mode.as_str() {
                    "off" => "settings_clipboard_off",
                    "textOnly" => "settings_clipboard_text_only",
                    _ => "settings_clipboard_text_images",
                });
                chips_box.insert(&make_chip(&format!("{}: {}", spina_i18n::gettext("inspector_clipboard"), clip_mode_lbl)), -1);

                video_stage.update_placeholder(
                    Some(&device),
                    prefs.target_fps,
                    &prefs.video_quality,
                    prefs.audio_enabled,
                    pipewire_audio_running(),
                    &st.decoder_status,
                );

                start_btn.set_sensitive(device.online || st.mirror_active);
                if st.mirror_active {
                    start_btn.set_label(spina_i18n::gettext("action_stop_mirror"));
                    start_btn.remove_css_class("suggested-action");
                    start_btn.add_css_class("destructive-action");
                } else {
                    start_btn.set_label(spina_i18n::gettext("action_start_mirror"));
                    start_btn.remove_css_class("destructive-action");
                    start_btn.add_css_class("suggested-action");
                }
                start_btn.set_tooltip_text(Some(spina_i18n::gettext(if device.online {
                    "status_mirror_btn_tip"
                } else {
                    "status_mirror_connect_tip"
                })));

                files_btn.set_sensitive(device.online);
                send_file_btn.set_sensitive(device.online);
                transfer_action.set_enabled(device.online);
                let allow_clip = device.online && !st.camera_mode;
                clip_btn.set_sensitive(allow_clip);
                send_text_action.set_enabled(allow_clip);
                send_img_btn.set_sensitive(allow_clip);
                send_image_action.set_enabled(allow_clip);
                cam_btn.set_sensitive(device.online || st.camera_mode);
                cam_btn.set_label(spina_i18n::gettext(if st.camera_mode && st.mirror_active { "mirror_exit_camera" } else { "mirror_phone_camera" }));
                let cam_matches_sel = st.camera_mode && (!st.mirror_active || st.active_session_serial.as_deref() == Some(device.serial.as_str()));
                flip_btn.set_sensitive(cam_matches_sel);
                flip_btn.set_label(spina_i18n::gettext(if st.camera_facing == "front" { "mirror_camera_front" } else { "mirror_camera_back" }));
                torch_btn.set_sensitive(cam_matches_sel && st.camera_facing == "back");
                torch_btn.set_label(spina_i18n::gettext(if st.camera_torch { "mirror_torch_on" } else { "mirror_torch_off" }));
                flex_btn.set_sensitive(device.online);
                flex_btn.set_label(spina_i18n::gettext(if st.flex_display { "mirror_flex_on" } else { "mirror_flex_vd" }));
                record_btn.set_sensitive((st.mirror_active && st.session_connected) || st.is_recording);
                record_btn.set_label(spina_i18n::gettext(if st.is_recording { "mirror_stop_rec" } else { "mirror_record" }));
                if st.is_recording {
                    record_btn.add_css_class("destructive-action");
                } else {
                    record_btn.remove_css_class("destructive-action");
                }
                let has_frame = video_stage.has_frame();
                shot_btn.set_sensitive(has_frame);
                copy_shot_btn.set_sensitive(has_frame);
                video_stage.set_flex_expand(st.flex_display && !st.camera_mode);
                if let Some(btn) = active_prefs_send_image_btn
                    .borrow()
                    .as_ref()
                    .and_then(|w| w.upgrade())
                {
                    btn.set_sensitive(allow_clip);
                }

                let serial_lbl = spina_i18n::gettext("status_serial_label");
                status_label.set_label(&if device.is_unauthorized() {
                    spina_i18n::gettext("status_unauthorized_hint").to_string()
                } else if st.status_line == spina_i18n::gettext("status_unauthorized_hint")
                    || st.status_line == UNAUTHORIZED_BANNER_MESSAGE
                {
                    format!("{} • {serial_lbl} {}", device.transport_label, device.serial)
                } else {
                    format!("{} • {serial_lbl} {}", st.status_line, device.serial)
                });
            } else {
                stack.set_visible_child_name("empty");
                window_title.set_title(spina_i18n::gettext("app_name"));
                window_title.set_subtitle(spina_i18n::gettext("status_no_device_selected"));
                empty_status.set_description(Some(&st.status_line));
                send_file_btn.set_sensitive(false);
                send_img_btn.set_sensitive(false);
                record_btn.set_sensitive(st.is_recording);
                shot_btn.set_sensitive(false);
                copy_shot_btn.set_sensitive(false);
                send_text_action.set_enabled(false);
                send_image_action.set_enabled(false);
                transfer_action.set_enabled(false);
                if let Some(btn) = active_prefs_send_image_btn
                    .borrow()
                    .as_ref()
                    .and_then(|w| w.upgrade())
                {
                    btn.set_sensitive(false);
                }
            }
        })
    };

    // Apply --demo-h264=<path> real FFmpeg decoded frame if supplied
    if let Some(ref h264_path) = opts.demo_h264 {
        match decode_annexb_file(Path::new(h264_path), VideoCodecKind::H264, true) {
            Ok(frame) => {
                let fw = frame.width;
                let fh = frame.height;
                let backend = frame.backend_name.clone();
                let path_used = video_stage.present_frame(frame);
                let mut st = state.borrow_mut();
                st.mirror_active = true;
                st.decoder_status = format!(
                    "Decoded {fw}×{fh} H.264 via {backend} ({path_used})"
                );
                st.status_line = format!(
                    "Real H.264 frame decoded ({fw}×{fh}, {backend}, {path_used})"
                );
            }
            Err(err) => {
                state.borrow_mut().status_line = format!("Failed to decode H.264 fixture: {err}");
            }
        }
    }

    // Sidebar population
    let rebuild_sidebar: Rc<dyn Fn()> = {
        let state = Rc::clone(&state);
        let device_list = device_list.clone();
        let render_detail = Rc::clone(&render_detail);
        let rebuilding = Rc::clone(&rebuilding);
        Rc::new(move || {
            let (rows_snapshot, sel_idx) = {
                let st = state.borrow();
                (st.devices.clone(), st.selected_index)
            };
            rebuilding.set(true);
            while let Some(child) = device_list.first_child() {
                device_list.remove(&child);
            }
            for dev in &rows_snapshot {
                let row = gtk::ListBoxRow::new();
                let hbox = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(ds_tokens::SPACE_10)
                    .margin_start(ds_tokens::SPACE_10)
                    .margin_end(ds_tokens::SPACE_10)
                    .margin_top(ds_tokens::SPACE_SM)
                    .margin_bottom(ds_tokens::SPACE_SM)
                    .build();
                let dot = gtk::Image::builder()
                    .icon_name(if dev.online {
                        "media-record-symbolic"
                    } else {
                        "network-offline-symbolic"
                    })
                    .pixel_size(12)
                    .build();
                dot.add_css_class(if dev.online {
                    "amirror-status-dot-online"
                } else {
                    "amirror-status-dot-offline"
                });

                let vbox = gtk::Box::builder()
                    .orientation(gtk::Orientation::Vertical)
                    .spacing(ds_tokens::SPACE_2XS)
                    .build();
                let title = gtk::Label::builder().label(&dev.display_name).xalign(0.0).build();
                title.add_css_class("heading");
                let mut sub_parts = vec![dev.transport_label.clone(), dev.resolution.clone()];
                if let Some(bat) = dev.battery {
                    sub_parts.push(format!("{}%", bat.level));
                }
                let sub = gtk::Label::builder()
                    .label(&sub_parts.join(" • "))
                    .xalign(0.0)
                    .build();
                sub.add_css_class("caption");
                sub.add_css_class("dim-label");

                vbox.append(&title);
                vbox.append(&sub);
                hbox.append(&dot);
                hbox.append(&vbox);
                row.set_child(Some(&hbox));
                device_list.append(&row);
            }
            if let Some(idx) = sel_idx {
                if let Some(row) = device_list.row_at_index(idx as i32) {
                    device_list.select_row(Some(&row));
                }
            }
            state.borrow_mut().selected_index = sel_idx;
            rebuilding.set(false);
            render_detail();
        })
    };

    {
        let state = Rc::clone(&state);
        let render_detail = Rc::clone(&render_detail);
        let load_prof = Rc::clone(&load_selected_profile);
        let rebuilding = Rc::clone(&rebuilding);
        let k_sel = kernel.clone();
        device_list.connect_row_selected(move |_, maybe_row| {
            if rebuilding.get() { return; }
            let next_idx = maybe_row.map(|r| r.index().max(0) as usize);
            let sel_ser = {
                let mut st = state.borrow_mut();
                st.selected_index = next_idx;
                next_idx.and_then(|i| st.devices.get(i)).map(|d| d.serial.clone())
            };
            if let Some(ref k) = k_sel { let _ = k.device_select(sel_ser.as_deref()); }
            load_prof();
            render_detail();
        });
    }

    // Start / Stop live mirroring (shared by Mirror, Phone Camera, Flip, Torch, Flex VD)
    let launch_session: Rc<dyn Fn(Option<String>)> = {
        let state = Rc::clone(&state);
        let kernel = kernel.clone();
        let overlay = toast_overlay.clone();
        let render = Rc::clone(&render_detail);
        let stage = video_stage.clone();
        let demo_h264 = opts.demo_h264.clone();
        Rc::new(move |serial_override: Option<String>| {
            if let Some(ref h264_path) = demo_h264 {
                if let Ok(frame) = decode_annexb_file(Path::new(h264_path), VideoCodecKind::H264, true) {
                    let (fw, fh, backend) = (frame.width, frame.height, frame.backend_name.clone());
                    stage.present_frame(frame);
                    let mut st = state.borrow_mut();
                    st.mirror_active = true;
                    st.last_frame_size = (fw, fh);
                    LAST_FRAME_DIMS.store(pack_dims(fw, fh), Ordering::Release);
                    st.decoder_status = format!("Decoded {fw}×{fh} H.264 via {backend}");
                    drop(st);
                    render();
                }
                return;
            }
            let (device, selected_serial, selected_prefs, cam_mode, cam_facing, cam_torch, flex) = {
                let st = state.borrow();
                let selected_dev = st.selected_index.and_then(|i| st.devices.get(i));
                let dev = if let Some(ref ser) = serial_override {
                    st.devices.iter().find(|d| d.serial == *ser).cloned()
                } else {
                    selected_dev.cloned()
                };
                let selected_prefs = st.prefs.borrow().clone();
                (
                    dev,
                    selected_dev.map(|d| d.serial.clone()),
                    selected_prefs,
                    st.camera_mode,
                    st.camera_facing,
                    st.camera_torch,
                    st.flex_display,
                )
            };
            let prefs = if let Some(ref target) = device {
                let all_prefs = (selected_serial.as_deref() != Some(target.serial.as_str()))
                    .then(|| kernel.as_ref().and_then(|k| k.prefs_get().ok()))
                    .flatten();
                AppPreferences::resolve_session_prefs(
                    target,
                    selected_serial.as_deref(),
                    &selected_prefs,
                    all_prefs.as_ref(),
                )
            } else {
                AppPreferences::default()
            };
            if let Some(rec_msg) = stop_active_session(&state, kernel.as_ref()) {
                overlay.add_toast(plain_toast(&rec_msg));
            }
            stage.clear_frame();
            { let mut st = state.borrow_mut(); st.camera_mode = cam_mode; st.camera_facing = cam_facing; st.camera_torch = cam_torch; st.flex_display = flex; }
            let Some(device) = device.filter(|d| d.online) else { state.borrow_mut().camera_mode = false; state.borrow_mut().camera_torch = false; stage.clear_frame(); render(); overlay.add_toast(adw::Toast::new("Select an online Android device first.")); return; };
            let Some(ref k) = kernel else { state.borrow_mut().camera_mode = false; state.borrow_mut().camera_torch = false; stage.clear_frame(); render(); overlay.add_toast(adw::Toast::new("Core kernel unavailable.")); return; };
            let Some(jar_path) = find_scrcpy_server_jar() else {
                state.borrow_mut().camera_mode = false; state.borrow_mut().camera_torch = false; stage.clear_frame();
                state.borrow_mut().status_line = "scrcpy-server 5.0.1 jar not found — set AMIRROR_SCRCPY_SERVER_PATH.".to_string();
                render(); overlay.add_toast(adw::Toast::new("scrcpy-server 5.0.1 jar not found — set AMIRROR_SCRCPY_SERVER_PATH.")); return;
            };
            let Some(adb_path) = locate_adb_path() else {
                state.borrow_mut().camera_mode = false; state.borrow_mut().camera_torch = false; stage.clear_frame();
                state.borrow_mut().status_line = "adb was not found on PATH or standard SDK locations.".to_string();
                render(); overlay.add_toast(adw::Toast::new("adb was not found on PATH or standard SDK locations.")); return;
            };
            let audio_on = !cam_mode && prefs.audio_enabled;
            let mut cfg_req = serde_json::json!({
                "adb_path": adb_path.to_string_lossy(), "port": 5037,
                "serial": device.serial, "hardware_serial": device.hardware_serial,
                "server_jar_path": jar_path.to_string_lossy(), "clipboard_agent_available": false,
                "overrides": {
                    "video_quality": prefs.video_quality, "max_fps": prefs.target_fps.max(1),
                    "audio_enabled": audio_on, "stay_awake": prefs.keep_phone_screen_awake,
                    "auto_reconnect": prefs.auto_reconnect,
                },
            });
            if cam_mode {
                cfg_req["camera_config"] = serde_json::json!({ "facing": cam_facing, "torch": cam_facing == "back" && cam_torch });
            } else if flex {
                let (vw, vh, sc) = stage.viewport_size();
                let (fw, fh) = k.normalize_flex_display_size(vw.max(360.0), vh.max(640.0), sc).unwrap_or((1080, 1920));
                cfg_req["new_display"] = serde_json::json!({ "width": fw, "height": fh, "dpi": 240, "flex_display": true, "no_vd_destroy_content": false });
            }
            let cfg = match k.session_build_config(&cfg_req) {
                Ok(c) => c,
                Err(err) => { state.borrow_mut().camera_mode = false; state.borrow_mut().camera_torch = false; stage.clear_frame(); render(); overlay.add_toast(adw::Toast::new(&err)); return; }
            };
            k.session_focus("register", Some(&device.serial), device.hardware_serial.as_deref(), Some("connecting"), Some(&cfg));
            let _ = k.session_set_audio(None, Some(!audio_on));
            let st_cb = Rc::clone(&state); let render_cb = Rc::clone(&render); let stage_cb = stage.clone();
            let overlay_cb = overlay.clone(); let k_cb = Arc::clone(k);
            let sync_mode = if cam_mode { "off".to_string() } else { prefs.clipboard_sync_mode.clone() };
            let active_serial = device.serial.clone(); let auto_recon = !cam_mode && prefs.auto_reconnect;
            match LiveMirrorSession::start(Arc::clone(k), cfg, audio_on, move |ev| match ev {
                SessionUiEvent::FrameReady => {
                    let frame_opt = st_cb.borrow().session.as_ref().and_then(|s| s.take_latest_frame());
                    if let Some(frame) = frame_opt {
                        let (fw, fh) = (frame.width, frame.height);
                        let was_empty = !stage_cb.has_frame();
                        st_cb.borrow_mut().last_frame_size = (fw, fh);
                        LAST_FRAME_DIMS.store(pack_dims(fw, fh), Ordering::Release);
                        let p = PENDING_FLEX_TARGET.load(Ordering::Acquire);
                        if p != 0 && ((p >> 32) as u32).abs_diff(fw) <= 2 && (p as u32).abs_diff(fh) <= 2 {
                            PENDING_FLEX_TARGET.store(0, Ordering::Release);
                        }
                        stage_cb.present_frame(frame);
                        if was_empty { render_cb(); }
                    }
                }
                SessionUiEvent::DecoderBackend(backend) => { st_cb.borrow_mut().decoder_status = format!("Decoder: {backend}"); render_cb(); }
                SessionUiEvent::DecoderError(err) => { st_cb.borrow_mut().decoder_status = format!("Decoder error: {err}"); render_cb(); }
                SessionUiEvent::Status { kind, message, .. } => {
                    let desc = describe_status_kind(kind, &message);
                    match kind {
                        AMIRROR_STATUS_CONNECTED => {
                            k_cb.session_focus("update", None, None, Some("connected"), None);
                            let (started_audio, active_audio, clip_mode, in_cam, is_flex) = {
                                let mut st = st_cb.borrow_mut();
                                st.session_connected = true; st.status_line = desc;
                                (st.session_started_with_audio, st.active_session_audio_enabled, st.active_session_clip_mode.clone(), st.camera_mode, st.flex_display)
                            };
                            if started_audio && active_audio { let _ = pipewire_audio_start(k_cb.session_id); }
                            let _ = k_cb.set_clipboard_privacy(if in_cam { "off" } else { &clip_mode }, false);
                            if is_flex && !in_cam {
                                FORCE_FLEX_RESIZE.store(true, Ordering::Release);
                                let pgen = FLEX_PROBE_GEN.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
                                gtk::glib::idle_add_once(move || FLEX_RESIZE_MEASURER.with(|s| { if let Some(cb) = s.borrow().as_ref() { cb(pgen, true); } }));
                            }
                            render_cb();
                        }
                        AMIRROR_STATUS_RECORDING_SAVED | AMIRROR_STATUS_RECORDING_PARTIAL | AMIRROR_STATUS_RECORDING_CORRUPT => {
                            let (fin_id, rec_active, _) = format_recording_outcome(&k_cb);
                            let mut st = st_cb.borrow_mut();
                            if fin_id > 0 && fin_id <= st.last_reported_recording_id { return; }
                            if fin_id > st.last_reported_recording_id { st.last_reported_recording_id = fin_id; }
                            if !rec_active {
                                st.is_recording = false;
                                st.status_line = desc.clone();
                            }
                            drop(st);
                            render_cb();
                            overlay_cb.add_toast(plain_toast(&desc));
                        }
                        AMIRROR_STATUS_CLIPBOARD => {
                            let (focused, mode, connected, in_cam) = {
                                let st = st_cb.borrow();
                                (st.window_focused, st.active_session_clip_mode.clone(), st.session_connected, st.camera_mode)
                            };
                            if !connected || in_cam { return; }
                            let decision = evaluate_clipboard_policy(detect_display_server(), &mode, focused, false, false, false);
                            if matches!(decision, ClipboardAccessDecision::AllowFocused | ClipboardAccessDecision::AllowManualSend) {
                                if let Some(display) = gtk::gdk::Display::default() {
                                    display.clipboard().set_text(&message);
                                    st_cb.borrow_mut().last_local_clip = message;
                                }
                            }
                        }
                        AMIRROR_STATUS_DISCONNECTED | AMIRROR_STATUS_NO_DATA => {
                            pipewire_audio_stop();
                            if st_cb.borrow().active_session_auto_reconnect {
                                k_cb.session_focus("update", None, None, Some("disconnected"), None);
                                let mut st = st_cb.borrow_mut(); st.session_connected = false;
                                st.status_line = format!("{desc} — waiting for auto-reconnect");
                            } else {
                                let rec_msg = stop_active_session(&st_cb, Some(&k_cb));
                                st_cb.borrow_mut().status_line = rec_msg.clone().unwrap_or_else(|| desc.clone());
                                if let Some(m) = rec_msg { overlay_cb.add_toast(plain_toast(&m)); }
                            }
                            stage_cb.clear_frame(); render_cb(); overlay_cb.add_toast(plain_toast(&desc));
                        }
                        AMIRROR_STATUS_UNDECODABLE | AMIRROR_STATUS_TEARDOWN_ERROR => {
                            let was_active = st_cb.borrow().mirror_active || st_cb.borrow().session.is_some();
                            let rec_msg = stop_active_session(&st_cb, Some(&k_cb));
                            st_cb.borrow_mut().status_line = rec_msg.clone().unwrap_or_else(|| desc.clone());
                            stage_cb.clear_frame(); render_cb();
                            if let Some(m) = rec_msg { overlay_cb.add_toast(plain_toast(&m)); }
                            if was_active { overlay_cb.add_toast(plain_toast(&desc)); }
                        }
                        _ => { st_cb.borrow_mut().status_line = desc; render_cb(); }
                    }
                }
            }) {
                Ok(sess) => {
                    let mut st = state.borrow_mut();
                    st.session = Some(sess); st.mirror_active = true; st.session_connected = false;
                    st.session_generation = st.session_generation.wrapping_add(1);
                    st.active_session_serial = Some(active_serial); st.active_session_clip_mode = sync_mode;
                    st.session_clip_user_overridden = false; st.active_session_auto_reconnect = auto_recon;
                    st.active_session_audio_enabled = audio_on; st.session_started_with_audio = audio_on;
                    st.last_reported_recording_id = 0;
                    st.last_local_clip.clear(); st.status_line = "Starting live mirroring session...".to_string();
                    drop(st); render();
                }
                Err(err) => { state.borrow_mut().camera_mode = false; state.borrow_mut().camera_torch = false; stage.clear_frame(); k.session_focus("close", None, None, None, None); render(); overlay.add_toast(plain_toast(&format!("Failed to start mirror: {err}"))); }
            }
        })
    };
    {
        let state = Rc::clone(&state); let overlay = toast_overlay.clone(); let k_st = kernel.clone();
        let render = Rc::clone(&render_detail); let stage = video_stage.clone(); let launch = Rc::clone(&launch_session);
        start_btn.connect_clicked(move |_| {
            if state.borrow().mirror_active {
                let rec_msg = stop_active_session(&state, k_st.as_ref());
                state.borrow_mut().status_line = rec_msg.clone().unwrap_or_else(|| "Mirroring stopped".to_string());
                stage.clear_frame(); render();
                overlay.add_toast(plain_toast(rec_msg.as_deref().unwrap_or("Mirroring stopped.")));
            } else { launch(None); }
        });
    }
    {
        let state = Rc::clone(&state); let render = Rc::clone(&render_detail); let k_st = kernel.clone(); let overlay = toast_overlay.clone();
        let stage = video_stage.clone(); let launch = Rc::clone(&launch_session);
        cam_btn.connect_clicked(move |_| {
            let (in_cam, active) = { let st = state.borrow(); (st.camera_mode, st.mirror_active) };
            if in_cam && active {
                if let Some(m) = stop_active_session(&state, k_st.as_ref()) { overlay.add_toast(plain_toast(&m)); }
                state.borrow_mut().camera_mode = false; stage.clear_frame(); render(); return;
            }
            { let mut st = state.borrow_mut(); st.flex_display = false; st.camera_mode = true; st.camera_facing = "back"; st.camera_torch = false; }
            launch(None);
        });
    }
    {
        let state = Rc::clone(&state); let launch = Rc::clone(&launch_session); let overlay = toast_overlay.clone();
        flip_btn.connect_clicked(move |_| {
            let (restart, target) = {
                let mut st = state.borrow_mut();
                if !st.camera_mode { return; }
                let ser = if st.mirror_active { st.active_session_serial.clone() } else { None };
                if st.mirror_active && ser.is_none() { overlay.add_toast(adw::Toast::new("Active camera session device not found.")); return; }
                if let Some(ref s) = ser {
                    if !st.devices.iter().any(|d| d.serial == *s && d.online) { overlay.add_toast(adw::Toast::new("Active camera device is offline.")); return; }
                }
                st.camera_facing = if st.camera_facing == "front" { "back" } else { "front" };
                st.camera_torch = false;
                (st.mirror_active, ser)
            };
            if restart { launch(target); }
        });
    }
    {
        let state = Rc::clone(&state); let launch = Rc::clone(&launch_session); let overlay = toast_overlay.clone();
        torch_btn.connect_clicked(move |_| {
            let (restart, target) = {
                let mut st = state.borrow_mut();
                if !st.camera_mode || st.camera_facing != "back" { return; }
                let ser = if st.mirror_active { st.active_session_serial.clone() } else { None };
                if st.mirror_active && ser.is_none() { overlay.add_toast(adw::Toast::new("Active camera session device not found.")); return; }
                if let Some(ref s) = ser {
                    if !st.devices.iter().any(|d| d.serial == *s && d.online) { overlay.add_toast(adw::Toast::new("Active camera device is offline.")); return; }
                }
                st.camera_torch = !st.camera_torch;
                (st.mirror_active, ser)
            };
            if restart { launch(target); }
        });
    }
    {
        let state = Rc::clone(&state); let k_rec = kernel.clone(); let overlay = toast_overlay.clone(); let render = Rc::clone(&render_detail);
        record_btn.connect_clicked(move |_| {
            let Some(ref k) = k_rec else { overlay.add_toast(adw::Toast::new("Core kernel unavailable.")); return; };
            let active = state.borrow().is_recording;
            if active {
                match k.stop_recording() {
                    Ok(()) => {
                        let (fin_id, rec_active, outcome) = format_recording_outcome(k);
                        let mut st = state.borrow_mut();
                        if fin_id > st.last_reported_recording_id { st.last_reported_recording_id = fin_id; }
                        if !rec_active { st.is_recording = false; }
                        if let Some(ref msg) = outcome { if !rec_active { st.status_line = msg.clone(); } }
                        drop(st); render();
                        if let Some(msg) = outcome { overlay.add_toast(plain_toast(&msg)); }
                    }
                    Err(rc) => { state.borrow_mut().is_recording = false; render(); overlay.add_toast(plain_toast(&format!("Stop recording failed ({rc})."))); }
                }
            } else {
                match capture_output_path(true, "mp4") {
                    Ok(path) => match k.start_recording(&path) {
                        Ok(()) => {
                            let mut st = state.borrow_mut(); st.is_recording = true;
                            st.status_line = format!("Recording to {}", path.display());
                            drop(st); render(); overlay.add_toast(plain_toast(&format!("Recording started: {}", path.display())));
                        }
                        Err(rc) => overlay.add_toast(plain_toast(&format!("Could not start recording ({rc})."))),
                    },
                    Err(err) => overlay.add_toast(plain_toast(&err)),
                }
            }
        });
    }
    {
        let stage = video_stage.clone(); let overlay = toast_overlay.clone();
        shot_btn.connect_clicked(move |_| {
            let Some(tex) = stage.snapshot_texture() else { overlay.add_toast(adw::Toast::new("No video frame available yet.")); return; };
            match capture_output_path(false, "png") {
                Ok(path) => match std::fs::write(&path, tex.save_to_png_bytes().as_ref()) {
                    Ok(()) => overlay.add_toast(plain_toast(&format!("Saved screenshot: {}", path.display()))),
                    Err(e) => overlay.add_toast(plain_toast(&format!("Failed to save screenshot: {e}"))),
                },
                Err(err) => overlay.add_toast(plain_toast(&err)),
            }
        });
    }
    {
        let stage = video_stage.clone(); let overlay = toast_overlay.clone();
        copy_shot_btn.connect_clicked(move |_| {
            let Some(tex) = stage.snapshot_texture() else { overlay.add_toast(adw::Toast::new("No video frame available yet.")); return; };
            if let Some(display) = gtk::gdk::Display::default() {
                display.clipboard().set_texture(&tex);
                overlay.add_toast(adw::Toast::new("Screenshot copied to clipboard."));
            } else {
                overlay.add_toast(adw::Toast::new("Display clipboard unavailable."));
            }
        });
    }
    // Debounced Flex Virtual Display live resize (post-layout remeasure on main thread; no glib::timeout_add*)
    {
        let (st_m, k_m, stage_m) = (Rc::clone(&state), kernel.clone(), video_stage.clone());
        FLEX_RESIZE_MEASURER.with(|slot| *slot.borrow_mut() = Some(Rc::new(move |probe_gen, force| {
            let Some(ref k) = k_m else { return; };
            if FLEX_PROBE_GEN.load(Ordering::Acquire) != probe_gen { return; }
            { let st = st_m.borrow(); if !st.flex_display || st.camera_mode || !st.mirror_active || !st.session_connected { return; } }
            let eff_force = force || FORCE_FLEX_RESIZE.swap(false, Ordering::AcqRel);
            let ((w, h, sc), k_bg) = (stage_m.viewport_size(), Arc::clone(k));
            std::thread::spawn(move || {
                let Some((tw, th)) = k_bg.normalize_flex_display_size(w, h, sc) else { return; };
                let last_p = LAST_FRAME_DIMS.load(Ordering::Acquire);
                let pend_p = PENDING_FLEX_TARGET.load(Ordering::Acquire);
                // Keep the original watchdog alive when duplicate notifications resolve to the pending target.
                if should_skip_flex_resize(last_p, pend_p, tw, th, eff_force) { return; }
                let gen = FLEX_RESIZE_GEN.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
                PENDING_FLEX_TARGET.store(pack_dims(tw, th), Ordering::Release);
                let evt = AmirrorInputEvent { session_id: k_bg.session_id, kind: AMIRROR_INPUT_DISPLAY_ACTION, action: DISPLAY_ACTION_RESIZE, arg0: tw as i32, arg1: th as i32, x: 0.0, y: 0.0, data: std::ptr::null(), len: 0 };
                if k_bg.send_input(&evt).is_ok() {
                    std::thread::sleep(std::time::Duration::from_secs(3));
                    if FLEX_RESIZE_GEN.load(Ordering::Acquire) == gen {
                        let lp = LAST_FRAME_DIMS.load(Ordering::Acquire);
                        PENDING_FLEX_TARGET.store(0, Ordering::Release);
                        if ((lp >> 32) as u32).abs_diff(tw) > 2 || (lp as u32).abs_diff(th) > 2 {
                            let _ = k_bg.send_input(&AmirrorInputEvent { session_id: k_bg.session_id, kind: AMIRROR_INPUT_DISPLAY_ACTION, action: DISPLAY_ACTION_RESET_VIDEO, arg0: 0, arg1: 0, x: 0.0, y: 0.0, data: std::ptr::null(), len: 0 });
                        }
                    }
                } else {
                    if FLEX_RESIZE_GEN.load(Ordering::Acquire) == gen { PENDING_FLEX_TARGET.store(0, Ordering::Release); }
                }
            });
        })));
    }
    let schedule_flex_resize: Rc<dyn Fn()> = Rc::new({ let st = Rc::clone(&state); move || {
        let pgen = { let mut s = st.borrow_mut(); if !s.flex_display || s.camera_mode || !s.mirror_active { return; } s.flex_resize_gen = FLEX_PROBE_GEN.fetch_add(1, Ordering::AcqRel).wrapping_add(1); s.flex_resize_gen };
        std::thread::spawn(move || { std::thread::sleep(std::time::Duration::from_millis(280)); if FLEX_PROBE_GEN.load(Ordering::Acquire) == pgen { gtk::glib::idle_add_once(move || FLEX_RESIZE_MEASURER.with(|s| { if let Some(cb) = s.borrow().as_ref() { cb(pgen, false); } })); } });
    }});
    {
        let state = Rc::clone(&state); let render = Rc::clone(&render_detail); let launch = Rc::clone(&launch_session); let sched = Rc::clone(&schedule_flex_resize); let overlay = toast_overlay.clone();
        flex_btn.connect_clicked(move |_| {
            let (restart, target, turned_on) = {
                let mut st = state.borrow_mut();
                let ser = if st.mirror_active { st.active_session_serial.clone() } else { None };
                if st.mirror_active {
                    let Some(ref s) = ser else { overlay.add_toast(adw::Toast::new("Active mirror session device not found.")); return; };
                    if !st.devices.iter().any(|d| d.serial == *s && d.online) { overlay.add_toast(adw::Toast::new("Active mirror device is offline.")); return; }
                }
                st.camera_mode = false; st.camera_torch = false;
                st.flex_display = !st.flex_display;
                if !st.flex_display { FLEX_RESIZE_GEN.fetch_add(1, Ordering::AcqRel); PENDING_FLEX_TARGET.store(0, Ordering::Release); }
                (st.mirror_active, ser, st.flex_display)
            };
            render();
            if restart { launch(target); if turned_on { sched(); } }
        });
    }
    let (s1, s2, s3, s4, s5) = (Rc::clone(&schedule_flex_resize), Rc::clone(&schedule_flex_resize), Rc::clone(&schedule_flex_resize), Rc::clone(&schedule_flex_resize), Rc::clone(&schedule_flex_resize));
    window.connect_default_width_notify(move |_| s1()); window.connect_default_height_notify(move |_| s2()); window.connect_maximized_notify(move |_| s3()); split_view.connect_show_sidebar_notify(move |_| s4()); split_view.connect_collapsed_notify(move |_| s5());

    // Focused Wayland clipboard sync (never reads when unfocused on Wayland!)
    {
        let state = Rc::clone(&state);
        let kernel = kernel.clone();
        window.connect_is_active_notify(move |win| {
            let focused = win.is_active();
            state.borrow_mut().window_focused = focused;
            if !focused {
                return;
            }
            let (connected, session_gen, mode, in_cam) = {
                let st = state.borrow();
                (
                    st.session_connected,
                    st.session_generation,
                    st.active_session_clip_mode.clone(),
                    st.camera_mode,
                )
            };
            if !connected || in_cam {
                return;
            }
            let Some(display) = gtk::gdk::Display::default() else {
                return;
            };
            let mime_types: Vec<String> = display
                .clipboard()
                .formats()
                .mime_types()
                .iter()
                .map(|s| s.to_string())
                .collect();
            let decision = evaluate_clipboard_policy(
                detect_display_server(),
                &mode,
                focused,
                false,
                false,
                false,
            );
            if !matches!(decision, ClipboardAccessDecision::AllowFocused) {
                return;
            }
            let Some(ref k) = kernel else {
                return;
            };
            let type_refs: Vec<&str> = mime_types.iter().map(String::as_str).collect();
            let effective_types: &[&str] = if type_refs.is_empty() {
                &["text/plain"]
            } else {
                &type_refs
            };
            if !k
                .check_clipboard_privacy(&mode, effective_types, false, false)
                .unwrap_or(false)
            {
                return;
            }
            let st_read = Rc::clone(&state);
            let k_read = Arc::clone(k);
            display.clipboard().read_text_async(gtk::gio::Cancellable::NONE, move |res| {
                let Ok(Some(gstr)) = res else {
                    return;
                };
                let text = gstr.to_string();
                let still_allowed = {
                    let st = st_read.borrow();
                    st.window_focused
                        && st.session_connected
                        && st.session_generation == session_gen
                        && st.active_session_clip_mode != "off"
                        && !text.is_empty()
                        && text != st.last_local_clip
                };
                if !still_allowed {
                    return;
                }
                let seq = CLIP_SEQ.fetch_add(1, Ordering::Relaxed);
                if k_read.set_clipboard(seq, false, &text).is_ok() {
                    st_read.borrow_mut().last_local_clip = text;
                }
            });
        });
    }

    // Send Text dialog
    {
        let win_weak = window.downgrade();
        let state = Rc::clone(&state);
        let kernel = kernel.clone();
        let overlay = toast_overlay.clone();
        send_text_action.connect_activate(move |_, _| {
            let Some(win) = win_weak.upgrade() else {
                return;
            };
            let (device, in_cam) = {
                let st = state.borrow();
                (st.selected_index.and_then(|i| st.devices.get(i)).cloned(), st.camera_mode)
            };
            if in_cam {
                overlay.add_toast(adw::Toast::new("Send Text is disabled in Phone Camera mode."));
                return;
            }
            let Some(device) = device.filter(|d| d.online) else {
                overlay.add_toast(adw::Toast::new("Select an online device to send text."));
                return;
            };

            let dialog = adw::AlertDialog::builder()
                .heading(spina_i18n::gettext("mirror_send_text_title"))
                .body(&format!("{} ({})", spina_i18n::gettext("mirror_send_text_subtitle"), device.display_name))
                .build();
            let entry = gtk::Entry::builder()
                .placeholder_text(spina_i18n::gettext("mirror_send_text_placeholder"))
                .hexpand(true)
                .build();
            entry.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("action_send_text"))]);
            dialog.set_extra_child(Some(&entry));
            dialog.add_response("cancel", spina_i18n::gettext("common_cancel"));
            dialog.add_response("send", spina_i18n::gettext("common_send"));
            dialog.set_response_appearance("send", adw::ResponseAppearance::Suggested);
            dialog.set_default_response(Some("send"));
            dialog.set_close_response("cancel");

            let state_c = Rc::clone(&state);
            let kernel_c = kernel.clone();
            let overlay_c = overlay.clone();
            let serial = device.serial.clone();
            dialog.connect_response(None, move |_dlg, response| {
                if response != "send" {
                    return;
                }
                let text = entry.text().to_string();
                if text.is_empty() {
                    return;
                }
                let Some(ref k) = kernel_c else {
                    overlay_c.add_toast(adw::Toast::new("Core kernel unavailable."));
                    return;
                };
                let inject_into_active = {
                    let st = state_c.borrow();
                    st.session_connected
                        && st.active_session_serial.as_deref() == Some(serial.as_str())
                };
                if inject_into_active {
                    match k.inject_text(&text) {
                        Ok(()) => overlay_c.add_toast(adw::Toast::new("Sent text to Android.")),
                        Err(rc) => overlay_c.add_toast(adw::Toast::new(&format!("Send Text failed (rc={rc})."))),
                    }
                    return;
                }
                let Some(jar_path) = find_scrcpy_server_jar() else {
                    overlay_c.add_toast(adw::Toast::new(
                        "Start mirroring or set AMIRROR_SCRCPY_SERVER_PATH to send text.",
                    ));
                    return;
                };
                let k_bg = Arc::clone(k);
                let serial_bg = serial.clone();
                std::thread::spawn(move || {
                    let res = k_bg.send_clipboard_text_standalone(&serial_bg, &jar_path, &text, true);
                    gtk::glib::idle_add_once(move || {
                        TEXT_HANDLER.with(|slot| {
                            if let Some(cb) = slot.borrow().as_ref() {
                                cb(res);
                            }
                        });
                    });
                });
            });
            dialog.present(Some(&win));
        });
    }
    window.add_action(&send_text_action);

    // Send Image Clipboard action (matches macOS AppState+Phase3 UploadProvider protocol)
    {
        let state = Rc::clone(&state);
        let kernel = kernel.clone();
        let show_toast = Rc::clone(&show_toast);
        send_image_action.connect_activate(move |_, _| {
            let (device, sync_mode, in_cam) = {
                let st = state.borrow();
                let dev = st.selected_index.and_then(|i| st.devices.get(i)).cloned();
                let mode = st.prefs.borrow().clipboard_sync_mode.clone();
                (dev, mode, st.camera_mode)
            };
            if in_cam {
                show_toast("Clipboard is disabled in Phone Camera mode.");
                return;
            }
            let Some(device) = device.filter(|d| d.online) else {
                show_toast("Connect an online Android device first.");
                return;
            };
            if sync_mode != "textAndImages" {
                show_toast("Select Text & Images mode in Settings first.");
                return;
            }
            let Some(ref k) = kernel else {
                show_toast("Core library unavailable.");
                return;
            };
            let Some(display) = gtk::gdk::Display::default() else {
                show_toast("Display clipboard unavailable.");
                return;
            };
            let mime_types: Vec<String> = display
                .clipboard()
                .formats()
                .mime_types()
                .iter()
                .map(|s| s.to_string())
                .collect();
            let pre_refs: Vec<&str> = if mime_types.is_empty() {
                vec!["image/png"]
            } else {
                mime_types.iter().map(String::as_str).collect()
            };
            if !matches!(k.check_clipboard_privacy_with_kind(&sync_mode, &pre_refs, false, false, true), Ok(true)) {
                show_toast("Blocked by clipboard privacy policy.");
                return;
            }
            let Some(adb_path) = locate_adb_path() else {
                show_toast("adb unavailable on this system.");
                return;
            };
            let Some(helper_apk) = find_image_clipboard_helper_apk() else {
                show_toast(
                    "amirror.apk is not installed (set AMIRROR_APK_PATH).",
                );
                return;
            };

            let k_bg = Arc::clone(k);
            let serial = device.serial.clone();
            let hw_serial = device.hardware_serial.clone();
            let display_name = device.display_name.clone();
            let show_toast_cb = Rc::clone(&show_toast);
            display
                .clipboard()
                .read_texture_async(gtk::gio::Cancellable::NONE, move |res| {
                    let Ok(Some(texture)) = res else {
                        show_toast_cb("Copy an image to the clipboard first.");
                        return;
                    };
                    let png_glib = texture.save_to_png_bytes();
                    let png_b64 = gtk::glib::base64_encode(png_glib.as_ref()).to_string();
                    show_toast_cb(&format!("Sending clipboard image to {display_name}..."));
                    let k_worker = Arc::clone(&k_bg);
                    let adb_worker = adb_path.clone();
                    let apk_worker = helper_apk.clone();
                    let ser_worker = serial.clone();
                    let hw_worker = hw_serial.clone();
                    let name_worker = display_name.clone();
                    let mimes_worker = mime_types.clone();
                    let mode_worker = sync_mode.clone();
                    std::thread::spawn(move || {
                        let type_refs: Vec<&str> = if mimes_worker.is_empty() {
                            vec!["image/png"]
                        } else {
                            mimes_worker.iter().map(String::as_str).collect()
                        };
                        let outcome = k_worker
                            .clipboard_host_changed_image_with_mode(
                                &adb_worker,
                                &ser_worker,
                                hw_worker.as_deref(),
                                &apk_worker,
                                &png_b64,
                                &type_refs,
                                Some(&mode_worker),
                                false,
                                false,
                                true,
                                true,
                            )
                            .map(|()| name_worker);
                        gtk::glib::idle_add_once(move || {
                            IMAGE_HANDLER.with(|slot| {
                                if let Some(cb) = slot.borrow().as_ref() {
                                    cb(outcome);
                                }
                            });
                        });
                    });
                });
        });
    }
    window.add_action(&send_image_action);

    // Transfer Files action
    {
        let win_weak = window.downgrade();
        let state = Rc::clone(&state);
        let kernel = kernel.clone();
        let overlay = toast_overlay.clone();
        transfer_action.connect_activate(move |_, _| {
            let Some(win) = win_weak.upgrade() else {
                return;
            };
            let device = {
                let st = state.borrow();
                st.selected_index.and_then(|i| st.devices.get(i)).cloned()
            };
            let Some(device) = device.filter(|d| d.online) else {
                overlay.add_toast(adw::Toast::new("Select an online device to transfer files."));
                return;
            };
            let Some(ref k) = kernel else {
                overlay.add_toast(adw::Toast::new("Core kernel unavailable."));
                return;
            };
            let k_bg = Arc::clone(k);
            let serial_bg = device.serial.clone();
            let overlay_c = overlay.clone();
            open_file_transfer_dialog(&win, move |maybe_path| {
                let Some(local_str) = maybe_path else {
                    return;
                };
                overlay_c.add_toast(adw::Toast::new("Transferring file via ADB..."));
                let k_push = Arc::clone(&k_bg);
                let ser = serial_bg.clone();
                std::thread::spawn(move || {
                    let res = k_push.adb_push_file(&ser, Path::new(&local_str));
                    gtk::glib::idle_add_once(move || {
                        PUSH_HANDLER.with(|slot| {
                            if let Some(cb) = slot.borrow().as_ref() {
                                cb(res);
                            }
                        });
                    });
                });
            });
        });
    }
    window.add_action(&transfer_action);

    // Wi-Fi ADB connect / Android 11+ pair dialog
    let wifi_adb_action = gtk::gio::SimpleAction::new("wifi-adb", None);
    {
        let win_weak = window.downgrade();
        let state = Rc::clone(&state);
        let kernel = kernel.clone();
        let overlay = toast_overlay.clone();
        let demo_c = opts.demo;
        wifi_adb_action.connect_activate(move |_, _| {
            let Some(win) = win_weak.upgrade() else {
                return;
            };
            let dialog = adw::Dialog::builder()
                .title(spina_i18n::gettext("wifi_title"))
                .content_width(440)
                .build();

            let toolbar = adw::ToolbarView::new();
            let header = adw::HeaderBar::new();
            toolbar.add_top_bar(&header);

            let body = gtk::Box::builder()
                .orientation(gtk::Orientation::Vertical)
                .spacing(ds_tokens::SPACE_MD)
                .margin_start(ds_tokens::SPACE_LG)
                .margin_end(ds_tokens::SPACE_LG)
                .margin_top(ds_tokens::SPACE_MD)
                .margin_bottom(ds_tokens::SPACE_LG)
                .build();

            let connect_group = adw::PreferencesGroup::builder()
                .title(spina_i18n::gettext("wifi_device_endpoint"))
                .description(spina_i18n::gettext("wifi_subtitle"))
                .build();
            let host_row = adw::EntryRow::builder()
                .title(spina_i18n::gettext("wifi_host_port"))
                .build();
            let last_ep = state.borrow().last_wifi_adb_endpoint.clone();
            if !last_ep.is_empty() {
                host_row.set_text(&last_ep);
            }
            host_row.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("wifi_host_port"))]);
            connect_group.add(&host_row);
            body.append(&connect_group);

            let status_banner = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(ds_tokens::SPACE_SM)
                .visible(false)
                .build();
            status_banner.add_css_class("amirror-notice-banner");
            let status_icon = gtk::Image::builder()
                .icon_name("dialog-information-symbolic")
                .build();
            let status_lbl = gtk::Label::builder()
                .wrap(true)
                .xalign(0.0)
                .hexpand(true)
                .build();
            status_lbl.add_css_class("caption");
            status_banner.append(&status_icon);
            status_banner.append(&status_lbl);
            body.append(&status_banner);

            let pair_group = adw::PreferencesGroup::new();
            let pair_expander = adw::ExpanderRow::builder()
                .title(spina_i18n::gettext("wifi_pair_title"))
                .subtitle(spina_i18n::gettext("wifi_pair_subtitle"))
                .expanded(false)
                .build();
            let pair_endpoint_row = adw::EntryRow::builder()
                .title(spina_i18n::gettext("wifi_pairing_host_port"))
                .build();
            pair_endpoint_row.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("wifi_pairing_host_port"))]);
            let pair_code_row = adw::EntryRow::builder()
                .title(spina_i18n::gettext("wifi_six_digit_code"))
                .build();
            pair_code_row.update_property(&[gtk::accessible::Property::Label(spina_i18n::gettext("wifi_six_digit_code"))]);
            let pair_action_row = adw::ActionRow::builder()
                .title(spina_i18n::gettext("wifi_run_adb_pair"))
                .build();
            let pair_spinner = gtk::Spinner::builder()
                .spinning(false)
                .visible(false)
                .build();
            let pair_btn = gtk::Button::builder()
                .label(spina_i18n::gettext("wifi_pair_device"))
                .valign(gtk::Align::Center)
                .build();
            pair_btn.add_css_class("pill");
            pair_action_row.add_suffix(&pair_spinner);
            pair_action_row.add_suffix(&pair_btn);
            pair_expander.add_row(&pair_endpoint_row);
            pair_expander.add_row(&pair_code_row);
            pair_expander.add_row(&pair_action_row);
            pair_group.add(&pair_expander);
            body.append(&pair_group);

            let footer = gtk::Box::builder()
                .orientation(gtk::Orientation::Horizontal)
                .spacing(ds_tokens::SPACE_SM)
                .halign(gtk::Align::End)
                .margin_top(ds_tokens::SPACE_SM)
                .build();
            let connect_spinner = gtk::Spinner::builder()
                .spinning(false)
                .visible(false)
                .build();
            let cancel_btn = gtk::Button::builder().label(spina_i18n::gettext("common_close")).build();
            cancel_btn.add_css_class("pill");
            let connect_btn = gtk::Button::builder().label(spina_i18n::gettext("common_connect")).build();
            connect_btn.add_css_class("pill");
            connect_btn.add_css_class("suggested-action");
            footer.append(&connect_spinner);
            footer.append(&cancel_btn);
            footer.append(&connect_btn);
            body.append(&footer);

            let scroll = gtk::ScrolledWindow::builder()
                .hscrollbar_policy(gtk::PolicyType::Never)
                .propagate_natural_height(true)
                .child(&body)
                .build();
            toolbar.set_content(Some(&scroll));
            dialog.set_child(Some(&toolbar));

            let dialog_gen = WIFI_DIALOG_GEN.fetch_add(1, Ordering::AcqRel) + 1;
            let busy = Rc::new(Cell::new(false));
            let set_busy: Rc<dyn Fn(bool, bool)> = {
                let busy = Rc::clone(&busy);
                let connect_btn_weak = connect_btn.downgrade();
                let pair_btn_weak = pair_btn.downgrade();
                let host_row_weak = host_row.downgrade();
                let pair_endpoint_row_weak = pair_endpoint_row.downgrade();
                let pair_code_row_weak = pair_code_row.downgrade();
                let connect_spinner_weak = connect_spinner.downgrade();
                let pair_spinner_weak = pair_spinner.downgrade();
                Rc::new(move |is_busy, is_pair| {
                    busy.set(is_busy);
                    if let Some(w) = connect_btn_weak.upgrade() {
                        w.set_sensitive(!is_busy);
                    }
                    if let Some(w) = pair_btn_weak.upgrade() {
                        w.set_sensitive(!is_busy);
                    }
                    if let Some(w) = host_row_weak.upgrade() {
                        w.set_sensitive(!is_busy);
                    }
                    if let Some(w) = pair_endpoint_row_weak.upgrade() {
                        w.set_sensitive(!is_busy);
                    }
                    if let Some(w) = pair_code_row_weak.upgrade() {
                        w.set_sensitive(!is_busy);
                    }
                    if let Some(w) = connect_spinner_weak.upgrade() {
                        w.set_visible(is_busy && !is_pair);
                        w.set_spinning(is_busy && !is_pair);
                    }
                    if let Some(w) = pair_spinner_weak.upgrade() {
                        w.set_visible(is_busy && is_pair);
                        w.set_spinning(is_busy && is_pair);
                    }
                })
            };
            let set_status: Rc<dyn Fn(&str, &str)> = {
                let status_banner_weak = status_banner.downgrade();
                let status_icon_weak = status_icon.downgrade();
                let status_lbl_weak = status_lbl.downgrade();
                Rc::new(move |icon_name, msg| {
                    if let Some(w) = status_icon_weak.upgrade() {
                        w.set_icon_name(Some(icon_name));
                    }
                    if let Some(w) = status_lbl_weak.upgrade() {
                        w.set_label(msg);
                    }
                    if let Some(w) = status_banner_weak.upgrade() {
                        w.set_visible(true);
                    }
                })
            };

            for row in [&host_row, &pair_endpoint_row, &pair_code_row] {
                let busy = Rc::clone(&busy);
                let status_banner_weak = status_banner.downgrade();
                row.connect_changed(move |_| {
                    if !busy.get() {
                        if let Some(banner) = status_banner_weak.upgrade() {
                            if banner.is_visible() {
                                banner.set_visible(false);
                            }
                        }
                    }
                });
            }

            {
                let dialog_weak = dialog.downgrade();
                cancel_btn.connect_clicked(move |_| {
                    if let Some(dlg) = dialog_weak.upgrade() {
                        dlg.close();
                    }
                });
            }

            {
                let state_c = Rc::clone(&state);
                let kernel_c = kernel.clone();
                let overlay_c = overlay.clone();
                let dialog_weak = dialog.downgrade();
                let set_busy = Rc::clone(&set_busy);
                let set_status = Rc::clone(&set_status);
                WIFI_CONNECT_HANDLER.with(|slot| {
                    *slot.borrow_mut() = Some((dialog_gen, Rc::new(move |res| {
                        set_busy(false, false);
                        match res {
                            Ok((WifiAdbConnectStatus::Connected, endpoint, msg)) => {
                                state_c.borrow_mut().last_wifi_adb_endpoint = endpoint.clone();
                                if let Some(ref k) = kernel_c {
                                    if !demo_c {
                                        let _ = k.prefs_update_last_wifi_endpoint(&endpoint);
                                    }
                                    spawn_device_refresh(Arc::clone(k));
                                }
                                overlay_c.add_toast(plain_toast(&msg));
                                if let Some(dlg) = dialog_weak.upgrade() {
                                    dlg.close();
                                }
                            }
                            Ok((WifiAdbConnectStatus::Unauthorized, endpoint, msg)) => {
                                state_c.borrow_mut().last_wifi_adb_endpoint = endpoint.clone();
                                if let Some(ref k) = kernel_c {
                                    if !demo_c {
                                        let _ = k.prefs_update_last_wifi_endpoint(&endpoint);
                                    }
                                    spawn_device_refresh(Arc::clone(k));
                                }
                                set_status("dialog-warning-symbolic", &msg);
                            }
                            Ok((WifiAdbConnectStatus::Failed, endpoint, msg)) => {
                                state_c.borrow_mut().last_wifi_adb_endpoint = endpoint.clone();
                                if let Some(ref k) = kernel_c {
                                    if !demo_c {
                                        let _ = k.prefs_update_last_wifi_endpoint(&endpoint);
                                    }
                                    spawn_device_refresh(Arc::clone(k));
                                }
                                set_status("dialog-error-symbolic", &msg);
                            }
                            Err(err) => {
                                set_status("dialog-error-symbolic", &err);
                            }
                        }
                    })));
                });
            }

            {
                let set_busy = Rc::clone(&set_busy);
                let set_status = Rc::clone(&set_status);
                WIFI_PAIR_HANDLER.with(|slot| {
                    *slot.borrow_mut() = Some((dialog_gen, Rc::new(move |res| {
                        set_busy(false, true);
                        match res {
                            Ok(msg) => {
                                set_status(
                                    "object-select-symbolic",
                                    &spina_i18n::gettext("wifi_status_paired_enter_fmt").replace("{msg}", &msg),
                                );
                            }
                            Err(err) => {
                                set_status("dialog-error-symbolic", &err);
                            }
                        }
                    })));
                });
            }

            {
                let busy = Rc::clone(&busy);
                let kernel_c = kernel.clone();
                let host_row_weak = host_row.downgrade();
                let set_busy = Rc::clone(&set_busy);
                let set_status = Rc::clone(&set_status);
                connect_btn.connect_clicked(move |_| {
                    if busy.get() {
                        return;
                    }
                    let Some(ref k) = kernel_c else {
                        set_status("dialog-error-symbolic", spina_i18n::gettext("core_unavailable"));
                        return;
                    };
                    let Some(host_row) = host_row_weak.upgrade() else {
                        return;
                    };
                    let host = host_row.text().to_string();
                    set_busy(true, false);
                    set_status("dialog-information-symbolic", spina_i18n::gettext("wifi_status_running_connect"));
                    let k_bg = Arc::clone(k);
                    std::thread::spawn(move || {
                        let res = k_bg.adb_wifi_connect(&host);
                        gtk::glib::idle_add_once(move || {
                            if WIFI_DIALOG_GEN.load(Ordering::Acquire) != dialog_gen {
                                return;
                            }
                            let cb = WIFI_CONNECT_HANDLER.with(|slot| {
                                slot.borrow()
                                    .as_ref()
                                    .filter(|(g, _)| *g == dialog_gen)
                                    .map(|(_, cb)| Rc::clone(cb))
                            });
                            if let Some(cb) = cb {
                                cb(res);
                            }
                        });
                    });
                });
            }

            {
                let busy = Rc::clone(&busy);
                let kernel_c = kernel.clone();
                let pair_endpoint_row_weak = pair_endpoint_row.downgrade();
                let pair_code_row_weak = pair_code_row.downgrade();
                let set_busy = Rc::clone(&set_busy);
                let set_status = Rc::clone(&set_status);
                pair_btn.connect_clicked(move |_| {
                    if busy.get() {
                        return;
                    }
                    let Some(ref k) = kernel_c else {
                        set_status("dialog-error-symbolic", spina_i18n::gettext("core_unavailable"));
                        return;
                    };
                    let (Some(pair_ep_row), Some(pair_code_row)) =
                        (pair_endpoint_row_weak.upgrade(), pair_code_row_weak.upgrade())
                    else {
                        return;
                    };
                    let pair_ep = pair_ep_row.text().to_string();
                    let code = pair_code_row.text().to_string();
                    set_busy(true, true);
                    set_status("dialog-information-symbolic", spina_i18n::gettext("wifi_status_running_pair"));
                    let k_bg = Arc::clone(k);
                    std::thread::spawn(move || {
                        let res = k_bg.adb_wifi_pair(&pair_ep, &code);
                        gtk::glib::idle_add_once(move || {
                            if WIFI_DIALOG_GEN.load(Ordering::Acquire) != dialog_gen {
                                return;
                            }
                            let cb = WIFI_PAIR_HANDLER.with(|slot| {
                                slot.borrow()
                                    .as_ref()
                                    .filter(|(g, _)| *g == dialog_gen)
                                    .map(|(_, cb)| Rc::clone(cb))
                            });
                            if let Some(cb) = cb {
                                cb(res);
                            }
                        });
                    });
                });
            }

            dialog.connect_closed(move |_| {
                let _ = WIFI_DIALOG_GEN.compare_exchange(
                    dialog_gen,
                    dialog_gen.wrapping_add(1),
                    Ordering::AcqRel,
                    Ordering::Acquire,
                );
                WIFI_CONNECT_HANDLER.with(|s| {
                    if s.borrow().as_ref().is_some_and(|(g, _)| *g == dialog_gen) {
                        *s.borrow_mut() = None;
                    }
                });
                WIFI_PAIR_HANDLER.with(|s| {
                    if s.borrow().as_ref().is_some_and(|(g, _)| *g == dialog_gen) {
                        *s.borrow_mut() = None;
                    }
                });
            });

            dialog.present(Some(&win));
        });
    }
    window.add_action(&wifi_adb_action);

    // Preferences action
    let prefs_action = gtk::gio::SimpleAction::new("preferences", None);
    {
        let win_weak = window.downgrade();
        let state = Rc::clone(&state);
        let render_detail = Rc::clone(&render_detail);
        let persist = Rc::clone(&persist_current_profile);
        let active_prefs = Rc::clone(&active_prefs_dialog);
        let active_prefs_btn = Rc::clone(&active_prefs_send_image_btn);
        prefs_action.connect_activate(move |_, _| {
            if let Some(win) = win_weak.upgrade() {
                let (prefs, can_send_image) = {
                    let st = state.borrow();
                    let online = st
                        .selected_index
                        .and_then(|i| st.devices.get(i))
                        .map(|d| d.online)
                        .unwrap_or(false);
                    (Rc::clone(&st.prefs), online && !st.camera_mode)
                };
                let render = Rc::clone(&render_detail);
                let persist = Rc::clone(&persist);
                let win_img = win.clone();
                let (dlg, img_btn) = present_preferences_dialog(
                    &win,
                    prefs,
                    can_send_image,
                    move || {
                        persist();
                        render();
                    },
                    move || {
                        let _ = WidgetExt::activate_action(&win_img, "win.send-image", None);
                    },
                );
                let weak = gtk::glib::WeakRef::new();
                weak.set(Some(&dlg));
                *active_prefs.borrow_mut() = Some(weak);
                let btn_weak = gtk::glib::WeakRef::new();
                btn_weak.set(Some(&img_btn));
                *active_prefs_btn.borrow_mut() = Some(btn_weak);
            }
        });
    }
    window.add_action(&prefs_action);

    let about_action = gtk::gio::SimpleAction::new("about", None);
    {
        let win_weak = window.downgrade();
        about_action.connect_activate(move |_, _| {
            if let Some(win) = win_weak.upgrade() {
                let about = adw::AboutDialog::builder()
                    .application_name("aMirror")
                    .application_icon("app.amirror")
                    .version(env!("CARGO_PKG_VERSION"))
                    .license_type(gtk::License::Custom)
                    .comments("Low-latency Android screen mirroring on Linux GNOME.")
                    .build();
                about.present(Some(&win));
            }
        });
    }
    window.add_action(&about_action);

    let diag_action = gtk::gio::SimpleAction::new("export-diagnostics", None);
    {
        let win_weak = window.downgrade();
        let state = Rc::clone(&state);
        let render_detail = Rc::clone(&render_detail);
        diag_action.connect_activate(move |_, _| {
            let Some(win) = win_weak.upgrade() else { return; };
            let (total, online, unauth, usb, wifi, serials, prefs_line, session_active, status) = {
                let st = state.borrow();
                let p = st.prefs.borrow();
                (
                    st.devices.len(),
                    st.devices.iter().filter(|d| d.online).count(),
                    st.devices.iter().filter(|d| d.is_unauthorized()).count(),
                    st.devices.iter().filter(|d| d.transport_label == "USB").count(),
                    st.devices.iter().filter(|d| d.transport_label == "Wi-Fi").count(),
                    st.devices.iter().flat_map(|d| [d.serial.clone()].into_iter().chain(d.hardware_serial.clone())).collect::<Vec<_>>(),
                    format!("quality={} fps={} audio={} clipboard={} direct_hid={}", p.video_quality, p.target_fps, p.audio_enabled, p.clipboard_sync_mode, p.direct_hid_mode),
                    st.session.is_some(),
                    st.status_line.clone(),
                )
            };
            let raw = format!(
                "aMirror Diagnostics (Redacted)\nApp Version: {}\nOS: Linux ({})\nDevices: total={total} online={online} unauthorized={unauth} usb={usb} wifi={wifi}\nSession: {}\nSettings: {prefs_line}\nStatus: {status}\n",
                env!("CARGO_PKG_VERSION"),
                std::env::consts::ARCH,
                if session_active { "active" } else { "idle" }
            );
            let report = crate::portal::redact_diagnostics(&raw, &serials);
            let fd = gtk::FileDialog::builder()
                .title(spina_i18n::gettext("help_export_dialog_title"))
                .initial_name("amirror-diagnostics.txt")
                .modal(true)
                .build();
            let state_cb = Rc::clone(&state);
            let render_cb = Rc::clone(&render_detail);
            fd.save(Some(&win), gtk::gio::Cancellable::NONE, move |res| {
                if let Ok(file) = res {
                    if let Some(path) = file.path() {
                        let msg = match std::fs::write(&path, report.as_bytes()) {
                            Ok(()) => format!("Exported diagnostics to {}", path.file_name().and_then(|n| n.to_str()).unwrap_or("file")),
                            Err(e) => format!("Diagnostics export failed: {e}"),
                        };
                        state_cb.borrow_mut().status_line = msg;
                        render_cb();
                    }
                }
            });
        });
    }
    window.add_action(&diag_action);

    let help_action = gtk::gio::SimpleAction::new("help", None);
    {
        let win_weak = window.downgrade();
        help_action.connect_activate(move |_, _| {
            let Some(win) = win_weak.upgrade() else { return; };
            let dlg = adw::AlertDialog::builder()
                .heading(spina_i18n::gettext("nav_help_troubleshooting"))
                .body(spina_i18n::gettext("help_body_summary"))
                .build();
            dlg.add_response("guide", spina_i18n::gettext("menu_open_user_guide"));
            dlg.add_response("close", spina_i18n::gettext("common_close"));
            dlg.set_default_response(Some("close"));
            dlg.set_close_response("close");
            let w_guide = win.clone();
            dlg.connect_response(None, move |_, resp| {
                if resp == "guide" {
                    crate::portal::open_external_uri(&w_guide, "https://github.com/xiaolai/amirror/blob/main/docs/guide.md");
                }
            });
            dlg.present(Some(&win));
        });
    }
    window.add_action(&help_action);

    let reset_action = gtk::gio::SimpleAction::new("reset-settings", None);
    {
        let win_weak = window.downgrade();
        let state = Rc::clone(&state);
        let k_rst = kernel.clone();
        let render_cb = Rc::clone(&render_detail);
        let suppress = Rc::clone(&suppress_persist);
        reset_action.connect_activate(move |_, _| {
            let Some(win) = win_weak.upgrade() else { return; };
            let dlg = adw::AlertDialog::builder()
                .heading(spina_i18n::gettext("settings_reset_title"))
                .body(spina_i18n::gettext("settings_reset_body"))
                .build();
            dlg.add_response("cancel", spina_i18n::gettext("common_cancel"));
            dlg.add_response("reset", spina_i18n::gettext("settings_reset_confirm_btn"));
            dlg.set_response_appearance("reset", adw::ResponseAppearance::Destructive);
            dlg.set_default_response(Some("cancel"));
            dlg.set_close_response("cancel");
            let state_cb = Rc::clone(&state);
            let k_cb = k_rst.clone();
            let r_cb = Rc::clone(&render_cb);
            let s_cb = Rc::clone(&suppress);
            dlg.connect_response(None, move |_, resp| {
                if resp != "reset" { return; }
                if let Some(ref k) = k_cb {
                    if !k.has_persistent_profile_store() {
                        state_cb.borrow_mut().status_line = spina_i18n::gettext("settings_reset_fail_core").to_string();
                        r_cb();
                        return;
                    }
                    let all = match k.prefs_get() {
                        Ok(v) => v,
                        Err(_) => {
                            state_cb.borrow_mut().status_line = spina_i18n::gettext("settings_reset_fail_read").to_string();
                            r_cb();
                            return;
                        }
                    };
                    if let Some(obj) = all.get("profiles").and_then(|v| v.as_object()) {
                        for serial in obj.keys() {
                            if k.prefs_delete_device_profile(serial).is_err() {
                                state_cb.borrow_mut().status_line = spina_i18n::gettext("settings_reset_fail_clear").to_string();
                                r_cb();
                                return;
                            }
                        }
                    }
                } else {
                    state_cb.borrow_mut().status_line = spina_i18n::gettext("settings_reset_fail_core").to_string();
                    r_cb();
                    return;
                }
                let (live_clip, live_audio, push_live, started_audio, connected) = {
                    let mut st = state_cb.borrow_mut();
                    let sel_verified = st.selected_index.and_then(|i| st.devices.get(i)).and_then(|d| d.profile_key()).is_some();
                    let active_ser = st.active_session_serial.clone();
                    let act_verified = active_ser.as_deref().and_then(|s| st.devices.iter().find(|d| d.serial == s)).and_then(|d| d.profile_key()).is_some();
                    let mut next = AppPreferences::default();
                    if !sel_verified {
                        next.clipboard_sync_mode = "off".to_string();
                        next.direct_hid_mode = false;
                    }
                    let act_clip = if act_verified { AppPreferences::default().clipboard_sync_mode } else { "off".to_string() };
                    let audio_on = next.audio_enabled;
                    s_cb.set(true);
                    *st.prefs.borrow_mut() = next;
                    s_cb.set(false);
                    st.session_clip_user_overridden = false;
                    st.active_session_clip_mode = act_clip.clone();
                    st.active_session_audio_enabled = audio_on;
                    st.status_line = spina_i18n::gettext("settings_reset_done").to_string();
                    (act_clip, audio_on, st.session.is_some(), st.session_started_with_audio, st.session_connected)
                };
                if push_live {
                    if let Some(ref k) = k_cb {
                        let _ = k.session_set_audio(None, Some(!live_audio));
                        if !live_audio { pipewire_audio_stop(); } else if started_audio && connected { let _ = pipewire_audio_start(k.session_id); }
                        if connected { let _ = k.set_clipboard_privacy(&live_clip, false); }
                    }
                }
                r_cb();
            });
            dlg.present(Some(&win));
        });
    }
    window.add_action(&reset_action);

    // Register main-thread DevicesSlice doorbell handler driven by DeviceCoordinator
    {
        let state = Rc::clone(&state);
        let rebuild = Rc::clone(&rebuild_sidebar);
        let load_prof = Rc::clone(&load_selected_profile);
        let suppress_bat = Rc::clone(&suppress_persist);
        let k_slice = kernel.clone();
        SLICE_HANDLER.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move |slice| {
                if let Some(ref err) = slice.scan_error {
                    let mut st = state.borrow_mut();
                    st.devices.clear();
                    st.selected_index = None;
                    st.status_line = err.clone();
                    drop(st);
                    rebuild();
                    return;
                }
                let rows: Vec<DeviceRow> = slice.devices.iter().map(DeviceRow::from_protocol).collect();
                let count = rows.len();
                let online_count = rows.iter().filter(|d| d.online).count();
                let has_unauthorized = rows.iter().any(|d| d.is_unauthorized());
                let (sync_sel_to_core, active_hw_resolved, active_is_selected, is_connected, overridden, override_mode) = {
                    let mut st = state.borrow_mut();
                    let active_ser = st.active_session_serial.clone();
                    let prev_active_hw = active_ser.as_deref().and_then(|s| st.devices.iter().find(|d| d.serial == s)).and_then(|d| d.hardware_serial.clone());
                    st.devices = rows;
                    let mut push_sel = None;
                    let next_idx = if count == 0 {
                        None
                    } else if let Some(pending) = st.pending_initial_select.take() {
                        let i = Some(pending).filter(|&i| i < count).or(Some(0));
                        push_sel = i.and_then(|idx| st.devices.get(idx)).map(|d| d.serial.clone());
                        i
                    } else if let Some(ref sel_ser) = slice.selected_serial {
                        st.devices.iter().position(|d| &d.serial == sel_ser).or(Some(0))
                    } else {
                        st.selected_index.filter(|&i| i < count).or(Some(0))
                    };
                    st.selected_index = next_idx;
                    st.status_line = if online_count == 0 && has_unauthorized {
                        spina_i18n::gettext("status_unauthorized_hint").to_string()
                    } else if online_count == count {
                        spina_i18n::gettext("status_devices_connected_fmt").replace("{count}", &online_count.to_string())
                    } else {
                        spina_i18n::gettext("status_devices_online_fmt")
                            .replace("{online}", &online_count.to_string())
                            .replace("{total}", &count.to_string())
                    };
                    let next_active_hw = active_ser.as_deref().and_then(|s| st.devices.iter().find(|d| d.serial == s)).and_then(|d| d.hardware_serial.clone());
                    let resolved = if st.session.is_some() && next_active_hw.is_some() && next_active_hw != prev_active_hw { next_active_hw } else { None };
                    let act_sel = active_ser.is_some() && next_idx.and_then(|i| st.devices.get(i)).map(|d| d.serial.as_str()) == active_ser.as_deref();
                    (push_sel, resolved, act_sel, st.session_connected, st.session.is_some() && st.session_clip_user_overridden, st.active_session_clip_mode.clone())
                };
                if let (Some(ref k), Some(ref ser)) = (&k_slice, &sync_sel_to_core) { let _ = k.device_select(Some(ser)); }
                load_prof();
                if let Some(ref h) = active_hw_resolved {
                    if overridden {
                        if active_is_selected { suppress_bat.set(true); state.borrow().prefs.borrow_mut().clipboard_sync_mode = override_mode.clone(); suppress_bat.set(false); }
                        if let Some(ref k) = k_slice {
                            let _ = k.prefs_upsert_device_profile(h, |ex| { let mut p = ex.cloned().unwrap_or_else(|| AppPreferences::default().to_profile_json()); p["mirror_clipboard_sync_mode"] = serde_json::json!(override_mode); p });
                            if is_connected { let _ = k.set_clipboard_privacy(&override_mode, false); }
                        }
                    } else {
                        let resolved_mode = if active_is_selected {
                            state.borrow().prefs.borrow().clipboard_sync_mode.clone()
                        } else if let Some(ref k) = k_slice {
                            k.prefs_get().ok().and_then(|all| all.get("profiles").and_then(|p| p.get(h)).and_then(|p| p.get("mirror_clipboard_sync_mode")).and_then(|v| v.as_str()).map(ToString::to_string)).unwrap_or_else(|| "off".to_string())
                        } else { "off".to_string() };
                        state.borrow_mut().active_session_clip_mode = resolved_mode.clone();
                        if is_connected { if let Some(ref k) = k_slice { let _ = k.set_clipboard_privacy(&resolved_mode, false); } }
                    }
                }
                rebuild();
            }));
        });
    }

    {
        let overlay = toast_overlay.clone();
        PUSH_HANDLER.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move |res| match res {
                Ok(remote) => overlay.add_toast(plain_toast(&format!("Transferred to {remote}"))),
                Err(err) => overlay.add_toast(plain_toast(&format!("Transfer failed: {err}"))),
            }));
        });
    }

    {
        let overlay = toast_overlay.clone();
        TEXT_HANDLER.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move |res| match res {
                Ok(()) => overlay.add_toast(plain_toast("Sent text to Android.")),
                Err(err) => overlay.add_toast(plain_toast(&format!("Send Text failed: {err}"))),
            }));
        });
    }

    {
        let show_toast = Rc::clone(&show_toast);
        IMAGE_HANDLER.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move |res| match res {
                Ok(name) => show_toast(&format!("Sent clipboard image to {name}")),
                Err(err) => show_toast(&format!("Image clipboard failed: {err}")),
            }));
        });
    }

    {
        let show_toast = Rc::clone(&show_toast);
        EFFECT_HANDLER.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move |eff| {
                if eff.get("kind").and_then(|v| v.as_str()) == Some("show_toast") {
                    if let Some(key) = eff.get("i18n_key").and_then(|v| v.as_str()) {
                        // IMAGE_HANDLER already emits the readable result toast for image transfers.
                        if key == "clipboard.image.sent" || key == "clipboard.image.failed" {
                            return;
                        }
                        let msg = match key {
                            "files.drop.success" => "Transfer complete.",
                            "files.drop.partial" => "Transfer completed with skipped or failed items.",
                            "files.drop.failed" => "Transfer failed.",
                            "files.drop.unsupported" => "Skipped unsupported item.",
                            "clipboard.error.privacy_blocked" => "Blocked by clipboard privacy policy.",
                            "clipboard.error.invalid_png" => "Invalid PNG clipboard payload.",
                            other => other,
                        };
                        show_toast(msg);
                    }
                }
            }));
        });
    }

    let refresh_action = gtk::gio::SimpleAction::new("refresh", None);
    {
        let overlay = toast_overlay.clone();
        let kernel = kernel.clone();
        let demo = opts.demo;
        refresh_action.connect_activate(move |_, _| {
            if demo {
                overlay.add_toast(adw::Toast::new("Refreshed demo device list."));
                return;
            }
            if let Some(ref k) = kernel {
                spawn_device_refresh(Arc::clone(k));
            }
        });
    }
    window.add_action(&refresh_action);

    // Button bindings
    prefs_btn.connect_clicked({
        let win = window.clone();
        move |_| {
            let _ = WidgetExt::activate_action(&win, "win.preferences", None);
        }
    });
    open_prefs_empty.connect_clicked({
        let win = window.clone();
        move |_| {
            let _ = WidgetExt::activate_action(&win, "win.preferences", None);
        }
    });
    refresh_btn.connect_clicked({
        let win = window.clone();
        move |_| {
            let _ = WidgetExt::activate_action(&win, "win.refresh", None);
        }
    });
    wifi_adb_btn.connect_clicked({
        let win = window.clone();
        move |_| {
            let _ = WidgetExt::activate_action(&win, "win.wifi-adb", None);
        }
    });
    send_file_btn.connect_clicked({
        let win = window.clone();
        move |_| {
            let _ = WidgetExt::activate_action(&win, "win.transfer-file", None);
        }
    });
    files_btn.connect_clicked({
        let win = window.clone();
        move |_| {
            let _ = WidgetExt::activate_action(&win, "win.transfer-file", None);
        }
    });
    clip_btn.connect_clicked({
        let win = window.clone();
        move |_| {
            let _ = WidgetExt::activate_action(&win, "win.send-text", None);
        }
    });
    send_img_btn.connect_clicked({
        let win = window.clone();
        move |_| {
            let _ = WidgetExt::activate_action(&win, "win.send-image", None);
        }
    });

    // Clean teardown on window close
    {
        let state = Rc::clone(&state);
        let k_close = kernel.clone();
        window.connect_close_request(move |_| {
            let _ = stop_active_session(&state, k_close.as_ref());
            if let Some(ref k) = k_close {
                let _ = k.device_stop_tracking();
                k.clear_effect_wakeup();
            }
            SLICE_HANDLER.with(|s| *s.borrow_mut() = None);
            EFFECT_HANDLER.with(|s| *s.borrow_mut() = None);
            PUSH_HANDLER.with(|s| *s.borrow_mut() = None);
            TEXT_HANDLER.with(|s| *s.borrow_mut() = None);
            FLEX_RESIZE_MEASURER.with(|s| *s.borrow_mut() = None);
            IMAGE_HANDLER.with(|s| *s.borrow_mut() = None);
            WIFI_CONNECT_HANDLER.with(|s| *s.borrow_mut() = None);
            WIFI_PAIR_HANDLER.with(|s| *s.borrow_mut() = None);
            gtk::glib::Propagation::Proceed
        });
    }

    app.set_accels_for_action("win.preferences", &["<Primary>comma"]);
    app.set_accels_for_action("win.refresh", &["<Primary>r"]);

    rebuild_sidebar();
    window.present();

    if !opts.demo {
        if let Some(ref k) = kernel {
            let clip_cap = if matches!(detect_display_server(), DisplayServer::Wayland) {
                crate::protocol::ClipboardSlice::CAP_READ_FOCUSED_ONLY
            } else {
                crate::protocol::ClipboardSlice::CAP_READ_ALWAYS
            };
            let init_mode = state.borrow().prefs.borrow().clipboard_sync_mode.clone();
            let _ = k.clipboard_set_capability(clip_cap, &init_mode, true, false);
            let k_wake = Arc::clone(k);
            let _ = k.set_effect_wakeup(move |_, _| {
                // Doorbell semantics: never drop on rev <= last_seen_rev.
                if !WAKEUP_PENDING.swap(true, Ordering::AcqRel) {
                    let k_idle = Arc::clone(&k_wake);
                    gtk::glib::idle_add_once(move || {
                        drain_devices_slice_on_main(&k_idle);
                    });
                }
            });
            if let Some(adb_path) = locate_adb_path() {
                let _ = k.device_start_tracking(&adb_path, 5037, 30);
                drain_devices_slice_on_main(k);
            } else {
                spawn_device_refresh(Arc::clone(k));
            }
        }
    }

    if opts.open_settings {
        if let Some(settings) = gtk::Settings::default() {
            settings.set_gtk_enable_animations(false);
        }
        let (prefs, can_send_image) = {
            let st = state.borrow();
            let online = st
                .selected_index
                .and_then(|i| st.devices.get(i))
                .map(|d| d.online)
                .unwrap_or(false);
            (Rc::clone(&st.prefs), online && !st.camera_mode)
        };
        let render = Rc::clone(&render_detail);
        let persist = Rc::clone(&persist_current_profile);
        let win_img = window.clone();
        let (dlg, img_btn) = present_preferences_dialog(
            &window,
            prefs,
            can_send_image,
            move || {
                persist();
                render();
            },
            move || {
                let _ = WidgetExt::activate_action(&win_img, "win.send-image", None);
            },
        );
        let weak = gtk::glib::WeakRef::new();
        weak.set(Some(&dlg));
        *active_prefs_dialog.borrow_mut() = Some(weak);
        let btn_weak = gtk::glib::WeakRef::new();
        btn_weak.set(Some(&img_btn));
        *active_prefs_send_image_btn.borrow_mut() = Some(btn_weak);
    }
}

fn stop_active_session(state: &Rc<RefCell<AppUiState>>, kernel: Option<&Arc<CoreKernel>>) -> Option<String> {
    FLEX_PROBE_GEN.fetch_add(1, Ordering::AcqRel);
    FLEX_RESIZE_GEN.fetch_add(1, Ordering::AcqRel);
    PENDING_FLEX_TARGET.store(0, Ordering::Release);
    FORCE_FLEX_RESIZE.store(false, Ordering::Release);
    let was_recording = state.borrow().is_recording;
    let rec_outcome = if was_recording {
        kernel.and_then(|k| {
            let _ = k.stop_recording();
            format_recording_outcome(k).2
        })
    } else {
        None
    };
    let taken = {
        let mut st = state.borrow_mut();
        st.mirror_active = false;
        st.session_connected = false;
        st.is_recording = false;
        st.last_reported_recording_id = 0;
        st.camera_mode = false;
        st.camera_torch = false;
        st.session_generation = st.session_generation.wrapping_add(1);
        st.active_session_serial = None;
        st.active_session_clip_mode = "off".to_string();
        st.session_clip_user_overridden = false;
        st.active_session_auto_reconnect = false;
        st.active_session_audio_enabled = false;
        st.session_started_with_audio = false;
        st.last_local_clip.clear();
        st.session.take()
    };
    if let Some(mut sess) = taken {
        sess.stop();
    } else {
        pipewire_audio_stop();
    }
    rec_outcome
}

fn make_chip(text: &str) -> gtk::Label {
    let lbl = gtk::Label::builder().label(text).build();
    lbl.add_css_class("caption");
    lbl.add_css_class("amirror-chip-pill");
    lbl
}

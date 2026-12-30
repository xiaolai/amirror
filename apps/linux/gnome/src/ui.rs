//! Native GNOME Hub & Mirror window (`AdwApplicationWindow` + `AdwOverlaySplitView`
//! + `AdwBreakpoint` + `AdwHeaderBar` + `AdwToastOverlay` + `AdwStatusPage`).

use crate::core_ffi::{pipewire_audio_available, pipewire_audio_running, CoreKernel};
use crate::ds_tokens;
use crate::model::{demo_devices, parse_adb_devices, AppPreferences, DeviceRow, LaunchOptions};
use crate::portal::{detect_display_server, DisplayServer, WAYLAND_CLIPBOARD_NOTICE};
use crate::settings_dialog::present_preferences_dialog;
use crate::video_surface::build_video_stage;
use gtk4 as gtk;
use libadwaita as adw;
use libadwaita::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::Arc;

type RefreshHandler = Box<dyn Fn(Result<String, String>)>;

thread_local! {
    static REFRESH_HANDLER: RefCell<Option<RefreshHandler>> = const { RefCell::new(None) };
}

fn spawn_async_adb_refresh(kernel: Arc<CoreKernel>) {
    std::thread::spawn(move || {
        let result = kernel.list_adb_devices();
        gtk::glib::idle_add_once(move || {
            REFRESH_HANDLER.with(|slot| {
                if let Some(cb) = slot.borrow().as_ref() {
                    cb(result);
                }
            });
        });
    });
}

struct AppUiState {
    devices: Vec<DeviceRow>,
    selected_index: Option<usize>,
    pending_initial_select: Option<usize>,
    prefs: Rc<RefCell<AppPreferences>>,
    status_line: String,
}

pub fn build_main_window(app: &adw::Application, opts: &LaunchOptions, kernel: Option<Arc<CoreKernel>>) {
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
                "Core ABI v{} ready • PipeWire {} • Adw 1.{}",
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

    let state = Rc::new(RefCell::new(AppUiState {
        devices,
        selected_index,
        pending_initial_select,
        prefs: Rc::new(RefCell::new(initial_prefs)),
        status_line: initial_status,
    }));
    let rebuilding = Rc::new(Cell::new(false));

    let window = adw::ApplicationWindow::builder()
        .application(app)
        .title("amirror")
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

    // Adaptive breakpoint: collapse sidebar smoothly at narrow widths (half-screen tiling).
    let condition = adw::BreakpointCondition::parse("max-width: 680sp")
        .expect("valid breakpoint condition");
    let breakpoint = adw::Breakpoint::new(condition);
    breakpoint.add_setter(&split_view, "collapsed", Some(&true.to_value()));
    window.add_breakpoint(breakpoint);

    // Sidebar pane
    let sidebar_toolbar = adw::ToolbarView::new();
    let sidebar_header = adw::HeaderBar::new();
    sidebar_header.set_title_widget(Some(&adw::WindowTitle::new("Devices", "amirror")));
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

    // Sidebar footer showing honest Wayland notice.
    let wayland_note_box = gtk::Box::builder()
        .orientation(gtk::Orientation::Horizontal)
        .spacing(ds_tokens::SPACE_SM)
        .margin_start(ds_tokens::SPACE_MD)
        .margin_end(ds_tokens::SPACE_MD)
        .margin_top(ds_tokens::SPACE_10)
        .margin_bottom(ds_tokens::SPACE_MD)
        .build();
    let lock_icon = gtk::Image::builder()
        .icon_name("channel-secure-symbolic")
        .pixel_size(14)
        .build();
    lock_icon.add_css_class("dim-label");
    let wayland_note = gtk::Label::builder()
        .label(match detect_display_server() {
            DisplayServer::Wayland => "Wayland: clipboard syncs while focused.",
            DisplayServer::X11 => "X11 session: privacy rules active.",
            DisplayServer::Unknown => WAYLAND_CLIPBOARD_NOTICE,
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
        .tooltip_text("Toggle device sidebar")
        .active(true)
        .build();
    sidebar_toggle.update_property(&[gtk::accessible::Property::Label("Toggle device sidebar")]);
    sidebar_toggle.bind_property("active", &split_view, "show-sidebar")
        .bidirectional()
        .sync_create()
        .build();
    content_header.pack_start(&sidebar_toggle);

    let window_title = adw::WindowTitle::new("amirror", "Android Screen Mirror");
    content_header.set_title_widget(Some(&window_title));

    let refresh_btn = gtk::Button::builder()
        .icon_name("view-refresh-symbolic")
        .tooltip_text("Refresh Android devices (Ctrl+R)")
        .build();
    refresh_btn.update_property(&[gtk::accessible::Property::Label("Refresh Android devices")]);
    let send_file_btn = gtk::Button::builder()
        .icon_name("document-send-symbolic")
        .tooltip_text("PHASE-2: Staged ADB file transfer queue not yet wired on Linux")
        .sensitive(false)
        .build();
    send_file_btn.update_property(&[gtk::accessible::Property::Label("Send file (unavailable)")]);
    let prefs_btn = gtk::Button::builder()
        .icon_name("preferences-system-symbolic")
        .tooltip_text("Preferences (Ctrl+,)")
        .build();
    prefs_btn.update_property(&[gtk::accessible::Property::Label("Preferences")]);

    let menu = gtk::gio::Menu::new();
    menu.append(Some("Send Text (Focused Window)"), Some("win.send-text"));
    menu.append(Some("Preferences"), Some("win.preferences"));
    menu.append(Some("About amirror"), Some("win.about"));
    let menu_btn = gtk::MenuButton::builder()
        .icon_name("open-menu-symbolic")
        .tooltip_text("Primary menu")
        .menu_model(&menu)
        .build();
    menu_btn.update_property(&[gtk::accessible::Property::Label("Primary menu")]);

    content_header.pack_end(&menu_btn);
    content_header.pack_end(&prefs_btn);
    content_header.pack_end(&send_file_btn);
    content_header.pack_end(&refresh_btn);

    let content_container = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .hexpand(true)
        .vexpand(true)
        .build();

    content_toolbar.add_top_bar(&content_header);
    content_toolbar.set_content(Some(&content_container));
    split_view.set_content(Some(&content_toolbar));

    toast_overlay.set_child(Some(&split_view));
    window.set_content(Some(&toast_overlay));

    // Shared render helper
    let render_detail: Rc<dyn Fn()> = {
        let state = Rc::clone(&state);
        let content_container = content_container.clone();
        let window_title = window_title.clone();
        let win_weak = window.downgrade();

        Rc::new(move || {
            while let Some(child) = content_container.first_child() {
                content_container.remove(&child);
            }
            let st = state.borrow();
            let selected = st.selected_index.and_then(|i| st.devices.get(i)).cloned();
            let prefs = st.prefs.borrow().clone();

            if let Some(device) = selected {
                window_title.set_title(&device.display_name);
                window_title.set_subtitle(&format!(
                    "{} • {} fps • {}",
                    device.transport_label, prefs.target_fps, prefs.video_quality
                ));

                let body = gtk::Box::builder()
                    .orientation(gtk::Orientation::Vertical)
                    .spacing(ds_tokens::SPACE_MD)
                    .margin_start(ds_tokens::SPACE_XL)
                    .margin_end(ds_tokens::SPACE_XL)
                    .margin_top(ds_tokens::SPACE_LG)
                    .margin_bottom(ds_tokens::SPACE_LG)
                    .hexpand(true)
                    .vexpand(true)
                    .build();

                // Top status strip
                let chips = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(ds_tokens::SPACE_SM)
                    .halign(gtk::Align::Center)
                    .build();
                chips.append(&make_chip(if device.online { "Connected" } else { "Offline" }));
                chips.append(&make_chip(&device.transport_label));
                chips.append(&make_chip(&format!("{} fps", prefs.target_fps)));
                chips.append(&make_chip(prefs.clipboard_mode_label()));
                body.append(&chips);

                // Stage viewport
                let stage = build_video_stage(
                    Some(&device),
                    prefs.target_fps,
                    &prefs.video_quality,
                    prefs.audio_enabled,
                    pipewire_audio_running(),
                );
                body.append(&stage);

                // Primary action bar (honestly fail-closed while PHASE-2 live session wiring is pending)
                let actions = gtk::Box::builder()
                    .orientation(gtk::Orientation::Horizontal)
                    .spacing(ds_tokens::SPACE_10)
                    .halign(gtk::Align::Center)
                    .build();

                let start_btn = gtk::Button::builder()
                    .label("Start Mirroring")
                    .sensitive(false)
                    .tooltip_text("PHASE-2: live scrcpy-server streaming is not yet wired on Linux")
                    .build();
                start_btn.add_css_class("pill");

                let files_btn = gtk::Button::builder()
                    .label("Transfer Files")
                    .sensitive(false)
                    .tooltip_text("PHASE-2: staged ADB file transfer queue is not yet wired on Linux")
                    .build();
                files_btn.add_css_class("pill");

                let clip_btn = gtk::Button::builder()
                    .label("Send Text")
                    .sensitive(false)
                    .tooltip_text("PHASE-2: live control-socket text injection is not yet wired on Linux")
                    .build();
                clip_btn.add_css_class("pill");

                actions.append(&start_btn);
                actions.append(&files_btn);
                actions.append(&clip_btn);
                body.append(&actions);

                // Runtime status footer
                let status_label = gtk::Label::builder()
                    .label(&format!(
                        "{} • Serial {}",
                        st.status_line, device.serial
                    ))
                    .wrap(true)
                    .justify(gtk::Justification::Center)
                    .build();
                status_label.add_css_class("caption");
                status_label.add_css_class("dim-label");
                body.append(&status_label);

                let detail_scroll = gtk::ScrolledWindow::builder()
                    .child(&body)
                    .hexpand(true)
                    .vexpand(true)
                    .hscrollbar_policy(gtk::PolicyType::Never)
                    .build();
                content_container.append(&detail_scroll);
            } else {
                window_title.set_title("amirror");
                window_title.set_subtitle("No device selected");

                let status_page = adw::StatusPage::builder()
                    .icon_name("phone-symbolic")
                    .title("No Android Devices")
                    .description(&st.status_line)
                    .vexpand(true)
                    .build();
                let open_prefs = gtk::Button::builder()
                    .label("Open Preferences")
                    .halign(gtk::Align::Center)
                    .build();
                open_prefs.add_css_class("pill");
                let win_weak = win_weak.clone();
                let prefs_ref = Rc::clone(&st.prefs);
                open_prefs.connect_clicked(move |_| {
                    if let Some(win) = win_weak.upgrade() {
                        present_preferences_dialog(&win, Rc::clone(&prefs_ref), || {});
                    }
                });
                status_page.set_child(Some(&open_prefs));
                content_container.append(&status_page);
            }
        })
    };

    // Populate sidebar rows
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
                let title = gtk::Label::builder()
                    .label(&dev.display_name)
                    .xalign(0.0)
                    .build();
                title.add_css_class("heading");
                let sub = gtk::Label::builder()
                    .label(&format!("{} • {}", dev.transport_label, dev.resolution))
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
        let rebuilding = Rc::clone(&rebuilding);
        device_list.connect_row_selected(move |_, maybe_row| {
            if rebuilding.get() {
                return;
            }
            let next_idx = maybe_row.map(|r| r.index().max(0) as usize);
            state.borrow_mut().selected_index = next_idx;
            render_detail();
        });
    }

    // Actions & keyboard shortcuts
    let prefs_action = gtk::gio::SimpleAction::new("preferences", None);
    {
        let win_weak = window.downgrade();
        let state = Rc::clone(&state);
        let render_detail = Rc::clone(&render_detail);
        prefs_action.connect_activate(move |_, _| {
            if let Some(win) = win_weak.upgrade() {
                let prefs = Rc::clone(&state.borrow().prefs);
                let render = Rc::clone(&render_detail);
                present_preferences_dialog(&win, prefs, move || render());
            }
        });
    }
    window.add_action(&prefs_action);

    let send_text_action = gtk::gio::SimpleAction::new("send-text", None);
    send_text_action.set_enabled(false);
    window.add_action(&send_text_action);

    let about_action = gtk::gio::SimpleAction::new("about", None);
    {
        let win_weak = window.downgrade();
        about_action.connect_activate(move |_, _| {
            if let Some(win) = win_weak.upgrade() {
                let about = adw::AboutDialog::builder()
                    .application_name("amirror")
                    .application_icon("app.amirror")
                    .version("2.0.0-alpha.0")
                    .license_type(gtk::License::Custom)
                    .comments("Low-latency Android screen mirroring on Linux GNOME (GTK 4 / Libadwaita).")
                    .build();
                about.present(Some(&win));
            }
        });
    }
    window.add_action(&about_action);

    {
        let state = Rc::clone(&state);
        let rebuild = Rc::clone(&rebuild_sidebar);
        let overlay = toast_overlay.clone();
        REFRESH_HANDLER.with(|slot| {
            *slot.borrow_mut() = Some(Box::new(move |res| match res {
                Ok(out) => {
                    let rows = parse_adb_devices(&out);
                    let count = rows.len();
                    let mut st = state.borrow_mut();
                    let preferred = st.pending_initial_select.take().or(st.selected_index);
                    st.devices = rows;
                    st.selected_index = if count == 0 {
                        None
                    } else {
                        preferred.filter(|&i| i < count).or(Some(0))
                    };
                    st.status_line = format!("{count} device(s) detected via libamirror_core");
                    drop(st);
                    rebuild();
                    overlay.add_toast(adw::Toast::new(&format!("Found {count} device(s).")));
                }
                Err(err) => {
                    let mut st = state.borrow_mut();
                    st.devices.clear();
                    st.selected_index = None;
                    st.status_line = format!("ADB refresh failed: {err}");
                    drop(st);
                    rebuild();
                    overlay.add_toast(adw::Toast::new("ADB refresh failed."));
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
                spawn_async_adb_refresh(Arc::clone(k));
            }
        });
    }
    window.add_action(&refresh_action);

    prefs_btn.connect_clicked({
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
    let _ = &send_file_btn;

    app.set_accels_for_action("win.preferences", &["<Primary>comma"]);
    app.set_accels_for_action("win.refresh", &["<Primary>r"]);

    rebuild_sidebar();
    window.present();

    if !opts.demo {
        if let Some(ref k) = kernel {
            spawn_async_adb_refresh(Arc::clone(k));
        }
    }

    if opts.open_settings {
        if let Some(settings) = gtk::Settings::default() {
            settings.set_gtk_enable_animations(false);
        }
        let prefs = Rc::clone(&state.borrow().prefs);
        let render = Rc::clone(&render_detail);
        present_preferences_dialog(&window, prefs, move || render());
    }
}

fn make_chip(text: &str) -> gtk::Label {
    let lbl = gtk::Label::builder().label(text).build();
    lbl.add_css_class("caption");
    lbl.add_css_class("amirror-chip-pill");
    lbl
}

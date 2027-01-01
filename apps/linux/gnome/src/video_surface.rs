//! Live video stage widget rendering real FFmpeg 9 decoded BGRA frames via `GdkMemoryTexture`
//! with aspect-fit scaling and pointer/scroll/keyboard forwarding.
//! Zero-copy `GdkDmabufTextureBuilder` presentation is intentionally deferred (PHASE-2) until
//! compositor-verified AVFrame-retained NV12/DMABuf import lands without `gdk4 0.9.6` closure leaks.

use crate::ds_tokens;
use crate::ffmpeg::DecodedFrame;
use crate::input::{
    map_gdk_keyval_to_android_keycode, map_gdk_modifiers_to_android_meta, map_mouse_button_action,
    map_pointer_to_normalized, map_scroll_delta, MouseButtonAction,
};
use crate::model::DeviceRow;
use gtk4 as gtk;
use gtk::glib::translate::IntoGlib;
use gtk::prelude::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};

static TOUCH_DOWN_GEN: AtomicU64 = AtomicU64::new(0);
thread_local! {
    static TOUCH_DOWN_FLUSH: RefCell<Option<Rc<dyn Fn(u64)>>> = const { RefCell::new(None) };
}

#[derive(Clone, Debug)]
pub enum StageInputEvent {
    Touch {
        action: u32, // 0=down, 1=up, 2=move
        frame_w: u32,
        frame_h: u32,
        nx: f64,
        ny: f64,
    },
    Scroll {
        frame_w: u32,
        frame_h: u32,
        px: i32,
        py: i32,
        dx: f64,
        dy: f64,
    },
    DisplayAction {
        action: u32, // 0=Back, 1=Home
    },
    Key { action: u32, android_keycode: i32, meta_state: i32 },
    Pinch { phase: u8, cx: f64, cy: f64, factor: f64, frame_w: u32, frame_h: u32 },
}

fn build_bgra_texture(frame: &DecodedFrame) -> Option<gtk::gdk::Texture> {
    if frame.width == 0 || frame.height == 0 || frame.bgra.is_empty() {
        return None;
    }
    let stride = frame.bgra_stride as usize;
    let need = stride.checked_mul(frame.height as usize)?;
    if frame.bgra.len() < need {
        return None;
    }
    let bytes = gtk::glib::Bytes::from(&frame.bgra[..need]);
    let tex = gtk::gdk::MemoryTexture::new(
        frame.width as i32,
        frame.height as i32,
        gtk::gdk::MemoryFormat::B8g8r8a8,
        &bytes,
        stride,
    );
    Some(tex.upcast::<gtk::gdk::Texture>())
}

#[derive(Clone)]
pub struct VideoStage {
    pub root: gtk::Box,
    viewport: gtk::Overlay,
    picture: gtk::Picture,
    placeholder: gtk::Box,
    status_icon: gtk::Image,
    title_label: gtk::Label,
    subtitle_label: gtk::Label,
    decoder_hint: gtk::Label,
    audio_hint: gtk::Label,
    frame_size: Rc<Cell<(u32, u32)>>,
    last_texture: Rc<RefCell<Option<gtk::gdk::Texture>>>,
}

impl VideoStage {
    pub fn new(on_input: impl Fn(StageInputEvent) + 'static) -> Self {
        let on_input = Rc::new(on_input);
        let frame_size = Rc::new(Cell::new((0u32, 0u32)));
        let last_texture: Rc<RefCell<Option<gtk::gdk::Texture>>> = Rc::new(RefCell::new(None));
        let pointer_down = Rc::new(Cell::new(false));
        let pending_touch = Rc::new(Cell::new(None::<(u64, u32, u32, f64, f64)>));
        let active_touch = Rc::new(Cell::new(None::<(u32, u32, f64, f64)>));
        let last_pointer = Rc::new(Cell::new(None::<(f64, f64)>));
        {
            let (in_t, pt_t, pd_t, at_t) = (Rc::clone(&on_input), Rc::clone(&pending_touch), Rc::clone(&pointer_down), Rc::clone(&active_touch));
            TOUCH_DOWN_FLUSH.with(|slot| *slot.borrow_mut() = Some(Rc::new(move |gen| {
                if TOUCH_DOWN_GEN.load(Ordering::Acquire) != gen { return; }
                if let Some((pgen, fw, fh, nx, ny)) = pt_t.take() {
                    if pgen == gen {
                        pd_t.set(true);
                        at_t.set(Some((fw, fh, nx, ny)));
                        in_t(StageInputEvent::Touch { action: 0, frame_w: fw, frame_h: fh, nx, ny });
                    }
                }
            })));
        }

        let root = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(ds_tokens::SPACE_SM)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .hexpand(true)
            .vexpand(true)
            .margin_top(ds_tokens::SPACE_SM)
            .margin_bottom(ds_tokens::SPACE_SM)
            .margin_start(ds_tokens::SPACE_SM)
            .margin_end(ds_tokens::SPACE_SM)
            .build();

        let viewport = gtk::Overlay::new();
        viewport.set_halign(gtk::Align::Center);
        viewport.set_valign(gtk::Align::Center);
        viewport.set_width_request(ds_tokens::VIEWPORT_WIDTH);
        viewport.set_height_request(ds_tokens::VIEWPORT_HEIGHT);
        viewport.set_overflow(gtk::Overflow::Hidden);
        viewport.add_css_class("amirror-device-viewport");

        let picture = gtk::Picture::builder()
            .content_fit(gtk::ContentFit::Contain)
            .can_shrink(true)
            .hexpand(true)
            .vexpand(true)
            .focusable(true)
            .visible(false)
            .build();
        picture.update_property(&[gtk::accessible::Property::Label("Android mirrored screen")]);
        viewport.set_child(Some(&picture));

        let placeholder = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(ds_tokens::SPACE_10)
            .halign(gtk::Align::Center)
            .valign(gtk::Align::Center)
            .vexpand(true)
            .margin_top(ds_tokens::SPACE_STAGE_Y)
            .margin_bottom(ds_tokens::SPACE_STAGE_Y)
            .margin_start(ds_tokens::SPACE_XL)
            .margin_end(ds_tokens::SPACE_XL)
            .build();

        let status_icon = gtk::Image::builder()
            .icon_name("phone-symbolic")
            .pixel_size(48)
            .build();
        status_icon.add_css_class("dim-label");

        let title_label = gtk::Label::builder().label("No Device Connected").build();
        title_label.add_css_class("title-3");

        let subtitle_label = gtk::Label::builder()
            .label("Connect an Android device with USB debugging enabled.")
            .wrap(true)
            .justify(gtk::Justification::Center)
            .max_width_chars(30)
            .build();
        subtitle_label.add_css_class("dim-label");

        let decoder_hint = gtk::Label::builder()
            .label("Decoder: FFmpeg 9 ready (VA-API / CPU fallback)")
            .wrap(true)
            .justify(gtk::Justification::Center)
            .max_width_chars(28)
            .build();
        decoder_hint.add_css_class("caption");
        decoder_hint.add_css_class("dim-label");

        let audio_hint = gtk::Label::builder()
            .label("Audio: Enabled (standby)")
            .wrap(true)
            .justify(gtk::Justification::Center)
            .max_width_chars(28)
            .build();
        audio_hint.add_css_class("caption");
        audio_hint.add_css_class("dim-label");

        placeholder.append(&status_icon);
        placeholder.append(&title_label);
        placeholder.append(&subtitle_label);
        placeholder.append(&decoder_hint);
        placeholder.append(&audio_hint);
        viewport.add_overlay(&placeholder);

        // Input controllers on the viewport/picture.
        let click = gtk::GestureClick::new();
        click.set_button(0); // Handle Left (1=Touch), Middle (2=Home), Right (3=Back).
        {
            let on_input = Rc::clone(&on_input);
            let frame_size = Rc::clone(&frame_size);
            let pointer_down = Rc::clone(&pointer_down);
            let pending_touch = Rc::clone(&pending_touch);
            let active_touch = Rc::clone(&active_touch);
            let last_pointer = Rc::clone(&last_pointer);
            let pic_ref = picture.clone();
            click.connect_pressed(move |gesture, _n_press, x, y| {
                last_pointer.set(Some((x, y)));
                let _ = pic_ref.grab_focus();
                let btn = gesture.current_button();
                match map_mouse_button_action(btn) {
                    MouseButtonAction::Touch => {
                        let (fw, fh) = frame_size.get();
                        if fw == 0 || fh == 0 {
                            return;
                        }
                        if let Some((nx, ny)) = map_pointer_to_normalized(
                            x,
                            y,
                            f64::from(pic_ref.width()),
                            f64::from(pic_ref.height()),
                            fw,
                            fh,
                        ) {
                            let is_touch = gesture.current_event().and_then(|e| e.device()).map(|d| d.source()) == Some(gtk::gdk::InputSource::Touchscreen);
                            if is_touch {
                                // Short hold delay prevents a stray tap if a 2nd finger starts pinch,
                                // while still delivering DOWN well before Android's ~400ms long-press threshold.
                                let gen = TOUCH_DOWN_GEN.fetch_add(1, Ordering::AcqRel).wrapping_add(1);
                                pending_touch.set(Some((gen, fw, fh, nx, ny)));
                                std::thread::spawn(move || {
                                    std::thread::sleep(std::time::Duration::from_millis(120));
                                    if TOUCH_DOWN_GEN.load(Ordering::Acquire) == gen {
                                        gtk::glib::idle_add_once(move || {
                                            TOUCH_DOWN_FLUSH.with(|s| { if let Some(cb) = s.borrow().as_ref() { cb(gen); } });
                                        });
                                    }
                                });
                            } else {
                                pointer_down.set(true);
                                active_touch.set(Some((fw, fh, nx, ny)));
                                on_input(StageInputEvent::Touch { action: 0, frame_w: fw, frame_h: fh, nx, ny });
                            }
                        }
                    }
                    MouseButtonAction::Back => {
                        on_input(StageInputEvent::DisplayAction { action: 0 });
                    }
                    MouseButtonAction::Home => {
                        on_input(StageInputEvent::DisplayAction { action: 1 });
                    }
                    MouseButtonAction::Ignore => {}
                }
            });
        }
        {
            let on_input = Rc::clone(&on_input);
            let frame_size = Rc::clone(&frame_size);
            let (in_c, pt_c, at_c, pd_c) = (Rc::clone(&on_input), Rc::clone(&pending_touch), Rc::clone(&active_touch), Rc::clone(&pointer_down));
            let pointer_down = Rc::clone(&pointer_down);
            let pending_touch = Rc::clone(&pending_touch);
            let active_touch = Rc::clone(&active_touch);
            let pic_ref = picture.clone();
            click.connect_released(move |gesture, _n_press, x, y| {
                if gesture.current_button() != 1 { return; }
                let deferred = pending_touch.take();
                if deferred.is_some() { TOUCH_DOWN_GEN.fetch_add(1, Ordering::AcqRel); }
                let prev = active_touch.take();
                if deferred.is_none() && !pointer_down.replace(false) && prev.is_none() { return; }
                pointer_down.set(false);
                let (fw, fh) = frame_size.get();
                if fw == 0 || fh == 0 { return; }
                if let Some((_, dfw, dfh, dx, dy)) = deferred {
                    on_input(StageInputEvent::Touch { action: 0, frame_w: dfw, frame_h: dfh, nx: dx, ny: dy });
                }
                if let Some((nx, ny)) = map_pointer_to_normalized(x, y, f64::from(pic_ref.width()), f64::from(pic_ref.height()), fw, fh) {
                    on_input(StageInputEvent::Touch { action: 1, frame_w: fw, frame_h: fh, nx, ny });
                } else if let Some((pfw, pfh, px, py)) = prev {
                    on_input(StageInputEvent::Touch { action: 1, frame_w: pfw, frame_h: pfh, nx: px, ny: py });
                }
            });
            click.connect_cancel(move |_, _| {
                if pt_c.take().is_some() { TOUCH_DOWN_GEN.fetch_add(1, Ordering::AcqRel); }
                if let Some((pfw, pfh, px, py)) = at_c.take() {
                    if pd_c.replace(false) {
                        in_c(StageInputEvent::Touch { action: 1, frame_w: pfw, frame_h: pfh, nx: px, ny: py });
                    }
                } else {
                    pd_c.set(false);
                }
            });
        }
        let click_for_zoom = click.clone();
        picture.add_controller(click);

        let motion = gtk::EventControllerMotion::new();
        {
            let on_input = Rc::clone(&on_input);
            let frame_size = Rc::clone(&frame_size);
            let pointer_down = Rc::clone(&pointer_down);
            let pending_touch = Rc::clone(&pending_touch);
            let active_touch = Rc::clone(&active_touch);
            let last_pointer = Rc::clone(&last_pointer);
            let pic_ref = picture.clone();
            motion.connect_motion(move |_ctrl, x, y| {
                last_pointer.set(Some((x, y)));
                if let Some((_, dfw, dfh, dx, dy)) = pending_touch.take() {
                    TOUCH_DOWN_GEN.fetch_add(1, Ordering::AcqRel);
                    pointer_down.set(true);
                    active_touch.set(Some((dfw, dfh, dx, dy)));
                    on_input(StageInputEvent::Touch { action: 0, frame_w: dfw, frame_h: dfh, nx: dx, ny: dy });
                }
                if !pointer_down.get() {
                    return;
                }
                let (fw, fh) = frame_size.get();
                if fw == 0 || fh == 0 {
                    return;
                }
                if let Some((nx, ny)) = map_pointer_to_normalized(
                    x,
                    y,
                    f64::from(pic_ref.width()),
                    f64::from(pic_ref.height()),
                    fw,
                    fh,
                ) {
                    active_touch.set(Some((fw, fh, nx, ny)));
                    on_input(StageInputEvent::Touch {
                        action: 2,
                        frame_w: fw,
                        frame_h: fh,
                        nx,
                        ny,
                    });
                }
            });
        }
        picture.add_controller(motion);

        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::BOTH_AXES);
        {
            let on_input = Rc::clone(&on_input);
            let frame_size = Rc::clone(&frame_size);
            let last_pointer = Rc::clone(&last_pointer);
            let pic_ref = picture.clone();
            scroll.connect_scroll(move |ctrl, dx, dy| {
                let (fw, fh) = frame_size.get();
                if fw == 0 || fh == 0 {
                    return gtk::glib::Propagation::Proceed;
                }
                let norm = last_pointer.get().and_then(|(x, y)| {
                    map_pointer_to_normalized(x, y, f64::from(pic_ref.width()), f64::from(pic_ref.height()), fw, fh)
                }).unwrap_or((0.5, 0.5));
                if ctrl.current_event_state().contains(gtk::gdk::ModifierType::CONTROL_MASK) && dy.abs() > f64::EPSILON {
                    let factor = if dy < 0.0 { 1.15 } else { 0.87 };
                    on_input(StageInputEvent::Pinch { phase: 0, cx: norm.0, cy: norm.1, factor: 1.0, frame_w: fw, frame_h: fh });
                    on_input(StageInputEvent::Pinch { phase: 1, cx: norm.0, cy: norm.1, factor, frame_w: fw, frame_h: fh });
                    on_input(StageInputEvent::Pinch { phase: 2, cx: norm.0, cy: norm.1, factor: 1.0, frame_w: fw, frame_h: fh });
                    return gtk::glib::Propagation::Stop;
                }
                let (px, py) = (
                    (norm.0 * f64::from(fw)).round() as i32,
                    (norm.1 * f64::from(fh)).round() as i32,
                );
                let (sx, sy) = map_scroll_delta(dx, dy);
                on_input(StageInputEvent::Scroll {
                    frame_w: fw,
                    frame_h: fh,
                    px: px.clamp(0, fw as i32),
                    py: py.clamp(0, fh as i32),
                    dx: sx,
                    dy: sy,
                });
                gtk::glib::Propagation::Stop
            });
        }
        picture.add_controller(scroll);

        let zoom = gtk::GestureZoom::new();
        let last_scale = Rc::new(Cell::new(1.0_f64));
        {
            let (in_b, fs_b, ls_b, pic_b, pd_b, pt_b, at_b, ck_b) = (Rc::clone(&on_input), Rc::clone(&frame_size), Rc::clone(&last_scale), picture.clone(), Rc::clone(&pointer_down), Rc::clone(&pending_touch), Rc::clone(&active_touch), click_for_zoom);
            zoom.connect_begin(move |g, _| {
                ls_b.set(1.0);
                // Cancel any pending first-finger touch before DOWN fires so pinch never injects a tap.
                if pt_b.take().is_some() { TOUCH_DOWN_GEN.fetch_add(1, Ordering::AcqRel); }
                if let Some((pfw, pfh, px, py)) = at_b.take() {
                    if pd_b.replace(false) {
                        in_b(StageInputEvent::Touch { action: 1, frame_w: pfw, frame_h: pfh, nx: px, ny: py });
                    }
                } else {
                    pd_b.set(false);
                }
                let _ = ck_b.set_state(gtk::EventSequenceState::Denied);
                let (fw, fh) = fs_b.get(); if fw == 0 || fh == 0 { return; }
                let (cx, cy) = g.bounding_box_center().and_then(|(x, y)| map_pointer_to_normalized(x, y, f64::from(pic_b.width()), f64::from(pic_b.height()), fw, fh)).unwrap_or((0.5, 0.5));
                in_b(StageInputEvent::Pinch { phase: 0, cx, cy, factor: 1.0, frame_w: fw, frame_h: fh });
            });
            let (in_s, fs_s, ls_s) = (Rc::clone(&on_input), Rc::clone(&frame_size), Rc::clone(&last_scale));
            zoom.connect_scale_changed(move |_, scale| {
                let (fw, fh) = fs_s.get(); if fw == 0 || fh == 0 || scale <= 0.0 { return; }
                let prev = ls_s.get().max(0.05); ls_s.set(scale);
                in_s(StageInputEvent::Pinch { phase: 1, cx: 0.5, cy: 0.5, factor: scale / prev, frame_w: fw, frame_h: fh });
            });
            let (in_e, fs_e, in_c, fs_c) = (Rc::clone(&on_input), Rc::clone(&frame_size), Rc::clone(&on_input), Rc::clone(&frame_size));
            zoom.connect_end(move |_, _| { let (fw, fh) = fs_e.get(); if fw > 0 && fh > 0 { in_e(StageInputEvent::Pinch { phase: 2, cx: 0.5, cy: 0.5, factor: 1.0, frame_w: fw, frame_h: fh }); } });
            zoom.connect_cancel(move |_, _| { let (fw, fh) = fs_c.get(); if fw > 0 && fh > 0 { in_c(StageInputEvent::Pinch { phase: 2, cx: 0.5, cy: 0.5, factor: 1.0, frame_w: fw, frame_h: fh }); } });
        }
        picture.add_controller(zoom);

        let key_ctrl = gtk::EventControllerKey::new();
        {
            let on_input = Rc::clone(&on_input);
            key_ctrl.connect_key_pressed(move |_ctrl, keyval, _keycode, state| {
                if let Some(android_keycode) = map_gdk_keyval_to_android_keycode(keyval.into_glib()) {
                    on_input(StageInputEvent::Key {
                        action: 0,
                        android_keycode,
                        meta_state: map_gdk_modifiers_to_android_meta(state),
                    });
                    return gtk::glib::Propagation::Stop;
                }
                gtk::glib::Propagation::Proceed
            });
        }
        {
            let on_input = Rc::clone(&on_input);
            key_ctrl.connect_key_released(move |_ctrl, keyval, _keycode, state| {
                if let Some(android_keycode) = map_gdk_keyval_to_android_keycode(keyval.into_glib()) {
                    on_input(StageInputEvent::Key {
                        action: 1,
                        android_keycode,
                        meta_state: map_gdk_modifiers_to_android_meta(state),
                    });
                }
            });
        }
        picture.add_controller(key_ctrl);

        root.append(&viewport);

        let footer_hint = gtk::Label::builder()
            .label("Left-click touch • Right-click Back • Middle-click Home")
            .build();
        footer_hint.add_css_class("caption");
        footer_hint.add_css_class("dim-label");
        root.append(&footer_hint);

        Self {
            root,
            viewport,
            picture,
            placeholder,
            status_icon,
            title_label,
            subtitle_label,
            decoder_hint,
            audio_hint,
            frame_size,
            last_texture,
        }
    }

    pub fn set_flex_expand(&self, flex: bool) {
        let align = if flex { gtk::Align::Fill } else { gtk::Align::Center };
        self.viewport.set_hexpand(flex); self.viewport.set_vexpand(flex);
        self.viewport.set_halign(align); self.viewport.set_valign(align);
        self.root.set_halign(align); self.root.set_valign(align);
    }
    pub fn viewport_size(&self) -> (f64, f64, f64) {
        (f64::from(self.viewport.width()), f64::from(self.viewport.height()), f64::from(self.viewport.scale_factor().max(1)))
    }

    pub fn update_placeholder(
        &self,
        device: Option<&DeviceRow>,
        fps: i64,
        video_quality: &str,
        audio_enabled: bool,
        pipewire_running: bool,
        decoder_status: &str,
    ) {
        let icon_name = if device.map(|d| d.online).unwrap_or(false) {
            "phone-symbolic"
        } else {
            "network-offline-symbolic"
        };
        self.status_icon.set_icon_name(Some(icon_name));

        let title_text = match device {
            Some(d) if d.online => d.display_name.clone(),
            Some(d) => format!("{} (Offline)", d.display_name),
            None => "No Device Connected".to_string(),
        };
        self.title_label.set_label(&title_text);

        let subtitle_text = match device {
            Some(d) if d.online => format!("{} • {} fps • {}", d.resolution, fps, video_quality),
            Some(_) => "Reconnect USB or Wi-Fi ADB to resume streaming.".to_string(),
            None => "Connect an Android device with USB debugging enabled.".to_string(),
        };
        self.subtitle_label.set_label(&subtitle_text);
        self.decoder_hint.set_label(decoder_status);
        self.audio_hint.set_label(if !audio_enabled {
            "Audio: Off"
        } else if pipewire_running {
            "Audio: PipeWire RT running"
        } else {
            "Audio: Enabled (standby)"
        });
    }

    pub fn present_frame(&self, frame: DecodedFrame) -> &'static str {
        let Some(tex) = build_bgra_texture(&frame) else {
            return "empty";
        };
        self.frame_size.set((frame.width, frame.height));
        *self.last_texture.borrow_mut() = Some(tex.clone());
        self.picture.set_paintable(Some(&tex));
        self.picture.set_visible(true);
        self.placeholder.set_visible(false);
        "bgra"
    }

    pub fn snapshot_texture(&self) -> Option<gtk::gdk::Texture> {
        self.last_texture.borrow().clone()
    }

    pub fn clear_frame(&self) {
        self.frame_size.set((0, 0));
        *self.last_texture.borrow_mut() = None;
        self.picture.set_paintable(None::<&gtk::gdk::Texture>);
        self.picture.set_visible(false);
        self.placeholder.set_visible(true);
    }

    #[allow(dead_code)]
    pub fn has_frame(&self) -> bool {
        let (w, h) = self.frame_size.get();
        w > 0 && h > 0
    }
}

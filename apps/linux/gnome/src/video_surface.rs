//! Live video stage widget rendering real FFmpeg 9 decoded frames via GTK 4.14+
//! `GdkDmabufTextureBuilder` (when VA-API DRM-PRIME DMABuf import succeeds) with automatic
//! `GdkMemoryTexture` BGRA fallback, aspect-fit scaling, and pointer/scroll/keyboard forwarding.

use crate::ds_tokens;
use crate::ffmpeg::{DecodedFrame, DmabufFdGuard};
use crate::input::{
    map_gdk_keyval_to_android_keycode, map_gdk_modifiers_to_android_meta, map_mouse_button_action,
    map_pointer_to_normalized, map_scroll_delta, MouseButtonAction,
};
use crate::model::DeviceRow;
use gtk4 as gtk;
use gtk::glib::translate::IntoGlib;
use gtk::prelude::*;
use std::cell::Cell;
use std::rc::Rc;
use std::sync::Arc;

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
        dx: f64,
        dy: f64,
    },
    DisplayAction {
        action: u32, // 0=Back, 1=Home
    },
    Key {
        action: u32, // 0=down, 1=up
        android_keycode: i32,
        meta_state: i32,
    },
}

pub fn dmabuf_builder_available() -> bool {
    if gtk::major_version() > 4 || (gtk::major_version() == 4 && gtk::minor_version() >= 14) {
        let _builder = gtk::gdk::DmabufTextureBuilder::new();
        true
    } else {
        false
    }
}

/// Attempts zero-copy DMABuf texture creation via `GdkDmabufTextureBuilder::build_with_release_func`
/// transferring single-close ownership of the plane FDs into GTK's `GDestroyNotify` callback.
/// On builder error or unsupported compositor, FDs are released immediately (never double-closed
/// even if GTK also invokes the release callback) and `None` is returned so callers fall back to BGRA.
fn try_build_dmabuf_texture(frame: &mut DecodedFrame) -> Option<gtk::gdk::Texture> {
    if !dmabuf_builder_available() {
        return None;
    }
    let dmabuf = frame.dmabuf.take()?;
    if dmabuf.planes.is_empty() || dmabuf.planes.len() > 4 {
        return None; // DmabufPlanes::drop closes any FDs
    }
    if dmabuf.planes.iter().any(|p| p.fd < 0) {
        return None; // DmabufPlanes::drop closes valid FDs
    }
    let display = gtk::gdk::Display::default()?;
    let builder = gtk::gdk::DmabufTextureBuilder::new();
    builder.set_display(&display);
    builder.set_width(frame.width);
    builder.set_height(frame.height);
    builder.set_fourcc(dmabuf.fourcc);
    builder.set_modifier(dmabuf.modifier);
    builder.set_premultiplied(true);
    builder.set_n_planes(dmabuf.planes.len() as u32);
    for (i, plane) in dmabuf.planes.iter().enumerate() {
        builder.set_fd(i as u32, plane.fd);
        builder.set_offset(i as u32, plane.offset);
        builder.set_stride(i as u32, plane.stride);
    }

    let guard = Arc::new(DmabufFdGuard::new(dmabuf));
    let release_guard = Arc::clone(&guard);
    match unsafe {
        builder.build_with_release_func(move || {
            let _ = release_guard.release_now();
        })
    } {
        Ok(texture) => Some(texture),
        Err(_) => {
            // Release FDs immediately on failure; idempotent if GTK also triggers destroy_closure.
            let _ = guard.release_now();
            None
        }
    }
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
    picture: gtk::Picture,
    placeholder: gtk::Box,
    status_icon: gtk::Image,
    title_label: gtk::Label,
    subtitle_label: gtk::Label,
    decoder_hint: gtk::Label,
    audio_hint: gtk::Label,
    frame_size: Rc<Cell<(u32, u32)>>,
}

impl VideoStage {
    pub fn new(on_input: impl Fn(StageInputEvent) + 'static) -> Self {
        let on_input = Rc::new(on_input);
        let frame_size = Rc::new(Cell::new((0u32, 0u32)));
        let pointer_down = Rc::new(Cell::new(false));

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
            let pic_ref = picture.clone();
            click.connect_pressed(move |gesture, _n_press, x, y| {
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
                            pointer_down.set(true);
                            on_input(StageInputEvent::Touch {
                                action: 0,
                                frame_w: fw,
                                frame_h: fh,
                                nx,
                                ny,
                            });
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
            let pointer_down = Rc::clone(&pointer_down);
            let pic_ref = picture.clone();
            click.connect_released(move |gesture, _n_press, x, y| {
                if gesture.current_button() != 1 || !pointer_down.get() {
                    return;
                }
                pointer_down.set(false);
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
                    on_input(StageInputEvent::Touch {
                        action: 1,
                        frame_w: fw,
                        frame_h: fh,
                        nx,
                        ny,
                    });
                }
            });
        }
        picture.add_controller(click);

        let motion = gtk::EventControllerMotion::new();
        {
            let on_input = Rc::clone(&on_input);
            let frame_size = Rc::clone(&frame_size);
            let pointer_down = Rc::clone(&pointer_down);
            let pic_ref = picture.clone();
            motion.connect_motion(move |_ctrl, x, y| {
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
            scroll.connect_scroll(move |_ctrl, dx, dy| {
                let (fw, fh) = frame_size.get();
                if fw == 0 || fh == 0 {
                    return gtk::glib::Propagation::Proceed;
                }
                let (sx, sy) = map_scroll_delta(dx, dy);
                on_input(StageInputEvent::Scroll {
                    frame_w: fw,
                    frame_h: fh,
                    dx: sx,
                    dy: sy,
                });
                gtk::glib::Propagation::Stop
            });
        }
        picture.add_controller(scroll);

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
            picture,
            placeholder,
            status_icon,
            title_label,
            subtitle_label,
            decoder_hint,
            audio_hint,
            frame_size,
        }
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

    pub fn present_frame(&self, mut frame: DecodedFrame) -> &'static str {
        let (tex, path_label) = match try_build_dmabuf_texture(&mut frame) {
            Some(t) => (t, "dmabuf"),
            None => match build_bgra_texture(&frame) {
                Some(t) => (t, "bgra"),
                None => return "empty",
            },
        };
        self.frame_size.set((frame.width, frame.height));
        self.picture.set_paintable(Some(&tex));
        self.picture.set_visible(true);
        self.placeholder.set_visible(false);
        path_label
    }

    pub fn clear_frame(&self) {
        self.frame_size.set((0, 0));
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

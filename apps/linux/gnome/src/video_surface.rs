//! Zero-copy video stage placeholder probing GTK 4.14+ `GdkDmabufTextureBuilder`
//! and rendering a crisp native frame viewport ready for VA-API NV12/DMABuf frames.

use crate::ds_tokens;
use crate::model::DeviceRow;
use gtk4 as gtk;
use gtk::prelude::*;

pub fn dmabuf_builder_available() -> bool {
    if gtk::major_version() > 4 || (gtk::major_version() == 4 && gtk::minor_version() >= 14) {
        let _builder = gtk::gdk::DmabufTextureBuilder::new();
        true
    } else {
        false
    }
}

pub fn build_video_stage(
    device: Option<&DeviceRow>,
    fps: i64,
    video_quality: &str,
    audio_enabled: bool,
    pipewire_running: bool,
) -> gtk::Box {
    let container = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(ds_tokens::SPACE_MD)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .hexpand(true)
        .vexpand(true)
        .margin_top(ds_tokens::SPACE_XL)
        .margin_bottom(ds_tokens::SPACE_XL)
        .margin_start(ds_tokens::SPACE_XL)
        .margin_end(ds_tokens::SPACE_XL)
        .build();

    let viewport = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(ds_tokens::SPACE_10)
        .halign(gtk::Align::Center)
        .valign(gtk::Align::Center)
        .width_request(ds_tokens::VIEWPORT_WIDTH)
        .height_request(ds_tokens::VIEWPORT_HEIGHT)
        .build();
    viewport.add_css_class("amirror-device-viewport");

    let inner = gtk::Box::builder()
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

    let icon_name = if device.map(|d| d.online).unwrap_or(false) {
        "phone-symbolic"
    } else {
        "network-offline-symbolic"
    };
    let icon = gtk::Image::builder()
        .icon_name(icon_name)
        .pixel_size(48)
        .build();
    icon.add_css_class("dim-label");

    let title_text = match device {
        Some(d) if d.online => d.display_name.clone(),
        Some(d) => format!("{} (Offline)", d.display_name),
        None => "No Device Connected".to_string(),
    };
    let title = gtk::Label::builder()
        .label(&title_text)
        .build();
    title.add_css_class("title-3");

    let surface_mode = if dmabuf_builder_available() {
        "PHASE-2: Video decoder unprobed (DMABuf API present)"
    } else {
        "PHASE-2: Video decoder not attached"
    };
    let subtitle_text = match device {
        Some(d) if d.online => format!("{} • {} fps • {}", d.resolution, fps, video_quality),
        Some(_) => "Reconnect USB or Wi-Fi ADB to resume streaming.".to_string(),
        None => "Connect an Android device with USB debugging enabled.".to_string(),
    };
    let subtitle = gtk::Label::builder()
        .label(&subtitle_text)
        .wrap(true)
        .justify(gtk::Justification::Center)
        .max_width_chars(30)
        .build();
    subtitle.add_css_class("dim-label");

    let gl_hint = gtk::Label::builder()
        .label(surface_mode)
        .build();
    gl_hint.add_css_class("caption");
    gl_hint.add_css_class("dim-label");

    let audio_hint = gtk::Label::builder()
        .label(if !audio_enabled {
            "Audio: Off"
        } else if pipewire_running {
            "Audio: PipeWire RT running"
        } else {
            "Audio: Enabled (standby — stream inactive)"
        })
        .build();
    audio_hint.add_css_class("caption");
    audio_hint.add_css_class("dim-label");

    inner.append(&icon);
    inner.append(&title);
    inner.append(&subtitle);
    inner.append(&gl_hint);
    inner.append(&audio_hint);
    viewport.append(&inner);
    container.append(&viewport);

    container
}

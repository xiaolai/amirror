//! Entry point for `amirror-gtk` (GNOME GTK 4 / Libadwaita 1.5+ shell).

mod clipboard_image;
mod core_ffi;
mod ds_tokens;
mod ffmpeg;
mod input;
mod model;
mod portal;
#[path = "generated/protocol.rs"] #[allow(dead_code)] mod protocol;
mod session;
mod settings_dialog;
mod spina_i18n;
#[path = "../../generated/spina_tokens.rs"] #[allow(dead_code)] mod spina_tokens;
#[cfg(test)]
mod tests;
mod ui;
mod video_surface;

use core_ffi::{default_profile_path, CoreKernel};
use gtk4 as gtk;
use gtk::prelude::*;
use libadwaita as adw;
use model::LaunchOptions;
use std::sync::Arc;

const SPINA_TOKENS_CSS: &str = include_str!("../../generated/spina-tokens.generated.css");
const APP_STYLE_CSS: &str = include_str!("../data/style.css");

fn build_spina_layout_css() -> String {
    format!(
        "\
.amirror-stage-frame {{
  border-radius: {radius_lg}px;
}}
.amirror-device-viewport {{
  border-radius: {radius_lg}px;
}}
.amirror-chip-pill {{
  border-radius: 999px;
  padding: {space_xs}px {space_sm}px;
}}
.amirror-notice-banner {{
  border-radius: {radius_md}px;
  padding: {space_sm}px {space_md}px;
}}
",
        radius_lg = spina_tokens::radius_px::LG,
        radius_md = spina_tokens::radius_px::MD,
        space_xs = spina_tokens::space_px::XS,
        space_sm = spina_tokens::space_px::SM,
        space_md = spina_tokens::space_px::MD,
    )
}

fn load_stylesheets() {
    let Some(display) = gtk::gdk::Display::default() else {
        return;
    };

    let tokens_provider = gtk::CssProvider::new();
    tokens_provider.load_from_string(SPINA_TOKENS_CSS);
    gtk::style_context_add_provider_for_display(
        &display,
        &tokens_provider,
        gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
    );

    let app_provider = gtk::CssProvider::new();
    app_provider.load_from_string(APP_STYLE_CSS);
    gtk::style_context_add_provider_for_display(
        &display,
        &app_provider,
        gtk::STYLE_PROVIDER_PRIORITY_APPLICATION + 1,
    );

    let layout_provider = gtk::CssProvider::new();
    layout_provider.load_from_string(&build_spina_layout_css());
    gtk::style_context_add_provider_for_display(
        &display,
        &layout_provider,
        gtk::STYLE_PROVIDER_PRIORITY_APPLICATION + 2,
    );
}

fn main() -> gtk::glib::ExitCode {
    let opts = LaunchOptions::parse(std::env::args().skip(1));
    let profile_path = default_profile_path();
    let kernel = CoreKernel::open_with_profile_path(profile_path.as_deref())
        .ok()
        .map(Arc::new);

    let non_unique = opts.demo || opts.demo_h264.is_some();
    let app_flags = if non_unique {
        gtk::gio::ApplicationFlags::NON_UNIQUE
    } else {
        gtk::gio::ApplicationFlags::default()
    };
    let app = adw::Application::builder()
        .application_id("app.amirror.desktop")
        .flags(app_flags)
        .build();

    let opts_for_activate = opts.clone();
    app.connect_activate(move |app| {
        if let Some(win) = app.active_window() {
            win.present();
            return;
        }
        load_stylesheets();
        ui::build_main_window(app, &opts_for_activate, kernel.clone());
    });

    // Pass empty argv to GTK so custom CLI flags (--demo, --demo-h264, --settings, etc.) parse cleanly.
    app.run_with_args::<&str>(&[])
}

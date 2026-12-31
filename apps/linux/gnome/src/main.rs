//! Entry point for `amirror-gtk` (GNOME GTK 4 / Libadwaita 1.5+ shell).

mod core_ffi;
mod ds_tokens;
mod ffmpeg;
mod input;
mod model;
mod portal;
mod session;
mod settings_dialog;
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
}

fn main() -> gtk::glib::ExitCode {
    let opts = LaunchOptions::parse(std::env::args().skip(1));
    let profile_path = default_profile_path();
    let kernel = CoreKernel::open_with_profile_path(profile_path.as_deref())
        .ok()
        .map(Arc::new);

    let non_unique = opts.demo
        || opts.demo_h264.is_some()
        || opts.open_settings
        || opts.all_toggles_on
        || opts.color_scheme.is_some()
        || opts.select_device.is_some();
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
        load_stylesheets();
        ui::build_main_window(app, &opts_for_activate, kernel.clone());
    });

    // Pass empty argv to GTK so custom CLI flags (--demo, --demo-h264, --settings, etc.) parse cleanly.
    app.run_with_args::<&str>(&[])
}

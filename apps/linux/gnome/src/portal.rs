//! XDG Desktop Portal helpers and honest Wayland security-boundary policies.

use gtk4 as gtk;
use gtk::gio::prelude::FileExt;

pub const WAYLAND_CLIPBOARD_NOTICE: &str =
    "Wayland only allows clipboard sync while amirror is focused.";
pub const WAYLAND_SHORTCUTS_NOTICE: &str =
    "Global shortcuts require desktop portal support on Wayland.";
pub const UPDATES_MANAGED_NOTICE: &str =
    "Updates managed by Flatpak or your system package manager.";
pub const CLIPBOARD_PRIVACY_NOTE: &str =
    "Concealed password-manager clips, transient items, sensitive Android clips, and locked-screen changes are never synced.";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DisplayServer {
    Wayland,
    X11,
    Unknown,
}

pub fn detect_display_server() -> DisplayServer {
    if std::env::var_os("WAYLAND_DISPLAY").is_some()
        || std::env::var("XDG_SESSION_TYPE")
            .map(|v| v.eq_ignore_ascii_case("wayland"))
            .unwrap_or(false)
    {
        DisplayServer::Wayland
    } else if std::env::var_os("DISPLAY").is_some() {
        DisplayServer::X11
    } else {
        DisplayServer::Unknown
    }
}

#[allow(dead_code)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ClipboardAccessDecision {
    AllowFocused,
    AllowManualSend,
    BlockUnfocusedWayland,
    BlockDisabled,
    BlockSensitiveOrLocked,
}

/// Fail-closed policy enforcing Wayland unfocused clipboard read prohibition and
/// privacy restrictions before reading clipboard bytes.
#[allow(dead_code)]
pub fn evaluate_clipboard_policy(
    server: DisplayServer,
    sync_mode: &str,
    window_focused: bool,
    manual_trigger: bool,
    screen_locked: bool,
    is_sensitive: bool,
) -> ClipboardAccessDecision {
    if sync_mode == "off" {
        return ClipboardAccessDecision::BlockDisabled;
    }
    if screen_locked || is_sensitive {
        return ClipboardAccessDecision::BlockSensitiveOrLocked;
    }
    if manual_trigger {
        return ClipboardAccessDecision::AllowManualSend;
    }
    if server == DisplayServer::Wayland && !window_focused {
        return ClipboardAccessDecision::BlockUnfocusedWayland;
    }
    ClipboardAccessDecision::AllowFocused
}

#[allow(dead_code)]
pub fn open_file_transfer_dialog(window: &impl gtk::prelude::IsA<gtk::Window>, on_result: impl Fn(Option<String>) + 'static) {
    let dialog = gtk::FileDialog::builder()
        .title("Select File to Send to Android")
        .modal(true)
        .build();
    dialog.open(Some(window), gtk::gio::Cancellable::NONE, move |res| {
        match res {
            Ok(file) => on_result(file.path().map(|p| p.display().to_string())),
            Err(_) => on_result(None),
        }
    });
}

#[allow(dead_code)]
pub fn open_external_uri(window: &impl gtk::prelude::IsA<gtk::Window>, uri: &str) {
    if !uri.starts_with("https://") {
        return;
    }
    let launcher = gtk::UriLauncher::new(uri);
    launcher.launch(Some(window), gtk::gio::Cancellable::NONE, |_| {});
}

//! XDG Desktop Portal helpers and honest Wayland security-boundary policies.

use gtk4 as gtk;
use gtk::gio::prelude::FileExt;

pub const WAYLAND_CLIPBOARD_NOTICE: &str =
    "Wayland only allows clipboard sync while aMirror is focused.";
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

fn is_hex_run(bytes: &[u8]) -> bool {
    bytes.len() >= 24 && bytes.iter().all(|b| b.is_ascii_hexdigit())
}

pub fn redact_diagnostics(input: &str, known_serials: &[String]) -> String {
    let mut text = input.to_string();
    for serial in known_serials {
        if serial.len() >= 4 {
            text = text.replace(serial.as_str(), "<serial>");
        }
    }
    let mut out = String::with_capacity(text.len());
    for word in text.split_inclusive(|c: char| c.is_whitespace() || c == '"' || c == '\'') {
        let (tok, sep) = match word.chars().next_back() {
            Some(c) if c.is_whitespace() || c == '"' || c == '\'' => (&word[..word.len() - c.len_utf8()], &word[word.len() - c.len_utf8()..]),
            _ => (word, ""),
        };
        let clean = if tok.contains("amirror://pair?") {
            "amirror://pair?<redacted>".to_string()
        } else if let Some((k, v)) = tok.split_once('=') {
            let kl = k.to_ascii_lowercase();
            if ["token", "pin", "secret", "password", "key"].iter().any(|s| kl.ends_with(s)) {
                format!("{k}=<redacted>")
            } else {
                format!("{k}={}", scrub_token(v))
            }
        } else {
            scrub_token(tok)
        };
        out.push_str(&clean);
        out.push_str(sep);
    }
    out
}

fn scrub_token(tok: &str) -> String {
    if let Some(rest) = tok.strip_prefix("/home/") {
        if let Some((_, tail)) = rest.split_once('/') {
            return format!("~/{tail}");
        }
        return "~".to_string();
    }
    let core = tok.split(':').next().unwrap_or(tok);
    let octets: Vec<&str> = core.split('.').collect();
    if octets.len() == 4 && octets.iter().all(|o| !o.is_empty() && o.len() <= 3 && o.bytes().all(|b| b.is_ascii_digit())) {
        return "<ip>".to_string();
    }
    if is_hex_run(tok.as_bytes()) {
        return "<hex>".to_string();
    }
    tok.to_string()
}

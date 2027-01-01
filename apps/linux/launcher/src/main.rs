//! Zero-toolkit Linux launcher for aMirror v2 (`amirror`).
//!
//! Intentionally links ZERO GTK, Libadwaita, Qt, or KF6 libraries so it runs cleanly
//! on single-desktop installations and dispatches via `execv` to `amirror-gtk` or
//! `amirror-qt` based on `--ui=gtk|qt|auto` and `$XDG_CURRENT_DESKTOP`.

use std::env;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

pub const GTK_BINARY: &str = "amirror-gtk";
pub const QT_BINARY: &str = "amirror-qt";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UiPreference {
    Auto,
    Gtk,
    Qt,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TargetShell {
    Gtk,
    Qt,
}

impl TargetShell {
    pub fn binary_name(self) -> &'static str {
        match self {
            TargetShell::Gtk => GTK_BINARY,
            TargetShell::Qt => QT_BINARY,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ParsedArgs {
    pub ui: UiPreference,
    pub passthrough: Vec<OsString>,
    pub show_help: bool,
    pub print_choice: bool,
}

pub fn parse_args<I>(args: I) -> Result<ParsedArgs, String>
where
    I: IntoIterator<Item = OsString>,
{
    let mut ui = UiPreference::Auto;
    let mut passthrough = Vec::new();
    let mut show_help = false;
    let mut print_choice = false;
    let mut end_of_flags = false;
    let mut iter = args.into_iter();

    while let Some(arg) = iter.next() {
        if end_of_flags {
            passthrough.push(arg);
            continue;
        }
        let s = arg.to_string_lossy();
        if s == "--" {
            end_of_flags = true;
            continue;
        }
        if s == "--help" || s == "-h" {
            show_help = true;
            continue;
        }
        if s == "--print-choice" {
            print_choice = true;
            continue;
        }
        if let Some(val) = s.strip_prefix("--ui=") {
            ui = parse_ui_value(val)?;
            continue;
        }
        if s == "--ui" {
            let next = iter
                .next()
                .ok_or_else(|| "missing value for --ui (expected gtk, qt, or auto)".to_string())?;
            ui = parse_ui_value(&next.to_string_lossy())?;
            continue;
        }
        passthrough.push(arg);
    }

    Ok(ParsedArgs {
        ui,
        passthrough,
        show_help,
        print_choice,
    })
}

fn parse_ui_value(raw: &str) -> Result<UiPreference, String> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "auto" => Ok(UiPreference::Auto),
        "gtk" | "gnome" | "adw" => Ok(UiPreference::Gtk),
        "qt" | "kde" | "plasma" => Ok(UiPreference::Qt),
        other => Err(format!(
            "invalid --ui value '{other}' (expected gtk, qt, or auto)"
        )),
    }
}

fn classify_desktop_str(raw: &str) -> Option<TargetShell> {
    let lower = raw.to_ascii_lowercase();
    let mut saw_gtk = false;
    for token in lower.split([':', ';', ' ', '/']) {
        match token.trim() {
            "kde" | "plasma" | "plasmawayland" | "plasmax11" | "lxqt" => {
                return Some(TargetShell::Qt);
            }
            "gnome" | "gnome-classic" | "ubuntu" | "cosmic" | "pop" | "pantheon"
            | "budgie" | "cinnamon" | "xfce" | "mate" => {
                saw_gtk = true;
            }
            _ => {}
        }
    }
    saw_gtk.then_some(TargetShell::Gtk)
}

pub fn preferred_shell_for_desktop(
    xdg_current_desktop: Option<&str>,
    desktop_session: Option<&str>,
) -> TargetShell {
    if let Some(shell) = xdg_current_desktop.and_then(classify_desktop_str) {
        return shell;
    }
    if let Some(shell) = desktop_session.and_then(classify_desktop_str) {
        return shell;
    }
    TargetShell::Gtk
}

pub fn resolve_shell_order(
    pref: UiPreference,
    xdg_current_desktop: Option<&str>,
    desktop_session: Option<&str>,
) -> [TargetShell; 2] {
    match pref {
        UiPreference::Gtk => [TargetShell::Gtk, TargetShell::Qt],
        UiPreference::Qt => [TargetShell::Qt, TargetShell::Gtk],
        UiPreference::Auto => match preferred_shell_for_desktop(xdg_current_desktop, desktop_session) {
            TargetShell::Qt => [TargetShell::Qt, TargetShell::Gtk],
            TargetShell::Gtk => [TargetShell::Gtk, TargetShell::Qt],
        },
    }
}

pub fn select_executable<F>(
    pref: UiPreference,
    xdg_current_desktop: Option<&str>,
    desktop_session: Option<&str>,
    current_exe: Option<&Path>,
    path_env: Option<&OsString>,
    appdir: Option<&Path>,
    exists_exec: F,
) -> Option<(TargetShell, PathBuf)>
where
    F: Fn(&Path) -> bool,
{
    let order = resolve_shell_order(pref, xdg_current_desktop, desktop_session);
    for shell in order {
        let name = shell.binary_name();
        if let Some(root) = appdir {
            // Inside an AppImage bundle, never fall back to unrelated system binaries.
            let bundled = root.join("usr/bin").join(name);
            if exists_exec(&bundled) {
                return Some((shell, bundled));
            }
            if let Some(exe) = current_exe {
                if exe.starts_with(root) {
                    if let Some(dir) = exe.parent() {
                        let sibling = dir.join(name);
                        if exists_exec(&sibling) {
                            return Some((shell, sibling));
                        }
                    }
                }
            }
            continue;
        }
        if let Some(exe) = current_exe {
            if let Some(dir) = exe.parent() {
                let sibling = dir.join(name);
                if exists_exec(&sibling) {
                    return Some((shell, sibling));
                }
            }
        }
        if let Some(paths) = path_env {
            for dir in env::split_paths(paths) {
                let candidate = dir.join(name);
                if exists_exec(&candidate) {
                    return Some((shell, candidate));
                }
            }
        }
    }
    None
}

#[cfg(unix)]
fn is_executable_file(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    match std::fs::metadata(path) {
        Ok(meta) => meta.is_file() && (meta.permissions().mode() & 0o111 != 0),
        Err(_) => false,
    }
}

#[cfg(not(unix))]
fn is_executable_file(path: &Path) -> bool {
    path.is_file()
}

fn print_usage() {
    println!("amirror — aMirror v2 Linux launcher (zero-toolkit)");
    println!("Usage: amirror [--ui=auto|gtk|qt] [--print-choice] [--] [shell args...]");
    println!("  --ui=auto       Select amirror-qt on KDE/Plasma, amirror-gtk on GNOME/COSMIC/other");
    println!("  --ui=gtk        Prefer amirror-gtk (falls back to amirror-qt if missing)");
    println!("  --ui=qt         Prefer amirror-qt (falls back to amirror-gtk if missing)");
    println!("  --print-choice  Print resolved shell binary path and exit without launching");
}

pub fn build_child_path_env(
    binary_path: &Path,
    existing_path: Option<&OsString>,
    is_dir_with_adb: impl Fn(&Path) -> bool,
) -> Option<OsString> {
    let mut prepend: Vec<PathBuf> = Vec::new();
    if let Some(bin_dir) = binary_path.parent() {
        if let Some(prefix_dir) = bin_dir.parent() {
            let platform_tools = prefix_dir.join("share/amirror/platform-tools");
            if is_dir_with_adb(&platform_tools) {
                prepend.push(platform_tools);
            }
        }
        if is_dir_with_adb(bin_dir) {
            prepend.push(bin_dir.to_path_buf());
        }
    }
    if prepend.is_empty() {
        return None;
    }
    let mut entries = prepend;
    if let Some(existing) = existing_path {
        for dir in env::split_paths(existing) {
            if !entries.iter().any(|p| p == &dir) {
                entries.push(dir);
            }
        }
    }
    env::join_paths(entries).ok()
}

fn dir_contains_exec_adb(dir: &Path) -> bool {
    is_executable_file(&dir.join("adb"))
}

fn main() -> ExitCode {
    let parsed = match parse_args(env::args_os().skip(1)) {
        Ok(p) => p,
        Err(msg) => {
            eprintln!("amirror: {msg}");
            return ExitCode::from(2);
        }
    };

    if parsed.show_help {
        print_usage();
        return ExitCode::SUCCESS;
    }

    let xdg = env::var("XDG_CURRENT_DESKTOP").ok();
    let session = env::var("DESKTOP_SESSION").ok();
    let current_exe = env::current_exe().ok();
    let path_env = env::var_os("PATH");
    let appdir = env::var_os("APPDIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);

    let Some((shell, binary_path)) = select_executable(
        parsed.ui,
        xdg.as_deref(),
        session.as_deref(),
        current_exe.as_deref(),
        path_env.as_ref(),
        appdir.as_deref(),
        is_executable_file,
    ) else {
        eprintln!(
            "amirror: neither '{GTK_BINARY}' nor '{QT_BINARY}' was found beside the launcher or in PATH."
        );
        return ExitCode::from(127);
    };

    if parsed.print_choice {
        println!("{} {}", shell.binary_name(), binary_path.display());
        return ExitCode::SUCCESS;
    }

    let mut cmd = std::process::Command::new(&binary_path);
    if let Some(updated_path) =
        build_child_path_env(&binary_path, path_env.as_ref(), dir_contains_exec_adb)
    {
        cmd.env("PATH", updated_path);
    }
    cmd.args(&parsed.passthrough);

    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        let err = cmd.exec();
        eprintln!("amirror: failed to exec {}: {err}", binary_path.display());
        ExitCode::from(126)
    }

    #[cfg(not(unix))]
    {
        match cmd.status() {
            Ok(status) => ExitCode::from(status.code().unwrap_or(1) as u8),
            Err(err) => {
                eprintln!("amirror: failed to launch {}: {err}", binary_path.display());
                ExitCode::from(126)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn os(s: &str) -> OsString {
        OsString::from(s)
    }

    #[test]
    fn desktop_selection_matches_kde_and_gnome() {
        assert_eq!(preferred_shell_for_desktop(Some("KDE"), None), TargetShell::Qt);
        assert_eq!(
            preferred_shell_for_desktop(Some("ubuntu:KDE"), None),
            TargetShell::Qt
        );
        assert_eq!(
            preferred_shell_for_desktop(Some("Hyprland"), Some("plasmawayland")),
            TargetShell::Qt
        );
        assert_eq!(
            preferred_shell_for_desktop(Some("GNOME"), None),
            TargetShell::Gtk
        );
        assert_eq!(
            preferred_shell_for_desktop(Some("COSMIC"), None),
            TargetShell::Gtk
        );
        assert_eq!(
            preferred_shell_for_desktop(Some("Hyprland"), None),
            TargetShell::Gtk
        );
        assert_eq!(preferred_shell_for_desktop(None, None), TargetShell::Gtk);
    }

    #[test]
    fn explicit_ui_flag_and_passthrough_parsing() {
        let p = parse_args([os("--ui=qt"), os("--demo"), os("--"), os("--ui=gtk")]).unwrap();
        assert_eq!(p.ui, UiPreference::Qt);
        assert_eq!(p.passthrough, vec![os("--demo"), os("--ui=gtk")]);

        let p2 = parse_args([os("--ui"), os("gnome"), os("--settings")]).unwrap();
        assert_eq!(p2.ui, UiPreference::Gtk);
        assert_eq!(p2.passthrough, vec![os("--settings")]);

        assert!(parse_args([os("--ui=winui")]).is_err());
        assert!(parse_args([os("--ui")]).is_err());
    }

    #[test]
    fn fallback_works_when_only_one_binary_exists() {
        let exe = Path::new("/opt/amirror/bin/amirror");
        let only_gtk = |p: &Path| p == Path::new("/opt/amirror/bin/amirror-gtk");
        let only_qt = |p: &Path| p == Path::new("/opt/amirror/bin/amirror-qt");
        let none = |_p: &Path| false;

        assert_eq!(
            select_executable(UiPreference::Auto, Some("KDE"), None, Some(exe), None, None, only_gtk),
            Some((TargetShell::Gtk, PathBuf::from("/opt/amirror/bin/amirror-gtk")))
        );
        assert_eq!(
            select_executable(UiPreference::Auto, Some("GNOME"), None, Some(exe), None, None, only_qt),
            Some((TargetShell::Qt, PathBuf::from("/opt/amirror/bin/amirror-qt")))
        );
        assert_eq!(
            select_executable(UiPreference::Qt, Some("GNOME"), None, Some(exe), None, None, only_qt),
            Some((TargetShell::Qt, PathBuf::from("/opt/amirror/bin/amirror-qt")))
        );
        assert_eq!(
            select_executable(UiPreference::Auto, Some("KDE"), None, Some(exe), None, None, none),
            None
        );
    }

    #[test]
    fn appdir_prevents_fallback_to_system_path() {
        let appdir = Path::new("/tmp/.mount_amirror");
        let exe = Path::new("/tmp/.mount_amirror/usr/bin/amirror");
        let path_env = OsString::from("/usr/bin");
        let only_system_qt = |p: &Path| p == Path::new("/usr/bin/amirror-qt");
        let bundled_gtk = |p: &Path| {
            p == Path::new("/tmp/.mount_amirror/usr/bin/amirror-gtk")
                || p == Path::new("/usr/bin/amirror-qt")
        };

        assert_eq!(
            select_executable(
                UiPreference::Auto,
                Some("KDE"),
                None,
                Some(exe),
                Some(&path_env),
                Some(appdir),
                only_system_qt,
            ),
            None
        );
        assert_eq!(
            select_executable(
                UiPreference::Auto,
                Some("KDE"),
                None,
                Some(exe),
                Some(&path_env),
                Some(appdir),
                bundled_gtk,
            ),
            Some((
                TargetShell::Gtk,
                PathBuf::from("/tmp/.mount_amirror/usr/bin/amirror-gtk"),
            ))
        );
    }

    #[test]
    fn child_path_prepends_bundled_platform_tools_adb() {
        let bin = Path::new("/opt/amirror/bin/amirror-gtk");
        let existing = OsString::from("/usr/local/bin:/usr/bin");
        let has_adb = |d: &Path| d == Path::new("/opt/amirror/share/amirror/platform-tools");
        let updated = build_child_path_env(bin, Some(&existing), has_adb).expect("updated PATH");
        let parts: Vec<PathBuf> = env::split_paths(&updated).collect();
        assert_eq!(
            parts,
            vec![
                PathBuf::from("/opt/amirror/share/amirror/platform-tools"),
                PathBuf::from("/usr/local/bin"),
                PathBuf::from("/usr/bin"),
            ]
        );
        assert_eq!(
            build_child_path_env(bin, Some(&existing), |_| false),
            None
        );
    }
}

use std::path::{Path, PathBuf};
use std::process::Command;

fn push_unique_dir(dirs: &mut Vec<PathBuf>, candidate: PathBuf) {
    if candidate.is_dir() && !dirs.iter().any(|d| d == &candidate) {
        dirs.push(candidate);
    }
}

fn main() {
    if std::env::var_os("CARGO_FEATURE_AUDIO_OPUS").is_none() {
        return;
    }
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_PATH");
    println!("cargo:rerun-if-env-changed=OPUS_LIB_DIR");

    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let mut dirs: Vec<PathBuf> = Vec::new();
    let mut pkg_config_ok = false;

    if let Ok(explicit) = std::env::var("OPUS_LIB_DIR") {
        push_unique_dir(&mut dirs, PathBuf::from(explicit));
    }

    if let Ok(out) = Command::new("pkg-config")
        .args(["--libs-only-L", "opus"])
        .output()
    {
        if out.status.success() {
            pkg_config_ok = true;
            for token in String::from_utf8_lossy(&out.stdout).split_whitespace() {
                if let Some(dir) = token.strip_prefix("-L") {
                    push_unique_dir(&mut dirs, PathBuf::from(dir));
                }
            }
        }
    }

    for fallback in ["/opt/homebrew/lib", "/usr/local/lib", "/usr/lib"] {
        push_unique_dir(&mut dirs, Path::new(fallback).to_path_buf());
    }

    for dir in &dirs {
        println!("cargo:rustc-link-search=native={}", dir.display());
    }

    if target_os == "macos" {
        if let Some(static_dir) = dirs.iter().find(|d| d.join("libopus.a").is_file()) {
            println!("cargo:rustc-link-search=native={}", static_dir.display());
            println!("cargo:rustc-link-lib=static=opus");
            return;
        }
        if pkg_config_ok {
            println!("cargo:rustc-link-lib=opus");
            return;
        }
        panic!(
            "audio-opus feature enabled on macOS, but libopus.a/pkg-config opus was not found. \
             Install opus (Homebrew) or set OPUS_LIB_DIR, or build with --no-default-features \
             to use audio_codec=raw fallback."
        );
    }

    println!("cargo:rustc-link-lib=opus");
}

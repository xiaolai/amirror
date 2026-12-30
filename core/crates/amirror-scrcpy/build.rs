use std::path::{Path, PathBuf};
use std::process::Command;

fn push_unique_dir(dirs: &mut Vec<PathBuf>, candidate: PathBuf) {
    if candidate.is_dir() && !dirs.iter().any(|d| d == &candidate) {
        dirs.push(candidate);
    }
}

fn static_archive_matches_arch(archive: &Path, cargo_target_arch: &str) -> bool {
    let darwin_arch = match cargo_target_arch {
        "aarch64" => "arm64",
        "x86_64" => "x86_64",
        other => other,
    };
    Command::new("lipo")
        .args(["-verify_arch", darwin_arch])
        .arg(archive)
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false)
}

fn main() {
    if std::env::var_os("CARGO_FEATURE_AUDIO_OPUS").is_none() {
        return;
    }
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_PATH");
    println!("cargo:rerun-if-env-changed=OPUS_LIB_DIR");

    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let mut dirs: Vec<PathBuf> = Vec::new();

    if let Ok(explicit) = std::env::var("OPUS_LIB_DIR") {
        push_unique_dir(&mut dirs, PathBuf::from(explicit));
    }

    if let Ok(out) = Command::new("pkg-config")
        .args(["--libs-only-L", "opus"])
        .output()
    {
        if out.status.success() {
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

    if target_os == "macos" {
        // Emit ONLY the single arch-verified directory containing matching static libopus.a;
        // never emit unverified Homebrew search dirs (prevents accidentally linking libopus.dylib).
        if let Some(static_dir) = dirs.iter().find(|d| {
            let archive = d.join("libopus.a");
            archive.is_file() && static_archive_matches_arch(&archive, &target_arch)
        }) {
            println!("cargo:rustc-link-search=native={}", static_dir.display());
            println!("cargo:rustc-link-lib=static=opus");
            return;
        }
        panic!(
            "audio-opus feature enabled on macOS ({target_arch}), but no matching static libopus.a \
             was found (refusing to link external Homebrew libopus.dylib). Install matching static \
             libopus.a or build with --no-default-features to use audio_codec=raw fallback."
        );
    }

    for dir in &dirs {
        println!("cargo:rustc-link-search=native={}", dir.display());
    }
    println!("cargo:rustc-link-lib=opus");
}

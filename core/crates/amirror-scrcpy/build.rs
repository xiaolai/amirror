use std::process::Command;

fn main() {
    if std::env::var_os("CARGO_FEATURE_AUDIO_OPUS").is_none() {
        return;
    }
    println!("cargo:rerun-if-env-changed=PKG_CONFIG_PATH");
    if let Ok(out) = Command::new("pkg-config")
        .args(["--libs-only-L", "opus"])
        .output()
    {
        if out.status.success() {
            for token in String::from_utf8_lossy(&out.stdout).split_whitespace() {
                if let Some(dir) = token.strip_prefix("-L") {
                    println!("cargo:rustc-link-search=native={dir}");
                }
            }
        }
    }
    println!("cargo:rustc-link-lib=opus");
}

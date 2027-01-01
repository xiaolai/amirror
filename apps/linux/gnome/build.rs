use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR"));
    let repo_root = manifest_dir
        .join("../../..")
        .canonicalize()
        .expect("repo root");

    let core_lib_dir = env::var("AMIRROR_CORE_LIB_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| repo_root.join("target/release"));

    println!("cargo:rerun-if-env-changed=AMIRROR_CORE_LIB_DIR");
    println!("cargo:rerun-if-changed=src/pipewire_hook.c");
    println!("cargo:rerun-if-changed=../shared/ffmpeg_decode.c");
    println!("cargo:rerun-if-changed=../shared/ffmpeg_decode.h");
    println!("cargo:rerun-if-changed={}", core_lib_dir.join("libamirror_core.so").display());

    println!("cargo:rustc-link-search=native={}", core_lib_dir.display());
    println!("cargo:rustc-link-lib=dylib=amirror_core");

    // Allow both installed side-by-side layout ($ORIGIN/../lib, $ORIGIN) and dev target/release.
    println!("cargo:rustc-link-arg=-Wl,-rpath,$ORIGIN:$ORIGIN/../lib:{}", core_lib_dir.display());

    compile_pipewire_hook(&manifest_dir);
    compile_ffmpeg_decode(&manifest_dir);
}

fn compile_c_archive(
    src: &PathBuf,
    obj_name: &str,
    lib_name: &str,
    define_flag: &str,
    pkg_names: &[&str],
    include_dir: Option<&PathBuf>,
) {
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let obj = out_dir.join(obj_name);
    let lib = out_dir.join(format!("lib{lib_name}.a"));

    let mut pkg_args = vec!["--cflags"];
    pkg_args.extend_from_slice(pkg_names);
    let cflags_out = Command::new("pkg-config").args(&pkg_args).output();

    let mut lib_args = vec!["--libs"];
    lib_args.extend_from_slice(pkg_names);
    let libs_out = Command::new("pkg-config").args(&lib_args).output();

    let (have_pkgs, cflags, libs) = match (cflags_out, libs_out) {
        (Ok(cf), Ok(lf)) if cf.status.success() && lf.status.success() => (
            true,
            String::from_utf8_lossy(&cf.stdout).to_string(),
            String::from_utf8_lossy(&lf.stdout).to_string(),
        ),
        _ => (false, String::new(), String::new()),
    };

    let cc = env::var("CC").unwrap_or_else(|_| "cc".to_string());
    let mut cmd = Command::new(cc);
    cmd.args(["-O2", "-fPIC", "-std=gnu17", "-Wall", "-Wextra", "-Werror", "-c"]);
    if let Some(inc) = include_dir {
        cmd.arg(format!("-I{}", inc.display()));
    }
    if have_pkgs {
        cmd.arg(format!("-D{define_flag}=1"));
        for tok in cflags.split_whitespace() {
            cmd.arg(tok);
        }
    } else {
        cmd.arg(format!("-D{define_flag}=0"));
    }
    cmd.arg(src).arg("-o").arg(&obj);

    let status = cmd
        .status()
        .unwrap_or_else(|e| panic!("failed to invoke C compiler for {}: {e}", src.display()));
    assert!(status.success(), "failed to compile {}", src.display());

    let ar = env::var("AR").unwrap_or_else(|_| "ar".to_string());
    let ar_status = Command::new(ar)
        .args(["crs"])
        .arg(&lib)
        .arg(&obj)
        .status()
        .expect("failed to invoke ar");
    assert!(ar_status.success(), "failed to archive {}", lib.display());

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static={lib_name}");

    if have_pkgs {
        for tok in libs.split_whitespace() {
            if let Some(dir) = tok.strip_prefix("-L") {
                println!("cargo:rustc-link-search=native={dir}");
            } else if let Some(name) = tok.strip_prefix("-l") {
                println!("cargo:rustc-link-lib={name}");
            }
        }
    }
}

fn compile_pipewire_hook(manifest_dir: &PathBuf) {
    let src = manifest_dir.join("src/pipewire_hook.c");
    compile_c_archive(
        &src,
        "pipewire_hook.o",
        "amirror_pw_hook",
        "AMIRROR_HAVE_PIPEWIRE",
        &["libpipewire-0.3"],
        None,
    );
}

fn compile_ffmpeg_decode(manifest_dir: &PathBuf) {
    let shared_dir = manifest_dir.join("../shared");
    let src = shared_dir.join("ffmpeg_decode.c");
    compile_c_archive(
        &src,
        "ffmpeg_decode.o",
        "amirror_ff_decode",
        "AMIRROR_HAVE_FFMPEG",
        &["libavcodec >= 60", "libavutil", "libswscale"],
        Some(&shared_dir),
    );
}

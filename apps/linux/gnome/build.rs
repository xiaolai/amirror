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
    println!("cargo:rerun-if-changed={}", core_lib_dir.join("libamirror_core.so").display());

    println!("cargo:rustc-link-search=native={}", core_lib_dir.display());
    println!("cargo:rustc-link-lib=dylib=amirror_core");

    // Allow both installed side-by-side layout ($ORIGIN/../lib, $ORIGIN) and dev target/release.
    println!("cargo:rustc-link-arg=-Wl,-rpath,$ORIGIN:$ORIGIN/../lib:{}", core_lib_dir.display());

    compile_pipewire_hook(&manifest_dir);
}

fn compile_pipewire_hook(manifest_dir: &PathBuf) {
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let src = manifest_dir.join("src/pipewire_hook.c");
    let obj = out_dir.join("pipewire_hook.o");
    let lib = out_dir.join("libamirror_pw_hook.a");

    let cflags_out = Command::new("pkg-config")
        .args(["--cflags", "libpipewire-0.3"])
        .output();
    let libs_out = Command::new("pkg-config")
        .args(["--libs", "libpipewire-0.3"])
        .output();

    let (have_pw, cflags, libs) = match (cflags_out, libs_out) {
        (Ok(cf), Ok(lf)) if cf.status.success() && lf.status.success() => (
            true,
            String::from_utf8_lossy(&cf.stdout).to_string(),
            String::from_utf8_lossy(&lf.stdout).to_string(),
        ),
        _ => (false, String::new(), String::new()),
    };

    let cc = env::var("CC").unwrap_or_else(|_| "cc".to_string());
    let mut cmd = Command::new(cc);
    cmd.args(["-O2", "-fPIC", "-Wall", "-Wextra", "-c"]);
    if have_pw {
        cmd.arg("-DAMIRROR_HAVE_PIPEWIRE=1");
        for tok in cflags.split_whitespace() {
            cmd.arg(tok);
        }
    } else {
        cmd.arg("-DAMIRROR_HAVE_PIPEWIRE=0");
    }
    cmd.arg(&src).arg("-o").arg(&obj);

    let status = cmd.status().expect("failed to invoke C compiler for pipewire_hook.c");
    assert!(status.success(), "failed to compile pipewire_hook.c");

    let ar = env::var("AR").unwrap_or_else(|_| "ar".to_string());
    let ar_status = Command::new(ar)
        .args(["crs"])
        .arg(&lib)
        .arg(&obj)
        .status()
        .expect("failed to invoke ar");
    assert!(ar_status.success(), "failed to archive libamirror_pw_hook.a");

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=amirror_pw_hook");

    if have_pw {
        for tok in libs.split_whitespace() {
            if let Some(dir) = tok.strip_prefix("-L") {
                println!("cargo:rustc-link-search=native={dir}");
            } else if let Some(name) = tok.strip_prefix("-l") {
                println!("cargo:rustc-link-lib={name}");
            }
        }
    }
}

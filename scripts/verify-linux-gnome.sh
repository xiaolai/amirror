#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> [GNOME] Checking dynamic opus, FFmpeg 9 (libavcodec 63), PipeWire & GTK4/Libadwaita"
pkg-config --modversion opus gtk4 libadwaita-1 libpipewire-0.3 libavcodec libavutil libswscale
avcodec_ver="$(pkg-config --modversion libavcodec)"
[[ "${avcodec_ver%%.*}" -ge 63 ]] || {
  echo "FAIL: expected FFmpeg 9 libavcodec >= 63, got $avcodec_ver" >&2
  exit 1
}

echo "==> [GNOME] Running amirror-ffi behavioral tests (wakeup drain, snapshot_slice, audio gain/mute)"
cargo test -p amirror-ffi --lib

echo "==> [GNOME] Building libamirror_core.so (release, dynamic -lopus enabled)"
cargo build --release -p amirror-ffi

core_so="$PWD/target/release/libamirror_core.so"
[[ -f "$core_so" ]] || { echo "Missing $core_so" >&2; exit 1; }
core_syms="$(nm -D --defined-only "$core_so")"
for sym in amirror_set_effect_wakeup amirror_audio_set_gain amirror_audio_set_muted; do
  grep -qE " ${sym}\$" <<<"$core_syms" || { echo "FAIL: missing exported symbol $sym in $core_so" >&2; exit 1; }
done
core_ldd="$(ldd "$core_so")"
grep -q "libopus" <<<"$core_ldd" || {
  echo "FAIL: libamirror_core.so does not link dynamic libopus" >&2
  printf '%s\n' "$core_ldd" >&2
  exit 1
}

echo "==> [GNOME] Building & testing zero-toolkit launcher (amirror)"
cargo test --manifest-path apps/linux/launcher/Cargo.toml
cargo build --release --manifest-path apps/linux/launcher/Cargo.toml
launcher_bin="$PWD/apps/linux/launcher/target/release/amirror"
launcher_ldd="$(ldd "$launcher_bin")"
if grep -qiE "libgtk|libadwaita|libQt|libKF6" <<<"$launcher_ldd"; then
  echo "FAIL: zero-toolkit launcher linked a GUI toolkit!" >&2
  printf '%s\n' "$launcher_ldd" >&2
  exit 1
fi

echo "==> [GNOME] Building & testing amirror-gtk (gtk4-rs + Libadwaita + PipeWire + FFmpeg 9)"
AMIRROR_CORE_LIB_DIR="$PWD/target/release" \
  cargo test --manifest-path apps/linux/gnome/Cargo.toml
AMIRROR_CORE_LIB_DIR="$PWD/target/release" \
  cargo build --release --manifest-path apps/linux/gnome/Cargo.toml

gtk_bin="$PWD/apps/linux/gnome/target/release/amirror-gtk"
gtk_ldd="$(ldd "$gtk_bin")"
grep -q "libamirror_core.so" <<<"$gtk_ldd" || {
  echo "FAIL: amirror-gtk missing libamirror_core.so link" >&2
  printf '%s\n' "$gtk_ldd" >&2
  exit 1
}
grep -q "libpipewire" <<<"$gtk_ldd" || {
  echo "FAIL: amirror-gtk missing libpipewire link" >&2
  printf '%s\n' "$gtk_ldd" >&2
  exit 1
}
grep -qE "libavcodec\.so\.6[3-9]" <<<"$gtk_ldd" || {
  echo "FAIL: amirror-gtk missing FFmpeg 9 libavcodec.so.63+ link" >&2
  printf '%s\n' "$gtk_ldd" >&2
  exit 1
}

shot_dir="${AMIRROR_SCREENSHOT_DIR:-$PWD/apps/linux/gnome/target/screenshots}"
mkdir -p "$shot_dir"
rm -f "$shot_dir"/gnome_*.png
fixture_h264="$PWD/apps/linux/shared/testdata/demo_mirror_360x780.h264"
[[ -f "$fixture_h264" ]] || { echo "FAIL: missing H.264 fixture $fixture_h264" >&2; exit 1; }

if command -v gtk4-broadwayd >/dev/null 2>&1 && command -v chromium >/dev/null 2>&1; then
  echo "==> [GNOME] Capturing multi-state gtk4-broadwayd PNGs into $shot_dir"
  capture_gnome() {
    local out_file="$1"
    local port="$2"
    local vw="$3"
    local vh="$4"
    shift 4
    local disp=":${port}"
    gtk4-broadwayd --port="$port" "$disp" >/tmp/amirror-bw-"$port".log 2>&1 &
    local bw_pid=$!
    sleep 0.6
    GDK_BACKEND=broadway BROADWAY_DISPLAY="$disp" "$gtk_bin" "$@" >/tmp/amirror-gtk-"$port".log 2>&1 &
    local app_pid=$!
    sleep 1.6
    local chr_rc=0
    chromium --headless=new --disable-gpu --no-sandbox --hide-scrollbars \
      --window-size="$((vw + 80)),$((vh + 80))" --virtual-time-budget=2500 \
      --screenshot="$shot_dir/$out_file" "http://127.0.0.1:${port}/" >/tmp/amirror-chr-"$port".log 2>&1 || chr_rc=$?
    kill "$app_pid" "$bw_pid" 2>/dev/null || true
    wait "$app_pid" "$bw_pid" 2>/dev/null || true
    if [[ "$chr_rc" -ne 0 ]] || [[ ! -s "$shot_dir/$out_file" ]]; then
      echo "FAIL: screenshot capture failed for $out_file (chromium exit=$chr_rc)" >&2
      exit 1
    fi
    echo "  OK $out_file ($(wc -c < "$shot_dir/$out_file") bytes)"
  }

  capture_gnome "gnome_empty.png" 8081 1120 720 --color-scheme=light --width=1120 --height=720
  capture_gnome "gnome_light.png" 8082 1120 720 --demo --color-scheme=light --width=1120 --height=720 --select-device=0
  capture_gnome "gnome_dark.png" 8083 1120 720 --demo --color-scheme=dark --width=1120 --height=720 --select-device=0
  capture_gnome "gnome_collapsed.png" 8084 560 760 --demo --color-scheme=dark --width=560 --height=760 --select-device=0
  capture_gnome "gnome_settings_on.png" 8085 1120 740 --demo --settings --all-toggles-on --color-scheme=light --width=1120 --height=740
  capture_gnome "gnome_mirror_h264.png" 8086 1120 740 --demo --demo-h264="$fixture_h264" --color-scheme=dark --width=1120 --height=740 --select-device=0
else
  echo "==> [GNOME] Skipping broadway PNG capture (gtk4-broadwayd or chromium missing)"
fi

echo "==> [GNOME] Static audit (if available)"
if [[ -n "${LEGION13_ROOT:-}" && -f "$LEGION13_ROOT/skills/linux-gnome-ui-ux/scripts/audit_linux_gnome.py" ]]; then
  python3 "$LEGION13_ROOT/skills/linux-gnome-ui-ux/scripts/audit_linux_gnome.py" apps/linux/gnome --strict-tokens
  python3 "$LEGION13_ROOT/skills/linux-gnome-ui-ux/scripts/audit_linux_gnome.py" apps/linux/launcher --strict-tokens
fi

echo "OK verify-linux-gnome.sh (screenshots in $shot_dir)"

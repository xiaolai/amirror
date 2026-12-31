#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> [KDE] Checking dynamic opus, PipeWire, FFmpeg 9 (libavcodec 63), Qt6 & CMake"
pkg-config --modversion opus libpipewire-0.3 libavcodec libavutil libswscale
avcodec_ver="$(pkg-config --modversion libavcodec)"
[[ "${avcodec_ver%%.*}" -ge 63 ]] || {
  echo "FAIL: expected FFmpeg 9 libavcodec >= 63, got $avcodec_ver" >&2
  exit 1
}
cmake --version | head -n 1

echo "==> [KDE] Running amirror-ffi behavioral tests (wakeup drain, snapshot_slice, audio gain/mute)"
cargo test -p amirror-ffi --lib

echo "==> [KDE] Building libamirror_core.so (release, dynamic -lopus enabled)"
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

echo "==> [KDE] Configuring & building amirror-qt with Unix Makefiles (no ninja)"
build_dir="$PWD/apps/linux/kde/build"
cmake -G "Unix Makefiles" \
  -S "$PWD/apps/linux/kde" \
  -B "$build_dir" \
  -DCMAKE_BUILD_TYPE=Release \
  -DAMIRROR_CORE_LIB_DIR="$PWD/target/release"
cmake --build "$build_dir" -j"$(nproc)"

qt_bin="$build_dir/amirror-qt"
[[ -x "$qt_bin" ]] || { echo "Missing $qt_bin" >&2; exit 1; }
qt_ldd="$(ldd "$qt_bin")"
grep -q "libamirror_core.so" <<<"$qt_ldd" || {
  echo "FAIL: amirror-qt missing libamirror_core.so link" >&2
  printf '%s\n' "$qt_ldd" >&2
  exit 1
}
grep -q "libQt6Core.so" <<<"$qt_ldd" || {
  echo "FAIL: amirror-qt is not dynamically linked against LGPL libQt6Core.so" >&2
  printf '%s\n' "$qt_ldd" >&2
  exit 1
}
grep -q "libQt6Widgets.so" <<<"$qt_ldd" || {
  echo "FAIL: amirror-qt missing dynamic libQt6Widgets.so (QApplication required)" >&2
  printf '%s\n' "$qt_ldd" >&2
  exit 1
}
grep -q "libpipewire" <<<"$qt_ldd" || {
  echo "FAIL: amirror-qt missing libpipewire link" >&2
  printf '%s\n' "$qt_ldd" >&2
  exit 1
}
grep -qE "libavcodec\.so\.6[3-9]" <<<"$qt_ldd" || {
  echo "FAIL: amirror-qt missing FFmpeg 9 libavcodec.so.63+ link" >&2
  printf '%s\n' "$qt_ldd" >&2
  exit 1
}

echo "==> [KDE] Running CTest"
QT_QPA_PLATFORM=offscreen ctest --test-dir "$build_dir" --output-on-failure

shot_dir="${AMIRROR_SCREENSHOT_DIR:-$build_dir/screenshots}"
mkdir -p "$shot_dir"
rm -f "$shot_dir"/kde_*.png
fixture_h264="$PWD/apps/linux/shared/testdata/demo_mirror_360x780.h264"
[[ -f "$fixture_h264" ]] || { echo "FAIL: missing H.264 fixture $fixture_h264" >&2; exit 1; }

echo "==> [KDE] Running real GPU QRhi (VideoRhiItem shaders + pipeline + readback) receipt"
rhi_qpa="${AMIRROR_RHI_QPA:-}"
rhi_env=()
if [[ -z "$rhi_qpa" ]]; then
  runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  if [[ -n "${WAYLAND_DISPLAY:-}" && -S "${runtime_dir}/${WAYLAND_DISPLAY}" ]]; then
    rhi_qpa="wayland"
    rhi_env+=("XDG_RUNTIME_DIR=$runtime_dir" "WAYLAND_DISPLAY=$WAYLAND_DISPLAY")
  else
    first_wl="$(find "$runtime_dir" -maxdepth 1 -type s -name 'wayland-*' 2>/dev/null | sort | head -n 1 || true)"
    if [[ -n "$first_wl" ]]; then
      rhi_qpa="wayland"
      rhi_env+=("XDG_RUNTIME_DIR=$runtime_dir" "WAYLAND_DISPLAY=$(basename "$first_wl")")
    elif [[ -n "${DISPLAY:-}" ]]; then
      rhi_qpa="xcb"
    else
      rhi_qpa="offscreen"
    fi
  fi
fi
env "${rhi_env[@]}" QT_FORCE_STDERR_LOGGING=1 QT_QPA_PLATFORM="$rhi_qpa" QT_QPA_PLATFORMTHEME="" \
  "$qt_bin" --verify-rhi-gpu="$fixture_h264" --rhi-readback="$shot_dir/kde_rhi_gpu_readback.png"
[[ -s "$shot_dir/kde_rhi_gpu_readback.png" ]] || {
  echo "FAIL: missing/empty kde_rhi_gpu_readback.png" >&2
  exit 1
}

echo "==> [KDE] Capturing retained multi-state offscreen QML PNGs into $shot_dir"
capture_kde() {
  local out_file="$1"
  shift
  LIBGL_ALWAYS_SOFTWARE=1 QT_QPA_PLATFORM=offscreen QT_QPA_PLATFORMTHEME="" QT_QUICK_CONTROLS_STYLE=org.kde.desktop \
    "$qt_bin" "$@" --screenshot="$shot_dir/$out_file"
  [[ -s "$shot_dir/$out_file" ]] || { echo "FAIL: missing/empty PNG $out_file" >&2; exit 1; }
  echo "  OK $out_file ($(wc -c < "$shot_dir/$out_file") bytes)"
}

capture_kde "kde_empty.png" --color-scheme=light --width=1160 --height=740
capture_kde "kde_light.png" --demo --color-scheme=light --width=1160 --height=740 --select-device=0
capture_kde "kde_dark.png" --demo --color-scheme=dark --width=1160 --height=740 --select-device=0
capture_kde "kde_narrow.png" --demo --color-scheme=dark --width=560 --height=760 --select-device=0
capture_kde "kde_settings_on.png" --demo --page=settings --all-toggles-on --color-scheme=light --width=1160 --height=740
capture_kde "kde_mirror_h264.png" --demo --demo-h264="$fixture_h264" --color-scheme=dark --width=1160 --height=760 --select-device=0

echo "==> [KDE] Static audit (if available)"
if [[ -n "${LEGION13_ROOT:-}" && -f "$LEGION13_ROOT/skills/linux-kde-ui-ux/scripts/audit_linux_kde.py" ]]; then
  python3 "$LEGION13_ROOT/skills/linux-kde-ui-ux/scripts/audit_linux_kde.py" apps/linux/kde --strict-tokens
fi

echo "OK verify-linux-kde.sh (screenshots retained in $shot_dir)"

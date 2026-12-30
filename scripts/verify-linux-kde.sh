#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> [KDE] Checking dynamic opus, PipeWire, Qt6 & CMake"
pkg-config --modversion opus libpipewire-0.3
cmake --version | head -n 1

echo "==> [KDE] Building libamirror_core.so (release, dynamic -lopus enabled)"
cargo build --release -p amirror-ffi

core_so="$PWD/target/release/libamirror_core.so"
[[ -f "$core_so" ]] || { echo "Missing $core_so" >&2; exit 1; }
ldd "$core_so" | grep -q "libopus" || {
  echo "FAIL: libamirror_core.so does not link dynamic libopus" >&2
  ldd "$core_so" >&2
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
ldd "$qt_bin" | grep -q "libamirror_core.so" || {
  echo "FAIL: amirror-qt missing libamirror_core.so link" >&2
  ldd "$qt_bin" >&2
  exit 1
}
ldd "$qt_bin" | grep -q "libQt6Core.so" || {
  echo "FAIL: amirror-qt is not dynamically linked against LGPL libQt6Core.so" >&2
  ldd "$qt_bin" >&2
  exit 1
}
ldd "$qt_bin" | grep -q "libQt6Widgets.so" || {
  echo "FAIL: amirror-qt missing dynamic libQt6Widgets.so (QApplication required)" >&2
  ldd "$qt_bin" >&2
  exit 1
}
ldd "$qt_bin" | grep -q "libpipewire" || {
  echo "FAIL: amirror-qt missing libpipewire link" >&2
  ldd "$qt_bin" >&2
  exit 1
}

echo "==> [KDE] Running CTest"
QT_QPA_PLATFORM=offscreen ctest --test-dir "$build_dir" --output-on-failure

echo "==> [KDE] Offscreen QML screenshot smoke check"
smoke_png="$(mktemp "${TMPDIR:-/tmp}/amirror-kde-smoke.XXXXXX.png")"
trap 'rm -f "$smoke_png"' EXIT
LIBGL_ALWAYS_SOFTWARE=1 QT_QPA_PLATFORM=offscreen QT_QPA_PLATFORMTHEME="" QT_QUICK_CONTROLS_STYLE=org.kde.desktop \
  "$qt_bin" --demo --color-scheme=light --width=1160 --height=740 --select-device=0 --screenshot="$smoke_png"
[[ -s "$smoke_png" ]] || { echo "FAIL: offscreen QML screenshot smoke produced empty/missing PNG" >&2; exit 1; }
echo "OK offscreen QML smoke PNG: $(wc -c < "$smoke_png") bytes"

echo "==> [KDE] Static audit (if available)"
if [[ -n "${LEGION13_ROOT:-}" && -f "$LEGION13_ROOT/skills/linux-kde-ui-ux/scripts/audit_linux_kde.py" ]]; then
  python3 "$LEGION13_ROOT/skills/linux-kde-ui-ux/scripts/audit_linux_kde.py" apps/linux/kde --strict-tokens
fi

echo "OK verify-linux-kde.sh"

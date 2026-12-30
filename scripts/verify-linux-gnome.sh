#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> [GNOME] Checking dynamic opus & GTK4/Libadwaita"
pkg-config --modversion opus gtk4 libadwaita-1 libpipewire-0.3

echo "==> [GNOME] Building libamirror_core.so (release, dynamic -lopus enabled)"
cargo build --release -p amirror-ffi

core_so="$PWD/target/release/libamirror_core.so"
[[ -f "$core_so" ]] || { echo "Missing $core_so" >&2; exit 1; }
ldd "$core_so" | grep -q "libopus" || {
  echo "FAIL: libamirror_core.so does not link dynamic libopus" >&2
  ldd "$core_so" >&2
  exit 1
}

echo "==> [GNOME] Building & testing zero-toolkit launcher (amirror)"
cargo test --manifest-path apps/linux/launcher/Cargo.toml
cargo build --release --manifest-path apps/linux/launcher/Cargo.toml
launcher_bin="$PWD/apps/linux/launcher/target/release/amirror"
if ldd "$launcher_bin" | grep -qiE "libgtk|libadwaita|libQt|libKF6"; then
  echo "FAIL: zero-toolkit launcher linked a GUI toolkit!" >&2
  ldd "$launcher_bin" >&2
  exit 1
fi

echo "==> [GNOME] Building & testing amirror-gtk (gtk4-rs + Libadwaita + PipeWire)"
AMIRROR_CORE_LIB_DIR="$PWD/target/release" \
  cargo test --manifest-path apps/linux/gnome/Cargo.toml
AMIRROR_CORE_LIB_DIR="$PWD/target/release" \
  cargo build --release --manifest-path apps/linux/gnome/Cargo.toml

gtk_bin="$PWD/apps/linux/gnome/target/release/amirror-gtk"
ldd "$gtk_bin" | grep -q "libamirror_core.so" || {
  echo "FAIL: amirror-gtk missing libamirror_core.so link" >&2
  ldd "$gtk_bin" >&2
  exit 1
}
ldd "$gtk_bin" | grep -q "libpipewire" || {
  echo "FAIL: amirror-gtk missing libpipewire link" >&2
  ldd "$gtk_bin" >&2
  exit 1
}

echo "==> [GNOME] Static audit (if available)"
if [[ -n "${LEGION13_ROOT:-}" && -f "$LEGION13_ROOT/skills/linux-gnome-ui-ux/scripts/audit_linux_gnome.py" ]]; then
  python3 "$LEGION13_ROOT/skills/linux-gnome-ui-ux/scripts/audit_linux_gnome.py" apps/linux/gnome --strict-tokens
  python3 "$LEGION13_ROOT/skills/linux-gnome-ui-ux/scripts/audit_linux_gnome.py" apps/linux/launcher --strict-tokens
fi

echo "OK verify-linux-gnome.sh"

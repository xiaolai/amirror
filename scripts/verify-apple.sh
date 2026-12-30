#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "==> Building libamirror_core.dylib (release)"
cargo build --release -p amirror-ffi

dylib="$PWD/target/release/libamirror_core.dylib"
[[ -f "$dylib" ]] || { echo "Missing $dylib" >&2; exit 1; }

echo "==> Verifying exported C-ABI symbols"
syms="$(nm -gU "$dylib")"
for sym in \
  _spina_kernel_abi_version _spina_kernel_open _spina_kernel_dispatch \
  _spina_kernel_snapshot _spina_kernel_poll_effects _spina_kernel_close _spina_buf_free \
  _amirror_media_abi_version _amirror_audio_read _amirror_set_video_callback \
  _amirror_set_status_callback _amirror_send_input _amirror_session_start \
  _amirror_session_stop _amirror_session_set_screen_power \
  _amirror_session_start_recording _amirror_session_stop_recording \
  _amirror_session_set_clipboard _amirror_session_get_clipboard \
  _amirror_session_inject_text; do
  grep -q " ${sym}\$" <<<"$syms" || { echo "Missing exported symbol: $sym" >&2; exit 1; }
done

echo "==> Running SwiftPM test & release build (apps/apple)"
AMIRROR_CORE_LIB="$dylib" swift test --package-path apps/apple
swift build -c release --package-path apps/apple

if [[ -n "${LEGION13_ROOT:-}" && -f "$LEGION13_ROOT/skills/apple-ui-ux/scripts/audit_apple.py" ]]; then
  echo "==> Running audit_apple.py --strict-tokens"
  python3 "$LEGION13_ROOT/skills/apple-ui-ux/scripts/audit_apple.py" apps/apple/Sources --strict-tokens
fi
echo "OK verify-apple.sh"

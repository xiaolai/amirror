#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

opus_flags=()
if [[ -n "${OPUS_LIB_DIR:-}" && -d "${OPUS_LIB_DIR}" ]] \
  || (command -v pkg-config >/dev/null 2>&1 && pkg-config --exists opus) \
  || [[ -f /opt/homebrew/lib/libopus.a ]] \
  || [[ -f /usr/local/lib/libopus.a ]]; then
  echo "==> libopus detected: building with audio-opus enabled (static libopus.a on macOS)"
else
  if [[ "${AMIRROR_REQUIRE_OPUS:-0}" == "1" ]]; then
    echo "AMIRROR_REQUIRE_OPUS=1 but libopus was not found" >&2
    exit 1
  fi
  echo "==> WARNING: libopus not found on this host; building with --no-default-features (audio_codec=raw fallback)"
  opus_flags=(--no-default-features)
fi

echo "==> Building libamirror_core.dylib (release)"
cargo build --release -p amirror-ffi "${opus_flags[@]}"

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
  _amirror_session_inject_text _amirror_session_keyboard_mode \
  _amirror_session_notify_frame_decoded; do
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

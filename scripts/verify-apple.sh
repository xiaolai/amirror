#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

host_arch="$(uname -m)"
has_static_opus() {
  local want="$1"
  local d
  for d in ${OPUS_LIB_DIR:+"$OPUS_LIB_DIR"} /opt/homebrew/lib /usr/local/lib; do
    if [[ -f "$d/libopus.a" ]] && lipo -verify_arch "$want" "$d/libopus.a" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

opus_flags=()
if [[ "$(uname -s)" == "Darwin" ]]; then
  if has_static_opus "$host_arch"; then
    echo "==> Static libopus.a verified for $host_arch: building with audio-opus enabled"
  else
    if [[ "${AMIRROR_REQUIRE_OPUS:-0}" == "1" ]]; then
      echo "AMIRROR_REQUIRE_OPUS=1 but no matching static libopus.a found for $host_arch" >&2
      exit 1
    fi
    echo "==> WARNING: no static libopus.a for $host_arch; building with --no-default-features (audio_codec=raw fallback)"
    opus_flags=(--no-default-features)
  fi
elif command -v pkg-config >/dev/null 2>&1 && pkg-config --exists opus; then
  echo "==> Dynamic pkg-config opus detected: building with audio-opus enabled"
else
  opus_flags=(--no-default-features)
fi

echo "==> Building libamirror_core.dylib (release)"
cargo build --release -p amirror-ffi ${opus_flags[@]+"${opus_flags[@]}"}

dylib="$PWD/target/release/libamirror_core.dylib"
[[ -f "$dylib" ]] || { echo "Missing $dylib" >&2; exit 1; }

if [[ "$(uname -s)" == "Darwin" ]]; then
  if otool -L "$dylib" | grep -qi "libopus"; then
    echo "FAIL: libamirror_core.dylib links an external dynamic libopus!" >&2
    otool -L "$dylib" >&2
    exit 1
  fi
fi

echo "==> Verifying exported C-ABI symbols"
syms="$(nm -gU "$dylib")"
for sym in \
  _spina_kernel_abi_version _spina_kernel_open _spina_kernel_dispatch \
  _spina_kernel_snapshot _spina_kernel_poll_effects _spina_kernel_close _spina_buf_free \
  _amirror_media_abi_version _amirror_audio_read _amirror_set_video_callback \
  _amirror_set_status_callback _amirror_send_input _amirror_session_start \
  _amirror_session_stop _amirror_session_set_screen_power \
  _amirror_session_start_recording _amirror_session_stop_recording \
  _amirror_session_set_clipboard _amirror_session_set_clipboard_privacy \
  _amirror_session_get_clipboard \
  _amirror_session_inject_text _amirror_session_keyboard_mode \
  _amirror_session_notify_frame_decoded _amirror_session_alloc \
  _amirror_session_release _amirror_parse_active_display; do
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

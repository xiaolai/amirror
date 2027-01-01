#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-$PWD/dist}"
notary_args=()
if [[ -n "${ADB_MIRROR_NOTARY_PROFILE:-}" ]]; then
  notary_args=(--keychain-profile "$ADB_MIRROR_NOTARY_PROFILE")
elif [[ -n "${ADB_MIRROR_NOTARY_KEY_FILE:-}" ]]; then
  notary_args=(--key "$ADB_MIRROR_NOTARY_KEY_FILE" --key-id "${ADB_MIRROR_NOTARY_KEY_ID:?Missing key identifier}" --issuer "${ADB_MIRROR_NOTARY_ISSUER:?Missing issuer}")
fi
if [[ ${#notary_args[@]} -gt 0 && -z "${ADB_MIRROR_SIGN_IDENTITY:-}" ]]; then
  echo "Set a Developer ID Application identity for notarization." >&2
  exit 2
fi

SIGN_GUARD_MSG="ERROR: aMirror must be signed with 'Developer ID Application: XIAOLAI LI (G5AR6VCNMA)' (not PANDO K.K./HANDO K.K./Y53RSUA3SM). Set AMIRROR_ALLOW_NON_XIAOLAI_SIGNING=1 only to override intentionally."
is_disallowed_signing_name() {
  local upper
  upper="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
  [[ "${upper}" == *"PANDO K.K."* || "${upper}" == *"HANDO K.K."* || "${upper}" == *"Y53RSUA3SM"* ]]
}
assert_allowed_bundle_authority() {
  local target="$1"
  local authorities
  if [[ -n "${ADB_MIRROR_SIGN_IDENTITY:-}" && "${ADB_MIRROR_SIGN_IDENTITY}" != "-" && "${AMIRROR_ALLOW_NON_XIAOLAI_SIGNING:-0}" != "1" ]]; then
    authorities="$(codesign -dvv "${target}" 2>&1 | grep -E '^(Authority|TeamIdentifier)=' || true)"
    if is_disallowed_signing_name "${authorities}"; then
      echo "${SIGN_GUARD_MSG}" >&2
      exit 1
    fi
  fi
}

if [[ -n "${ADB_MIRROR_SIGN_IDENTITY:-}" && "${ADB_MIRROR_SIGN_IDENTITY}" != "-" && "${AMIRROR_ALLOW_NON_XIAOLAI_SIGNING:-0}" != "1" ]]; then
  if is_disallowed_signing_name "${ADB_MIRROR_SIGN_IDENTITY}"; then
    echo "${SIGN_GUARD_MSG}" >&2
    exit 1
  fi
  if command -v security >/dev/null 2>&1; then
    SIGN_ID_UPPER="$(printf '%s' "${ADB_MIRROR_SIGN_IDENTITY}" | tr '[:lower:]' '[:upper:]')"
    while IFS= read -r identity_line; do
      identity_hash="$(printf '%s' "${identity_line}" | awk '{print toupper($2)}')"
      identity_name="$(printf '%s' "${identity_line}" | sed -n 's/.*"\(.*\)".*/\1/p')"
      [[ -n "${identity_name}" ]] || continue
      identity_name_upper="$(printf '%s' "${identity_name}" | tr '[:lower:]' '[:upper:]')"
      if [[ "${SIGN_ID_UPPER}" == "${identity_hash}" || "${identity_name_upper}" == *"${SIGN_ID_UPPER}"* ]]; then
        if is_disallowed_signing_name "${identity_name}"; then
          echo "${SIGN_GUARD_MSG}" >&2
          exit 1
        fi
      fi
    done < <(security find-identity -v -p codesigning 2>/dev/null || true)
  fi
fi

mkdir -p "$out"
out="$(cd "$out" && pwd)"
stage="$(mktemp -d "$out/.mirror-build.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT

bundle="$stage/aMirror.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$bundle/Contents/Frameworks"
resources="apps/apple/Resources"
cp "$resources/Info.plist" "$bundle/Contents/"

# Build universal libamirror_core.dylib (cabi-bytes v1 + amirror_media v1)
# On macOS, strictly require matching static libopus.a per arch via lipo (never link Homebrew dylib).
has_static_opus() {
  local want="$1"
  local d
  local candidates=()
  [[ -n "${OPUS_LIB_DIR:-}" ]] && candidates+=("$OPUS_LIB_DIR")
  [[ "$want" == "x86_64" && -n "${HOME:-}" ]] && candidates+=("$HOME/.local/opus-x86_64/lib")
  candidates+=(/opt/homebrew/lib /usr/local/lib)
  for d in "${candidates[@]}"; do
    if [[ -f "$d/libopus.a" ]] && lipo -verify_arch "$want" "$d/libopus.a" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

audio_opus_enabled=0
arm_opus_flags=()
if has_static_opus arm64; then
  echo "==> arm64: static libopus.a verified (audio-opus ON)"
  audio_opus_enabled=1
elif [[ "${AMIRROR_REQUIRE_OPUS:-0}" == "1" ]]; then
  echo "AMIRROR_REQUIRE_OPUS=1 but no static libopus.a for arm64" >&2
  exit 1
else
  echo "==> WARNING: arm64 has no static libopus.a; using audio_codec=raw fallback"
  arm_opus_flags=(--no-default-features)
fi

x86_opus_flags=()
if has_static_opus x86_64; then
  echo "==> x86_64: static libopus.a verified (audio-opus ON)"
  audio_opus_enabled=1
elif [[ "${AMIRROR_REQUIRE_OPUS:-0}" == "1" ]]; then
  echo "AMIRROR_REQUIRE_OPUS=1 but no static libopus.a for x86_64" >&2
  exit 1
else
  echo "==> WARNING: x86_64 has no static libopus.a; using audio_codec=raw fallback"
  x86_opus_flags=(--no-default-features)
fi

cargo build --release --target aarch64-apple-darwin -p amirror-ffi ${arm_opus_flags[@]+"${arm_opus_flags[@]}"}
cargo build --release --target x86_64-apple-darwin -p amirror-ffi ${x86_opus_flags[@]+"${x86_opus_flags[@]}"}
xcrun lipo -create \
  target/aarch64-apple-darwin/release/libamirror_core.dylib \
  target/x86_64-apple-darwin/release/libamirror_core.dylib \
  -output "$bundle/Contents/Frameworks/libamirror_core.dylib"
install_name_tool -id @rpath/libamirror_core.dylib "$bundle/Contents/Frameworks/libamirror_core.dylib"

# Build universal SwiftPM AmirrorMac binary stamped with the current macOS SDK
# so macOS 26+ enables Liquid Glass chrome and avoids legacy sdk 14.0 compat traps.
deployment_target="14.0"
sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
sdk_major="${sdk_version%%.*}"
if [[ -z "$sdk_major" || ! "$sdk_major" =~ ^[0-9]+$ || "$sdk_major" -lt 26 ]]; then
  echo "FAIL: macOS SDK version '$sdk_version' must be >= 26.0 for Liquid Glass compatibility" >&2
  exit 1
fi
platform_linker_flags=(-Xlinker -platform_version -Xlinker macos -Xlinker "$deployment_target" -Xlinker "$sdk_version")

assert_macos_build_version() {
  local bin="$1"
  local arch="$2"
  local out
  out="$(xcrun vtool -arch "$arch" -show-build "$bin")"
  awk -v minimum="$deployment_target" -v sdk="$sdk_version" -v arch="$arch" '
    $1 == "minos" && $2 == minimum { minimum_matches = 1 }
    $1 == "sdk" && $2 == sdk { sdk_matches = 1 }
    END {
      if (!(minimum_matches && sdk_matches)) {
        printf("FAIL: %s slice expected minos %s and sdk %s\n", arch, minimum, sdk) > "/dev/stderr"
        exit 1
      }
    }
  ' <<<"$out" || { echo "$out" >&2; exit 1; }
}

swift build -c release --arch arm64 --arch x86_64 "${platform_linker_flags[@]}" --package-path apps/apple
bin_dir="$(swift build -c release --arch arm64 --arch x86_64 "${platform_linker_flags[@]}" --show-bin-path --package-path apps/apple)"
cp "$bin_dir/AmirrorMac" "$bundle/Contents/MacOS/amirror"
if [[ -d "$bin_dir/AmirrorMac_SpinaGenerated.bundle" ]]; then
  cp -R "$bin_dir/AmirrorMac_SpinaGenerated.bundle" "$bundle/Contents/Resources/AmirrorMac_SpinaGenerated.bundle"
fi
install_name_tool -add_rpath @executable_path/../Frameworks "$bundle/Contents/MacOS/amirror" 2>/dev/null || true
assert_macos_build_version "$bundle/Contents/MacOS/amirror" arm64
assert_macos_build_version "$bundle/Contents/MacOS/amirror" x86_64

# Bundle verified adb + scrcpy-server v5.0.1 (no scrcpy-hosted, no SDL3/dav1d/FFmpeg)
if [[ "$audio_opus_enabled" == "1" ]]; then
  AMIRROR_REQUIRE_OPUS_COPYING=1 packaging/third-party/package.sh "$bundle" "$stage/tools"
else
  packaging/third-party/package.sh "$bundle" "$stage/tools"
fi

# Sparkle 2.10.1 embedding: invoke via `bash` (works even when script is 0644).
sparkle_fw=""
if [[ -d "${SPARKLE_FRAMEWORK_PATH:-}" ]]; then
  sparkle_fw="$SPARKLE_FRAMEWORK_PATH"
elif [[ -f packaging/sparkle-distribution.sh ]]; then
  if sparkle_dir="$(bash packaging/sparkle-distribution.sh)"; then
    if [[ -d "$sparkle_dir/Sparkle.framework" ]]; then
      sparkle_fw="$sparkle_dir/Sparkle.framework"
    fi
  else
    echo "==> WARNING: packaging/sparkle-distribution.sh failed; continuing without Sparkle" >&2
  fi
fi
require_sparkle="${AMIRROR_REQUIRE_SPARKLE:-0}"
if [[ -n "${ADB_MIRROR_SIGN_IDENTITY:-}" || ${#notary_args[@]} -gt 0 ]]; then
  require_sparkle=1
fi
if [[ -n "$sparkle_fw" && -f "$sparkle_fw/Sparkle" ]]; then
  echo "==> Embedding Sparkle.framework from $sparkle_fw"
  ditto "$sparkle_fw" "$bundle/Contents/Frameworks/Sparkle.framework"
  mkdir -p "$bundle/Contents/Resources/ThirdPartyNotices"
  sparkle_license="$(dirname "$sparkle_fw")/LICENSE"
  if [[ -f "$sparkle_license" ]]; then
    cp "$sparkle_license" "$bundle/Contents/Resources/ThirdPartyNotices/Sparkle-LICENSE.txt"
  elif [[ -f "packaging/third-party/Sparkle-LICENSE.txt" ]]; then
    cp "packaging/third-party/Sparkle-LICENSE.txt" "$bundle/Contents/Resources/ThirdPartyNotices/Sparkle-LICENSE.txt"
  fi
elif [[ "$require_sparkle" == "1" ]]; then
  echo "FAIL: Sparkle.framework required for signed/notarized release (or AMIRROR_REQUIRE_SPARKLE=1)" >&2
  exit 1
else
  echo "==> WARNING: Sparkle.framework not present; skipping embed/sign"
fi

# Optional Android helper APK bundle
if [[ -f android/build-helpers.sh ]]; then
  android/build-helpers.sh "$bundle/Contents/Resources" "$stage/amirror.apk"
fi

# Compile Icon Composer .icon bundle
xcrun actool "$PWD/$resources/AppIcon.icon" --compile "$bundle/Contents/Resources" \
  --platform macosx --minimum-deployment-target 14.0 --target-device mac \
  --app-icon AppIcon --output-partial-info-plist "$stage/icon.plist" --output-format human-readable-text

# Bundle monochrome menu bar template icon (@1x/@2x/@3x) and dynamic Dock icon overlays
cp "$resources"/MenuBarIconTemplate*.png "$bundle/Contents/Resources/"
cp -R "$resources/DynamicIcon" "$bundle/Contents/Resources/DynamicIcon"

sign_args=(--force --sign -)
if [[ -n "${ADB_MIRROR_SIGN_IDENTITY:-}" ]]; then
  sign_args=(--force --sign "$ADB_MIRROR_SIGN_IDENTITY" --options runtime --timestamp)
fi

codesign --verify --strict "$bundle/Contents/Helpers/adb"
codesign "${sign_args[@]}" "$bundle/Contents/Frameworks/libamirror_core.dylib"
if [[ -d "$bundle/Contents/Frameworks/Sparkle.framework" ]]; then
  for inner in \
    "$bundle/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc" \
    "$bundle/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc" \
    "$bundle/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate" \
    "$bundle/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app"; do
    if [[ -e "$inner" ]]; then
      codesign "${sign_args[@]}" "$inner"
    fi
  done
  codesign "${sign_args[@]}" "$bundle/Contents/Frameworks/Sparkle.framework"
fi
codesign "${sign_args[@]}" "$bundle"
codesign --verify --deep --strict --all-architectures "$bundle"
assert_allowed_bundle_authority "$bundle"

ditto -c -k --sequesterRsrc --keepParent "$bundle" "$stage/amirror.zip"
if [[ ${#notary_args[@]} -gt 0 ]]; then
  xcrun notarytool submit "$stage/amirror.zip" ${notary_args[@]+"${notary_args[@]}"} --wait --output-format json > "$out/notary.json"
  [[ "$(plutil -extract status raw "$out/notary.json")" == Accepted ]] || { echo "Notarization failed." >&2; exit 1; }
  xcrun stapler staple "$bundle"
  xcrun stapler validate "$bundle"
  spctl --assess --type execute "$bundle"
  ditto -c -k --sequesterRsrc --keepParent "$bundle" "$stage/notarized.zip"
  mv -f "$stage/notarized.zip" "$stage/amirror.zip"
fi

if [[ -e "$out/aMirror.app" ]]; then
  mv "$out/aMirror.app" "$stage/previous.app"
fi
mv "$bundle" "$out/aMirror.app"
mv -f "$stage/amirror.zip" "$out/amirror.zip"
[[ -f "$stage/amirror.apk" ]] && mv -f "$stage/amirror.apk" "$out/amirror.apk"
(
  cd "$out"
  sums_tmp="$stage/SHA256SUMS.txt"
  : > "$sums_tmp"
  for name in amirror.zip amirror.apk; do
    if [[ -f "$name" ]]; then
      shasum -a 256 "$name" >> "$sums_tmp"
    fi
  done
  mv -f "$sums_tmp" "$out/SHA256SUMS.txt"
)
echo "Packaged $out/aMirror.app (+ $out/SHA256SUMS.txt)"

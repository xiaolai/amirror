#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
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
mkdir -p "$out"
out="$(cd "$out" && pwd)"
stage="$(mktemp -d "$out/.mirror-build.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
bundle="$stage/amirror.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources" "$bundle/Contents/Frameworks"
resources=macos/Resources
shared=macos/Shared
sparkle="$(bash packaging/sparkle-distribution.sh)"
framework="$bundle/Contents/Frameworks/Sparkle.framework"
ditto "$sparkle/Sparkle.framework" "$framework"
cp "$resources/Info.plist" "$bundle/Contents/"
cp "$resources/send-text.pl" "$bundle/Contents/Resources/"
# Build universal libamirror_core.dylib (cabi-bytes v1 + amirror_media v1)
cargo build --release --target aarch64-apple-darwin -p amirror-ffi
cargo build --release --target x86_64-apple-darwin -p amirror-ffi
xcrun lipo -create \
  target/aarch64-apple-darwin/release/libamirror_core.dylib \
  target/x86_64-apple-darwin/release/libamirror_core.dylib \
  -output "$bundle/Contents/Frameworks/libamirror_core.dylib"
install_name_tool -id @rpath/libamirror_core.dylib "$bundle/Contents/Frameworks/libamirror_core.dylib"
for arch in arm64 x86_64; do
  target="$arch-apple-macos14.0"
  xcrun swiftc -swift-version 6 -O -parse-as-library -target "$target" \
    -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    macos/Host/*/*.swift "$shared"/*.swift -o "$stage/amirror-$arch"
done
xcrun lipo -create "$stage/amirror-arm64" "$stage/amirror-x86_64" -output "$bundle/Contents/MacOS/amirror"
packaging/third-party/package.sh "$bundle" "$stage/tools"
cp "$sparkle/LICENSE" "$bundle/Contents/Resources/ThirdPartyNotices/Sparkle-LICENSE.txt"
android/build-helpers.sh "$bundle/Contents/Resources" "$stage/amirror-helper.apk"
xcrun actool "$PWD/$resources/AppIcon.icon" --compile "$bundle/Contents/Resources" \
  --platform macosx --minimum-deployment-target 14.0 --target-device mac \
  --app-icon AppIcon --output-partial-info-plist "$stage/icon.plist" --output-format human-readable-text
sign_args=(--force --sign -)
if [[ -n "${ADB_MIRROR_SIGN_IDENTITY:-}" ]]; then
  sign_args=(--force --sign "$ADB_MIRROR_SIGN_IDENTITY" --options runtime --timestamp)
fi
# Keep the Google Developer ID signature already present on the upstream adb binary.
codesign --verify --strict "$bundle/Contents/Helpers/adb"
codesign "${sign_args[@]}" "$bundle/Contents/Helpers/scrcpy-hosted"
codesign "${sign_args[@]}" "$bundle/Contents/Helpers/scrcpy"
codesign "${sign_args[@]}" "$bundle/Contents/Frameworks/libamirror_core.dylib"

# Sign the actual files in the versioned framework, from the inside out.
sparkle_version="$framework/Versions/Current"
for binary in Sparkle Autoupdate Updater.app/Contents/MacOS/Updater \
  XPCServices/Installer.xpc/Contents/MacOS/Installer \
  XPCServices/Downloader.xpc/Contents/MacOS/Downloader; do
  xcrun lipo "$sparkle_version/$binary" -verify_arch arm64
  xcrun lipo "$sparkle_version/$binary" -verify_arch x86_64
done
codesign "${sign_args[@]}" --preserve-metadata=entitlements \
  "$sparkle_version/XPCServices/Downloader.xpc"
for component in XPCServices/Installer.xpc Autoupdate Updater.app; do
  codesign "${sign_args[@]}" "$sparkle_version/$component"
done
codesign "${sign_args[@]}" "$framework"
codesign --verify --deep --strict --all-architectures "$framework"
codesign "${sign_args[@]}" "$bundle"
codesign --verify --deep --strict --all-architectures "$bundle"
ditto -c -k --sequesterRsrc --keepParent "$bundle" "$stage/amirror.zip"
if [[ ${#notary_args[@]} -gt 0 ]]; then
  xcrun notarytool submit "$stage/amirror.zip" "${notary_args[@]}" --wait --output-format json > "$out/notary.json"
  [[ "$(plutil -extract status raw "$out/notary.json")" == Accepted ]] || { echo "Apple did not accept the notarization submission." >&2; exit 1; }
  xcrun stapler staple "$bundle"
  xcrun stapler validate "$bundle"
  spctl --assess --type execute "$bundle"
  ditto -c -k --sequesterRsrc --keepParent "$bundle" "$stage/notarized.zip"
  mv -f "$stage/notarized.zip" "$stage/amirror.zip"
fi
if [[ -e "$out/amirror.app" ]]; then
  mv "$out/amirror.app" "$stage/previous.app"
fi
mv "$bundle" "$out/amirror.app"
mv -f "$stage/amirror.zip" "$out/amirror.zip"
mv -f "$stage/amirror-helper.apk" "$out/amirror-helper.apk"

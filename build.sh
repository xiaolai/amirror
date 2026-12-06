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
focus=macos/Host/Mirroring/WindowFocus
chrome=macos/ViewerChrome
shared=macos/Shared
sparkle="$(bash packaging/sparkle-distribution.sh)"
framework="$bundle/Contents/Frameworks/Sparkle.framework"
ditto "$sparkle/Sparkle.framework" "$framework"
cp "$resources/Info.plist" "$bundle/Contents/"
cp "$resources/send-text.pl" "$bundle/Contents/Resources/"
for arch in arm64 x86_64; do
  target="$arch-apple-macos14.0"
  xcrun clang -target "$target" -O2 -c "$focus.c" -o "$stage/WindowFocus-$arch.o"
  xcrun clang -target "$target" -O2 -c "$chrome/Bootstrap.c" -o "$stage/ChromeBootstrap-$arch.o"
  xcrun swiftc -swift-version 6 -O -emit-library -target "$target" \
    -Xlinker -install_name -Xlinker @rpath/libMirrorChrome.dylib \
    "$chrome"/*.swift "$shared"/*.swift "$stage/ChromeBootstrap-$arch.o" -o "$stage/MirrorChrome-$arch.dylib"
  xcrun swiftc -import-objc-header "$focus.h" "$stage/WindowFocus-$arch.o" \
    -framework ApplicationServices -swift-version 6 -O -parse-as-library -target "$target" \
    -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    macos/Host/*/*.swift "$shared"/*.swift -o "$stage/amirror-$arch"
done
xcrun lipo -create "$stage/amirror-arm64" "$stage/amirror-x86_64" -output "$bundle/Contents/MacOS/amirror"
xcrun lipo -create "$stage/MirrorChrome-arm64.dylib" "$stage/MirrorChrome-x86_64.dylib" -output "$bundle/Contents/Frameworks/libMirrorChrome.dylib"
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
codesign "${sign_args[@]}" "$bundle/Contents/Frameworks/libMirrorChrome.dylib"
codesign "${sign_args[@]}" "$bundle/Contents/Helpers/scrcpy-hosted"
codesign "${sign_args[@]}" --entitlements "$resources/Viewer.entitlements" "$bundle/Contents/Helpers/scrcpy"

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

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
bundle=${1:?Pass an absolute .app path}
work=${2:?Pass an absolute temporary work directory}
cache=${ADB_MIRROR_CACHE:-"$HOME/Library/Caches/local.adbmirror.mac/build"}
manifest="$PWD/assets.tsv"
mkdir -p "$cache" "$work"
cache="$(cd "$cache" && pwd)"

verify() {
    [[ "$(shasum -a 256 "$1" | awk '{print $1}')" == "$2" ]]
}

while read -r name checksum url; do
    if [[ ! -f "$cache/$name" ]] || ! verify "$cache/$name" "$checksum"; then
        curl --fail --location --silent --show-error --retry 2 "$url" -o "$work/$name"
        verify "$work/$name" "$checksum" || { echo "Checksum failure: $name" >&2; exit 1; }
        mv -f "$work/$name" "$cache/$name"
    fi
done < "$manifest"

for arch in aarch64 x86_64; do
    tar xzf "$cache/scrcpy-macos-$arch-v5.0.1.tar.gz" -C "$work"
done
intel="$work/scrcpy-macos-x86_64-v5.0.1"
arm="$work/scrcpy-macos-aarch64-v5.0.1"
helpers="$bundle/Contents/Helpers"
resources="$bundle/Contents/Resources"
notices="$resources/ThirdPartyNotices"
mkdir -p "$helpers" "$resources/scrcpy" "$notices/Sources"
cmp "$arm/adb" "$intel/adb"
cmp "$arm/scrcpy-server" "$intel/scrcpy-server"
xcrun lipo -create "$arm/scrcpy" "$intel/scrcpy" -output "$helpers/scrcpy"
# Build the full-device client against the same verified sources as the
# upstream tools. The cache key includes the patch and compiler inputs so a
# regular app rebuild does not recompile the native dependencies.
hosted_key="$({
    shasum -a 256 assets.tsv build-hosted-scrcpy.sh hosted-scrcpy.patch hosted_viewer.{c,h}
    xcrun clang --version
    xcrun --sdk macosx --show-sdk-version
} | shasum -a 256 | awk '{print $1}')"
hosted_client="$cache/scrcpy-hosted-$hosted_key"
if ! xcrun lipo "$hosted_client" -verify_arch arm64 2>/dev/null ||
   ! xcrun lipo "$hosted_client" -verify_arch x86_64 2>/dev/null; then
    bash build-hosted-scrcpy.sh "$cache" "$work/hosted" "$work/scrcpy-hosted"
    cp "$work/scrcpy-hosted" "$hosted_client.tmp-$$"
    mv -f "$hosted_client.tmp-$$" "$hosted_client"
fi
cp "$hosted_client" "$helpers/scrcpy-hosted"
cp "$arm/adb" "$helpers/adb"
cp "$arm"/{scrcpy-server,scrcpy.png,disconnected.png} "$resources/scrcpy/"
cp "$arm/LICENSE" "$notices/scrcpy-LICENSE.txt"
cp NOTICE.txt "$manifest" "$notices/"
unzip -p "$cache/platform-tools_r37.0.1-darwin.zip" platform-tools/NOTICE.txt > "$notices/ADB-NOTICE.txt"
tar -xOf "$cache/ffmpeg-9.0.2.tar.xz" ffmpeg-9.0.2/COPYING.LGPLv2.1 > "$notices/FFmpeg-LICENSE.txt"
tar -xOf "$cache/libusb-1.0.30.tar.gz" libusb-1.0.30/COPYING > "$notices/libusb-LICENSE.txt"
tar -xOf "$cache/SDL-3.4.18.tar.gz" SDL-release-3.4.18/LICENSE.txt > "$notices/SDL-LICENSE.txt"
tar -xOf "$cache/dav1d-1.5.4.tar.xz" dav1d-1.5.4/COPYING > "$notices/dav1d-LICENSE.txt"
cp "$cache"/{scrcpy-5.0.1.tar.gz,libusb-1.0.30.tar.gz,SDL-3.4.18.tar.gz,dav1d-1.5.4.tar.xz,ffmpeg-9.0.2.tar.xz} "$notices/Sources/"
cp hosted-scrcpy.patch hosted_viewer.{c,h} build-hosted-scrcpy.sh "$notices/Sources/"

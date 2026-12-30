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

helpers="$bundle/Contents/Helpers"
resources="$bundle/Contents/Resources"
notices="$resources/ThirdPartyNotices"
mkdir -p "$helpers" "$resources/scrcpy" "$notices"

unzip -o -j "$cache/platform-tools_r37.0.1-darwin.zip" platform-tools/adb -d "$helpers" >/dev/null
chmod 0755 "$helpers/adb"
unzip -p "$cache/platform-tools_r37.0.1-darwin.zip" platform-tools/NOTICE.txt > "$notices/ADB-NOTICE.txt"

cp "$cache/scrcpy-server-v5.0.1" "$resources/scrcpy/scrcpy-server"
chmod 0644 "$resources/scrcpy/scrcpy-server"
cp NOTICE.txt "$manifest" "$notices/"

# Include BSD-3 libopus COPYING notice whenever static libopus is available/linked on this host.
for opus_copying in \
    "${OPUS_COPYING_PATH:-}" \
    /opt/homebrew/opt/opus/share/doc/opus/COPYING \
    /usr/local/opt/opus/share/doc/opus/COPYING \
    "$(command -v pkg-config >/dev/null 2>&1 && pkg-config --exists opus && echo "$(pkg-config --variable=prefix opus)/share/doc/opus/COPYING" || true)"; do
    if [[ -n "$opus_copying" && -f "$opus_copying" ]]; then
        cp "$opus_copying" "$notices/opus-COPYING.txt"
        break
    fi
done

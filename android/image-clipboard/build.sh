#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:?Usage: build.sh <output.apk> [apksigner signing flags]}"
shift
if [[ "$output" != /* ]]; then
    echo "Use an absolute output path." >&2
    exit 2
fi
sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:?Set ANDROID_SDK_ROOT or ANDROID_HOME}}"
tools="$sdk/build-tools/36.0.0"
platform="$sdk/platforms/android-34/android.jar"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/classes" "$stage/dex" "$stage/generated"
"$tools/aapt2" compile --dir res -o "$stage/resources.zip"
"$tools/aapt2" link -I "$platform" --manifest AndroidManifest.xml --java "$stage/generated" \
    -o "$stage/resources.apk" "$stage/resources.zip"
javac --release 11 -classpath "$platform" -d "$stage/classes" \
    "$stage/generated/mirror/clipboard/image/R.java" src/mirror/clipboard/image/*.java
jar cf "$stage/classes.jar" -C "$stage/classes" .
"$tools/d8" --min-api 29 --lib "$platform" --output "$stage/dex" "$stage/classes.jar"
cp "$stage/resources.apk" "$stage/unsigned.apk"
(cd "$stage/dex" && zip -q -0 "$stage/unsigned.apk" classes.dex)
"$tools/zipalign" -f 4 "$stage/unsigned.apk" "$stage/aligned.apk"
"$tools/apksigner" sign "$@" --out "$output" "$stage/aligned.apk"
"$tools/apksigner" verify "$output"

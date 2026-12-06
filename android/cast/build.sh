#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:?Usage: build.sh <absolute output.apk> [apksigner signing flags]}"
shift
[[ "$output" = /* ]] || { echo "Use an absolute output path." >&2; exit 2; }
sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:?Set ANDROID_SDK_ROOT or ANDROID_HOME}}"
tools="$sdk/build-tools/36.0.0"
platform="$sdk/platforms/android-35/android.jar"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/classes" "$stage/dex" "$stage/generated"
zxing="$stage/zxing-core-3.5.4.jar"
curl -fsSL --retry 2 --connect-timeout 10 --max-time 90 \
    https://repo.maven.apache.org/maven2/com/google/zxing/core/3.5.4/core-3.5.4.jar -o "$zxing"
printf '%s  %s\n' 71de5d89341b5fcf5dd89da7f44e84d825d0e084cdf3ec77c9abe26b0f0ceb13 "$zxing" |
    shasum -a 256 -c -
"$tools/aapt2" compile --dir res -o "$stage/resources.zip"
"$tools/aapt2" link -I "$platform" --manifest AndroidManifest.xml --java "$stage/generated" \
    -o "$stage/resources.apk" "$stage/resources.zip"
javac --release 11 -classpath "$platform:$zxing" -d "$stage/classes" \
    "$stage/generated/app/amirror/helper/R.java" src/app/amirror/helper/*.java
jar cf "$stage/classes.jar" -C "$stage/classes" .
"$tools/d8" --min-api 29 --lib "$platform" --output "$stage/dex" "$stage/classes.jar" "$zxing"
cp "$stage/resources.apk" "$stage/unsigned.apk"
(cd "$stage/dex" && zip -q -0 "$stage/unsigned.apk" classes*.dex)
"$tools/zipalign" -f 4 "$stage/unsigned.apk" "$stage/aligned.apk"
"$tools/apksigner" sign "$@" --out "$output" "$stage/aligned.apk"
"$tools/apksigner" verify "$output"

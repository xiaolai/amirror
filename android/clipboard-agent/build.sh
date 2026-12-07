#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:?Usage: build.sh <absolute output.jar>}"
[[ "$output" = /* ]] || { echo "Use an absolute output path." >&2; exit 2; }
sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:?Set ANDROID_SDK_ROOT or ANDROID_HOME}}"
tools="$sdk/build-tools/36.0.0"
platform="$sdk/platforms/android-35/android.jar"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/classes" "$stage/dex"
javac --release 11 -classpath "$platform" -d "$stage/classes" \
    src/app/amirror/clipboard/*.java
jar cf "$stage/classes.jar" -C "$stage/classes" .
"$tools/d8" --min-api 29 --lib "$platform" --output "$stage/dex" "$stage/classes.jar"
(cd "$stage/dex" && zip -q -0 "$stage/agent.jar" classes*.dex)
install -m 644 "$stage/agent.jar" "$output"

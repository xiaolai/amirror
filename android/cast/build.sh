#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:?Usage: build.sh <absolute output.apk> [apksigner signing flags]}"
shift
[[ "$output" = /* ]] || { echo "Use an absolute output path." >&2; exit 2; }
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
if [[ -n "${MIRROR_ANDROID_JAVA_HOME:-}" ]]; then
  export JAVA_HOME="$MIRROR_ANDROID_JAVA_HOME"
elif [[ -d /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home ]]; then
  export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
fi
if [[ -n "${JAVA_HOME:-}" ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi

tools="$ANDROID_SDK_ROOT/build-tools/36.0.0"

find_gradle() {
  if [[ -n "${GRADLE_BIN:-}" && -x "$GRADLE_BIN" ]]; then
    echo "$GRADLE_BIN"
    return 0
  fi
  if [[ -x ./gradlew ]]; then
    echo "./gradlew"
    return 0
  fi
  if command -v gradle >/dev/null 2>&1; then
    command -v gradle
    return 0
  fi
  local cached
  cached="$(ls -1 "$HOME"/.gradle/wrapper/dists/gradle-8.14.3-bin/*/gradle-8.14.3/bin/gradle 2>/dev/null | head -n 1 || true)"
  if [[ -n "$cached" && -x "$cached" ]]; then
    echo "$cached"
    return 0
  fi
  cached="$(ls -1 "$HOME"/.gradle/wrapper/dists/gradle-8.13-bin/*/gradle-8.13/bin/gradle 2>/dev/null | head -n 1 || true)"
  if [[ -n "$cached" && -x "$cached" ]]; then
    echo "$cached"
    return 0
  fi
  echo "Gradle 8.14.3+ not found. Set GRADLE_BIN or install gradle." >&2
  return 1
}

gradle_bin="$(find_gradle)"
"$gradle_bin" --no-daemon assembleRelease

unsigned_apk="$PWD/build/outputs/apk/release/amirror-helper-release-unsigned.apk"
[[ -s "$unsigned_apk" ]] || { echo "Expected unsigned release APK at $unsigned_apk" >&2; exit 1; }

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
"$tools/zipalign" -f 4 "$unsigned_apk" "$stage/aligned.apk"
"$tools/apksigner" sign "$@" --out "$output" "$stage/aligned.apk"
"$tools/apksigner" verify "$output"

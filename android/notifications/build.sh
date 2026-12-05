#!/bin/bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
sdk="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
tools="$sdk/build-tools/35.0.0"
platform="$sdk/platforms/android-35/android.jar"
destination="${1:?Pass the output APK path}"
keystore="${NOTIFICATION_KEYSTORE:?Set NOTIFICATION_KEYSTORE to the persistent signing keystore}"
alias="${NOTIFICATION_KEY_ALIAS:?Set NOTIFICATION_KEY_ALIAS to its signing alias}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/classes" "$work/dex"
find "$here/src" -name '*.java' -print0 | xargs -0 javac -encoding UTF-8 --release 17 \
    -classpath "$platform" -d "$work/classes"
(
    cd "$work/classes"
    jar cf "$work/classes.jar" .
)
"$tools/d8" --lib "$platform" --min-api 31 --output "$work/dex" "$work/classes.jar"
resources=()
if [[ -d "$here/res" ]]; then
    "$tools/aapt2" compile --dir "$here/res" -o "$work/resources.zip"
    resources+=("$work/resources.zip")
fi
"$tools/aapt2" link -I "$platform" --manifest "$here/AndroidManifest.xml" \
    --version-code 2 --version-name 1.1 -o "$work/unsigned.apk" ${resources[@]+"${resources[@]}"}
(
    cd "$work/dex"
    zip -q -0 "$work/unsigned.apk" classes.dex
)
"$tools/zipalign" -f 4 "$work/unsigned.apk" "$work/aligned.apk"
sign_args=()
if [[ -n "${NOTIFICATION_KEY_PASS_FILE:-}" ]]; then
    sign_args+=(--ks-pass "file:$NOTIFICATION_KEY_PASS_FILE")
fi
"$tools/apksigner" sign --ks "$keystore" --ks-key-alias "$alias" \
    "${sign_args[@]}" --out "$work/signed.apk" "$work/aligned.apk"
"$tools/apksigner" verify "$work/signed.apk"
mkdir -p "$(dirname "$destination")"
cp "$work/signed.apk" "$destination"

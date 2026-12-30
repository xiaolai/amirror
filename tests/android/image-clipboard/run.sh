#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
fixture=tests/android/image-clipboard
adb="${1:?Usage: run.sh <adb> <isolated ADB port> <emulator-serial>}"
port="${2:?}"
serial="${3:?}"
[[ "$serial" =~ ^emulator-[0-9]+$ && "$port" != 5037 ]]
device() { "$adb" -P "$port" -s "$serial" "$@"; }
[[ "$(device shell getprop ro.kernel.qemu | tr -d '\r')" == 1 ]]
[[ "$(device shell getprop sys.boot_completed | tr -d '\r')" == 1 ]]
[[ "$(device shell pm path mirror.clipboard.image | tr -d '\r')" == "" ]]
[[ "$(device shell pm path mirror.clipboard.recipient | tr -d '\r')" == "" ]]

stage="$(mktemp -d)"
cleanup() {
    device uninstall mirror.clipboard.recipient >/dev/null 2>&1 || true
    device uninstall mirror.clipboard.image >/dev/null 2>&1 || true
    rm -rf "$stage"
}
trap cleanup EXIT
sdk="${ANDROID_SDK_ROOT:?Set ANDROID_SDK_ROOT}"
tools="$sdk/build-tools/36.0.0"
platform="$sdk/platforms/android-34/android.jar"
password=isolated-fixture-only
signing=(--ks "$stage/test.jks" --ks-pass "pass:$password")
keytool -genkeypair -keystore "$stage/test.jks" -storepass "$password" -keypass "$password" \
    -alias synthetic -keyalg RSA -dname CN=SyntheticClipboard -validity 3
android/image-clipboard/build.sh "$stage/Helper.apk" "${signing[@]}"
mkdir -p "$stage/classes" "$stage/dex"
javac --release 11 -classpath "$platform" -d "$stage/classes" "$fixture/Probe.java"
jar cf "$stage/classes.jar" -C "$stage/classes" .
"$tools/d8" --min-api 29 --lib "$platform" --output "$stage/dex" "$stage/classes.jar"
"$tools/aapt2" link -I "$platform" --manifest "$fixture/AndroidManifest.xml" -o "$stage/fixture.apk"
(cd "$stage/dex" && zip -q -0 "$stage/fixture.apk" classes.dex)
"$tools/zipalign" -f 4 "$stage/fixture.apk" "$stage/fixture-aligned.apk"
"$tools/apksigner" sign "${signing[@]}" --out "$stage/Recipient.apk" "$stage/fixture-aligned.apk"
"$tools/apksigner" verify "$stage/Recipient.apk"
echo "RETIRED: macos/Host/Clipboard/ImageClipboard.swift was removed in Phase 3C; use cargo test -p amirror-clipboard and scripts/verify-apple.sh." >&2
exit 2
smoke() { "$stage/Smoke" "$1" "$adb" "$port" "$serial" "${@:2}"; }

probe() {
    device shell run-as mirror.clipboard.recipient rm -f files/result
    device shell am start -W -n mirror.clipboard.recipient/.Probe "$@" >/dev/null
    for ((attempt=0; attempt<25; attempt++)); do
        if report="$(device shell run-as mirror.clipboard.recipient cat files/result 2>/dev/null)"; then
            [[ "$report" == "PASS" ]] || { echo "$report" >&2; return 1; }
            return 0
        fi
        sleep .2
    done
    echo "The focused Android recipient did not complete its clipboard probe." >&2
    return 1
}

device shell input keyevent KEYCODE_WAKEUP
device shell wm dismiss-keyguard
smoke absent "$stage/Helper.apk"
smoke install "$stage/Helper.apk"
device install "$stage/Recipient.apk"
read -r first firstSha <<< "$(smoke copy "$stage/Helper.apk" tiff)"
[[ -n "$first" && -n "$firstSha" ]]
probe --es token "$first" --es sha "$firstSha" --ez ungranted true
smoke mismatch "$stage/Recipient.apk"
smoke invalid "$stage/Helper.apk"
probe --es token "$first" --es sha "$firstSha"
read -r second secondSha <<< "$(smoke copy "$stage/Helper.apk" png)"
[[ -n "$second" && -n "$secondSha" && "$second" != "$first" ]]
device shell input keyevent KEYCODE_HOME
helper_pid() { device shell pidof mirror.clipboard.image 2>/dev/null || true; }
for ((attempt=0; attempt<30; attempt++)); do
    if [[ -z "$(helper_pid)" ]]; then break; fi
    device shell am kill mirror.clipboard.image
    sleep .2
done
if [[ -n "$(helper_pid)" ]]; then
    echo "Android helper process stayed alive before the lifetime probe." >&2
    exit 1
fi
probe --es token "$second" --es sha "$secondSha" --es replaced "$first" --ez ungranted true
echo "PASS: selected ADB target published image/png ClipData; a separate focused app read matching PNG bytes after helper process death; ungranted reads, writes and stale grants were denied."

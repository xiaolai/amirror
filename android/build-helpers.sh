#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

verify_helpers() {
  local required=(
    app/build.sh
    app/AndroidManifest.xml
    app/settings.gradle.kts
    app/build.gradle.kts
    app/proguard-rules.pro
    app/src/app/amirror/notifications/BridgeProvider.java
    app/src/app/amirror/notifications/MirrorListener.java
    app/src/app/amirror/clipboard/image/CleanupJob.java
    app/src/app/amirror/clipboard/image/ClipboardStore.java
    app/src/app/amirror/clipboard/image/ImageProvider.java
    app/src/app/amirror/clipboard/image/PublishActivity.java
    app/src/app/amirror/clipboard/image/ReadOnlyProvider.java
    app/src/app/amirror/clipboard/image/UploadProvider.java
    clipboard-agent/build.sh
    clipboard-agent/src/app/amirror/clipboard/ClipboardAgent.java
    clipboard-agent/src/app/amirror/clipboard/ClipboardBinderPlan.java
    clipboard-agent/src/app/amirror/clipboard/ClipboardPrivacyFilter.java
    clipboard-agent/src/app/amirror/clipboard/ClipboardWireCodec.java
    ../tests/android/clipboard/ClipboardAgentSmoke.java
  )
  local missing=0
  for path in "${required[@]}"; do
    if [[ ! -f "$path" ]]; then
      echo "Missing required Android helper file: android/$path" >&2
      missing=1
    fi
  done
  [[ "$missing" -eq 0 ]] || exit 1
  for script in app/build.sh clipboard-agent/build.sh; do
    bash -n "$script"
  done
  echo "OK android helpers verify (${#required[@]} files present, 2 scripts syntax-checked)"
}

setup_java_env() {
  export ANDROID_SDK_ROOT=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-"$HOME/Library/Android/sdk"}}
  if [[ -n "${MIRROR_ANDROID_JAVA_HOME:-}" ]]; then
    export JAVA_HOME="$MIRROR_ANDROID_JAVA_HOME"
  elif [[ -d /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home ]]; then
    export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
  fi
  if [[ -n "${JAVA_HOME:-}" ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi
}

case "${1:-}" in
  --verify)
    verify_helpers
    exit 0
    ;;
  --test)
    verify_helpers
    setup_java_env
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    mkdir -p "$work/classes"
    javac --release 11 -d "$work/classes" \
      clipboard-agent/src/app/amirror/clipboard/ClipboardBinderPlan.java \
      clipboard-agent/src/app/amirror/clipboard/ClipboardPrivacyFilter.java \
      clipboard-agent/src/app/amirror/clipboard/ClipboardWireCodec.java \
      ../tests/android/clipboard/ClipboardAgentSmoke.java
    java -cp "$work/classes" app.amirror.clipboard.ClipboardAgentSmoke
    exit 0
    ;;
esac

destination=${1:?Pass the app Resources directory (or --verify / --test)}
standalone_apk=${2:-}
mkdir -p "$destination"
setup_java_env
identity_dir=${ADB_MIRROR_ANDROID_SIGNING_DIR:-"$HOME/Library/Application Support/ADB Mirror Build/optional-helpers"}
umask 077
mkdir -p "$identity_dir"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
keystore="$identity_dir/signing.p12"
password="$identity_dir/password"
alias_name=adb-mirror-android
if [[ ! -e "$keystore" ]]; then
  mkdir "$identity_dir/create.lock" || { echo "Another build is initializing the Android signer." >&2; exit 1; }
  trap 'rmdir "$identity_dir/create.lock"; rm -rf "$work"' EXIT
  if [[ ! -e "$keystore" ]]; then
    [[ ! -e "$password" ]] || { echo "Restore the missing Android signing key before building." >&2; exit 1; }
    openssl rand -hex 32 > "$work/password"
    keytool -genkeypair -keystore "$work/signing.p12" -storetype PKCS12 -storepass:file "$work/password" \
      -alias "$alias_name" -keyalg RSA -keysize 3072 -validity 9000 -dname "CN=amirror Android Helpers"
    mv "$work/password" "$password"
    mv "$work/signing.p12" "$keystore"
  fi
  rmdir "$identity_dir/create.lock"
  trap 'rm -rf "$work"' EXIT
fi
[[ -s "$keystore" && -s "$password" ]] || { echo "Android signing identity is incomplete." >&2; exit 1; }
bash app/build.sh "$work/amirror.apk" --ks "$keystore" --ks-key-alias "$alias_name" --ks-pass "file:$password"
bash clipboard-agent/build.sh "$work/amirror-clipboard-agent.jar"
install -m 644 "$work/amirror.apk" "$work/amirror-clipboard-agent.jar" "$destination/"
if [[ -n "$standalone_apk" ]]; then
  mkdir -p "$(dirname "$standalone_apk")"
  install -m 644 "$work/amirror.apk" "$standalone_apk"
fi

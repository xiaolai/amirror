#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

echo "==> Running Phase 0 + Phase 1 baseline checks (includes 3 APKs + amirror-clipboard-agent.jar + Swift 6 host)"
bash tests/phase1-verify.sh

echo "==> 11. Verify amirror-clipboard-agent.jar standalone build"
mkdir -p "$stage/resources"
android/build-helpers.sh "$stage/resources"
[[ -s "$stage/resources/amirror-clipboard-agent.jar" ]]

echo "==> 12. macOS UniversalClipboardSmoke (headless)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Cast/CastAddress.swift \
  macos/Host/Cast/CastIdentity.swift \
  macos/Host/Cast/CastListener.swift \
  macos/Host/Cast/CastVideoDecoder.swift \
  macos/Host/Mirroring/MirrorProfile.swift \
  macos/Host/Clipboard/ClipboardPrivacyPolicy.swift \
  tests/macos/UniversalClipboardSmoke.swift \
  -o "$stage/UniversalClipboardSmoke"
"$stage/UniversalClipboardSmoke"

echo "==> 12b. macOS PhoneClipboardSmoke & GetClipboardSmoke (headless)"
xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
  macos/Shared/AndroidControls.swift \
  macos/Shared/ChromeMetrics.swift \
  macos/Shared/MenuCommands.swift \
  macos/Shared/ViewerFeedback.swift \
  macos/Shared/ViewerController.swift \
  macos/Shared/MacTextInput.swift \
  macos/Host/Mirroring/MirrorCursor.swift \
  macos/Shared/ViewerKeyboardInput.swift \
  macos/Host/Mirroring/MirrorTools.swift \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Host/Devices/Devices.swift \
  macos/Host/Mirroring/MirrorProfile.swift \
  macos/Host/Cast/CastAddress.swift \
  macos/Host/Cast/CastIdentity.swift \
  macos/Host/Cast/CastListener.swift \
  macos/Host/Cast/CastVideoDecoder.swift \
  macos/Host/Clipboard/ClipboardPrivacyPolicy.swift \
  macos/Host/Clipboard/ImageClipboard.swift \
  macos/Host/Clipboard/UniversalClipboardHub.swift \
  macos/Host/Clipboard/PhoneClipboard.swift \
  tests/macos/PhoneClipboardSmoke.swift \
  -o "$stage/PhoneClipboardSmoke"
"$stage/PhoneClipboardSmoke"
python3 tests/macos/GetClipboardSmoke.py

echo "==> 13. Android ClipboardAgentSmoke & HelperClipboardSmoke (headless JVM)"
if [[ -d /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home ]]; then
  export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
  export PATH="$JAVA_HOME/bin:$PATH"
fi
mkdir -p "$stage/clip-classes" "$stage/helper-clip-classes"
javac --release 11 -d "$stage/clip-classes" \
  android/clipboard-agent/src/app/amirror/clipboard/ClipboardWireCodec.java \
  android/clipboard-agent/src/app/amirror/clipboard/ClipboardPrivacyFilter.java \
  android/clipboard-agent/src/app/amirror/clipboard/ClipboardBinderPlan.java \
  tests/android/clipboard/ClipboardAgentSmoke.java
java -cp "$stage/clip-classes" app.amirror.clipboard.ClipboardAgentSmoke

javac --release 11 -d "$stage/helper-clip-classes" \
  android/cast/src/app/amirror/helper/ClipboardPacket.java \
  tests/android/cast/HelperClipboardSmoke.java
java -cp "$stage/helper-clip-classes" app.amirror.helper.HelperClipboardSmoke

echo "ALL WAVE 3 UNIVERSAL CLIPBOARD VERIFICATION CHECKS PASSED."

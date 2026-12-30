#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

echo "==> 0. Build Rust core dylib (HEAD)"
cargo build --release -p amirror-ffi
export AMIRROR_CORE_DYLIB="$PWD/target/release/libamirror_core.dylib"

echo "==> 1. macOS Phase 0 Policy Smoke (headless)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/App/AdaptiveGlass.swift \
  macos/Host/App/AppleDesignTokens.swift \
  macos/Host/App/Metrics.swift \
  macos/Host/App/TerminationPolicy.swift \
  macos/Host/Cast/CastListener.swift \
  macos/Host/Cast/CastVideoDecoder.swift \
  macos/Host/Cast/CastAddress.swift \
  macos/Host/Cast/CastIdentity.swift \
  macos/Host/Mirroring/MirrorCursor.swift \
  macos/Host/Mirroring/MirrorDisplayView.swift \
  tests/macos/Phase0PolicySmoke.swift \
  -o "$stage/Phase0PolicySmoke"
"$stage/Phase0PolicySmoke"

echo "==> 2. macOS SessionSmoke (headless)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/App/AdaptiveGlass.swift \
  macos/Host/App/AppleDesignTokens.swift \
  macos/Host/App/Metrics.swift \
  macos/Host/Cast/CastAddress.swift \
  macos/Host/Cast/CastIdentity.swift \
  macos/Host/Cast/CastListener.swift \
  macos/Host/Cast/CastVideoDecoder.swift \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Host/Devices/Devices.swift \
  macos/Host/Mirroring/HostedADBInput.swift \
  macos/Host/Mirroring/HostedADBTransport.swift \
  macos/Host/Mirroring/MirrorCursor.swift \
  macos/Host/Mirroring/MirrorDisplayView.swift \
  macos/Host/Mirroring/MirrorProfile.swift \
  macos/Host/Mirroring/MirrorTools.swift \
  macos/Host/Mirroring/MirrorWindow.swift \
  macos/Host/Mirroring/Sessions.swift \
  macos/Shared/*.swift \
  tests/macos/SessionSmoke.swift \
  -o "$stage/SessionSmoke"
"$stage/SessionSmoke"

echo "==> 3. macOS StandaloneInputSmoke (headless)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Shared/MacTextInput.swift \
  macos/Shared/ViewerFeedback.swift \
  macos/Shared/ViewerController.swift \
  macos/Shared/AndroidControls.swift \
  macos/Shared/ChromeMetrics.swift \
  tests/macos/StandaloneInputSmoke.swift \
  -o "$stage/StandaloneInputSmoke"
"$stage/StandaloneInputSmoke"

echo "==> 4. Android JVM Smoke (ScannerSmoke + ControlAndGeometrySmoke)"
if [[ -d /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home ]]; then
  export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
  export PATH="$JAVA_HOME/bin:$PATH"
fi
mkdir -p "$stage/android-classes"
javac --release 11 -d "$stage/android-classes" \
  android/cast/src/app/amirror/helper/Pairing.java \
  android/cast/src/app/amirror/helper/PreviewGeometry.java \
  android/cast/src/app/amirror/helper/ControlWindowPolicy.java \
  android/cast/src/app/amirror/helper/FrameGeometryState.java \
  tests/android/cast/ScannerSmoke.java \
  tests/android/cast/ControlAndGeometrySmoke.java
java -cp "$stage/android-classes" app.amirror.helper.ScannerSmoke
java -cp "$stage/android-classes" app.amirror.helper.ControlAndGeometrySmoke

echo "==> 5. Android Helper APK Build & Signature Verification"
mkdir -p "$stage/apk-resources"
android/build-helpers.sh "$stage/apk-resources" "$stage/amirror-helper.apk"
[[ -s "$stage/amirror-helper.apk" ]]
[[ -s "$stage/apk-resources/ImageClipboardHelper.apk" ]]
[[ -s "$stage/apk-resources/notification-companion.apk" ]]

echo "==> 6. macOS Pure-Swift Host Compilation Check (arm64, zero DYLD/ViewerChrome)"
sparkle="$(bash packaging/sparkle-distribution.sh)"
target="arm64-apple-macos14.0"
xcrun swiftc -swift-version 6 -O -parse-as-library -target "$target" \
  -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  macos/Host/*/*.swift macos/Shared/*.swift \
  -o "$stage/amirror"

echo "ALL PHASE 0 HEADLESS VERIFICATION CHECKS PASSED."

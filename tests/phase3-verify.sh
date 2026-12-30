#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

echo "==> Running Phase 0 + Phase 1 + Wave 3 + Phase 2 baseline checks (includes signed Gradle Kotlin/Compose amirror-helper.apk)"
bash tests/phase2-verify.sh

echo "==> 16. Assert legacy raw-Java Android UI files are retired and Kotlin/Compose M3 Expressive sources exist"
for gone in \
  android/cast/src/app/amirror/helper/MainActivity.java \
  android/cast/src/app/amirror/helper/ScreenLayout.java \
  android/cast/src/app/amirror/helper/ScannerActivity.java; do
  [[ ! -e "$gone" ]] || { echo "Legacy Java UI file still exists: $gone" >&2; exit 1; }
done
for present in \
  android/cast/build.gradle.kts \
  android/cast/kotlin/app/amirror/helper/MainActivity.kt \
  android/cast/kotlin/app/amirror/helper/ScannerActivity.kt \
  android/cast/kotlin/app/amirror/helper/ui/HelperHomeScreen.kt \
  android/cast/kotlin/app/amirror/helper/ui/HelperUiState.kt \
  android/cast/kotlin/app/amirror/helper/ui/theme/AmirrorTheme.kt \
  android/cast/kotlin/app/amirror/helper/video/VideoPacket.kt \
  android/cast/kotlin/app/amirror/helper/video/H264StreamSource.kt; do
  [[ -s "$present" ]] || { echo "Missing Phase 3 Android file: $present" >&2; exit 1; }
done

echo "==> 17. Android Gradle JUnit 4 unit tests (testDebugUnitTest)"
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Library/Android/sdk}}"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
if [[ -d /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home ]]; then
  export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
  export PATH="$JAVA_HOME/bin:$PATH"
fi
gradle_bin="${GRADLE_BIN:-}"
if [[ -z "$gradle_bin" ]]; then
  if command -v gradle >/dev/null 2>&1; then
    gradle_bin="$(command -v gradle)"
  else
    gradle_bin="$(ls -1 "$HOME"/.gradle/wrapper/dists/gradle-8.14.3-bin/*/gradle-8.14.3/bin/gradle 2>/dev/null | head -n 1 || true)"
  fi
fi
[[ -n "$gradle_bin" && -x "$gradle_bin" ]] || { echo "Gradle binary not found." >&2; exit 1; }
(cd android/cast && "$gradle_bin" --no-daemon testDebugUnitTest)

echo "==> 18. Verify amirror-helper.apk is bundled in Resources/ alongside companion helpers"
mkdir -p "$stage/resources"
android/build-helpers.sh "$stage/resources" "$stage/amirror-helper.apk"
[[ -s "$stage/amirror-helper.apk" ]]
[[ -s "$stage/resources/amirror-helper.apk" ]]
[[ -s "$stage/resources/amirror-clipboard-agent.jar" ]]
[[ -s "$stage/resources/ImageClipboardHelper.apk" ]]
[[ -s "$stage/resources/notification-companion.apk" ]]
ls -lh "$stage/amirror-helper.apk"

echo "==> 19. macOS MirrorCursorSmoke (arrow over non-input areas, I-beam only while composing) + TrayIcon check"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Mirroring/MirrorCursor.swift \
  tests/macos/MirrorCursorSmoke.swift \
  -o "$stage/MirrorCursorSmoke"
"$stage/MirrorCursorSmoke"
grep -q 'systemImage: "rectangle.on.rectangle"' macos/Host/App/App.swift
! grep -A 3 'MenuBarExtra(' macos/Host/App/App.swift | grep -q 'exclamationmark.circle'

echo "==> 20. macOS Phase 3 Smoke (VideoToolbox H.264 AMV\\x01 roundtrip + videoCodec compatibility)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Cast/CastAddress.swift \
  macos/Host/Cast/CastIdentity.swift \
  macos/Host/Cast/CastListener.swift \
  macos/Host/Cast/CastVideoDecoder.swift \
  tests/macos/Phase3Smoke.swift \
  -o "$stage/Phase3Smoke"
"$stage/Phase3Smoke"

echo "==> 21. macOS menu bar structure, focused-session enablement, and shortcut conflicts"
xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
  macos/Shared/MenuCommands.swift \
  tests/macos/MenuCommandSmoke.swift \
  -o "$stage/MenuCommandSmoke"
"$stage/MenuCommandSmoke"
grep -q 'AmirrorCommands(' macos/Host/App/App.swift
grep -q 'CommandMenu(MenuCommandCatalog.deviceMenu)' macos/Host/App/AmirrorCommands.swift
grep -q 'replacing: .newItem' macos/Host/App/AmirrorCommands.swift
grep -q 'replacing: .saveItem' macos/Host/App/AmirrorCommands.swift
grep -q 'replacing: .importExport' macos/Host/App/AmirrorCommands.swift
grep -q 'replacing: .printItem' macos/Host/App/AmirrorCommands.swift
! grep -q 'replacing: .textFormatting' macos/Host/App/AmirrorCommands.swift
grep -q 'didBeginTrackingNotification' macos/Host/App/App.swift
grep -q 'replacing: .sidebar' macos/Host/App/AmirrorCommands.swift
grep -q 'MenuBarRepair.apply' macos/Host/App/App.swift

echo "==> 21b. Live menu bar: no empty top-level menu and no Format menu (6-state + NSTextView lockdown)"
xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Shared/AndroidControls.swift \
  macos/Shared/ChromeMetrics.swift \
  macos/Shared/MacTextInput.swift \
  macos/Shared/ViewerFeedback.swift \
  macos/Shared/ViewerController.swift \
  macos/Host/Mirroring/MirrorCursor.swift \
  macos/Shared/ViewerKeyboardInput.swift \
  macos/Shared/MenuCommands.swift \
  macos/Shared/MenuBarRepair.swift \
  tests/macos/MenuBarSmoke.swift \
  -o "$stage/MenuBarSmoke"
"$stage/MenuBarSmoke"
grep -q 'didAddItemNotification' macos/Host/App/App.swift
grep -q 'usesFontPanel = false' macos/Shared/MacTextInput.swift

echo "==> 21c. Mirror window zoom steps, clamping, and aspect ratio"
xcrun swiftc -swift-version 6 -warnings-as-errors -parse-as-library \
  macos/Shared/MirrorWindowZoom.swift \
  tests/macos/MirrorZoomSmoke.swift \
  -o "$stage/MirrorZoomSmoke"
"$stage/MirrorZoomSmoke"
grep -q 'UpdateMenu(updates: updates)' macos/Host/App/AmirrorCommands.swift
grep -q 'checkManually' macos/Host/Updates/Updates.swift
grep -q 'reconnectFocusedMirror' macos/Host/Mirroring/Sessions.swift
grep -q 'shouldYieldToMenu' macos/Host/Mirroring/HostedADBInput.swift
grep -q 'pasteMacText' macos/Host/App/App.swift
! grep -q 'replacing: \.pasteboard' macos/Host/App/AmirrorCommands.swift
! grep -q 'replacing: \.undoRedo' macos/Host/App/AmirrorCommands.swift
! grep -q 'replacing: \.textEditing' macos/Host/App/AmirrorCommands.swift
! grep -q 'replacing: \.appInfo' macos/Host/App/AmirrorCommands.swift
! grep -q 'keyboardShortcut("r")' macos/Host/Devices/DeviceLibrary.swift macos/Host/Files/Files.swift
! grep -q 'Show Devices' macos/Host/App/App.swift

echo "ALL WAVE 5 PHASE 3 VERIFICATION CHECKS PASSED."

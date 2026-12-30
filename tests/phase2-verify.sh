#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

echo "==> Running Phase 0 + Phase 1 + Wave 3 baseline checks"
bash tests/clipboard-verify.sh

echo "==> 14. Assert retired Chassis, ViewerChrome DYLD, WindowFocus, and DeviceCardBorders are removed"
for gone in \
  macos/Shared/Chassis.swift \
  macos/ViewerChrome/ViewerChrome.swift \
  macos/ViewerChrome/Bootstrap.c \
  macos/Resources/Viewer.entitlements \
  macos/Host/Mirroring/WindowFocus.c \
  macos/Host/Mirroring/WindowFocus.h \
  macos/Host/Devices/DeviceCardBorders.swift; do
  [[ ! -e "$gone" ]] || { echo "Retired file still exists: $gone" >&2; exit 1; }
done

echo "==> 15. macOS Phase 2 Smoke (ADBTrackParser, ADBDeviceTracker, GlobalMirrorDefaults, Rotate)"
sparkle="$(bash packaging/sparkle-distribution.sh)"
xcrun swiftc -swift-version 6 -parse-as-library \
  -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker "$sparkle" \
  macos/Host/App/AppleDesignTokens.swift \
  macos/Host/App/AppSettings.swift \
  macos/Host/App/TerminationPolicy.swift \
  macos/Host/Cast/CastIdentity.swift \
  macos/Host/Cast/CastListener.swift \
  macos/Host/Cast/CastVideoDecoder.swift \
  macos/Host/Cast/CastAddress.swift \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Host/Devices/DeviceTracker.swift \
  macos/Host/Devices/Devices.swift \
  macos/Host/Mirroring/MirrorProfile.swift \
  macos/Host/Mirroring/MirrorTools.swift \
  macos/Host/Updates/*.swift \
  macos/Shared/AndroidControls.swift \
  tests/macos/Phase2Smoke.swift \
  -o "$stage/Phase2Smoke"
"$stage/Phase2Smoke"

echo "==> 15b. macOS DefaultsWiringSmoke (MirrorProfile.read -> GlobalMirrorDefaults + override precedence)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Mirroring/MirrorProfile.swift \
  tests/macos/DefaultsWiringSmoke.swift \
  -o "$stage/DefaultsWiringSmoke"
"$stage/DefaultsWiringSmoke"

echo "ALL WAVE 4 PHASE 2 HEADLESS VERIFICATION CHECKS PASSED."

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT

echo "==> 0. Build Rust core dylib (HEAD)"
cargo build --release -p amirror-ffi
export AMIRROR_CORE_DYLIB="$PWD/target/release/libamirror_core.dylib"

echo "==> Running Phase 0 baseline checks"
bash tests/phase0-verify.sh

echo "==> 7. macOS Phase 1 Smoke (headless)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Cast/CastAddress.swift \
  macos/Host/Cast/CastIdentity.swift \
  macos/Host/Cast/CastListener.swift \
  macos/Host/Cast/CastVideoDecoder.swift \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Host/Devices/Devices.swift \
  macos/Host/Mirroring/MirrorTools.swift \
  macos/Shared/ChromeMetrics.swift \
  macos/Shared/ViewerFeedback.swift \
  macos/Shared/ViewerController.swift \
  macos/Shared/AndroidControls.swift \
  macos/Shared/MacTextInput.swift \
  tests/macos/Phase1Smoke.swift \
  -o "$stage/Phase1Smoke"
"$stage/Phase1Smoke"

echo "==> 8. macOS ConnectionSmoke (headless)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/App/AdaptiveGlass.swift \
  macos/Host/App/AppleDesignTokens.swift \
  macos/Host/App/Metrics.swift \
  macos/Host/Cast/CastAddress.swift \
  macos/Host/Cast/CastIdentity.swift \
  macos/Host/Cast/CastListener.swift \
  macos/Host/Cast/CastVideoDecoder.swift \
  macos/Host/Cast/CastPairingCode.swift \
  macos/Host/Cast/CastWindow.swift \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Host/Devices/Connect.swift \
  macos/Host/Devices/ConnectMetrics.swift \
  macos/Host/Devices/ConnectWireless.swift \
  macos/Host/Devices/DeviceCatalog.swift \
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
  tests/macos/ConnectionSmoke.swift \
  -o "$stage/ConnectionSmoke"
"$stage/ConnectionSmoke"

echo "==> 9. TextClipboardLockSmoke & ClipboardSafeInputSmoke (headless)"
python3 tests/macos/TextClipboardLockSmoke.py
python3 tests/macos/ClipboardSafeInputSmoke.py

echo "==> 10. Android StatusAndPrefsSmoke (headless JVM)"
if [[ -d /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home ]]; then
  export JAVA_HOME=/opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
  export PATH="$JAVA_HOME/bin:$PATH"
fi
mkdir -p "$stage/android-p1"
javac --release 11 -d "$stage/android-p1" \
  android/cast/src/app/amirror/helper/StatusPacket.java \
  tests/android/cast/StatusAndPrefsSmoke.java
java -cp "$stage/android-p1" app.amirror.helper.StatusAndPrefsSmoke

echo "==> 10b. macOS DiscoverySmoke (--fixture)"
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Host/Devices/Devices.swift \
  macos/Host/Mirroring/MirrorTools.swift \
  tests/macos/DiscoverySmoke.swift \
  -o "$stage/DiscoverySmoke"
"$stage/DiscoverySmoke" --fixture

echo "==> 10c. macOS FileStorage truncation fail-closed smoke"
cat > "$stage/TruncSmoke.swift" <<'EOF'
import Foundation
@main
struct TruncSmoke {
    static func main() {
        let truncated = AmirrorCoreBridge.AdbResult(
            status: 0, stdout: Data("partial".utf8), stderr: Data(),
            timedOut: false, cancelled: false, stdoutTruncated: true, stderrTruncated: false, error: nil
        )
        do {
            _ = try PhoneFiles.verifyCommandResult(truncated)
            preconditionFailure("Expected truncated manifest to fail closed")
        } catch {}
        let clean = AmirrorCoreBridge.AdbResult(
            status: 0, stdout: Data("ok".utf8), stderr: Data(),
            timedOut: false, cancelled: false, stdoutTruncated: false, stderrTruncated: false, error: nil
        )
        let out = try! PhoneFiles.verifyCommandResult(clean)
        precondition(out == Data("ok".utf8))
        print("FileStorage truncation fail-closed check passed.")
    }
}
EOF
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Core/AmirrorCoreBridge.swift \
  macos/Host/Devices/Devices.swift \
  macos/Host/Mirroring/MirrorTools.swift \
  macos/Host/Files/FileStorage.swift \
  "$stage/TruncSmoke.swift" \
  -o "$stage/TruncSmoke"
"$stage/TruncSmoke"

echo "ALL PHASE 1 HEADLESS VERIFICATION CHECKS PASSED."

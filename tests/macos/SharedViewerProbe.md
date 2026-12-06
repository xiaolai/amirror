# Shared mirror window probe

The probe opens one AppKit window and alternates between a full-device ADB stream and an Android Helper session. The source picker exists only in this test. Production uses its own hosted scrcpy client for ADB mirroring.

Build the probe from the repository root on a Mac with Xcode command-line tools.

```sh
xcrun swiftc -swift-version 6 -parse-as-library \
  macos/Host/Cast/Cast{Address,Identity,Listener,PairingCode}.swift \
  macos/Host/App/Metrics.swift macos/Host/Mirroring/MirrorDisplayView.swift \
  tests/macos/SharedViewer{ADBProbe,Probe}.swift \
  -o /tmp/SharedViewerProbe
```

Run the binary only on an idle test Mac with a test Android device or emulator. Use the ADB executable and scrcpy server bundled with amirror. Set `ANDROID_ADB_SERVER_PORT` if the test device uses a separate ADB server.

```sh
/tmp/SharedViewerProbe /path/to/adb emulator-5554 /path/to/scrcpy-server
```

1. Wait for the ADB picture. Click the display and verify the phone responds.
2. Move or resize the window. Choose **Use Android Helper** and scan the QR code with that same device. Approve screen sharing and enable the Helper's control permission. Click the display and verify the phone responds.
3. Choose **Use ADB** and check that the display and controls work again. Confirm the window kept its position and size. The log must show the same AppKit window number on every selection, first frame and input.

## Production handoff

- The app keeps one window per selected device. Device-scoped pairing associates the Helper session with that window. Helper pairing v1 authenticates a session but has no device identifier that can be matched against ADB's hardware serial.
- The probe covers video and basic control. The production viewer uses a frame and input bridge to the packaged scrcpy client for audio, recording, clipboard sync, keyboard and IME support, and file drops. The app still selects the appropriate display for foldables and uses the upstream client for separate app windows.

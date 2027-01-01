# aMirror

aMirror (`v1.8.8`) is a fast, local-only Android mirroring and continuity app built on a shared Rust core (`amirror-core` / `amirror-ffi`) with pure native UIs for macOS (SwiftUI/AppKit), Windows 11 (WinUI 3), and Linux (GNOME GTK4 and KDE Qt6). There is no Electron and no cloud relay—connections stay on your USB cable or local network.

## Demo

[![aMirror preview showing Android mirroring, device selection, Pinyin input, separate app windows, and file transfer](docs/demo/amirror-preview.gif)](docs/demo/amirror-walkthrough.mp4?raw=true)

[Watch the 46-second walkthrough (MP4)](docs/demo/amirror-walkthrough.mp4?raw=true) · [Walkthrough notes](docs/demo/)

## Install on macOS

aMirror requires macOS 14 or later on Apple silicon and Intel.

```sh
brew install --cask xiaolai/tap/amirror
```

You can also download `amirror-VERSION.zip`, `SHA256SUMS.txt`, and the optional unified self-signed `amirror-VERSION.apk` from [GitHub Releases](https://github.com/xiaolai/amirror/releases/latest). Unzip the Mac archive and drag **aMirror** into **Applications**.

> **Upgrading from `v1.8.3` / `v1.8.4`:** Signing transitioned to `Developer ID Application: XIAOLAI LI (G5AR6VCNMA)` in `v1.8.5`. Sparkle cannot auto-update across Team ID changes; upgrade once with `brew upgrade --cask xiaolai/tap/amirror` or by replacing `/Applications/aMirror.app` from GitHub Releases.

## Connect an Android device

| Connection | What you get | Getting started |
| --- | --- | --- |
| **ADB over USB or Wi-Fi** | Core mirroring, audio, input, Phone Camera, Flex Virtual Display windows, screenshots, MP4 recording, clipboard text, and file transfers—no APK required. | Enable **USB debugging**, plug in a data cable, and approve the Mac. For Wi-Fi (Android 11+), use **Connect Wi-Fi…** (**⇧⌘W**: ADB QR pairing or USB-to-Wi-Fi `adb tcpip 5555`). ADB and [scrcpy-server](https://github.com/Genymobile/scrcpy) v5.0.1 are bundled. [Install and connect](docs/guide.md#install-and-connect) |
| **Unified `amirror.apk`** | Single optional self-signed APK (`app.amirror`) adding ADB-less Wi-Fi Cast, plus (over authorized ADB) Android 12+ Notification Mirroring + Inline Replies and Desktop → Android Image Paste. | Install `amirror-VERSION.apk` from the matching release on Android 10+ (notifications require Android 12+). Wi-Fi Cast requires no Developer Options or debugging. [Verify the APK fingerprint](SECURITY.md#android-amirrorapk-self-signed) · [Android app setup](docs/guide.md#connect-with-the-amirror-android-app) |

## Highlights

- **Controls and trackpad gestures.** Mirror toolbar provides **Back**, **Home**, **Recents**, **Record**, **Mute**, **Screen Off**, **Fit**, and **Pin**. Right-click for Back, middle-click for Home, pinch/rotate, two-finger double-tap zoom, and three-finger or `⌥`+two-finger swipe navigation. Direct shortcuts cover volume (`⌥⌘↑`/`⌥⌘↓`), mute (`⌃⌘M`), window mute (`⌥⌘M`), power-lock (`⌃⌘P`), notification shade (`⇧⌘N`), rotate (`⇧⌘R`), and **Open URL on Phone…** (`⇧⌘U`).
- **Audio tuned for Android 13+ with walk-away watchdog.** Defaults to **Playback (App Audio)** on Android 13–17 to avoid `remote_submix` volume quirks, offers **Playback + Phone Speaker (Dup)**, and falls back to legacy **Device Output** on Android `<13`. A heartbeat watchdog (`2s` interval / `10s` timeout) terminates remote `scrcpy-server` audio/video processes cleanly after disconnect, host sleep, or crash.
- **Direct Hardware Keyboard and IME.** Defaults to **Direct Hardware Keyboard (Recommended)** (UHID with SDK fallback) for direct key forwarding without IME processing; switch to **macOS IME (Text & Paste)** for Pinyin, Shuangpin, and other Mac input sources.
- **Privacy-gated clipboard & safe diagnostics.** Mirrors text via transient `amirror-clipboard-agent.jar` (excluding clips flagged `IS_SENSITIVE`), pushes Mac images over ADB through unified `amirror.apk`, and includes **Help → Troubleshooting & Shortcuts…**, redacted **Export Diagnostics…**, and fail-closed **Reset All Settings…** across desktop shells.
- **Phone Camera, Flex Virtual Display, and Files.** Open the rear or front camera (**⇧⌘V**), run apps in resizable Flex Virtual Display windows (**Apps…**, **⇧⌘A**), save/copy screenshots (**⇧⌘S** / **⇧⌘C**), record MP4 video (**⇧⌘E**), drag-and-drop APKs or files, and transfer files (**Files…**, **⇧⌘F**).

## Platform Status

- **macOS 14+ (universal `arm64` + `x86_64`) — Supported:** Signed and notarized with Developer ID (`XIAOLAI LI (G5AR6VCNMA)`), Sparkle 2.10.1 auto-updates, dual-arch static `libopus.a`, bundled `adb`, `scrcpy-server`, `amirror-clipboard-agent.jar`, and unified self-signed `amirror.apk`. Verified on real hardware (Pixel 10a, Android 17).
- **Linux (`x86_64`, GNOME GTK4 / Libadwaita & KDE Qt6 / Kirigami) — Preview:** FFmpeg 9 video decoding (`libavcodec >= 63`, VA-API + CPU BGRA fallback), PipeWire audio hook, shared `VideoRhiPipeline` GPU readback (`OpenGL 4.6`), Wayland clipboard privacy policy, file push, `Send Image` wiring, Help/Diagnostics/Reset, and per-device `ro.serialno` persistence. Live hardware H.264/HEVC FFmpeg 9 decode and Opus `playback` PCM were verified on Android 17 (out-of-repo Track 1A manual handset run); live PipeWire speaker output, file transfer, and `Send Image` await separate handset verification, while **Notifications** remain `PHASE-2` (disabled in both Linux shells). Package with `scripts/package-linux.sh`. See [Linux Capability Matrix](apps/linux/CAPABILITY_MATRIX.md).
- **Windows 11 (`x64` & `ARM64`, WinUI 3 / .NET 9) — Preview:** Media Foundation H.264/HEVC decode, D3D11/DXGI `SwapChainPanel`, WASAPI audio, cross-compiled `+crt-static` `amirror_core.dll` with static `opus 1.6.1`, Win32 IME, privacy-filtered clipboard listener, Help/Diagnostics/Reset, file transfers, and tray icon. Live handset streaming remains hardware-pending. Package with `scripts/package-windows.ps1`. See [Windows Capability Matrix](apps/windows/CAPABILITY_MATRIX.md).

### Packaging Preview Builds

```sh
# Linux (builds launcher + GTK4/Qt6 shells, bundles notices & available runtimes, emits SHA256SUMS.txt)
scripts/package-linux.sh
```

```powershell
# Windows 11 (requires prebuilt amirror_core.dll; see apps/windows/README.md)
# Verifies PE arch for both exe and DLL, static CRT, 31 exports, notices & SHA256SUMS.txt
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\package-windows.ps1 -Platform x64
# or -Platform ARM64
```

## Documentation

- [User guide](docs/guide.md) · [Changelog](CHANGELOG.md) · [Security policy](SECURITY.md) · [Contributing](CONTRIBUTING.md) · [Android notifications](docs/notifications.md) · [Build from source](docs/guide.md#build-from-source) · [Updates](docs/guide.md#update-amirror)

## License

aMirror is released under the [ISC license](LICENSE). Bundled third-party software retains its [own licenses](packaging/third-party/NOTICE.txt).

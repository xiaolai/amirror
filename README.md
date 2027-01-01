# aMirror

aMirror is a fast, local-only Android mirroring and continuity app built on a shared Rust core with pure native UIs for macOS (SwiftUI/AppKit), Windows 11 (WinUI 3), and Linux (GNOME GTK4 and KDE Qt6). There is no Electron and no cloud relay—connections stay on your USB cable or local network.

## Demo

[![aMirror preview showing Android mirroring, device selection, Pinyin input, separate app windows, and file transfer](docs/demo/amirror-preview.gif)](docs/demo/amirror-walkthrough.mp4?raw=true)

[Watch the 46-second walkthrough (MP4)](docs/demo/amirror-walkthrough.mp4?raw=true) · [Follow the demo steps](docs/demo/)

## Install on macOS

aMirror requires macOS 14 or later on Apple silicon and Intel.

```sh
brew install --cask xiaolai/tap/amirror
```

You can also download `amirror-VERSION.zip` and the optional unified self-signed `amirror-VERSION.apk` from [GitHub Releases](https://github.com/xiaolai/amirror/releases/latest). Unzip the Mac archive and drag **aMirror** into **Applications**.

## Connect an Android device

| Connection | What you get | Getting started |
| --- | --- | --- |
| **ADB over USB or Wi-Fi** | Core mirroring, audio, input, Phone Camera, Flex Virtual Display windows, screenshots, MP4 recording, clipboard text, and file transfers—no APK required. | Enable **USB debugging**, plug in a data cable, and approve the Mac. For Wi-Fi (Android 11+), use **Connect Wi-Fi…** (**⇧⌘W**: ADB QR pairing or USB-to-Wi-Fi `adb tcpip 5555`). ADB and [scrcpy](https://github.com/Genymobile/scrcpy) are bundled. [Install and connect](docs/guide.md#install-and-connect) |
| **Unified `amirror.apk`** | Single optional self-signed APK (`app.amirror`) adding ADB-less Wi-Fi Cast, plus (over authorized ADB) Android 12+ Notification Mirroring + Inline Replies and Desktop → Android Image Paste. | Install `amirror-VERSION.apk` from the matching release on Android 10+ (notifications require Android 12+). Wi-Fi Cast requires no Developer Options or debugging. [aMirror Android app setup](docs/guide.md#connect-with-the-amirror-android-app) |

## Highlights

- **Controls and trackpad gestures.** Right-click for Back, middle-click for Home, pinch/rotate, two-finger double-tap zoom, and three-finger or `⌥`+two-finger swipe navigation. Direct shortcuts cover volume (`⌥⌘↑`/`⌥⌘↓`), mute (`⌃⌘M`), window mute (`⌥⌘M`), power-lock (`⌃⌘P`), notification shade (`⇧⌘N`), rotate (`⇧⌘R`), and **Open URL on Phone…** (`⇧⌘U`).
- **Audio tuned for Android 13+.** Defaults to **Playback (App Audio)** on Android 13–17 to avoid `remote_submix` volume quirks, offers **Playback + Phone Speaker (Dup)**, and automatically falls back to legacy **Device Output** on Android `<13`.
- **Direct Hardware Keyboard and IME.** Defaults to **Direct Hardware Keyboard** (UHID with SDK fallback) for direct key forwarding without IME processing; switch to **macOS IME (Text & Paste)** for Pinyin, Shuangpin, and other Mac input sources.
- **Privacy-gated clipboard.** Mirrors text via a transient `amirror-clipboard-agent.jar` that excludes clips marked with Android's `IS_SENSITIVE` flag, and pushes Mac images to Android over ADB through the unified `amirror.apk`.
- **Phone Camera, Flex Virtual Display, and Files.** Open the rear or front camera (**⇧⌘V**), run apps in resizable Flex Virtual Display windows, save/copy screenshots (**⇧⌘S** / **⇧⌘C**), record MP4 video (**⇧⌘E**), drag-and-drop APKs or files, and transfer folders with Finder.

## Platform Status

- **macOS 14+ (universal `arm64` + `x86_64`):** Signed and notarized with Developer ID (`XIAOLAI LI`), Sparkle auto-updates, dual-arch static `libopus.a`, bundled `adb`, `scrcpy-server`, `amirror-clipboard-agent.jar`, and unified self-signed `amirror.apk`. Verified on real hardware (Pixel 10a, Android 17).
- **Linux (`x86_64`, GNOME GTK4 / Libadwaita & KDE Qt6 / Kirigami):** FFmpeg 9 video decoding (VA-API + CPU BGRA fallback), PipeWire `1.6.9` audio hook, shared `VideoRhiPipeline` GPU readback (`OpenGL 4.6`), Wayland clipboard privacy policy, file push, `Send Image` wiring, and per-device `ro.serialno` persistence; build/unit/GPU-readback verified (live handset streaming, PipeWire playback, file transfer, and image upload remain `HARDWARE-PENDING` per matrix). See [Linux Capability Matrix](apps/linux/CAPABILITY_MATRIX.md).
- **Windows 11 (`x64` & `ARM64`, WinUI 3 / .NET 9):** Media Foundation H.264/HEVC decode, D3D11/DXGI `SwapChainPanel`, WASAPI audio, cross-compiled `+crt-static` `amirror_core.dll` with static `opus 1.6.1`, Win32 IME, privacy-filtered clipboard listener, file transfers, and tray icon. See [Windows Capability Matrix](apps/windows/CAPABILITY_MATRIX.md).

## Documentation

- [User guide](docs/guide.md) · [Android notifications](docs/notifications.md) · [Build from source](docs/guide.md#build-from-source) · [Updates](docs/guide.md#update-amirror)

## License

aMirror is released under the [ISC license](LICENSE). Bundled third-party software retains its [own licenses](packaging/third-party/NOTICE.txt).

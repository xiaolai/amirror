# amirror

Mirror and control Android from your Mac. Use your Mac keyboard and trackpad to work in Android, open a compatible Android app in its own Mac window, and move files between the two devices. Keep a separate mirror for each connected phone, tablet, or emulator.

## Demo

[![amirror preview showing Android mirroring, device selection, Pinyin input, separate app windows, and file transfer](docs/demo/amirror-preview.gif)](docs/demo/amirror-walkthrough.mp4?raw=true)

[Watch the 46-second walkthrough (MP4)](docs/demo/amirror-walkthrough.mp4?raw=true) · [Follow the demo steps](docs/demo/)

## Install on your Mac

amirror requires macOS 14 or later and runs on Apple silicon and Intel.

```sh
brew install --cask xiaolai/tap/amirror
```

You can also [download the signed Mac app](https://github.com/xiaolai/amirror/releases/latest), unzip it, and drag **amirror** to Applications. The release also includes the Android Helper APK.

## Connect an Android device

| Connection | What you can do | Getting started |
| --- | --- | --- |
| **amirror Helper over Wi-Fi** | Share your screen and optionally control it with clicks, drags, and Android navigation. Works without Developer options or debugging. | Install the matching Helper APK on Android 10 or later. On the same local network, generate a pairing code in amirror, scan it in the Helper, and approve sharing on the phone. [Helper setup and control permissions](docs/guide.md#connect-with-amirror-helper) |
| **ADB over USB or Wi-Fi** | Mirror and control Android, type with your Mac input method, share text via the clipboard, transfer files, capture the screen, and open compatible apps in separate windows. | Enable **USB debugging**, connect a data cable, and approve the Mac on Android. For Wi-Fi on Android 11 or later, use **Connect Device** (⌘K) → **ADB QR** and scan from Android’s **Wireless debugging** settings. ADB and [scrcpy](https://github.com/Genymobile/scrcpy) are bundled. [USB and wireless setup](docs/guide.md#install-and-connect) |

You can switch between Helper and an authorized ADB connection in the same mirror window. [See how to switch connections.](docs/guide.md#connect-with-amirror-helper)

## Work with Android from your Mac

- **Control the phone.** Use Back, Home, Recent Apps, Record, Screen Off, Fit, and Pin from the mirror toolbar (right-click = Back, middle-click = Home, two-finger trackpad pinch-to-zoom). Press **⇧⌘K** for Mac Controls, including volume, mute, power-lock, notification shade, and **Open URL on Phone…** (**⇧⌘U**). The menu bar tray icon gives quick access to your open mirrors and battery status.
- **Type and paste with ADB.** Type into an Android field with your macOS input source, including Pinyin and Shuangpin. Choose **Android Keys** when an app needs physical key events. [Keyboard controls](docs/guide.md#mirror-window) · [Text clipboard](docs/guide.md#text-clipboard)
- **Open Android apps and move files with ADB.** Browse installed apps and open one in a separate resizable Flex Virtual Display window on compatible devices. Drag-and-drop `.apk` files onto a mirror window to install or drop files/media to push to `/sdcard/Download/`. In **Transfer Files**, send files from the Mac or save Android files to Finder. [Apps and file transfers](docs/guide.md#device-actions)
- **Capture and customize ADB mirrors.** Save PNG screenshots (**⇧⌘S**), copy screenshots straight to the clipboard (**⇧⌘C**), or record MP4 video (**⇧⌘E**). Choose **H.264** or **H.265 / HEVC**, set display/FPS/bitrate, **audio source** (`output`, `playback` dup, `mic`, etc.), per-window mute/volume, screen-off while mirroring, and per-device clipboard auto-sync saved per hardware serial (`ro.serialno`). Connect over Wi-Fi via **File → Connect Wi-Fi…** (ADB QR pairing or one-click USB → Wi-Fi `adb tcpip 5555`). Follow the active screen on supported foldables. [Mirror settings and capture](docs/guide.md#device-actions)
- **Bring more to your Mac.** Optional Android companions support copying a Mac image to Android and receiving or replying to supported Android notifications while ADB is connected. [Image clipboard](docs/guide.md#text-clipboard) · [Android notifications](docs/notifications.md)

## Platform Status

- **macOS 14+ (universal `arm64` + `x86_64`):** Live, signed, and verified on real hardware (Pixel 10a, Android 17).
- **Linux (GNOME GTK4 / Libadwaita & KDE Qt6 / Kirigami):** FFmpeg 9 (`libavcodec >= 63`) decoding (VA-API + CPU BGRA fallback, zero GStreamer), PipeWire audio hook, input/scroll, focused Wayland clipboard privacy, Send Text, Transfer Files, and per-device `ro.serialno` persistence wired and verified with headless H.264 decode & multi-state screenshots (`apps/linux/CAPABILITY_MATRIX.md`). End-to-end handset streaming, live PipeWire playback, and compositor zero-copy DMABuf remain `HARDWARE-PENDING` / `PHASE-2`.
- **Windows 11 ARM64 (WinUI 3 / .NET 9):** Pure C# Media Foundation H.264/HEVC decode (split config+IDR verified), D3D11/DXGI `SwapChainPanel` with CPU-upload fallback, WASAPI raw 48 kHz stereo PCM audio, cross-compiled `amirror_core.dll`, input + Win32 IME (`WM_IME_COMPOSITION`), privacy-filtered clipboard listener, transfer queue, and Win32 tray icon wired and verified (`apps/windows/CAPABILITY_MATRIX.md`). Opus remains `UNSUPPORTED` (fail-closed, raw PCM only); end-to-end handset streaming remains `HARDWARE-PENDING`.

## Updates and help

Choose **Check for Updates…** from the amirror menu bar icon. [Update instructions](docs/guide.md#update-amirror) · [User guide](docs/guide.md) · [Build from source](docs/guide.md#build-and-distribution)

## License

amirror uses the [ISC license](LICENSE). Bundled third-party software retains its [own licenses](packaging/third-party/NOTICE.txt).

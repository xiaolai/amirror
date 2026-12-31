# aMirror

Mirror and control Android from your Mac. Use your Mac keyboard and trackpad to work in Android, open a compatible Android app in its own Mac window, and move files between the two devices. Keep a separate mirror for each connected phone, tablet, or emulator.

## Demo

[![aMirror preview showing Android mirroring, device selection, Pinyin input, separate app windows, and file transfer](docs/demo/amirror-preview.gif)](docs/demo/amirror-walkthrough.mp4?raw=true)

[Watch the 46-second walkthrough (MP4)](docs/demo/amirror-walkthrough.mp4?raw=true) · [Follow the demo steps](docs/demo/)

## Install on your Mac

aMirror requires macOS 14 or later and runs on Apple silicon and Intel.

```sh
brew install --cask xiaolai/tap/amirror
```

You can also [download the signed Mac app](https://github.com/xiaolai/amirror/releases/latest), unzip it, and drag **aMirror** to Applications. The release also includes the Android Helper APK.

## Connect an Android device

| Connection | What you can do | Getting started |
| --- | --- | --- |
| **aMirror Helper over Wi-Fi** | Share your screen and optionally control it with clicks, drags, and Android navigation. Works without Developer options or debugging. | Install the matching Helper APK on Android 10 or later. On the same local network, generate a pairing code in aMirror, scan it in the Helper, and approve sharing on the phone. [Helper setup and control permissions](docs/guide.md#connect-with-amirror-helper) |
| **ADB over USB or Wi-Fi** | Mirror and control Android, type with your Mac input method, share text via the clipboard, transfer files, capture the screen, and open compatible apps in separate windows. | Enable **USB debugging**, connect a data cable, and approve the Mac on Android. For Wi-Fi on Android 11 or later, use **Connect Device** (⌘K) → **ADB QR** and scan from Android’s **Wireless debugging** settings. ADB and [scrcpy](https://github.com/Genymobile/scrcpy) are bundled. [USB and wireless setup](docs/guide.md#install-and-connect) |

You can switch between Helper and an authorized ADB connection in the same mirror window. [See how to switch connections.](docs/guide.md#connect-with-amirror-helper)

## Work with Android from your Mac

- **Control the phone.** Use Back, Home, Recent Apps, Record, Screen Off, Fit, and Pin from the mirror toolbar (right-click = Back, middle-click = Home, two-finger trackpad pinch/rotate, two-finger double-tap zoom, three-finger swipe and `⌥`+two-finger scroll navigation). Press **⇧⌘K** for Mac Controls, including volume, mute, power-lock, notification shade, and **Open URL on Phone…** (**⇧⌘U**). The menu bar tray icon gives quick access to your open mirrors and battery status.
- **Type and paste with ADB.** Type into an Android field with your macOS input source, including Pinyin and Shuangpin. Choose **Android Keys** when an app needs physical key events. [Keyboard controls](docs/guide.md#mirror-window) · [Text clipboard](docs/guide.md#text-clipboard)
- **Open Android apps and move files with ADB.** Browse installed apps and open one in a separate resizable Flex Virtual Display window on compatible devices. Drag-and-drop `.apk` files onto a mirror window to install or drop files/media to push to `/sdcard/Download/`. In **Transfer Files**, send files from the Mac or save Android files to Finder. [Apps and file transfers](docs/guide.md#device-actions)
- **Capture, phone camera, and customize ADB mirrors.** Save PNG screenshots (**⇧⌘S**), copy screenshots straight to the clipboard (**⇧⌘C**), or record MP4 video (**⇧⌘E**). Open the phone's back or front camera with **Device → Open Phone Camera** (**⇧⌘V**) featuring flip, back torch, record, snapshot, and pin controls. Choose **H.264** or **H.265 / HEVC**, set display/FPS/bitrate, **audio source** (`output`, `playback` / App Audio dup, `mic`, etc.), per-window mute/volume, route-change audio recovery, screen-off while mirroring, and per-device clipboard auto-sync saved per hardware serial (`ro.serialno`). Connect over Wi-Fi via **File → Connect Wi-Fi…** (ADB QR pairing or one-click USB → Wi-Fi `adb tcpip 5555`). Follow the active screen on supported foldables. [Mirror settings and capture](docs/guide.md#device-actions)
- **Bring more to your Mac.** Optional Android companions support copying a Mac image to Android and receiving or replying to supported Android notifications while ADB is connected. [Image clipboard](docs/guide.md#text-clipboard) · [Android notifications](docs/notifications.md)

## Platform Status

- **macOS 14+ (universal `arm64` + `x86_64`):** Live as `/Applications/aMirror.app`, signed, and verified on real hardware (Pixel 10a, Android 17). Includes Phone Camera (`⇧⌘V`), GOP-cached mid-session fMP4 recording with honest partial status, H.265/HEVC, trackpad gestures, and `Playback (App Audio)` preset (`remote_submix` mute-state recovery).
- **Linux (`x86_64`, GNOME GTK4 / Libadwaita & KDE Qt6 / Kirigami):** Built and installed with FFmpeg 9 (`libavcodec >= 63`) decoding (VA-API + CPU BGRA fallback, zero GStreamer), live PipeWire `1.6.9` (`48 kHz`) verified, Hyprland Wayland startup smoke verified for both `--ui=gtk` and `--ui=qt`, input/scroll, focused Wayland clipboard privacy, Send Text, **Send Image** clipboard push (FIPS SHA-256 + privacy checks), Transfer Files, KDE `QSystemTrayIcon` + background tray toggle, shared `VideoRhiPipeline` verified on real GPU (`OpenGL 4.6`, Intel UHD TGL GT1, `280800/280800` non-zero pixels), and per-device `ro.serialno` persistence (`apps/linux/CAPABILITY_MATRIX.md`). End-to-end handset streaming awaits one-time ADB authorization; Plasma panel tray icon, live QML `VideoRhiRenderer::synchronize()`, and compositor zero-copy DMABuf remain `COMPOSITOR-PENDING`.
- **Windows 11 (`x64` & `ARM64`, WinUI 3 / .NET 9):** Built and verified on **both** `ARM64` and `x64` (`Intel Arc 140V` GPU, dynamic `Windows x64`/`Windows ARM64` titlebar, light `#F5F5F7` and dark `#1E1E22` titlebar sync, native `platform-tools\adb.exe` lookup). Pure C# Media Foundation H.264/HEVC decode (split config+IDR verified), D3D11/DXGI `SwapChainPanel` with CPU-upload fallback, **static `opus 1.6.1` audio decoding** (`PE 0xAA64` & `0x8664`, `audio-opus` ON, RFC 6716 test verified) + WASAPI raw 48 kHz stereo PCM audio, cross-compiled `amirror_core.dll`, input + Win32 IME (`WM_IME_COMPOSITION`), privacy-filtered clipboard listener, transfer queue, and Win32 tray icon (`apps/windows/CAPABILITY_MATRIX.md`). End-to-end handset streaming awaits one-time ADB authorization.

## Updates and help

Choose **Check for Updates…** from the aMirror menu bar icon. [Update instructions](docs/guide.md#update-amirror) · [User guide](docs/guide.md) · [Build from source](docs/guide.md#build-and-distribution)

## License

aMirror uses the [ISC license](LICENSE). Bundled third-party software retains its [own licenses](packaging/third-party/NOTICE.txt).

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

- **Control the phone.** Use Back, Home, and Recent Apps from the mirror toolbar. Press **⇧⌘K** for Mac Controls. The menu bar gives you quick access to your open device mirrors.
- **Type and paste with ADB.** Type into an Android field with your macOS input source, including Pinyin and Shuangpin. Choose **Android Keys** when an app needs physical key events. [Keyboard controls](docs/guide.md#mirror-window) · [Text clipboard](docs/guide.md#text-clipboard)
- **Open Android apps and move files with ADB.** Browse installed apps and open one in a separate window on compatible devices. In **Transfer Files**, send files from the Mac or save Android files to Finder. [Apps and file transfers](docs/guide.md#device-actions)
- **Capture and customize ADB mirrors.** Save PNG screenshots or record MP4 video. Set display, video quality, frame rate, audio, and reconnect behavior per device. Follow the active screen on supported foldables. [Mirror settings and capture](docs/guide.md#device-actions)
- **Bring more to your Mac.** Optional Android companions support copying a Mac image to Android and receiving or replying to supported Android notifications while ADB is connected. [Image clipboard](docs/guide.md#text-clipboard) · [Android notifications](docs/notifications.md)

## Updates and help

Choose **Check for Updates…** from the amirror menu bar icon. [Update instructions](docs/guide.md#update-amirror) · [User guide](docs/guide.md) · [Build from source](docs/guide.md#build-and-distribution)

## License

amirror uses the [ISC license](LICENSE). Bundled third-party software retains its [own licenses](packaging/third-party/NOTICE.txt).

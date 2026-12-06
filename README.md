# amirror

Mirror and control Android devices from your Mac. Give each phone or emulator its own window and switch between them from the menu bar. amirror bundles [scrcpy](https://github.com/Genymobile/scrcpy) and Android Debug Bridge (ADB).

## Demo

See amirror 1.6.11 open a mirror from the keyboard, use **Mac Controls**, type Chinese with macOS Pinyin, and move files between Android and the Mac.

https://github.com/user-attachments/assets/cdc4dc39-4b18-4fee-98c8-5be8be6b2e2e

<details>
<summary>Animated preview</summary>

[![Animated preview of the amirror walkthrough](docs/demo/amirror-preview.gif)](docs/demo/amirror-walkthrough.mp4?raw=true)

</details>

[Watch the 40-second walkthrough (MP4)](docs/demo/amirror-walkthrough.mp4?raw=true) · [Follow the demo steps](docs/demo/)

<img src="docs/demo/device-library.png" width="155" alt="A connected Android device selected in amirror’s Devices window"> <img src="docs/demo/mac-controls.png" width="145" alt="Mac Controls menu with navigation, volume, power, and keyboard commands"> <img src="docs/demo/mac-input-pinyin.png" width="172" alt="An Android editor displaying Chinese text entered with macOS Simplified Pinyin">

## Install

Requires macOS 14 or later. The app runs on Apple silicon and Intel.

```sh
brew install --cask xiaolai/tap/amirror
```

You can also [download the signed app](https://github.com/xiaolai/amirror/releases/latest), unzip it, and drag **amirror** to Applications.

## Connect a phone

Enable **Developer options → USB debugging** on Android. Plug in the phone, unlock it, approve the Mac, and click **Mirror**. For Wi-Fi on Android 11 or later, open **Connect Device** (⌘K) and scan the pairing QR code from Android’s **Wireless debugging** settings.

Use your Mac keyboard to type on the phone, transfer files, capture screenshots, or record video. The [user and build guide](docs/guide.md) covers clipboard sharing, foldable displays, optional Android helpers, and building from source.

### Connect without ADB (amirror Helper)

Install the matching **amirror-helper.apk** on Android 10 or later and connect both devices to the same local network. Open **Connect with Android Helper…** on the Mac, then scan the QR code in amirror Helper on the phone. Approve screen sharing on the phone each time you connect. The QR code expires after two minutes and can pair one session.

To click, drag, or use Android navigation from the Mac, enable the Helper’s Accessibility service in Android Settings and allow controls for the current session in the Helper. [See setup, permissions and troubleshooting.](docs/guide.md#connect-with-amirror-helper)

### Connect without ADB (VNC prototype)

1. Install [droidVNC-NG](https://github.com/bk138/droidVNC-NG) on Android. Set a VNC password, enable its Accessibility service for input, start the server, and grant screen sharing on the phone.
2. In the amirror menu bar, choose **Connect via VNC…**. Enter the server address, port, and password. Use a trusted local network or an encrypted tunnel since VNC traffic is unencrypted.
3. Click or drag on the mirrored screen. To enter Chinese, focus an Android text field, compose with your Mac input method in **Text to send to Android**, then choose **Send**.

Use the VNC window for mirroring and input. The existing ADB connection provides features such as file transfer and separate Android app windows. If Android obscures the secure unlock screen or ends screen sharing, unlock the phone locally and restart sharing if prompted.

## Repository layout

Run `./build.sh [output]` from the repository root. The output directory defaults to `dist`.

- [macos/Host/](macos/Host/) contains the macOS app, with Swift and C sources grouped by feature.
- [macos/ViewerChrome/](macos/ViewerChrome/) builds the viewer dylib. Both macOS targets compile the Android key definitions in [macos/Shared/](macos/Shared/).
- [macos/Resources/](macos/Resources/) holds the app icon, bundle metadata, signing entitlements, and text clipboard helper.
- [android/](android/) contains the standalone amirror Helper, the notification and image clipboard companions, and their signing scripts.
- [packaging/](packaging/) contains packaging tools, the pinned third-party asset manifest, and bundled notices.
- [tests/](tests/) contains macOS smoke tests and Android emulator fixtures. [docs/](docs/) holds the user and developer guides.

## License

amirror uses the [ISC license](LICENSE). Bundled third-party software retains its [own licenses](packaging/third-party/NOTICE.txt).

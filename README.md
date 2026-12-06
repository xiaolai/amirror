# amirror

Mirror and control Android devices from your Mac. Connect over Wi-Fi with amirror Helper without enabling Android debugging, or use USB or Wi-Fi with the bundled ADB and [scrcpy](https://github.com/Genymobile/scrcpy) tools for file transfers, clipboard sharing, and separate app windows.

## Demo

The walkthrough shows ADB and Android Helper sharing one Mac window in 1.7.1, how to pair Helper, and how to update a Homebrew installation from the menu bar. Footage from 1.6.11 shows keyboard controls, macOS Pinyin, separate Android app windows, and file transfers.

[![Animated preview of the amirror walkthrough](docs/demo/amirror-preview.gif)](docs/demo/amirror-walkthrough.mp4?raw=true)

[Watch the amirror 1.7.1 walkthrough (MP4)](docs/demo/amirror-walkthrough.mp4?raw=true) · [Follow the demo steps](docs/demo/)

<img src="docs/demo/device-library.png" width="155" alt="A connected Android device selected in amirror’s Devices window"> <img src="docs/demo/mac-controls.png" width="145" alt="Mac Controls menu with navigation, volume, power, and keyboard commands"> <img src="docs/demo/mac-input-pinyin.png" width="172" alt="An Android editor displaying Chinese text entered with macOS Simplified Pinyin">

## Install

Requires macOS 14 or later. The app runs on Apple silicon and Intel.

```sh
brew install --cask xiaolai/tap/amirror
```

You can also [download the signed Mac app](https://github.com/xiaolai/amirror/releases/latest), unzip it, and drag **amirror** to Applications. The same release includes the Android Helper APK.

## Connect with amirror Helper

1. Download `amirror-helper-VERSION.apk` from the [same release as your Mac app](https://github.com/xiaolai/amirror/releases) and install it on an Android 10 or later device. Connect both devices to the same local network.
2. On the Mac, choose **Connect with Android Helper… → Show Pairing Code**. On Android, open **amirror Helper**, tap **Scan pairing code**, and scan the Mac’s code. The code expires after two minutes.
3. Approve screen sharing on Android for each session. For clicks, drags, and Android navigation, share the entire screen, enable **amirror remote controls** in Android Accessibility settings, and tap **Allow controls for this session** in the Helper.

Use this route without Android developer options or USB debugging. [See Helper setup, permissions, and troubleshooting.](docs/guide.md#connect-with-amirror-helper)

Starting with 1.7.1, you can switch an existing ADB mirror to Helper from the device’s **Use Android Helper…** action. Scan the code on that device and approve screen sharing to keep mirroring in the same Mac window. Choose **Switch to ADB** in **Mac Controls** to return to an authorized ADB connection.

## Connect with ADB over USB or Wi-Fi

For USB, enable **Developer options → USB debugging** on Android. Plug in the phone, unlock it, approve the Mac, and click **Mirror**.

For Wi-Fi on Android 11 or later, open **Connect Device** (⌘K) on the Mac and choose **ADB QR** under **Android debugging (ADB)**. Scan the ADB QR code using **Developer options → Wireless debugging → Pair device with QR code** in Android Settings.

The ADB mirror supports Mac keyboard input, file transfers, screenshots, and recording. The [user and build guide](docs/guide.md) covers clipboard sharing, foldable displays, and building from source.

## Update amirror

Choose **Check for Updates…** from the amirror menu bar icon. Starting with 1.7, Homebrew installations can use **Install Update** in amirror, then **Relaunch** after it verifies the installation. To upgrade a Homebrew installation from an earlier version, run `brew upgrade --cask xiaolai/tap/amirror`. Direct downloads use the Sparkle updater. [See update steps.](docs/guide.md#update-amirror)

## Connect without ADB (VNC prototype)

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

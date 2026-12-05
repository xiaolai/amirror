# amirror

Mirror and control Android devices from your Mac. Give each phone or emulator its own window and switch between them from the menu bar. amirror bundles [scrcpy](https://github.com/Genymobile/scrcpy) and Android Debug Bridge (ADB).

## Demo

See amirror open an Android app in its own Mac window, type Chinese with macOS Pinyin, transfer a file, and capture the Android screen.

https://github.com/user-attachments/assets/5ec4f1cb-eb25-411c-9463-0c96698b7cc1

<details>
<summary>Animated preview</summary>

[![Animated preview of the amirror walkthrough](docs/demo/amirror-preview.gif)](docs/demo/amirror-walkthrough.mp4?raw=true)

</details>

[Watch the 50-second walkthrough (MP4)](docs/demo/amirror-walkthrough.mp4?raw=true) · [Browse all screenshots and steps](docs/demo/)

<img src="docs/demo/device-library.png" width="139" alt="amirror device library with a connected Android emulator"> <img src="docs/demo/mac-input-pinyin.png" width="137" alt="Android note with Chinese text entered through macOS Simplified Pinyin"> <img src="docs/demo/separate-app.png" width="328" alt="Android notes app in its own Mac window">

## Install

Requires macOS 14 or later. The app runs on Apple silicon and Intel.

```sh
brew install --cask xiaolai/tap/amirror
```

You can also [download the signed app](https://github.com/xiaolai/amirror/releases/latest), unzip it, and drag **amirror** to Applications.

## Connect a phone

Enable **Developer options → USB debugging** on Android. Plug in the phone, unlock it, approve the Mac, and click **Mirror**. For Wi-Fi on Android 11 or later, open **Connect Device** (⌘K) and scan the pairing QR code from Android’s **Wireless debugging** settings.

Use your Mac keyboard to type on the phone, transfer files, capture screenshots, or record video. The [user and build guide](docs/guide.md) covers clipboard sharing, foldable displays, optional Android helpers, and building from source.

## Repository layout

Run `./build.sh [output]` from the repository root. The output directory defaults to `dist`.

- [macos/Host/](macos/Host/) contains the macOS app, with Swift and C sources grouped by feature.
- [macos/ViewerChrome/](macos/ViewerChrome/) builds the viewer dylib. Both macOS targets compile the Android key definitions in [macos/Shared/](macos/Shared/).
- [macos/Resources/](macos/Resources/) holds the app icon, bundle metadata, signing entitlements, and text clipboard helper.
- [android/](android/) contains the notification and image clipboard companions and the build script that signs them.
- [packaging/](packaging/) contains packaging tools, the pinned third-party asset manifest, and bundled notices.
- [tests/](tests/) contains macOS smoke tests and Android emulator fixtures. [docs/](docs/) holds the user and developer guides.

## License

amirror uses the [ISC license](LICENSE). Bundled third-party software retains its [own licenses](packaging/third-party/NOTICE.txt).

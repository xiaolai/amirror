# amirror

Mirror and control Android devices from your Mac. Give each phone or emulator its own window and switch between them from the menu bar. amirror bundles [scrcpy](https://github.com/Genymobile/scrcpy) and Android Debug Bridge (ADB).

See the [feature walkthrough with screenshots and video](docs/demo/).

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

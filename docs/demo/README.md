# aMirror product walkthrough

See how aMirror puts Android on your Mac, from connecting a device to typing with your Mac input method, opening Android apps in separate windows, and moving files. The 46-second video plays without audio.

[Watch or download the walkthrough (MP4).](amirror-walkthrough.mp4?raw=true)

| Time | In the walkthrough |
| --- | --- |
| 0:00 | Android on your Mac |
| 0:04 | Connect with the aMirror Android app (`amirror.apk`) over Wi-Fi or with ADB over USB or Wi-Fi |
| 0:11 | Navigate Android and open mirror controls |
| 0:16 | Type in Android using macOS Pinyin |
| 0:22 | Open an Android app in a separate window |
| 0:27 | Send files to Android |
| 0:31 | Save files to your Mac |
| 0:36 | Adjust mirror settings, take screenshots, or record the screen |
| 0:42 | Get aMirror |

## About the captures

> **Note:** The walkthrough video, GIF, and screenshots in this folder reflect the earlier **aMirror `v1.7.1` (build 26)** UI connected to fresh, account-free Android 15 emulators. The steps and button names below have been updated to match **`v1.8.8`**.

The Google Clock countdown shown in the captures is a 25-minute sample timer started through the live Mac mirror. Direct Android screenshots confirmed the countdown shown in the Mac captures. The rest of the walkthrough uses screenshots and short recordings from packaged builds with emulator sample data.

## Choose how to connect

For the **aMirror Android app** (`amirror.apk`), install the APK that matches your desktop app and put both devices on the same local network. In aMirror on your Mac, open **Pair Helper…** (**⌘K**) to show a live pairing QR code. Scan the code in the Android app and approve sharing. For clicks and navigation, follow the [aMirror Android app setup](../guide.md#connect-with-the-amirror-android-app).

For **ADB over USB**, enable USB debugging, plug in the phone with a data cable, and approve the Mac on Android. For **ADB over Wi-Fi**, open **Connect Wi-Fi…** (**⇧⌘W**) and scan the **ADB QR** code in Android's **Wireless debugging** settings (or use USB → Wi-Fi / manual `host:port` **Connect**). [See USB and wireless setup.](../guide.md#install-and-connect)

## Open and control a mirror

In **Devices**, use the arrow keys to select a connected device and press Return to open or show its mirror. Each device card also has a **Mirror** button, a camera button (**⇧⌘V**), and a **…** menu for device actions.

The mirror window toolbar provides **Back**, **Home**, **Recents**, **Record** (**Stop** while recording), **Mute** (**Unmute** when muted), **Screen Off**, **Fit**, and **Pin**. Direct shortcuts in the **Device** menu cover volume (`⌥⌘↑` / `⌥⌘↓`), **Mute Volume** (`⌃⌘M`), **Mute Mirror Audio** (`⌥⌘M`), **Power / Lock** (`⌃⌘P`), **Show Notifications** (`⇧⌘N`), **Collapse Panels** (`⇧⌘L`), **Rotate Device** (`⇧⌘R`), and **Open URL on Phone…** (`⇧⌘U`).

## Type Chinese with macOS Pinyin over ADB

Open **aMirror Settings** and switch **Keyboard Input** from **Direct Hardware Keyboard (Recommended)** to **macOS IME (Text & Paste)**. Switch macOS to **Simplified Pinyin**, click an Android text field, type `zhongwen`, and press Space to commit `中文`. aMirror uses the Android clipboard to paste the committed text. Switch back to **Direct Hardware Keyboard (Recommended)** for games, shortcuts, and passwords.

To send text from the Mac without opening a mirror, choose **Send Text…** from the device's **…** menu (or the **Device** menu).

## Open a separate Android app window over ADB

Open **Apps…** (**⇧⌘A**), select an app, then click **Virtual Display**. On a device that supports virtual displays, the Android app opens in its own resizable Mac window. Click **Open on Phone** to launch it on the device's main display.

## Move files between Android and the Mac over ADB

Open **Files…** (**⇧⌘F**), navigate to a folder such as `/sdcard/Download`, and click **Push…** to send local files to Android. To retrieve a file, click **Pull** next to it. The **Transfers** list reports progress and lets you **Cancel** active transfers.

<img src="file-transfer.png" width="570" alt="Earlier v1.7.1 Files window capture">

## Adjust settings

Open **Settings** (**⌘,**) to adjust video, audio, keyboard, clipboard, notification, and general preferences. Per-device profile settings (keyed by `ro.serialno`) include **Video Quality**, **Video Codec**, **Frame Rate**, **Audio Source**, **Turn Phone Screen Off While Mirroring**, **Turn Phone Screen Off on Disconnect**, **Keyboard Input**, and **Auto-Receive Clipboard on This Device**. Notification **Allowed Packages** are stored separately by the device's active ADB transport serial (so switching a phone between USB and Wi-Fi may require re-entering the allowlist). Global preferences shared across devices include **Auto-Reconnect**, **Keep Phone Screen Awake**, **Trackpad Gestures**, clipboard **Sync Mode**, and **Notifications** enablement. Use **Reset All Settings…** in Settings to restore defaults (saved Wi-Fi endpoints and trusted Helpers are kept).

<img src="mirror-settings.png" width="500" alt="Earlier v1.7.1 Mirror Settings capture">

## Capture the Android screen over ADB

Press **⇧⌘S** (or **Device → Screenshot**) to save a PNG, **⇧⌘C** (**Copy Screenshot**) to copy it to your Mac clipboard, and **⇧⌘E** (**Record Screen**, or the **Record** toolbar button) to start/stop MP4 recording.

## Try more features

| Feature | How to try it |
| --- | --- |
| Foldable and external displays | New profiles automatically follow the active screen when Android reports an unambiguous active display. |
| Multiple devices | Open a mirror for each device and switch between them from the aMirror menu bar icon. Enable global **Auto-Reconnect** in Settings. |
| Notifications and replies | Enable **Show Alerts While Mirror Is Closed** in **Settings → Notifications** and follow the [companion setup](../notifications.md). |
| Image clipboard | Select **Text & Images** in **Settings → Clipboard** and click **Send Image** (or **Send Image Clipboard**) with unified `amirror.apk` installed and ADB connected, then paste in an Android app that accepts images. |
| Troubleshooting & diagnostics | Open **Help → Troubleshooting & Shortcuts…** or **Help → Export Diagnostics…** for redacted logs and quick fixes. |

## Rebuild the video

The [Remotion project](remotion/) includes the composition and its source clips. With Node.js 22 or later, npm, and FFmpeg installed, run these commands from the repository root to regenerate the walkthrough MP4 and the README preview GIF.

```sh
cd docs/demo/remotion
npm ci
npm run render
npm run preview
```

Run `npm run studio` from `docs/demo/remotion` to open the composition in Remotion Studio.

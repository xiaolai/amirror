# amirror feature walkthrough

The walkthrough uses amirror 1.6.10 on macOS with an Android emulator and sample data. For installation and device setup, see the [amirror user guide](../guide.md).

The Remotion walkthrough uses real screen recordings and on-screen captions. [Watch or download the 50-second walkthrough (MP4)](amirror-walkthrough.mp4?raw=true).

| Time | Feature |
| --- | --- |
| 0:00 | Device library |
| 0:03 | Full-device mirror and Android navigation |
| 0:08 | Mirror Settings |
| 0:12 | Phone frame |
| 0:14 | Send Text and paste into Android |
| 0:20.5 | Mac keyboard input |
| 0:24.5 | Inline Simplified Pinyin |
| 0:32 | App Browser |
| 0:35.5 | Separate app window |
| 0:38.5 | Transfer an Android file to the Mac |
| 0:44 | Export an Android screenshot |
| 0:46 | Record the Android screen |

## Open a mirror

In **Devices**, click the mirror icon on a connected device card. The **…** menu opens device actions. Use **Mirror Settings** to choose a frame, display, video quality and frame rate, or to change clipboard, audio and reconnection settings.

<img src="device-library.png" width="216" alt="Connected Android emulator in the amirror device library"> <img src="mirror-settings.png" width="470" alt="Mirror Settings sheet with device frame, display, video, clipboard, audio and recovery settings">

Use **Back**, **Home**, **Recent Apps** and **All Apps** in the mirror toolbar to navigate Android. **Phone Frame** adds a frame with volume and power controls. The frame toggle can appear in the toolbar overflow.

<img src="mirror-toolbar.png" width="244" alt="amirror toolbar above the Android Recent Apps screen"> <img src="phone-frame.png" width="265" alt="Android mirror with the optional phone frame and its side controls visible">

## Type and paste from macOS

Click a text field in the mirror and type from your Mac. The mirror's **Keyboard** menu has **Mac Input** for macOS input sources and **Android Keys** for apps that use physical key events. Look in the toolbar overflow if the keyboard control is hidden.

To send text from the device library, open **Send Text…** from the device actions menu. With an Android text field already focused, select **Also paste into the focused Android field** and click **Copy and Paste**. The screenshots show the text on the Mac, the pasted result, and a second line typed from the Mac keyboard.

<img src="send-text.png" width="260" alt="Send Text sheet with the sample text and Copy and Paste button"> <img src="pasted-text.png" width="190" alt="Android note with the pasted line Copied from Mac"> <img src="mac-input.png" width="190" alt="Android note with a second line typed from the Mac keyboard">

For the Pinyin demo, choose **Simplified Pinyin** on the Mac, click the Android editor in **Mac Input** mode, type `zhongwen`, and press Space to select `中文`. The committed text appears inline in the Android note.

<img src="mac-input-pinyin.png" width="244" alt="Android note displaying the Chinese text 中文 committed from macOS Simplified Pinyin">

## Open one Android app in its own window

In the device actions menu, choose **Apps on [device] → Browse Apps…**. Search for the app, select it, and click **Separate Window**. The demo opens the sample notes app on a virtual display while the full-device mirror remains open. Use **Open on Phone** to open the app in the full-device mirror.

<img src="app-browser.png" width="345" alt="App Browser with Demo Notes selected and Separate Window available"> <img src="separate-app.png" width="330" alt="Demo Notes running on its own Android display in a Mac window">

## Save a file from Android

Open **Transfer Files** from the device actions menu. Pick a folder such as Downloads, select a file, and choose **Save to Mac…**. When the transfer completes, **Show in Finder** opens the destination. The downloaded sample file matched the Android copy byte for byte.

<img src="file-transfer.png" width="540" alt="Transfer Files window confirming that Weekend-notes.txt was saved to the Mac">

## Capture the Android screen

From the device actions menu, choose **Save Screenshot…** for a PNG. Choose **Record Screen…** to start an Android screen recording, then **Stop Recording** to finalize the MP4. The sample below is the screenshot exported by amirror. [Download the sample Android screen recording (silent MP4)](android-recording.mp4?raw=true).

<img src="android-screenshot.png" width="270" alt="Android launcher as captured by the built-in Save Screenshot command">

## Try more features

The walkthrough was captured on an emulator. Try USB authorization, Wi-Fi pairing, foldable or external displays, and phone screen and audio controls on supported Android hardware. The table also includes app features you can try separately.

| Feature | How to try it |
| --- | --- |
| USB authorization | Enable USB debugging, unlock the phone, plug in a data-capable cable, and approve the Mac on Android. Choose **Mirror** in amirror. |
| Wi-Fi pairing | Press **⌘K** and open **Wireless debugging** on Android 11 or later. Pair with the QR code or the six-digit code. |
| Foldable and external displays | Open **Mirror Settings** and choose **Follow active screen** or a specific display. Use a supported foldable or attach an external display. |
| Phone screen and audio | Use **Phone Screen Off / On** in the mirror toolbar. To extend the idle timeout or forward audio, use **Mirror Settings** and reconnect. Confirm behavior on your phone and in the Android app you intend to use. |
| Multiple devices and reconnection | Open a mirror for each connected device and switch between them from the amirror menu bar icon. Enable **Reconnect after a connection loss** in **Mirror Settings** to reopen a mirror when that device returns. |
| Notification forwarding and replies | Open **Android Notifications…** from the device actions menu. Follow the Android 12+ companion setup and select an app that can post a replyable notification. [Notification setup](../notifications.md) |
| Image clipboard | Choose **Copy Mac Image…** and approve the Android 10+ helper. Paste into an Android app that accepts images. |
| Password import | Open **Import Passwords…** with dedicated test accounts and follow the Apple Passwords export and Google Password Manager import steps. [Password import guide](../guide.md#import-apple-passwords-on-android) |
| App updates | Choose **Check for Updates…** in the amirror menu. Sparkle updates the direct download. Homebrew installations update with `brew upgrade --cask xiaolai/tap/amirror`. |

## Rebuild the video

The [Remotion project](remotion/) includes the composition and its source clips. With Node.js 22 or later, npm and FFmpeg installed, run these commands from the repository root to regenerate the walkthrough MP4 and the 10-second README preview GIF.

```sh
cd docs/demo/remotion
npm ci
npm run render
npm run preview
```

Run `npm run studio` from `docs/demo/remotion` to open the composition in Remotion Studio.

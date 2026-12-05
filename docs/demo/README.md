# amirror feature walkthrough

The Remotion walkthrough shows amirror 1.6.11 on macOS with an isolated Android emulator and sample data. [Watch or download the walkthrough (MP4)](amirror-walkthrough.mp4?raw=true). For setup, see the [amirror user guide](../guide.md).

| Time | In the walkthrough |
| --- | --- |
| 0:00 | Open a mirror with Return |
| 0:05 | Mac Controls |
| 0:11 | Type Chinese with macOS Pinyin |
| 0:18.5 | Change settings for an open mirror |
| 0:24.5 | Open an Android app in a separate window |
| 0:29.5 | Send a file to Android |
| 0:34.5 | Save a file to the Mac |

## Open and control a mirror from the keyboard

In **Devices**, use the Up and Down arrow keys to select a connected device and press Return to open or show its mirror. The device card also has a **Mirror** button and a **…** menu for device actions.

Press **⇧⌘K** in a full-device mirror to open **Mac Controls**. Use the arrow keys and Return to choose a command, or press Escape to dismiss the menu. Volume and power are available with the phone frame hidden. Choose **Keyboard → Focus Android Display** to return keyboard input to Android. In a separate app window, **⇧⌘K** opens the **Keyboard** menu directly.

The mirror toolbar also offers **Back**, **Home**, **Recent Apps**, and, on compatible launchers, **All Apps**. Turn on **Phone Frame** to show volume and power controls on the frame.

## Type Chinese with macOS Pinyin

Choose **Mac Input** from the mirror’s **Keyboard** menu. Switch macOS to **Simplified Pinyin**, click an Android text field, type `zhongwen`, and press Space to commit `中文`. amirror uses the Android clipboard to paste the committed text. For apps that need physical key events, choose **Android Keys**.

To paste text from the Mac through **Devices**, focus an Android text field, choose **Send Text…** in the device’s **…** menu, and select **Also paste into the focused Android field** before clicking **Copy and Paste**.

## Move files between Android and the Mac

Choose **Transfer Files** in the device’s **…** menu, open a folder such as **Downloads**, and use **Send Files…** to select files from the Mac. To retrieve a file, select it and click **Save to Mac…**. The **Files** window reports the status of each item. After a download, **Show in Finder** opens the destination.

<img src="file-transfer.png" width="570" alt="amirror’s Files window for the connected Android device">

## Change settings on an open mirror

Choose **Mirror Settings** in the device’s **…** menu to adjust the display, phone frame, video quality, frame rate, clipboard sync, audio, or reconnection. When a change needs to restart an active mirror, the confirmation reads **Apply and Reopen Mirror**. Separate app windows stay open. If recording is in progress, changes to video or frame settings take effect when the mirror reopens after recording.

<img src="mirror-settings.png" width="500" alt="Mirror Settings showing when the current Android mirror will reopen">

## Open a separate Android app window

Choose **Apps on [device] → Browse Apps…**, select an app, then click **Separate Window**. On a device that supports virtual displays, the Android app opens in its own Mac window. Choose **Open on Phone** to open it on the device’s main display.

## Capture the Android screen

Choose **Save Screenshot…** from the device’s **…** menu to export a PNG. Choose **Record Screen…** to start a recording and **Stop Recording** to finalize the MP4.

## Try more features

| Feature | How to try it |
| --- | --- |
| USB or Wi-Fi | Enable USB debugging and approve the Mac on Android. For Wi-Fi on Android 11 or later, press **⌘K** and pair from Android’s **Wireless debugging** settings. |
| Foldable and external displays | Use **Mirror Settings** to follow the active screen or select a specific display. |
| Multiple devices | Open a mirror for each device and switch between them from the amirror menu bar icon. Enable **Reconnect after a connection loss** per device. |
| Notifications and replies | Choose **Android Notifications…** for the device and follow the [companion setup](../notifications.md). |
| Image clipboard | Choose **Copy Mac Image…**, approve the Android 10+ helper, then paste in an Android app that accepts images. |

## Rebuild the video

The [Remotion project](remotion/) includes the composition and its source clips. With Node.js 22 or later, npm, and FFmpeg installed, run these commands from the repository root to regenerate the walkthrough MP4 and the README preview GIF.

```sh
cd docs/demo/remotion
npm ci
npm run render
npm run preview
```

Run `npm run studio` from `docs/demo/remotion` to open the composition in Remotion Studio.

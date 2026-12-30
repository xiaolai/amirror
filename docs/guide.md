# amirror for macOS

Open and control multiple Android phones, tablets or emulators from a Mac. Each device has its own mirror window and saved settings. The menu bar device list lets you switch while working in another application.

## Install and connect

1. Unzip **amirror.zip**, drag **amirror** into Applications, then open it. The app includes adb and scrcpy. It supports macOS 14 and later on Apple silicon and Intel.
2. For USB, enable Developer options and USB debugging on Android, connect a data-capable cable, unlock the device and approve the Mac’s key. Click **Mirror** next to the device name.
3. For Wi-Fi with ADB, open **Connect Device** (⌘K) and choose **ADB QR** under **Android debugging (ADB)**. On Android 11 or later, choose **Developer options → Wireless debugging → Pair device with QR code** and scan the Mac’s ADB code. **Nearby** shows advertised devices. **Pair with code** and manual **Connect** are also available. Give a reachable, authorized address a name to retry later, including endpoints over Tailscale. Wireless debugging must be enabled on the phone.
4. Choose **Show** to bring an existing mirror forward, or **Stop** to end it. If Android supplies a matching serial, USB and Wi-Fi appear as one phone. Open **Help → amirror Help** for shortcuts and troubleshooting.

## Connect with amirror Helper

1. Install `amirror-helper-VERSION.apk` from the [same release as your Mac app](https://github.com/xiaolai/amirror/releases) on an Android 10 or later phone. Connect the Mac and phone to the same local network. If Android asks to allow APK installation from your file manager or browser, you can turn that permission off after installation.
2. On the Mac, choose **Connect with Android Helper…** and click **Show Pairing Code**. On Android, open **amirror Helper** and tap **Scan pairing code**. If macOS asks for local network access, allow it for amirror. A guest Wi-Fi network can block connections between devices even when both are on the same network.
3. Approve the Android screen-sharing prompt. Choose the entire screen if Android offers a choice and you want to use controls. A new session requires a fresh QR code and screen-sharing approval. If the code expires, generate a new one on the Mac.
4. For clicks, drags and Android navigation, enable **amirror remote controls** in Android Accessibility settings and select **Allow controls for this session** on the phone. Android may require allowing restricted settings from the Helper’s app info page before it lets you enable the service for a sideloaded APK. Use the phone itself for permission prompts, protected screens and text entry.

To switch a device’s existing mirror to Helper, choose **Use Android Helper…** in that device’s actions menu, then scan the code on the same phone. You can also select the device under **Mirror window** in the general Helper pairing dialog. Once screen sharing starts, the same Mac window displays the Helper stream. To return to ADB, connect and authorize the device, then choose **Switch to ADB** in the mirror’s **Mac Controls** menu. Finish any recording before switching to Helper.

The mirror uses the same toolbar as an ADB mirror. Use **Back**, **Home** and **Recent Apps** to navigate, **Phone Frame** to show the outline, or **Keep on Top** to float the window. Press **⇧⌘K** to open Mac Controls.

Tap **Stop sharing** in the Helper or close the Mac mirror window. If locking the phone ends sharing, unlock it locally and pair again. If a display rotation or fold pauses remote controls, pair again to resume them. The connection uses TLS on the local network. The QR code identifies the Mac and authorizes one session. The Helper streams frames in memory and discards them after use.

## Update amirror

Open the amirror menu in the macOS menu bar and choose **Check for Updates…**. When a newer version is available, the menu shows its version and lets you open the release notes. Turn on **Check for Updates Daily** to check in the background while amirror is running. This setting starts off and stays as you set it across launches.

For a direct download, choose **Open Updater…** to review and install the signed update in Sparkle. If you’re recording or have file transfers queued or running, finish those first, then choose **Resume Update…** in the amirror menu to install and relaunch. If you choose **Quit amirror** while the updater is active, the app asks you to confirm and tells you if an update you already accepted may install and reopen amirror. Quitting finalizes active recordings and interrupts queued or active transfers.

For a Homebrew installation running amirror 1.7 or later, choose **Install Update** in the update window. Finish active mirror sessions, recordings, transfers, or Helper pairing if prompted. After installation is verified, choose **Relaunch** to open the new version. To upgrade an earlier Homebrew installation to 1.7, run `brew upgrade --cask xiaolai/tap/amirror`.

## Mirror window

ADB mirroring uses the bundled tools and requires no Android app installation. Control-click the amirror Dock icon to bring an open phone mirror forward.

Press ⌘Q to close the focused window. The Dock icon disappears when the last window closes. Use **Quit amirror** in the menu bar icon menu to exit. If a file transfer is queued or running, amirror asks before interrupting it. Mirror feedback appears on the device’s card in **Devices**.

The native toolbar provides Back, Home, Recent Apps, All Apps and a frame toggle. All Apps depends on the Android launcher exposing an app drawer. New windows open with the frame hidden unless you have saved a frame style for that device. Click the phone icon to show the frame and its volume and power keys. The display area supports scrcpy shortcuts, gestures and drag and drop. Frame styles are original illustrations of device families. Choose a style, including no frame, in the device’s Mirror Settings.

New profiles use Follow active screen. For a Razr that identifies its outer panel, the app uses the reported hinge posture and panel metadata to select the cover when closed, including when the public Android display list omits it. When Android reports physical sizes for both Razr panels, their mirror windows use the same scale. The cover stays close to the inner screen’s width and becomes shorter when folded. On a foldable, the mirror can switch to a cover or inner display when Android reports one unambiguous active panel; a device may also reconfigure its existing logical display. The title area shows the reported posture when available. A pinned display or active recording stays on its chosen display. Android determines which cover-screen apps are available.

The main mirror toolbar also has **Keep on Top**, **Phone Screen Off / On**, and a **Keyboard** menu. The menu shows a checkmark beside the current input mode and is available from the toolbar overflow when space is tight. If inline composition is unavailable, focus the Android field and choose **Open Typing Panel…** from the **Keyboard** menu to compose in a separate window.

Full-device mirrors and separate app windows default to **Mac Input**. Click an Android text field and type with your usual macOS input source, including Pinyin or Shuangpin. Select candidates near the clicked field. Committing text replaces the phone’s shared clipboard and requests a paste on the mirrored display, even when automatic clipboard sharing is off. Other apps on that phone can see the clipboard contents where Android permits it, and clipboard sharing can sync them back to the Mac.

Press **Shift–Command–K** from a device mirror or a separate app window to open **Mac Controls**. Use the arrow keys and Return to choose a command, or Escape to close the menu. Choose **Keyboard → Focus Android Display** in a full-device mirror to return to the phone. In a separate app window, the shortcut opens the Keyboard menu directly. Mac Controls also makes volume and power available when the phone frame is hidden.

For password fields, games, and other fields that reject paste or need physical keys, switch to **Android Keys** from the **Keyboard** menu or the title-bar picker in a separate app window. Use the standard scrcpy keyboard or the Android on-screen keyboard, if available. Full-device mirrors and separate app windows remember their last mode independently.

## Text clipboard

While a mirror is open, copying text on that phone updates the Mac clipboard. To paste Mac text into Android, focus the receiving field in the mirror and press **Left ⌘V**. With multiple mirrors open, a copy on any mirrored phone can update the same Mac clipboard.

To send text without opening a mirror, use **Send Text…** from the target device’s actions menu. You can put the text on that phone’s clipboard or also request a paste into its focused field. The phone must be connected and authorized. To send from another Mac app, enable **Use ⌃⌥⌘V to Copy Mac Text to This Device** for one target phone. The shortcut reads and sends text only when pressed. Disable automatic text sharing for individual phones in **Mirror Settings**. Close separate app windows and finish recordings before changing that setting.

**Copy Mac Image…** is a separate, explicit action. It can install an optional Android 10+ helper on the device you select. Copy a screenshot or image on the Mac, send it, then paste in an Android app that accepts images. The source image must be at most 24 MiB, 4096 pixels per side, and 12 megapixels total. The converted PNG must also fit within 8 MiB. If it exceeds that limit, resize the image on the Mac and copy it again. The helper limits a published image’s availability to one hour and removes older images upon replacement.

## Device actions

The menu beside each phone includes:

- **Mirror Settings** to select an Android display, quality preset, frame rate limit, audio forwarding and automatic reconnection. Protected content and permissions depend on the phone. Audio forwarding requires a compatible Android version and app. External and cover displays must be available to Android's display service.
- **Keep phone screen awake while mirroring** in Mirror Settings is off by default. Enable it to extend the phone’s idle timeout, even on battery, the next time the full-device mirror opens. You can still turn the screen off manually. Android policy can limit the timeout, and scrcpy restores the previous timeout when the session ends.
- **Save Screenshot** to write a PNG, or **Record Screen** to choose an MP4 destination. Use **Stop Recording** to finalize the file. A recording ends if the connection drops.
- **Transfer Files** opens shared storage, Camera Photos, Screenshots and Downloads. Select files or folders and send, save or drag them between Android and Finder. The transfer queue shows individual outcomes and supports stopping and retrying failures. Existing destination entries are protected. Dropping an APK on the mirror itself requests app installation.
- **Apps on [device] → Browse Apps…** searches app names or package IDs. Star an app to keep it in that device’s menu. **Open on Phone** opens and focuses the mirror. **Separate Window** requests a virtual display; if Android rejects the request, Mirror tries the phone display. Virtual app windows run without audio.
- **Android Notifications…** configures alerts for the chosen phone while ADB is connected and the main mirror is closed. Installation of the optional Android 12+ helper, Android notification access, macOS alert permission and selection of source apps are explicit steps. Replies have their own switch and require an eligible Android notification.
- Automatic recovery can reopen an interrupted mirror when the same device returns. Deliberately closing a mirror ends the session.

## Import Apple passwords on Android

For a phone using Google Password Manager, use **Import Passwords…** in the amirror toolbar on the Mac. Export the desired logins in Apple Passwords using the File menu, then use the Google Password Manager button. In the browser, confirm the Google Account used on your phone, select **Import** and choose the CSV. Delete the plaintext export after import. Google syncs the imported passwords to that account’s devices. Later edits in Apple Passwords require another import. This path works without ADB or an Android companion.

## Build and distribution

Verify the Rust core and SwiftPM macOS app with `cargo test --workspace` (or `cargo test --workspace --no-default-features` on machines without static `libopus.a`) and `scripts/verify-apple.sh` (if invoking SwiftPM directly instead of `scripts/verify-apple.sh`, run `cargo build --release -p amirror-ffi` first — adding `--no-default-features` without static `libopus.a` — before setting `AMIRROR_CORE_LIB="$PWD/target/release/libamirror_core.dylib"` so live core integration tests are not silently skipped). Run `scripts/package-macos.sh` on macOS to package a universal bundle. Prerequisites are Xcode (with Swift 6 and Icon Composer support), Rust with the `aarch64-apple-darwin` and `x86_64-apple-darwin` targets, JDK 21, Android SDK platforms 34/35, and build-tools 35/36 (because `scripts/package-macos.sh` invokes the tracked `android/build-helpers.sh` unconditionally in a standard checkout), and optionally static `libopus.a` per architecture (set `AMIRROR_REQUIRE_OPUS=1` to fail closed if missing; otherwise `audio_codec=raw` fallback is used). Android signing identities live outside the project; keep the contents of `ADB_MIRROR_ANDROID_SIGNING_DIR` (default `~/Library/Application Support/ADB Mirror Build/optional-helpers`) for updates.

The output directory defaults to `dist`. `scripts/package-macos.sh` builds universal `libamirror_core.dylib` and SwiftPM `AmirrorMac`, bundles verified `adb` and `scrcpy-server`, embeds `Sparkle.framework` when present (required via `AMIRROR_REQUIRE_SPARKLE=1`, automatically enabled for signed/notarized builds), compiles `apps/apple/Resources/AppIcon.icon`, and emits **amirror.app**, **amirror.zip**, and the signed standalone **amirror-helper.apk**. Third-party notices and corresponding source archives ship in the application resources. The Helper's ZXing license and notices ship inside the APK.

The default build is ad-hoc signed for local use. A downloaded copy can trigger Gatekeeper. For public distribution, build with the publisher's Developer ID Application identity in `ADB_MIRROR_SIGN_IDENTITY`, and set `ADB_MIRROR_NOTARY_PROFILE` to the selected Apple notarytool Keychain profile. The build waits for acceptance, staples the ticket, checks Gatekeeper and repackages the app.

[Android wireless debugging](https://developer.android.com/tools/adb#wireless) · [scrcpy project and device requirements](https://github.com/Genymobile/scrcpy)

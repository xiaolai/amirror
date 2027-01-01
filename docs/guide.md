# aMirror User Guide

Mirror and control multiple Android phones, tablets, or emulators locally over USB or Wi-Fi—with zero cloud relay. Each device gets its own window and persistent settings keyed by hardware serial (`ro.serialno`).

## Install and connect

### macOS installation

aMirror runs on macOS 14 or later as a universal binary (`arm64` and `x86_64`). Install via Homebrew (`brew install --cask xiaolai/tap/amirror`) or download `amirror-VERSION.zip` from [GitHub Releases](https://github.com/xiaolai/amirror/releases/latest), unzip it, and drag **aMirror** into **Applications**. `adb`, `scrcpy-server`, and `amirror-clipboard-agent.jar` are bundled inside the app.

### USB ADB

1. Enable **Developer options → USB debugging** on Android.
2. Connect a data-capable USB cable, unlock the phone, and approve the Mac's debugging key.
3. Click **Mirror** next to the device in **Devices** (or switch mirrors from the menu bar icon).

Core ADB mirroring, audio, input, Phone Camera, virtual displays, capture, and file transfers require **no Android APK**.

### Wireless ADB

Open **Connect Wi-Fi…** (**⇧⌘W**, or the toolbar button in **Devices** / menu bar):

- **ADB QR pairing (Android 11+):** Open **Developer options → Wireless debugging → Pair device with QR code** on the phone and scan the Mac's QR code. **Nearby** lists advertised devices, and **Pair with code** or manual `host:port` **Connect** are also available.
- **USB → Wi-Fi (`adb tcpip 5555`):** Switch a USB-connected phone onto Wi-Fi in one click for quick untethered debugging.
- **Saved endpoints (including Tailscale):** Save a reachable, authorized `host:port` endpoint under a friendly name to reconnect later—works over LAN or Tailscale.
- **Per-device `ro.serialno` profiles:** When Android reports a matching hardware serial, USB and Wi-Fi sessions merge under one profile so your video, audio, keyboard, and clipboard preferences follow the device instead of a transient IP address.

## Connect with the aMirror Android app

The optional unified **`amirror.apk`** (package ID `app.amirror`, self-signed, Android 10+; notifications require Android 12+) combines three capabilities in a single APK:

1. **ADB-less Wi-Fi Cast** — screen sharing and optional remote controls without Developer Options or debugging.
2. **Notification Mirroring & Inline Replies** (requires an online, authorized ADB connection) — privacy-safe alerts on macOS while the mirror window is closed.
3. **Desktop → Android Image Paste** (requires an online, authorized ADB connection) — explicit image clipboard uploads through `UploadProvider`.

### Wi-Fi Cast setup (no Developer Options)

1. Install `amirror-VERSION.apk` from the [same GitHub Release as your desktop app](https://github.com/xiaolai/amirror/releases/latest) on Android 10 or later. Turn off sideloading permission for your browser or file manager afterwards if you like.
2. Connect the Mac and phone to the same private local network (guest Wi-Fi networks often isolate clients).
3. **Optional — enable remote controls *before* starting screen sharing.** For clicks, drags, and navigation, open Android Accessibility settings, enable **aMirror remote controls**, and turn on **Allow controls for this session** in the aMirror Android app. On Android 13+, sideloaded APKs require one extra step first: open **App Info → ⋮ (top right) → Allow restricted settings**, then return to Accessibility settings. Enabling Accessibility after sharing begins will not upgrade an already-running view-only session.
4. On macOS, click the helper pairing icon (**⌘K**) to start the TLS listener and display a live pairing QR code. Allow Local Network access if macOS prompts. If an online ADB device is currently selected in **Devices**, the pairing session binds to that device's serial automatically.
5. On Android, open **aMirror**, tap **Scan pairing code**, scan the QR code, tap **Share screen**, and approve Android's screen-sharing prompt (choose the entire screen if offered and you want remote controls).

To end Wi-Fi Cast, tap **Stop sharing** on Android or click **Stop Listener** in the pairing sheet on macOS. Locking or turning off the phone screen **pauses** transmission and resumes when unlocked while projection remains active—always tap **Stop sharing** when you want to terminate a session. To return to ADB mirroring afterwards, ensure the device is connected and authorized over ADB and start its mirror from **Devices**.

Cast sessions run over TLS (P-256 certificate pinned via the QR code) on your local network; each QR code authorizes one session, and frames are streamed in memory and discarded after use. Use the phone directly for permission prompts, protected screens, and password entry.

## Mirror window, gestures, and Phone Camera

### Toolbar and navigation

The mirror toolbar offers **Back** (`⌘[`), **Home** (`⇧⌘H`), **Recents** (`⇧⌘O`), **All Apps** (when supported by the launcher), **Phone Frame**, **Keep on Top**, **Screen Off**, and the **Keyboard** menu. Right-click inside the canvas for **Back** and middle-click for **Home**.

### Trackpad gestures

When **Trackpad Gestures** is enabled in Settings, the mirror supports:

- Two-finger pinch and rotate gestures.
- Two-finger double-tap to zoom.
- Three-finger swipe or `⌥`+two-finger scroll for navigation (Back, Home, Recents, and notification shade).

### Keyboard shortcuts

Direct menu shortcuts work without showing a phone frame: **Volume Up/Down** (`⌥⌘↑` / `⌥⌘↓`), **Mute Volume** (`⌃⌘M`), **Mute Mirror Audio** (`⌥⌘M`), **Power / Lock** (`⌃⌘P`), **Show Notifications** (`⇧⌘N`), **Collapse Panels** (`⇧⌘L`), **Rotate Device** (`⇧⌘R`), **Reconnect Device** (`⌘R`), **Zoom In/Out** (`⌘=` / `⌘-`), **Actual Size** (`⌘0`), **Fit Window** (`⌘9`), and **Open URL on Phone…** (`⇧⌘U`).

### Video codecs, Screen Off, and capture

- **H.264 / H.265 (HEVC):** Choose H.264 for broad compatibility or H.265/HEVC for efficiency in Settings, alongside quality presets (**Low Latency**, **Balanced**, **High Detail**) and frame rates (**30**, **60**, or **120 fps**).
- **Screen Off (`-S`) and close behavior:** Toggle **Turn Phone Screen Off While Mirroring** to keep the phone display dark while working on your Mac, and **Turn Phone Screen Off on Disconnect** (`power_off_on_close`) to sleep the display when closing the mirror. **Keep Phone Screen Awake** extends the idle timeout while mirroring (restored on exit).
- **Screenshots and MP4 recording:** Save a PNG with **⇧⌘S**, copy a screenshot directly to your Mac clipboard with **⇧⌘C**, or start/stop MP4 recording with **⇧⌘E**. Mid-session recordings use GOP-cached fMP4 and finalize cleanly when stopped.

### Phone Camera (**⇧⌘V**)

Choose **Device → Open Phone Camera** (**⇧⌘V**, or the camera button on a device card) to stream the phone's rear or front camera in a dedicated window with flip, rear torch, snapshot, record, and keep-on-top controls.

### Flex Virtual Display and Foldables

Open compatible Android apps in separate resizable **Flex Virtual Display** windows that resize cleanly with the Mac window. On supported foldables, new profiles default to **Follow active screen**, switching between cover and inner panels automatically when Android reports an unambiguous active display (pinned displays and active recordings stay locked to their chosen panel).

## Audio

On Android 13–17, aMirror defaults to **Playback (App Audio, Default)**, capturing app audio directly and avoiding Android's separate `remote_submix` volume quirks. Choose from:

- **Playback (App Audio, Default)** — captures app audio cleanly on Android 13+.
- **Playback + Phone Speaker (Dup)** — forwards app audio to your desktop while keeping sound playing on the phone speaker.
- **Device Output (Legacy)** — automatic fallback on Android `<13`, and selectable manually when desired.
- **Microphone** — forwards the Android microphone stream.

Each mirror window supports independent mute (`⌥⌘M`) and volume control with automatic audio route-change recovery.

## Keyboard, IME, and privacy-first clipboard

### Direct Hardware Keyboard vs. macOS IME

Mirror windows default to **Direct Hardware Keyboard (Recommended)**, forwarding physical keystrokes directly over UHID (with SDK keycode fallback) without IME processing for games, shortcuts, and passwords.

When you want to compose CJK text with macOS input sources (such as Simplified Pinyin or Shuangpin), switch the **Keyboard** picker to **macOS IME (Text & Paste)**. Committed text uses the Android clipboard to paste into the focused field. Use **Open Typing Panel…** from the **Keyboard** menu if inline composition is unavailable in a particular app.

### Privacy-first text clipboard (`IS_SENSITIVE`)

During ADB mirroring, aMirror starts the bundled transient **`amirror-clipboard-agent.jar`** on the device to check Android's `IS_SENSITIVE` flag so clips marked sensitive by the source app are excluded from automatic sync. Because Android defaults that flag to false when omitted, passwords copied by apps as unmarked plain text can still sync—set clipboard mode to **Off** or disable **Auto-Receive Clipboard on This Device** when handling sensitive credentials.

- Select **Off**, **Text Only**, or **Text & Images** under **Settings → Clipboard**, and toggle **Auto-Receive Clipboard on This Device** per device.
- Paste Mac text into Android with **⌘V**, or use **Send Text…** from a device's menu without opening a mirror.
- Press **⌃⌥⌘V** (when enabled for a target device) to send current Mac clipboard text explicitly on demand.

### Desktop → Android Image Paste (requires ADB)

Installing `amirror.apk` alone is not sufficient—**Send Image** requires an **online, authorized ADB device** selected in aMirror and **Text & Images** selected under **Settings → Clipboard**. Click **Send Image** (in Settings or the device menu) to publish the image currently on your Mac clipboard through `UploadProvider`, then paste in an Android app that accepts images. Source images may be up to 24 MiB, 4096 px per side, and 12 MP total (converted PNG up to 8 MiB). Published images automatically expire after one hour and replace older entries.

## Files, apps, and notifications

- **Files and drag-and-drop:** Open **Transfer Files** to browse shared storage, Photos, Screenshots, and Downloads, send or save files and folders with progress/retry controls, and drag-and-drop files or media onto a mirror window (pushes to `/sdcard/Download/`). Dropping an `.apk` onto a mirror window installs it on the device.
- **Apps:** Open **Apps on [device] → Browse Apps…** to search by name or package ID, star favorites, launch on the phone display, or open in a separate Flex Virtual Display window (virtual app windows run without audio).
- **Android Notifications (Android 12+, requires ADB):** Configure alerts in **Settings → Notifications** using the unified `amirror.apk` (`MirrorListener` + `BridgeProvider` v2). Requires an **online, authorized ADB device** selected in aMirror, Android notification listener access enabled for aMirror, macOS notification permission, a nonempty comma-separated **Allowed Packages** list, and the main mirror window closed. Notification titles and bodies stay off the poll path, and inline replies require explicit opt-in. See [Android notifications](notifications.md).
- **Migrating Apple Passwords to Android:** Outside aMirror, export logins to CSV from Apple Passwords, open Google Password Manager in a browser under the Google Account used on your phone, import the CSV, and delete the plaintext export immediately afterwards. No ADB or `amirror.apk` is needed.

## Windows 11 and Linux

aMirror shares one Rust core (`amirror-core` / `amirror-ffi`) across all desktop shells:

- **Windows 11 (`x64` & `ARM64`, WinUI 3 / .NET 9):** Package with `scripts/package-windows.ps1` (supports `-Platform x64` or `-Platform ARM64`, verifying PE architecture, static CRT `+crt-static` `amirror_core.dll`, all 31 C-ABI exports, and `SHA256SUMS.txt`). Includes Media Foundation H.264/HEVC decode, D3D11/DXGI `SwapChainPanel`, static `opus 1.6.1` + WASAPI 48 kHz stereo audio, Win32 IME, privacy-filtered clipboard listener, file transfers, and tray icon. See [Windows Capability Matrix](../apps/windows/CAPABILITY_MATRIX.md).
- **Linux (`x86_64`, GNOME GTK4 / Libadwaita & KDE Qt6 / Kirigami):** Package with `scripts/package-linux.sh` to build `libamirror_core.so`, the zero-toolkit `amirror` desktop launcher, `amirror-gtk`, `amirror-qt`, tarball, optional AppImage, and `SHA256SUMS.txt`. Uses FFmpeg 9 (`libavcodec >= 63`, VA-API + CPU BGRA fallback), PipeWire audio hook, shared `VideoRhiPipeline`, Wayland clipboard privacy policy, `Send Text`, `Send Image` wiring, and `Transfer Files`. Place the unified APK alongside the binary (for example, `~/.local/share/amirror/amirror.apk`), in `/usr/share/amirror/amirror.apk`, or point `AMIRROR_APK_PATH` to it so **Send Image** can find it. See [Linux Capability Matrix](../apps/linux/CAPABILITY_MATRIX.md).

## Update aMirror

Open the aMirror menu bar icon and choose **Check for Updates…** (powered by Sparkle 2.10.1 with EdDSA signature verification for direct downloads). **Check for Updates Daily** is optional and off by default. Finish active recordings or file transfers before installing a direct update; choose **Resume Update…** once ready.

For Homebrew installs, the update window checks for a newer version and displays the command to upgrade:

```sh
brew upgrade --cask xiaolai/tap/amirror
```

Linux updates are managed by your system package manager or archive install; Windows WinGet/App Installer manifests live under `packaging/winget/`.

## Build from source

### macOS prerequisites

- Xcode with Swift 6, macOS SDK `>= 26.0` (deployment target `14.0`), and Icon Composer support (`actool`).
- Rust with `aarch64-apple-darwin` and `x86_64-apple-darwin` targets.
- Static `libopus.a` for **both** `arm64` and `x86_64` (set `AMIRROR_REQUIRE_OPUS=1` to fail closed if either architecture is missing; without it, audio falls back to raw PCM).
- JDK 21, **Gradle 8.14.3+** (or set `GRADLE_BIN`, since the repository has no Gradle wrapper), Android SDK platforms 34/35, and build-tools 35/36 for building the bundled `amirror.apk` and `amirror-clipboard-agent.jar`.

### Verify and package

```sh
cargo test --workspace
bash android/build-helpers.sh --verify
scripts/verify-apple.sh
AMIRROR_REQUIRE_OPUS=1 scripts/package-macos.sh
```

`scripts/package-macos.sh` builds universal `libamirror_core.dylib` and `AmirrorMac`, bundles verified `adb`, `scrcpy-server`, `Sparkle.framework` (required for signed/notarized builds or `AMIRROR_REQUIRE_SPARKLE=1`), `amirror.apk`, `amirror-clipboard-agent.jar`, third-party notices/source archives, and the compiled `AppIcon.icon`, emitting `dist/aMirror.app`, `dist/amirror.zip`, and standalone `dist/amirror.apk`.

For public macOS releases, set `ADB_MIRROR_SIGN_IDENTITY="Developer ID Application: XIAOLAI LI (G5AR6VCNMA)"` (`scripts/package-macos.sh` rejects disallowed identities such as `PANDO K.K.`, `HANDO K.K.`, and `Y53RSUA3SM` unless overridden) and pass your Apple `notarytool` Keychain profile in `ADB_MIRROR_NOTARY_PROFILE`. Keep the Android keystore directory (`ADB_MIRROR_ANDROID_SIGNING_DIR`, default `~/Library/Application Support/ADB Mirror Build/optional-helpers`, containing `signing.p12` and `password`) intact across releases so updates install cleanly over prior APKs.

[Android wireless debugging](https://developer.android.com/tools/adb#wireless) · [scrcpy project](https://github.com/Genymobile/scrcpy) · [Sparkle release process](sparkle-releases.md)

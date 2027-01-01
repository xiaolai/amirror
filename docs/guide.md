# aMirror User Guide

Mirror and control multiple Android phones, tablets, or emulators locally over USB or Wi-Fi—with zero cloud relay. Each device gets its own window and persistent settings keyed by hardware serial (`ro.serialno`).

## Install and connect

### macOS installation

aMirror runs on macOS 14 or later as a universal binary (`arm64` and `x86_64`). Install via Homebrew (`brew install --cask xiaolai/tap/amirror`) or download `amirror-VERSION.zip` (and `SHA256SUMS.txt`) from [GitHub Releases](https://github.com/xiaolai/amirror/releases/latest), unzip it, and drag **aMirror** into **Applications**. `adb`, `scrcpy-server`, and `amirror-clipboard-agent.jar` are bundled inside the app.

> **Upgrading from `v1.8.3` or `v1.8.4`:** In `v1.8.5`, macOS code signing moved to `Developer ID Application: XIAOLAI LI (G5AR6VCNMA)`. Because Sparkle rejects updates signed by a different Apple Team ID, users on `v1.8.3`/`v1.8.4` must perform a one-time manual upgrade via `brew upgrade --cask xiaolai/tap/amirror` or by replacing `/Applications/aMirror.app` with the archive from GitHub Releases. Subsequent `v1.8.5+` updates continue seamlessly via Sparkle or Homebrew.

### USB ADB

1. Enable **Developer options → USB debugging** on Android.
2. Connect a data-capable USB cable, unlock the phone, and approve the Mac's debugging key.
3. Click **Mirror** next to the device in **Devices** (or switch mirrors from the menu bar icon).

Core ADB mirroring, audio, input, Phone Camera, virtual displays, capture, and file transfers require **no Android APK**.

### Wireless ADB

Open **Connect Wi-Fi…** (**⇧⌘W**, or the Wi-Fi button in the **Devices** toolbar / menu bar):

- **ADB QR pairing (Android 11+):** Open **Developer options → Wireless debugging → Pair device with QR code** on the phone and scan the Mac's QR code. **Nearby** lists advertised devices, and **Pair with code** or manual `host:port` **Connect** are also available.
- **USB → Wi-Fi (`adb tcpip 5555`):** Switch a USB-connected phone onto Wi-Fi in one click for quick untethered debugging.
- **Saved endpoints (including Tailscale):** Save a reachable, authorized `host:port` endpoint under a friendly name to reconnect later—works over LAN or Tailscale.
- **Per-device `ro.serialno` profiles:** When Android reports a matching hardware serial, USB and Wi-Fi sessions merge under one profile so your video, audio, keyboard, and clipboard preferences follow the device instead of a transient IP address.

## Connect with the aMirror Android app

The optional unified **`amirror.apk`** (package ID `app.amirror`, self-signed, Android 10+; notifications require Android 12+) combines three capabilities in a single APK:

1. **ADB-less Wi-Fi Cast** — screen sharing and optional remote controls without Developer Options or debugging.
2. **Notification Mirroring & Inline Replies** (requires an online, authorized ADB connection) — privacy-safe alerts on macOS while the mirror window is closed.
3. **Desktop → Android Image Paste** (requires an online, authorized ADB connection) — explicit image clipboard uploads through `UploadProvider`.

### Verifying `amirror.apk`

Official `amirror.apk` releases are self-signed with the publisher's persistent keystore so updates install over previous versions. Verify the signing certificate before installing:

```sh
apksigner verify --print-certs amirror-VERSION.apk
```

Confirm `Signer #1 certificate SHA-256 digest` matches:

```text
3fb467bac0bb9d347fd11dd3f04ddaaec99349905c5050b8475dfa428ab7b551
```

See [SECURITY.md](../SECURITY.md#verifying-official-artifacts) for full artifact verification details.

### Wi-Fi Cast setup (no Developer Options)

1. Install `amirror-VERSION.apk` from the [same GitHub Release as your desktop app](https://github.com/xiaolai/amirror/releases/latest) on Android 10 or later. Turn off sideloading permission for your browser or file manager afterwards if you like.
2. Connect the Mac and phone to the same private local network (guest Wi-Fi networks often isolate clients).
3. **Optional — enable remote controls *before* starting screen sharing.** For clicks, drags, and navigation, open Android Accessibility settings, enable **aMirror remote controls**, and turn on **Allow controls for this session** in the aMirror Android app. On Android 13+, sideloaded APKs require one extra step first: open **App Info → ⋮ (top right) → Allow restricted settings**, then return to Accessibility settings. Enabling Accessibility after sharing begins will not upgrade an already-running view-only session.
4. On macOS, click **Pair Helper…** (**⌘K**, the `+` button in **Devices**) to start the TLS listener and display a live pairing QR code. Allow Local Network access if macOS prompts. If an online ADB device is currently selected in **Devices**, the pairing session binds to that device's serial automatically.
5. On Android, open **aMirror**, tap **Scan pairing code**, scan the QR code, tap **Share screen**, and approve Android's screen-sharing prompt (choose the entire screen if offered and you want remote controls).

To end Wi-Fi Cast, tap **Stop sharing** on Android or click **Stop Listener** in the pairing sheet on macOS. Locking or turning off the phone screen **pauses** transmission and resumes when unlocked while projection remains active—always tap **Stop sharing** when you want to terminate a session. To return to ADB mirroring afterwards, ensure the device is connected and authorized over ADB and start its mirror from **Devices**.

Cast sessions run over TLS (P-256 certificate pinned via the QR code) on your local network; each QR code authorizes one session, and frames are streamed in memory and discarded after use. Use the phone directly for permission prompts, protected screens, and password entry.

## Mirror window, gestures, and Phone Camera

### Toolbar and navigation

The mirror window toolbar provides **Back**, **Home**, **Recents**, **Record** (switches to **Stop** while recording), **Mute** (switches to **Unmute** when muted), **Screen Off**, **Fit**, and **Pin**. In Phone Camera mode, the toolbar provides **Flip**, **Torch**, **Record**, **Snapshot**, and **Pin**. Right-click inside the canvas for **Back** and middle-click for **Home**.

### Trackpad gestures

When **Trackpad Gestures** is enabled in Settings, the mirror supports:

- Two-finger pinch and rotate gestures.
- Two-finger double-tap to zoom.
- Three-finger swipe or `⌥`+two-finger scroll for navigation (Back, Home, Recents, and notification shade).

### Keyboard shortcuts

Direct menu shortcuts work from the menu bar: **Pair Helper…** (`⌘K`), **Connect Wi-Fi…** (`⇧⌘W`), **Apps…** (`⇧⌘A`), **Files…** (`⇧⌘F`), **Back** (`⌘[`), **Home** (`⇧⌘H`), **Recents** (`⇧⌘O`), **Show Notifications** (`⇧⌘N`), **Collapse Panels** (`⇧⌘L`), **Volume Up/Down** (`⌥⌘↑` / `⌥⌘↓`), **Mute Volume** (`⌃⌘M`), **Mute Mirror Audio** (`⌥⌘M`), **Power / Lock** (`⌃⌘P`), **Rotate Device** (`⇧⌘R`), **Reconnect Device** (`⌘R`), **Take Screenshot** (`⇧⌘S`), **Copy Screenshot** (`⇧⌘C`), **Record Screen** (`⇧⌘E`), **Open Phone Camera** (`⇧⌘V`), **Open URL on Phone…** (`⇧⌘U`), **Zoom In/Out** (`⌘=` / `⌘-`), **Actual Size** (`⌘0`), and **Fit Window to Screen** (`⌘9`).

### Video codecs, Screen Off, and capture

- **H.264 / H.265 (HEVC):** Choose **H.264 (Compatible)** or **H.265 (HEVC)** in Settings, alongside **Video Quality** presets (**Low Latency**, **Balanced**, **High Detail**) and **Frame Rate** (**30**, **60**, or **120 fps**).
- **Screen Off and close behavior:** Toggle **Turn Phone Screen Off While Mirroring** to keep the phone display dark while working on your Mac, and **Turn Phone Screen Off on Disconnect** to sleep the display when closing the mirror. **Keep Phone Screen Awake** extends the idle timeout while mirroring (restored on exit).
- **Screenshots and MP4 recording:** Save a PNG with **⇧⌘S**, copy a screenshot directly to your Mac clipboard with **⇧⌘C**, or start/stop MP4 recording with **⇧⌘E** (or the **Record** toolbar button). Mid-session recordings use GOP-cached fMP4 and finalize cleanly when stopped.

### Phone Camera (**⇧⌘V**)

Choose **Device → Open Phone Camera** (**⇧⌘V**, or the camera button on a device card) to stream the phone's rear or front camera in a dedicated window with **Flip**, **Torch**, **Record**, **Snapshot**, and **Pin** toolbar controls.

### Flex Virtual Display and Foldables

Open compatible Android apps in separate resizable **Flex Virtual Display** windows via **Apps…** (**⇧⌘A**) → **Virtual Display** (or launch on the main display with **Open on Phone**). On supported foldables, new profiles default to following the active screen automatically when Android reports an unambiguous active display (pinned displays and active recordings stay locked to their chosen panel).

## Audio and walk-away watchdog

On Android 13–17, aMirror defaults to **Playback (App Audio, Default)**, capturing app audio directly and avoiding Android's separate `remote_submix` volume quirks. Choose from:

- **Playback (App Audio, Default)** — captures app audio cleanly on Android 13+.
- **Playback + Phone Speaker (Dup)** — forwards app audio to your desktop while keeping sound playing on the phone speaker.
- **Device Output (Legacy)** — automatic fallback on Android `<13`, and selectable manually when desired.
- **Microphone** — forwards the Android microphone stream.

Each mirror window supports independent mute (**Mute** toolbar button or `⌥⌘M`) and volume control with automatic audio route-change recovery.

**Walk-away, sleep, and crash watchdog:** Every ADB mirror session launches `scrcpy-server` under a device-side heartbeat watchdog (**2-second** host heartbeat, **10-second** silence timeout). Tolerates brief Wi-Fi blips (~8s), and automatically terminates remote `scrcpy-server` processes if the connection drops, your Mac goes to sleep (lid close), or the desktop process crashes—preventing phone audio from staying trapped or silently routed to a dead session.

## Keyboard, IME, and privacy-first clipboard

### Direct Hardware Keyboard vs. macOS IME

Mirror windows default to **Direct Hardware Keyboard (Recommended)**, forwarding physical keystrokes directly over UHID (with SDK keycode fallback) without IME processing for games, shortcuts, and passwords.

When you want to compose CJK text with macOS input sources (such as Simplified Pinyin or Shuangpin), switch **Keyboard Input** in Settings to **macOS IME (Text & Paste)**. Committed text uses the Android clipboard to paste into the focused field.

### Privacy-first text clipboard (`IS_SENSITIVE`)

During ADB mirroring, aMirror starts the bundled transient **`amirror-clipboard-agent.jar`** on the device to check Android's `IS_SENSITIVE` flag so clips marked sensitive by the source app are excluded from automatic sync. Because Android defaults that flag to false when omitted, passwords copied by apps as unmarked plain text can still sync—set **Sync Mode** to **Off** or disable **Auto-Receive Clipboard on This Device** when handling sensitive credentials.

- Select **Off**, **Text Only**, or **Text & Images** under **Settings → Clipboard**, and toggle **Auto-Receive Clipboard on This Device** per device.
- Paste Mac text into Android with **⌘V**, or use **Send Text…** from a device's **…** menu or **Device** menu without opening a mirror.
- Use **Get Clipboard Content** from a device's **…** menu or **Device** menu while mirroring is active.

### Desktop → Android Image Paste (requires ADB)

Installing `amirror.apk` alone is not sufficient—**Send Image** requires an **online, authorized ADB device** selected in aMirror and **Text & Images** selected under **Settings → Clipboard**. Click **Send Image** (in Settings) or **Send Image Clipboard** (in the **Device** or device **…** menu) to publish the image currently on your Mac clipboard through `UploadProvider`, then paste in an Android app that accepts images. Source images may be up to 24 MiB, 4096 px per side, and 12 MP total (converted PNG up to 8 MiB). Published images automatically expire after one hour and replace older entries.

## Files, apps, and notifications

- **Files and drag-and-drop:** Open **Files…** (**⇧⌘F**) to browse `/sdcard/`, **Open** folders, **Push…** local files, **Pull** files to your Mac, or cancel active transfers. Drag-and-drop files or media onto a mirror window (pushes to `/sdcard/Download/`). Dropping an `.apk` onto a mirror window installs it on the device.
- **Apps:** Open **Apps…** (**⇧⌘A**) to search installed apps, launch on the phone display with **Open on Phone**, or open in a separate resizable window with **Virtual Display** (virtual app windows run without audio).
- **Android Notifications (Android 12+, requires ADB):** Configure alerts in **Settings → Notifications** using the unified `amirror.apk` (`MirrorListener` + `BridgeProvider` v2). Requires an **online, authorized ADB device** selected in aMirror, Android Notification Access enabled for aMirror (shortcut button available directly inside `amirror.apk`), macOS notification permission, a nonempty comma-separated **Allowed Packages (comma-separated)** list, and the main mirror window closed. Notification titles and bodies stay off the poll path, and inline replies require explicit opt-in. See [Android notifications](notifications.md).
- **Migrating Apple Passwords to Android:** Outside aMirror, export logins to CSV from Apple Passwords, open Google Password Manager in a browser under the Google Account used on your phone, import the CSV, and delete the plaintext export immediately afterwards. No ADB or `amirror.apk` is needed.

## Help, Diagnostics, and Reset

Every desktop shell includes built-in troubleshooting, redacted diagnostics export, and safe settings reset:

- **macOS:** **Help → aMirror User Guide**, **Help → Troubleshooting & Shortcuts…**, and **Help → Export Diagnostics…** (writes a redacted `.txt` file scrubbing IPs, serials, pairing URLs, tokens, hex digests, and home directory paths). **Settings → Reset All Settings…** resets video, audio, keyboard, clipboard, notification, and general preferences plus per-device overrides while keeping saved Wi-Fi endpoints and trusted Helpers.
- **Windows 11:** **Help** page provides **Troubleshooting**, shortcuts, **Export Diagnostics**, and **Reset Settings**.
- **Linux (GNOME & KDE):** **Settings** / **Help & Troubleshooting** provides **Export Diagnostics…** and **Reset…** / **Reset Settings…** with confirmation.

## Windows 11 and Linux (Preview)

aMirror shares one Rust core (`amirror-core` / `amirror-ffi`) across all desktop shells:

- **Windows 11 (`x64` & `ARM64`, WinUI 3 / .NET 9):** Package with `scripts/package-windows.ps1` (`-Platform x64` or `-Platform ARM64`, verifying PE architecture for both `Amirror.Windows.exe` and `amirror_core.dll`, static CRT `+crt-static`, all 31 C-ABI exports, notices, optional runtime payloads, and non-clobbering `SHA256SUMS.txt`). Includes Media Foundation H.264/HEVC decode, D3D11/DXGI `SwapChainPanel`, static `opus 1.6.1` + WASAPI 48 kHz stereo audio, Win32 IME, privacy-filtered clipboard listener, file transfers, Help/Diagnostics/Reset, and tray icon. Live handset streaming remains hardware-pending. See [Windows Capability Matrix](../apps/windows/CAPABILITY_MATRIX.md).
- **Linux (`x86_64`, GNOME GTK4 / Libadwaita & KDE Qt6 / Kirigami):** Package with `scripts/package-linux.sh` to build `libamirror_core.so`, the zero-toolkit `amirror` desktop launcher, `amirror-gtk`, `amirror-qt`, tarball, optional AppImage, notices, optional runtime payloads (`share/amirror/`), and `SHA256SUMS.txt`. Uses FFmpeg 9 (`libavcodec >= 63`, VA-API + CPU BGRA fallback), PipeWire audio hook, shared `VideoRhiPipeline`, Wayland clipboard privacy policy, `Send Text`, `Send Image` wiring, Help/Diagnostics/Reset, and file transfer. Live hardware H.264/HEVC FFmpeg 9 decode and Opus `playback` PCM are verified on Android 17 (out-of-repo Track 1A manual handset run); live PipeWire speaker output, file transfer, and `Send Image` await separate handset verification, while **Notifications** remain `PHASE-2` (disabled in both Linux shells). See [Linux Capability Matrix](../apps/linux/CAPABILITY_MATRIX.md).

## Update aMirror

Open the aMirror menu bar icon (or **aMirror → Check for Updates…**) to check for updates (powered by Sparkle 2.10.1 with EdDSA signature verification for direct downloads). **Check for Updates Daily** is optional and off by default. Finish active recordings or file transfers before installing a direct update; choose **Resume Update…** once ready.

For Homebrew installs, the update window checks for a newer version and displays the command to upgrade:

```sh
brew upgrade --cask xiaolai/tap/amirror
```

Linux updates are managed by your system package manager or archive install; Windows WinGet/App Installer manifest templates live under `packaging/winget/`.

## Build from source

### macOS prerequisites

- Xcode with Swift 6, macOS SDK `>= 26.0` (deployment target `14.0`), and Icon Composer support (`actool`).
- Rust with `aarch64-apple-darwin` and `x86_64-apple-darwin` targets.
- Static `libopus.a` for **both** `arm64` and `x86_64` (set `AMIRROR_REQUIRE_OPUS=1` to fail closed if either architecture is missing; without it, audio falls back to raw PCM).
- JDK 21, **Gradle 8.14.3+** (or set `GRADLE_BIN`, since the repository has no Gradle wrapper), Android SDK API 35, and Build-Tools `36.0.0` for building the bundled `amirror.apk` and `amirror-clipboard-agent.jar`.

### Verify and package

```sh
node scripts/sync-version.mjs --check
node scripts/gen-protocol.mjs --check
node scripts/check-shell-budgets.mjs
cargo test --workspace --locked
bash android/build-helpers.sh --verify
scripts/verify-apple.sh
AMIRROR_REQUIRE_OPUS=1 scripts/package-macos.sh
```

`scripts/package-macos.sh` builds universal `libamirror_core.dylib` and `AmirrorMac`, bundles verified `adb`, `scrcpy-server`, `Sparkle.framework` (required for signed/notarized builds or `AMIRROR_REQUIRE_SPARKLE=1`), `amirror.apk`, `amirror-clipboard-agent.jar`, third-party notices, and the compiled `AppIcon.icon`, emitting `dist/aMirror.app`, `dist/amirror.zip`, optional `dist/amirror.apk`, and `dist/SHA256SUMS.txt`.

For public macOS releases, set `ADB_MIRROR_SIGN_IDENTITY="Developer ID Application: XIAOLAI LI (G5AR6VCNMA)"` (`scripts/package-macos.sh` rejects specific disallowed legacy identities unless explicitly overridden; `packaging/generate-appcast.py` enforces the publisher team when building the appcast) and pass your Apple `notarytool` Keychain profile in `ADB_MIRROR_NOTARY_PROFILE` (for example `<your-notarytool-profile>`). Keep your Android keystore directory (`ADB_MIRROR_ANDROID_SIGNING_DIR`, containing `signing.p12` and `password`) intact across releases so updates install cleanly over prior APKs.

[Android wireless debugging](https://developer.android.com/tools/adb#wireless) · [scrcpy project](https://github.com/Genymobile/scrcpy) · [Sparkle release process](sparkle-releases.md)

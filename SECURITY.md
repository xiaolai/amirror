# Security Policy

## Threat Model & Local-Only Architecture

aMirror is designed for **direct, local-only** communication between your desktop and your Android device over USB, private LAN, or a private VPN such as Tailscale.

- **No cloud relay, account system, or telemetry:** Video, audio, input, clipboard content, notifications, and files never pass through aMirror-operated servers.
- **Session-pinned Wi-Fi Cast:** ADB-less Helper Cast runs over TLS with a P-256 certificate fingerprint pinned via the single-session pairing QR code. Video frames are decoded in memory and discarded after presentation. Remote control injection is blocked unless the user explicitly enables Accessibility remote controls and session approval on Android.
- **Remote teardown & watchdog:** ADB mirror sessions attach a heartbeat watchdog (`2s` interval, `10s` silence timeout) so `scrcpy-server` terminates on Android after disconnect, host sleep, or crash.
- **Privacy-safe notifications:** Notification titles and bodies are kept off the poll path; desktop alerts display only the app name and a generic body (`New notification on Android`). Inline replies require explicit opt-in and Android-side token validation with a 120-second TTL.

## Clipboard Privacy Boundary (`IS_SENSITIVE`)

During ADB mirroring, `amirror-clipboard-agent.jar` (`ClipboardAgent`) runs transiently on Android via `app_process` and listens on a `LocalServerSocket`.

- **Peer credential verification (`SO_PEERCRED`):** On every accepted socket connection, `ClipboardAgent` calls `LocalSocket.getPeerCredentials().getUid()` (backed by Linux `SO_PEERCRED`) and drops any caller whose UID is neither `Process.SHELL_UID` nor `0` (root).
- **`IS_SENSITIVE` filtering:** Before forwarding clipboard changes to the desktop, `ClipboardAgent` checks `android.content.extra.IS_SENSITIVE` and excludes clips marked sensitive by password managers or apps that set the flag.
- **Honest limitation:** Android defaults `IS_SENSITIVE` to `false` when an app omits the flag. Passwords copied as unmarked plain text can still sync while automatic clipboard sync is active. Set **Sync Mode** to **Off** or disable **Auto-Receive Clipboard on This Device** when copying sensitive credentials.
- **Wayland desktops:** On Linux Wayland, unfocused background clipboard reads are disabled (`UNSUPPORTED + FAIL-CLOSED`). Sync runs only while aMirror is focused or when explicitly triggered.

## `AndroidProviderTrust` APK Verification

Before invoking `UploadProvider` (image paste) or `BridgeProvider` (notifications) inside the unified `amirror.apk` (`app.amirror`), the Rust core (`amirror-clipboard` and `amirror-notify`) runs `AndroidProviderTrust` checks over ADB shell.

- Verifies the installed APK's **SHA-256 digest** on-device against the expected APK hash from the matching release bundle.
- Fails closed with exit code **`77`** on any mismatch, preventing desktop operations from talking to an impostor or tampered package.

## Verifying Official Artifacts

### macOS (`aMirror.app` / `amirror.zip`)

Official macOS releases are signed and notarized with:

- **Developer ID:** `Developer ID Application: XIAOLAI LI (G5AR6VCNMA)`
- **Sparkle updates:** Update archives (`amirror-VERSION.zip`) are EdDSA-signed; the signature is verified against `SUPublicEDKey` in `apps/apple/Resources/Info.plist` and published in the `updates/appcast.xml` enclosure metadata.
- **Checksums:** Compare downloaded archives against `SHA256SUMS.txt` attached to the matching GitHub Release.

### Android (`amirror.apk`, self-signed)

The unified `amirror.apk` (`app.amirror`) is self-signed by the publisher across releases so updates install cleanly over previous versions. Verify the signing certificate before sideloading:

```sh
apksigner verify --print-certs amirror-VERSION.apk
```

Confirm that `Signer #1 certificate SHA-256 digest` matches the official fingerprint:

```text
3fb467bac0bb9d347fd11dd3f04ddaaec99349905c5050b8475dfa428ab7b551
```

If you build `amirror.apk` from source, your APK uses your own generated keystore and will have a different certificate fingerprint (and will not upgrade in place over the official release APK).

## Reporting a Vulnerability

Do **not** open a public issue for security vulnerabilities.

Report vulnerabilities privately using [GitHub Security Advisories](https://github.com/xiaolai/amirror/security/advisories/new). Please include:

- Affected aMirror version/build, desktop OS, Android version, and connection mode.
- Clear reproduction steps or a minimal proof of concept.
- Redacted diagnostics (**Help → Export Diagnostics…**) if relevant—never attach pairing QR codes, private keys, or unredacted network details.

Supported releases: only the latest published release line receives security fixes.

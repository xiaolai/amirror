# Changelog

All notable changes to aMirror are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions track the unified `VERSION` / `BUILD_NUMBER` across macOS, Windows, Linux, the shared Rust core, and `amirror.apk`.

## [1.8.8] - Unreleased (build 36)

### Added
- Walk-away, sleep, and crash audio watchdog (`scrcpy-server` 2s heartbeat / 10s silence timeout) so Android terminates remote server processes cleanly after disconnects, Mac sleep/lid close, or host crashes.
- Unified version synchronization (`scripts/sync-version.mjs --check`) locking `VERSION` (`1.8.8`) and `BUILD_NUMBER` (`36`) across all desktop shells, Rust crates, Android APK, and WinGet manifest templates.
- Help & Troubleshooting views, redacted **Export Diagnostics**, and fail-closed **Reset Settings** across macOS, Windows, GNOME, and KDE.
- Android `amirror.apk` Notification Access shortcut, Simplified Chinese (`zh-rCN`) localization, and release Lint enforcement (`abortOnError = true`).
- GitHub Actions CI workflow (`.github/workflows/ci.yml`), issue/PR templates, `SECURITY.md`, `CONTRIBUTING.md`, and complete third-party notices.
- Release `SHA256SUMS.txt` emission in `scripts/package-macos.sh`, plus optional runtime payload staging and notices in `scripts/package-linux.sh` and `scripts/package-windows.ps1`.
- Verified `opus-1.6.1` source archive checksum in Flatpak manifests (`packaging/flatpak/app.amirror.{gnome,kde}.yml`).

### Changed
- Removed outdated alpha/prototype labels across desktop shells and synced capability matrices, README, user guide, and demo documentation with `v1.8.8`.
- Updated `docs/notifications.md` to reflect `ProfileStore` v2 (`profiles.json`) persistence with read-only legacy `UserDefaults` migration.
- Hardened `scripts/package-windows.ps1` to verify `Amirror.Windows.exe` PE machine architecture on `-SkipBuild` and preserve sibling-architecture entries in `SHA256SUMS.txt`.

### Security
- Scrubbed internal signing profile names and publisher-only metadata from public docs (`docs/guide.md`, `docs/sparkle-releases.md`).
- Documented the official self-signed `amirror.apk` signing certificate SHA-256 fingerprint and verification command in `SECURITY.md` and `docs/guide.md`.

## [1.8.7] - 2027-01-01 (build 35)

### Changed
- Consolidated Android companion APKs into a single unified self-signed `amirror.apk` (`app.amirror`).
- Isolated `PublishActivity` task affinity for desktop-to-Android image paste.
- Refreshed `README.md`, `docs/guide.md`, and walkthrough documentation.

## [1.8.6] - 2027-01-01 (build 34)

### Added
- Static `x86_64` `libopus.a` discovery on macOS plus Windows and Linux feature parity and packaging scripts (`scripts/package-windows.ps1`, `scripts/package-linux.sh`).

### Fixed
- Preserved selected live preferences across reloads and defaulted KDE clipboard mode consistently.

## [1.8.5] - 2027-01-01 (build 33)

### Changed
- Transitioned macOS Developer ID signing and notarization to `Developer ID Application: XIAOLAI LI (G5AR6VCNMA)` with an identity guardrail in `scripts/package-macos.sh`. Users upgrading from `v1.8.3` or `v1.8.4` should reinstall once via `brew upgrade --cask xiaolai/tap/amirror` or GitHub Releases.

## [1.8.4] - 2027-01-01 (build 32)

### Changed
- Added per-handle `CastCoordinator`, zero-copy Cast media streaming, and consolidated `InputEngine` across core and desktop shells.

### Fixed
- Marked retained Cast windows disconnected cleanly during `exitCastMode` and resolved Cast lifecycle edge cases.

## [1.8.3] - 2026-12-30 (build 31)

### Changed
- Completed the aMirror v2 Spina architecture migration (`amirror-core` / `amirror-ffi`, direct `scrcpy-server` v5.0.1, native SwiftUI/AppKit, WinUI 3, GNOME GTK4, and KDE Qt6 shells; retired `scrcpy-hosted`, SDL3, FFmpeg macOS static deps, and `dav1d`).

### Fixed
- Deduplicated macOS `View` menu entries and improved plain-English ADB scan error messages.

## [1.8.2] - 2026-12-14 (build 30)

### Added
- Added **Get Clipboard Content** to the device context menu.

### Fixed
- Made mirror window resizing reliable and discoverable.

## [1.8.1] - 2026-12-11 (build 29)

### Changed
- Routed macOS menu bar commands to the focused standalone mirror window and removed the empty `Format` menu on macOS 27.

### Fixed
- Deduplicated SwiftUI and fallback menu bar items, added aspect-locked mirror zoom, and improved Android 17 clipboard handling.

## [1.8.0] - 2026-12-07 (build 28)

### Added
- Kotlin/Compose Material 3 Expressive Android Helper with hardware H.264 Wi-Fi Cast and QR-pinned TLS pairing.
- Bidirectional clipboard hub across Mac, ADB, and Helper with `IS_SENSITIVE` privacy filtering in `ClipboardAgent`.
- Native macOS 26/27 styling, `adb track-devices`, and menu bar popover.

### Fixed
- Hardened Helper Cast identity validation, event buffer sizing, and `VirtualDisplay` handling.

[1.8.8]: https://github.com/xiaolai/amirror/compare/v1.8.7...HEAD
[1.8.7]: https://github.com/xiaolai/amirror/compare/v1.8.6...v1.8.7
[1.8.6]: https://github.com/xiaolai/amirror/compare/v1.8.5...v1.8.6
[1.8.5]: https://github.com/xiaolai/amirror/compare/v1.8.4...v1.8.5
[1.8.4]: https://github.com/xiaolai/amirror/compare/v1.8.3...v1.8.4
[1.8.3]: https://github.com/xiaolai/amirror/compare/v1.8.2...v1.8.3
[1.8.2]: https://github.com/xiaolai/amirror/compare/v1.8.1...v1.8.2
[1.8.1]: https://github.com/xiaolai/amirror/compare/v1.8.0...v1.8.1
[1.8.0]: https://github.com/xiaolai/amirror/compare/v1.7.2...v1.8.0

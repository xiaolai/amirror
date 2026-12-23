---
name: amirror
description: >-
  macOS 14+ Swift 6 + Android Helper Wi-Fi/ADB and bundled scrcpy mirroring
  workflow, Sparkle appcast releases, and coordinated macOS/Android version
  bumping for amirror. Load before editing macos/, android/, build.sh, or
  tests/ in amirror/main.
---

# aMirror (`amirror`)

Native macOS 14+ Swift 6 & Android Helper Wi-Fi/ADB + bundled `scrcpy` device mirroring app (`worktree-hub`, ISC license, Sparkle updates in `updates/`, Homebrew cask `xiaolai/tap/amirror`).

## 1. Repo Layout & Worktree Rule

- **Worktree hub:** Top directory is NOT a git repo; `main/` and `dev-docs/` are separate repos. Create linked worktrees with `./scripts/new-worktree.sh <name>` from the hub root (never nest worktrees). Keep `.env` at the workspace root outside both repos, and signed distribution archives in `../releases/`.
- **Key directories in `main/`:**
  - `macos/Host/` & `macos/Shared/` & `macos/Resources/` — Universal (`arm64` + `x86_64`) Swift 6 macOS app (`AppIcon.icon`, `Info.plist`, `send-text.pl`, `Metrics.swift`, `TerminationPolicy.swift`, `Cast/`, `Mirroring/`).
  - `android/` — Android Helper app + `build-helpers.sh` (embedded as `amirror-helper.apk` inside `Contents/Resources/`).
  - `packaging/` — Sparkle framework distribution + bundled `adb` / `scrcpy` / `scrcpy-hosted` packaging.
  - `tests/` — Headless Swift smoke tests (`phase0-verify.sh`..`phase3-verify.sh`, `clipboard-verify.sh`, `macos/`, `android/`).
  - `updates/` & `docs/sparkle-releases.md` — Signed Sparkle appcast and release procedure.

## 2. Build & Verification Commands

```bash
# 1. Headless macOS Swift 6 smoke & phase verification suites
bash tests/phase0-verify.sh
bash tests/phase1-verify.sh
bash tests/phase2-verify.sh
bash tests/phase3-verify.sh
bash tests/clipboard-verify.sh

# 2. Full universal macOS + Android Helper bundle build (outputs to ./dist/ by default)
bash build.sh
# With signing & notarization env vars:
# ADB_MIRROR_SIGN_IDENTITY="Developer ID Application: ..." ADB_MIRROR_NOTARY_PROFILE="..." bash build.sh
```

- Notice `build.sh` verifies Google's Developer ID signature on bundled `adb`, signs `scrcpy`/`scrcpy-hosted`, builds `amirror-helper.apk`, compiles `AppIcon.icon` via `actool`, and signs `Sparkle.framework` inside-out (`Downloader.xpc`, `Installer.xpc`, `Autoupdate`, `Updater.app`).

## 3. Hard-Won Scars & Domain Invariants

- **Bump macOS & Android Helper versions together:** Keep the macOS app version and `android/` Helper APK version + build number strictly synchronized on every release (e.g., `1.8.2 build 30`).
- **Menu routing & `MenuBarRepair`:** Route menu commands to standalone `MirrorWindow` when it is `keyWindow`, and preserve the canonical **View** menu item order after `MenuBarRepair` deduplicates SwiftUI vs fallback menu items.
- **Swift 6 concurrency safety:** Keep `NSMenu.didAddItemNotification` observers and menu-repair hooks strictly `Sendable`-safe (`-swift-version 6`).
- **Mirroring UX invariants:** Keep mirror window enlarge/shrink reliable and discoverable, preserve Mac Pinyin/Shuangpin IME input (`send-text.pl`), device clipboard sync (`Get Clipboard Content`), and foldable active-display following.

## 4. Boundaries & Remote-GUI Rule

- **No GUI/device automation on the active Mac:** Offload live GUI checks to `ssh:apple_gui` and real device checks to the attached Android test device.
- Never commit `.env`, `.build/` artifacts, signing keys, private host aliases, or personal paths; **never `git push` without owner approval**.

## 5. References

- `AGENTS.md`, `README.md`, `docs/sparkle-releases.md`, `docs/guide.md`

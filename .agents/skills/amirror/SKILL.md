---
name: amirror
description: >-
  macOS 14+ SwiftPM/Swift 6 + Rust core (cabi-bytes) + Android Helper Wi-Fi/ADB
  and bundled scrcpy-server mirroring workflow, Sparkle appcast releases, and
  coordinated macOS/Android version bumping for amirror. Load before editing
  apps/apple/, core/, android/, or scripts/ in amirror.
---

# aMirror (`amirror`)

Native macOS 14+ SwiftPM/Swift 6 & Rust `amirror-core` + Android Helper Wi-Fi/ADB + bundled `scrcpy-server` device mirroring app (`worktree-hub`, ISC license, Sparkle updates in `updates/`, Homebrew cask `xiaolai/tap/amirror`).

## 1. Repo Layout & Worktree Rule

- **Worktree hub:** Top directory is NOT a git repo; `main/` and `dev-docs/` are separate repos. Create linked worktrees with `./scripts/new-worktree.sh <name>` from the hub root (never nest worktrees). Keep `.env` at the workspace root outside both repos, and signed distribution archives in `../releases/`.
- **Key directories in `main/`:**
  - `apps/apple/` — Universal (`arm64` + `x86_64`) SwiftPM Swift 6 macOS app (`Sources/AmirrorMac`, `Sources/AmirrorCoreFFI`, `Sources/CAmirrorCore`, `Resources/AppIcon.icon`, `Resources/Info.plist`, `Tests/AmirrorTests`).
  - `core/` — Rust workspace crates (`amirror-adb`, `amirror-cast`, `amirror-clipboard`, `amirror-core`, `amirror-files`, `amirror-notify`, `amirror-proto`, `amirror-scrcpy`).
  - `android/` — Android Helper app + `build-helpers.sh` (embedded as `amirror-helper.apk` inside `Contents/Resources/`).
  - `packaging/` — Sparkle framework distribution + bundled `adb` / `scrcpy-server` packaging.
  - `scripts/` — `verify-apple.sh`, `package-macos.sh`, `gen-kde-tokens.mjs`.
  - `tests/` — Android emulator/helper fixtures and legacy reference fixtures in `tests/macos/` (legacy `phase0`–`phase3` / `clipboard-verify` scripts retired with `macos/` in Phase 3C).
  - `updates/` & `docs/sparkle-releases.md` — Signed Sparkle appcast and release procedure.

## 2. Build & Verification Commands

```bash
# 1. Spina contract check + Rust workspace tests
spina gen --check && spina check --mode dev
cargo test --locked --offline --workspace

# 2. Apple FFI + SwiftPM verification (set AMIRROR_REQUIRE_OPUS=1 when static libopus.a is present)
bash scripts/verify-apple.sh

# 3. Full universal macOS + Android Helper bundle build (outputs to ./dist/ by default; requires JDK 21 + Android SDK)
bash scripts/package-macos.sh
# With signing & notarization env vars (auto-enables AMIRROR_REQUIRE_SPARKLE=1):
# ADB_MIRROR_SIGN_IDENTITY="Developer ID Application: ..." ADB_MIRROR_NOTARY_PROFILE="..." bash scripts/package-macos.sh
```

- `scripts/package-macos.sh` builds universal `libamirror_core.dylib` (static `libopus.a` per arch or `audio_codec=raw` fallback unless `AMIRROR_REQUIRE_OPUS=1`), builds universal SwiftPM `AmirrorMac`, bundles verified `adb` and `scrcpy-server`, optionally embeds/signs `Sparkle.framework` inside-out (`Installer.xpc`, `Downloader.xpc`, `Autoupdate`, `Updater.app`), builds `amirror-helper.apk` when available, and compiles `apps/apple/Resources/AppIcon.icon` via `actool`.

## 3. Hard-Won Scars & Domain Invariants

- **Bump macOS & Android Helper versions together:** Keep `apps/apple/Resources/Info.plist` and `android/` Helper APK version + build number strictly synchronized on every release.
- **Menu routing & `MenuBarRepair`:** Route menu commands to standalone `MirrorWindow` when it is `keyWindow`, and preserve the canonical **View** menu item order after `MenuBarRepair` deduplicates SwiftUI vs fallback menu items.
- **Swift 6 concurrency safety:** Keep `NSMenu.didAddItemNotification` observers and menu-repair hooks strictly `Sendable`-safe (Swift 6 language mode).
- **Mirroring UX invariants:** Keep mirror window enlarge/shrink reliable and discoverable, preserve Mac Pinyin/Shuangpin IME input (in-process `amirror-scrcpy` `INJECT_TEXT` / `SET_CLIPBOARD`), device clipboard sync (`Get Clipboard Content`), and foldable active-display following.

## 4. Boundaries & Remote-GUI Rule

- **No GUI/device automation on the active Mac:** Offload live GUI checks to `ssh:apple_gui` and real device checks to the attached Android test device.
- Never commit `.env`, `.build/` artifacts, signing keys, private host aliases, or personal paths; **never `git push` without owner approval**.

## 5. References

- `AGENTS.md`, `README.md`, `docs/sparkle-releases.md`, `docs/guide.md`

# Contributing to aMirror

Thank you for contributing to aMirror. The project pairs a shared Rust core (`amirror-core` / `amirror-ffi`) with pure native desktop UIs for macOS, Windows 11, and Linux, plus the unified Android helper APK (`app.amirror`).

## Prerequisites by OS

- **Common governance tools:** Node.js 22+ and Bash.
- **Rust core (all OSes):** Rust stable (`rustfmt`, `clippy`). On Linux, install `pkg-config` and `libopus-dev` (`opus` on Arch).
- **macOS:** Xcode with Swift 6 and macOS SDK `>= 26.0` (deployment target `14.0`), Rust targets `aarch64-apple-darwin` and `x86_64-apple-darwin`, and static `libopus.a` for each arch (set `AMIRROR_REQUIRE_OPUS=1` to fail closed if missing; otherwise raw PCM fallback is used).
- **Linux (GNOME GTK4 & KDE Qt6):** C/C++ toolchain, CMake 3.24+, `pkg-config`, `gtk4` (`>= 4.14`), `libadwaita` (`>= 1.5`), Qt 6 (`>= 6.8`, dynamic LGPL, including `ShaderTools`), KF6 (`Kirigami`, `IconThemes`, `I18n`, `CoreAddons`), `libpipewire-0.3`, `opus`, and FFmpeg 9 (`libavcodec >= 63`, `libavutil`, `libswscale`).
- **Windows 11 (`x64` or `ARM64`):** .NET 9 SDK, Windows App SDK build tools, Rust MSVC toolchain (`+crt-static`), and optionally static `opus.lib` via `AMIRROR_OPUS_LIB_DIR`.
- **Android (`amirror.apk` & `amirror-clipboard-agent.jar`):** JDK 21, Gradle 8.14.3+ (or `GRADLE_BIN`), Android SDK API 35, and Build-Tools `36.0.0`.

## Verification Commands

Run the cross-repo governance checks before opening a pull request:

```sh
node scripts/sync-version.mjs --check
node scripts/gen-protocol.mjs --check
node scripts/check-shell-budgets.mjs
bash android/build-helpers.sh --verify
bash -n scripts/package-macos.sh
bash -n scripts/package-linux.sh
bash -n packaging/appimage/build-appimage.sh
```

Run platform verification for every surface you touch:

- **Rust workspace:**
  ```sh
  cargo test --workspace --locked
  cargo clippy --workspace --all-targets --locked -- -D warnings
  # On Windows (or any host without static libopus/opus.lib), pass --no-default-features:
  # cargo test --workspace --locked --no-default-features
  ```
- **macOS:**
  ```sh
  scripts/verify-apple.sh
  ```
- **Linux (GNOME GTK4 & launcher):**
  ```sh
  scripts/verify-linux-gnome.sh
  ```
- **Linux (KDE Qt6):**
  ```sh
  scripts/verify-linux-kde.sh
  ```
- **Windows 11:**
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File scripts\verify-windows.ps1 -Platform x64
  # or -Platform ARM64
  ```
- **Android:**
  ```sh
  bash android/build-helpers.sh --test
  (cd android/app && gradle --no-daemon :testDebugUnitTest :lintRelease)
  ```

## Pull Request Expectations

- Keep changes minimal and focused on one logical fix or feature.
- Do not hand-edit generated files under `Generated/` or `generated/`; update `contracts/` and re-run `node scripts/gen-protocol.mjs` (or `node scripts/sync-version.mjs` when changing `VERSION` / `BUILD_NUMBER`).
- Keep `core/include/spina_kernel.h` untouched unless the PR intentionally changes the kernel ABI across all shells.
- Never commit secrets, keystores, private IP addresses, internal hostnames, or local absolute paths.
- Record the exact verification commands you ran (and hardware/visual checks for UI or media changes) in the PR template.

## License

By contributing to aMirror, you agree that your contributions will be licensed under the [ISC License](LICENSE).

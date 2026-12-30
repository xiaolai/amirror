# Flatpak Manifests (aMirror v2 Linux)

- `app.amirror.gnome.yml`: GNOME runtime (`org.gnome.Platform` / `Sdk`) shipping zero-toolkit `amirror` + `amirror-gtk` + dynamic `libamirror_core.so` (`-lopus`).
- `app.amirror.kde.yml`: KDE Plasma runtime (`org.kde.Platform` / `Sdk`) shipping zero-toolkit `amirror` + `amirror-qt` (dynamic LGPL Qt 6 + KF6 Kirigami) + dynamic `libamirror_core.so` (`-lopus`).

Note: Both manifests intentionally pin `REPLACE_WITH_VERIFIED_OPUS_SHA256` and require offline Cargo vendor sources before running `flatpak-builder` in release CI. On Linux Flatpak builds, in-app self-update stays disabled (`UNSUPPORTED + FAIL-CLOSED`) because Flatpak owns updates.

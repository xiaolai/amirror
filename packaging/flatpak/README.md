# Flatpak Manifests (aMirror v2 Linux)

- `app.amirror.gnome.yml`: GNOME runtime (`org.gnome.Platform` / `Sdk`) shipping zero-toolkit `amirror` + `amirror-gtk` + dynamic `libamirror_core.so` (`-lopus`).
- `app.amirror.kde.yml`: KDE Plasma runtime (`org.kde.Platform` / `Sdk`) shipping zero-toolkit `amirror` + `amirror-qt` (dynamic LGPL Qt 6 + KF6 Kirigami) + dynamic `libamirror_core.so` (`-lopus`).

Note: Both manifests pin verified `opus-1.6.1.tar.gz` (`sha256: 6ffcb593207be92584df15b32466ed64bbec99109f007c82205f0194572411a1`) and require offline Cargo vendor sources before running `flatpak-builder` in release CI. On Linux Flatpak builds, in-app self-update stays disabled (`UNSUPPORTED + FAIL-CLOSED`) because Flatpak owns updates.

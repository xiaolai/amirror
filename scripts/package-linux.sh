#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

out="${1:-$PWD/dist}"
mkdir -p "$out"
out="$(cd "$out" && pwd)"

skip_build="${AMIRROR_SKIP_BUILD:-0}"
arch="$(uname -m)"
tar_name="aMirror-linux-${arch}.tar.gz"
tar_path="${out}/${tar_name}"
sums_path="${out}/SHA256SUMS.txt"

stage="$(mktemp -d "${out}/.linux-stage.XXXXXXXX")"
cleanup() {
  rm -rf -- "$stage"
}
trap cleanup EXIT

if [[ "$skip_build" != "1" ]]; then
  echo "==> [package-linux] Building libamirror_core.so (release)"
  cargo build --release -p amirror-ffi

  echo "==> [package-linux] Building zero-toolkit launcher (amirror)"
  cargo build --release --manifest-path apps/linux/launcher/Cargo.toml

  if [[ -f apps/linux/gnome/Cargo.toml ]]; then
    echo "==> [package-linux] Building amirror-gtk (release)"
    AMIRROR_CORE_LIB_DIR="$PWD/target/release" \
      cargo build --release --manifest-path apps/linux/gnome/Cargo.toml
  fi

  if [[ -f apps/linux/kde/CMakeLists.txt ]]; then
    echo "==> [package-linux] Building amirror-qt (release)"
    cmake -G "Unix Makefiles" \
      -S "$PWD/apps/linux/kde" \
      -B "$PWD/apps/linux/kde/build" \
      -DCMAKE_BUILD_TYPE=Release \
      -DAMIRROR_CORE_LIB_DIR="$PWD/target/release"
    cmake --build "$PWD/apps/linux/kde/build" -j"$(nproc)"
  fi
fi

core_so="$PWD/target/release/libamirror_core.so"
launcher_bin="$PWD/apps/linux/launcher/target/release/amirror"
gtk_bin="$PWD/apps/linux/gnome/target/release/amirror-gtk"
qt_bin="$PWD/apps/linux/kde/build/amirror-qt"

[[ -f "$core_so" ]] || { echo "FAIL: missing $core_so" >&2; exit 1; }
[[ -x "$launcher_bin" ]] || { echo "FAIL: missing $launcher_bin" >&2; exit 1; }

pkg_root="${stage}/aMirror-linux-${arch}"
mkdir -p \
  "${pkg_root}/bin" \
  "${pkg_root}/lib" \
  "${pkg_root}/share/applications" \
  "${pkg_root}/share/icons/hicolor/scalable/apps"

install -Dm755 "$launcher_bin" "${pkg_root}/bin/amirror"
install -Dm755 "$core_so" "${pkg_root}/lib/libamirror_core.so"

staged_shells=0
if [[ -x "$gtk_bin" ]]; then
  install -Dm755 "$gtk_bin" "${pkg_root}/bin/amirror-gtk"
  staged_shells=$((staged_shells + 1))
fi
if [[ -x "$qt_bin" ]]; then
  install -Dm755 "$qt_bin" "${pkg_root}/bin/amirror-qt"
  staged_shells=$((staged_shells + 1))
fi
if [[ "$staged_shells" -eq 0 ]]; then
  echo "FAIL: expected at least one shell binary (amirror-gtk or amirror-qt)" >&2
  exit 1
fi

install -Dm644 "$PWD/packaging/appimage/app.amirror.desktop" "${pkg_root}/share/applications/app.amirror.desktop"
install -Dm644 "$PWD/apps/linux/gnome/data/app.amirror.svg" "${pkg_root}/share/icons/hicolor/scalable/apps/app.amirror.svg"

tmp_tar="${stage}/${tar_name}"
tar -C "$stage" -czf "$tmp_tar" "aMirror-linux-${arch}"
mv -f "$tmp_tar" "$tar_path"

artifacts=("$tar_name")
if command -v appimagetool >/dev/null 2>&1 && [[ -f "$PWD/packaging/appimage/build-appimage.sh" ]]; then
  appimage_name="aMirror-linux-${arch}.AppImage"
  appimage_path="${out}/${appimage_name}"
  echo "==> [package-linux] appimagetool detected; building ${appimage_name}"
  bash "$PWD/packaging/appimage/build-appimage.sh" "${stage}/AppDir" "$appimage_path"
  [[ -f "$appimage_path" ]] && artifacts+=("$appimage_name")
else
  echo "==> [package-linux] appimagetool not installed; skipping AppImage build"
fi

hash_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1"
  else
    shasum -a 256 "$1"
  fi
}

(
  cd "$out"
  tmp_sums="${stage}/SHA256SUMS.txt"
  : > "$tmp_sums"
  for name in "${artifacts[@]}"; do
    hash_file "$name" >> "$tmp_sums"
  done
  mv -f "$tmp_sums" "$sums_path"
)

echo "Packaged ${tar_path} (${staged_shells} shell(s)) + ${sums_path}"

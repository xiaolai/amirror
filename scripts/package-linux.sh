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
  if cmake --install "$PWD/apps/linux/kde/build" --prefix "$pkg_root" >/dev/null 2>&1 && [[ -x "${pkg_root}/bin/amirror-qt" ]]; then
    :
  else
    install -Dm755 "$qt_bin" "${pkg_root}/bin/amirror-qt"
  fi
  if command -v patchelf >/dev/null 2>&1; then
    patchelf --set-rpath '$ORIGIN:$ORIGIN/../lib' "${pkg_root}/bin/amirror-qt"
  fi
  if command -v readelf >/dev/null 2>&1; then
    rpath_line="$(readelf -d "${pkg_root}/bin/amirror-qt" | grep -E 'RPATH|RUNPATH' || true)"
    if [[ "$rpath_line" != *'$ORIGIN/../lib'* ]]; then
      echo "FAIL: amirror-qt missing relocatable \$ORIGIN/../lib RUNPATH (got: $rpath_line)" >&2
      exit 1
    fi
  fi
  staged_shells=$((staged_shells + 1))
fi
if [[ "$staged_shells" -eq 0 ]]; then
  echo "FAIL: expected at least one shell binary (amirror-gtk or amirror-qt)" >&2
  exit 1
fi

install -Dm644 "$PWD/packaging/appimage/app.amirror.desktop" "${pkg_root}/share/applications/app.amirror.desktop"
install -Dm644 "$PWD/apps/linux/gnome/data/app.amirror.svg" "${pkg_root}/share/icons/hicolor/scalable/apps/app.amirror.svg"

mkdir -p "${pkg_root}/share/doc/amirror" "${pkg_root}/share/amirror"
[[ -f "$PWD/LICENSE" ]] && install -Dm644 "$PWD/LICENSE" "${pkg_root}/share/doc/amirror/LICENSE"
for notice in NOTICE.txt UNICODE-LICENSE-V3.txt; do
  [[ -f "$PWD/packaging/third-party/${notice}" ]] && \
    install -Dm644 "$PWD/packaging/third-party/${notice}" "${pkg_root}/share/doc/amirror/${notice}"
done

require_runtime="${AMIRROR_REQUIRE_BUNDLED_RUNTIME:-0}"
cache_dir="${XDG_CACHE_HOME:-${HOME:-}/.cache}/amirror"
missing_runtime=()

stage_optional_file() {
  local label="$1"
  local dest="$2"
  local mode="$3"
  shift 3
  local src=""
  local cand
  for cand in "$@"; do
    if [[ -n "$cand" && -f "$cand" ]]; then
      src="$cand"
      break
    fi
  done
  if [[ -n "$src" ]]; then
    install -D -m "$mode" "$src" "$dest"
    echo "==> [package-linux] Bundled ${label} from ${src}"
  else
    echo "==> [package-linux] NOTICE: omitting optional ${label} (not found)" >&2
    missing_runtime+=("$label")
  fi
}

stage_optional_file "scrcpy-server" \
  "${pkg_root}/share/amirror/scrcpy-server" 644 \
  "${AMIRROR_SCRCPY_SERVER_PATH:-}" \
  "$PWD/dist/scrcpy-server" \
  "${cache_dir}/scrcpy-server-v5.0.1"

stage_optional_file "amirror-clipboard-agent.jar" \
  "${pkg_root}/share/amirror/amirror-clipboard-agent.jar" 644 \
  "${AMIRROR_CLIPBOARD_AGENT_PATH:-}" \
  "$PWD/dist/amirror-clipboard-agent.jar" \
  "$PWD/packaging/amirror-clipboard-agent.jar" \
  "$PWD/android/clipboard-agent/amirror-clipboard-agent.jar"

stage_optional_file "amirror.apk" \
  "${pkg_root}/share/amirror/amirror.apk" 644 \
  "${AMIRROR_APK_PATH:-}" \
  "$PWD/dist/amirror.apk"

adb_src=""
if [[ -n "${AMIRROR_ADB_PATH:-}" ]]; then
  if [[ -f "${AMIRROR_ADB_PATH}" ]]; then
    adb_src="${AMIRROR_ADB_PATH}"
  elif [[ -f "${AMIRROR_ADB_PATH}/adb" ]]; then
    adb_src="${AMIRROR_ADB_PATH}/adb"
  elif [[ -f "${AMIRROR_ADB_PATH}/platform-tools/adb" ]]; then
    adb_src="${AMIRROR_ADB_PATH}/platform-tools/adb"
  fi
fi
if [[ -n "$adb_src" ]]; then
  install -D -m 755 "$adb_src" "${pkg_root}/share/amirror/platform-tools/adb"
  echo "==> [package-linux] Bundled platform-tools/adb from ${adb_src}"
else
  echo "==> [package-linux] NOTICE: omitting optional platform-tools/adb (set AMIRROR_ADB_PATH to bundle)" >&2
  missing_runtime+=("platform-tools/adb")
fi

if [[ "$require_runtime" == "1" && "${#missing_runtime[@]}" -gt 0 ]]; then
  echo "FAIL: AMIRROR_REQUIRE_BUNDLED_RUNTIME=1 but missing: ${missing_runtime[*]}" >&2
  exit 1
fi

tmp_tar="${stage}/${tar_name}"
tar -C "$stage" -czf "$tmp_tar" "aMirror-linux-${arch}"
mv -f "$tmp_tar" "$tar_path"

artifacts=("$tar_name")
if command -v appimagetool >/dev/null 2>&1 && [[ -f "$PWD/packaging/appimage/build-appimage.sh" ]]; then
  appimage_name="aMirror-linux-${arch}.AppImage"
  appimage_path="${out}/${appimage_name}"
  echo "==> [package-linux] appimagetool detected; building ${appimage_name}"
  AMIRROR_STAGED_RUNTIME_DIR="${pkg_root}/share/amirror" \
    AMIRROR_REQUIRE_BUNDLED_RUNTIME="${require_runtime}" \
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

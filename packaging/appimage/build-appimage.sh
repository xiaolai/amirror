#!/usr/bin/env bash
set -euo pipefail
# AppDir recipe template for aMirror v2 Linux AppImage.
# Stages zero-toolkit `amirror`, `libamirror_core.so`, and whichever shell binaries are built.

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_APPIMAGE="${2:-${REPO_ROOT}/build/amirror-x86_64.AppImage}"
CLEAN_TMP_DIR=""
cleanup() {
  if [[ -n "${CLEAN_TMP_DIR}" && -d "${CLEAN_TMP_DIR}" ]]; then
    rm -rf -- "${CLEAN_TMP_DIR}"
  fi
}
trap cleanup EXIT

if [[ -n "${1:-}" ]]; then
  STAGE_DIR="$1"
  if [[ -e "${STAGE_DIR}" ]]; then
    echo "Refusing to overwrite existing staging path '${STAGE_DIR}' — pass a non-existent directory or omit arg to use mktemp." >&2
    exit 1
  fi
  mkdir -p "${STAGE_DIR}"
else
  STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/amirror-appdir.XXXXXX")"
  chmod 0755 "${STAGE_DIR}"
  CLEAN_TMP_DIR="${STAGE_DIR}"
fi

mkdir -p \
  "${STAGE_DIR}/usr/bin" \
  "${STAGE_DIR}/usr/lib" \
  "${STAGE_DIR}/usr/share/applications" \
  "${STAGE_DIR}/usr/share/icons/hicolor/scalable/apps" \
  "${STAGE_DIR}/usr/share/doc/amirror" \
  "${STAGE_DIR}/usr/share/amirror"

install -Dm755 "${REPO_ROOT}/packaging/appimage/AppRun" "${STAGE_DIR}/AppRun"
install -Dm644 "${REPO_ROOT}/packaging/appimage/app.amirror.desktop" "${STAGE_DIR}/app.amirror.desktop"
install -Dm644 "${REPO_ROOT}/packaging/appimage/app.amirror.desktop" "${STAGE_DIR}/usr/share/applications/app.amirror.desktop"
install -Dm644 "${REPO_ROOT}/apps/linux/gnome/data/app.amirror.svg" "${STAGE_DIR}/app.amirror.svg"
install -Dm644 "${REPO_ROOT}/apps/linux/gnome/data/app.amirror.svg" "${STAGE_DIR}/usr/share/icons/hicolor/scalable/apps/app.amirror.svg"

[[ -f "${REPO_ROOT}/LICENSE" ]] && install -Dm644 "${REPO_ROOT}/LICENSE" "${STAGE_DIR}/usr/share/doc/amirror/LICENSE"
for notice in NOTICE.txt UNICODE-LICENSE-V3.txt; do
  [[ -f "${REPO_ROOT}/packaging/third-party/${notice}" ]] && \
    install -Dm644 "${REPO_ROOT}/packaging/third-party/${notice}" "${STAGE_DIR}/usr/share/doc/amirror/${notice}"
done

staged_runtime_dir="${AMIRROR_STAGED_RUNTIME_DIR:-}"
if [[ -n "${staged_runtime_dir}" && -d "${staged_runtime_dir}" ]]; then
  for item in scrcpy-server amirror-clipboard-agent.jar amirror.apk; do
    if [[ -f "${staged_runtime_dir}/${item}" ]]; then
      install -Dm644 "${staged_runtime_dir}/${item}" "${STAGE_DIR}/usr/share/amirror/${item}"
    fi
  done
  if [[ -x "${staged_runtime_dir}/platform-tools/adb" ]]; then
    install -Dm755 "${staged_runtime_dir}/platform-tools/adb" "${STAGE_DIR}/usr/share/amirror/platform-tools/adb"
  fi
fi

if [[ "${AMIRROR_REQUIRE_BUNDLED_RUNTIME:-0}" == "1" ]]; then
  missing_appimage=()
  for req in scrcpy-server amirror-clipboard-agent.jar amirror.apk platform-tools/adb; do
    [[ -f "${STAGE_DIR}/usr/share/amirror/${req}" ]] || missing_appimage+=("${req}")
  done
  if [[ "${#missing_appimage[@]}" -gt 0 ]]; then
    echo "FAIL: AppImage missing required bundled runtime: ${missing_appimage[*]}" >&2
    exit 1
  fi
fi

[[ -f "${REPO_ROOT}/target/release/libamirror_core.so" ]] || {
  echo "Missing target/release/libamirror_core.so — run verify-linux-gnome.sh or verify-linux-kde.sh first." >&2
  exit 1
}
install -Dm755 "${REPO_ROOT}/target/release/libamirror_core.so" "${STAGE_DIR}/usr/lib/libamirror_core.so"

[[ -f "${REPO_ROOT}/apps/linux/launcher/target/release/amirror" ]] || {
  echo "Missing apps/linux/launcher/target/release/amirror" >&2
  exit 1
}
install -Dm755 "${REPO_ROOT}/apps/linux/launcher/target/release/amirror" "${STAGE_DIR}/usr/bin/amirror"

staged_shells=0
if [[ -f "${REPO_ROOT}/apps/linux/gnome/target/release/amirror-gtk" ]]; then
  install -Dm755 "${REPO_ROOT}/apps/linux/gnome/target/release/amirror-gtk" "${STAGE_DIR}/usr/bin/amirror-gtk"
  staged_shells=$((staged_shells + 1))
fi
if [[ -f "${REPO_ROOT}/apps/linux/kde/build/amirror-qt" ]]; then
  install -Dm755 "${REPO_ROOT}/apps/linux/kde/build/amirror-qt" "${STAGE_DIR}/usr/bin/amirror-qt"
  staged_shells=$((staged_shells + 1))
fi

if [[ "${staged_shells}" -eq 0 ]]; then
  echo "No Linux shell binaries (amirror-gtk / amirror-qt) found to stage." >&2
  exit 1
fi

echo "Staged AppDir at ${STAGE_DIR} (${staged_shells} shell(s))."
if command -v appimagetool >/dev/null 2>&1; then
  mkdir -p "$(dirname "${OUT_APPIMAGE}")"
  ARCH=x86_64 appimagetool "${STAGE_DIR}" "${OUT_APPIMAGE}"
  echo "Built ${OUT_APPIMAGE}"
else
  trap - EXIT
  echo "appimagetool not installed; preserved AppDir at ${STAGE_DIR} for packaging."
fi

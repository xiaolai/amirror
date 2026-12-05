#!/bin/bash
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
destination="$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "${1:?Pass a fixture APK path}")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cp -R "$here/src" "$here/AndroidManifest.xml" "$here/../../../android/notifications/build.sh" "$work/"
bash "$work/build.sh" "$destination"

#!/bin/bash
set -euo pipefail

version=2.10.1
digest=1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27
archive="Sparkle-$version.tar.xz"
cache="$HOME/Library/Caches/amirror/sparkle"
distribution="$cache/$version"

if [[ ! -d "$distribution" ]]; then
  mkdir -p "$cache"
  stage="$(mktemp -d "$cache/.$version.XXXXXXXX")"
  trap 'rm -rf "$stage"' EXIT
  curl --fail --location --silent --show-error --retry 2 \
    "https://github.com/sparkle-project/Sparkle/releases/download/$version/$archive" \
    -o "$stage/$archive"
  if [[ "$(shasum -a 256 "$stage/$archive" | awk '{print $1}')" != "$digest" ]]; then
    echo "Checksum failure: $archive" >&2
    exit 1
  fi
  tar -xf "$stage/$archive" -C "$stage" Sparkle.framework LICENSE bin

  # Rename atomically. Another build may have installed the same verified release.
  python3 - "$stage" "$distribution" <<'PY'
import errno
import os
import sys

try:
    os.rename(sys.argv[1], sys.argv[2])
except OSError as error:
    if error.errno not in (errno.EEXIST, errno.ENOTEMPTY):
        raise
PY
fi

if [[ ! -f "$distribution/LICENSE" || ! -f "$distribution/Sparkle.framework/Sparkle" ||
      ! -x "$distribution/bin/sign_update" || ! -x "$distribution/bin/generate_keys" ]]; then
  echo "Incomplete Sparkle distribution at $distribution" >&2
  exit 1
fi
printf '%s\n' "$distribution"

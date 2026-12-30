#!/bin/sh
# Compile the Icon Composer document into the app bundle's Resources directory.
set -eu
source_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
output=${1:?Provide the app Resources directory}
mkdir -p "$output"
output=$(CDPATH='' cd -- "$output" && pwd)
plist=$(mktemp)
trap 'rm -f "$plist"' EXIT
xcrun actool "$source_dir/../apps/apple/Resources/AppIcon.icon" --compile "$output" \
    --platform macosx --minimum-deployment-target 14.0 --target-device mac \
    --app-icon AppIcon --output-partial-info-plist "$plist" --output-format human-readable-text

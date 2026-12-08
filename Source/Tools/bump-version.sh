#!/bin/bash
# 發版前執行一次：版本號的最後一段與建置編號各加 1（0.1 → 0.2，3 → 4）。

set -euo pipefail

SOURCE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLISTS=("$SOURCE_DIR/Attune-Info.plist" "$SOURCE_DIR/Installer/Installer-Info.plist")

value() { plutil -extract "$1" raw -o - "${PLISTS[0]}"; }

OLD_VERSION="$(value CFBundleShortVersionString)"
OLD_BUILD="$(value CFBundleVersion)"
if [[ ! "$OLD_VERSION" =~ ^[0-9]+\.[0-9]+$ || ! "$OLD_BUILD" =~ ^[0-9]+$ ]]; then
    echo "無法辨識目前的版本：$OLD_VERSION ($OLD_BUILD)" >&2
    exit 1
fi
VERSION="${OLD_VERSION%.*}.$((${OLD_VERSION##*.} + 1))"
BUILD="$((OLD_BUILD + 1))"

for plist in "${PLISTS[@]}"; do
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" \
        -c "Set :CFBundleVersion $BUILD" "$plist"
done
echo "$OLD_VERSION ($OLD_BUILD) → $VERSION ($BUILD)"

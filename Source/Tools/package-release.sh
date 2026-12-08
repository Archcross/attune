#!/bin/bash
# 建置 Release 安裝程式，產生要上傳到 GitHub Release 的安裝檔與版本資訊檔。

set -euo pipefail

SOURCE_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${BUILD_DIR:-/tmp/attune-derived-release}"
OUTPUT_DIR="${OUTPUT_DIR:-/tmp/attune-release}"

# 清除除錯符號，其中含有建置這台 Mac 的檔案路徑。
xcodebuild -quiet -project "$SOURCE_DIR/../Attune.xcodeproj" -scheme AttuneInstaller \
    -configuration Release -derivedDataPath "$BUILD_DIR" \
    DEPLOYMENT_POSTPROCESSING=YES STRIP_STYLE=non-global clean build

INSTALLER="$BUILD_DIR/Build/Products/Release/AttuneInstaller.app"
INSTALLER_INFO="$INSTALLER/Contents/Info.plist"
APP="$INSTALLER/Contents/Resources/Attune.app"
APP_INFO="$APP/Contents/Info.plist"

value() { plutil -extract "$2" raw -o - "$1"; }

for key in CFBundleVersion CFBundleShortVersionString; do
    if [[ "$(value "$INSTALLER_INFO" $key)" != "$(value "$APP_INFO" $key)" ]]; then
        echo "安裝程式與輸入法的 $key 不一致。" >&2
        exit 1
    fi
done

if grep -rlaF "$HOME" "$INSTALLER"; then
    echo "上列檔案含有本機路徑，不可發布。" >&2
    exit 1
fi

codesign --verify --deep --strict "$APP"
codesign --verify --deep --strict "$INSTALLER"

VERSION="$(value "$APP_INFO" CFBundleShortVersionString)"
ARCHIVE="$OUTPUT_DIR/Attune-${VERSION// /-}.zip"
UPDATE_INFO="$OUTPUT_DIR/attune-update.plist"

mkdir -p "$OUTPUT_DIR"
rm -f "$ARCHIVE" "$UPDATE_INFO"
ditto -c -k --norsrc --noextattr --keepParent "$INSTALLER" "$ARCHIVE"

plutil -create xml1 "$UPDATE_INFO"
for key in CFBundleIdentifier CFBundleVersion CFBundleShortVersionString; do
    plutil -insert $key -string "$(value "$APP_INFO" $key)" "$UPDATE_INFO"
done
plutil -insert UpdateInfoSite -string "https://github.com/Archcross/attune/releases/latest" "$UPDATE_INFO"
plutil -insert Description -xml "$(plutil -convert xml1 -o - "$SOURCE_DIR/UpdateDescription.plist" | sed -n '/<dict>/,/<\/dict>/p')" "$UPDATE_INFO"
plutil -lint "$UPDATE_INFO"

shasum -a 256 "$ARCHIVE" "$UPDATE_INFO"

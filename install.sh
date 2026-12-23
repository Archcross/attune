#!/bin/bash
# 知音（ArchCross Attune）終端機安裝腳本。安裝與更新用同一行：
#
#   curl -fsSL https://raw.githubusercontent.com/Archcross/attune/main/install.sh | bash
#
# 從 GitHub Release 下載最新版，放進 ~/Library/Input Methods，再向系統註冊。
# 不需要管理者密碼。設定、詞庫與學習紀錄存在別處，更新時不會動到。

set -euo pipefail

RELEASES="https://github.com/Archcross/attune/releases"
BUNDLE_ID="com.archcross.inputmethod.Attune"
INPUT_METHODS="$HOME/Library/Input Methods"
TARGET="$INPUT_METHODS/Attune.app"
WORK=""
OLD_APP=""

fail() {
    echo "安裝失敗：$1" >&2
    exit 1
}

# 中途失敗或被中斷時，把舊版放回原位。
cleanup() {
    if [[ -n "$OLD_APP" && -d "$OLD_APP" && ! -e "$TARGET" ]] && ! mv "$OLD_APP" "$TARGET"; then
        echo "舊版保留在：$OLD_APP" >&2
        return
    fi
    if [[ -n "$WORK" ]]; then
        rm -rf "$WORK"
    fi
}

value() { plutil -extract "$2" raw -o - "$1"; }

download() { curl -fsSL --retry 2 --connect-timeout 15 -o "$2" "$1"; }

main() {
    [[ "$(uname -s)" == "Darwin" ]] || fail "知音只支援 macOS。"
    [[ "$(id -u)" != "0" ]] || fail "請不要加 sudo，知音要裝在你自己的帳號裡。"
    local system
    system="$(sw_vers -productVersion)"
    [[ "${system%%.*}" -ge 13 ]] || fail "知音需要 macOS 13 以上，這台是 ${system}。"

    # 和安裝位置在同一個磁碟，替換時只是改名，不會停在複製到一半。
    mkdir -p "$HOME/Library/Caches" "$INPUT_METHODS"
    WORK="$(mktemp -d "$HOME/Library/Caches/attune-install.XXXXXX")"
    trap cleanup EXIT
    trap 'exit 130' INT TERM HUP

    local info="$WORK/attune-update.plist" version
    download "$RELEASES/latest/download/attune-update.plist" "$info" || fail "無法取得最新版本資訊，請檢查網路後再試。"
    version="$(value "$info" CFBundleShortVersionString)" || fail "版本資訊格式不正確。"
    [[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "版本資訊格式不正確。"

    echo "下載知音 ${version}…"
    download "$RELEASES/download/v$version/Attune-$version.zip" "$WORK/Attune.zip" || fail "無法下載安裝檔，請檢查網路後再試。"
    ditto -x -k "$WORK/Attune.zip" "$WORK/unpacked" || fail "安裝檔無法解壓縮。"

    local app="$WORK/unpacked/AttuneInstaller.app/Contents/Resources/Attune.app"
    codesign --verify --deep --strict "$app" 2>/dev/null || fail "安裝檔不完整。"
    [[ "$(value "$app/Contents/Info.plist" CFBundleIdentifier)" == "$BUNDLE_ID" &&
        "$(value "$app/Contents/Info.plist" CFBundleShortVersionString)" == "$version" ]] ||
        fail "安裝檔內容與版本資訊不符。"
    # 有些終端機會替下載的檔案加上隔離標記，留著會讓系統擋下知音。
    xattr -dr com.apple.quarantine "$app" 2>/dev/null || true

    echo "安裝中…"
    local updating=""
    if [[ -e "$TARGET" ]]; then
        updating=1
        OLD_APP="$WORK/Attune-old.app"
        mv "$TARGET" "$OLD_APP" || fail "無法移開舊版。"
    fi
    mv "$app" "$TARGET" || fail "無法寫入 ${INPUT_METHODS}。"

    # 結束執行中的舊版，系統會在下次打字時啟動新版。
    killall -9 Attune 2>/dev/null || true

    if ! "$TARGET/Contents/MacOS/Attune" install >"$WORK/register.log" 2>&1; then
        cat "$WORK/register.log" >&2
        echo "知音 $version 已放進 ${INPUT_METHODS}，但系統沒有完成註冊。" >&2
        echo "請登出再登入，然後到「系統設定 → 鍵盤 → 輸入方式」加入「知音」。" >&2
        exit 1
    fi

    if [[ -n "$updating" ]]; then
        echo "已更新到知音 ${version}。如果有 App 打不出字，請重開那個 App。"
    else
        echo "已安裝知音 ${version}。請依系統提示啟用；沒有出現提示時，到「系統設定 → 鍵盤 → 輸入方式」加入「知音」。"
    fi
}

# 放在最後一行：腳本沒有下載完整時，什麼都不會執行。
main "$@"

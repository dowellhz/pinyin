#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source_app="$PWD/build/local/QingPin.app"
if [[ ! -d "$source_app" || ! -x build/local/register ]] || ! python3 Tools/smart.py --check-bundle "$source_app"; then
    ./build.sh --local
fi
codesign --verify --strict "$source_app"
folder="$HOME/Library/Input Methods"
dest="$folder/QingPin.app"
mkdir -p "$folder"
if [[ -e "$dest" ]]; then
    identifier=$(plutil -extract CFBundleIdentifier raw -o - "$dest/Contents/Info.plist")
    if [[ "$identifier" != local.inputmethod.QingPin || -L "$dest" ]]; then
        echo "安装位置已有其他应用，请先检查 $dest"
        exit 1
    fi
    backup="$HOME/.Trash/QingPin-$(date +%Y%m%d-%H%M%S).app"
    mv "$dest" "$backup"
    echo "旧版已移入废纸篓。"
fi
ditto "$source_app" "$dest"
codesign --verify --strict "$dest"
echo "已安装到 $dest"
# macOS keeps the old process across an update and starts the new one on next use.
pkill -U "$UID" -x QingPin || true
if build/local/register "$dest" && build/local/register --check; then
    echo "已启用。请从菜单栏的输入法列表选择「字在输入法」。"
else
    echo "请到「系统设置 → 键盘 → 文本输入 → 编辑 → ＋ → 简体中文」添加「字在输入法」。"
    echo "若列表里还没有字在输入法，请注销后重新登录。"
fi

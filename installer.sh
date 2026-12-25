#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=13.0
app=build/QingPin.app
if [[ ! -d "$app" ]] || ! python3 Tools/smart.py --check-bundle "$app"; then ./build.sh; fi
installer=build/安装轻拼.app
work=$(mktemp -d "$PWD/build/installer.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
bundle="$work/安装轻拼.app"
contents="$bundle/Contents"
mkdir -p "$contents"/{Helpers,MacOS,Resources}
ditto "$app" "$contents/Helpers/QingPin.app"
python3 Tools/smart.py --check-bundle "$contents/Helpers/QingPin.app"
cp "$app/Contents/Resources/QingPin.icns" "$contents/Resources/"
cp Installer/Info.plist "$contents/"
for key in CFBundleVersion CFBundleShortVersionString; do
    value=$(plutil -extract "$key" raw -o - "$app/Contents/Info.plist")
    plutil -insert "$key" -string "$value" "$contents/Info.plist"
done
clang -Os -fobjc-arc -Wall -Wextra -Werror -ISources -framework Cocoa -framework Security -framework Carbon \
    Installer/main.m Sources/{Install,Registration}.m -o "$contents/MacOS/QingPinInstaller"
codesign --force --sign - --timestamp=none "$bundle"
if [[ -e "$installer" ]]; then mv "$installer" "$work/old.app"; fi
mv "$bundle" "$installer"
echo "已生成 $installer"

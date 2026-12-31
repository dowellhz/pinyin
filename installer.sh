#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
MACOSX_DEPLOYMENT_TARGET=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
export MACOSX_DEPLOYMENT_TARGET
app=build/QingPin.app
./build.sh
installer=build/ZiZaiInstaller.app
work=$(mktemp -d "$PWD/build/installer.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
bundle="$work/ZiZaiInstaller.app"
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
clang -arch arm64 -arch x86_64 -Os -std=c11 -fobjc-arc -Wall -Wextra -Werror -ISources -framework Cocoa -framework Security -framework Carbon \
    Installer/main.m Sources/{Install,Registration}.m -o "$contents/MacOS/QingPinInstaller"
codesign --force --sign - --timestamp=none "$bundle"
if [[ -e "$installer" ]]; then mv "$installer" "$work/old.app"; fi
mv "$bundle" "$installer"
echo "已生成 $installer"

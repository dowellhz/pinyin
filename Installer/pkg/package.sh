#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
app=build/QingPin.app
if [[ ! -d "$app" ]] || ! python3 Tools/smart.py --check-bundle "$app"; then ./build.sh --local; fi
codesign --verify --strict "$app"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
work=$(mktemp -d "$PWD/build/package.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/payload" "$work/resources"
ditto "$app" "$work/payload/QingPin.app"
cp Installer/pkg/*.html "$work/resources/"
pkgbuild --analyze --root "$work/payload" "$work/Components.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$work/Components.plist"
plutil -replace 0.BundleOverwriteAction -string upgrade "$work/Components.plist"
pkgbuild --root "$work/payload" --install-location "/Library/Input Methods" \
    --component-plist "$work/Components.plist" --identifier local.inputmethod.QingPin.pkg \
    --version "$version" "$work/QingPinCore.pkg"
productbuild --distribution Installer/pkg/Distribution.xml --package-path "$work" \
    --resources "$work/resources" "$work/QingPin.pkg"
pkgutil --expand-full "$work/QingPin.pkg" "$work/unpacked"
installed="$work/unpacked/QingPinCore.pkg/Payload/QingPin.app"
codesign --verify --strict "$installed"
python3 Tools/smart.py --check-bundle "$installed"
cmp "$app/Contents/Resources/words.bin" "$installed/Contents/Resources/words.bin"
cmp "$app/Contents/MacOS/QingPin" "$installed/Contents/MacOS/QingPin"
"$installed/Contents/MacOS/QingPin" --check
mv "$work/QingPin.pkg" build/QingPin.pkg
du -h build/QingPin.pkg

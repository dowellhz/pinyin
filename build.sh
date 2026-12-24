#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=13.0
mkdir -p build
app="build/QingPin.app/Contents"
res="$app/Resources"
mkdir -p "$res" "$app/MacOS"
cp Resources/Info.plist "$app/"
plutil -lint "$app/Info.plist" Resources/InfoPlist.strings
for lang in zh-Hans en; do
    mkdir -p "$res/$lang.lproj"
    cp Resources/InfoPlist.strings "$res/$lang.lproj/"
done
python3 Tools/smart.py
codesign --force --sign - --timestamp=none "$app/Frameworks/libonnxruntime.dylib"
clang -Os -fobjc-arc -Wall -Wextra -Wno-unused-parameter -framework Cocoa -framework InputMethodKit -framework Security -framework Carbon -lsqlite3 \
    Sources/*.m build/SmartRanker.o -lc++ -o "$app/MacOS/QingPin"
clang -Os -fobjc-arc -framework CoreGraphics -framework ImageIO -framework Foundation Tools/icon.m -o build/icon
mkdir -p build/QingPin.iconset
build/icon "$res/Menu.pdf" build/QingPin.iconset
python3 Tools/icns.py build/QingPin.iconset "$res/QingPin.icns"
clang -Os -fobjc-arc -framework Foundation -framework Carbon -ISources Sources/Registration.m Tools/register.m -o build/register
cp Data/COPYING Data/THUOCL-LICENSE "$res/"
cp Data/NOTICE.md "$res/NOTICE.md"
python3 Tools/lexicon.py build/words.next "$@"
mv build/words.next "$res/words.bin"
codesign --force --sign - --timestamp=none build/QingPin.app
codesign --verify --deep --strict build/QingPin.app
du -sh build/QingPin.app

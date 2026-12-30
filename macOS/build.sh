#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if (( $# )); then echo "Usage: ./macOS/build.sh" >&2; exit 64; fi
mkdir -p build
out=$(mktemp -d "$PWD/build/mac-store.XXXXXXXX")
echo "Mac archive workspace: $out"
umask 022
MACOSX_DEPLOYMENT_TARGET=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
export MACOSX_DEPLOYMENT_TARGET
clang -Wall -Wextra -Werror -std=c11 -fobjc-arc -framework Cocoa -framework Carbon \
    Tests/StoreSetupTests.m -o "$out/test-links"
"$out/test-links"
python3 macOS/project.py "$out"
sign=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=-)
if [[ -n ${DEVELOPMENT_TEAM:-} ]]; then sign=("DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM"); fi
xcodebuild -project "$out/ZiZai.xcodeproj" -scheme ZiZai -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$out/dd" \
    -archivePath "$out/ZiZai.xcarchive" \
    "${sign[@]}" archive >"$out/xcode.log" 2>&1 || { tail -60 "$out/xcode.log"; exit 1; }
host="$out/ZiZai.xcarchive/Products/Applications/ZiZai.app"
ime="$host/Contents/Helpers/ZiZaiIME.app"
codesign --verify --strict --deep "$host"
python3 Tools/smart.py --check-bundle "$ime"
python3 macOS/verify.py "$host"
if [[ ${CHECK_DESKTOP:-0} == 1 ]]; then
    "$ime/Contents/MacOS/ZiZaiIME" --check 2>&1 | tee "$out/check.log"
    grep -q 'Candidate window visible' "$out/check.log"
    if grep -Ei 'could not register|failed.*register|_createConnection.*error' "$out/check.log"; then
        echo "InputMethodKit registration failed" >&2
        exit 1
    fi
fi
echo "Archive: $out/ZiZai.xcarchive"
if [[ -z ${DEVELOPMENT_TEAM:-} ]]; then echo "Local ad hoc signature only. Do not upload."; fi

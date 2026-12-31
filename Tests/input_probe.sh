#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
case "${1:-}" in
build)
    # Build in isolation. Do not change the signature or contents of a release.
    test -s build/SmartRanker.o && test -d build/QingPin.app || { echo "Run ./build.sh first"; exit 1; }
    out=$(mktemp -d build/input-probe.XXXXXXXX)
    app="$out/QingPin.app"
    ditto build/QingPin.app "$app"
    MACOSX_DEPLOYMENT_TARGET=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
    export MACOSX_DEPLOYMENT_TARGET
    clang -arch arm64 -arch x86_64 -O3 -fno-math-errno -fobjc-arc -Wall -Wextra -Werror \
        -DQP_NATIVE_ONLY -DQP_INPUT_PROBE -ISources -std=c11 -framework Cocoa -framework InputMethodKit \
        -framework Security -framework Carbon -lsqlite3 Sources/*.m Tests/InputProbe.m build/SmartRanker.o \
        -lc++ -framework Accelerate -o "$app/Contents/MacOS/QingPin"
    codesign --force --sign "${QP_PROBE_IDENTITY:--}" --timestamp=none --options runtime "$app"
    codesign --verify --strict --deep "$app"
    python3 Tools/smart.py --check-bundle "$app"
    echo "$app"
    ;;
sample)
    exe="$HOME/Library/Input Methods/QingPin.app/Contents/MacOS/QingPin"
    pid=$(pgrep -u "$(id -u)" -x QingPin)
    [[ "$pid" =~ ^[0-9]+$ ]] && [[ "$(ps -p "$pid" -o comm=)" == "$exe" ]] || exit 2
    nm "$exe" | grep ' T _QPStartInputProbe$' >/dev/null || { echo "Expected diagnostic build"; exit 2; }
    file="$HOME/Library/Caches/ZiZai-input-probe.json"
    previous=$(stat -f %i "$file" 2>/dev/null || true)
    kill -INFO "$pid"
    for ((i=0; i<40; i++)); do
        sleep 0.05
        if [[ -s "$file" && ! -L "$file" && "$(stat -f %i "$file")" != "$previous" ]]; then
            cat "$file"
            echo
            exit 0
        fi
    done
    echo "No fresh snapshot" >&2
    exit 3
    ;;
web)
    out=$(mktemp -d build/web-input.XXXXXXXX)
    app="$out/WebProbe.app"
    mkdir -p "$app/Contents/MacOS"
    cat >"$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.zizai.webtest</string>
<key>CFBundleExecutable</key><string>WebProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
    clang -std=c11 -fobjc-arc -Wall -Wextra -Werror -framework Cocoa -framework WebKit -framework Carbon \
        Tests/DesktopWebInput.m -o "$app/Contents/MacOS/WebProbe"
    codesign -fs - "$app"
    open -W -n --stdout "$PWD/$out/result" --stderr "$PWD/$out/err" "$app"
    cat "$out/result"
    grep -qx 'Desktop WebKit PASS' "$out/result"
    ;;
*) echo "Usage: bash Tests/input_probe.sh build|sample|web" >&2; exit 64 ;;
esac

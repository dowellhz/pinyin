#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
MACOSX_DEPLOYMENT_TARGET=$(plutil -extract LSMinimumSystemVersion raw Resources/Info.plist)
export MACOSX_DEPLOYMENT_TARGET
dest=build
arch=(-arch arm64 -arch x86_64)
mkdir -p build
export COPYFILE_DISABLE=1
model_args=()
if [[ ${1:-} == --independent-model ]]; then
    model_args=(--native "${2:?specify a directory containing lm.qpc}")
    shift 2
    umask 077
    mkdir -p build/qp-train
    out=$(mktemp -d build/qp-train/independent.XXXXXXXX)
else
    # Custom imports and system dictionaries must never populate the public staging path.
    if (( $# )); then
        dest=build/local
        umask 077
        mkdir -p "$dest"
    fi
    # Stage from an empty tree so a previous build cannot leave old weights
    # or an unused runtime inside the new signed bundle.
    out=$(mktemp -d build/stage.XXXXXXXX)
    trap 'rm -rf "$out"' EXIT
fi
app="$out/QingPin.app/Contents"
res="$app/Resources"
mkdir -p "$res" "$app/MacOS"
cp Resources/Info.plist "$app/"
plutil -lint "$app/Info.plist" Resources/InfoPlist.strings
for lang in zh-Hans en; do
    mkdir -p "$res/$lang.lproj"
    cp Resources/InfoPlist.strings "$res/$lang.lproj/"
done
python3 -m macOS.resources "$out" ${model_args[@]+"${model_args[@]}"} "$@"
flags=("${arch[@]}" -O3 -fno-math-errno -fobjc-arc -Wall -Wextra -Werror -DQP_NATIVE_ONLY)
clang++ "${flags[@]}" -std=c++17 -c Sources/SmartRanker.mm -o "$out/SmartRanker.o"
clang "${flags[@]}" -std=c11 -framework Cocoa -framework InputMethodKit -framework Security -framework Carbon -lsqlite3 \
    Sources/*.m "$out/SmartRanker.o" -lc++ -framework Accelerate -o "$app/MacOS/QingPin"
clang -Os -std=c11 -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework Carbon -ISources Sources/Registration.m Tools/register.m -o "$out/register"
codesign --force --sign - --timestamp=none "$out/QingPin.app"
codesign --verify --deep --strict "$out/QingPin.app"
if [[ ${#model_args[@]} -eq 0 ]]; then
    python3 Tools/smart.py --check-bundle "$out/QingPin.app"
    for item in icon register SmartRanker.o QingPin.iconset QingPin.app; do
        if [[ -e $dest/$item ]]; then mv "$dest/$item" "$out/previous-$item"; fi
        if ! mv "$out/$item" "$dest/$item"; then
            if [[ -e $out/previous-$item ]]; then mv "$out/previous-$item" "$dest/$item"; fi
            exit 1
        fi
    done
    du -sh "$dest/QingPin.app"
    exit 0
fi
du -sh "$out/QingPin.app"

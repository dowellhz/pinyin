#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=13.0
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
ranker=("$out/SmartRanker.o" -lc++ -framework Accelerate)
python3 Tools/smart.py --output "$out" ${model_args[@]+"${model_args[@]}"}
clang -O3 -fno-math-errno -fobjc-arc -Wall -Wextra -Werror -framework Cocoa -framework InputMethodKit -framework Security -framework Carbon -lsqlite3 \
    Sources/*.m "${ranker[@]}" -o "$app/MacOS/QingPin"
clang -Os -fobjc-arc -Wall -Wextra -Werror -framework CoreGraphics -framework CoreText -framework ImageIO -framework Foundation Tools/icon.m -o "$out/icon"
mkdir -p "$out/QingPin.iconset"
"$out/icon" "$res/Menu.pdf" "$out/QingPin.iconset"
python3 Tools/icns.py "$out/QingPin.iconset" "$res/QingPin.icns"
clang -Os -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework Carbon -ISources Sources/Registration.m Tools/register.m -o "$out/register"
cp Data/THUOCL-LICENSE Data/jieba-LICENSE Data/pypinyin-LICENSE Data/phrase-pinyin-data-LICENSE "$res/"
python3 Tools/lexicon.py "$out/words.next" "$@"
mv "$out/words.next" "$res/words.bin"
codesign --force --sign - --timestamp=none "$out/QingPin.app"
codesign --verify --deep --strict "$out/QingPin.app"
if [[ ${#model_args[@]} -eq 0 ]]; then
    python3 Tools/smart.py --check-bundle "$out/QingPin.app"
    for item in icon register SmartRanker.o QingPin.iconset QingPin.app; do
        if [[ -e build/$item ]]; then mv "build/$item" "$out/previous-$item"; fi
        if ! mv "$out/$item" "build/$item"; then
            if [[ -e $out/previous-$item ]]; then mv "$out/previous-$item" "build/$item"; fi
            exit 1
        fi
    done
    du -sh build/QingPin.app
    exit 0
fi
du -sh "$out/QingPin.app"

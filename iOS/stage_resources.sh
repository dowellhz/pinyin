#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dest="$PWD/build/ios-resources/QingPinData"
if [[ ! -s "$dest/words.bin" || ! -s "$dest/Smart/lm.qpc" ]]; then
    mkdir -p "$dest/Smart"
    python3 "$PWD/Tools/lexicon.py" "$dest/words.next"
    mv "$dest/words.next" "$dest/words.bin"
    cp "$PWD/Resources/short.qps" "$PWD/Resources/pairs.qpl" "$PWD/Resources/name-scores.json" "$dest/"
    cp "$PWD/Resources/Smart/lm.qpc" "$PWD/Resources/Smart/model.json" \
       "$PWD/Resources/Smart/vocab.json" "$PWD/Resources/Smart/variants.qpv" \
       "$PWD/Resources/Smart/NOTICE" "$dest/Smart/"
fi
if [[ -d "$PWD/iOS/Themes" ]]; then
    rm -rf "$dest/Themes"
    cp -R "$PWD/iOS/Themes" "$dest/Themes"
fi

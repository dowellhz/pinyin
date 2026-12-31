#!/bin/bash
# Test in a separate resource tree. Never change an installed or signed app.
set -euo pipefail
cd "$(dirname "$0")/../.."
s=build/qp-train/scale
input="${1:?specify the exported small scorer directory}"
ort=build/smart/onnxruntime-osx-arm64-1.23.2
app=build/QingPin.app/Contents
root=$(mktemp -d "$s/replay.XXXXXXXX")
mkdir -p "$root/Resources/Smart/Compact" "$root/Frameworks"
cp "$app/Resources/words.bin" "$root/Resources/"
cp build/smart/ms/{vocab.json,lm_step.ort} "$root/Resources/Smart/"
cp "$ort/lib/libonnxruntime.1.23.2.dylib" "$root/Frameworks/libonnxruntime.dylib"
flags=(-fobjc-arc -ISources -Wall -Wextra -Werror -Os)
clang++ -DQP_TRAINING_ORT -ITraining/solo "${flags[@]}" -isystem "$ort/include" -std=c++17 -c Sources/SmartRanker.mm -o "$root/SmartRanker.o"
clang "${flags[@]}" -framework Cocoa -framework Carbon -lsqlite3 Sources/{English,Learning,QuickText,Candidate,Engine,Session,Client}.m Tests/SmartTests.m "$root/SmartRanker.o" -lc++ -o "$root/test"
"$root/test" "$root" Tests/RankingCases.tsv
cp "$input/"{small-vocab.json,small.onnx,small.json} "$root/Resources/Smart/Compact/"
"$root/test" "$root" Tests/RankingCases.tsv
printf '{}\n' > "$root/Resources/Smart/Compact/small.json"
"$root/test" "$root" Tests/RankingCases.tsv

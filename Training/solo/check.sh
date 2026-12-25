#!/bin/bash
# Build only in a fresh, private tree. Never launch an app, sign or install it.
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
export MACOSX_DEPLOYMENT_TARGET=13.0
base=build/qp-train
model="${1:?path to independent export}"
mkdir -p "$base/solo"
root=$(mktemp -d "$base/solo/test.XXXXXXXX")
python3 - "$root" "$model" <<'PY'
import sys
from pathlib import Path
from Tools.smart import prepare

root,model=map(Path,sys.argv[1:])
prepare(root,root/"SmartRanker.o",offline=True,standalone=model)
assert not (root/"Resources/Smart/lm_step.ort").exists()
if (model/"lm.qpc").exists():
    assert not (root/"Frameworks/libonnxruntime.dylib").exists()
print(root)
PY
if [[ -n ${2:-} ]]; then
    cp "$2" "$root/Resources/words.bin"
elif [[ -f "$base/data-v2/words.bin" ]]; then
    cp "$base/data-v2/words.bin" "$root/Resources/"
else
    echo "Using the current public dictionary for a fresh checkout."
    python3 Tools/lexicon.py "$root/Resources/words.bin"
fi
shasum -a 256 "$root/Resources/words.bin"
flags=(-fobjc-arc -ISources -Wall -Wextra -Werror -Os)
clang "${flags[@]}" -framework Cocoa -framework Carbon -framework Accelerate -lsqlite3 Sources/{English,Learning,QuickText,WritingTask,Engine,Session,Client}.m Tests/SmartTests.m "$root/SmartRanker.o" -lc++ -o "$root/test"
"$root/test" "$root" Tests/RankingCases.tsv

#!/bin/bash
# Exercise an isolated native build and its exact dictionary and object file.
# Do not start the app, load a personal profile or change any input source.
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
export MACOSX_DEPLOYMENT_TARGET=13.0
app=${1:?path to the locally built QingPin.app}
contents="$app/Contents"
obj="$(dirname "$app")/SmartRanker.o"
db="$contents/Resources/words.bin"
model="$contents/Resources/Smart"
test -s "$obj" && test -s "$db" && test -s "$model/lm.qpc" || exit 2
codesign --verify --deep --strict "$app"
python3 - "$model" <<'PY'
from pathlib import Path
from Tools.smart import standalone_files
import sys
root=Path(sys.argv[1])
if set(root.iterdir())!=set(standalone_files(root)):
    raise SystemExit("Unexpected native resources")
PY
mkdir -p build/qp-train/solo
out=$(mktemp -d build/qp-train/solo/qa.XXXXXXXX)
flags=(-ISources -Wall -Wextra -Werror -fobjc-arc -Os -framework Cocoa -framework Carbon -lsqlite3)
common=(Sources/{English,Learning,QuickText,WritingTask,Engine,Session}.m)
for src in "${common[@]}" Sources/{Client,InputModes,Layout}.m; do
    clang -ISources -Wall -Wextra -Werror -fobjc-arc -Os -c "$src" -o "$out/$(basename "$src" .m).o"
done
objects=("$out"/*.o)
for suite in Session Client Learning Personalization Productivity Smart; do
    extra=()
    if [[ "$suite" = Smart ]]; then extra=("$obj" -lc++ -framework Accelerate); fi
    clang "${flags[@]}" "${objects[@]}" "Tests/${suite}Tests.m" ${extra[@]+"${extra[@]}"} -o "$out/$suite"
    if [[ "$suite" = Smart ]]; then
        "$out/$suite" "$contents" Tests/RankingCases.tsv
    else
        "$out/$suite" "$db"
    fi
done
clang -fobjc-arc -Wall -Wextra -Werror -ISources -framework Foundation Sources/WritingTask.m Tests/WritingTests.m -o "$out/writing"
"$out/writing"
codesign --verify --deep --strict "$app"
echo "Verified native application resources, ranking and headless input tests."

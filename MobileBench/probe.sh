#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/mobile-bench
mkdir -p "$out"
app=${1:-build/QingPin.app}
delay=${2:-35}
if [[ ! -f "$app/Contents/Resources/words.bin" || ! -f build/SmartRanker.o ]]; then
    echo '需要先运行 ./build.sh 并提供构建出的 .app 路径' >&2
    exit 1
fi
[[ $delay =~ ^[0-9]{1,4}$ ]] || exit 2
export MACOSX_DEPLOYMENT_TARGET=13.0
python3 Tools/smart.py --check-bundle "$app"
clang -ISources -O2 -fobjc-arc -Wall -Wextra -Werror -framework Foundation -framework Accelerate -lc++ \
    Sources/Candidate.m Sources/Engine.m Sources/English.m Sources/Learning.m -lsqlite3 build/SmartRanker.o MobileBench/probe.m -o "$out/probe"
for mode in base smart; do
    "$out/probe" "$app/Contents" MobileBench/cases.tsv "$mode" "$delay" > "$out/$mode.jsonl"
    node MobileBench/bench.js score "$out/$mode.jsonl" "字在 · $mode" "$out/$mode.json" "$delay"
done
node MobileBench/bench.js compare "$out/base.json" "$out/smart.json"
node MobileBench/bench.js build "$out/base.json" "$out/smart.json"

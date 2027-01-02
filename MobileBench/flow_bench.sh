#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/flow-bench
mkdir -p "$out"
app=${1:-build/QingPin.app}
clauses=${2:-800}
realtime_clauses=${3:-60}

if [[ ! -f "$app/Contents/Resources/words.bin" || ! -f build/SmartRanker.o ]]; then
    echo "需要先运行 ./build.sh 生成 $app 与 build/SmartRanker.o" >&2
    exit 1
fi

clang -std=c11 -ISources -O2 -fobjc-arc -Wall -Wextra -Werror \
    -framework Cocoa -framework Carbon -framework InputMethodKit -framework Accelerate -lsqlite3 -lc++ \
    Sources/Candidate.m Sources/Engine.m Sources/English.m Sources/Learning.m \
    Sources/QuickText.m Sources/Session.m Sources/Client.m Sources/InputModes.m \
    build/SmartRanker.o MobileBench/flow_bench.m -o "$out/flow-bench"

chmod +x "$out/flow-bench"

# 1. Long-horizon full-lexicon (3,900 -> 4,000+ pruning) marathon across 4 empirical error rates:
for rate in 0.00 0.02 0.05 0.09; do
    tag=${rate/./_}
    profile="desktop"
    if [[ "$rate" == "0.09" ]]; then
        profile="mobile"
    fi
    "$out/flow-bench" "$app/Contents" \
        --clauses "$clauses" \
        --preload-learned 3900 \
        --error-rate "$rate" \
        --profile "$profile" \
        --clock virtual \
        --json "$out/soak_${profile}_err_${tag}.json"
done

# 2. Real-time NSRunLoop human-cadence concurrency & async lateRanking flip probe (5% desktop error rate):
if [[ "$realtime_clauses" -gt 0 ]]; then
    "$out/flow-bench" "$app/Contents" \
        --clauses "$realtime_clauses" \
        --preload-learned 3900 \
        --error-rate 0.05 \
        --profile desktop \
        --clock realtime \
        --json "$out/realtime_desktop_err_0_05.json"
fi

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
d=${1:-build/qp-train/solo}
if [[ -e "$d/final/frozen.json" || -e "$d/frozen.json" ]]; then
    echo "Choose a new output directory to preserve the frozen runner." >&2
    exit 1
fi
ort=build/smart/onnxruntime-osx-arm64-1.23.2
mkdir -p "$d"
export MACOSX_DEPLOYMENT_TARGET=13.4
flags=(-fobjc-arc -ISources -Wall -Wextra -Werror -O3 -fno-math-errno)
clang++ "${flags[@]}" -DQP_TRAINING_ORT -ITraining/solo -isystem "$ort/include" -std=c++17 -c Training/solo/replay.mm -o "$d/replay.o"
clang "${flags[@]}" Sources/{English,Candidate,Engine}.m "$d/replay.o" -lc++ -framework Cocoa -framework Accelerate -o "$d/replay"

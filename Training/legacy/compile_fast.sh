#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
d=build/qp-train/scale
ort=build/smart/onnxruntime-osx-arm64-1.23.2
flags=(-fobjc-arc -ISources -Wall -Wextra -Werror -O2)
clang++ -DQP_TRAINING_ORT -ITraining/solo "${flags[@]}" -I"$ort/include" -std=c++17 -c Training/legacy/fast.mm -o "$d/fast.o"
clang "${flags[@]}" Sources/{English,Candidate,Engine}.m "$d/fast.o" -lc++ -framework Cocoa -o "$d/fast"

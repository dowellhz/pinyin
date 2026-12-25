#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=build/qp-train/scale
ort=build/smart/onnxruntime-osx-arm64-1.23.2
flags=(-fobjc-arc -ISources -Wall -Wextra -Werror -O2)
clang++ "${flags[@]}" -I"$ort/include" -std=c++17 -c Training/fast.mm -o "$d/fast.o"
clang "${flags[@]}" Sources/{English,Engine}.m "$d/fast.o" -lc++ -framework Cocoa -o "$d/fast"

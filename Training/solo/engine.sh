#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
export MACOSX_DEPLOYMENT_TARGET=13.4
d=build/qp-train/solo
ort=build/smart/onnxruntime-osx-arm64-1.23.2
flags=(-fobjc-arc -ISources -Wall -Wextra -Werror -O3 -fno-math-errno)
for target in native ort; do
  opts=(-DQP_TRAINING_ORT -ITraining/solo -isystem "$ort/include")
  if [[ "$target" == native ]]; then opts=(-DQP_NATIVE_ONLY); fi
  clang++ "${flags[@]}" "${opts[@]}" -std=c++17 -c Training/solo/engine.mm -o "$d/engine-$target.o"
  clang "${flags[@]}" Sources/{English,Candidate,Engine}.m "$d/engine-$target.o" -lc++ -framework Cocoa -framework Accelerate -o "$d/engine-$target"
done
clang++ "${flags[@]}" -DQP_NATIVE_ONLY -std=c++17 -c Training/solo/native_tests.mm -o "$d/native-tests.o"
clang "${flags[@]}" Sources/{English,Candidate,Engine}.m "$d/native-tests.o" -lc++ -framework Cocoa -framework Accelerate -o "$d/native-tests"
"$d/native-tests" Resources/Smart

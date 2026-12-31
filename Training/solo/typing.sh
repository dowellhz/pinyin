#!/bin/bash
# Compile the app's key handling and scorer with the same production compiler options.
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
export MACOSX_DEPLOYMENT_TARGET=13.0
d=${1:-build/qp-train/solo}
backends=(native ort)
if [[ ${2:-} == --native-only ]]; then
    backends=(native)
elif [[ -n ${2:-} ]]; then
    echo "Usage: $0 [output-directory] [--native-only]" >&2
    exit 2
fi
if [[ -e "$d/final/frozen.json" || -e "$d/frozen.json" ]]; then
    echo "Choose a new output directory to preserve the frozen runners." >&2
    exit 1
fi
ort=build/smart/onnxruntime-osx-arm64-1.23.2
mkdir -p "$d"
flags=(-fobjc-arc -ISources -Wall -Wextra -Werror)
for backend in "${backends[@]}"; do
  opts=(-Os -DQP_TRAINING_ORT -ITraining/solo -isystem "$ort/include")
  if [[ "$backend" == native ]]; then opts=(-DQP_NATIVE_ONLY -O3 -fno-math-errno); fi
  clang++ "${flags[@]}" "${opts[@]}" -std=c++17 -c Training/solo/typing.mm -o "$d/typing-$backend.o"
  clang "${flags[@]}" -Os Sources/{English,Candidate,Engine,Session,Learning,QuickText}.m "$d/typing-$backend.o" \
      -lc++ -framework Cocoa -framework Accelerate -framework Carbon -lsqlite3 -o "$d/typing-$backend"
done

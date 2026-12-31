#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if [[ ! -f build/mobile-bench/MobileBench.html ]]; then node MobileBench/bench.js build; fi
echo '请仅在可信局域网使用。这个临时服务只提供评测页面，不接收结果。'
node MobileBench/bench.js serve --lan

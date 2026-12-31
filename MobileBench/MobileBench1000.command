#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
echo '请仅在可信局域网使用。服务仅提供开发集网页，不接收成绩。按 Control+C 停止。'
node MobileBench/suite/cli.js serve dev --lan

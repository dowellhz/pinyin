#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
export MACOSX_DEPLOYMENT_TARGET=13.0
mkdir -p build/headless
if [[ ${1:-} == --check-mac ]]; then
    swiftc -module-cache-path build/headless/modules MobileBench/MacReplay.swift -o build/headless/check-mac
    exec build/headless/check-mac --check qingpin sogou baidu
fi
delay=5
local_dict=0
external=
extra=()
while (($#)); do
    case "$1" in
        --adapter|--isolated-mac|--split) extra+=("$1" "${2:?缺少参数}"); shift 2 ;;
        --local) local_dict=1; shift ;;
        --delay) delay=${2:?请输入毫秒数}; shift 2 ;;
        --external) external=${2:?请提供 TSV 路径}; shift 2 ;;
        -h|--help) echo '用法  ./MobileBench/headless.sh [--check-mac] [--delay 5] [--local] [--split dev|holdout] [--external 额外题库.tsv] [--adapter 名称=可执行文件] [--isolated-mac sogou,baidu]'; exit 0 ;;
        *) echo "未知参数 $1" >&2; exit 2 ;;
    esac
done
[[ "$delay" =~ ^[0-9]{1,4}$ ]] || { echo '间隔必须为 0 到 9999 的整数毫秒' >&2; exit 2; }
if [[ -n "$external" && ! -r "$external" ]]; then echo "无法读取 $external" >&2; exit 2; fi
run=$(mktemp -d "$PWD/build/headless/$(date +%Y%m%d-%H%M%S).XXXXXXXX")
work="$run/work"
mkdir "$work"
trap 'rm -rf "$work"' EXIT
echo "评测目录 $run"
python3 - "$work" <<'PY'
from pathlib import Path
import sys
from Tools.smart import prepare
root = Path(sys.argv[1])
prepare(root, root / "ranker.o", offline=True)
PY
if ((local_dict)); then
    db="$HOME/Library/Input Methods/QingPin.app/Contents/Resources/words.bin"
    [[ -r "$db" ]] || { echo '找不到本机字在词库' >&2; exit 1; }
    ln -s "$db" "$work/Resources/words.bin"
else
    python3 Tools/lexicon.py "$work/Resources/words.bin"
fi
clang -ISources -O2 -fobjc-arc -Wall -Wextra -Werror \
    -framework Cocoa -framework Carbon -framework Accelerate -lc++ -lsqlite3 \
    Sources/{Candidate,Engine,English,Learning,Session}.m "$work/ranker.o" MobileBench/replay.m -o "$work/probe"
node MobileBench/suite/headless.js "$run" "$delay" "$local_dict" "$external" "${extra[@]:-}"

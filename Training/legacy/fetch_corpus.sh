#!/bin/bash
# Fetch the exact training split and the selected Parquet row groups.
set -euo pipefail
cd "$(dirname "$0")/.."
out=${1:-build/qp-train/sources}
mkdir -p "$out"
base=https://huggingface.co/datasets
chat="$base/silver/lccc/resolve/5bd582fa28cd7143f2f9c852e08e23089d677c44/lccc_base_train.jsonl.gz?download=true"
web="$base/HuggingFaceFW/fineweb-2/resolve/af9c13333eb981300149d5ca60a8e9d659b276b9/data/cmn_Hani/train/000_00000.parquet?download=true"

fetch_piece() {
    local filename=$1 url=$2 checksum=$3
    shift 3
    if [[ ! -e "$out/$filename" ]]; then
        curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 "$@" "$url" -o "$out/$filename.download"
        printf '%s  %s\n' "$checksum" "$out/$filename.download" | shasum -a 256 -c -
        mv "$out/$filename.download" "$out/$filename"
    else
        printf '%s  %s\n' "$checksum" "$out/$filename" | shasum -a 256 -c -
    fi
}

fetch_piece chat.gz "$chat" 2162e0ed923fba62329cabf7e1493fbe59248afc94a62508e4abdea61e624627
fetch_piece web.prefix "$web" d4693e44ff30155a7460f627304f2d9a97aa322596757a62e7493427b2ed094e --range 0-689324146 --max-filesize 689324147
fetch_piece web.footer "$web" fa59cd25a0210565e830fa296a68d22e2cf9049011386168d86301d510d17cd2 --range 4833004892-4841624661 --max-filesize 8619770
fetch_piece LCCC-LICENSE https://raw.githubusercontent.com/thu-coai/CDial-GPT/master/LICENSE 03da0dd5f60f263f146b6e9c8922ddbce716ffb1ddb8cbceacb0a76f1940b366

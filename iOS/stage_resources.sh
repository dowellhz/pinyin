#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
stage_root="$root/build/ios-resources"
dest="$stage_root/QingPinData"
mkdir -p "$dest/Smart"

# 1. Verify and stage 8M model, reading index, short-word table, and open-source notices.
python3 - "$root" "$stage_root" "$dest" <<'PY'
import hashlib
from pathlib import Path
import shutil
import subprocess
import sys

root = Path(sys.argv[1])
stage_root = Path(sys.argv[2])
dest = Path(sys.argv[3])
sys.path.insert(0, str(root / "Tools"))
import smart  # noqa: E402

def sync_bytes(src: Path, dst: Path):
    data = src.read_bytes()
    if not dst.is_file() or dst.stat().st_size != len(data) or dst.read_bytes() != data:
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(data)

# Deterministic lexicon freshness check over Tools/lexicon.py, all Data/*.tsv, AND words.bin itself.
h = hashlib.sha256()
lex_tool = root / "Tools/lexicon.py"
h.update(b"tool\0" + lex_tool.read_bytes())
for tsv in sorted((root / "Data").glob("*.tsv")):
    h.update(tsv.name.encode("utf-8") + b"\0" + tsv.read_bytes())
inputs_sha = h.hexdigest()

words_bin = dest / "words.bin"
stamp_file = stage_root / "words.bin.stamp"
need_lexicon = True
if words_bin.is_file() and words_bin.stat().st_size > 0 and stamp_file.is_file():
    parts = stamp_file.read_text(encoding="utf-8").strip().split()
    if len(parts) == 2 and parts[0] == inputs_sha:
        actual_sha = hashlib.sha256(words_bin.read_bytes()).hexdigest()
        if actual_sha == parts[1]:
            need_lexicon = False

if need_lexicon:
    words_next = dest / "words.next"
    subprocess.run([sys.executable, str(lex_tool), str(words_next)], check=True)
    words_next.replace(words_bin)
    words_sha = hashlib.sha256(words_bin.read_bytes()).hexdigest()
    stamp_file.write_text(f"{inputs_sha} {words_sha}\n", encoding="utf-8")

# Validate pinned short-word, pair, name, and 8M model artifacts via Tools/smart.py.
res_src = root / "Resources"
smart_src = res_src / "Smart"
expected_top = {"words.bin", "Themes", "Smart", "NOTICE.md"}
for top_file in (
    smart.checked_short_words(res_src),
    smart.checked_pairs(res_src),
    smart.checked_names(res_src),
):
    sync_bytes(top_file, dest / top_file.name)
    expected_top.add(top_file.name)

for lic_name in ("THUOCL-LICENSE", "jieba-LICENSE", "pypinyin-LICENSE", "phrase-pinyin-data-LICENSE"):
    lic_src = root / "Data" / lic_name
    if not lic_src.is_file():
        raise FileNotFoundError(f"Missing required lexicon license: {lic_src}")
    sync_bytes(lic_src, dest / lic_name)
    expected_top.add(lic_name)

notice_text = smart.native_notice((root / "Data/NOTICE.md").read_text(encoding="utf-8"))
notice_dst = dest / "NOTICE.md"
if not notice_dst.is_file() or notice_dst.read_text(encoding="utf-8") != notice_text:
    notice_dst.write_text(notice_text, encoding="utf-8")

smart_files = smart.default_files(smart_src)
expected_smart = set()
for sf in smart_files:
    sync_bytes(sf, dest / "Smart" / sf.name)
    expected_smart.add(sf.name)

for child in (dest / "Smart").iterdir():
    if child.name not in expected_smart:
        if child.is_dir():
            shutil.rmtree(child)
        else:
            child.unlink()

for child in dest.iterdir():
    if child.name not in expected_top:
        if child.is_dir():
            shutil.rmtree(child)
        else:
            child.unlink()
PY

if [[ -d "$root/iOS/Themes" ]]; then
    rm -rf "$dest/Themes"
    cp -R "$root/iOS/Themes" "$dest/Themes"
fi

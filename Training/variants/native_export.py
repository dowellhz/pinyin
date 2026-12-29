"""Export the reading index (QPRDG001, zero neural parameters) beside an INT8 8M model."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import struct

import pypinyin

from build_variants import LEGAL, spell


def digest(path):
    with Path(path).open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def table(labels=()):
    legal = list(labels) + sorted(LEGAL - set(labels))
    others = set()
    rows = []
    for code in range(0x4E00, 0xA000):
        ch = chr(code)
        sounds = pypinyin.pinyin(ch, style=pypinyin.Style.NORMAL, strict=True, heteronym=True)[0]
        sounds = list(dict.fromkeys(s for s in sounds if re.fullmatch("[a-z]{1,6}", s)))
        others.update(set(sounds) - LEGAL)
        rows.append((spell(ch), sounds))
    all_items = legal + sorted(others)
    if not 404 <= len(legal) <= len(all_items) <= 512:
        raise ValueError("Unexpected reading index")
    ids = {s: i + 1 for i, s in enumerate(all_items)}
    data = bytearray(struct.pack("<HH", len(legal), len(all_items)))
    for item in all_items:
        data.extend(struct.pack("7s", item.encode("ascii")))
    for first, sounds in rows:
        if len(sounds) > 32 or (first and first[0] not in sounds):
            raise ValueError("Unusable pronunciation data")
        data.extend(struct.pack("<HB", ids[first[0]] if first else 0, len(sounds)))
        for s in sounds:
            data.extend(struct.pack("<H", ids[s]))
    return data


def export(native, dest):
    if dest.exists():
        raise FileExistsError(dest)
    meta = json.loads((native / "model.json").read_text())
    if (meta["format"] != "qingpin-native-v1" or meta["version"] != 1 or
            meta["size"] != "8m" or
            meta["quantization"] not in ("int8-weights-fp16-matmul", "int8-v2-weights-fp16-matmul", "int8-emb-int4-block64-fp16-matmul") or
            meta["graph"] != digest(native / "lm.qpc") or
            meta["vocabulary"] != digest(native / "vocab.json")):
        raise ValueError("Expected a verified native 8M model")
    binary = b"QPRDG001" + bytes.fromhex(meta["graph"] + meta["vocabulary"]) + table()
    meta["variants"] = hashlib.sha256(binary).hexdigest()
    meta["variants_parameters"] = 0
    meta.pop("variants_source", None)
    dest.mkdir(parents=True)
    for name in ("lm.qpc", "vocab.json", "LCCC-LICENSE", "NOTICE"):
        shutil.copyfile(native / name, dest / name)
    notice = dest / "NOTICE"
    old_marker = "\n拼音输入模型使用 LCCC 对话合成的 12 万组拼音变体训练。"
    new_marker = "\n拼音纠错与简写搜索复用上述 8M 中文模型。"
    base_text = notice.read_text().split(old_marker)[0].split(new_marker)[0].rstrip()
    notice.write_text(base_text + "\n" + new_marker +
                      "汉字读音索引来自 pypinyin " + pypinyin.__version__ +
                      "，许可见上级目录的 pypinyin-LICENSE。\n")
    (dest / "variants.qpv").write_bytes(binary)
    (dest / "model.json").write_text(json.dumps(meta, indent=2) + "\n")
    print(json.dumps({"variants": meta["variants"], "bytes": len(binary),
                      "total_parameters": meta["parameters"]}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    export(args.native, args.out)

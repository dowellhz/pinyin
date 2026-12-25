"""Export the local spelling model and its reading index beside an INT8 8M model."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import struct

import pypinyin
import torch

from build_variants import LEGAL, spell
from channel import digest, read_channel


def weights(model):
    if len(model.syllables) != 404 or len(set(model.syllables)) != 404:
        raise ValueError("Unexpected label set")
    if not set(model.syllables) <= LEGAL:
        raise ValueError("Unsupported syllable")
    matrices = [model.emb.weight]
    for block in model.blocks:
        matrices.extend((block.norm.weight, block.norm.bias,
                         block.conv.weight.permute(2, 1, 0), block.conv.bias))
    matrices.extend((model.norm.weight, model.norm.bias))
    for head in (model.kind, model.repair, model.expand):
        matrices.extend((head.weight.T, head.bias))
    flat = torch.cat([w.detach().reshape(-1) for w in matrices])
    if flat.numel() != 66752 or not torch.isfinite(flat).all() or flat.abs().max() > 1024:
        raise ValueError("Invalid channel weights")
    return flat.numpy().astype("<f4", copy=False).tobytes()


def table(labels):
    # Keep tensor labels in order. The remaining entries are lookup-only.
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
    if not len(legal) <= len(all_items) <= 512:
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


def export(native, channel, dest):
    if dest.exists():
        raise FileExistsError(dest)
    meta = json.loads((native / "model.json").read_text())
    if (meta["format"] != "qingpin-native-v1" or meta["version"] != 1 or
            meta["size"] != "8m" or meta["quantization"] != "int8-weights-fp16-matmul" or
            meta["graph"] != digest(native / "lm.qpc") or
            meta["vocabulary"] != digest(native / "vocab.json")):
        raise ValueError("Expected a verified native 8M model")
    model = read_channel(channel)
    binary = b"QPVAR001" + bytes.fromhex(meta["graph"] + meta["vocabulary"])
    binary += weights(model) + table(model.syllables)
    meta["variants"] = hashlib.sha256(binary).hexdigest()
    meta["variants_source"] = digest(channel)
    meta["variants_parameters"] = 66752
    dest.mkdir(parents=True)
    for name in ("lm.qpc", "vocab.json", "LCCC-LICENSE", "NOTICE"):
        shutil.copyfile(native / name, dest / name)
    notice = dest / "NOTICE"
    marker = "\n拼音输入模型使用 LCCC 对话合成的 12 万组拼音变体训练。"
    notice.write_text(notice.read_text().split(marker)[0].rstrip() + "\n" + marker +
                      "读音索引来自 pypinyin " + pypinyin.__version__ +
                      "，许可见上级目录的 pypinyin-LICENSE。\n")
    (dest / "variants.qpv").write_bytes(binary)
    (dest / "model.json").write_text(json.dumps(meta, indent=2) + "\n")
    print(json.dumps({"variants": meta["variants"], "bytes": len(binary),
                      "total_parameters": meta["parameters"] + meta["variants_parameters"]}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native", required=True, type=Path)
    parser.add_argument("--channel", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    export(args.native, args.channel, args.out)

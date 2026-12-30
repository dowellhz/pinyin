"""Build the same offline data for both Mac targets from the repository root."""
import argparse
from pathlib import Path
import shutil
import struct
import subprocess
import sys

from Tools import lexicon, smart


def stroke_index():
    # Two strokes per byte, zero-padded to 48 strokes for a fixed-width
    # lexicographic search. Break ties with the public character frequency.
    freq = {}
    for row in Path("Data/base.tsv").read_text().splitlines():
        if row and not row.startswith("#"):
            word, _, weight = row.split("\t")
            if len(word) == 1:
                freq[word] = max(freq.get(word, 0), int(weight))
    entries = []
    for index, row in enumerate(Path("Data/strokes.txt").read_text().splitlines()):
        word, code = row.split("\t")
        if (ord(word) != 0x4e00 + index or not 1 <= len(code) <= 48 or set(code) - set("12345")):
            raise ValueError("Invalid character or stroke code")
        entries.append((bytes.fromhex(code.ljust(48, "0")), -freq.get(word, 0), ord(word)))
    if len(entries) != 20992:
        raise ValueError("Incomplete stroke table")
    return b"".join(key + struct.pack("<H", char) for key, _, char in sorted(entries))


def prepare_resources(work, contents, *, local=False, imports=(), model=None):
    res = contents / "Resources"
    smart.prepare(contents, None, standalone=model)
    (res / "NOTICE.md").write_text(smart.native_notice(Path("Data/NOTICE.md").read_text()))
    for name in ("THUOCL", "jieba", "pypinyin", "phrase-pinyin-data"):
        shutil.copyfile(f"Data/{name}-LICENSE", res / f"{name}-LICENSE")
    lexicon.build(res / "words.bin", local, imports)
    (res / "strokes.qps").write_bytes(stroke_index())
    subprocess.run(["clang", "-Os", "-std=c11", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
                    "-framework", "CoreGraphics", "-framework", "CoreText", "-framework", "ImageIO",
                    "-framework", "Foundation", "Tools/icon.m", "-o", work / "icon"], check=True)
    icons = work / "QingPin.iconset"
    icons.mkdir()
    subprocess.run([work / "icon", res / "Menu.pdf", icons], check=True)
    subprocess.run([sys.executable, "Tools/icns.py", icons, res / "QingPin.icns"], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("work", type=Path)
    parser.add_argument("--local", action="store_true")
    parser.add_argument("--native", type=Path)
    parser.add_argument("imports", type=Path, nargs="*")
    args = parser.parse_intermixed_args()
    if args.native and not (args.native / "lm.qpc").is_file():
        parser.error("Expected a native model folder containing lm.qpc")
    prepare_resources(args.work, args.work / "QingPin.app/Contents",
                      local=args.local, imports=args.imports, model=args.native)

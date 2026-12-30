"""Build the same offline data for both Mac targets from the repository root."""
import argparse
from pathlib import Path
import shutil
import subprocess
import sys

from Tools import lexicon, smart


def prepare_resources(work, contents, *, local=False, imports=(), model=None):
    res = contents / "Resources"
    smart.prepare(contents, None, standalone=model)
    (res / "NOTICE.md").write_text(smart.native_notice(Path("Data/NOTICE.md").read_text()))
    for name in ("THUOCL", "jieba", "pypinyin", "phrase-pinyin-data"):
        shutil.copyfile(f"Data/{name}-LICENSE", res / f"{name}-LICENSE")
    lexicon.build(res / "words.bin", local, imports)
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

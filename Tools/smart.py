"""Fetch build inputs once. Never download code or models inside the IME."""
import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile

MODEL = {
    "id": "msime/pinyin-ime-keystroke-reranker-8M",
    "revision": "ea91fcbc94ab8d801faab250ee02d78ed0de5b77",
    "files": {
        "LICENSE": "cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30",
        "NOTICE": "e120d424d4d7d8cc006c7adcd02a748e83a07cdae8f35f31fefd431e56168d1e",
        "lm_step.ort": "e036febfb8f7bdf941f1637be127ff539ea95b937a4c2a27f4c6ab897138fc6c",
        "model.json": "33e2b903a0d576730488864a007e67d518d8c7123572e6f4f77a80487fb5eda5",
        "vocab.json": "d7fb2e70de9f0c2c65b822a8fbf604655bfef6d0dcd8f1975d73f1cd5ea7f038"
    }
}
ORT = "onnxruntime-osx-arm64-1.23.2"
ARCHIVE_SHA = "b4d513ab2b26f088c66891dbbc1408166708773d7cc4163de7bdca0e9bbb7856"
CACHE = Path("build/smart")


def fetch(relative, url, digest):
    dest = CACHE / relative
    dest.parent.mkdir(parents=True, exist_ok=True)
    if dest.exists() and hashlib.sha256(dest.read_bytes()).hexdigest() == digest:
        return dest
    with tempfile.TemporaryDirectory(dir=CACHE) as temp:
        partial = Path(temp) / "download"
        subprocess.run(["curl", "-fLsS", "--proto", "=https", "--retry", "2",
                        "-o", partial, url], check=True)
        if hashlib.sha256(partial.read_bytes()).hexdigest() != digest:
            raise ValueError(f"SHA-256 mismatch for {relative}")
        partial.replace(dest)
    return dest


def prepare():
    contents = Path("build/QingPin.app/Contents")
    smart = contents / "Resources/Smart"
    smart.mkdir(parents=True, exist_ok=True)
    frameworks = contents / "Frameworks"
    frameworks.mkdir(exist_ok=True)
    base = f"https://huggingface.co/{MODEL['id']}/resolve/{MODEL['revision']}"
    for name, digest in MODEL["files"].items():
        shutil.copyfile(fetch("ms/" + name, f"{base}/{name}", digest), smart / name)
    archive = fetch("ort.tgz", f"https://github.com/microsoft/onnxruntime/releases/download/v1.23.2/{ORT}.tgz",
                    ARCHIVE_SHA)
    with tempfile.TemporaryDirectory(dir=CACHE) as temp:
        subprocess.run(["tar", "-xzf", archive, "-C", temp], check=True)
        ort = Path(temp) / ORT
        for name in ["LICENSE", "Privacy.md", "ThirdPartyNotices.txt"]:
            shutil.copyfile(ort / name, smart / ("ORT-" + name))
        shutil.copy(ort / "lib/libonnxruntime.dylib", frameworks / "libonnxruntime.dylib")
        subprocess.run(["clang++", "-std=c++17", "-Os", "-Wall", "-Wextra", "-Werror",
                        "-fobjc-arc", "-isystem", ort / "include", "-c", "Sources/SmartRanker.mm",
                        "-o", "build/SmartRanker.o"], check=True)


if __name__ == "__main__":
    prepare()

"""Check a Mac installer and Store archive against the same public inputs."""
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile

from Tools import lexicon, smart


def check_app(app, expected):
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    for key in ("CFBundleVersion", "CFBundleShortVersionString", "LSMinimumSystemVersion"):
        if info[key] != expected[key]:
            raise ValueError(f"{app.name}: expected {key} {expected[key]}, got {info[key]}")
    binary = contents / "MacOS" / info["CFBundleExecutable"]
    archs = subprocess.check_output(["lipo", "-archs", binary], text=True).split()
    if set(archs) != {"arm64", "x86_64"}:
        raise ValueError(f"{app.name}: unexpected architectures {archs}")


def compare(installer, host):
    expected = plistlib.loads(Path("Resources/Info.plist").read_bytes())
    download = installer / "Contents/Helpers/QingPin.app"
    store = host / "Contents/Helpers/ZiZaiIME.app"
    for app in (installer, download, host, store):
        check_app(app, expected)
    # Matching each other alone would not rule out two copies of a private dictionary.
    with tempfile.TemporaryDirectory() as folder:
        words = Path(folder) / "words.bin"
        lexicon.build(words, False, ())
        for app in (download, store):
            smart.verify_bundle(app)
            res = app / "Contents/Resources"
            if (res / "words.bin").read_bytes() != words.read_bytes():
                raise ValueError(f"{app.name}: expected public dictionary")
            for name in ("Smart/lm.qpc", "Smart/variants.qpv", "pairs.qpl", "short.qps", "name-scores.json"):
                if (res / name).read_bytes() != (Path("Resources") / name).read_bytes():
                    raise ValueError(f"{app.name}: unexpected {name}")
    print("Verified both Mac channels", expected["CFBundleShortVersionString"], expected["CFBundleVersion"])


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("Usage: python3 -m macOS.compare INSTALLER.app STORE.app")
    compare(Path(sys.argv[1]), Path(sys.argv[2]))

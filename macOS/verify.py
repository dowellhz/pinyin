"""Verify both signed sandbox targets before running on a Mac."""
from pathlib import Path
import plistlib
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from macOS.identity import host_identifier

host = Path(sys.argv[1])
ime = host / "Contents/Helpers/ZiZaiIME.app"
identifier = host_identifier()
service = identifier + ".inputmethod.ZiZai"


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def verify(app, bid, profile):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info["CFBundleIdentifier"] == bid, f"Unexpected identifier for {app.name}")
    ent = plistlib.loads(subprocess.check_output(["codesign", "-d", "--entitlements", ":-", app],
                                                 stderr=subprocess.DEVNULL))
    expected = plistlib.loads((Path(__file__).parent / profile).read_text().replace("$(PRODUCT_BUNDLE_IDENTIFIER)", bid).encode())
    require(ent.get("com.apple.security.app-sandbox") is True, f"Unsandboxed {app.name}")
    for key, value in expected.items():
        require(ent.get(key) == value, f"Missing or invalid entitlement {key}")
    for key in ent:
        if key.startswith("com.apple.security.") and key not in expected:
            raise SystemExit(f"Unexpected entitlement {key}")
    return info


outer = verify(host, identifier, "Host.entitlements")
inner = verify(ime, service, "InputMethod.entitlements")
for path in (host, *host.rglob("*")):
    if not path.is_symlink():
        required = 0o005 if path.is_dir() else 0o004
        require(path.stat().st_mode & required == required,
                f"Store install requires readable files and traversable directories: {path}")
for key in ("CFBundleShortVersionString", "CFBundleVersion", "LSMinimumSystemVersion"):
    require(outer[key] == inner[key], f"Mismatched {key}")
require(outer["LSApplicationCategoryType"] == "public.app-category.utilities", "Wrong app category")
require(inner["InputMethodConnectionName"] == service + "_Connection", "Unexpected connection name")
mode = service + ".pinyin"
modes = inner["ComponentInputModeDict"]
require(modes["tsVisibleInputModeOrderedArrayKey"] == [mode], "Wrong visible modes")
require(modes["tsInputModeListKey"][mode]["TISInputSourceID"] == mode, "Wrong input source")
for lang, name in (("zh-Hans", "字在拼音"), ("en", "ZiZai Pinyin")):
    path = ime / "Contents/Resources" / (lang + ".lproj") / "InfoPlist.strings"
    labels = plistlib.loads(subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", path]))
    for key in ("CFBundleName", "CFBundleDisplayName", service, mode):
        require(labels.get(key) == name, f"Wrong {lang} input method label for {key}")
for app, directory in ((host, "Host"), (ime, ".")):
    manifest = Path("PrivacyInfo.xcprivacy")
    expected = Path(__file__).parent / directory / manifest
    packaged = app / "Contents/Resources" / manifest
    require(packaged.is_file() and plistlib.loads(packaged.read_bytes()) == plistlib.loads(expected.read_bytes()),
            f"Missing or incorrect privacy manifest for {app.name}")
require(list(host.rglob("*.app")) == [ime], "Unexpected nested applications")
print("Store host, input method, mode and signed entitlements OK")

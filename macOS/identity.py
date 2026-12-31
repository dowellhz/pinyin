"""Read the same store identity as the iOS Xcode project."""
from pathlib import Path
import os
import re


def host_identifier():
    root = Path(__file__).resolve().parents[1]
    value = os.environ.get("ZIZAI_BUNDLE_ID")
    if value is None:
        config = root / "Store.local.xcconfig"
        if not config.exists():
            config = root / "Store.xcconfig"
        definitions = [line.partition("=")[2].strip() for line in config.read_text().splitlines()
                       if line.partition("=")[0].strip() == "ZIZAI_BUNDLE_ID"]
        if len(definitions) != 1:
            raise SystemExit(f"Expected a single ZIZAI_BUNDLE_ID in {config.name}")
        value = definitions[0]
    if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", value):
        raise SystemExit("Invalid ZIZAI_BUNDLE_ID")
    return value

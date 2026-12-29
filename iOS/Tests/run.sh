#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
root="$PWD"

data_dir="$root/build/ios-resources/QingPinData"
if [[ ! -s "$data_dir/words.bin" || ! -s "$data_dir/Smart/lm.qpc" ]]; then
    bash "$root/iOS/stage_resources.sh"
fi

sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
obj_dir="$root/build/ios-verify-objs"
bundle_dir="$root/build/ios-verify.bundle"
out_dir="$root/build/ios-verify-out"
mkdir -p "$obj_dir" "$bundle_dir" "$out_dir"

common_flags=(
    -target arm64-apple-ios16.0-simulator
    -isysroot "$sdk"
    -fobjc-arc
    -O2
    -Wall -Wextra -Werror
    -DQP_NATIVE_ONLY
    -DQINGPIN_TESTING
    -ISources
    -IiOS/Shared
    -IiOS/Keyboard
    -IiOS/App
)

if [[ "${1:-}" != "--run-only" ]]; then
    clang++ "${common_flags[@]}" -std=c++17 -c "$root/Sources/SmartRanker.mm" -o "$obj_dir/SmartRanker.o"
    clang++ "${common_flags[@]}" -std=c++17 -c "$root/iOS/Tests/verify_ios.mm" -o "$obj_dir/verify_ios.o"

    clang "${common_flags[@]}" \
        "$root/Sources/Engine.m" \
        "$root/Sources/Session.m" \
        "$root/Sources/Learning.m" \
        "$root/Sources/English.m" \
        "$root/Sources/QuickText.m" \
        "$root/iOS/Shared/QPSharedConfig.m" \
        "$root/iOS/Keyboard/QPKeyboardTheme.m" \
        "$root/iOS/Keyboard/QPThemePickerView.m" \
        "$root/iOS/Keyboard/QPCandidateBarView.m" \
        "$root/iOS/Keyboard/QPExpandedCandidatesView.m" \
        "$root/iOS/Keyboard/QPKeyGridView.m" \
        "$root/iOS/Keyboard/KeyboardViewController.m" \
        "$root/iOS/App/HomeViewController.m" \
        "$obj_dir/SmartRanker.o" \
        "$obj_dir/verify_ios.o" \
        -lc++ -lsqlite3 \
        -framework Foundation \
        -framework UIKit \
        -framework CoreGraphics \
        -framework QuartzCore \
        -framework ImageIO \
        -framework Accelerate \
        -o "$bundle_dir/verify_ios"

    cat > "$bundle_dir/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>local.inputmethod.QingPin.iosverify</string>
    <key>CFBundleExecutable</key>
    <string>verify_ios</string>
</dict>
</plist>
PLIST
fi

if [[ "${1:-}" == "--compile-only" ]]; then
    echo "Compiled iOS Simulator verification binary: $bundle_dir/verify_ios"
    exit 0
fi

sim_info="$(python3 - <<'PY'
import json
import os
import subprocess
import sys

explicit_udid = os.environ.get("QINGPIN_SIM_UDID", "").strip()
raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"], text=True)
devices_by_rt = json.loads(raw).get("devices", {})

booted = []
candidates = []
for rt in sorted(devices_by_rt.keys(), reverse=True):
    if "iOS" not in rt:
        continue
    for dev in devices_by_rt[rt]:
        if not dev.get("isAvailable", True):
            continue
        name = dev.get("name", "")
        udid = dev.get("udid", "")
        state = dev.get("state", "")
        if not udid:
            continue
        if explicit_udid and udid == explicit_udid:
            need = 0 if state == "Booted" else 1
            print(f"{need}\t0\t{udid}\t{name}")
            sys.exit(0)
        if "iPhone" not in name:
            continue
        if state == "Booted":
            booted.append((rt, name, udid))
        else:
            candidates.append((rt, name, udid))

if explicit_udid:
    sys.stderr.write(f"Requested QINGPIN_SIM_UDID={explicit_udid} not found.\n")
    sys.exit(1)

# Default to creating a dedicated ephemeral Simulator clone when QINGPIN_EPHEMERAL_SIM=1,
# while verify_ios itself always isolates its UserDefaults suite and SQLite container under QINGPIN_TESTING.
if os.environ.get("QINGPIN_EPHEMERAL_SIM", "") == "1":
    types = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devicetypes", "-j"], text=True)).get("devicetypes", [])
    rts = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "-j"], text=True)).get("runtimes", [])
    iphone_types = [t["identifier"] for t in types if "iPhone" in t.get("name", "")]
    ios_rts = [r["identifier"] for r in rts if r.get("isAvailable", True) and "iOS" in r.get("name", "")]
    if iphone_types and ios_rts:
        ephem_name = f"QingPinVerify-{os.getpid()}"
        created = subprocess.check_output(
            ["xcrun", "simctl", "create", ephem_name, iphone_types[-1], ios_rts[-1]],
            text=True,
        ).strip()
        print(f"1\t1\t{created}\t{ephem_name}")
        sys.exit(0)

if booted:
    print(f"0\t0\t{booted[0][2]}\t{booted[0][1]}")
elif candidates:
    print(f"1\t0\t{candidates[0][2]}\t{candidates[0][1]}")
else:
    sys.exit(1)
PY
)" || {
    echo "ERROR: No available iPhone Simulator runtime found for verify_ios." >&2
    exit 1
}

IFS=$'\t' read -r need_boot need_delete sim_udid sim_name <<< "$sim_info"
cleanup_sim() {
    if [[ "$need_boot" == "1" ]]; then
        xcrun simctl shutdown "$sim_udid" >/dev/null 2>&1 || true
    fi
    if [[ "$need_delete" == "1" ]]; then
        xcrun simctl delete "$sim_udid" >/dev/null 2>&1 || true
    fi
}
trap cleanup_sim EXIT

if [[ "$need_boot" == "1" ]]; then
    xcrun simctl boot "$sim_udid"
    xcrun simctl bootstatus "$sim_udid" -b
fi

echo "Running iOS interactive verification on Simulator: $sim_name ($sim_udid)"
xcrun simctl spawn "$sim_udid" "$bundle_dir/verify_ios" "$data_dir" "$out_dir"

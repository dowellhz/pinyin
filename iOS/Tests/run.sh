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

    clang "${common_flags[@]}" -std=c11 \
        "$root/Sources/Candidate.m" \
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
    import re
    def model_rank(item):
        name = item.get("name", "")
        nums = [int(x) for x in re.findall(r"\d+", name)]
        gen = nums[0] if nums else 0
        return (gen, 1 if "Pro" in name else 0, name)

    def runtime_rank(rt):
        ver = rt.get("version", "") or rt.get("name", "")
        nums = tuple(int(x) for x in re.findall(r"\d+", ver))
        return (nums, rt.get("identifier", ""))

    types = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devicetypes", "-j"], text=True)).get("devicetypes", [])
    rts = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "runtimes", "-j"], text=True)).get("runtimes", [])
    fallback_iphones = [
        t["identifier"]
        for t in sorted(
            (t for t in types if "iPhone" in t.get("name", "") and t.get("identifier")),
            key=model_rank,
            reverse=True,
        )
    ]
    avail_ios_rts = sorted(
        (r for r in rts if r.get("isAvailable", True) and "iOS" in r.get("name", "") and r.get("identifier")),
        key=runtime_rank,
        reverse=True,
    )
    if not avail_ios_rts:
        sys.stderr.write("ERROR: No available iOS Simulator runtime found.\n")
        sys.exit(1)

    ephem_name = f"QingPinVerify-{os.getpid()}"
    create_errors = []
    for rt in avail_ios_rts:
        rt_id = rt["identifier"]
        supported = [
            dt["identifier"]
            for dt in sorted(
                (
                    dt for dt in rt.get("supportedDeviceTypes", [])
                    if dt.get("identifier") and (dt.get("productFamily") == "iPhone" or "iPhone" in dt.get("name", ""))
                ),
                key=model_rank,
                reverse=True,
            )
        ]
        candidate_types = supported if supported else fallback_iphones
        for dt_id in candidate_types[:4]:
            proc = subprocess.run(
                ["xcrun", "simctl", "create", ephem_name, dt_id, rt_id],
                capture_output=True,
                text=True,
            )
            if proc.returncode == 0 and proc.stdout.strip():
                created = proc.stdout.strip()
                print(f"1\t1\t{created}\t{ephem_name}")
                sys.exit(0)
            err_msg = (proc.stderr or proc.stdout or f"exit {proc.returncode}").strip()
            create_errors.append(f"simctl create {dt_id} {rt_id}: {err_msg}")

    sys.stderr.write("ERROR: Failed to create ephemeral iPhone Simulator:\n" + "\n".join(create_errors) + "\n")
    sys.exit(1)

if booted:
    print(f"0\t0\t{booted[0][2]}\t{booted[0][1]}")
elif candidates:
    print(f"1\t0\t{candidates[0][2]}\t{candidates[0][1]}")
else:
    sys.stderr.write("ERROR: No available iPhone Simulator device found for verify_ios.\n")
    sys.exit(1)
PY
)" || exit 1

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

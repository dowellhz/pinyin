"""Run an isolated macOS input probe and correlate its wake-up warnings with IMK activities."""

import argparse
import datetime
import json
from pathlib import Path
import subprocess
import time


def trace(pid, start):
    # Restrict client messages to this probe, and server events to fixed IMK
    # activity names. Never collect editor text, key data or general app logs.
    predicate = (
        f'(processID == {pid} AND eventMessage CONTAINS "IMKCFRunLoopWakeUpReliable") OR '
        '(process == "QingPin" AND senderImagePath ENDSWITH "/InputMethodKit" AND '
        'eventType == activityCreateEvent AND eventMessage IN '
        '{"Activate Server","Deactivate Server","Setting marked text","Get marked range",'
        '"Get attributes for character","Set value for tag","Menu"})'
    )
    result = subprocess.run(
        ["/usr/bin/log", "show", "--start", start, "--info", "--source",
         "--style", "ndjson", "--predicate", predicate],
        check=True, text=True, stdout=subprocess.PIPE,
    )
    records = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
    activities = {r["activityIdentifier"]: r["eventMessage"] for r in records
                  if r.get("eventType") == "activityCreateEvent" and r.get("activityIdentifier")}
    warnings = [r for r in records if r.get("processID") == pid and
                "IMKCFRunLoopWakeUpReliable" in r.get("eventMessage", "")]
    print(f"Probe PID {pid}, wake-up warnings found in system log: {len(warnings)}")
    for warning in warnings:
        source = warning.get("source") or {}
        activity = warning.get("activityIdentifier", 0)
        print(warning["timestamp"], source.get("image", "?"), source.get("symbol", "?"),
              "activity", activity, activities.get(activity, "no matching server activity"))
    return len(warnings)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--switch", action="store_true", help="briefly select ABC and return to ZiZai")
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    probe = root / "build" / "imk-probe"
    probe.parent.mkdir(exist_ok=True)
    subprocess.run(["swiftc", "-warnings-as-errors", str(root / "Tests" / "DesktopInput.swift"),
                    "-o", str(probe)], check=True)
    start = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    with subprocess.Popen([str(probe), "--imk-switch" if args.switch else "--imk"]) as process:
        status = process.wait()
    # Unified logging may publish a just-finished process's events a little later.
    if not trace(process.pid, start):
        time.sleep(1)
        trace(process.pid, start)
    return status


if __name__ == "__main__":
    raise SystemExit(main())

#!/usr/bin/env python3
"""Pick an iPhone simulator UDID from `xcrun simctl list devices available
'iPhone' -j` on stdin. Usage: pick_simulator.py [pro|pro-max]

Area 6 P2-7 fixes: runtime compared as a numeric tuple (string sort
breaks at iOS 100 / mixed runtimes) and Pro / Pro Max preference is
actually preferred (the old `'Pro' not in name` + reverse=True sort
preferred NON-Pro devices).
"""
import json
import re
import sys


def runtime_tuple(runtime):
    nums = re.findall(r"\d+", runtime.rsplit(".", 1)[-1].replace("-", "."))
    # Runtime ids look like com.apple.CoreSimulator.SimRuntime.iOS-26-5
    tail = runtime.split("iOS")[-1]
    nums = [int(n) for n in re.findall(r"\d+", tail)]
    return tuple(nums) if nums else (0,)


def main():
    prefer = sys.argv[1] if len(sys.argv) > 1 else "pro"
    data = json.load(sys.stdin)
    candidates = []
    for runtime, devices in data.get("devices", {}).items():
        if "iOS" not in runtime:
            continue
        for device in devices:
            name = device.get("name", "")
            if not device.get("isAvailable") or "iPhone" not in name:
                continue
            if any(bad in name for bad in ("SE", "Air", "Duo", "Fold")):
                continue
            is_pro_max = "Pro Max" in name
            is_pro = "Pro" in name
            preference = is_pro_max if prefer == "pro-max" else (is_pro and not is_pro_max)
            candidates.append((runtime_tuple(runtime), preference, is_pro, name, device["udid"]))
    if not candidates:
        print("no available iPhone simulator", file=sys.stderr)
        return 1
    candidates.sort(reverse=True)
    chosen = candidates[0]
    print(f"Selected Simulator: {chosen[3]} (runtime {chosen[0]})", file=sys.stderr)
    print(chosen[4])
    return 0


if __name__ == "__main__":
    sys.exit(main())

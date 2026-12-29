#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
dest_output="$(xcodebuild -project AutoEQMobile.xcodeproj -scheme AutoEQMobile -showdestinations 2>&1 || true)"
device="$(printf '%s\n' "$dest_output" | python3 -c '
import json, re, subprocess, sys
choices = []
in_available = False
for line in sys.stdin:
    if "Available destinations" in line:
        in_available = True
        continue
    if "Ineligible destinations" in line:
        in_available = False
        continue
    if not in_available or "iOS Simulator" not in line or "iPhone" not in line:
        continue
    udid = re.search(r"\bid:\s*([0-9A-Fa-f-]{36})\b", line)
    version = re.search(r"OS:\s*([0-9.]+)", line)
    if udid and version:
        choices.append((tuple(map(int, version[1].split("."))), udid[1], line.strip()))
if not choices:
    raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"], text=True)
    devices = json.loads(raw).get("devices", {})
    for runtime, items in devices.items():
        m = re.search(r"iOS-(\d+(?:-\d+)*)$", runtime)
        if not m:
            continue
        ver = tuple(map(int, m.group(1).split("-")))
        for d in items:
            if d.get("isAvailable") and d.get("name", "").startswith("iPhone"):
                label = d["name"]
                choices.append((ver, d["udid"], f"{label} ({runtime})"))
if choices:
    _, device, details = max(choices)
    print(details, file=sys.stderr)
    print(device)
')"
if [[ -z "$device" ]]; then
    echo "请先在 Xcode 安装 iPhone 模拟器。" >&2
    printf '%s\n' "$dest_output" >&2
    xcrun simctl list runtimes >&2 || true
    xcrun simctl list devices available >&2 || true
    exit 1
fi
options=(-project AutoEQMobile.xcodeproj -scheme AutoEQMobile -configuration Debug
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$PWD/DerivedData"
    -parallel-testing-enabled NO)
if [[ "${1:-}" == --prepare ]]; then
    # Boot and finish the cold build before issuing a five-minute invitation.
    xcrun simctl bootstatus "$device" -b
    xcodebuild "${options[@]}" build-for-testing
    exit 0
fi
xcodebuild "${options[@]}" -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 120 -maximum-test-execution-time-allowance 180 test

if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    mkdir -p "$RUNNER_TEMP/iphone-screens"
    xcrun simctl bootstatus "$device" -b
    xcrun simctl install "$device" "$PWD/DerivedData/Build/Products/Debug-iphonesimulator/AutoEQMobile.app"
    xcrun simctl launch --terminate-running-process "$device" com.mxsawa.AutoEQMobile
    sleep 4
    xcrun simctl io "$device" screenshot "$RUNNER_TEMP/iphone-screens/Home.png"
    xcrun simctl launch --terminate-running-process "$device" com.mxsawa.AutoEQMobile --preview-player
    sleep 3
    xcrun simctl io "$device" screenshot "$RUNNER_TEMP/iphone-screens/Player.png"
fi

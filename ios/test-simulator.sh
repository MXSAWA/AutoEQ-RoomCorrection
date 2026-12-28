#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
device="$(xcodebuild -project AutoEQMobile.xcodeproj -scheme AutoEQMobile -showdestinations | python3 -c '
import re,sys
choices = []
for line in sys.stdin:
    if "Ineligible destinations" in line:
        break
    if "iOS Simulator" not in line or "iPhone" not in line:
        continue
    udid = re.search(r"\bid:\s*([0-9A-Fa-f-]{36})\b", line)
    version = re.search(r"OS:\s*([0-9.]+)", line)
    if udid and version:
        choices.append((tuple(map(int, version[1].split("."))), udid[1], line.strip()))
if choices:
    _, device, details = max(choices)
    print(details, file=sys.stderr)
    print(device)
')"
if [[ -z "$device" ]]; then
    echo "请先在 Xcode 安装 iPhone 模拟器。" >&2
    exit 1
fi
exec xcodebuild -project AutoEQMobile.xcodeproj -scheme AutoEQMobile -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$PWD/DerivedData" \
    -parallel-testing-enabled NO test

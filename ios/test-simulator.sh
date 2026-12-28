#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
device="$(xcrun simctl list devices available -j | python3 -c '
import json,sys
devices=json.load(sys.stdin)["devices"]
print(next((d["udid"] for runtime in sorted(devices, reverse=True) if ".iOS-" in runtime
            for d in devices[runtime] if d["name"].startswith("iPhone") and d["isAvailable"]), ""))
')"
if [[ -z "$device" ]]; then
    echo "请先在 Xcode 安装 iPhone 模拟器。" >&2
    exit 1
fi
exec xcodebuild -project AutoEQMobile.xcodeproj -scheme AutoEQMobile -configuration Debug \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$PWD/DerivedData" \
    -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test

#!/usr/bin/env bash
# GitHub's Intel image can default to Xcode 16.4 even with iOS 26 runtimes.
set -euo pipefail
DEVELOPER_DIR="$(python3 - <<'PY'
from pathlib import Path
import re

choices = []
for app in Path("/Applications").glob("Xcode_*.app"):
    match = re.fullmatch(r"Xcode_(\d+(?:\.\d+)*)\.app", app.name)
    if match and int(match[1].split(".")[0]) >= 26:
        choices.append((tuple(map(int, match[1].split("."))), app))
if not choices:
    raise SystemExit("Xcode 26+ required. Check the macOS runner image.")
print(max(choices)[1] / "Contents/Developer")
PY
)"
test -d "$DEVELOPER_DIR"
export DEVELOPER_DIR
xcodebuild -version
sdk="$(xcrun --sdk iphoneos --show-sdk-version)"
echo "iPhoneOS SDK $sdk"
test "${sdk%%.*}" -ge 26
echo "DEVELOPER_DIR=$DEVELOPER_DIR" >> "$GITHUB_ENV"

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
# Run "test" (never a no-build variant) so the Xcode build phase incrementally copies the
# freshly written Loopback.json resource; the warm DerivedData from --prepare avoids a cold build.
xcodebuild "${options[@]}" -test-timeouts-enabled YES \
    -default-test-execution-time-allowance 120 -maximum-test-execution-time-allowance 180 test

if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    shots="$RUNNER_TEMP/iphone-screens"
    bundle=com.mxsawa.AutoEQMobile
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    mkdir -p "$shots"
    xcrun swiftc -O "$PWD/verify-preview.swift" -o "$work/verify-preview"
    verifier="$work/verify-preview"
    xcrun simctl bootstatus "$device" -b
    xcrun simctl install "$device" "$PWD/DerivedData/Build/Products/Debug-iphonesimulator/AutoEQMobile.app"

    # capture_page NAME [launch args...]: relaunch, then poll (max 50s) until a frame looks like
    # the app (dark navy + teal accents) and is stable versus the previous frame.
    capture_page() {
        local name="$1"
        shift
        local others="" mode=check cur="$work/$name.cur.png" prev="$work/$name.prev.png" log="$work/$name.log"
        local deadline=$((SECONDS + 50)) attempt=0 ok=0 have_prev=0
        : > "$log"
        if [[ "$name" == Report ]]; then mode=check-report; fi
        xcrun simctl launch --terminate-running-process "$device" "$bundle" "$@"
        while [[ $SECONDS -lt $deadline ]]; do
            attempt=$((attempt + 1))
            sleep 2
            if ! xcrun simctl io "$device" screenshot "$cur" >/dev/null 2>&1; then
                echo "$name attempt $attempt: screenshot failed" | tee -a "$log"
                have_prev=0
                continue
            fi
            if ! "$verifier" "$mode" "$cur" >>"$log" 2>&1; then
                echo "$name attempt $attempt: rejected: $({ grep 'reject:' "$log" || true; } | tail -n 1) [$(tail -n 2 "$log" | tr '\n' ' ')]"
                cp "$cur" "$prev"
                have_prev=1
                continue
            fi
            if [[ $have_prev -eq 0 ]] || ! "$verifier" stable "$prev" "$cur" >>"$log" 2>&1; then
                echo "$name attempt $attempt: waiting for stable frame"
                cp "$cur" "$prev"
                have_prev=1
                continue
            fi
            local other dup=0
            case "$name" in
                Player) others="Home" ;;
                Report) others="Player Home" ;;
                LargeText) others="Player Report" ;;
                Apply) others="Home Player Report LargeText" ;;
                Listen) others="Home Player Report LargeText Apply" ;;
                Export) others="Home Player Report LargeText Apply Listen" ;;
                Receiver) others="Home Player Report LargeText Apply Listen Export" ;;
                Import) others="Home Player Report LargeText Apply Listen Export Receiver" ;;
                History) others="Home Player Report LargeText Apply Listen Export Receiver Import" ;;
                *) others="" ;;
            esac
            for other in $others; do
                if ! "$verifier" diff "$shots/$other.png" "$cur" >>"$log" 2>&1; then
                    echo "$name attempt $attempt: rejected: same as $other"
                    dup=1
                    break
                fi
            done
            if [[ $dup -eq 1 ]]; then
                cp "$cur" "$prev"
                continue
            fi
            ok=1
            break
        done
        if [[ $ok -ne 1 ]]; then
            echo "ERROR: $name did not show a valid stable page within 50s ($attempt attempts)" >&2
            cp "$cur" "$shots/$name.failed.png" 2>/dev/null || true
            cat "$log" >&2
            exit 1
        fi
        cp "$cur" "$shots/$name.png"
        echo "$name.png verified after $attempt attempt(s)"
    }

    capture_page Home
    capture_page Player --preview-player
    capture_page Report --preview-report
    capture_page LargeText --preview-large
    capture_page Apply --preview-apply
    capture_page Listen --preview-listen
    capture_page Export --preview-export
    capture_page Receiver --preview-receiver
    capture_page Import --preview-import
    capture_page History --preview-history
    for shot in Home Player Report LargeText Apply Listen Export Receiver Import History; do
        [[ -s "$shots/$shot.png" ]] || { echo "ERROR: missing screenshot $shot.png" >&2; exit 1; }
    done
fi

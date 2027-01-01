#!/usr/bin/env bash
# Build, test, verify, and package the iOS 27 AutoEQ Media Output edition on macOS.
# Compatible with macOS system Bash 3.2. Never uploads to Apple or installs system tools.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

XCODEGEN_VERSION="2.49.1"
XCODEGEN_URL="https://github.com/yonaskolb/XcodeGen/releases/download/${XCODEGEN_VERSION}/xcodegen.zip"
XCODEGEN_SHA256="85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b"

MODE="build"
for arg in "$@"; do
  case "$arg" in
    --test-only)
      if [ "$MODE" != "build" ] && [ "$MODE" != "test-only" ]; then
        echo "ERROR: --test-only and --generate cannot be combined." >&2
        exit 2
      fi
      MODE="test-only"
      ;;
    --generate)
      if [ "$MODE" != "build" ] && [ "$MODE" != "generate" ]; then
        echo "ERROR: --test-only and --generate cannot be combined." >&2
        exit 2
      fi
      MODE="generate"
      ;;
    -h|--help)
      echo "Usage: bash ios/MediaOutput/build-device.sh [--test-only | --generate]"
      echo "  (default)    Run offline macOS link test, generate project, build and verify both unsigned iOS 27 packages."
      echo "  --test-only  Run only the offline macOS LocalLink loopback test (no XcodeGen download or xcodebuild)."
      echo "  --generate   Download/verify pinned XcodeGen in a temp dir and generate AutoEQOutput.xcodeproj only."
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $arg" >&2
      echo "Usage: bash ios/MediaOutput/build-device.sh [--test-only | --generate]" >&2
      exit 2
      ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "ERROR: ios/MediaOutput/build-device.sh must run on macOS." >&2
  exit 1
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/autoeq-media-output.XXXXXX")"
chmod 700 "$WORK_TMP"
XCODEGEN_BIN=""

cleanup() {
  if [ -n "${WORK_TMP:-}" ] && [ -d "$WORK_TMP" ]; then
    rm -rf "$WORK_TMP"
  fi
}
trap cleanup EXIT

run_transport_test() {
  echo "==> Compiling and running offline macOS LocalLink integration test"
  local test_bin="$WORK_TMP/verify-transport"
  clang -fobjc-arc -fblocks -O2 \
    -DAUTOEQ_LINK_TEST \
    -IShared \
    Shared/LocalLink.m \
    verify-transport.m \
    -framework Foundation \
    -framework Security \
    -o "$test_bin"
  "$test_bin"
}

fetch_xcodegen() {
  local xg_dir="$WORK_TMP/xcodegen"
  local xg_zip="$xg_dir/xcodegen.zip"
  local xg_unpack="$xg_dir/unpacked"
  mkdir -p "$xg_dir" "$xg_unpack"

  echo "==> Downloading XcodeGen ${XCODEGEN_VERSION} over HTTPS into temporary directory"
  curl --proto '=https' --tlsv1.2 -fsSL --retry 3 --retry-delay 2 \
    -o "$xg_zip" "$XCODEGEN_URL"

  local actual_sha
  actual_sha="$(shasum -a 256 "$xg_zip" | awk '{print $1}')"
  if [ "$actual_sha" != "$XCODEGEN_SHA256" ]; then
    echo "ERROR: XcodeGen archive SHA-256 mismatch!" >&2
    echo "  expected: $XCODEGEN_SHA256" >&2
    echo "  actual:   $actual_sha" >&2
    exit 1
  fi
  echo "==> Verified XcodeGen SHA-256: $actual_sha"

  unzip -q "$xg_zip" -d "$xg_unpack"
  XCODEGEN_BIN="$(find "$xg_unpack" -type f -name xcodegen | head -n 1)"
  if [ -z "$XCODEGEN_BIN" ]; then
    echo "ERROR: xcodegen executable not found inside archive." >&2
    exit 1
  fi
  chmod +x "$XCODEGEN_BIN"
}

generate_project() {
  fetch_xcodegen
  echo "==> Generating AutoEQOutput.xcodeproj from project.yml"
  "$XCODEGEN_BIN" generate --spec "$SCRIPT_DIR/project.yml"
  test -d "$SCRIPT_DIR/AutoEQOutput.xcodeproj"
}

check_ios27_sdk() {
  xcodebuild -version
  local sdk
  sdk="$(xcrun --sdk iphoneos --show-sdk-version)"
  echo "==> iPhoneOS SDK: $sdk"
  local major="${sdk%%.*}"
  if [ -z "$major" ] || [ "$major" -lt 27 ]; then
    echo "ERROR: iPhoneOS SDK 27+ (Xcode 27) is required, found: $sdk" >&2
    exit 1
  fi
}

verify_bundle() {
  local app="$1"
  local host="$2"
  local appex="$host/Extensions/AutoEQMediaDevice.appex"

  echo "==> Verifying separate receiver and installer bundles"
  test -x "$host/AutoEQInstaller"
  test -f "$host/Info.plist"
  test -f "$host/Assets.car"
  test ! -e "$host/_CodeSignature"
  test -z "$(find "$app" -name '*.appex' -print)"
  test "$(find "$host" -name '*.appex' -print)" = "$appex"
  test -d "$app"
  test -x "$app/AutoEQOutput"
  test -f "$app/Info.plist"
  test -f "$app/Assets.car"
  test -d "$appex"
  test -x "$appex/AutoEQMediaDevice"
  test -f "$appex/Info.plist"
  test ! -e "$app/_CodeSignature"
  test ! -e "$appex/_CodeSignature"

  local leaked
  leaked="$(find "$app" "$host" \( -name '*.h' -o -name '*.entitlements' \))"
  if [ -n "$leaked" ]; then
    echo "ERROR: Header or entitlements files leaked into app bundle:" >&2
    echo "$leaked" >&2
    exit 1
  fi

  python3 - "$app/Info.plist" "$appex/Info.plist" "$host/Info.plist" <<'PY'
import plistlib
import sys

from pathlib import Path
app_plist_path, ext_plist_path, host_path = sys.argv[1:]
host = plistlib.loads(Path(host_path).read_bytes())
with open(app_plist_path, "rb") as f:
    app = plistlib.load(f)
with open(ext_plist_path, "rb") as f:
    ext = plistlib.load(f)

def expect(cond, msg):
    if not cond:
        raise SystemExit(f"ERROR: Bundle verification failed: {msg}")

expect(app.get("CFBundleIdentifier") == "com.mxsawa.AutoEQReceiver",
       f"unexpected app bundle id: {app.get('CFBundleIdentifier')!r}")
expect(app.get("CFBundleShortVersionString") == "0.2.0",
       f"unexpected app short version: {app.get('CFBundleShortVersionString')!r}")
expect(str(app.get("CFBundleVersion")) == "13",
       f"unexpected app build version: {app.get('CFBundleVersion')!r}")

app_family = app.get("UIDeviceFamily")
expect(isinstance(app_family, list) and len(app_family) == 1 and type(app_family[0]) is int and app_family[0] == 1,
       f"unexpected app UIDeviceFamily (expected [1]): {app_family!r}")

bg_modes = app.get("UIBackgroundModes")
expect(isinstance(bg_modes, list) and "audio" in bg_modes,
       f"app Info.plist missing UIBackgroundModes audio: {bg_modes!r}")

icons = app.get("CFBundleIcons")
primary = icons.get("CFBundlePrimaryIcon") if isinstance(icons, dict) else None
icon_name = primary.get("CFBundleIconName") if isinstance(primary, dict) else None
icon_files = primary.get("CFBundleIconFiles") if isinstance(primary, dict) else None
expect(icon_name == "AppIcon" or (isinstance(icon_files, list) and len(icon_files) > 0),
       f"app Info.plist missing AppIcon metadata: {icons!r}")

expect(ext.get("CFBundleIdentifier") == "com.mxsawa.AutoEQInstaller.media-output",
       f"unexpected extension bundle id: {ext.get('CFBundleIdentifier')!r}")
expect(ext.get("CFBundleShortVersionString") == app.get("CFBundleShortVersionString"),
       f"version mismatch: app={app.get('CFBundleShortVersionString')!r} ext={ext.get('CFBundleShortVersionString')!r}")
expect(str(ext.get("CFBundleVersion")) == str(app.get("CFBundleVersion")),
       f"build mismatch: app={app.get('CFBundleVersion')!r} ext={ext.get('CFBundleVersion')!r}")

ext_family = ext.get("UIDeviceFamily")
expect(isinstance(ext_family, list) and len(ext_family) == 1 and type(ext_family[0]) is int and ext_family[0] == 1,
       f"unexpected extension UIDeviceFamily (expected [1]): {ext_family!r}")

ex_attrs = ext.get("EXAppExtensionAttributes")
ex_point = ex_attrs.get("EXExtensionPointIdentifier") if isinstance(ex_attrs, dict) else None
expect(ex_point == "com.apple.media-device-extension",
       f"unexpected EXExtensionPointIdentifier: {ex_point!r}")

exported = ext.get("UTExportedTypeDeclarations")
expect(isinstance(exported, list), "extension missing UTExportedTypeDeclarations")
proto_ok = False
for item in exported:
    if isinstance(item, dict) and item.get("UTTypeIdentifier") == "media-device-protocol.com.mxsawa.autoeq":
        conforms = item.get("UTTypeConformsTo")
        if isinstance(conforms, list) and "public.media-sharing-protocol" in conforms:
            proto_ok = True
            break
expect(proto_ok, f"extension missing expected protocol declaration: {exported!r}")

expect(host.get("CFBundleIdentifier") == "com.mxsawa.AutoEQInstaller", "wrong host ID")
for k in ("CFBundleShortVersionString", "CFBundleVersion", "UIDeviceFamily"):
    expect(host.get(k) == app.get(k), f"host {k} mismatch")
for k in ("UIBackgroundModes", "NSMicrophoneUsageDescription", "NSCameraUsageDescription",
          "NSLocalNetworkUsageDescription", "NSBonjourServices"):
    expect(k not in host, f"unexpected capability in install-only app: {k}")
expect(host.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {}).get("CFBundleIconName") == "AppIcon",
       "no host icon")
protocol = {"com.apple.developer.media-device-extension": ["media-device-protocol.com.mxsawa.autoeq"]}
group = {"com.apple.security.application-groups": ["group.com.mxsawa.AutoEQMobile"]}
for path, expected in (("App/AutoEQOutput.entitlements", group),
                       ("Installer/AutoEQInstaller.entitlements", protocol),
                       ("Extension/AutoEQMediaDevice.entitlements", {**group, **protocol})):
    expect(plistlib.loads(Path(path).read_bytes()) == expected, f"unexpected source entitlements: {path}")
print("PASS: AutoEQ 0.2.0/13 receiver, install-only host, single Media Device extension and entitlement sources (unsigned)")
PY
}

if [ "$MODE" = "test-only" ]; then
  run_transport_test
  exit 0
fi

if [ "$MODE" = "generate" ]; then
  generate_project
  echo "==> Generated $SCRIPT_DIR/AutoEQOutput.xcodeproj"
  echo "Open it in Xcode 27 and select your signing team on AutoEQOutput, AutoEQInstaller and AutoEQMediaDevice."
  exit 0
fi

check_ios27_sdk
run_transport_test
generate_project

DERIVED_DATA="$WORK_TMP/DerivedData"
for scheme in AutoEQOutput AutoEQInstaller; do
  echo "==> Building $scheme (Release, generic/platform=iOS, unsigned)"
  xcodebuild -quiet -project "$SCRIPT_DIR/AutoEQOutput.xcodeproj" \
    -scheme "$scheme" -configuration Release -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED_DATA" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
done
PRODUCTS="$DERIVED_DATA/Build/Products/Release-iphoneos"
verify_bundle "$PRODUCTS/AutoEQOutput.app" "$PRODUCTS/AutoEQInstaller.app"

OUT_DIR="${RUNNER_TEMP:-$SCRIPT_DIR/.build}"
mkdir -p "$OUT_DIR"
package() {
  local stage="$WORK_TMP/ipa-$1"
  local archive="$OUT_DIR/$2"
  mkdir -p "$stage/Payload"
  cp -R "$PRODUCTS/$1.app" "$stage/Payload/"
  (cd "$stage" && zip -qry "$WORK_TMP/$2" Payload)
  test -s "$WORK_TMP/$2"
  mv "$WORK_TMP/$2" "$archive"
  ls -lh "$archive"
}
package AutoEQOutput AutoEQ-iOS27-unsigned.ipa
package AutoEQInstaller AutoEQ-Output-Installer-unsigned.ipa

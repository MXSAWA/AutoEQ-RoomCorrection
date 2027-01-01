#!/usr/bin/env bash
# Assemble and verify the read-only dual-project iPhone source archive in RUNNER_TEMP.
set -euo pipefail

TMP_ROOT="${RUNNER_TEMP:?RUNNER_TEMP must be set}"
SRC_PBX="ios/MediaOutput/AutoEQOutput.xcodeproj/project.pbxproj"
SRC_SCHEME="ios/MediaOutput/AutoEQOutput.xcodeproj/xcshareddata/xcschemes/AutoEQOutput.xcscheme"
INSTALLER_SCHEME="$(dirname "$SRC_SCHEME")/AutoEQInstaller.xcscheme"
test -s "$SRC_PBX" && test -s "$SRC_SCHEME" && test -s "$INSTALLER_SCHEME"

STAGE="$(mktemp -d "$TMP_ROOT/autoeq-source.XXXXXX")"
git archive --format=tar --prefix=AutoEQ-iPhone/ HEAD -- \
  ios room_eq/__init__.py room_eq/mobile_server.py room_eq/mobile_tls.py room_eq/mobile_web \
  | tar -x -C "$STAGE"

DST_ROOT="$STAGE/AutoEQ-iPhone"
DST_PROJ="$DST_ROOT/ios/MediaOutput/AutoEQOutput.xcodeproj"
test ! -e "$DST_PROJ"
mkdir -p "$DST_PROJ/xcshareddata/xcschemes"
cp "$SRC_PBX" "$DST_PROJ/project.pbxproj"
cp "$SRC_SCHEME" "$INSTALLER_SCHEME" "$DST_PROJ/xcshareddata/xcschemes/"

python3 - "$DST_ROOT" <<'PY'
import os, re, sys
root = sys.argv[1]
out_proj = os.path.join(root, "ios", "MediaOutput", "AutoEQOutput.xcodeproj")
out_files = sorted(
    os.path.relpath(os.path.join(d, f), out_proj).replace(os.sep, "/")
    for d, _, fs in os.walk(out_proj) for f in fs
)
if out_files != ["project.pbxproj", "xcshareddata/xcschemes/AutoEQInstaller.xcscheme", "xcshareddata/xcschemes/AutoEQOutput.xcscheme"]:
    raise SystemExit(f"ERROR: unexpected AutoEQOutput.xcodeproj files: {out_files!r}")
bad_names = {"xcuserdata", "DerivedData", ".build", "__pycache__", "_CodeSignature"}
bad_exts = (".xcworkspace", ".ipa", ".app", ".appex", ".p12", ".mobileprovision")
for d, ds, fs in os.walk(root):
    for name in ds + fs:
        if name in bad_names or name.endswith(bad_exts):
            raise SystemExit(f"ERROR: forbidden entry: {os.path.join(d, name)}")
env_paths = [os.environ[k] for k in ("HOME", "GITHUB_WORKSPACE", "RUNNER_TEMP", "RUNNER_WORKSPACE")
             if os.environ.get(k, "").strip() not in ("", "/")]
bad_tokens = ["/Users/", "/home/", "/var/folders/", "C:\\Users\\", "-----BEGIN ", ".p12", ".mobileprovision"] + env_paths
bad_patterns = (
    re.compile(r"\b(?:gh[pous]_|github_pat_)"),
    re.compile(r'\bDEVELOPMENT_TEAM\s*=\s*"?([^";\s]+)'),
    re.compile(r'\bPROVISIONING_PROFILE(?:_SPECIFIER)?\s*=\s*"?([^";\s]+)'),
    re.compile(r'CODE_SIGN_IDENTITY\s*=\s*"?(?:Apple Distribution|iPhone Distribution|Developer ID|Apple Development:|iPhone Developer:|[0-9A-Fa-f]{40})'),
)
for rel in out_files:
    with open(os.path.join(out_proj, rel), "rb") as fh:
        raw = fh.read()
    if not raw or b"\r" in raw:
        raise SystemExit(f"ERROR: {rel} must be non-empty mac LF")
    text = raw.decode("utf-8")
    for tok in bad_tokens:
        if tok in text:
            raise SystemExit(f"ERROR: forbidden literal {tok!r} in {rel}")
    for pat in bad_patterns:
        if pat.search(text):
            raise SystemExit(f"ERROR: sensitive value matching {pat.pattern!r} in {rel}")
PY

OUT_ZIP="$TMP_ROOT/AutoEQ-iPhone-Source.zip"
test ! -e "$OUT_ZIP"
(cd "$STAGE" && zip -qry "$OUT_ZIP" AutoEQ-iPhone)
test -s "$OUT_ZIP"
ls -lh "$OUT_ZIP"

VERIFY="$(mktemp -d "$TMP_ROOT/autoeq-source-verify.XXXXXX")"
unzip -q "$OUT_ZIP" -d "$VERIFY"
MOBILE_JSON="$(xcodebuild -list -json -project "$VERIFY/AutoEQ-iPhone/ios/AutoEQMobile.xcodeproj")"
OUTPUT_JSON="$(xcodebuild -list -json -project "$VERIFY/AutoEQ-iPhone/ios/MediaOutput/AutoEQOutput.xcodeproj")"
python3 - "$MOBILE_JSON" "$OUTPUT_JSON" <<'PY'
import json, sys
for raw, expected in ((sys.argv[1], "AutoEQMobile"), (sys.argv[2], "AutoEQOutput"), (sys.argv[2], "AutoEQInstaller")):
    schemes = json.loads(raw).get("project", {}).get("schemes", [])
    if expected not in schemes:
        raise SystemExit(f"ERROR: scheme {expected!r} not in {schemes!r}")
print("PASS: Verified AutoEQ-iPhone-Source.zip (AutoEQMobile + AutoEQOutput + AutoEQInstaller schemes)")
PY

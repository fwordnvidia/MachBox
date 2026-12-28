#!/bin/bash
# Get a development provisioning profile for <bundle-id> (optionally with extra boolean
# entitlements) by letting Xcode's automatic signing build a throwaway app for the device.
# Xcode registers the App ID, enables the capabilities and downloads the profile.
# Profiles are per developer and per device: never share or redistribute them.
# usage: UDID=<device> TEAM=<team id> [PLATFORM=ios|tvos] [NO_IML=1] make_profile.sh <bundle-id> [entitlement ...]
# Output:
#   $T/profiles/${TEAM}_${UDID}_${BID}.mobileprovision (isolated cache key)
#   $T/profiles/${BID}.mobileprovision (backward-compatible copy)
set -eo pipefail
BID=${1:?bundle id}; shift
UDID=${UDID:?set UDID (xcrun devicectl list devices)}
TEAM=${TEAM:?set TEAM to your Apple developer Team ID}
PLATFORM=$(echo "${PLATFORM:-ios}" | tr '[:upper:]' '[:lower:]')
T=${T:-${TMPDIR:-/tmp/}macos-on-ios}
W="$T/profilegen/${TEAM}_${PLATFORM}_${BID}"; mkdir -p "$W/Src" "$T/profiles"; cd "$W"
printf 'print("ok")\n' > Src/main.swift

if [ "$PLATFORM" = "tvos" ]; then
  cat > project.yml <<YML
name: ProfileGen
targets:
  App:
    type: application
    platform: tvOS
    deploymentTarget: "17.0"
    sources: [Src]
    settings:
      PRODUCT_BUNDLE_IDENTIFIER: $BID
      DEVELOPMENT_TEAM: $TEAM
      CODE_SIGN_STYLE: Automatic
      GENERATE_INFOPLIST_FILE: YES
      SDKROOT: appletvos
      SUPPORTED_PLATFORMS: appletvos
      TARGETED_DEVICE_FAMILY: "3"
YML
  BUILD_SUBPATH='*Debug-appletvos/App.app/embedded.mobileprovision'
  # Free Personal Teams do not support increased-memory-limit on tvOS.
  EFF_NO_IML=1
else
  cat > project.yml <<YML
name: ProfileGen
targets:
  App:
    type: application
    platform: iOS
    deploymentTarget: "17.0"
    sources: [Src]
    settings: {PRODUCT_BUNDLE_IDENTIFIER: $BID, DEVELOPMENT_TEAM: $TEAM, CODE_SIGN_STYLE: Automatic, GENERATE_INFOPLIST_FILE: YES}
YML
  BUILD_SUBPATH='*Debug-iphoneos/App.app/embedded.mobileprovision'
  EFF_NO_IML="${NO_IML:-0}"
fi

ENTS=()
if [ "$EFF_NO_IML" != "1" ]; then
  ENTS+=("com.apple.developer.kernel.increased-memory-limit")
fi
for e in "$@"; do
  if [ "$PLATFORM" = "tvos" ] && [ "$e" = "com.apple.developer.kernel.increased-memory-limit" ]; then
    continue
  fi
  skip=0
  for cur in "${ENTS[@]}"; do [ "$cur" = "$e" ] && skip=1 && break; done
  [ "$skip" -eq 0 ] && ENTS+=("$e")
done
if [ ${#ENTS[@]} -gt 0 ]; then
  printf '    entitlements:\n      path: Src/app.entitlements\n      properties:\n' >> project.yml
  for e in "${ENTS[@]}"; do echo "        $e: true" >> project.yml; done
fi
xcodegen -q
rm -rf dd

# Temporarily move aside matching unexpired local profiles so Xcode requests a fresh one.
BAK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/profile_bak_XXXXXX")
RESTORED=0
RESTORE_OK=0
SUCCEEDED=0
restore_profiles() {
  if [ "${RESTORED:-0}" -eq 1 ]; then
    [ "${RESTORE_OK:-0}" -eq 1 ] && return 0 || return 1
  fi
  RESTORED=1
  trap '' INT TERM HUP
  if [ -d "$BAK_DIR" ] && [ -f "$BAK_DIR/manifest.json" ]; then
    if python3 - "$BAK_DIR" <<'PY'
import json, os, shutil, sys
bak = sys.argv[1]
manifest = os.path.join(bak, "manifest.json")
with open(manifest, encoding="utf-8") as f:
    entries = json.load(f)
for item in entries:
    src = item["backup"]
    dst = item["original"]
    if os.path.exists(src):
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.move(src, dst)
PY
    then
      RESTORE_OK=1
      return 0
    else
      RESTORE_OK=0
      return 1
    fi
  fi
  RESTORE_OK=1
  return 0
}
cleanup_on_exit() {
  local rc=$?
  if [ "${SUCCEEDED:-0}" -ne 1 ]; then
    if ! restore_profiles; then
      echo "WARN: failed to restore profiles from $BAK_DIR; leaving backup intact" >&2
      return "$rc"
    fi
  fi
  rm -rf "$BAK_DIR"
  return "$rc"
}
on_signal() {
  local code=$1
  restore_profiles || true
  exit "$code"
}
trap 'on_signal 130' INT
trap 'on_signal 143' TERM
trap 'on_signal 129' HUP
trap 'cleanup_on_exit' EXIT

python3 - "$BAK_DIR" "$TEAM" "$BID" <<'PY'
import glob, json, os, plistlib, shutil, subprocess, sys
bak_dir, team, bid = sys.argv[1], sys.argv[2], sys.argv[3]
target_app_id = f"{team}.{bid}"
manifest_path = os.path.join(bak_dir, "manifest.json")
def write_manifest(items):
    tmp = manifest_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(items, f)
    os.replace(tmp, manifest_path)
dirs = [
    os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles"),
    os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles"),
]
entries = []
idx = 0
write_manifest(entries)
for d in dirs:
    if not os.path.isdir(d):
        continue
    for p in sorted(glob.glob(os.path.join(d, "*.mobileprovision"))):
        try:
            raw = subprocess.check_output(["security", "cms", "-D", "-i", p], stderr=subprocess.DEVNULL)
            pl = plistlib.loads(raw)
        except Exception:
            continue
        teams = pl.get("TeamIdentifier") or []
        app_id = (pl.get("Entitlements") or {}).get("application-identifier") or ""
        if team in teams and app_id == target_app_id:
            dst = os.path.join(bak_dir, f"{idx}_{os.path.basename(p)}")
            idx += 1
            entries.append({"original": p, "backup": dst})
            write_manifest(entries)
            shutil.move(p, dst)
PY

# The throwaway app builds cleanly or may fail to link; only its embedded profile matters.
xcodebuild -project ProfileGen.xcodeproj -scheme App -configuration Debug -destination "id=$UDID" \
  -derivedDataPath dd -allowProvisioningUpdates -allowProvisioningDeviceRegistration build > build.log 2>&1 || true
P=$(find dd -path "$BUILD_SUBPATH" 2>/dev/null | head -1 || true)
if [ -z "$P" ]; then
  echo "no profile produced (platform=$PLATFORM team=$TEAM); see $W/build.log"
  grep -iE 'error:|No Accounts|DVTDeveloperAccount|authentication|session' build.log | head -n 10 || true
  exit 1
fi
CACHED="$T/profiles/${TEAM}_${UDID}_${BID}.mobileprovision"
COMPAT="$T/profiles/${BID}.mobileprovision"
cp "$P" "$CACHED"
cp "$P" "$COMPAT"
SUCCEEDED=1
rm -rf "$BAK_DIR"
trap - EXIT INT TERM HUP
python3 - "$CACHED" <<'PY'
import plistlib, subprocess, sys
raw = subprocess.check_output(["security", "cms", "-D", "-i", sys.argv[1]], stderr=subprocess.DEVNULL)
pl = plistlib.loads(raw)
print(f"CreationDate: {pl.get('CreationDate')}")
print(f"ExpirationDate: {pl.get('ExpirationDate')}")
PY
ENT_XML=$(security cms -D -i "$CACHED" | plutil -extract Entitlements xml1 -o - -)
echo "$ENT_XML" | grep -oE '<key>[^<]+' | sed 's/<key>/  /'
if [ "$PLATFORM" != "tvos" ]; then
  if echo "$ENT_XML" | grep -q 'com.apple.developer.kernel.increased-memory-limit'; then
    echo "IML entitlement: PRESENT"
  else
    echo "WARNING: IML entitlement missing from profile (free-account Xcode profile may have stripped it; GetMoreRam can patch App ID if needed)"
  fi
fi
echo "-> $CACHED"
echo "-> $COMPAT"

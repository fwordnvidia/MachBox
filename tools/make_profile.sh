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
printf '@main struct A { static func main() {} }\n' > Src/main.swift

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
# The throwaway app may fail to compile/link; only its embedded profile matters.
xcodebuild -project ProfileGen.xcodeproj -scheme App -configuration Debug -destination "id=$UDID" \
  -derivedDataPath dd -allowProvisioningUpdates -allowProvisioningDeviceRegistration build > build.log 2>&1 || true
P=$(find dd -path "$BUILD_SUBPATH" | head -1)
[ -n "$P" ] || { echo "no profile produced (platform=$PLATFORM team=$TEAM); see $W/build.log"; exit 1; }
CACHED="$T/profiles/${TEAM}_${UDID}_${BID}.mobileprovision"
COMPAT="$T/profiles/${BID}.mobileprovision"
cp "$P" "$CACHED"
cp "$P" "$COMPAT"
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

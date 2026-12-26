#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# One-click catch-up script for iPhone Air (00008150-000A3C960178401C) when it returns online.
# Combines TASK_20261226_02 deferred items + TASK_20261226_03 v0.8.1 L1/L2 runners & live Steam Cloud probe.
#
# Safety guarantees:
#   - 0 git push, 0 git tag, 0 device reboot, 0 sudo
#   - NEVER uses devicectl --remove-existing-content true
#   - In-place upgrade of com.kurosaki.macprobe.hkb7798c37 (Team HKB7798C37, 3/3 slot limit)
#   - Preserves Bloodborne CUSA03023 + SPRJ0005 saves + P5R offline token 11865179933 + SYSTEM.DAT + Keychain session

set -euo pipefail

REPO="/Volumes/2tb（游戏）/macos-on-ios-public"
IPHONE_UDID="00008150-000A3C960178401C"
BUNDLE_ID="com.kurosaki.macprobe.hkb7798c37"
TEAM_ID="HKB7798C37"
IDENTITY="A44C1AD69700F29D211DAD4831C5D2F4410575CA"
APP_OUT="/tmp/MacContainer_iphone_v081.app"

echo "=== [1/6] Non-blocking iPhone Air reachability & lockState probe ==="
if ! xcrun devicectl list devices --timeout 15 | grep -q "${IPHONE_UDID}.*connected"; then
    echo "[SKIP] iPhone Air (${IPHONE_UDID}) is not connected. Re-run once plugged in/on Wi-Fi."
    exit 0
fi
LOCK_INFO="$(xcrun devicectl device info lockState --device "${IPHONE_UDID}" --timeout 15)"
echo "${LOCK_INFO}"
if echo "${LOCK_INFO}" | grep -q "passcodeRequired: true"; then
    echo "[SKIP] iPhone Air is locked. Unlock it and re-run."
    exit 0
fi

cd "${REPO}"
PROFILE="$(python3 -c '
import glob, os, plistlib, subprocess
for p in glob.glob(os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles/*.mobileprovision")):
    try:
        raw = subprocess.check_output(["security", "cms", "-D", "-i", p], stderr=subprocess.DEVNULL)
        pl = plistlib.loads(raw)
        if pl.get("TeamIdentifier") == ["HKB7798C37"] and "hkb7798c37" in str(pl.get("Entitlements", {}).get("application-identifier", "")):
            print(p); break
    except Exception:
        pass
')"
if [[ -z "${PROFILE}" ]]; then
    echo "[ERR] Could not locate provisioning profile for ${BUNDLE_ID} (${TEAM_ID})."
    exit 1
fi
echo "Using profile: ${PROFILE}"

echo "=== [2/6] Build & in-place upgrade MacContainer (v0.8.1) ==="
cargo build --release --target aarch64-apple-ios -p machbox-core --features ffi
python3 tools/build_container.py --iphone --identity "${IDENTITY}" --team "${TEAM_ID}" --profile "${PROFILE}" "${APP_OUT}" "${BUNDLE_ID}"
xcrun devicectl device install app --device "${IPHONE_UDID}" "${APP_OUT}" --timeout 120

echo "=== [3/6] Push HKB7798C37-signed L1/L2 runners (.machbox-new atomic swap, NO --remove-existing-content) ==="
RUNNERS_DIR="${REPO}/build/runners_ios_iphone"
if [[ ! -f "${RUNNERS_DIR}/libMachBoxLoveRunner.dylib" ]]; then
    python3 tools/build_l1_l2_runners.py --engines love,godot,fna
fi
push_runner() {
    local src="$1" subdir="$2" base
    base="$(basename "${src}")"
    xcrun devicectl device copy to --device "${IPHONE_UDID}" \
        --domain-type appDataContainer --domain-identifier "${BUNDLE_ID}" \
        --source "${src}" --destination "Documents/Runners/${subdir}/${base}.machbox-new" --timeout 120
}
push_runner "${RUNNERS_DIR}/libSDL3.dylib" "Love"
push_runner "${RUNNERS_DIR}/libMachBoxLoveRunner.dylib" "Love"
push_runner "${RUNNERS_DIR}/libMachBoxGodotRunner.dylib" "Godot"
if [[ -f "${RUNNERS_DIR}/libMachBoxFnaRunner.dylib" ]]; then
    for fn in libSDL3.dylib libFAudio.dylib libFNA3D.dylib libMachBoxFnaRunner.dylib \
              libmonosgen-2.0.dylib libSystem.Native.dylib libSystem.Globalization.Native.dylib \
              libSystem.IO.Compression.Native.dylib libSystem.Net.Security.Native.dylib \
              libSystem.Private.CoreLib.aot.dylib libSystem.Security.Cryptography.Native.Apple.dylib; do
        [[ -f "${RUNNERS_DIR}/${fn}" ]] && push_runner "${RUNNERS_DIR}/${fn}" "FNA"
    done
fi

echo "=== [4/6] Live Valve schwarz172 Steam Cloud 1687950 status check (no tokens printed) ==="
xcrun devicectl device process launch --device "${IPHONE_UDID}" --terminate-existing \
    --environment-variables '{"MC_LIVE_E2E_ACTION":"status"}' --console "${BUNDLE_ID}" --timeout 35 \
    > /tmp/iphone_v081_steam_status.log 2>&1 || true
grep -E "cloud_1687950|signed_in|status|atomic runner install" /tmp/iphone_v081_steam_status.log | head -n 40 || true

echo "=== [5/6] Deferred TASK_20261226_02 Checklist (manual/interactive confirmation) ==="
cat <<'EOF'
Next checks to run when iPhone Air is at <= 50 C thermal nominal:
  1. DenuvoProbe safe single-entry cleanup (confirm Bloodborne 29,393 files + P5R 11865179933/SYSTEM.DAT untouched before & after)
  2. P5R (1687950) 45-60s live launch with DXMT_ASYNC_READBACK_OPT=1 -> record [gpu-perf] readback Map waits vs 49.3 ms/frame baseline
  3. Bloodborne CUSA03023 240s isothermal cooldown 3-tier A/B (540p+CAS45+2xFI -> 240s -> 540p+CAS45+FI0 -> 240s -> 360p+CAS45+FI0)
  4. Verify tools/machbox_auto_resign.py --status shows all 4 targets fresh (>84h)
EOF

echo "=== [6/6] Return iPhone Air to clean Launcher Home keepalive ==="
xcrun devicectl device process launch --device "${IPHONE_UDID}" --terminate-existing "${BUNDLE_ID}" --timeout 20 || true
echo "[DONE] iPhone Air v0.8.1 catch-up complete."

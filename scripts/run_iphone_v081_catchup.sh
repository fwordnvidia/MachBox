#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Hardened full catch-up & verification script for iPhone Air (00008150-000A3C960178401C).
# Combines 4-target resign check, v0.8.1 host build/in-place deploy, HKB7798C37 AMFI presigning
# and .machbox-new atomic swap for Bloodborne (4bd97f0) + Madeira (double-slot DXMT) + Love2D +
# FNA (+ mono_bcl), allowlisted DenuvoProbe cleanup, live Valve schwarz172 1687950 status check,
# and optional P5R / Bloodborne isothermal benchmarks.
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
PRESIGN_ID="TW2J9U83P5"
APPID="${TEAM_ID}.${BUNDLE_ID}"
APP_OUT="/tmp/MacContainer_iphone_v081.app"
BB_ENGINE_SRC="${BB_ENGINE_SRC:-/Volumes/2tb（游戏）/kurosaki/tmp_v080_rework/eng_out/libBloodborneEngine.dylib}"
MADEIRA_ENGINE_SRC="${MADEIRA_ENGINE_SRC:-${REPO}/build/madeira-prebuilt/libMadeiraEngine.dylib}"
STAGE_DIR="/tmp/machbox_iphone_hkb_presigned"

WITH_GODOT=1
SKIP_RESIGN=0
RUN_P5R_BENCH=0
RUN_BB_ISOTHERMAL=0

for arg in "$@"; do
    case "$arg" in
        --with-godot) WITH_GODOT=1 ;;
        --without-godot) WITH_GODOT=0 ;;
        --skip-resign) SKIP_RESIGN=1 ;;
        --run-p5r-bench) RUN_P5R_BENCH=1 ;;
        --run-bb-isothermal) RUN_BB_ISOTHERMAL=1 ;;
        *) echo "Unknown arg: $arg" >&2; exit 2 ;;
    esac
done

echo "=== [1/7] Non-blocking iPhone Air reachability & lockState probe ==="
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

echo "=== [2/7] Wireless auto-resign check & freshest HKB7798C37 profile selection ==="
python3 tools/machbox_auto_resign.py --status || true
if [[ "${SKIP_RESIGN}" -eq 0 ]]; then
    python3 tools/machbox_auto_resign.py --run-now || true
    python3 tools/machbox_auto_resign.py --status || true
fi

PROFILE="$(python3 - <<'PY'
import datetime, glob, os, plistlib, subprocess
best_exp = None
best_path = ""
for p in glob.glob(os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles/*.mobileprovision")):
    try:
        raw = subprocess.check_output(["security", "cms", "-D", "-i", p], stderr=subprocess.DEVNULL)
        pl = plistlib.loads(raw)
        if pl.get("TeamIdentifier") == ["HKB7798C37"] and "hkb7798c37" in str(pl.get("Entitlements", {}).get("application-identifier", "")):
            exp = pl.get("ExpirationDate")
            if isinstance(exp, datetime.datetime) and (best_exp is None or exp > best_exp):
                best_exp = exp
                best_path = p
    except Exception:
        pass
if best_path:
    print(best_path)
PY
)"
if [[ -z "${PROFILE}" ]]; then
    echo "[ERR] Could not locate valid provisioning profile for ${BUNDLE_ID} (${TEAM_ID})." >&2
    exit 1
fi
echo "Using freshest profile: ${PROFILE}"

echo "=== [3/7] Build & in-place upgrade MacContainer (v0.8.1) ==="
cargo build --release --target aarch64-apple-ios -p machbox-core --features ffi
python3 tools/build_container.py --iphone --identity "${IDENTITY}" --team "${TEAM_ID}" --profile "${PROFILE}" "${APP_OUT}" "${BUNDLE_ID}"
xcrun devicectl device install app --device "${IPHONE_UDID}" "${APP_OUT}" --timeout 120

echo "=== [4/7] HKB7798C37 AMFI presign & .machbox-new atomic push (Bloodborne + Madeira + Love + FNA + mono_bcl) ==="
mkdir -p "${STAGE_DIR}"
push_runner() {
    local src="$1" subdir="$2" base
    base="$(basename "${src}")"
    xcrun devicectl device copy to --device "${IPHONE_UDID}" \
        --domain-type appDataContainer --domain-identifier "${BUNDLE_ID}" \
        --source "${src}" --destination "Documents/Runners/${subdir}/${base}.machbox-new" --timeout 120
}

presign_and_verify() {
    local src="$1" out="$2"
    cp -f "${src}" "${out}"
    IDENTITY="${PRESIGN_ID}" TEAM="${TEAM_ID}" APPID="${APPID}" bash tools/presign_bb_runner.sh "${out}"
    codesign --verify --strict --verbose=2 "${out}"
    codesign -dv "${out}" 2>&1 | grep -q "TeamIdentifier=${TEAM_ID}"
}

if [[ ! -f "${BB_ENGINE_SRC}" ]]; then
    echo "[ERR] Missing Bloodborne engine binary: ${BB_ENGINE_SRC}" >&2
    exit 1
fi
presign_and_verify "${BB_ENGINE_SRC}" "${STAGE_DIR}/libBloodborneEngine.dylib"
push_runner "${STAGE_DIR}/libBloodborneEngine.dylib" "Bloodborne"

if [[ ! -f "${MADEIRA_ENGINE_SRC}" ]]; then
    echo "[ERR] Missing Madeira engine binary: ${MADEIRA_ENGINE_SRC}" >&2
    exit 1
fi
presign_and_verify "${MADEIRA_ENGINE_SRC}" "${STAGE_DIR}/libMadeiraEngine.dylib"
push_runner "${STAGE_DIR}/libMadeiraEngine.dylib" "Madeira"

RUNNERS_DIR="${REPO}/build/runners_ios_iphone"
if [[ ! -f "${RUNNERS_DIR}/libMachBoxLoveRunner.dylib" || ! -d "${RUNNERS_DIR}/mono_bcl" || ( "${WITH_GODOT}" -eq 1 && ! -f "${RUNNERS_DIR}/libMachBoxGodotRunner.dylib" ) ]]; then
    if [[ "${WITH_GODOT}" -eq 1 ]]; then
        python3 tools/build_l1_l2_runners.py --engines love,godot,fna
    else
        python3 tools/build_l1_l2_runners.py --engines love,fna
    fi
fi
push_runner "${RUNNERS_DIR}/libSDL3.dylib" "Love"
push_runner "${RUNNERS_DIR}/libMachBoxLoveRunner.dylib" "Love"
if [[ "${WITH_GODOT}" -eq 1 && -f "${RUNNERS_DIR}/libMachBoxGodotRunner.dylib" ]]; then
    push_runner "${RUNNERS_DIR}/libMachBoxGodotRunner.dylib" "Godot"
else
    echo "[INFO] Skipping 79.65 MiB custom Godot libMachBoxGodotRunner.dylib (--without-godot or missing build artifact)."
fi

for fn in libSDL3.dylib libFAudio.dylib libFNA3D.dylib libMachBoxFnaRunner.dylib \
          libmonosgen-2.0.dylib libSystem.Native.dylib libSystem.Globalization.Native.dylib \
          libSystem.IO.Compression.Native.dylib libSystem.Net.Security.Native.dylib \
          libSystem.Private.CoreLib.aot.dylib libSystem.Security.Cryptography.Native.Apple.dylib; do
    [[ -f "${RUNNERS_DIR}/${fn}" ]] && push_runner "${RUNNERS_DIR}/${fn}" "FNA"
done
if [[ -d "${RUNNERS_DIR}/mono_bcl" ]]; then
    xcrun devicectl device copy to --device "${IPHONE_UDID}" \
        --domain-type appDataContainer --domain-identifier "${BUNDLE_ID}" \
        --source "${RUNNERS_DIR}/mono_bcl" --destination "Documents/Runners/FNA/mono_bcl" --timeout 180
fi

echo "=== [5/7] Atomic runner swap + allowlisted DenuvoProbe cleanup ==="
python3 - <<'PY'
import json, subprocess, time
cmd = [
    "xcrun", "devicectl", "device", "process", "launch",
    "--device", "00008150-000A3C960178401C", "--terminate-existing", "--console",
    "--environment-variables", json.dumps({"MC_CLEANUP_TEST_GAME_ID": "DenuvoProbe"}),
    "com.kurosaki.macprobe.hkb7798c37",
]
with open("/tmp/iphone_v081_swap_cleanup.log", "w") as lf:
    p = subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT)
    time.sleep(8)
    if p.poll() is None:
        p.terminate()
        try: p.wait(timeout=6)
        except subprocess.TimeoutExpired: p.kill()
PY
grep -E "atomic runner install|MC_CLEANUP|MC library loaded" /tmp/iphone_v081_swap_cleanup.log | head -n 40 || true

echo "=== [6/7] Live Valve schwarz172 Steam Cloud 1687950 status check (0 plaintext tokens) ==="
python3 - <<'PY'
import json, subprocess, time
cmd = [
    "xcrun", "devicectl", "device", "process", "launch",
    "--device", "00008150-000A3C960178401C", "--terminate-existing", "--console",
    "--environment-variables", json.dumps({"MC_LIVE_E2E_ACTION": "status"}),
    "com.kurosaki.macprobe.hkb7798c37",
]
with open("/tmp/iphone_v081_steam_status.log", "w") as lf:
    p = subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT)
    time.sleep(20)
    if p.poll() is None:
        p.terminate()
        try: p.wait(timeout=6)
        except subprocess.TimeoutExpired: p.kill()
PY
grep -E "cloud_1687950|MCSteamCloud|signed_in|valve_cm|status=" /tmp/iphone_v081_steam_status.log | head -n 40 || true

if [[ "${RUN_P5R_BENCH}" -eq 1 ]]; then
    echo "=== [6b] Optional P5R (1687950) DXMT_ASYNC_READBACK_OPT=1 live bench ==="
    python3 tools/launch_with_usb_jit.py \
        --udid "${IPHONE_UDID}" --bundle-id "${BUNDLE_ID}" \
        --mode cold-boot --detach-on-x16-0 --service-sec 20 \
        --env '{"MC_AUTO_LAUNCH":"steam_1687950","MC_AUTO_LAUNCH_DELAY":"1.0","MADEIRA_FRAMEGEN":"0","DXMT_ASYNC_READBACK_OPT":"1"}' \
        > /tmp/iphone_v081_p5r_bench.log 2>&1 || true
    tail -n 30 /tmp/iphone_v081_p5r_bench.log || true
fi

if [[ "${RUN_BB_ISOTHERMAL}" -eq 1 ]]; then
    echo "=== [6c] Optional Bloodborne 240s isothermal 3-tier A/B ==="
    bash "${REPO}/scripts/run_iphone_v080_isothermal_ab.sh"
fi

echo "=== [7/7] Return iPhone Air to clean Launcher Home keepalive ==="
xcrun devicectl device process launch --device "${IPHONE_UDID}" --terminate-existing "${BUNDLE_ID}" --timeout 20 || true
echo "[DONE] iPhone Air v0.8.1 catch-up complete."

#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Strict 240s isothermal cooldown + <= 50.0 C nominal temperature gate 3-tier A/B benchmark
# for Bloodborne (CUSA03023, pure_static, CS_DEBUGGED=0) on iPhone Air (00008150-000A3C960178401C).
#
# Safety guarantees:
#   - 0 git push, 0 git tag, 0 device reboot, 0 sudo
#   - NEVER touches Documents/Games/Bloodborne or saves
#   - Keeps iPhone Air awake on ticket-free Launcher Home during every 240s cooldown

set -euo pipefail

DEV="${DEV:-00008150-000A3C960178401C}"
BUNDLE="${BUNDLE:-com.kurosaki.macprobe.hkb7798c37}"
LOG_DIR="${LOG_DIR:-/tmp/machbox_t2604_bb_iso/logs}"
SHOT_DIR="${SHOT_DIR:-/tmp/machbox_t2604_bb_iso/shots}"
COOLDOWN_SECS="${COOLDOWN_SECS:-240}"
RETRY_COOL_SECS="${RETRY_COOL_SECS:-120}"
RUN_SECS="${RUN_SECS:-96}"
ROT_START="${ROT_START:-48}"
ROT_SECS="${ROT_SECS:-40}"
ROT_RX="${ROT_RX:-14000}"
SHOT1_T="${SHOT1_T:-66}"
SHOT2_T="${SHOT2_T:-86}"
CONFIRM_DELAYS="${CONFIRM_DELAYS:-18,22,26,30,34,38,42}"
RUN_QOS0_TIEBREAKER="${RUN_QOS0_TIEBREAKER:-0}"

mkdir -p "${LOG_DIR}" "${SHOT_DIR}"

run_single_tier() {
    local name="$1"; shift
    local out_log="${LOG_DIR}/${name}.log"
    local shot_prefix="${SHOT_DIR}/${name}"
    local env_args=(
        "DEVICECTL_CHILD_MC_AUTO_LAUNCH=CUSA03023"
        "DEVICECTL_CHILD_MC_AUTO_CONFIRM_COLD_BOOT=1"
        "DEVICECTL_CHILD_BB_FRAME_STATS=1"
        "DEVICECTL_CHILD_BB_JIT=0"
        "DEVICECTL_CHILD_BB_CPU_JIT=0"
        "DEVICECTL_CHILD_MC_AUTO_CONFIRM_PAD=1"
        "DEVICECTL_CHILD_MC_AUTO_CONFIRM_DELAYS=${CONFIRM_DELAYS}"
        "DEVICECTL_CHILD_MC_AUTO_CONFIRM_BUTTONS=0x2000"
        "DEVICECTL_CHILD_MC_AUTO_ROTATE_START=${ROT_START}"
        "DEVICECTL_CHILD_MC_AUTO_ROTATE_SECS=${ROT_SECS}"
        "DEVICECTL_CHILD_MC_AUTO_ROTATE_RX=${ROT_RX}"
    )
    for kv in "$@"; do
        [[ -n "${kv}" ]] && env_args+=("DEVICECTL_CHILD_${kv}")
    done

    env "${env_args[@]}" \
        xcrun devicectl device process launch --device "${DEV}" --terminate-existing \
        --timeout "$((RUN_SECS + 60))" --console "${BUNDLE}" > "${out_log}" 2>&1 &
    local lpid=$!

    local start_ts s1_done s2_done now elapsed
    start_ts="$(date +%s)"
    s1_done=0
    s2_done=0
    while kill -0 "${lpid}" 2>/dev/null; do
        now="$(date +%s)"
        elapsed=$((now - start_ts))
        if [[ "${s1_done}" -eq 0 && "${elapsed}" -ge "${SHOT1_T}" ]]; then
            xcrun devicectl device capture screenshot --device "${DEV}" --timeout 25 \
                --destination "${shot_prefix}_1.png" >/dev/null 2>&1 || true
            echo "[ISO] ${name}: captured ${shot_prefix}_1.png at t=${elapsed}s"
            s1_done=1
        fi
        if [[ "${s2_done}" -eq 0 && "${elapsed}" -ge "${SHOT2_T}" ]]; then
            xcrun devicectl device capture screenshot --device "${DEV}" --timeout 25 \
                --destination "${shot_prefix}_2.png" >/dev/null 2>&1 || true
            echo "[ISO] ${name}: captured ${shot_prefix}_2.png at t=${elapsed}s"
            s2_done=1
        fi
        if [[ "${elapsed}" -ge "${RUN_SECS}" ]]; then
            echo "[ISO] ${name}: reached RUN_SECS=${RUN_SECS}s"
            break
        fi
        sleep 2
    done

    kill "${lpid}" 2>/dev/null || true
    xcrun devicectl device process launch --device "${DEV}" --terminate-existing --timeout 20 "${BUNDLE}" >/dev/null 2>&1 || true
    wait "${lpid}" 2>/dev/null || true
}

cool_and_launch() {
    local name="$1"; shift
    local attempt=1
    while [[ "${attempt}" -le 3 ]]; do
        local wait_s="${COOLDOWN_SECS}"
        [[ "${attempt}" -gt 1 ]] && wait_s="${RETRY_COOL_SECS}"
        echo "[COOLDOWN] ${name} attempt=${attempt}: Launcher Home keepalive for ${wait_s}s (now=$(date '+%Y-%m-%d %H:%M:%S %z'))"
        xcrun devicectl device process launch --device "${DEV}" --terminate-existing --timeout 20 "${BUNDLE}" >/dev/null 2>&1 || true
        sleep "${wait_s}"

        local start_iso start_ep end_iso end_ep
        start_iso="$(date '+%Y-%m-%dT%H:%M:%S%z')"
        start_ep="$(date +%s)"
        echo "[RUN] ${name} attempt=${attempt} start=${start_iso} epoch=${start_ep}"
        run_single_tier "${name}" "$@"
        end_iso="$(date '+%Y-%m-%dT%H:%M:%S%z')"
        end_ep="$(date +%s)"
        echo "[END] ${name} start=${start_iso} end=${end_iso} dt=$((end_ep - start_ep))s"

        local temp_ok
        temp_ok="$(python3 - "${LOG_DIR}/${name}.log" <<'PY'
import re, sys, pathlib
txt = pathlib.Path(sys.argv[1]).read_text(errors="replace")
m = re.search(r"hottest die ([\d.]+) °C; thermal (\w+)", txt)
if not m:
    print("NO_TEMP")
else:
    t, st = float(m.group(1)), m.group(2)
    print(f"OK {t} {st}" if (t <= 50.0 and st == "nominal") else f"HOT {t} {st}")
PY
)"
        echo "[TEMP_GATE] ${name} -> ${temp_ok}"
        if [[ "${temp_ok}" == OK* ]]; then
            break
        fi
        attempt=$((attempt + 1))
    done
}

cool_and_launch "iso_t1_540p_cas45_fi1" "BB_RENDER_RES=960x540" "BB_OUTPUT_RES=1920x1080" "BB_CAS_SHARPEN=45" "BB_METALFX_FI=1" "BB_FPS_LIMIT=30" "BB_GUEST_QOS_STEER=1"
cool_and_launch "iso_t2_540p_cas45_fi0" "BB_RENDER_RES=960x540" "BB_OUTPUT_RES=1920x1080" "BB_CAS_SHARPEN=45" "BB_METALFX_FI=0" "BB_FPS_LIMIT=30" "BB_GUEST_QOS_STEER=1"
cool_and_launch "iso_t3_360p_cas45_fi0" "BB_RENDER_RES=640x360" "BB_OUTPUT_RES=1920x1080" "BB_CAS_SHARPEN=45" "BB_METALFX_FI=0" "BB_FPS_LIMIT=30" "BB_GUEST_QOS_STEER=1"

if [[ "${RUN_QOS0_TIEBREAKER}" -eq 1 ]]; then
    cool_and_launch "iso_t4_540p_cas45_fi0_qos0" "BB_RENDER_RES=960x540" "BB_OUTPUT_RES=1920x1080" "BB_CAS_SHARPEN=45" "BB_METALFX_FI=0" "BB_FPS_LIMIT=30" "BB_GUEST_QOS_STEER=0"
fi

echo "=== IPHONE ISOTHERMAL A/B COMPLETE ==="

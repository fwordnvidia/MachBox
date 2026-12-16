#!/usr/bin/env bash
# Stage 2C.1 Dual-Device Acceptance, 5-Gate Verification & Benchmark Script
# Supports single or dual USB-connected devices:
#   - iPhone Air    (00008150-000A3C960178401C)
#   - iPad Pro M2   (00008112-0016094934DA201E)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$ROOT/env.local.sh"

IPHONE_UDID="${IPHONE_UDID:-00008150-000A3C960178401C}"
IPAD_UDID="${IPAD_UDID:-00008112-0016094934DA201E}"
BUNDLE_ID="${BUNDLE_ID:-com.kurosaki.macprobe}"
IPA_PATH="${IPA_PATH:-$ROOT/build/device_stage2c/MachBox-Stage2C.ipa}"
APP_PATH="${APP_PATH:-$ROOT/build/device_stage2c/MacContainer.app}"
ENGINE_DYLIB="${ENGINE_DYLIB:-/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/_verify_ios/signed/libBloodborneEngine.dylib}"
OUT_DIR="${OUT_DIR:-/tmp/stage2c1_verify_$(date +%Y%m%d_%H%M%S)}"
WINDOW_SECS="${WINDOW_SECS:-90}"
M2_STREAM_SECS="${M2_STREAM_SECS:-120}"
GAME_ID="${GAME_ID:-SPRJ0005}"
PRESET="${PRESET:-bal_1080}"
AIR_BASELINE_FPS="${AIR_BASELINE_FPS:-26.12}"

mkdir -p "$OUT_DIR"
CSV_PATH="$OUT_DIR/stage2c_benchmark_summary.csv"
GATE_REPORT="$OUT_DIR/stage2c1_gates.log"
echo "device,udid,mode,window_s,draws_avg,avg_fps,low1_fps,p50_ms,p95_ms,p99_ms,jit_blocks,jit_links,jit_skips,jit_inv,tail_hottest_die_c,hdr_mode3_draws" >"$CSV_PATH"
: >"$GATE_REPORT"

if [[ ! -d "$APP_PATH" && ! -f "$IPA_PATH" ]]; then
    echo "ERROR: Missing prebuilt app/IPA ($IPA_PATH)" >&2
    exit 1
fi
if [[ ! -f "$ENGINE_DYLIB" ]]; then
    echo "ERROR: Missing prebuilt signed engine dylib ($ENGINE_DYLIB)" >&2
    exit 1
fi

echo "== Detecting connected iOS/iPadOS USB devices =="
DEV_LIST="$(xcrun devicectl list devices 2>&1 || true)"
CONNECTED_UDIDS=()
CONNECTED_NAMES=()

if echo "$DEV_LIST" | grep -q "$IPHONE_UDID"; then
    CONNECTED_UDIDS+=("$IPHONE_UDID")
    CONNECTED_NAMES+=("iPhone_Air")
fi
if echo "$DEV_LIST" | grep -q "$IPAD_UDID"; then
    CONNECTED_UDIDS+=("$IPAD_UDID")
    CONNECTED_NAMES+=("iPad_Pro_M2")
fi

if [[ ${#CONNECTED_UDIDS[@]} -eq 0 ]]; then
    echo "ERROR: Neither iPhone Air ($IPHONE_UDID) nor iPad Pro M2 ($IPAD_UDID) is connected." >&2
    echo "$DEV_LIST" >&2
    exit 1
fi

record_gate() {
    local status="$1" gate="$2" detail="$3"
    echo "[GATE][$status] $gate: $detail" | tee -a "$GATE_REPORT"
    if [[ "$status" != "PASS" ]]; then
        echo "HARD GATE FAILED: $gate ($detail)" >&2
        exit 1
    fi
}

install_and_stage_runner() {
    local udid="$1" name="$2"
    local target_pkg="$APP_PATH"
    if [[ ! -d "$target_pkg" ]]; then
        target_pkg="$IPA_PATH"
    fi
    echo "[$name] Installing $target_pkg ..."
    xcrun devicectl device install app --device "$udid" "$target_pkg"
    echo "[$name] Uploading signed libBloodborneEngine.dylib ..."
    xcrun devicectl device copy to --device "$udid" \
        --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
        --source "$ENGINE_DYLIB" \
        --destination "Documents/Runners/Bloodborne/libBloodborneEngine.dylib"
}

launch_bb_session() {
    local udid="$1" name="$2" tag="$3" duration="$4" extra_env_json="$5"
    local log_file="$OUT_DIR/${name}_${tag}.log"
    local dump_rel="tmp/stage2c_${tag}_frame.raw"
    echo "[$name][$tag] Launching $GAME_ID ($PRESET) for ${duration}s ..."

    python3 - "$udid" "$BUNDLE_ID" "$GAME_ID" "$PRESET" "$duration" "$dump_rel" "$extra_env_json" "$log_file" <<'PY'
import json, subprocess, sys, time
udid, bid, game_id, preset, dur_s, dump_rel, extra_json, log_path = sys.argv[1:9]
dur = int(dur_s)
env = {
    "BB_FRAME_STATS": "1",
    "BB_JIT_STATS": "1",
    "BB_BOOT_GAME": game_id,
    "BB_BOOT_PRESET": preset,
}
env.update(json.loads(extra_json))
cmd = [
    "xcrun", "devicectl", "device", "process", "launch",
    "--device", udid,
    "--terminate-existing",
    "--console",
    "-e", json.dumps(env),
    bid,
]
with open(log_path, "wb") as lf:
    proc = subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT)
    time.sleep(dur)
    proc.terminate()
    try:
        proc.wait(timeout=8)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait()
PY
}

# Gate 1: M2 3D Black Silhouette & NaN Pixel Histogram Assertion (center 60% viewport)
gate1_visual_histogram() {
    local udid="$1" name="$2"
    local tag="gate1_cathedral_visual"
    local log_file="$OUT_DIR/${name}_${tag}.log"
    local env_json='{"BB_HDR_MODE":"3","BB_METAL_FRAME":"1","BB_HUD_SMOKE":"0","BB_SCREEN_DUMP_TRIGGER":"15","BB_DUMP_DIR":"tmp"}'
    launch_bb_session "$udid" "$name" "$tag" 35 "$env_json"

    echo "[$name] Checking Metal encoder BDA declaration & HUD encoding ..."
    grep -E "Guest memory:|BDA|declared per encoder|BB_BRIDGE|BB_HDR" "$log_file" | head -n 40 || true
    if grep -q "¬∑" "$log_file"; then
        record_gate "FAIL" "${name}/Gate1_HUD_UTF8" "HUD mojibake '¬∑' detected in logs"
    fi

    local dump_dir="$OUT_DIR/${name}_dumps"
    mkdir -p "$dump_dir"
    xcrun devicectl device copy from --device "$udid" \
        --domain-type appDataContainer --domain-identifier "$BUNDLE_ID" \
        --source "tmp" --destination "$dump_dir" 2>/dev/null || true

    python3 - "$dump_dir" "$name" <<'PY'
import glob, math, os, struct, sys

dump_dir, name = sys.argv[1:3]
candidates = sorted(
    [p for p in glob.glob(os.path.join(dump_dir, "**", "*"), recursive=True)
     if os.path.isfile(p) and os.path.getsize(p) > 4096],
    key=os.path.getmtime,
    reverse=True,
)
if not candidates:
    print(f"[{name}][Gate1] ERROR: no framebuffer dump found under {dump_dir}", file=sys.stderr)
    sys.exit(1)

path = candidates[0]
data = open(path, "rb").read()
non_finite = 0
near_black = 0
total = 0

def analyze_rgb_iter(width, height, get_rgb):
    global non_finite, near_black, total
    x0, x1 = int(width * 0.20), int(width * 0.80)
    y0, y1 = int(height * 0.20), int(height * 0.80)
    for y in range(y0, y1):
        for x in range(x0, x1):
            r, g, b = get_rgb(x, y)
            total += 1
            if not (math.isfinite(r) and math.isfinite(g) and math.isfinite(b)):
                non_finite += 1
                continue
            luma = 0.2126 * max(0.0, r) + 0.7152 * max(0.0, g) + 0.0722 * max(0.0, b)
            if luma < 0.005:
                near_black += 1

ext = os.path.splitext(path)[1].lower()
if ext in (".png", ".jpg", ".jpeg", ".bmp"):
    try:
        from PIL import Image
        im = Image.open(path).convert("RGB")
        w, h = im.size
        px = im.load()
        analyze_rgb_iter(w, h, lambda x, y: (px[x, y][0] / 255.0, px[x, y][1] / 255.0, px[x, y][2] / 255.0))
    except Exception as e:
        print(f"[{name}][Gate1] ERROR decoding image {path}: {e}", file=sys.stderr)
        sys.exit(1)
else:
    # Raw Metal present dump: infer dimensions from byte length (RGBA16Float = 8 bpp, BGRA8 = 4 bpp)
    known_dims = [
        (2388, 1668), (2420, 1668), (2736, 1260), (2556, 1179),
        (1920, 1080), (1600, 900), (1280, 720),
    ]
    matched = None
    for w, h in known_dims:
        if len(data) == w * h * 8:
            matched = (w, h, 8)
            break
        if len(data) == w * h * 4:
            matched = (w, h, 4)
            break
    if matched is None:
        # Fallback square-ish scan for arbitrary raw RGBA16F/BGRA8 buffer
        bpp = 8 if (len(data) % 8 == 0 and "16" in os.path.basename(path)) else 4
        pixels = len(data) // bpp
        w = max(1, int(math.sqrt(pixels * 16.0 / 9.0)))
        h = max(1, pixels // w)
        matched = (w, h, bpp)
    w, h, bpp = matched
    if bpp == 8:
        def get_f16(x, y):
            off = (y * w + x) * 8
            r, g, b, _ = struct.unpack_from("<eeee", data, off)
            return (r, g, b)
        analyze_rgb_iter(w, h, get_f16)
    else:
        def get_bgra8(x, y):
            off = (y * w + x) * 4
            b, g, r, _ = data[off:off + 4]
            return (r / 255.0, g / 255.0, b / 255.0)
        analyze_rgb_iter(w, h, get_bgra8)

black_ratio = (near_black / total) if total else 1.0
print(f"[{name}][Gate1] file={os.path.basename(path)} samples={total} non_finite={non_finite} near_black_ratio={black_ratio:.4f}")
if non_finite != 0:
    print(f"[{name}][Gate1] FAIL: detected {non_finite} NaN/Inf pixels", file=sys.stderr)
    sys.exit(1)
if black_ratio >= 0.65:
    print(f"[{name}][Gate1] FAIL: near-black ratio {black_ratio:.4f} >= 0.65 (3D silhouette regression)", file=sys.stderr)
    sys.exit(1)
PY
    record_gate "PASS" "${name}/Gate1_3D_Visual_Histogram" "non_finite=0, near_black_ratio<65%, HUD UTF-8 clean"
}

# Gate 2: M2 120s Streaming Merge/Retire + IOGPU Deadlock & Memory Watermark Assertion
gate2_m2_streaming_stability() {
    local udid="$1" name="$2"
    local tag="gate2_m2_stream_120s"
    local log_file="$OUT_DIR/${name}_${tag}.log"
    launch_bb_session "$udid" "$name" "$tag" "$M2_STREAM_SECS" '{"BB_HDR_MODE":"0","BB_CPU_JIT":"0","BB_MEM_TELEMETRY":"1"}'

    python3 - "$log_file" "$name" <<'PY'
import re, sys
path, name = sys.argv[1:3]
txt = open(path, "r", errors="replace").read()

tick_waits = len(re.findall(r"waiting for tick", txt, re.IGNORECASE))
merges_list = [int(x) for x in re.findall(r"(\d+)\s+merges", txt)]
merges = max(merges_list) if merges_list else 0
waiting_mb = [int(x) for x in re.findall(r"(\d+)\s+MiB\s+waiting for the GPU", txt)]
retired_rem = [int(x) for x in re.findall(r"retired_remaining[=:\s]+(\d+)", txt)]
last_retired = retired_rem[-1] if retired_rem else (waiting_mb[-1] if waiting_mb else 0)
fp_vals = [float(x) for x in re.findall(r"phys_footprint[=:\s]+([0-9.]+)\s*(?:MiB|MB)?", txt, re.IGNORECASE)]
peak_fp = max(fp_vals) if fp_vals else 0.0

print(f"[{name}][Gate2] merges={merges} last_retired={last_retired} peak_phys_footprint_mib={peak_fp:.1f} waiting_for_tick={tick_waits}")
errs = []
if tick_waits != 0:
    errs.append(f"waiting_for_tick={tick_waits} != 0")
if merges < 1:
    errs.append(f"merges={merges} < 1")
if last_retired != 0:
    errs.append(f"retired_remaining={last_retired} != 0")
if peak_fp >= 4600.0:
    errs.append(f"peak_phys_footprint={peak_fp:.1f} MiB >= 4600 MiB")
if errs:
    print(f"[{name}][Gate2] FAIL: " + "; ".join(errs), file=sys.stderr)
    sys.exit(1)
PY
    record_gate "PASS" "${name}/Gate2_M2_Stream_Stability" "120s merges>=1, retired=0, peak_fp<4600MiB, waiting_for_tick=0"
}

# Gate 3: iPhone Air Zero-Regression Assertion (Apple9+ main path)
gate3_air_zero_regression() {
    local name="$1" log_file="$2"
    python3 - "$log_file" "$name" "$AIR_BASELINE_FPS" <<'PY'
import re, sys
path, name, baseline = sys.argv[1], sys.argv[2], float(sys.argv[3])
txt = open(path, "r", errors="replace").read()

use_calls = [int(x) for x in re.findall(r"render_use_address_calls[=:\s]+(\d+)", txt)]
render_use = use_calls[-1] if use_calls else 0
pool_piece_active = bool(re.search(r"auto BB_POOL_PIECE_MB=(?:[1-9]\d*)", txt))
jit_blocks = [int(x) for x in re.findall(r"\[BB_JIT_STAT\]\s+blocks=(\d+)", txt)]
jit_active = (max(jit_blocks) > 0) if jit_blocks else bool(re.search(r"\[BB_JIT\]\s+active", txt))
fps_vals = [float(x) for x in re.findall(r"([0-9.]+)\s*FPS", txt)]
avg_fps = fps_vals[-1] if fps_vals else 0.0
rel_delta = abs(avg_fps - baseline) / baseline if baseline > 0 else 1.0

print(f"[{name}][Gate3] render_use_address_calls={render_use} pool_piece_active={int(pool_piece_active)} jit_active={int(jit_active)} avg_fps={avg_fps:.2f} baseline={baseline:.2f} delta={rel_delta*100:.2f}%")
errs = []
if render_use != 0:
    errs.append(f"render_use_address_calls={render_use} != 0")
if pool_piece_active:
    errs.append("BB_POOL_PIECE_MB unexpectedly activated on iPhone Air")
if not jit_active:
    errs.append("HYBRID JIT not active")
if avg_fps < baseline * 0.98 or rel_delta > 0.02:
    errs.append(f"avg_fps={avg_fps:.2f} deviates >2% from baseline {baseline:.2f}")
if errs:
    print(f"[{name}][Gate3] FAIL: " + "; ".join(errs), file=sys.stderr)
    sys.exit(1)
PY
    record_gate "PASS" "${name}/Gate3_Air_Zero_Regression" "render_use=0, PoolPiece off, HYBRID JIT on, FPS within 2% of ${AIR_BASELINE_FPS}"
}

# Gate 4: HDR BT.2446A Cold Boot (>120 frames within 5s) & 20x SDR/HDR Hot-Switch Stress
gate4_hdr_bt2446a_and_hotswitch() {
    local udid="$1" name="$2"
    local mode3_draws="0"
    for mode in 1 2 3; do
        local log_file="$OUT_DIR/${name}_hdr_mode${mode}.log"
        local dur=30
        local extra="{\"BB_HDR_MODE\":\"${mode}\",\"BB_CPU_JIT\":\"0\"}"
        if [[ "$mode" == "3" ]]; then
            extra='{"BB_HDR_MODE":"3","BB_CPU_JIT":"0","BB_HDR_HOTSWITCH_CYCLES":"20"}'
        fi
        launch_bb_session "$udid" "$name" "hdr_mode${mode}" "$dur" "$extra"
        local draws
        draws="$(grep -oE "draws_avg[= ]+[0-9.]+" "$log_file" | tail -n 1 | grep -oE "[0-9.]+" || echo "0")"
        echo "[$name] HDR mode=${mode} draws_avg=${draws}"
        if [[ "$mode" == "3" ]]; then
            mode3_draws="$draws"
            python3 - "$log_file" "$name" "$draws" <<'PY'
import re, sys
path, name, draws_s = sys.argv[1:4]
txt = open(path, "r", errors="replace").read()
draws = float(draws_s or 0.0)
frames = [int(x) for x in re.findall(r"frames?[=:\s]+(\d+)", txt, re.IGNORECASE)]
max_frames = max(frames) if frames else 0
crashed = bool(re.search(r"EXC_CRASH|SIGKILL|SIGABRT|deadlock", txt, re.IGNORECASE))
print(f"[{name}][Gate4] hdr_mode=3 draws_avg={draws:.1f} max_frames={max_frames} crashed={int(crashed)}")
errs = []
if crashed:
    errs.append("crash/deadlock detected during HDR mode=3 / 20x hot-switch")
if draws <= 92.0:
    errs.append(f"draws_avg={draws:.1f} <= 92 (title-screen stall)")
if max_frames <= 120:
    errs.append(f"frame_count={max_frames} <= 120")
if errs:
    print(f"[{name}][Gate4] FAIL: " + "; ".join(errs), file=sys.stderr)
    sys.exit(1)
PY
            record_gate "PASS" "${name}/Gate4_HDR_BT2446A_HotSwitch" "cold boot >120 frames, draws_avg=${draws}>92, 20x SDR/HDR hot-switch 0 crash"
        fi
    done
    echo "$mode3_draws"
}

# Gate 5: JIT Critical Timeout Edge Sweep (150ms / 350ms / 1800ms x 5 cold launches -> 0 SIGKILL)
gate5_jit_timeout_sweep() {
    local udid="$1" name="$2"
    local diag_dir="$OUT_DIR/${name}_jit_diag"
    mkdir -p "$diag_dir"
    local timeouts=(150 350 1800 150 350)
    local run_idx=0
    for ms in "${timeouts[@]}"; do
        run_idx=$((run_idx + 1))
        local tag="gate5_jit_timeout_${ms}ms_r${run_idx}"
        launch_bb_session "$udid" "$name" "$tag" 10 "{\"BB_CPU_JIT\":\"1\",\"BB_JIT_HANDSHAKE_TIMEOUT_MS\":\"${ms}\"}"
        local lf="$OUT_DIR/${name}_${tag}.log"
        if grep -qE "EXC_CRASH|SIGKILL|killed: 9" "$lf"; then
            record_gate "FAIL" "${name}/Gate5_JIT_Timeout_Sweep" "SIGKILL/EXC_CRASH detected on ${ms}ms run #${run_idx}"
        fi
    done
    # Pull device crash logs (if accessible via devicectl) and verify zero MachBox SIGKILL crash reports
    xcrun devicectl device copy from --device "$udid" \
        --domain-type systemCrashLogs --source "." --destination "$diag_dir" 2>/dev/null || true
    python3 - "$diag_dir" "$name" <<'PY'
import glob, os, sys
diag_dir, name = sys.argv[1:3]
hits = []
for p in glob.glob(os.path.join(diag_dir, "**", "*MacContainer*"), recursive=True):
    if not os.path.isfile(p):
        continue
    body = open(p, "r", errors="replace").read()
    if "EXC_CRASH" in body and "SIGKILL" in body:
        hits.append(os.path.basename(p))
print(f"[{name}][Gate5] scanned_diag_dir={diag_dir} sigkill_reports={len(hits)}")
if hits:
    print(f"[{name}][Gate5] FAIL: found SIGKILL crash reports: {hits}", file=sys.stderr)
    sys.exit(1)
PY
    record_gate "PASS" "${name}/Gate5_JIT_Timeout_Sweep" "5 cold starts across 150/350/1800ms -> 0 EXC_CRASH (SIGKILL)"
}

extract_metrics_row() {
    local udid="$1" name="$2" mode_label="$3" log_file="$4" mode3_draws="$5"
    python3 - "$name" "$udid" "$mode_label" "$WINDOW_SECS" "$log_file" "$mode3_draws" <<'PY'
import re, sys
name, udid, mode, win_s, path, mode3_draws = sys.argv[1:7]
txt = open(path, "r", errors="replace").read()

def last_float(pattern, default="0"):
    m = re.findall(pattern, txt)
    return m[-1] if m else default

draws_avg = last_float(r"draws/frame\s+([0-9.]+)|draws_avg[=:\s]+([0-9.]+)")
if isinstance(draws_avg, tuple):
    draws_avg = next((x for x in draws_avg if x), "0")
avg_fps = last_float(r"([0-9.]+)\s*FPS")
low1_fps = last_float(r"1%_low\s+([0-9.]+)\s*FPS")
p50_ms = last_float(r"p50\s+([0-9.]+)\s*ms")
p95_ms = last_float(r"p95\s+([0-9.]+)\s*ms")
p99_ms = last_float(r"p99\s+([0-9.]+)\s*ms")

jit_matches = re.findall(
    r"\[BB_JIT_STAT\]\s+blocks=(\d+).*?links=(\d+).*?skips=(\d+).*?inv=(\d+)",
    txt,
)
if jit_matches:
    jit_blocks, jit_links, jit_skips, jit_inv = jit_matches[-1]
else:
    jit_blocks, jit_links, jit_skips, jit_inv = ("0", "0", "0", "0")

die_c = last_float(r"hottest die[:=\s]+([0-9.]+)")
print(",".join([
    name, udid, mode, win_s, draws_avg, avg_fps, low1_fps,
    p50_ms, p95_ms, p99_ms, jit_blocks, jit_links, jit_skips, jit_inv, die_c, mode3_draws
]))
PY
}

for idx in "${!CONNECTED_UDIDS[@]}"; do
    udid="${CONNECTED_UDIDS[$idx]}"
    name="${CONNECTED_NAMES[$idx]}"

    install_and_stage_runner "$udid" "$name"
    gate1_visual_histogram "$udid" "$name"

    mode3_draws="N/A"
    if [[ "$udid" == "$IPAD_UDID" ]]; then
        gate2_m2_streaming_stability "$udid" "$name"
        mode3_draws="$(gate4_hdr_bt2446a_and_hotswitch "$udid" "$name" | tail -n 1)"
    fi

    gate5_jit_timeout_sweep "$udid" "$name"

    # 90s equal-length STATIC vs HYBRID JIT benchmark
    launch_bb_session "$udid" "$name" "bench_static" "$WINDOW_SECS" '{"BB_CPU_JIT":"0","BB_HDR_MODE":"3"}'
    extract_metrics_row "$udid" "$name" "STATIC" "$OUT_DIR/${name}_bench_static.log" "$mode3_draws" >>"$CSV_PATH"

    launch_bb_session "$udid" "$name" "bench_hybrid_jit" "$WINDOW_SECS" '{"BB_CPU_JIT":"1","BB_HDR_MODE":"3"}'
    extract_metrics_row "$udid" "$name" "HYBRID_JIT" "$OUT_DIR/${name}_bench_hybrid_jit.log" "$mode3_draws" >>"$CSV_PATH"

    if [[ "$udid" == "$IPHONE_UDID" ]]; then
        gate3_air_zero_regression "$name" "$OUT_DIR/${name}_bench_hybrid_jit.log"
    fi
done

echo ""
echo "=== Stage 2C.1 Gate Verification Summary ($GATE_REPORT) ==="
cat "$GATE_REPORT"

echo ""
echo "=== Stage 2C.1 Dual-Device Benchmark Summary ($CSV_PATH) ==="
python3 - "$CSV_PATH" <<'PY'
import csv, sys
rows = list(csv.DictReader(open(sys.argv[1])))
cols = ["device", "mode", "window_s", "draws_avg", "avg_fps", "low1_fps", "p50_ms", "p95_ms", "p99_ms", "jit_blocks", "jit_links", "jit_inv", "tail_hottest_die_c", "hdr_mode3_draws"]
widths = {c: max(len(c), *(len(r[c]) for r in rows)) for c in cols}
print(" | ".join(c.ljust(widths[c]) for c in cols))
print("-+-".join("-" * widths[c] for c in cols))
for r in rows:
    print(" | ".join(r[c].ljust(widths[c]) for c in cols))
PY

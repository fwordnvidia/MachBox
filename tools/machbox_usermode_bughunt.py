#!/usr/bin/env python3
"""Host orchestrator for Stage 3 zero-shortcut deep user-mode UI bug hunting (Journeys A-F)."""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import launch_with_usb_jit as usb_jit

DEFAULT_UDID = "00008150-000A3C960178401C"
DEFAULT_BUNDLE_ID = "com.kurosaki.macprobe.hkb7798c37"
SHOT_DIR = Path("/tmp/machbox_r2_shots")
REPORT_PATH = Path("/tmp/machbox_r2_bughunt_deep_report.json")
JOURNEYS = [
    ("journey_a", 20),
    ("journey_b", 22),
    ("journey_c", 18),
    ("journey_d", 18),
    ("journey_e", 35),
    ("journey_f", 90),
]


def device_online(udid: str) -> bool:
    r = subprocess.run(
        ["xcrun", "devicectl", "list", "devices", "--json-output", "-", "--timeout", "15"],
        capture_output=True, text=True, timeout=25,
    )
    if r.returncode != 0:
        return False
    data = json.loads(r.stdout)
    for dev in (data.get("result") or {}).get("devices") or []:
        hw = dev.get("hardwareProperties") or {}
        if hw.get("udid") == udid:
            cp = dev.get("connectionProperties") or {}
            return cp.get("tunnelState") in ("connected", "available") or cp.get("transportType") == "wired"
    return False


def pull_json_with_nonce(udid: str, bundle_id: str, scenario: str, nonce: str, wait_sec: int) -> dict:
    dst = SHOT_DIR / f"umaudit_{bundle_id}_{scenario}.json"
    deadline = time.time() + max(10, wait_sec)
    while time.time() < deadline:
        cp = subprocess.run(
            [
                "xcrun", "devicectl", "device", "copy", "from",
                "--device", udid, "--timeout", "15",
                "--domain-type", "appDataContainer", "--domain-identifier", bundle_id,
                "--source", f"Documents/umaudit_{scenario}.json",
                "--destination", str(dst),
            ],
            capture_output=True, text=True, timeout=25,
        )
        if cp.returncode == 0 and dst.is_file():
            try:
                res = json.loads(dst.read_text(encoding="utf-8"))
                if res.get("run_id") == nonce:
                    return res
            except ValueError:
                pass
        time.sleep(1.5)
    return {"scenario": scenario, "run_id": nonce, "ok": False, "bugs": [{"type": "TIMEOUT", "detail": "report JSON not produced"}]}


def run_standard_journey(udid: str, bundle_id: str, scenario: str, wait_sec: int, allow_revoked: bool) -> dict:
    nonce = f"{scenario}_{int(time.time() * 1000)}"
    env = {"MC_USERMODE_AUDIT_SCENARIO": scenario, "MC_USERMODE_AUDIT_NONCE": nonce}
    if allow_revoked:
        env["MC_USERMODE_ALLOW_REVOKED_STEAM"] = "1"
    launch = subprocess.run(
        [
            "xcrun", "devicectl", "device", "process", "launch",
            "--device", udid, "--terminate-existing",
            "--environment-variables", json.dumps(env),
            bundle_id, "--timeout", "30",
        ],
        capture_output=True, text=True, timeout=45,
    )
    if launch.returncode != 0:
        return {"scenario": scenario, "ok": False, "bugs": [{"type": "LAUNCH_FAIL", "detail": launch.stderr.strip()}]}

    # Capture mid-journey screenshot (for B capture while keyboard is up!)
    shot_delay = 3.2 if scenario == "journey_b" else max(2.2, min(3.8, wait_sec * 0.22))
    time.sleep(shot_delay)
    SHOT_DIR.mkdir(parents=True, exist_ok=True)
    shot = SHOT_DIR / f"{scenario}.png"
    subprocess.run(
        ["xcrun", "devicectl", "device", "capture", "screenshot", "--device", udid, "--destination", str(shot)],
        capture_output=True, timeout=30,
    )
    res = pull_json_with_nonce(udid, bundle_id, scenario, nonce, wait_sec)
    res["screenshot"] = str(shot) if shot.is_file() else ""
    return res


def run_journey_e(udid: str, bundle_id: str) -> dict:
    """Real BOOT_MODE_X86 + TXM USB-LLDB JIT + denuvo_compat_probe.exe --hold-window 24 + 4-tab HUD audit."""
    nonce = f"journey_e_{int(time.time() * 1000)}"
    ticket = {
        "schema_version": 1,
        "ticket_id": nonce,
        "game_id": "DenuvoProbe",
        "game_title": "DenuvoProbe",
        "mode": "x86_madeira",
        "entry_path": "Documents/Games/DenuvoProbe/denuvo_compat_probe.exe",
        "working_dir": "Documents/Games/DenuvoProbe",
        "requires_jit": True,
        "bypass_mem_guard": True,
        "touch_mouse_mode": 0,
        "created_at_unix": int(time.time()),
    }
    with tempfile.NamedTemporaryFile(mode="w", suffix=".json", delete=False) as tf:
        json.dump(ticket, tf)
        tpath = tf.name
    try:
        subprocess.run(
            [
                "xcrun", "devicectl", "device", "copy", "to",
                "--device", udid, "--timeout", "20",
                "--domain-type", "appDataContainer", "--domain-identifier", bundle_id,
                "--source", tpath,
                "--destination", "Library/Caches/.boot_ticket.json",
            ],
            check=True, capture_output=True, text=True, timeout=30,
        )
    finally:
        if os.path.exists(tpath):
            os.unlink(tpath)

    env = {
        "MC_USERMODE_AUDIT_SCENARIO": "journey_e",
        "MC_USERMODE_AUDIT_NONCE": nonce,
        "MACHBOX_DENUVO_COMPAT": "1",
        "MACHBOX_PROBE_HOLD_SECS": "24",
        "FEX_SMCCHECKS": "mtrack",
        "MADEIRA_FPS_LIMIT": "30",
        "MADEIRA_JIT_POOL_MB": "64",
    }
    jit_res = usb_jit.activate_with_usb_jit(udid, bundle_id, mode="cold-boot", env=env, lldb_timeout=60)
    if not jit_res.get("ok"):
        return {"scenario": "journey_e", "ok": False, "bugs": [{"type": "USB_JIT_FAIL", "detail": jit_res.get("error", "")}], "jit": jit_res}

    SHOT_DIR.mkdir(parents=True, exist_ok=True)
    shot = SHOT_DIR / "journey_e_hud_drawer.png"
    flag_tmp = Path("/tmp/umaudit_journey_e_open.flag")
    deadline = time.monotonic() + 18.0
    while time.monotonic() < deadline:
        if flag_tmp.exists():
            flag_tmp.unlink()
        p = subprocess.run(
            [
                "xcrun", "devicectl", "device", "copy", "from",
                "--device", udid, "--timeout", "10",
                "--domain-type", "appDataContainer", "--domain-identifier", bundle_id,
                "--source", "Documents/umaudit_journey_e_open.flag",
                "--destination", str(flag_tmp),
            ],
            capture_output=True, timeout=15,
        )
        if p.returncode == 0 and flag_tmp.exists():
            flag_tmp.unlink()
            break
        time.sleep(0.8)
    subprocess.run(
        ["xcrun", "devicectl", "device", "capture", "screenshot", "--device", udid, "--destination", str(shot)],
        capture_output=True, timeout=30,
    )
    res = pull_json_with_nonce(udid, bundle_id, "journey_e", nonce, 25)
    res["screenshot"] = str(shot) if shot.is_file() else ""
    res["jit_elapsed_ms"] = jit_res.get("elapsed_ms")
    return res


def bb_confirm_button_for_title(title_id: str) -> str:
    """Return PS4 confirm button mask: Asia CUSA03023 uses Circle (0x2000); US/EU CUSA03173 uses Cross (0x4000)."""
    tid = (title_id or "").strip().upper()
    if tid in ("CUSA03023", "CUSA03014", "CUSA01363"):
        return "0x2000"
    return "0x4000"


def run_journey_f(udid: str, bundle_id: str, title_id: str = "CUSA03023") -> dict:
    """Real Bloodborne same-PID BOOT_MODE_BB launch -> Central Yharnam 3D >= 45s @ 30 FPS (pure_static)."""
    SHOT_DIR.mkdir(parents=True, exist_ok=True)
    log_path = Path("/tmp/machbox_r2_journey_f_bb.log")
    confirm_mask = bb_confirm_button_for_title(title_id)
    env = {
        "MC_AUTO_LAUNCH": "Bloodborne",
        "MC_AUTO_LAUNCH_DELAY": "1.0",
        "MC_AUTO_CONFIRM_PAD": "1",
        "MC_AUTO_CONFIRM_BUTTONS": confirm_mask,
        "MC_AUTO_CONFIRM_DELAYS": "10,16,22,26,30,34",
        "MC_AUTO_CONFIRM_HOLD_MS": "260",
        "MC_AUTO_ROTATE_START": "38",
        "MC_AUTO_ROTATE_SECS": "55",
        "MC_AUTO_ROTATE_RX": "10000",
        "BB_FRAME_STATS": "1",
        "BB_JIT": "0",
        "BB_CPU_JIT": "0",
    }
    cmd = [
        "xcrun", "devicectl", "device", "process", "launch",
        "--device", udid, "--terminate-existing", "--console",
        "--environment-variables", json.dumps(env),
        bundle_id, "--timeout", "150",
    ]
    t0 = time.monotonic()
    with log_path.open("w", encoding="utf-8", errors="ignore") as lf:
        proc = subprocess.Popen(cmd, stdout=lf, stderr=subprocess.STDOUT)
        shot_mid = SHOT_DIR / "journey_f_bb_30fps_3d.png"
        shot_late = SHOT_DIR / "journey_f_bb_30fps_3d_late.png"
        time.sleep(55)
        subprocess.run(
            ["xcrun", "devicectl", "device", "capture", "screenshot", "--device", udid, "--destination", str(shot_mid)],
            capture_output=True, timeout=30,
        )
        time.sleep(35)
        subprocess.run(
            ["xcrun", "devicectl", "device", "capture", "screenshot", "--device", udid, "--destination", str(shot_late)],
            capture_output=True, timeout=30,
        )
        time.sleep(6)
        proc.terminate()
        try:
            proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            proc.kill()

    elapsed_s = round(time.monotonic() - t0, 1)
    log_txt = log_path.read_text(encoding="utf-8", errors="ignore")
    same_pid = "same-PID direct launch" in log_txt
    m_start = re.search(r"start_game_returned=([0-9.]+)ms", log_txt)
    start_ms = float(m_start.group(1)) if m_start else None
    recomp_ok = "181570 of 181635" in log_txt and "0 rewritten live" in log_txt
    wc_lazy = "[BB_WC_POOL] lazy=1" in log_txt
    archive_ok = ("[BB_METAL_ARCHIVE]" in log_txt) or ("Metal binary archive:" in log_txt) or ("MTLBinaryArchive" in log_txt)
    frame_stat_lines = [ln.strip() for ln in log_txt.splitlines() if "Frame stats:" in ln]
    frame_pace_lines = [ln.strip() for ln in log_txt.splitlines() if "Frame pacing:" in ln]
    fi_telem_lines = [ln.strip() for ln in log_txt.splitlines() if "FI telemetry:" in ln]
    fps_samples = [float(x) for x in re.findall(r"Frame stats:\s*([0-9]+(?:\.[0-9]+)?)\s*FPS", log_txt)]
    if not fps_samples:
        fps_samples = [float(x) for x in re.findall(r"(?:present_fps|fps)[=:\s]+([0-9]+(?:\.[0-9]+)?)", log_txt)]
    us_draw_samples = [float(x) for x in re.findall(r"GPU thread\s*([0-9]+(?:\.[0-9]+)?)\s*us/draw", log_txt)]
    median_samples = [float(x) for x in re.findall(r"Frame pacing:\s*median\s*([0-9]+(?:\.[0-9]+)?)\s*ms", log_txt)]
    stddev_samples = [float(x) for x in re.findall(r"stddev\s*([0-9]+(?:\.[0-9]+)?)\s*ms", log_txt)]
    bugs = []
    if not same_pid:
        bugs.append({"type": "BB_NOT_SAME_PID"})
    if start_ms is not None and start_ms >= 150.0:
        bugs.append({"type": "BB_SLOW_START", "start_game_returned_ms": start_ms})
    if not recomp_ok:
        bugs.append({"type": "BB_RECOMP_CHECK_MISSING"})
    return {
        "scenario": "journey_f",
        "ok": len(bugs) == 0,
        "bugs": bugs,
        "elapsed_s": elapsed_s,
        "same_pid_direct_launch": same_pid,
        "start_game_returned_ms": start_ms,
        "recomp_181570_0_live": recomp_ok,
        "wc_pool_lazy_1": wc_lazy,
        "mtl_binary_archive_seen": archive_ok,
        "fps_sample_count": len(fps_samples),
        "fps_avg": round(sum(fps_samples) / len(fps_samples), 2) if fps_samples else None,
        "us_per_draw_avg": round(sum(us_draw_samples) / len(us_draw_samples), 2) if us_draw_samples else None,
        "median_ms_avg": round(sum(median_samples) / len(median_samples), 2) if median_samples else None,
        "stddev_ms_avg": round(sum(stddev_samples) / len(stddev_samples), 2) if stddev_samples else None,
        "frame_stats_windows": len(frame_stat_lines),
        "frame_pacing_windows": len(frame_pace_lines),
        "fi_telemetry_windows": len(fi_telem_lines),
        "log_path": str(log_path),
        "screenshot": str(shot_mid) if shot_mid.is_file() else "",
        "screenshot_late": str(shot_late) if shot_late.is_file() else "",
    }


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--udid", default=DEFAULT_UDID)
    ap.add_argument("--bundle-id", default=DEFAULT_BUNDLE_ID)
    ap.add_argument("--journeys", nargs="*", default=None)
    ap.add_argument("--allow-revoked-steam", action="store_true")
    args = ap.parse_args()

    if not device_online(args.udid):
        print(f"SKIP: device {args.udid} offline")
        return 0

    selected = [j for j in JOURNEYS if not args.journeys or j[0] in args.journeys]
    results = []
    for scenario, wait_sec in selected:
        print(f"[bughunt] running {scenario} on {args.bundle_id}...", flush=True)
        if scenario == "journey_e":
            res = run_journey_e(args.udid, args.bundle_id)
        elif scenario == "journey_f":
            res = run_journey_f(args.udid, args.bundle_id)
        else:
            res = run_standard_journey(args.udid, args.bundle_id, scenario, wait_sec, args.allow_revoked_steam)
        results.append(res)
        print(f"[bughunt] {scenario}: ok={res.get('ok')} bugs={len(res.get('bugs') or [])}", flush=True)

    # Return device to clean standby launcher home
    subprocess.run(
        ["xcrun", "devicectl", "device", "process", "launch", "--device", args.udid, "--terminate-existing", args.bundle_id, "--timeout", "20"],
        capture_output=True, timeout=30,
    )

    total_bugs = sum(len(r.get("bugs") or []) for r in results)
    summary = {
        "udid": args.udid,
        "bundle_id": args.bundle_id,
        "ok": total_bugs == 0,
        "total_bugs": total_bugs,
        "journeys": results,
    }
    REPORT_PATH.write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f"[bughunt] DONE total_bugs={total_bugs} report={REPORT_PATH}")
    return 0 if total_bugs == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())

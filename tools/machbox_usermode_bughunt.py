#!/usr/bin/env python3
"""Host orchestrator for Stage 1 pure user-mode UI bug hunting across Journeys A-F."""
from __future__ import annotations

import argparse
import json
import subprocess
import time
from pathlib import Path

DEFAULT_UDID = "00008150-000A3C960178401C"
DEFAULT_BUNDLE_ID = "com.kurosaki.macprobe.hkb7798c37"
SHOT_DIR = Path("/tmp/machbox_ov24_shots")
REPORT_PATH = Path("/tmp/machbox_ov24_bughunt_report.json")
JOURNEYS = [
    ("journey_a", 16),
    ("journey_b", 14),
    ("journey_c", 10),
    ("journey_d", 10),
    ("journey_e", 10),
    ("journey_f", 8),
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


def run_journey(udid: str, bundle_id: str, scenario: str, wait_sec: int, allow_revoked: bool) -> dict:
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

    # Capture mid-journey screenshot before closing modal when applicable
    time.sleep(max(2.0, min(4.5, wait_sec * 0.35)))
    SHOT_DIR.mkdir(parents=True, exist_ok=True)
    shot = SHOT_DIR / f"{bundle_id}_{scenario}.png"
    subprocess.run(
        ["xcrun", "devicectl", "device", "capture", "screenshot", "--device", udid, "--destination", str(shot)],
        capture_output=True, timeout=30,
    )

    dst = SHOT_DIR / f"umaudit_{bundle_id}_{scenario}.json"
    deadline = time.time() + max(8, wait_sec)
    while time.time() < deadline:
        cp = subprocess.run(
            [
                "xcrun", "devicectl", "device", "copy", "from",
                "--device", udid, "--timeout", "20",
                "--domain-type", "appDataContainer", "--domain-identifier", bundle_id,
                "--source", f"Documents/umaudit_{scenario}.json",
                "--destination", str(dst),
            ],
            capture_output=True, text=True, timeout=30,
        )
        if cp.returncode == 0 and dst.is_file():
            try:
                res = json.loads(dst.read_text(encoding="utf-8"))
                if res.get("run_id") == nonce:
                    res["screenshot"] = str(shot) if shot.is_file() else ""
                    return res
            except ValueError:
                pass
        time.sleep(2.0)
    return {"scenario": scenario, "ok": False, "bugs": [{"type": "TIMEOUT", "detail": "report JSON not produced"}]}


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
        res = run_journey(args.udid, args.bundle_id, scenario, wait_sec, args.allow_revoked_steam)
        results.append(res)
        print(f"[bughunt] {scenario}: ok={res.get('ok')} bugs={len(res.get('bugs') or [])} dealloc={res.get('dealloc_checks')}", flush=True)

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

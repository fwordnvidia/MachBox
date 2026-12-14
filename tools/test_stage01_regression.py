#!/usr/bin/env python3
"""Unit tests for Stage 01 regression parser, redaction, and device bugfix contracts."""
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
import device_stage01_regression as reg  # noqa: E402


class Stage01RegressionTests(unittest.TestCase):
    def test_cli_help_exits_zero(self):
        r = subprocess.run(
            [sys.executable, os.path.join(HERE, "device_stage01_regression.py"), "--help"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, msg=r.stderr)
        self.assertIn("stage01_regression_report.md", r.stdout)

    def test_honest_pending_and_skipped_when_peripherals_missing(self):
        sample_log = "\n".join([
            "SHIM ENHANCE: mode=spatial2x fg=off hdr=off(g=0,edr=1.00) render=1368x720 target=2736x1260@120Hz in_fps=60.0 out_fps=80.0(p95=12.50ms) gpu_ema=4.20ms fps_cap=80 p95_ms=12.50 jitter_ms=0.18 thermal=0",
            "SHIM STATS fps=80 fps_cap=80 p95_ms=12.50 jitter_ms=0.18 cpu=115 mem=980 avail=3100 threads=32 controllers=0 loops=1 thermal=0 thermal_name=Nominal",
            "SHIM STATS fps=80 fps_cap=80 p95_ms=12.51 jitter_ms=0.19 cpu=118 mem=985 avail=3095 threads=32 controllers=0 loops=1 thermal=0 thermal_name=Nominal",
            "SHIM STATS fps=80 fps_cap=80 p95_ms=12.49 jitter_ms=0.17 cpu=112 mem=984 avail=3096 threads=32 controllers=0 loops=1 thermal=0 thermal_name=Nominal",
        ])
        results = {item["id"]: item for item in reg.analyze_logs(sample_log)}
        self.assertEqual(results[1]["status"], reg.STATUS_PASS)
        self.assertEqual(results[2]["status"], reg.STATUS_PENDING)
        self.assertEqual(results[3]["status"], reg.STATUS_SKIPPED_HW)
        self.assertEqual(results[4]["status"], reg.STATUS_SKIPPED_HW)
        self.assertEqual(results[5]["status"], reg.STATUS_PASS)
        self.assertEqual(results[6]["status"], reg.STATUS_PASS)

    def test_full_pass_and_sensitive_id_redaction(self):
        fake_udid = "00008150-0011223344556677"
        fake_uuid = "12345678-ABCD-4321-9999-AABBCCDDEEFF"
        fake_mac = "AA:BB:CC:11:22:33"
        sample_log = "\n".join([
            f"Device {fake_udid} core={fake_uuid} bt={fake_mac}",
            "SHIM ENHANCE: mode=spatial2x fg=2x hdr=off(g=0,edr=1.00) render=1368x720 target=2736x1260@120Hz in_fps=60.0 out_fps=60.0(p95=16.67ms) gpu_ema=5.10ms fps_cap=60 p95_ms=16.67 jitter_ms=0.21 thermal=0",
            "SHIM PERF: suggesting FPS cap upgrade 60 -> 80",
            "SHIM ENHANCE: mode=spatial2x fg=off hdr=off(g=0,edr=1.00) render=1368x720 target=2736x1260@120Hz in_fps=80.0 out_fps=80.0(p95=12.50ms) gpu_ema=5.40ms fps_cap=80 p95_ms=12.50 jitter_ms=0.20 thermal=0",
            "SHIM BG: entering background (AppKit.DidEnterBackground) — blocking new GPU submissions",
            "SHIM BG: leaving background (AppKit.WillEnterForeground) — resuming GPU submissions",
            "SHIM AUDIO route=headphones(AirPods Pro) game_ch=6 true_multi=1 action=spatial_bed_5_1 hw_out=2 sr=48000 buf=10.0ms hrtf=1 active_mask=0x3F dbfs=[FL:-24.0 FR:-24.0 C:-24.0 LFE:-24.0 SL:-24.0 SR:-24.0 RL:-96.0 RR:-96.0]",
            "SHIM AUDIO route=headphones(AirPods Pro) game_ch=8 true_multi=1 action=spatial_bed_7_1 hw_out=2 sr=48000 buf=10.0ms hrtf=1 active_mask=0xFF dbfs=[FL:-24.0 FR:-24.0 C:-24.0 LFE:-24.0 SL:-24.0 SR:-24.0 RL:-24.0 RR:-24.0]",
            "[NS2] bond host configured",
            "[NS2] Joy-Con 2 (L+R) remembered peripheral ready",
            "SHIM STATS fps=80 fps_cap=80 p95_ms=12.50 jitter_ms=0.19 cpu=120 mem=1120 avail=2800 threads=36 controllers=1 loops=1 thermal=0 thermal_name=Nominal",
            "SHIM STATS fps=80 fps_cap=80 p95_ms=12.52 jitter_ms=0.20 cpu=121 mem=1122 avail=2798 threads=36 controllers=1 loops=1 thermal=1 thermal_name=Fair",
            "SHIM STATS fps=80 fps_cap=80 p95_ms=12.48 jitter_ms=0.18 cpu=119 mem=1121 avail=2799 threads=36 controllers=1 loops=1 thermal=1 thermal_name=Fair",
        ])
        with tempfile.TemporaryDirectory() as tmp:
            log_path = os.path.join(tmp, f"run_{fake_udid}.console.log")
            out_path = os.path.join(tmp, "report.md")
            with open(log_path, "w", encoding="utf-8") as f:
                f.write(sample_log)
            rc = reg.main(["--log", log_path, "--out", out_path, "--note", f"tested on {fake_mac}"])
            self.assertEqual(rc, 0)
            with open(out_path, "r", encoding="utf-8") as f:
                md = f.read()
            self.assertNotIn(fake_udid, md)
            self.assertNotIn(fake_uuid, md)
            self.assertNotIn(fake_mac, md)
            self.assertEqual(md.count("`PASS`"), 6 + 1)  # 6 table rows + 1 legend line

    def test_bugfix_contracts_bg_ns2_and_msaa(self):
        with open(os.path.join(ROOT, "shim", "overrides", "AppKit_BackgroundGate.m"), encoding="utf-8") as f:
            bg_src = f.read()
        with open(os.path.join(ROOT, "shim", "ns2ble", "NS2Transport.m"), encoding="utf-8") as f:
            ns2_src = f.read()
        with open(os.path.join(ROOT, "shim", "overrides", "AppKit_NS2Controller.m"), encoding="utf-8") as f:
            ns2_ctrl_src = f.read()
        with open(os.path.join(ROOT, "shim", "overrides", "AppKit_RuntimeHooks.m"), encoding="utf-8") as f:
            rt_src = f.read()
        with open(os.path.join(ROOT, "shim", "overrides", "AppKit_PSOCache.m"), encoding="utf-8") as f:
            pso_src = f.read()

        # Bug #1: non-deadlocking background gate & async completion drain
        self.assertIn("ShimDropCBInBackground", bg_src)
        self.assertIn("ShimBgGateSetAppKitManaged", bg_src)
        self.assertNotIn("pthread_cond_wait(&gBgCond", bg_src)

        # Bug #2: Joy-Con 2 connectRememberedPeripherals returns `any` & bond seed resolution
        self.assertIn("return any;", ns2_src)
        self.assertIn(".mc_ns2_bond_host", ns2_ctrl_src)

        # Bug #4: MSAA sampleCount clamping & Memoryless->Private promotion on iOS
        self.assertIn("ShimClampSampleCount", rt_src)
        self.assertIn("setRasterSampleCount:", rt_src)
        self.assertIn("ShimSanitizeRenderPSODesc", pso_src)


if __name__ == "__main__":
    unittest.main()

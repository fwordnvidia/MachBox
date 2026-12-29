#!/usr/bin/env python3
"""v0.8.1 tests: DXMT rolling readback & winemetal async FI pacer patches + C++/TSan suites."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class TestV081X86FiPacer(unittest.TestCase):
    def test_patches_present_and_keep_safe_defaults(self) -> None:
        rb = (ROOT / "patches" / "madeira_dxmt_async_readback.patch").read_text(encoding="utf-8")
        for tok in ("DXMT_ASYNC_READBACK_ROLLING", "harvestCompletedReadbackSnapshots", "kShadowSlotCount = 3u", "RollingReadbackCompletionTarget"):
            self.assertIn(tok, rb)
        self.assertNotIn("shadow_readback_.resize", rb)

        fi = (ROOT / "patches" / "madeira_x86_fi_async_pacer.patch").read_text(encoding="utf-8")
        for tok in (
            "MADEIRA_FI_ASYNC_PACER",
            "MCFiOffscreenDrawable",
            "CADisplayLink",
            "madeira_metal_gate_is_inactive",
            "[fi-pacer]",
            "MADEIRA_FRAMEGEN_FASTFLOW",
            "fg_flow_fast",
            "fg_luma_fast",
            "fg_motion_fast",
        ):
            self.assertIn(tok, fi)

        pso = (ROOT / "patches" / "madeira_dxmt_pso_archive.patch").read_text(encoding="utf-8")
        for tok in (
            "DXMT_METAL_BINARY_ARCHIVE",
            "dxmt_pso_cache",
            "[dxmt-pso]",
            "dxmt_pso_archive_auto_name",
            "madeira_arch_flush_atexit",
        ):
            self.assertIn(tok, pso)

        prof = json.loads((ROOT / "resources" / "x86_compat_profiles.json").read_text(encoding="utf-8"))
        self.assertEqual(prof["app_overrides"]["1687950"]["env"]["MADEIRA_FRAMEGEN"], "0")

    def test_cpp_and_tsan_state_machine_suites(self) -> None:
        tests = [
            (ROOT / "tools" / "tests_cpp" / "test_dxmt_rolling_readback_tsan.cpp", "DXMT_ROLLING_READBACK_TSAN_PASSED"),
            (ROOT / "tools" / "tests_cpp" / "test_fi_async_pacer_tsan.cpp", "FI_ASYNC_PACER_TSAN_PASSED"),
        ]
        with tempfile.TemporaryDirectory(prefix="v081_tsan_") as td:
            for src, marker in tests:
                self.assertTrue(src.is_file(), f"missing {src}")
                for label, flags in (("O2", ["-O2"]), ("TSan", ["-O1", "-g", "-fsanitize=thread"])):
                    bin_path = Path(td) / f"{src.stem}_{label}"
                    comp = subprocess.run(
                        ["clang++", "-std=c++20", "-pthread", *flags, str(src), "-o", str(bin_path)],
                        capture_output=True, text=True, timeout=60,
                    )
                    self.assertEqual(comp.returncode, 0, f"{src.name} ({label}) compile failed:\n{comp.stderr}")
                    run = subprocess.run([str(bin_path)], capture_output=True, text=True, timeout=60)
                    self.assertEqual(run.returncode, 0, f"{src.name} ({label}) failed:\n{run.stdout}\n{run.stderr}")
                    self.assertIn(marker, run.stdout)

    def test_host_apple_gpu_fastflow_and_pso_archive(self) -> None:
        src = ROOT / "tools" / "tests_cpp" / "test_fi_fastflow_and_pso_archive.cpp"
        self.assertTrue(src.is_file(), f"missing {src}")
        with tempfile.TemporaryDirectory(prefix="v081_gpu_") as td:
            bin_path = Path(td) / "test_fi_fastflow_and_pso_archive"
            comp = subprocess.run(
                [
                    "clang++", "-ObjC++", "-O2",
                    "-framework", "Metal", "-framework", "Foundation",
                    str(src), "-o", str(bin_path),
                ],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(comp.returncode, 0, f"GPU test compile failed:\n{comp.stderr}")
            run = subprocess.run([str(bin_path)], capture_output=True, text=True, timeout=60)
            if run.returncode == 77 and "SKIP_NO_METAL_DEVICE" in run.stdout:
                self.skipTest("no Metal GPU available on headless runner")
            self.assertEqual(run.returncode, 0, f"GPU test failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("FI_FASTFLOW_AND_PSO_ARCHIVE_PASSED", run.stdout)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Host C + Python unit tests for DevicePerfProfile.h (iPhone/iPad SoC tiers & runtime FPS advisor)."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
SHIM_OVERRIDES = os.path.join(ROOT, "shim", "overrides")

C_TEST = r"""
#include <assert.h>
#include <string.h>
#include "DevicePerfProfile.h"

int main(void) {
    // 1. iPhone Air (iPhone18,4) lookup & sustained factor
    ShimDevicePerfProfile air = shim_lookup_device_perf("iPhone18,4", 120.0);
    assert(strcmp(air.socName, "A19 Pro (5c)") == 0);
    assert(air.sustainedFactor < 0.85);
    assert(air.hasProMotion == 1);

    // 2. iPad Pro M4 (iPad16,3) & iPhone 17 Pro (iPhone18,1)
    ShimDevicePerfProfile m4 = shim_lookup_device_perf("iPad16,3", 120.0);
    assert(strcmp(m4.socName, "Apple M4") == 0);
    assert(m4.gpuScore >= 85 && m4.sustainedFactor >= 0.99);

    ShimDevicePerfProfile p17 = shim_lookup_device_perf("iPhone18,1", 120.0);
    assert(strcmp(p17.socName, "A19 Pro") == 0);
    assert(p17.sustainedFactor >= 0.94);

    // 3. Default initial FPS cap: almost everything starts at 60 FPS
    assert(shim_recommend_initial_fps_cap(&air, 120.0, 0) == 60);
    assert(shim_recommend_initial_fps_cap(&air, 120.0, 15) == 60);
    assert(shim_recommend_initial_fps_cap(&air, 120.0, 35) == 60);
    assert(shim_recommend_initial_fps_cap(&p17, 120.0, 35) == 60);
    // Ultra-light game on desktop-class M4 iPad Pro can start at 120 FPS
    assert(shim_recommend_initial_fps_cap(&m4, 120.0, 15) == 120);
    // 60Hz phone + ultra heavy game -> 30 FPS
    ShimDevicePerfProfile ip12 = shim_lookup_device_perf("iPhone13,2", 60.0);
    assert(shim_recommend_initial_fps_cap(&ip12, 60.0, 78) == 30);
    assert(shim_recommend_initial_fps_cap(&ip12, 60.0, 35) == 60);

    // 4. Runtime FPS upgrade evaluation
    int pri = 0, sec = 0;

    // iPhone Air running light game (GPU 4.5ms, FPS 60.0, nominal thermal): suggests 80 first, 120 second
    int okAir = shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 15, 60.0, 4.5, 16.8, 180.0, 0, 0, &pri, &sec);
    assert(okAir == 1 && pri == 80 && sec == 120);

    // iPad Pro M4 running light game: suggests 120 first, 80 second
    int okM4 = shim_evaluate_runtime_fps_upgrade(&m4, 120.0, 60, 15, 60.0, 4.5, 16.8, 150.0, 0, 0, &pri, &sec);
    assert(okM4 == 1 && pri == 120 && sec == 80);

    // Moderate-light load (GPU 8.2ms): suggests 80 only (sec == 0)
    int okMod = shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 35, 59.8, 8.2, 17.0, 210.0, 0, 0, &pri, &sec);
    assert(okMod == 1 && pri == 80 && sec == 0);

    // Heavy load (GPU 13.5ms): must NOT suggest upgrade
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 58, 59.5, 13.5, 17.2, 260.0, 0, 0, &pri, &sec) == 0);

    // Non-nominal thermal or Low Power Mode: must NOT suggest upgrade
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 15, 60.0, 4.0, 16.7, 150.0, 1, 0, &pri, &sec) == 0);
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 15, 60.0, 4.0, 16.7, 150.0, 0, 1, &pri, &sec) == 0);

    // CPU fallback when GPU timing unavailable (gpuMs == 0)
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 0, 60.0, 0.0, 16.7, 160.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 80 && sec == 120);

    // 80 -> 120 promotion when GPU <= 5.5ms (low demand <= 35)
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 80, 0, 79.8, 4.8, 12.6, 180.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 120 && sec == 0);

    // 5. Stage 01 DVFS-adjusted GPU limit & iPhone18,4 / iPad16,5 thermal & demand boundaries
    ShimDevicePerfProfile m4_13 = shim_lookup_device_perf("iPad16,5", 120.0);
    assert(strcmp(m4_13.socName, "Apple M4") == 0 && m4_13.sustainedFactor >= 0.99);

    // iPhone18,4 (sustainedFactor=0.80 <= 0.85) scales 9.6ms * 1.12 -> capped at 12.5 * 0.82 = 10.25ms
    double airLim80 = shim_compute_dvfs_adjusted_gpu_limit(&air, 9.6, 16.8, 12.5);
    assert(airLim80 > 10.24 && airLim80 <= 10.25 + 1e-6);
    // iPad16,5 (sustainedFactor=1.00 > 0.85) keeps unscaled 9.6ms limit
    double m4Lim80 = shim_compute_dvfs_adjusted_gpu_limit(&m4_13, 9.6, 16.8, 12.5);
    assert(m4Lim80 > 9.59 && m4Lim80 < 9.61);

    // Under DVFS downclocked GPU reading (10.1ms > 9.6ms, <= 10.25ms), iPhone18,4 still qualifies for 80 FPS
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 20, 59.5, 10.1, 16.9, 210.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 80 && sec == 0);
    // Same 10.1ms on desktop-sustained iPad16,5 (> 9.6ms) is true GPU load, not thin-chassis DVFS idle slack
    assert(shim_evaluate_runtime_fps_upgrade(&m4_13, 120.0, 60, 20, 59.5, 10.1, 16.9, 210.0, 0, 0, &pri, &sec) == 0);

    // Demand boundaries (steamDemandScore = 20 / 45 / 70) on thin-chassis iPhone18,4 vs iPad16,5
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 20, 60.0, 4.5, 16.8, 170.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 80 && sec == 120);
    // steamDemandScore = 45 (> 35) and 70 (> 35) on iPhone18,4 must suppress 120 secondary cap (recommend 80 only)
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 45, 60.0, 4.5, 16.8, 170.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 80 && sec == 0);
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 70, 60.0, 4.5, 16.8, 170.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 80 && sec == 0);
    // Also suppress 80 -> 120 promotion on iPhone18,4 when steamDemandScore > 35
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 80, 45, 79.9, 4.5, 12.6, 170.0, 0, 0, &pri, &sec) == 0);
    // iPad16,5 (sustainedFactor=1.00) recommends 120 primary at demand=45, and 80 primary + 120 secondary at demand=70
    assert(shim_evaluate_runtime_fps_upgrade(&m4_13, 120.0, 60, 45, 60.0, 4.5, 16.8, 170.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 120 && sec == 80);
    assert(shim_evaluate_runtime_fps_upgrade(&m4_13, 120.0, 60, 70, 60.0, 4.5, 16.8, 170.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 80 && sec == 120);

    // Thermal state = 1 (Fair) / 2 (Serious) & FPS shortfall downgrade/suppression predicate
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 60, 20, 60.0, 4.5, 16.8, 170.0, 1, 0, &pri, &sec) == 0);
    assert(shim_evaluate_runtime_fps_upgrade(&m4_13, 120.0, 60, 20, 60.0, 4.5, 16.8, 170.0, 2, 0, &pri, &sec) == 0);
    assert(shim_should_downgrade_or_suppress_boost(79.5, 80, 12.6, 0) == 0);
    assert(shim_should_downgrade_or_suppress_boost(75.0, 80, 13.4, 1) == 0); // Fair thermal + within 8 FPS margin
    assert(shim_should_downgrade_or_suppress_boost(79.5, 80, 12.6, 2) == 1); // thermalState >= 2 triggers downgrade
    assert(shim_should_downgrade_or_suppress_boost(71.5, 80, 14.5, 1) == 1); // renderFps < targetCap - 8 triggers downgrade
    return 0;
}
"""


class DevicePerfTests(unittest.TestCase):
    def test_device_perf_table_and_advisor(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = os.path.join(tmp, "test_dev_perf.c")
            bin_path = os.path.join(tmp, "test_dev_perf")
            with open(src, "w", encoding="utf-8") as f:
                f.write(C_TEST)
            subprocess.run(
                ["clang", "-std=c99", "-Wall", "-Werror", "-I", SHIM_OVERRIDES, src, "-o", bin_path],
                check=True,
            )
            subprocess.run([bin_path], check=True)


if __name__ == "__main__":
    unittest.main()

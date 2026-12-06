#!/usr/bin/env python3
"""Host C + Python unit tests for DevicePerfProfile.h (iPhone/iPad SoC tiers & runtime FPS advisor)."""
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

    // 80 -> 120 promotion when GPU <= 5.5ms
    assert(shim_evaluate_runtime_fps_upgrade(&air, 120.0, 80, 0, 79.8, 4.8, 12.6, 180.0, 0, 0, &pri, &sec) == 1);
    assert(pri == 120 && sec == 0);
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

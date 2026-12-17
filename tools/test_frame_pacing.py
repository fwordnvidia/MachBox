#!/usr/bin/env python3
"""Host unit tests for AppKit_MetalEnhancer.m VSync pacing math, debt-free CPU limiter, and rolling FPS ring."""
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
ENHANCER_M = os.path.join(ROOT, "shim", "overrides", "AppKit_MetalEnhancer.m")

HARNESS_OBJC = r"""
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#define SHIM_PACING_UNIT_TEST 1
#import "AppKit_MetalEnhancer.m"

static BOOL Near(double a, double b, double eps) {
    return fabs(a - b) <= eps;
}

int main(void) {
    @autoreleasepool {
        // 1. Hardware VSync afterMinimumDuration math (120Hz & 60Hz)
        assert(Near(ShimOutputMinDuration(60, YES, 1.0/60.0, 120.0), 0.5 / 120.0, 1e-5));   // 4.167ms (1 VSync)
        assert(Near(ShimOutputMinDuration(30, YES, 1.0/30.0, 120.0), 1.5 / 120.0, 1e-5));   // 12.500ms (2 VSyncs)
        assert(Near(ShimOutputMinDuration(60, NO,  1.0/60.0, 120.0), 1.5 / 120.0, 1e-5));   // 12.500ms (2 VSyncs)
        assert(Near(ShimOutputMinDuration(80, NO,  1.0/80.0, 120.0), 2.5 / 240.0, 1e-5));   // 10.417ms (80Hz LTPO bin)
        assert(Near(ShimOutputMinDuration(120, NO, 1.0/120.0, 120.0), 0.5 / 120.0, 1e-5));  // 4.167ms (120Hz)
        assert(Near(ShimOutputMinDuration(30, NO,  1.0/30.0, 120.0), 3.5 / 120.0, 1e-5));   // 29.167ms (4 VSyncs)

        assert(Near(ShimOutputMinDuration(30, YES, 1.0/30.0, 60.0),  0.5 / 60.0,  1e-5));   // 8.333ms (1 VSync)
        assert(Near(ShimOutputMinDuration(30, NO,  1.0/30.0, 60.0),  1.5 / 60.0,  1e-5));   // 25.000ms (2 VSyncs)

        // Adaptive uncapped on 120Hz at ~50 FPS (20ms/frame -> half 10ms)
        double adapt50 = ShimOutputMinDuration(0, YES, 0.020, 120.0);
        assert(adapt50 >= 0.45 / 120.0 - 1e-6 && adapt50 <= 0.010);
        assert(Near(ShimOutputMinDuration(0, NO, 1.0/120.0, 120.0), 0.0, 1e-9));

        // 2. Debt-free monotonic CPU frame cap under simulated 50ms hitch
        uint64_t nextMach = 0;
        uint64_t t0 = 1000000ULL;
        uint64_t oneFrameTicks = ShimSecToMachTicks(1.0 / 60.0);

        // Frame 0: starts immediately
        uint64_t target0 = ShimComputeCapTargetTicks(&nextMach, t0, 60, 120.0);
        assert(target0 == t0);

        // Simulated 50ms hitch before Frame 1 arrives
        uint64_t hitchNow = t0 + ShimSecToMachTicks(0.050);
        uint64_t target1 = ShimComputeCapTargetTicks(&nextMach, hitchNow, 60, 120.0);
        // Debt MUST NOT accumulate: Frame 1 fires right after hitch (no backlog)
        assert(target1 == hitchNow);

        // Frame 2 finishes rendering 2ms after Frame 1 -> MUST wait ~14.67ms so interval == ~16.67ms!
        uint64_t f2Now = target1 + ShimSecToMachTicks(0.002);
        uint64_t target2 = ShimComputeCapTargetTicks(&nextMach, f2Now, 60, 120.0);
        double intervalAfterHitch = ShimMachTicksToSec(target2 - target1);
        assert(Near(intervalAfterHitch, 1.0 / 60.0, 0.0005));

        // Minor 1.5ms CPU jitter (< interval/6 = 2.78ms) keeps strict average 60Hz phase
        uint64_t f3Now = target2 + ShimSecToMachTicks(0.0015);
        uint64_t target3 = ShimComputeCapTargetTicks(&nextMach, f3Now, 60, 120.0);
        assert(llabs((long long)(target3 - target2) - (long long)oneFrameTicks) <= (long long)ShimSecToMachTicks(0.0002));

        // 80 FPS CPU limiter targets 12.5ms interval on 120Hz ProMotion
        uint64_t next80 = 0;
        uint64_t t80_0 = ShimComputeCapTargetTicks(&next80, 5000000ULL, 80, 120.0);
        uint64_t t80_1 = ShimComputeCapTargetTicks(&next80, t80_0 + ShimSecToMachTicks(0.002), 80, 120.0);
        assert(Near(ShimMachTicksToSec(t80_1 - t80_0), 1.0 / 80.0, 0.0003));

        // 3. Rolling 1.0s FPS window stability & p95 calculation
        ShimTsRing ring60 = {0};
        for (int i = 0; i <= 90; i++) {
            ShimTsRingPush(&ring60, 10.0 + (double)i / 60.0);
        }
        int cnt60 = 0;
        double p95_60 = 0.0;
        double fps60 = ShimTsRingFPS(&ring60, 11.505, 1.0, &cnt60, &p95_60);
        assert(Near(fps60, 60.0, 0.5));
        assert(Near(p95_60, 1000.0 / 60.0, 0.2));

        ShimTsRing ring120 = {0};
        for (int i = 0; i <= 180; i++) {
            ShimTsRingPush(&ring120, 20.0 + (double)i / 120.0);
        }
        int cnt120 = 0;
        double p95_120 = 0.0;
        double fps120 = ShimTsRingFPS(&ring120, 21.503, 1.0, &cnt120, &p95_120);
        assert(Near(fps120, 120.0, 0.5));
        assert(Near(p95_120, 1000.0 / 120.0, 0.2));

        // 4. Stage 01: 80 FPS (12.50 ms) steady pacing & jitter_ms < 0.35 ms
        ShimTsRing ring80 = {0};
        uint64_t capState80 = 0;
        uint64_t curTicks = ShimSecToMachTicks(30.0);
        for (int i = 0; i <= 120; i++) {
            // Simulate minor +/- 0.12 ms render completion variance fed through debt-free 80 FPS limiter
            double renderDur = 0.0045 + ((i % 3 == 0) ? 0.00012 : ((i % 3 == 1) ? -0.00010 : 0.0));
            uint64_t readyTicks = (i == 0) ? curTicks : (curTicks + ShimSecToMachTicks(renderDur));
            uint64_t targetTicks = ShimComputeCapTargetTicks(&capState80, readyTicks, 80, 120.0);
            curTicks = targetTicks;
            ShimTsRingPush(&ring80, ShimMachTicksToSec(targetTicks));
        }
        double now80 = ShimMachTicksToSec(curTicks) + 0.001;
        int cnt80 = 0;
        double p95_80 = 0.0;
        double fps80 = ShimTsRingFPS(&ring80, now80, 1.0, &cnt80, &p95_80);
        double jit80 = ShimTsRingJitterMs(&ring80, now80, 1.0);
        assert(Near(fps80, 80.0, 0.6));
        assert(Near(p95_80, 12.50, 0.25));
        assert(jit80 >= 0.0 && jit80 < 0.35);
    }
    return 0;
}
"""


class FramePacingTests(unittest.TestCase):
    def test_pacing_math_limiter_and_ring(self):
        with tempfile.TemporaryDirectory() as tmp:
            harness = os.path.join(tmp, "test_pacing.m")
            bin_path = os.path.join(tmp, "test_pacing")
            with open(harness, "w") as f:
                f.write(HARNESS_OBJC)
            r = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-Wall", "-Werror",
                    "-I", os.path.dirname(ENHANCER_M),
                    harness,
                    "-framework", "Foundation",
                    "-o", bin_path,
                ],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, msg=f"compile failed:\n{r.stderr}")
            run = subprocess.run([bin_path], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, msg=f"test failed:\n{run.stderr}\n{run.stdout}")

    def test_per_game_fps_cap_persistence_key_and_boost_pill_contracts(self):
        with open(ENHANCER_M, encoding="utf-8") as f:
            enh_src = f.read()
        overlay_m = os.path.join(ROOT, "shim", "overrides", "AppKit_InputOverlay.m")
        hud_m = os.path.join(ROOT, "shim", "overrides", "AppKit_PerfHUD.m")
        stats_m = os.path.join(ROOT, "shim", "overrides", "AppKit_Stats.m")
        with open(overlay_m, encoding="utf-8") as f:
            ovl_src = f.read()
        with open(hud_m, encoding="utf-8") as f:
            hud_src = f.read()
        with open(stats_m, encoding="utf-8") as f:
            stats_src = f.read()

        # Per-game FPS cap persistence key must match between boost pill setter, reloader, and Control Center overlay
        self.assertGreaterEqual(enh_src.count('"MCPerGameFrameCaps"'), 2)
        self.assertIn('"MCPerGameFrameCaps"', ovl_src)
        self.assertIn("ShimEnhancerSetGameFrameCap", enh_src)
        self.assertIn("ShimEnhancerSetGameFrameCap", hud_src)

        # Boost pill Stage 01 UI geometry & auto-fade lifecycle
        self.assertIn("self.userInteractionEnabled = YES", hud_src)
        self.assertIn("constraintGreaterThanOrEqualToConstant:36.0", hud_src)
        self.assertIn("constant:8.0", hud_src)
        self.assertIn("8.0 * NSEC_PER_SEC", hud_src)
        self.assertIn("[self removeFromSuperview]", hud_src)

        # STATS telemetry fields & 30 FPS guest presentAfterMinimumDuration preservation
        self.assertIn("fps_cap=%d p95_ms=%.2f jitter_ms=%.2f", stats_src)
        self.assertIn("thermal=%d", stats_src)
        self.assertIn("pending.kind == ShimPresentAfterMinDuration && pending.value > effMinDur", enh_src)
        self.assertIn("CAFrameRateRangeMake(minHz, hz, hz)", enh_src)


if __name__ == "__main__":
    unittest.main()

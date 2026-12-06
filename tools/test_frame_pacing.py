#!/usr/bin/env python3
"""Host unit tests for AppKit_MetalEnhancer.m VSync pacing math, debt-free CPU limiter, and rolling FPS ring."""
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


if __name__ == "__main__":
    unittest.main()

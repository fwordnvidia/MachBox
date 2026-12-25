#!/usr/bin/env python3
"""MachBox v0.5.0 Phase-4: cold FI=0 -> hot toggle, extreme-load guard, even pacing, HUD fps."""
from __future__ import annotations

import os
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RUNTIME = Path(os.environ.get(
    "BLOODBORNE_RUNTIME",
    str(Path(__file__).resolve().parent.parent.parent / "bloodborne-runtime"),
))


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a + len(start))
    return src[a:b]


@unittest.skipUnless(RUNTIME.is_dir(), "bloodborne-runtime checkout not available")
class FiLiveToggleTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.mfx = read(RUNTIME / "gpu/shim/bbport_metalfx.mm")
        cls.mfx_h = read(RUNTIME / "gpu/shim/bbport_metalfx.h")
        cls.present = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_present.mm")
        cls.present_h = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_present.h")
        cls.upscaler = read(RUNTIME / "gpu/shadps4/video_core/renderer_vulkan/vk_temporal_upscaler.cpp")
        cls.driver = read(RUNTIME / "gpu/shadps4/core/libraries/videoout/driver.cpp")
        cls.bridge_h = read(RUNTIME / "ios/machbox_bridge/bb_machbox_bridge.h")
        cls.bridge_m = read(RUNTIME / "ios/machbox_bridge/bb_machbox_bridge.m")
        cls.hud = read(ROOT / "container/unified_hud.m")

    def test_cold_fi0_can_lazily_create_on_hot_toggle(self) -> None:
        self.assertIn("void SetFrameInterpSceneDims(uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h);",
                      self.mfx_h)
        self.assertIn("bool EnsureFrameInterpReady(void* device);", self.mfx_h)
        self.assertIn("void SetFrameInterpSceneDims(uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h)",
                      self.mfx)
        self.assertIn("bool EnsureFrameInterpReady(void* device_handle)", self.mfx)
        self.assertIn("EnsureFrameInterpResources(s, device, scene)", self.mfx)
        self.assertIn("BbMetalFx::SetFrameInterpSceneDims(w, h, ow, oh);", self.upscaler)
        self.assertIn("BbMetalFx::EnsureFrameInterpReady((__bridge void*)device);", self.present)
        # Manual toggle clears every block that could hide behind a green switch.
        setter = between(self.mfx, "void SetFrameInterpEnabled(bool enabled) {", "void SetFrameInterpSceneDims(")
        for token in ("s.steady_yielded = false;", "s.low_fps_streak = 0;", "s.recovery_streak = 0;",
                      "s.slow_streak = 0;", "s.fast_streak = 0;", "s.dt_bypassed = false;",
                      "s.cached_thermal = 0;", "s.last_thermal_ns = 0;", "policy reset"):
            self.assertIn(token, setter)

    def test_extreme_load_guard_cannot_permanently_lock(self) -> None:
        self.assertIn("constexpr double kYieldSimDt = 1.0 / 13.5;", self.mfx)
        self.assertIn("constexpr double kRecoverSimDt = 1.0 / 16.5;", self.mfx)
        self.assertIn("s.low_fps_streak >= 30", self.mfx)
        self.assertIn("s.recovery_streak >= 15", self.mfx)
        self.assertIn("s.cached_thermal >= 3", self.mfx)
        self.assertNotIn("kRecoverSimDt = 1.0 / 28.5", self.mfx)
        self.assertNotIn("low_fps_streak >= 45", self.mfx)
        self.assertNotIn("recovery_streak >= 90", self.mfx)

    def test_even_half_cycle_present_scheduling(self) -> None:
        self.assertIn("std::atomic<double> g_fi_smoothed_sim_dt_s{1.0 / 30.0};", self.present)
        self.assertIn("const double next = prev * 0.85 + sim_dt_s * 0.15;", self.present)
        self.assertIn("const double half_delay_s = 0.5 * std::clamp(smoothed_dt, 0.016, 0.060);",
                      self.present)
        self.assertIn("item->delay_s = std::max(0.002, half_delay_s - 0.004);", self.present)
        self.assertIn("const CFTimeInterval t0 = CACurrentMediaTime();", self.present)
        self.assertIn("[cmd_present_interp presentDrawable:drawable_interp atTime:t0];", self.present)
        self.assertIn("p.present_time = t0 + item.half_delay_s;", self.present)
        self.assertIn("[cmd_real presentDrawable:drawable_real atTime:present_time];", self.present)
        # No CPU sleep: the timer only arms the second Metal present; both are hardware-timed.
        self.assertNotIn("usleep", between(self.present, "void CommitInterpAndArmRealOnPacer", "void DrainFiQueueOnPacer"))
        # p90 of the actual presentedTime intervals is reported for the 8+38ms audit.
        self.assertIn("double present_p90_ms{};", self.present_h)
        self.assertIn("SortedPercentile90(pres_copy)", self.present)
        self.assertIn("present_p90=%.2fms", self.driver)

    def test_fi_path_intermediate_is_32bit_sdr(self) -> None:
        # FI capture/UI/out textures are 8-8-8-8 (4 bytes) even for the default SDR profile.
        self.assertIn("const MTLPixelFormat fmt = MTLPixelFormatRGBA8Unorm;", self.mfx)
        self.assertIn("s.out_ring[i] = make_tex(fmt, scene.out_width, scene.out_height, out_usage);",
                      self.mfx)

    def test_hud_leads_with_present_fps_and_explains_2x(self) -> None:
        self.assertIn("float presentFps = (rc5 == 0) ? t5.present_fps : tel.fps;", self.hud)
        self.assertIn("self.bbLastFPS = presentFps;", self.hud)
        self.assertIn("BOOL fiEncodedActive = (rc5 == 0) && (t5.fi_encoded_frames > 0);", self.hud)
        self.assertIn("BOOL fiEffective = fiOn && fiEncodedActive && simFps > 1.0f && presentFps > simFps * 1.25f;",
                      self.hud)
        self.assertIn("FPS %.1f (原生 %.1f ×2)", self.hud)
        self.assertIn("FPS %.1f (2× 待机)", self.hud)
        self.assertIn('if (self.bbFiEffective) compactMode = @"2×FI";', self.hud)
        self.assertIn('else if (self.bbFiOn) compactMode = @"2×待机";', self.hud)
        # The one unique line remains a single label; no duplicated telemetry block.
        self.assertEqual(self.hud.count('@"bb_hud_live_status"'), 1)

    def test_real_hud_switch_callback_is_testable_end_to_end(self) -> None:
        self.assertIn("MC_BB_FI_TEST_TOGGLES", self.hud)
        self.assertIn("- (void)scheduleFIToggleTestForVC:", self.hud)
        hook = between(self.hud, "- (void)scheduleFIToggleTestForVC:", "- (void)scheduleSelfTestForVC:")
        self.assertIn("v.bbFiSwitch.on = (state != 0);", hook)
        self.assertIn("[v onBBFiChanged:v.bbFiSwitch];", hook)
        self.assertIn("[self scheduleFIToggleTestForVC:vc];", self.hud)
        cb = between(self.hud, "- (void)onBBFiChanged:", "- (void)onBBPresetChanged:")
        self.assertIn("if (self.bbContext.setMetalFxFiFn) self.bbContext.setMetalFxFiFn(next.metalfx_fi);", cb)

    def test_c_abi_still_has_19_exports_and_v5_present_fps(self) -> None:
        exports = read(RUNTIME / "ios/machbox_bridge/exports.txt").splitlines()
        self.assertEqual(len([ln for ln in exports if ln.startswith("_bb_machbox_")]), 19)
        self.assertIn("int bb_machbox_set_metalfx_fi(int enabled);", self.bridge_h)
        self.assertIn("float present_fps;", self.bridge_h)
        self.assertIn("float sim_fps;", self.bridge_h)
        tele = between(self.bridge_m, "int bb_machbox_get_telemetry_v5(", "int bb_machbox_set_metalfx_fi(")
        self.assertIn("out->sim_fps = (sim_fps > 0.0) ? (float)sim_fps : fps;", tele)
        self.assertIn("out->present_fps = (pres_fps > 0.0) ? (float)pres_fps : out->sim_fps;", tele)
        self.assertIn("out->fi_active = fi_active ? 1u : 0u;", tele)


if __name__ == "__main__":
    unittest.main(verbosity=2)

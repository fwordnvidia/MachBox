#!/usr/bin/env python3
"""Host-only contract tests for the v0.5.0 BB frame-rate / CPU tuning round.

Pins the source invariants behind the real-device A/B measurements:
  * BB always uses the native uncap/delta-time frame hooks, even at a 30 Hz target,
    with a fake-flip path that does not pay a second vblank on late frames;
  * Disable HTTP Requests and Skip Intro are selected by default (offline automatic
    injection), while BB's generic host graphics/HDR frame controls are bypassed;
  * the audio session asks for a stereo route and reports a real route channel count;
  * guest workers are split to UDP/utility QoS (only GXRenderThread stays with the
    game main thread) and utility workers pay a small yield backoff;
  * the frame report contains a per-frame CPU/GPU/pacer breakdown.
"""
from __future__ import annotations

import os
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAIN = ROOT / "container" / "main.m"
UNIFIED = ROOT / "container" / "unified_hud.m"
RUNTIME = Path(os.environ.get(
    "BLOODBORNE_RUNTIME",
    "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime",
))


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


@unittest.skipUnless(RUNTIME.is_dir(), "bloodborne-runtime checkout not available")
class PerfTuningTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.main = read(MAIN)
        cls.hud = read(UNIFIED)
        cls.bridge = read(RUNTIME / "ios/machbox_bridge/bb_machbox_bridge.m")
        cls.rate = read(RUNTIME / "gpu/shim/bbport_frame_rate.cpp")
        cls.patches = read(RUNTIME / "src/runtime_patches.c")
        cls.threads = read(RUNTIME / "src/runtime_thread.c")
        cls.kernel = read(RUNTIME / "src/runtime_kernel.c")
        cls.driver = read(RUNTIME / "gpu/shadps4/core/libraries/videoout/driver.cpp")

    def test_bridge_always_uses_native_uncap_and_delivers_skip_intro(self) -> None:
        self.assertIn('setenv("BB_FPS", "uncap", 1);', self.bridge)
        self.assertIn("BB_LEGACY_FPS30", self.bridge)
        self.assertIn('setenv("BB_FPS", "30", 1);', self.bridge)
        self.assertIn("BB_FPS_LIMIT", self.bridge)
        self.assertIn('setenv("BB_SKIP_INTRO", (fx_mask & BB_MACHBOX_FX_SKIP_INTRO) ? "1" : "0", 0);',
                      self.bridge)

    def test_pacer_hooks_install_at_30_and_fake_flip_skips_extra_vblank(self) -> None:
        # The 30 FPS path must no longer return before hook installation.
        self.assertNotIn("if (mode <= 30 || (hooks && hooks[0] == '0'))", self.rate)
        fn = self.rate[self.rate.index("bool HookPacerLate"):self.rate.index("/// The main loop's step")]
        self.assertIn("fake_flip", fn)
        self.assertIn("e.Bytes({0x31, 0xc0}); // xor eax, eax", fn)
        self.assertIn('BB_FAKE_FLIP', fn)
        self.assertIn("fake-flip late vblank", self.rate)

    def test_offline_http_and_skip_intro_patch_defaults(self) -> None:
        self.assertIn('env_or("BB_HTTP_PATCH", "1")', self.patches)
        self.assertIn('names_add(&names, "Disable HTTP Requests"', self.patches)
        self.assertIn('env_or("BB_SKIP_INTRO", "1")', self.patches)
        self.assertIn('names_add(&names, "Skip Intro"', self.patches)

    def test_qos_split_only_render_thread_stays_interactive_and_workers_backoff(self) -> None:
        fn = self.threads[self.threads.index("static void *host_start"):self.threads.index("static int32_t create(")]
        self.assertIn("BB_QOS_SPLIT", self.threads)
        self.assertIn("runtime_qos_critical_thread(t->name)", fn)
        self.assertIn("pthread_set_qos_class_self_np(QOS_CLASS_UTILITY,0)", fn)
        self.assertIn('strstr(name,"GXRender")', self.threads)
        y = self.threads[self.threads.index("static ABI int32_t thread_yield"):self.threads.index("static ABI int32_t thread_get_prio")]
        self.assertIn("BB_YIELD_BACKOFF", y)
        self.assertIn("QOS_CLASS_UTILITY", y)
        self.assertIn("usleep(75)", y)

    def test_audio_session_stereo_and_hud_generic_frame_paths_bypassed(self) -> None:
        self.assertIn("setPreferredOutputNumberOfChannels:2", self.main)
        self.assertIn("outputNumberOfChannels", self.main)
        self.assertIn("if (maxCh < 2u) maxCh = 2u;", self.main)
        self.assertIn("[tabSeg setEnabled:NO forSegmentAtIndex:1];", self.hud)
        for sel in ("onFpsSegChanged", "onFrameGenChanged", "onHdrModeSegChanged", "onArmUpscaleChanged"):
            fn = self.hud[self.hud.index("- (void)" + sel + ":"):]
            self.assertIn("[self isBloodborneEngine]", fn[:400], sel)
        sw = self.hud[self.hud.index("- (void)switchToTabIndex:"):self.hud.index("- (void)onHudTabChanged:")]
        self.assertIn("clamped == 1", sw)

    def test_adaptive_fi_yields_below_24_fps(self) -> None:
        mfx = read(RUNTIME / "gpu/shim/bbport_metalfx.mm")
        self.assertIn("kMinInterpSimDt = 1.0 / 24.0", mfx)
        fn = mfx[mfx.index("constexpr double kMinInterpSimDt"):mfx.index("if (!s.steady_yielded)")]
        self.assertIn("sim_dt > kMinInterpSimDt", fn)
        self.assertIn("sim_dt < kMinInterpSimDt", fn)
        self.assertNotIn("0.0714", fn)

    def test_shipped_golden_profile_defaults(self) -> None:
        bb = read(ROOT / "container" / "bb_hud_overlay.m")
        self.assertIn("outProfile->metalfx_fi = 1;", bb)
        self.assertIn("outProfile->fps_limit = 60;", bb)
        self.assertIn("UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone", bb)
        self.assertIn("isPhoneIdiom ? BBProfilePresetLow1080 : BBProfilePresetBal1080", bb)
        mask = bb[bb.index("outProfile->effects_mask ="):bb.index("outProfile->touch_controls")]
        self.assertIn("BB_MACHBOX_FX_SKIP_INTRO", mask)
        self.assertNotIn("BB_MACHBOX_FX_CA", mask)
        self.assertNotIn("BB_MACHBOX_FX_MOTION_BLUR", mask)
        self.assertIn("BB_MACHBOX_FX_DYNAMIC_SHADOWS", mask)

    def test_perf_breakdown_and_thread_profile_are_reported(self) -> None:
        for token in ("Perf breakdown: sim_p50_ms", "gpu_encode_cpu_ms",
                      "next_drawable_wait_ms", "main_sleep_ms"):
            self.assertIn(token, self.driver)
        self.assertIn("runtime_sleep_stats_main", self.kernel)
        self.assertIn("pthread_getname_np", self.kernel)
        self.assertIn("main_sleep_total_ns", self.kernel)
        self.assertIn("TOP = 12", self.kernel)


if __name__ == "__main__":
    unittest.main()

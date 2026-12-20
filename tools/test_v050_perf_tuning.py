#!/usr/bin/env python3
"""Host-only contract tests for the v0.5.0 BB frame-rate / CPU tuning round.

Pins the source invariants behind the real-device A/B measurements:
  * BB always uses the native uncap/delta-time frame hooks, even at a 30 Hz target,
    with a fake-flip path that does not pay a second vblank on late frames;
  * Disable HTTP Requests and Skip Intro are selected by default (offline automatic
    injection), while BB's generic host graphics/HDR frame controls are bypassed;
  * the audio session asks for a stereo route and reports a real route channel count;
  * guest workers use the three-tier BB_QOS_MODE ladder (frame-critical render/recorder/
    command-processor on USER_INTERACTIVE, fork/join workers on USER_INITIATED without a
    sleep backoff, audio/file auxiliaries on UTILITY with the small yield backoff);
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
    str(Path(__file__).resolve().parent.parent.parent / "bloodborne-runtime"),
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

    def test_qos_mode_three_tier_ladder_and_utility_only_backoff(self) -> None:
        fn = self.threads[self.threads.index("static void *host_start"):self.threads.index("static int32_t create(")]
        self.assertIn("BB_QOS_MODE", self.threads)
        self.assertIn("runtime_qos_mode()", fn)
        self.assertIn("runtime_qos_tier(t->name)", fn)
        self.assertIn("bb_game_thread_priority()", fn)
        self.assertIn("QOS_CLASS_USER_INITIATED", fn)
        self.assertIn("QOS_CLASS_UTILITY", fn)
        tier = self.threads[self.threads.index("static int runtime_qos_tier"):self.threads.index("static int runtime_qos_legacy_critical")]
        self.assertIn('strstr(name,"GXRender")', tier)
        self.assertIn('strstr(name,"GXWorker")', tier)
        self.assertIn('strstr(name,"HavokWorker")', tier)
        self.assertIn('!strcmp(name,"bb:game")', tier)
        self.assertIn('strstr(name,"VkRecorder")', tier)
        self.assertIn('strstr(name,"GpuCommandProcessor")', tier)
        self.assertIn('runtime_is_audio_thread(name)', tier)
        self.assertIn('strstr(name,"FMOD")', self.threads)
        self.assertIn('strstr(name,"Audio")', self.threads)
        # Audio is explicitly exempt from the utility backoff.
        self.assertIn("!runtime_audio_thread && bb_thread_qos_self() == QOS_CLASS_UTILITY", self.threads)
        # Tier 1 has no sleep; Tier 2 is USER_INITIATED and never enters the utility backoff.
        y = self.threads[self.threads.index("static ABI int32_t thread_yield"):self.threads.index("static ABI int32_t thread_get_prio")]
        self.assertIn("BB_YIELD_BACKOFF", y)
        self.assertIn("QOS_CLASS_UTILITY", y)
        self.assertIn("usleep(75)", y)
        cpp = read(RUNTIME / "gpu/shim/bbport_threads.h")
        self.assertIn("inline int QosMode()", cpp)
        self.assertIn('getenv("BB_QOS_MODE")', cpp)
        self.assertIn("QOS_CLASS_USER_INITIATED", cpp)

    def test_audio_session_stereo_and_hud_generic_frame_paths_bypassed(self) -> None:
        self.assertIn("setPreferredOutputNumberOfChannels:2", self.main)
        self.assertIn("outputNumberOfChannels", self.main)
        self.assertIn("if (maxCh < 2u) maxCh = 2u;", self.main)
        # The v0.5.0 Phase-2 drawer creates exactly three live tabs for the mode; no
        # disabled placeholder segment and no fifth "血源" tab remain.
        self.assertNotIn("setEnabled:NO forSegmentAtIndex", self.hud)
        self.assertNotIn("setEnabled:NO forSegmentAtIndex:1", self.hud)
        for tab in ('@"画质与帧率", @"Graphics & FPS"', '@"操控与触感", @"Controls & Haptics"',
                    '@"系统与特效", @"System & Effects"'):
            self.assertIn(tab, self.hud)
        for sel in ("onFpsSegChanged", "onFrameGenChanged", "onHdrModeSegChanged", "onArmUpscaleChanged"):
            fn = self.hud[self.hud.index("- (void)" + sel + ":"):]
            self.assertIn("[self isBloodborneEngine]", fn[:400], sel)
        sw = self.hud[self.hud.index("- (void)switchToTabIndex:"):self.hud.index("- (void)onHudTabChanged:")]
        self.assertNotIn("clamped == 1", sw)
        self.assertIn("self.hudTabPages[(NSUInteger)i].hidden = (i != clamped);", sw)

    def test_adaptive_fi_uses_hysteresis_and_cooldown(self) -> None:
        mfx = read(RUNTIME / "gpu/shim/bbport_metalfx.mm")
        self.assertIn("constexpr double kYieldSimDt = 1.0 / 13.5;", mfx)
        self.assertIn("constexpr double kRecoverSimDt = 1.0 / 16.5;", mfx)
        fn = mfx[mfx.index("constexpr double kYieldSimDt"):mfx.index("if (!s.steady_yielded)")]
        self.assertIn("sim_dt > kYieldSimDt", fn)
        self.assertIn("sim_dt < kRecoverSimDt", fn)
        self.assertIn("s.low_fps_streak >= 30", mfx)
        self.assertIn("s.recovery_streak >= 15", mfx)
        self.assertNotIn("kMinInterpSimDt = 1.0 / 24.0", mfx)
        self.assertNotIn("0.0714", fn)

    def test_shipped_golden_profile_defaults(self) -> None:
        bb = read(ROOT / "container" / "bb_hud_overlay.m")
        self.assertIn("outProfile->metalfx_fi = 0;", bb)
        self.assertIn("outProfile->model_lod = 0;", bb)
        self.assertIn("outProfile->low_physics = 1;", bb)
        # v0.6.0 Phase 4 factory defaults: phone 24 FPS / low_1080, pad 30 FPS / bal_1080,
        # full model geometry so the hunter's hat is not clipped.
        self.assertIn("const BOOL isPad = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);", bb)
        self.assertIn("outProfile->fps_limit = isPad ? 30 : 24;", bb)
        self.assertIn("outProfile->touch_controls = isPad ? 0 : 1;", bb)
        # The one-click "high FPS" preset must keep LOD 0 as well.
        preset = self.hud[self.hud.index("case 0: /* high FPS"):self.hud.index("case 1: /* balanced")]
        self.assertIn("next.model_lod = 0;", preset)
        self.assertIn('getenv("MC_BB_LOD_TEST")', self.hud)
        self.assertIn("isPad ? BBProfilePresetBal1080 : BBProfilePresetLow1080", bb)
        mask = bb[bb.index("outProfile->effects_mask ="):bb.index("outProfile->touch_controls")]
        self.assertIn("BB_MACHBOX_FX_SKIP_INTRO", mask)
        self.assertIn("BB_MACHBOX_FX_SHARPEN", mask)
        self.assertIn("BB_MACHBOX_FX_BLOOM", mask)
        self.assertNotIn("BB_MACHBOX_FX_CA", mask)
        self.assertNotIn("BB_MACHBOX_FX_MOTION_BLUR", mask)
        self.assertNotIn("BB_MACHBOX_FX_DYNAMIC_SHADOWS", mask)
        self.assertNotIn("BB_MACHBOX_FX_SSAO", mask)
        self.assertNotIn("BB_MACHBOX_FX_DOF", mask)
        self.assertNotIn("BB_MACHBOX_FX_GAME_AA", mask)

    def test_ios_draw_preparation_defaults_to_one_worker(self) -> None:
        bridge = read(RUNTIME / "ios/machbox_bridge/bb_machbox_bridge.m")
        self.assertIn('setenv("BB_PREP_WORKERS", "1", 0);', bridge)

    def test_metal_binds_size_buffer_only_when_changed(self) -> None:
        # OpArrayLength size buffers are bound once per stage per draw; binding the same 124
        # bytes again on every draw was a per-draw encoder call in the VkRecorder.
        h = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_frame.h")
        c = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_frame.mm")
        self.assertIn("struct SizeBytes {", h)
        self.assertIn("SizeBytes size_bytes[3]{};", h)
        self.assertIn("cache.index == shader->buffer_size_buffer && cache.count == count &&", c)
        self.assertIn("cache.values.data(), sizes.data(), sizeof(u32) * count", c)

    def test_late_command_write_payload_stays_inline(self) -> None:
        # Late label/fence writes are 4 or 8 bytes; the per-fence heap vector was pure churn on
        # the GPU-signal/fence path.
        h = read(RUNTIME / "gpu/shadps4/video_core/buffer_cache/buffer_cache.h")
        c = read(RUNTIME / "gpu/shadps4/video_core/buffer_cache/buffer_cache.cpp")
        self.assertIn("using LateWriteBytes = boost::container::small_vector<u8, 16>;", h)
        self.assertIn("late_writes.emplace_back(addr, LateWriteBytes(bytes, bytes + size));", c)
        self.assertIn("std::span<const u8>(bytes.data(), bytes.size())", c)

    def test_metal_descriptor_path_skips_empty_slice_checks_and_caches_samplers(self) -> None:
        # Every pushed descriptor used to take maps_mutex + a hash lookup for the slice-view
        # test and another shared lock + lookup per sampler; both are now cached/short-circuited.
        src = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_frame.mm")
        self.assertIn("std::atomic<u32> slice_view_count{0};", src)
        self.assertIn("if (slice_view_count.load(std::memory_order_acquire) == 0)", src)
        self.assertIn("std::atomic<u64> samplers_generation{0};", src)
        self.assertIn("id<MTLSamplerState> SamplerOf(VkSampler sampler)", src)
        self.assertIn("b.sampler = SamplerOf(write.pImageInfo[i].sampler);", src)

    def test_videoout_frame_limit_is_released_once_pacer_hooks_unlock(self) -> None:
        # A 24/30 boot profile must not cap the queue forever once the game's pacer hooks are
        # installed; otherwise a live 24->60 switch reports success while still presenting 24.
        drv = read(RUNTIME / "gpu/shadps4/core/libraries/videoout/driver.cpp")
        self.assertIn("u32 frame_limit = BbFrameRate::Unlocked() ? 0 : EmulatorSettings.GetFrameLimit();", drv)
        self.assertIn("bool hooks_unlocked = BbFrameRate::Unlocked();", drv)
        self.assertIn("if (!hooks_unlocked && BbFrameRate::Unlocked())", drv)
        self.assertIn("immediate_flips = EmulatorSettings.IsUncappedVblank();", drv)

    def test_24fps_promotion_bin_is_live_on_the_uncap_pacer(self) -> None:
        self.assertIn('initWithItems:@[@"24", @"30", @"60", MCLoc(@"无限制", @"Unlimited")]', self.hud)
        self.assertIn("static const int caps[] = {24, 30, 60, 1000};", self.hud)
        self.assertIn("constexpr float Frame24 = 1.0f / 24.0f;", self.rate)
        self.assertIn("std::clamp(mode, 24, MaxRate)", self.rate)
        self.assertIn("const int rate = fps > 0 ? std::clamp(fps, 24, MaxRate) : MaxRate;", self.rate)
        bb = read(ROOT / "container" / "bb_hud_overlay.m")
        self.assertIn("else if (fl >= 29) outProfile->fps_limit = 30;", bb)
        self.assertIn('if (p.fps_limit >= 1000) self.bbFpsSeg.selectedSegmentIndex = 3;', self.hud)

    def test_stale_bbport_fps_limit_cannot_override_the_profile(self) -> None:
        """A stale bbport.ini fps_limit=60 must not override the 24 FPS MachBox profile."""
        main = read(MAIN)
        self.assertIn("MCStripBBPortFpsLimit", main)
        self.assertIn("MCStripBBPortFpsLimit(gBBDataDirBuf);", main)
        self.assertIn('strncmp(line, "fps_limit=", 10)', main)

    def test_gpu_signal_wait_is_event_driven_not_a_5ms_poll(self) -> None:
        raster = read(RUNTIME / "gpu/shadps4/video_core/renderer_vulkan/vk_rasterizer.cpp")
        self.assertIn("device.WaitFor(tick, 100'000'000)", raster)
        layer = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_vk_layer.mm")
        self.assertIn("waitUntilSignaledValue:value timeoutMS:ms", layer)

    def test_idle_host_and_diagnostic_overhead_is_gated(self) -> None:
        bus = read(ROOT / "container" / "gamepad_bus.m")
        self.assertIn("[self applyPollIntervalMs:(anyPhys || vConn || ns2On) ? 8 : 100];", bus)
        hap = read(ROOT / "container" / "controller_haptics.m")
        self.assertIn("static int mc_haptics_perf_enabled(void)", hap)
        self.assertIn("if (!mc_haptics_perf_enabled()) return;", hap)
        self.assertIn("MC_BB_FPS_TEST", self.hud)
        self.assertIn("static const int caps[] = {24, 30, 60, 1000};", self.hud)
        self.assertIn("NSTimeInterval interval = self.expanded ? 0.25 : 1.0;", self.hud)
        self.assertIn("if (self.expanded) {\n        MCSampleProcessCpuAndMem", self.hud)
        layer = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_vk_layer.mm")
        self.assertIn("bool FrameStats()", layer)
        self.assertIn("if (frame_enabled && FrameStats())", layer)
        self.assertIn('static const bool on = std::getenv("BB_FRAME_STATS") != nullptr;', layer)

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

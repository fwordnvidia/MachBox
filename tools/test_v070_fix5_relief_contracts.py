#!/usr/bin/env python3
"""v0.7.0-fix5: Contract tests for Info.plist 120Hz, zero-blur capsule, idle HUD window, and engine relief."""

from pathlib import Path
import unittest

HOST = Path(__file__).resolve().parent.parent
RT = Path("/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime")


class TestV070Fix5ReliefContracts(unittest.TestCase):
    def test_info_plist_promotion_120hz(self):
        build_py = (HOST / "tools/build_container.py").read_text(encoding="utf-8")
        self.assertIn("CADisableMinimumFrameDurationOnPhone=True", build_py)

    def test_collapsed_capsule_no_blur_and_idle_window_hidden(self):
        hud = (HOST / "container/unified_hud.m").read_text(encoding="utf-8")
        self.assertIn("capBlur.hidden = YES;", hud)
        self.assertIn("colorWithRed:0.06 green:0.07 blue:0.10 alpha:0.82", hud)
        self.assertIn("- (void)updatePassthroughWindowIdleVisibility", hud)
        self.assertIn("win.hidden = shouldHideWindow;", hud)
        # Ensure wake-up paths unhide window
        show_hud = hud.split("- (void)showHUD {", 1)[1].split("- (void)hideHUD", 1)[0]
        self.assertIn("if (self.window) self.window.hidden = NO;", show_hud)
        reveal = hud.split("- (void)revealFromFullHideIfNeeded {", 2)[2].split("if ([NSThread isMainThread])", 1)[0]
        self.assertIn("if (self.window) self.window.hidden = NO;", reveal)

    @unittest.skipUnless(RT.is_dir(), "bloodborne-runtime checkout not present")
    def test_engine_16mib_ring_and_batcher(self):
        ring_h = (RT / "gpu/shadps4/video_core/renderer_vulkan/host_copy_snapshot_ring.h").read_text(encoding="utf-8")
        self.assertIn("kDefaultCapacityMiB = 16u;", ring_h)
        self.assertIn("BB_HOST_COPY_SNAPSHOT_RING_MB", ring_h)
        self.assertIn("class SnapshotCopyBatcher", ring_h)
        self.assertIn("BB_SNAPSHOT_BATCH", ring_h)
        sched_h = (RT / "gpu/shadps4/video_core/renderer_vulkan/vk_scheduler.h").read_text(encoding="utf-8")
        self.assertIn("FlushSnapshotCopyBatch();", sched_h)
        sched_cpp = (RT / "gpu/shadps4/video_core/renderer_vulkan/vk_scheduler.cpp").read_text(encoding="utf-8")
        self.assertGreaterEqual(sched_cpp.count("FlushSnapshotCopyBatch();"), 10)

    @unittest.skipUnless(RT.is_dir(), "bloodborne-runtime checkout not present")
    def test_engine_ios_texture_waterline_and_jetsam_floor(self):
        tc = (RT / "gpu/shadps4/video_core/texture_cache/texture_cache.cpp").read_text(encoding="utf-8")
        self.assertIn("BB_GC_IOS_WATERLINE", tc)
        self.assertIn("os_proc_available_memory()", tc)
        self.assertIn("BbStats::vk_image_bytes", tc)
        self.assertIn("kJetsamFloor = 1024ull * kMiB;", tc)
        self.assertIn("kHeadroomReserve = 1536ull * kMiB;", tc)
        self.assertIn("kTriggerImages = 1280ull * kMiB;", tc)
        self.assertIn("[BB_GC] iOS waterline:", tc)

    @unittest.skipUnless(RT.is_dir(), "bloodborne-runtime checkout not present")
    def test_engine_2p4e_qos_lock_spin_and_capture_720p(self):
        rt_thread = (RT / "src/runtime_thread.c").read_text(encoding="utf-8")
        self.assertIn("return runtime_topology_1plus1() ? 3 : 2;", rt_thread)
        rt_lock = (RT / "src/runtime_game_lock.c").read_text(encoding="utf-8")
        self.assertIn("BB_LOCK_SPIN", rt_lock)
        self.assertIn("return (pcores <= 2) ? 24 : DEFAULT_SPINS;", rt_lock)
        mtl = (RT / "gpu/shadps4/video_core/renderer_metal/mtl_present.mm").read_text(encoding="utf-8")
        self.assertIn("BB_CAPTURE_720P", mtl)
        self.assertIn("w = 1280u;", mtl)
        self.assertIn("h = 720u;", mtl)
        self.assertIn("max_hz=%ld", mtl)


if __name__ == "__main__":
    unittest.main()

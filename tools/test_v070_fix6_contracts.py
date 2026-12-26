#!/usr/bin/env python3
"""v0.7.0-fix6: Contract tests for SnapshotCopyBatcher coherency fix, 24 Hz ProMotion pacing, and deterministic vpad selftest."""

from pathlib import Path
import unittest

HOST = Path(__file__).resolve().parent.parent
RT = Path("/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime")


class TestV070Fix6Contracts(unittest.TestCase):
    @unittest.skipUnless(RT.is_dir(), "bloodborne-runtime checkout not present")
    def test_snapshot_batcher_passes_flush_fn_unconditionally(self):
        bc = (RT / "gpu/shadps4/video_core/buffer_cache/buffer_cache.cpp").read_text(encoding="utf-8")
        self.assertNotIn("buffer->is_coherent ? nullptr : flush_fn", bc)
        self.assertIn(
            "device.Recorder().RecordOrderedSnapshotCopyBatchEntry(\n                    entry, host_copy_snapshot_ring, flush_fn, release_fn);",
            bc,
        )

    @unittest.skipUnless(RT.is_dir(), "bloodborne-runtime checkout not present")
    def test_driver_present_thread_immediate_flips_when_unlocked(self):
        drv = (RT / "gpu/shadps4/core/libraries/videoout/driver.cpp").read_text(encoding="utf-8")
        pt = drv.split("void VideoOutDriver::PresentThread(std::stop_token token)", 1)[1]
        self.assertIn("bool immediate_flips = hooks_unlocked || frame_limit != 0 || EmulatorSettings.IsUncappedVblank();", pt)
        self.assertIn("immediate_flips = true;", pt)
        self.assertIn("if (flip_slot && (hooks_unlocked || vblank_status.count % (main_port.flip_rate + 1) == 0))", pt)
        self.assertIn("if (!immediate_flips || (!hooks_unlocked && main_port.flip_rate != 0))", pt)
        # Guest 60 Hz vblank semantics remain intact
        self.assertIn("vblank_status.count++;", pt)

    @unittest.skipUnless(RT.is_dir(), "bloodborne-runtime checkout not present")
    def test_mtl_present_24hz_promotion_and_live_sync(self):
        hdr = (RT / "gpu/shadps4/video_core/renderer_metal/mtl_present.h").read_text(encoding="utf-8")
        self.assertIn("void UpdateTargetFrameRate(int fps_limit, bool fi_on);", hdr)
        mm = (RT / "gpu/shadps4/video_core/renderer_metal/mtl_present.mm").read_text(encoding="utf-8")
        self.assertIn("std::clamp(fi_target, 24.0f, screen_max)", mm)
        self.assertIn("[BB_PRESENT_HZ] target_fps=%d fi=%d preferred_hz=%.0f (screen_max=%.0f)", mm)
        bbgpu = (RT / "gpu/shim/bbgpu.cpp").read_text(encoding="utf-8")
        self.assertIn("MetalPresent::UpdateTargetFrameRate(-1, enabled != 0);", bbgpu)
        self.assertIn("MetalPresent::UpdateTargetFrameRate(fps_limit, BbMetalFx::IsFrameInterpEnabled());", bbgpu)
        bridge = (RT / "ios/machbox_bridge/bb_machbox_bridge.m").read_text(encoding="utf-8")
        self.assertIn('setenv("BB_METAL_DISPLAY_LINK", "1", 0);', bridge)

    def test_vpad_autohide_selftest_snapshot_and_restore(self):
        hud = (HOST / "container/unified_hud.m").read_text(encoding="utf-8")
        self.assertIn("selftestSuppressProfileDiskWrite", hud)
        st = hud.split("- (void)scheduleVPadAutoHideSelfTestForVC:", 1)[1].split("- (void)showHUD", 1)[0]
        self.assertIn("v.selftestSuppressProfileDiskWrite = YES;", st)
        self.assertIn("v.selftestSuppressProfileDiskWrite = NO;", st)
        self.assertIn('selftest_restore', st)
        self.assertIn("orig_disk_touch=%d", st)
        self.assertIn("diskFinalPreserved", st)


if __name__ == "__main__":
    unittest.main()

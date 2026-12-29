#!/usr/bin/env python3
"""MachBox v0.7.0 architecture overhaul contract tests (M1–M6):
- M1: Zero-JIT baked patches (RcApi v5, live_ptr[64], mid_hook, NATIVE AOT boot & HUD badge)
- M2: Fastpath HLE + orig_rc_fn slowpath fallback (BB_HLE_FALLBACK)
- M3: Wwise Accelerate/vDSP + NEON DSP HLE (BB_HLE_AUDIO), stereo downmix, Tier-3 audio pinning
- M4: SGPR dirty-mask + cache-gen memos (BB_SGPR_DIRTY_CACHE), flat set-0 DescriptorTable,
      inline Direct-to-Metal recording (BB_DIRECT_METAL)
- M5: Short pure leaf inlining + Clang 21 preserve_none fast ABI (BB_RC_FAST_ABI)
- M6: Native Metal GPU Compute Untile (BB_GPU_UNTILE) + adaptive 1+1 P-core topology
"""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BB = Path("/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native")
RUNTIME = BB / "bloodborne-runtime"
RECOMP = BB / "bloodborne-recomp"


def read(p: Path) -> str:
    return p.read_text(encoding="utf-8", errors="replace")


class HostV070Contract(unittest.TestCase):
    def test_version_and_roadmap(self) -> None:
        v = read(ROOT / "VERSION").strip()
        self.assertTrue(v.startswith(("0.7.0", "0.8.0", "0.8.1")), f"expected 0.7.0*/0.8.0*/0.8.1*, got {v}")
        roadmap = ROOT / "docs" / "ROADMAP_v0.7_v0.8.md"
        self.assertTrue(roadmap.exists())
        txt = read(roadmap)
        self.assertIn("v0.7.0", txt)
        self.assertIn("v0.8.0", txt)

    def test_m1_native_aot_boot_and_hud_badge(self) -> None:
        main = read(ROOT / "container" / "main.m")
        self.assertIn("BB_ZERO_JIT_BAKED", main)
        hud = read(ROOT / "container" / "unified_hud.m")
        self.assertTrue("NATIVE AOT" in hud or "纯原生 AOT" in hud)


@unittest.skipUnless(RUNTIME.exists(), "bloodborne-runtime checkout not present")
class RuntimeV070Contract(unittest.TestCase):
    def test_m1_rcapi_v5_baked_hooks(self) -> None:
        rc_h = read(RUNTIME / "bbcpu" / "src" / "recomp" / "rc.h")
        self.assertIn("#define BB_RECOMP_API_VERSION 5u", rc_h)
        self.assertIn("live_ptr[64]", rc_h)
        self.assertIn("mid_hook", rc_h)
        bbcpu_h = read(RUNTIME / "bbcpu" / "src" / "cpu" / "bbcpu.h")
        self.assertIn("bbcpu_zero_jit_baked_enabled", bbcpu_h)
        self.assertIn("bbcpu_recomp_set_rc_hook_with_orig", bbcpu_h)
        self.assertIn("bbcpu_recomp_get_orig_rc", bbcpu_h)

    def test_m2_fastpath_hle_fallback(self) -> None:
        hle = read(RUNTIME / "src" / "runtime_hle.c")
        for needle in ("BB_HLE_FALLBACK", "0x0441420", "0x26addc0", "0x26cfcf0",
                       "rc_hk_freelist_alloc_fast", "rc_gnm_suballoc_fast", "rc_gx_flush_empty_fast"):
            self.assertIn(needle, hle)

    def test_m3_wwise_vdsp_and_audio_qos(self) -> None:
        hle = read(RUNTIME / "src" / "runtime_hle.c")
        self.assertIn("<Accelerate/Accelerate.h>", hle)
        self.assertIn("BB_HLE_AUDIO", hle)
        self.assertIn("0x0e11460", hle)
        self.assertIn("0x0d84120", hle)
        self.assertIn("vDSP_dotpr", hle)
        self.assertIn("vDSP_vadd", hle)
        # Accelerate must be included before runtime.h to avoid malloc/free macro collision
        self.assertLess(hle.index("<Accelerate/Accelerate.h>"), hle.index('#include "runtime.h"'))
        thr = read(RUNTIME / "src" / "runtime_thread.c")
        self.assertIn("BB_AUDIO_QOS_TIER", thr)
        self.assertIn('"Wwise"', thr)
        self.assertIn('"AK::"', thr)
        self.assertIn('"NGS"', thr)

    def test_m4_sgpr_dirty_cache_and_direct_metal(self) -> None:
        bc_h = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "buffer_cache" / "buffer_cache.h")
        self.assertIn("u64 Generation()", bc_h)
        tc_h = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "texture_cache" / "texture_cache.h")
        self.assertIn("u64 ContentGeneration()", tc_h)
        lv_h = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "amdgpu" / "liverpool.h")
        self.assertIn("sh_user_data_dirty", lv_h)
        rst = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_vulkan" / "vk_rasterizer.cpp")
        self.assertIn("BB_SGPR_DIRTY_CACHE", rst)
        self.assertIn("BufferSetMemo", rst)
        self.assertIn("SgprTextureMemo", rst)
        sched = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_vulkan" / "vk_scheduler.cpp")
        self.assertIn("BB_DIRECT_METAL", sched)
        self.assertIn("DirectMetalEnabled", sched)
        mtl_h = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_metal" / "mtl_frame.h")
        self.assertIn("struct DescriptorTable", mtl_h)
        mtl_rec = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_metal" / "mtl_recorder.mm")
        self.assertIn("scheduler.IsInlineDirect()", mtl_rec)

    def test_m6_gpu_untile_and_adaptive_topology(self) -> None:
        untile_h = RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_metal" / "mtl_untile.h"
        untile_mm = RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_metal" / "mtl_untile.mm"
        self.assertTrue(untile_h.exists() and untile_mm.exists())
        self.assertIn("BB_GPU_UNTILE", read(untile_mm))
        tm = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "texture_cache" / "tile_manager.cpp")
        self.assertIn("MetalUntile::Enabled()", tm)
        self.assertIn("NativeUntile(", tm)
        thr = read(RUNTIME / "src" / "runtime_thread.c")
        self.assertIn("hw.perflevel0.physicalcpu", thr)
        self.assertIn("BB_TOPOLOGY_1PLUS1", thr)
        self.assertIn("BB_WORKER_QOS_TIER", thr)


@unittest.skipUnless(RECOMP.exists(), "bloodborne-recomp checkout not present")
class RecompV070Contract(unittest.TestCase):
    def test_m5_leaf_inlining_and_preserve_none(self) -> None:
        src = read(RECOMP / "tools" / "recomp" / "bbrecomp.c")
        for needle in (
            "collect_inline_leaves", "kHookBlacklist", "cur_rsp_adj",
            "BB_RC_FAST_ABI", "BB_RECOMP_NO_INLINE", "BB_RECOMP_NO_FAST_ABI",
            "inlined calls:",
        ):
            self.assertIn(needle, src)
        rc_h = read(RUNTIME / "bbcpu" / "src" / "recomp" / "rc.h")
        self.assertIn("preserve_none", rc_h)
        self.assertEqual(read(RECOMP / "tools" / "recomp" / "bbcpu_api").strip(), "5")


if __name__ == "__main__":
    unittest.main()

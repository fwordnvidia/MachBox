#!/usr/bin/env python3
"""MachBox v0.6.0 contract tests: atomic librecomp swap, silent bbcpu stats, Core.Res QoS tier,
built-in direct RcFn HLE hooks (zlib -lz, memcpy, DL::SpinLock, Havok math), bbcpu fast rc_cond
& indirect-call inline cache, bbrecomp v2 mnemonics, 32-bit MetalFX scene path (BB_SCENE_32BIT),
and widened host-copy table. Source checks on sibling BB repos skip cleanly when absent."""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BB = Path("/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native")
RUNTIME = BB / "bloodborne-runtime"
RECOMP = BB / "bloodborne-recomp"


def read(p: Path) -> str:
    return p.read_text(encoding="utf-8", errors="replace")


class HostContract(unittest.TestCase):
    def test_version_is_060(self) -> None:
        v = read(ROOT / "VERSION").strip()
        self.assertTrue(v.startswith("0.6.0") or v.startswith("0.7.0") or v.startswith("0.8.0"), v)

    def test_atomic_install_is_name_agnostic(self) -> None:
        main = read(ROOT / "container" / "main.m")
        body = main[main.index("static void MCMainAtomicInstallRunners"):]
        body = body[: body.index("MCRedactDyldPaths")]
        self.assertIn('".machbox-new"', body)
        self.assertIn("rename(src, dst)", body)
        self.assertIn("atomic runner install %s", body)
        self.assertNotIn("libBloodborneEngine", body)

    def test_presign_handles_large_dylib_streaming(self) -> None:
        sh = read(ROOT / "tools" / "presign_bb_runner.sh")
        self.assertIn("codesign", sh)
        self.assertIn("librecomp", sh)

    def test_phase3_global_keepalive_and_utun_v4_priority(self) -> None:
        main = read(ROOT / "container" / "main.m")
        self.assertIn("UIApplicationDidBecomeActiveNotification", main)
        self.assertIn("applicationDidBecomeActive:", main)
        self.assertGreaterEqual(main.count("idleTimerDisabled = YES"), 6)
        jit = read(ROOT / "container" / "builtin_jit.m")
        self.assertIn("mc_utun_pick_loopback_index", jit)
        utun_h = read(ROOT / "container" / "builtin_jit_utun.h")
        self.assertIn("mc_utun_is_proxy_fakeip_v4", utun_h)
        self.assertIn("mc_utun_is_cgnat_v4", utun_h)


@unittest.skipUnless(RUNTIME.exists(), "bloodborne-runtime checkout not present")
class RuntimeContract(unittest.TestCase):
    def test_recompiled_stats_silent_by_default(self) -> None:
        src = read(RUNTIME / "bbcpu" / "src" / "cpu" / "recomp.c")
        self.assertIn("recomp_stats_verbose", src)
        self.assertIn('getenv("BB_JIT_STATS")', src)
        report = src[src.index("static void *report("):]
        report = report[: report.index("\n}\n")]
        self.assertIn("if (recomp_stats_verbose())", report)
        self.assertIn("count_targets() && recomp_stats_verbose()", report)
        self.assertIn("recomp_last_translator_cps", report)

    def test_core_res_threads_stay_on_utility_tier(self) -> None:
        src = read(RUNTIME / "src" / "runtime_thread.c")
        fn = src[src.index("static int runtime_qos_tier"):]
        fn = fn[: fn.index("\n}\n")]
        self.assertIn('strstr(name,"Core.Res")', fn)
        self.assertIn("BB_RES_QOS_TIER", fn)
        self.assertLess(fn.index("Core.Res"), fn.index("GXWorker"))
        self.assertRegex(fn, r"\?\s*2\s*:\s*3")

    def test_builtin_hle_hooks_wired(self) -> None:
        hle = read(RUNTIME / "src" / "runtime_hle.c")
        for needle in (
            "0x2067aa0", "0x2067900", "0x2067850", "0x2067ac0", "0x20697c0",
            "0x261e1d0", "0x261e670", "0x261a1b0", "0x261ac20", "0x261ada0",
            "0x261af30", "0x261b0a0", "0x207f880", "0x207f8c0", "0x043b7e0",
            "0x0429b00", "0x21b8710", "rc_fd4_job_run_and_wait", "BB_HLE_JOB",
            "inflateInit2_", "inflateReset", "inflateEnd",
            "runtime_memory_prepare_cpu_write", "runtime_memory_note_cpu_write",
            "bbcpu_recomp_set_rc_hook",
        ):
            self.assertIn(needle, hle)
        probe = read(RUNTIME / "src" / "probe.c")
        self.assertLess(probe.index("runtime_hle_load("), probe.index("bbcpu_recomp_load("))

    def test_phase2_memory_and_clock_fast_paths(self) -> None:
        rt_c = read(RUNTIME / "src" / "runtime.c")
        self.assertIn('getenv("BB_MEM_STATS")', rt_c)
        self.assertIn("note_memory_call()", rt_c)
        kern = read(RUNTIME / "src" / "runtime_kernel.c")
        self.assertIn("cntvct_el0", kern)
        self.assertIn("cntfrq_el0", kern)
        hdr = read(RUNTIME / "src" / "runtime.h")
        self.assertIn("cntvct_el0", hdr)

    def test_bbcpu_fast_rc_cond_and_inline_cache(self) -> None:
        rc_h = read(RUNTIME / "bbcpu" / "src" / "recomp" / "rc.h")
        fn = rc_h[rc_h.index("static inline int rc_cond("):]
        fn = fn[: fn.index("\n}\n")]
        self.assertNotIn("rc_flags(", fn, "rc_cond must compute only required condition bits")
        self.assertIn("__builtin_parity", fn)
        recomp_c = read(RUNTIME / "bbcpu" / "src" / "cpu" / "recomp.c")
        self.assertIn("RC_IC_SLOTS", recomp_c)
        self.assertIn("bbcpu_recomp_set_rc_hook", recomp_c)
        self.assertIn("bbcpu_recomp_snapshot", recomp_c)

    def test_scene_32bit_metalfx_path(self) -> None:
        h = read(RUNTIME / "gpu" / "shim" / "bbport_metalfx.h")
        mm = read(RUNTIME / "gpu" / "shim" / "bbport_metalfx.mm")
        up = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_vulkan" / "vk_temporal_upscaler.cpp")
        self.assertIn("Rg11b10Float", h)
        self.assertIn("MTLPixelFormatRG11B10Float", mm)
        self.assertIn("falling back to RGBA16Float", mm)
        self.assertIn('getenv("BB_SCENE_32BIT")', up)
        self.assertIn("eB10G11R11UfloatPack32", up)

    def test_host_copy_check_fast_path_and_widened_slots(self) -> None:
        d = RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_vulkan"
        cpp, hdr = read(d / "vk_scheduler.cpp"), read(d / "vk_scheduler.h")
        self.assertIn("std::atomic<bool> host_copy_any_pending", hdr)
        self.assertIn("HostCopySlots = 8192", hdr)
        self.assertIn("HostCopyMaxGranules = 256", cpp)
        pending = cpp[cpp.index("bool Scheduler::HostCopiesPendingFor"):]
        pending = pending[: pending.index("\n}\n")]
        self.assertLess(pending.index("host_copy_any_pending.load"), pending.index("scoped_lock"))
        note = cpp[cpp.index("void Scheduler::NoteHostCopySource(u64 address, u64 size, u64 copy_seq"):]
        note = note[: note.index("\n}\n")]
        self.assertIn("host_copy_any_pending.store(true", note)
        self.assertRegex(cpp, r"host_copy_any_pending\.store\(false")

    def test_phase3_host_copy_seq_and_work_helping(self) -> None:
        d = RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_vulkan"
        cpp, hdr = read(d / "vk_scheduler.cpp"), read(d / "vk_scheduler.h")
        self.assertIn("HostCopiesPendingSeqFor", hdr)
        self.assertIn("WaitHostCopiesUpTo", hdr)
        # v0.7.0-fix3 (Fix A): work-stealing HostCopyTask removed to prevent out-of-order
        # concurrent writes tearing float words; sequence counters must be atomic.
        self.assertNotIn("HostCopyTask", hdr)
        self.assertNotIn("ExecuteHostCopyTask", cpp)
        self.assertIn("std::atomic<u64> host_copies_issued", hdr)
        self.assertIn("std::atomic<u64> host_copy_source_seq", hdr)
        self.assertIn("BB_FAST_HOST_COPY", cpp)
        bc = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "buffer_cache" / "buffer_cache.cpp")
        self.assertIn("BB_INLINE_HOST_COPY_KB", bc)
        self.assertIn("RecordHostCopySeq", bc)

    def test_phase3_cb_coalescing_and_vkrecorder_dirty_bitmask(self) -> None:
        layer = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_metal" / "mtl_vk_layer.mm")
        for needle in ("BB_COALESCE_CB", "CommitCoalescedLocked", "AttachCombinedCompletionHandler",
                       "FlushCoalesced", "TakeCommittedCommandBuffers"):
            self.assertIn(needle, layer)
        frame_h = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_metal" / "mtl_frame.h")
        frame_mm = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_metal" / "mtl_frame.mm")
        self.assertIn("buffers[3]", frame_h)
        self.assertIn("ResidencyDedup", frame_h)
        self.assertIn("bound_desc_gen[si]", frame_mm)
        self.assertIn("setBufferOffset:offset atIndex:index", frame_mm)
        self.assertIn("ReturnScratchBuffers", frame_mm)

    def test_phase3_neon_helpers_in_rc_h(self) -> None:
        rc_h = read(RUNTIME / "bbcpu" / "src" / "recomp" / "rc.h")
        for needle in ("#include <arm_neon.h>", "rc_vzero", "rc_vminps", "rc_vmaxps",
                       "vbslq_f32", "vbicq_u64", "rc_vshufps", "rc_vunpcklps"):
            self.assertIn(needle, rc_h)

    def test_bridge_abi_unchanged(self) -> None:
        exports = read(RUNTIME / "ios" / "machbox_bridge" / "exports.txt")
        names = [l for l in exports.splitlines() if l.strip().startswith("_bb_machbox_")]
        self.assertEqual(len(names), 20)
        self.assertIn("_bb_machbox_set_cas_sharpen", names)
        host_h = read(ROOT / "container" / "include" / "bb_machbox_bridge.h")
        rt_h = read(RUNTIME / "ios" / "machbox_bridge" / "bb_machbox_bridge.h")
        self.assertEqual(host_h, rt_h)


@unittest.skipUnless(RECOMP.exists(), "bloodborne-recomp checkout not present")
class RecompContract(unittest.TestCase):
    def test_v2_mnemonics_and_sdkless_memmove(self) -> None:
        src = read(RECOMP / "tools" / "recomp" / "bbrecomp.c")
        for m in ("M(RDTSCP)", "M(MOVDDUP)", "M(VMOVDDUP)", "M(CVTPD2PS)", "M(VCVTPD2PS)",
                  "M(CVTPS2PD)", "M(VCVTPS2PD)", "M(PSADBW)", "M(VPSADBW)"):
            self.assertIn(m, src)
        str_h = read(RECOMP / "tools" / "recomp" / "sdkless" / "string.h")
        self.assertIn("memmove", str_h)

    def test_phase3_dead_flags_and_neon_wiring(self) -> None:
        src = read(RECOMP / "tools" / "recomp" / "bbrecomp.c")
        for needle in ("FLIVE_CF", "FLIVE_REST", "compute_flag_liveness", "dead_flags_pruned",
                       "BB_DEAD_FLAGS", "rc_vzero(&xmm[", "rc_vaddps", "rc_vminps", "rc_vandn",
                       "rc_vshufps", "retry_all_live"):
            self.assertIn(needle, src)


class Phase4Contract(unittest.TestCase):
    def test_8gb_pool_policy_and_cross_repo_sync(self) -> None:
        host_hdr = read(ROOT / "container" / "include" / "bb_bridge_env_policy.h")
        for needle in (
            'setenv("BB_POOL_PIECE_MB", "64", 0);',
            'setenv("BB_POOL_BUDGET_MB", "3584", 0);',
            'setenv("BB_GC_BUDGET_MB", "6400", 0);',
            'setenv("BB_POOL_PIECE_MB", "16", 0);',
            'setenv("BB_POOL_BUDGET_MB", "3072", 0);',
            "pool_avail >= BB_BRIDGE_LOW_WS_THRESHOLD_BYTES",
        ):
            self.assertIn(needle, host_hdr)
        rt_hdr_path = RUNTIME / "ios" / "machbox_bridge" / "bb_bridge_env_policy.h"
        if rt_hdr_path.exists():
            self.assertEqual(host_hdr, read(rt_hdr_path))

    def test_staged_pairing_auto_import_and_legacy_purge(self) -> None:
        jit_h = read(ROOT / "container" / "builtin_jit.h")
        jit_m = read(ROOT / "container" / "builtin_jit.m")
        main_m = read(ROOT / "container" / "main.m")
        self.assertIn("MCBuiltinJITImportStagedPairingIfPresent", jit_h)
        for needle in (
            "mc_is_legacy_lockdown_plist",
            "MCKeychainClearJitPairingData()",
            'dict[@"public_key"]',
            'dict[@"DeviceCertificate"]',
            "purged incompatible legacy Lockdown pairing",
        ):
            self.assertIn(needle, jit_m)
        self.assertGreaterEqual(main_m.count("MCBuiltinJITImportStagedPairingIfPresent()"), 2)

    def test_ipad_golden_defaults_and_boot_profiler(self) -> None:
        bb = read(ROOT / "container" / "bb_hud_overlay.m")
        self.assertIn("outProfile->fps_limit = 30;", bb)
        self.assertIn("outProfile->touch_controls = isPad ? 0 : 1;", bb)
        self.assertIn("isPad ? BBProfilePresetBal1080 : BBProfilePresetLow1080", bb)
        self.assertIn("outProfile->metalfx_fi = 0;", bb)
        main_m = read(ROOT / "container" / "main.m")
        self.assertIn("[BB_BOOT_PROF] dlopen_engine_ok=", main_m)
        self.assertIn("[BB_BOOT_PROF] preload_recomp_ok=", main_m)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""MachBox v0.6.0 phase-1 contract tests: atomic librecomp swap, silent bbcpu stats, Core.Res QoS
tier, lock-free host-copy fast path.  Source checks on the sibling BB repos are skipped when the
checkouts are not present (CI / public clones)."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BB = Path("/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native")
RUNTIME = BB / "bloodborne-runtime"


def read(p: Path) -> str:
    return p.read_text(encoding="utf-8", errors="replace")


class HostContract(unittest.TestCase):
    def test_version_is_060(self) -> None:
        self.assertTrue(read(ROOT / "VERSION").strip().startswith("0.6.0"))

    def test_atomic_install_is_name_agnostic(self) -> None:
        """Any lib*.machbox-new (libBloodborneEngine and the 311 MiB librecomp) is renamed to a
        new inode before dlopen, with a log line per file."""
        main = read(ROOT / "container" / "main.m")
        body = main[main.index("static void MCMainAtomicInstallRunners"):]
        body = body[: body.index("MCRedactDyldPaths")]
        self.assertIn('".machbox-new"', body)
        self.assertIn("rename(src, dst)", body)
        self.assertIn("atomic runner install %s", body)
        self.assertNotIn("libBloodborneEngine", body, "installer must not special-case one dylib")

    def test_presign_handles_large_dylib_streaming(self) -> None:
        sh = read(ROOT / "tools" / "presign_bb_runner.sh")
        self.assertIn("codesign", sh)
        self.assertIn("librecomp", sh)


@unittest.skipUnless(RUNTIME.exists(), "bloodborne-runtime checkout not present")
class RuntimeContract(unittest.TestCase):
    def test_recompiled_stats_silent_by_default(self) -> None:
        src = read(RUNTIME / "bbcpu" / "src" / "cpu" / "recomp.c")
        self.assertIn("recomp_stats_verbose", src)
        self.assertIn('getenv("BB_JIT_STATS")', src)
        # Every periodic printf inside report() is behind the verbose switch.
        report = src[src.index("static void *report("):]
        report = report[: report.index("\n}\n")]
        self.assertIn("if (recomp_stats_verbose())", report)
        self.assertIn("count_targets() && recomp_stats_verbose()", report)
        # The HUD's translator-rate counter is still maintained unconditionally.
        self.assertIn("recomp_last_translator_cps", report)

    def test_core_res_threads_stay_on_utility_tier(self) -> None:
        src = read(RUNTIME / "src" / "runtime_thread.c")
        fn = src[src.index("static int runtime_qos_tier"):]
        fn = fn[: fn.index("\n}\n")]
        self.assertIn('strstr(name,"Core.Res")', fn)
        self.assertIn("BB_RES_QOS_TIER", fn)
        self.assertLess(fn.index("Core.Res"), fn.index("GXWorker"))
        # Tier 3 is the default answer for the streaming threads.
        self.assertRegex(fn, r"\?\s*2\s*:\s*3")

    def test_host_copy_check_has_lock_free_fast_path(self) -> None:
        d = RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_vulkan"
        cpp, hdr = read(d / "vk_scheduler.cpp"), read(d / "vk_scheduler.h")
        self.assertIn("std::atomic<bool> host_copy_any_pending", hdr)
        pending = cpp[cpp.index("bool Scheduler::HostCopiesPendingFor"):]
        pending = pending[: pending.index("\n}\n")]
        self.assertLess(pending.index("host_copy_any_pending.load"), pending.index("scoped_lock"))
        note = cpp[cpp.index("void Scheduler::NoteHostCopySource"):]
        note = note[: note.index("\n}\n")]
        self.assertIn("host_copy_any_pending.store(true", note)
        self.assertRegex(cpp, r"host_copy_any_pending\.store\(false")

    def test_bridge_abi_unchanged(self) -> None:
        exports = read(RUNTIME / "ios" / "machbox_bridge" / "exports.txt")
        names = [l for l in exports.splitlines() if l.strip().startswith("_bb_machbox_")]
        self.assertEqual(len(names), 19)
        host_h = read(ROOT / "container" / "include" / "bb_machbox_bridge.h")
        rt_h = read(RUNTIME / "ios" / "machbox_bridge" / "bb_machbox_bridge.h")
        self.assertEqual(host_h, rt_h)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Contract tests for v0.7.0-fix4: same-PID BOOT_MODE_BB direct launch and Pure Static default."""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class SamePidBBTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.main = (ROOT / "container" / "main.m").read_text(encoding="utf-8")
        cls.hud = (ROOT / "container" / "bb_hud_overlay.m").read_text(encoding="utf-8")
        cls.doctor = (ROOT / "tools" / "machbox_doctor.py").read_text(encoding="utf-8")

    def test_early_bb_va_reserved_and_released_per_engine(self) -> None:
        self.assertIn("0x7000000000ULL", self.main)
        self.assertIn("0x180000000ULL", self.main)
        self.assertIn("VM_PROT_NONE", self.main)
        self.assertIn("MCReserveHostEarlyBBVA();", self.main)
        # Released for ARM & x86 same-PID launches and right before BB dlopen.
        arm = self.main[self.main.index("- (void)launchArmInCurrentPIDForGame:"):]
        arm = arm[: arm.index("- (void)launchBBInCurrentPIDForGame:")]
        x86 = self.main[self.main.index("- (void)launchX86InCurrentPIDForGame:"):]
        x86 = x86[: x86.index("- (void)teardownLauncherForSamePIDLaunch:")]
        self.assertIn("MCReleaseHostEarlyBBVA();", arm)
        self.assertIn("MCReleaseHostEarlyBBVA();", x86)
        loader_start = self.main.index("static BOOL MCBBLoadEngineAndPreloadRecomp(const char *home,\n                                           BOOL releaseEarlyBBVA,\n                                           BOOL *outVaFailed,\n                                           char *outErr,\n                                           size_t outErrLen) {")
        loader = self.main[loader_start:]
        loader = loader[: loader.index("static void MCBBPopulateLaunchConfig(")]
        self.assertLess(loader.index("MCReleaseHostEarlyBBVA();"), loader.index("dlopen(enginePath"))

    def test_same_pid_bb_route_and_cold_boot_fallback(self) -> None:
        bb = self.main[self.main.index("- (void)launchBBInCurrentPIDForGame:"):]
        bb = bb[: bb.index("- (void)launchGame:")]
        self.assertIn("MCBBLoadEngineAndPreloadRecomp(home, YES, &vaFailed", bb)
        self.assertIn("MCBBPopulateLaunchConfig(home);", bb)
        self.assertIn("armColdBootForGame:g", bb)
        self.assertIn("startBBGameSequenceIfNeededOnScene:ws", bb)
        lg = self.main[self.main.index("- (void)launchGame:"):]
        lg = lg[: lg.index("syncThenLaunch")]
        self.assertIn("launchBBInCurrentPIDForGame:g", lg)

    def test_default_cpu_mode_is_pure_static(self) -> None:
        fn = self.hud[self.hud.index("void BBMachBoxLoadProfile("):]
        fn = fn[: fn.index("NSData *raw =")]
        self.assertIn("outProfile->cpu_mode = BBProfileCpuModePureStatic;", fn)
        self.assertNotIn("outProfile->cpu_mode = BBProfileCpuModeAutoJIT;", fn)
        # Explicit saved auto_jit still parses correctly.
        parser = self.hud[self.hud.index('if ([dict[@"cpu_mode"] isKindOfClass:NSString.class])'):]
        parser = parser[: parser.index('if ([dict[@"aspect_mode"]')]
        self.assertIn("outProfile->cpu_mode = BBProfileCpuModeAutoJIT;", parser)
        self.assertIn("纯静态 AOT (零等待免VPN)", self.hud)

    def test_doctor_checks_bb_launch_symmetry(self) -> None:
        self.assertIn("has_same_pid_bb", self.doctor)
        self.assertIn("has_bb_early_va", self.doctor)
        self.assertIn("has_bb_shared_loader", self.doctor)


if __name__ == "__main__":
    unittest.main()

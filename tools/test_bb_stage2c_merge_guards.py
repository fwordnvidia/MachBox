#!/usr/bin/env python3
"""Regression guards for BOOT_MODE_BB (Stage 2C.2) integration into MachBox v0.4.0."""
from __future__ import annotations

import os
import re
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def read_text(rel: str) -> str:
    with open(os.path.join(ROOT, rel), "r", encoding="utf-8") as f:
        return f.read()


class TestBBStage2CMergeGuards(unittest.TestCase):
    def test_no_vpn_stop_or_network_extension_in_builtin_jit_and_build(self) -> None:
        h_txt = read_text("container/builtin_jit.h")
        m_txt = read_text("container/builtin_jit.m")
        build_txt = read_text("tools/build_container.py")

        forbidden = (
            "ensureLoopbackVPNReadyForJITActivationWithCompletion",
            "stopLoopbackVPNAfterJITActivationWithCompletion",
            "MCStopVPNManagerDisablingOnDemand",
            "MCPrepareVPNManagerForJITActivation",
            "MCBuiltinJITDisabledOnDemandVPNsKey",
            "NetworkExtension",
        )
        for sym in forbidden:
            self.assertNotIn(sym, h_txt, f"Unexpected VPN symbol {sym} in builtin_jit.h")
            self.assertNotIn(sym, m_txt, f"Unexpected VPN symbol {sym} in builtin_jit.m")
        self.assertNotIn("NetworkExtension", build_txt, "Unexpected NetworkExtension link in build_container.py")

    def test_builtin_jit_main_thread_settled_and_queue_serialization(self) -> None:
        m_txt = read_text("container/builtin_jit.m")
        self.assertIn("@interface MCJITRequestState", m_txt)
        self.assertIn("@property (nonatomic, assign) BOOL settled;", m_txt)
        self.assertIn("- (void)dispatchStatus:", m_txt)
        self.assertIn("- (void)settleRequestState:", m_txt)

        # Ensure activeCalls is never mutated on dispatch_get_main_queue()
        for m in re.finditer(r"dispatch_get_main_queue\(\)[^{]*\{([^}]*)\}", m_txt):
            body = m.group(1)
            self.assertNotIn("activeCalls", body, "activeCalls accessed inside dispatch_get_main_queue block")
            self.assertNotIn(".detached =", body, "detached mutated inside dispatch_get_main_queue block")

        # Ensure retry dispatch_after targets handshakeQueue directly
        self.assertNotRegex(
            m_txt,
            r"enableJITForCurrentProcessAttempt[\s\S]*?dispatch_after\([^;]*dispatch_get_main_queue\(\)",
        )

    def test_main_m_working_set_policy_scoped_to_bb_and_sim_diag(self) -> None:
        main_txt = read_text("container/main.m")
        calls = [m.start() for m in re.finditer(r"bb_bridge_apply_working_set_policy\(\)", main_txt)]
        self.assertEqual(len(calls), 2, f"Expected exactly 2 policy callsites, got {len(calls)}")

        # First callsite must be inside #if TARGET_OS_SIMULATOR BB_SIM_STAGE2C_DIAG
        ctx0 = main_txt[max(0, calls[0] - 250):calls[0]]
        self.assertIn("#if TARGET_OS_SIMULATOR", ctx0)
        self.assertIn("BB_SIM_STAGE2C_DIAG", ctx0)

        # Second callsite must be inside if (gBootMode == BOOT_MODE_BB) before dlopen
        ctx1 = main_txt[max(0, calls[1] - 350):calls[1]]
        self.assertIn("if (gBootMode == BOOT_MODE_BB)", ctx1)

        # Verify resignGame: refuses bb_native to avoid 294 MB librecomp OOM
        resign_m = re.search(r"- \(void\)resignGame:[\s\S]{0,600}", main_txt)
        self.assertIsNotNone(resign_m)
        self.assertIn("bb_native", resign_m.group(0))

    def test_machbox_doctor_forbids_bb_engine_and_recomp_links(self) -> None:
        doc_txt = read_text("tools/machbox_doctor.py")
        m = re.search(r"FORBIDDEN_MAIN_BINARY_LINKS\s*=\s*\(([\s\S]*?)\)", doc_txt)
        self.assertIsNotNone(m)
        block = m.group(1)
        self.assertIn('"libBloodborneEngine"', block)
        self.assertIn('"librecomp"', block)

    def test_presign_bb_runner_atomic_new_inode_flow(self) -> None:
        sh_txt = read_text("tools/presign_bb_runner.sh")
        self.assertIn(".presign.", sh_txt)
        self.assertIn('cp -p "$target" "$tmp_target"', sh_txt)
        self.assertIn('"$SIGN_BIN" "$tmp_target"', sh_txt)
        self.assertIn('mv -f "$tmp_target" "$target"', sh_txt)
        self.assertNotIn('"$SIGN_BIN" "$target"', sh_txt)


if __name__ == "__main__":
    unittest.main(verbosity=2)

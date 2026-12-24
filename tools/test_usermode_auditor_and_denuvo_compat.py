#!/usr/bin/env python3
"""Host-only regression tests for Stage 1 usermode_auditor & Stage 2 DenuvoCompat."""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class UserModeAuditorAndDenuvoCompatTests(unittest.TestCase):
    def test_usermode_auditor_has_all_five_detectors_and_zero_overhead_guard(self) -> None:
        h = (ROOT / "container" / "usermode_auditor.h").read_text(encoding="utf-8")
        m = (ROOT / "container" / "usermode_auditor.m").read_text(encoding="utf-8")
        main_m = (ROOT / "container" / "main.m").read_text(encoding="utf-8")
        self.assertIn("MC_USERMODE_AUDIT_SCENARIO", main_m)
        for token in (
            "scanLayoutAndClippingInWindow:",
            "scanErrorAndMojibakeInWindow:",
            "verifyHitTestAndTapControl:",
            "RETAIN_CYCLE",
            "DEAD_TAP",
            "CLIPPED_TEXT",
            "DEAD_JUMP_BUTTON",
            "KEYBOARD_OCCLUSION",
            "REAL_CONTROL_PERSISTENCE",
            "real_control_persistence_reopen",
            "journey_a",
            "journey_b",
            "journey_c",
            "journey_d",
            "journey_e",
            "journey_f",
        ):
            self.assertIn(token, h + m)

    def test_denuvo_pe_detector_and_dynamic_va_window_policy(self) -> None:
        va = (ROOT / "container" / "madeira_va_policy.h").read_text(encoding="utf-8")
        ins = (ROOT / "crates" / "machbox-core" / "src" / "inspector.rs").read_text(encoding="utf-8")
        adv = (ROOT / "crates" / "machbox-core" / "src" / "offline_port_advisor.rs").read_text(encoding="utf-8")
        self.assertIn("madeira_denuvo_recommended_window_mb", va)
        self.assertIn("1536ULL", va)
        self.assertIn("768ULL", va)
        self.assertIn('drm_profile = "denuvo_x64"', ins)
        self.assertIn("pe_size_of_image_mb", ins)
        self.assertIn("X86DenuvoCompat", adv)
        self.assertIn("x86_denuvo_compat", adv)

    def test_encrypted_app_ticket_1030_1031_and_bridge_exports(self) -> None:
        proto = (ROOT / "crates" / "machbox-core" / "src" / "steam" / "proto.rs").read_text(encoding="utf-8")
        cm = (ROOT / "crates" / "machbox-core" / "src" / "steam" / "cm.rs").read_text(encoding="utf-8")
        sc = (ROOT / "tools" / "steam_bridge" / "steamclient64.c").read_text(encoding="utf-8")
        self.assertIn("EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET: u32 = 1030", proto)
        self.assertIn("EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET_RESPONSE: u32 = 1031", proto)
        self.assertIn("pub async fn request_encrypted_app_ticket", cm)
        self.assertIn("mb_user_RequestEncryptedAppTicket", sc)
        self.assertIn("mb_user_GetEncryptedAppTicket", sc)
        self.assertIn("m_iCallback = 154", sc)

    def test_wine_ntdll_antidebug_and_hwfp_denuvo_vault_wiring(self) -> None:
        patch_note = (ROOT / "patches" / "madeira_denuvo_ntdll_antidebug.patch").read_text(encoding="utf-8")
        plugin = (ROOT / "container" / "madeira_full_plugin.mm").read_text(encoding="utf-8")
        sv = (ROOT / "crates" / "machbox-core" / "src" / "save_vault.rs").read_text(encoding="utf-8")
        self.assertIn("@@", patch_note)
        self.assertIn("machbox_denuvo_anti_debug_active", patch_note)
        self.assertIn("ThreadHideFromDebugger", patch_note)
        self.assertIn("FEX_SMCCHECKS", plugin)
        self.assertIn("machbox_denuvo_derive_hwfp_json", plugin)
        self.assertIn("machbox_denuvo_vault_restore_json", plugin)
        self.assertIn("machbox_free_string", plugin)
        self.assertIn("pub fn derive_windows_hw_fingerprint", sv)
        self.assertIn("pub fn backup_denuvo_tokens", sv)
        self.assertIn("pub fn restore_denuvo_tokens_if_missing", sv)

    def test_desktop_has_zero_gpl_references(self) -> None:
        desktop = ROOT / "desktop"
        forbidden = ("upstream/madeira", "libMadeiraEngine", "steam_bridge", "madeira-dock")
        for p in desktop.rglob("*"):
            if not p.is_file() or p.suffix not in (".rs", ".ts", ".tsx", ".js", ".json", ".toml"):
                continue
            txt = p.read_text(encoding="utf-8", errors="ignore")
            for f in forbidden:
                self.assertNotIn(f, txt, f"{p} contains forbidden GPL reference {f}")


if __name__ == "__main__":
    unittest.main()

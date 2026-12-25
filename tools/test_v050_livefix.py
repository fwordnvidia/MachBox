#!/usr/bin/env python3
"""Live-fix contract tests (2026-12-19):
  * BB dlopen failure is logged raw and redacted in the alert, and staged runner
    updates are installed by atomic rename (new inode, valid signature);
  * csops/CS_DEBUGGED is checked first, and loopback utun detection accepts
    local loopback VPNs (exact/subnet/private/p2p/running/up, IPv4 or IPv6);
  * the offline Steam identity bridge is a same-process steam_api64.dll proxy.
"""
from __future__ import annotations

import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class LiveFixTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.main = (ROOT / "container" / "main.m").read_text()
        cls.unified = (ROOT / "container" / "unified_hud.m").read_text()
        cls.builtin = (ROOT / "container" / "builtin_jit.m").read_text()
        cls.probe = (ROOT / "container" / "jit_probe.c").read_text()
        cls.plugin = (ROOT / "container" / "madeira_full_plugin.mm").read_text()

    def test_jit_diagnostics_log_csops_and_all_interfaces(self) -> None:
        self.assertIn("machbox_csops_flags_diag(&rc, &e)", self.main)
        self.assertIn('"[JITDIAG] pid=%d csops_rc=%d errno=%d flags=0x%08x CS_DEBUGGED=%d jit_enabled=%d\\n"', self.main)
        self.assertIn('"if name=%s flags=0x%08x family=%d addr=%s\\n"', self.main)
        self.assertIn("Documents/jit_diag.log", self.main)
        self.assertIn("MCBuiltinJITHasActiveLoopbackUtun(&utunIf)", self.main)
        # The BB path checks an already-debugged process (CS_DEBUGGED) before any
        # saved pure_static preset or auto handshake, and overrides the preset.
        bb = self.main.index("if (gBootMode == BOOT_MODE_BB)")
        debugged = self.main.index("const BOOL csDebugged = machbox_is_jit_enabled();", bb)
        force = self.main.index("const BOOL forceStatic =", debugged)
        auto = self.main.index("BOOL canTryBuiltin", force)
        self.assertLess(debugged, force)
        self.assertLess(force, auto)
        self.assertIn("CS_DEBUGGED=1 overrides saved pure_static preset -> HYBRID JIT", self.main)
        self.assertIn("uint32_t machbox_csops_flags_diag(int *out_rc, int *out_errno)", self.probe)
        self.assertIn("MACHBOX_CS_DEBUGGED", self.probe)

    def test_utun_detection_accepts_real_local_loopback_candidates(self) -> None:
        utun_h = (ROOT / "container" / "builtin_jit_utun.h").read_text()
        for needle in ("utun", "ipsec", "ppp", "IFF_UP", "AF_INET",
                       "0xC6120000u", "0x64400000u", "0x0A070000u", "0xAC120000u"):
            self.assertIn(needle, utun_h)
        # v0.7.0-fix4: Shadowrocket 198.18.0.0/15, Tailscale 100.64.0.0/10, and blind
        # p2p/running/up fallbacks must NOT be picked as StikJIT loopback tunnels.
        self.assertNotIn("pointToPointMatch", self.builtin)
        self.assertNotIn("runningMatch", self.builtin)
        self.assertNotIn("privateMatch", self.builtin)
        self.assertIn("mc_utun_pick_loopback_index", self.builtin)

    def test_dlopen_error_redaction_and_full_raw_log(self) -> None:
        self.assertIn("static NSString *MCRedactDyldPaths(NSString *s)", self.main)
        self.assertIn("withTemplate:@\"<Sandbox>/\"", self.main)
        self.assertIn("bb_dlopen_error.txt", self.main)
        self.assertIn("raw_dlerror:", self.main)
        self.assertIn("[BOOT_MODE_BB] full dlerror:", self.main)
        self.assertIn("static char gBBEarlyBootErr[1536]", self.main)

    def test_atomic_runner_install_new_inode(self) -> None:
        self.assertIn("static void MCMainAtomicInstallRunners(const char *home)", self.main)
        self.assertIn('".machbox-new"', self.main)
        self.assertIn("rename(src, dst)", self.main)
        self.assertIn("runner_install.log", self.main)
        # Must run before the BB dlopen branch.
        self.assertLess(self.main.index("MCMainAtomicInstallRunners(home);"),
                        self.main.index("if (gBootMode == BOOT_MODE_BB) {", self.main.index("int main(")))

    def test_same_process_proxy_and_no_boot_exe_redirect(self) -> None:
        self.assertIn('getenv("MC_AUTO_OPEN_STEAM")', self.main)
        self.assertIn("[strong openSteamStore]", self.main)
        self.assertIn("MACHBOX_STEAM_API_PROXY", self.plugin)
        self.assertIn("MCMadeiraAtomicReplaceFile(bridgeProxySrc, apiPath)", self.plugin)
        self.assertIn("steam_api64_orig.dll", self.plugin)
        self.assertNotIn("MADEIRA_EXE\\\", \\\"C:\\\\Program Files (x86)\\\\Steam\\\\machbox_steam_boot.exe", self.plugin)
        self.assertIn("static NSString *MCMadeiraReadSteamAppIdFile", self.plugin)
        self.assertIn("MCMadeiraAppIdFromManifestDir(parentDir)", self.plugin)

    def test_hud_reports_runtime_jit_mode_and_auto_confirm_hook(self) -> None:
        self.assertIn("⚡ HYBRID JIT (%u)", self.unified)
        self.assertIn("🛡 PURE STATIC", self.unified)
        self.assertIn("jitActive", self.unified)
        # The old status suffix echoed the saved next-boot preset and could say
        # "纯静态" while the runtime was HYBRID.
        self.assertNotIn("· 本局 %@", self.unified)
        self.assertIn("scheduleAutoConfirmForVC", self.unified)
        self.assertIn('getenv("MC_AUTO_CONFIRM_PAD")', self.unified)
        self.assertIn("[MCGamepadBus shared] setVirtualPadState", self.unified)

    def test_final_bb_engine_uses_machbox_presign_identity(self) -> None:
        engine = ROOT / "build" / "device_v050_workstream_final" / "libBloodborneEngine.dylib"
        if not engine.is_file():
            self.skipTest("final engine not built")
        r = subprocess.run(["codesign", "-dvvv", str(engine)], capture_output=True, text=True)
        out = (r.stdout or "") + (r.stderr or "")
        # The MachBox presigner (tools/presign_bb_runner.sh) signs with the app's
        # identifier + DER application-identifier/team-identifier entitlements.
        # Plain `codesign` leaves Identifier=<filename>, which AMFI rejects on iOS.
        self.assertIn("Identifier=com.kurosaki.macprobe", out)
        self.assertIn("TeamIdentifier=KJQFM9Q4R2", out)
        self.assertNotIn("Identifier=libBloodborneEngine.v050night2.signed", out)
        self.assertEqual(subprocess.run(["codesign", "-vvv", str(engine)],
                                        capture_output=True).returncode, 0)

    def test_madeira_prebuilt_contains_live_fix_and_highjit(self) -> None:
        dylib = ROOT / "build" / "madeira-prebuilt" / "libMadeiraEngine.dylib"
        if not dylib.is_file():
            self.skipTest("build/madeira-prebuilt not built")
        text = subprocess.run(["strings", "-a", str(dylib)], capture_output=True, text=True).stdout
        self.assertIn("[steam-bridge] same-process proxy", text)
        self.assertIn("steam_bridge_host.log", text)
        self.assertIn("MADEIRA_EXE_WINDOW_MB", text)


if __name__ == "__main__":
    unittest.main()

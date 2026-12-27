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
        bh = (ROOT / "tools" / "machbox_usermode_bughunt.py").read_text(encoding="utf-8")
        self.assertIn("MC_USERMODE_AUDIT_SCENARIO", main_m)
        for token in (
            "scanLayoutAndClippingInWindow:",
            "scanErrorAndMojibakeInWindow:",
            "verifyHitTestAndTapControl:",
            "RETAIN_CYCLE",
            "DEAD_TAP",
            "CLIPPED_TEXT",
            "DEAD_JUMP_BUTTON",
            "REAL_KEYBOARD_USERNAME",
            "becomeFirstResponder",
            "REAL_CONTROL_PERSISTENCE",
            "real_control_persistence_reopen",
            "journey_a",
            "journey_b",
            "journey_c",
            "journey_d",
            "journey_e",
            "journey_f",
        ):
            self.assertIn(token, h + m + bh)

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
        self.assertIn("EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET: u32 = 5526", proto)
        self.assertIn("EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET_RESPONSE: u32 = 5527", proto)
        self.assertIn("pub async fn request_encrypted_app_ticket", cm)
        self.assertIn("mb_user_RequestEncryptedAppTicket", sc)
        self.assertIn("mb_user_GetEncryptedAppTicket", sc)
        self.assertIn("mb_complete_apicall(call_id, 154", sc)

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

    def test_launch_with_usb_jit_parsers_and_script_builder(self) -> None:
        import sys
        sys.path.insert(0, str(ROOT / "tools"))
        import launch_with_usb_jit as uj

        self.assertEqual(
            uj.parse_pid_from_devicectl_json('{"result":{"process":{"processIdentifier":4242}}}'),
            4242,
        )
        self.assertIsNone(uj.parse_pid_from_devicectl_json("{bad json"))
        self.assertEqual(
            uj.parse_pid_from_launch_text("Launched application com.example with pid 9876"),
            9876,
        )
        self.assertEqual(
            uj.parse_running_pid_from_processes("34650 /var/app/MacContainer.app/MacContainer\n", "MacContainer"),
            34650,
        )
        script = uj.build_lldb_attach_detach_script("UDID-1", 1234, "cold-boot")
        self.assertIn("device select UDID-1", script)
        self.assertIn("device process attach --pid 1234", script)
        self.assertIn("proc.Continue()", script)
        self.assertIn("proc.Detach()", script)
        self.assertIn("0xF00D", script)
        self.assertIn("AllocateMemory", script)
        self.assertIn("WriteMemory", script)
        self.assertIn("prepare_memory_region", script)
        self.assertIn("process plugin packet send _M", script)

    def test_stage3_five_ui_and_auditor_bug_fixes(self) -> None:
        steam_ui = (ROOT / "container" / "steam_store_ui.m").read_text(encoding="utf-8")
        ui_comp = (ROOT / "container" / "ui_components.m").read_text(encoding="utf-8")
        cloud = (ROOT / "container" / "cloud_saves.m").read_text(encoding="utf-8")
        hud = (ROOT / "container" / "unified_hud.m").read_text(encoding="utf-8")
        aud = (ROOT / "container" / "usermode_auditor.m").read_text(encoding="utf-8")

        # Bug 1: Journey A targets ControlCenter tabSeg and persisted temporalPassthroughSwitch
        self.assertIn('[modal valueForKey:@"tabSeg"]', aud)
        self.assertIn('[modal valueForKey:@"temporalPassthroughSwitch"]', aud)

        # Bug 2: Steam login scrolls active first responder above real keyboard
        self.assertIn("scrollActiveAuthFieldIntoView", steam_ui)
        self.assertIn("onAuthFieldEditingDidBegin:", steam_ui)

        # Bug 3: SaveVault header compression resistance + gChip sub-row + Bloodborne user/savedata fallback
        self.assertIn("UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal", ui_comp)
        self.assertIn("[gChip.topAnchor constraintEqualToAnchor:hdrTitle.bottomAnchor", ui_comp)
        self.assertIn('@"user/savedata"', cloud)

        # Bug 4: Workshop manifest includes required serde fields & per-app + canonical filenames
        self.assertIn("machbox_workshop_manifest_999480.json", aud)
        self.assertIn('"time_updated"', aud)
        self.assertIn('"manifest_id"', aud)

        # Bug 5: HUD metricsLabel shrinks cleanly + scroll-contained buttons not false SAFE_AREA_CLIP
        self.assertIn("metLbl.adjustsFontSizeToFitWidth = YES;", hud)
        self.assertIn("clippedInsideSafeScroll", aud)

    def test_r3_commercial_denuvo_four_gap_fixes(self) -> None:
        plugin = (ROOT / "container" / "madeira_full_plugin.mm").read_text(encoding="utf-8")
        patch = (ROOT / "patches" / "madeira_denuvo_ntdll_antidebug.patch").read_text(encoding="utf-8")
        import sys
        sys.path.insert(0, str(ROOT / "tools"))
        import launch_with_usb_jit as uj

        # Gap 1: FEX AVX=1 + 256 MiB JIT pool + dynamic EXE window + session fallback
        self.assertIn('setenv("MADEIRA_FEX_AVX", "1", 0)', plugin)
        self.assertIn('setenv("MADEIRA_JIT_POOL_MB", "256", 0)', plugin)
        self.assertIn("madeira_denuvo_recommended_window_mb", plugin)
        self.assertIn("MCKeychainLoadSteamSessionJSON", plugin)

        # Gap 2: Resident LLDB servicing for --service-sec >= 120
        script = uj.build_lldb_attach_detach_script("UDID-X", 5555, "cold-boot", service_sec=420, stay_resident=True)
        self.assertIn("stay_resident=True", script)
        self.assertIn("service_sec=420", script)
        self.assertIn("staying resident for future JIT allocs", script)
        self.assertIn("clean exit ok=True", script)

        # Gap 3: Thread-level Dr0..Dr7 shadow registers in patch (unwind.h + signal_arm64_ios.c)
        self.assertIn("CONTEXT_AMD64_DEBUG_REGISTERS", patch)
        self.assertIn("AMD64_Dr0", patch)
        self.assertIn("mb_shadow_dr_store", patch)
        self.assertIn("mb_shadow_dr_load", patch)

        # Gap 4: Non-zero constant C:\ volume serial & ComputerName for 64-bit DenuvoCompat
        self.assertIn("drive_c/.windows-serial", patch)
        self.assertIn('getenv("MACHBOX_DENUVO_COMPAT")', patch)
        self.assertIn(".madeira-volume-serial", plugin)
        self.assertIn("ActiveComputerName", plugin)

    def test_r3_steam_apicall_completed_703_and_steamid_propagation(self) -> None:
        sc = (ROOT / "tools" / "steam_bridge" / "steamclient64.c").read_text(encoding="utf-8")
        plugin = (ROOT / "container" / "madeira_full_plugin.mm").read_text(encoding="utf-8")
        # Steam_BGetCallback must dispatch 703 (SteamAPICallCompleted_t), not raw 154
        self.assertIn("mb_enqueue_callback(703", sc)
        self.assertIn("MBSteamAPICallCompleted", sc)
        self.assertIn("g_enc_ticket_api_ready", sc)
        # 1-byte bool* ABI (uint8_t *failed) on all three API-call methods
        self.assertIn("int Steam_GetAPICallResult(uint32_t pipe, uint64_t call, void *cb, int cap, int expected, uint8_t *failed)", sc)
        self.assertIn("int mb_utils_IsAPICallCompleted(void *self, uint64_t call, uint8_t *failed)", sc)
        self.assertIn("int mb_utils_GetAPICallResult(void *self, uint64_t call, void *cb, int cap, int expected, uint8_t *failed)", sc)
        # Real SteamID64 propagated via machbox_steam_id.txt (survives Wine iOS env allowlist)
        self.assertIn("machbox_steam_id.txt", plugin)
        self.assertIn("machbox_steam_id.txt", sc)

    def test_r3_multi_depot_companion_language_support(self) -> None:
        planner = (ROOT / "crates" / "machbox-core" / "src" / "steam" / "planner.rs").read_text(encoding="utf-8")
        store_ui = (ROOT / "container" / "steam_store_ui.m").read_text(encoding="utf-8")
        aud = (ROOT / "container" / "usermode_auditor.m").read_text(encoding="utf-8")
        self.assertIn("pub struct CompanionDepotPlan", planner)
        self.assertIn("pub companion_depots: Vec<CompanionDepotPlan>", planner)
        self.assertIn('collect_companion_depots', planner)
        self.assertIn('self.pendingPlan[@"companion_depots"]', store_ui)
        self.assertIn('"sync_companion_depots"', aud)

    def test_jit_panel_hides_vpn_setup_when_connected_and_rejects_legacy_lockdown(self) -> None:
        pg = (ROOT / "container" / "preflight_guard.m").read_text(encoding="utf-8")
        bj = (ROOT / "container" / "builtin_jit.m").read_text(encoding="utf-8")
        self.assertIn("self.localWgBtn.hidden = (vpnReady || self.jitReady);", pg)
        self.assertIn("无需重新配置", pg)
        self.assertIn("presentWireGuardSetupMenu", pg)
        self.assertIn("if (ss.loopbackStatus == MCLoopbackStatusConnected && !ss.jitReady && !ss.builtinBusy)", pg)
        self.assertIn("if (mc_is_legacy_lockdown_plist(data))", bj)
        self.assertIn("旧版 Lockdown 配对文件", bj)

    def test_jit_helper_wg_stats_fast_diag_and_recovery(self) -> None:
        wg_h = (ROOT / "crates" / "machbox-wg-relay" / "include" / "machbox_wg_local.h").read_text(encoding="utf-8")
        wg_rs = (ROOT / "crates" / "machbox-wg-relay" / "src" / "local_ffi.rs").read_text(encoding="utf-8")
        helper = (ROOT / "container" / "jit_helper" / "MachBoxJITHelper.swift").read_text(encoding="utf-8")
        bj = (ROOT / "container" / "builtin_jit.m").read_text(encoding="utf-8")
        pg = (ROOT / "container" / "preflight_guard.m").read_text(encoding="utf-8")

        self.assertIn("machbox_wg_local_stats", wg_h)
        self.assertIn("pub unsafe extern \"C\" fn machbox_wg_local_stats", wg_rs)
        self.assertIn("decrypt_errors", wg_rs)
        self.assertIn("machbox_wg_local_stats", helper)
        self.assertIn("[WG_KEY_MISMATCH]", helper)
        self.assertIn("[WG_NO_TRAFFIC]", helper)
        self.assertIn("connectionTimeout: 6", helper)
        self.assertIn("mc_jit_error_is_retryable", bj)
        self.assertIn("@\"[wg_key_mismatch]\"", bj)
        self.assertIn("@\"[wg_no_traffic]\"", bj)
        self.assertIn("if (deadlineUptime <= 0.0 && !MCProcessIsTraced() &&", bj)
        self.assertIn("cancelExtensionRequestWithIdentifier:sc.requestIdentifier", bj)
        self.assertIn("maxAttempts:2", bj)
        self.assertIn("[wg_key_mismatch]", pg)
        self.assertIn("[wg_no_traffic]", pg)
        self.assertIn("导出最新 MachBox-LocalJIT.conf 到 WireGuard", pg)
        self.assertIn("tapSetupLocalOfflineWireGuard", pg)

    def test_x86_auto_tuning_profiles_and_prealloc_detach(self) -> None:
        import json, sys
        sys.path.insert(0, str(ROOT / "tools"))
        import launch_with_usb_jit as uj

        prof_json = json.loads((ROOT / "resources" / "x86_compat_profiles.json").read_text(encoding="utf-8"))
        self.assertIn("1687950", prof_json["app_overrides"])
        p5r = prof_json["app_overrides"]["1687950"]
        self.assertEqual(p5r["jit_pool_mb"], 512)
        self.assertNotIn("MADEIRA_CPU_COUNT", p5r["env"])
        self.assertEqual(p5r["env"]["MADEIRA_FASTSYNC_SEM"], "1")
        self.assertEqual(p5r["env"]["DXMT_ASYNC_READBACK_OPT"], "1")
        fam_map = {f["id"]: f for f in prof_json["family_profiles"]}
        for req in ("denuvo_d3d11_perf", "criware_jrpg_d3d11", "unreal_engine_4_5", "unity_x64_fallback", "general_x64_fast"):
            self.assertIn(req, fam_map)
        self.assertEqual(fam_map["criware_jrpg_d3d11"]["env"]["MADEIRA_CPU_COUNT"], "4")

        rs = (ROOT / "crates" / "machbox-core" / "src" / "x86_profiles.rs").read_text(encoding="utf-8")
        ffi = (ROOT / "crates" / "machbox-core" / "src" / "ffi.rs").read_text(encoding="utf-8")
        plugin = (ROOT / "container" / "madeira_full_plugin.mm").read_text(encoding="utf-8")
        hud = (ROOT / "container" / "unified_hud.m").read_text(encoding="utf-8")
        main_m = (ROOT / "container" / "main.m").read_text(encoding="utf-8")
        patch = (ROOT / "patches" / "madeira_x86_perf_tuning.patch").read_text(encoding="utf-8")
        bmp = (ROOT / "tools" / "build_madeira_prebuilt.py").read_text(encoding="utf-8")

        self.assertIn("resolve_x86_compat_profile", rs)
        self.assertIn("machbox_x86_resolve_compat_profile_json", ffi)
        self.assertIn("machbox_x86_resolve_compat_profile_json", plugin)
        self.assertIn("MADEIRA_JIT_PREALLOC_DETACH", plugin)
        self.assertIn("MADEIRA_JIT_DETACH_AFTER_SECS", plugin)
        self.assertIn("x86_perf_tier_seg", hud)
        self.assertIn("onX86PerfTierChanged", hud)
        self.assertIn("MCPerGameX86PerfTiers", main_m)
        self.assertIn("FEX_TSOENABLED", patch)
        self.assertIn("FEX_MULTIBLOCK", patch)
        self.assertIn("ensure_x86_perf_tuning_patch", bmp)

        sc = uj.build_lldb_attach_detach_script(
            "UDID-1", 7777, "cold-boot", service_sec=180, detach_on_x16_0=True, detach_after_sec=15
        )
        self.assertIn("stay_resident=False", sc)
        self.assertIn("instant detach after prealloc", sc)
        self.assertIn("non_f00d_stops", sc)
        self.assertIn("detach_after_sec = 15", sc)

    def test_v070_x86_framegen_per_game_default_off_and_migration(self) -> None:
        import json
        prof_json = json.loads((ROOT / "resources" / "x86_compat_profiles.json").read_text(encoding="utf-8"))
        fam_map = {f["id"]: f for f in prof_json["family_profiles"]}
        self.assertEqual(fam_map["general_x64_fast"]["env"]["MADEIRA_FRAMEGEN"], "0")
        self.assertEqual(fam_map["denuvo_d3d11_perf"]["env"]["MADEIRA_FRAMEGEN"], "0")
        self.assertEqual(prof_json["app_overrides"]["1687950"]["env"]["MADEIRA_FRAMEGEN"], "0")
        self.assertEqual(prof_json["strict_compat_env"]["MADEIRA_FRAMEGEN"], "0")
        self.assertEqual(prof_json["max_speed_env"]["MADEIRA_FRAMEGEN"], "0")

        main_m = (ROOT / "container" / "main.m").read_text(encoding="utf-8")
        hud = (ROOT / "container" / "unified_hud.m").read_text(encoding="utf-8")
        plugin = (ROOT / "container" / "madeira_full_plugin.mm").read_text(encoding="utf-8")

        self.assertIn("MCV070MigratedX86FrameGenDefault", main_m)
        self.assertIn('removeObjectForKey:@"MCX86FrameGen"', main_m)
        self.assertIn("MCX86FrameGenPerGame", hud)
        self.assertIn("MCX86FrameGenPerGame", plugin)
        self.assertNotIn('[ud boolForKey:@"MCX86FrameGen"]', hud)
        self.assertNotIn('[ud boolForKey:@"MCX86FrameGen"]', plugin)
        # Ensure x86 branch never falls back to global MCFrameGenMode
        hud_x86_slice = hud[hud.index("BOOL x86Fg = NO;"):hud.index("self.x86FrameGenSwitch.on = x86Fg;")]
        self.assertNotIn("MCFrameGenMode", hud_x86_slice)
        plugin_fg_slice = plugin[plugin.index("int fg = 0;"):plugin.index("atomic_store_explicit(&g_mc_x86_upscale")]
        self.assertNotIn("MCFrameGenMode", plugin_fg_slice)


if __name__ == "__main__":
    unittest.main()

"""v0.8.0 Stage 1 & 2 host contract checks for Bloodborne presets, CC/HUD mapping, audio, and tooling."""
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

import machbox_usermode_bughunt as bughunt


class TestV080BBPerfContracts(unittest.TestCase):
    def test_high_and_native_1080_presets_defined(self) -> None:
        h = (ROOT / "container" / "bb_hud_overlay.h").read_text(encoding="utf-8")
        m = (ROOT / "container" / "bb_hud_overlay.m").read_text(encoding="utf-8")
        self.assertIn("BBProfilePresetHigh1080 = 4", h)
        self.assertIn("BBProfilePresetNative1080 = 5", h)
        self.assertIn('@"high_1080"', m)
        self.assertIn('@"native_1080"', m)
        self.assertIn("rw = 1280; rh = 720; ow = 1920; oh = 1080;", m)
        self.assertIn("rw = 1920; rh = 1080; ow = 1920; oh = 1080;", m)
        self.assertIn("均衡清晰 540p→1080p", m)
        self.assertIn("原生 1080p", m)

    def test_control_center_and_hud_5tier_preset_order(self) -> None:
        ui = (ROOT / "container" / "ui_components.m").read_text(encoding="utf-8")
        hud = (ROOT / "container" / "unified_hud.m").read_text(encoding="utf-8")
        self.assertIn("kBBCCPresetOrder[5]", ui)
        self.assertIn("BBProfilePresetNative1080", ui)
        self.assertIn("apportionsSegmentWidthsByContent = YES;", ui)
        self.assertIn("self.bbPresetHintLabel", ui)
        self.assertIn("for (NSUInteger i = 0; i < 5; i++)", ui)
        self.assertIn("static const BBProfilePreset presets[5]", hud)
        self.assertIn("apportionsSegmentWidthsByContent = YES;", hud)
        self.assertIn('if (self.bbFiEffective) compactMode = @"2×FI";', hud)

    def test_dual_region_confirm_helper_and_pure_static_default(self) -> None:
        self.assertEqual(bughunt.bb_confirm_button_for_title("CUSA03023"), "0x2000")
        self.assertEqual(bughunt.bb_confirm_button_for_title("CUSA03173"), "0x4000")
        self.assertEqual(bughunt.bb_confirm_button_for_title("cusa03173"), "0x4000")
        src = (ROOT / "tools" / "machbox_usermode_bughunt.py").read_text(encoding="utf-8")
        self.assertIn('"BB_JIT": "0"', src)
        self.assertIn('"BB_CPU_JIT": "0"', src)

    def test_no_autobalance_and_orthogonal_launcher_badge(self) -> None:
        container_dir = ROOT / "container"
        for p in container_dir.rglob("*"):
            if p.suffix not in (".m", ".mm", ".h", ".c"):
                continue
            txt = p.read_text(encoding="utf-8", errors="ignore")
            self.assertNotIn("自动配平", txt, f"{p.name} must not contain 自动配平")
            self.assertNotIn("autoPaired30", txt, f"{p.name} must not auto-pair FI/FPS")
            self.assertNotIn("turnedOffFi", txt, f"{p.name} must not turn off FI on FPS change")
        main_m = (container_dir / "main.m").read_text(encoding="utf-8")
        self.assertIn('prof.metalfx_fi ? @" · 2×FI" : @""', main_m)

    def test_audio_session_activates_before_channel_clamping(self) -> None:
        main_m = (ROOT / "container" / "main.m").read_text(encoding="utf-8")
        start = main_m.index("static uint32_t MCConfigureBBAudioSession")
        fn = main_m[start:start + 1800]
        idx_active = fn.index("setActive:YES")
        idx_pref = fn.index("setPreferredOutputNumberOfChannels:")
        self.assertLess(idx_active, idx_pref)
        self.assertIn("allowMulti = (audioMode == BB_MACHBOX_AUDIO_SPATIAL_7_1 && ch > 2);", fn)
        self.assertIn("wantCh >= 1 && wantCh <= hwMax", fn)


if __name__ == "__main__":
    unittest.main(verbosity=2)

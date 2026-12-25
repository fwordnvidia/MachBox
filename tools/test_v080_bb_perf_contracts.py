"""v0.8.0 Stage 1 host contract checks for Bloodborne presets, CC mapping, and audio session."""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]


class TestV080BBPerfContracts(unittest.TestCase):
    def test_high_1080_preset_defined(self) -> None:
        h = (ROOT / "container" / "bb_hud_overlay.h").read_text(encoding="utf-8")
        m = (ROOT / "container" / "bb_hud_overlay.m").read_text(encoding="utf-8")
        self.assertIn("BBProfilePresetHigh1080 = 4", h)
        self.assertIn('@"high_1080"', m)
        self.assertIn("rw = 1280; rh = 720; ow = 1920; oh = 1080;", m)
        self.assertIn("均衡清晰 540p→1080p", m)

    def test_control_center_preset_order_mapping_fixed(self) -> None:
        ui = (ROOT / "container" / "ui_components.m").read_text(encoding="utf-8")
        self.assertIn("kBBCCPresetOrder[4]", ui)
        self.assertNotIn("p.preset = (BBProfilePreset)MAX(0, MIN(3, self.bbPresetSeg.selectedSegmentIndex));", ui)
        self.assertNotIn("self.bbPresetSeg.selectedSegmentIndex = (NSInteger)p.preset;", ui)
        self.assertIn("self.bbPresetHintLabel", ui)
        # Low-memory disables indices 1, 2, 3 (keeping index 0 = Compat540 enabled)
        self.assertIn("[self.bbPresetSeg setEnabled:NO forSegmentAtIndex:1];", ui)
        self.assertIn("[self.bbPresetSeg setEnabled:NO forSegmentAtIndex:2];", ui)
        self.assertIn("[self.bbPresetSeg setEnabled:NO forSegmentAtIndex:3];", ui)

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

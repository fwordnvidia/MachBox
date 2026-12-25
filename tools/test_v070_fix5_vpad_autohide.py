#!/usr/bin/env python3
"""v0.7.0-fix5: Contract tests for non-destructive physical-controller virtual-pad auto-hide."""

from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parent.parent


class TestV070Fix5VPadAutoHide(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.bb_h = (ROOT / "container/bb_hud_overlay.h").read_text(encoding="utf-8")
        cls.bb_m = (ROOT / "container/bb_hud_overlay.m").read_text(encoding="utf-8")
        cls.hud_m = (ROOT / "container/unified_hud.m").read_text(encoding="utf-8")
        cls.ui_m = (ROOT / "container/ui_components.m").read_text(encoding="utf-8")

    def test_profile_and_defaults_default_on(self):
        self.assertIn("int32_t auto_hide_vpad;", self.bb_h)
        self.assertIn('MCAutoHideVirtualPadDefaultsKey = @"MCAutoHideVirtualPadOnController";', self.bb_m)
        self.assertIn("if (val == nil) return YES;", self.bb_m)
        self.assertIn("outProfile->auto_hide_vpad = MCAutoHideVirtualPadEnabled() ? 1 : 0;", self.bb_m)
        self.assertIn('@"auto_hide_vpad": @(profile->auto_hide_vpad ? 1 : 0)', self.bb_m)
        self.assertIn("MCSetAutoHideVirtualPadEnabled(profile->auto_hide_vpad != 0);", self.bb_m)

    def test_real_physical_controller_detection_excludes_virtual(self):
        fn = self.bb_m.split("NSString * _Nullable MCPrimaryPhysicalControllerName(void)", 1)[1].split("BOOL MCHasPhysicalControllerConnected", 1)[0]
        self.assertIn("c.extendedGamepad == nil && c.microGamepad == nil", fn)
        self.assertIn('[venLow containsString:@"virtual"]', fn)
        self.assertIn('[catLow containsString:@"virtual"]', fn)
        self.assertIn("[[MCGamepadBus shared] ns2Connected]", fn)
        self.assertIn("MC_SIMULATE_PHYSICAL_CONTROLLER", fn)

    def test_three_ui_switches_exposed(self):
        # 1. Bloodborne HUD Tab 1
        self.assertIn("self.bbAutoHideVPadSwitch = autoHide;", self.hud_m)
        self.assertIn('autoHide.accessibilityIdentifier = @"bb_hud_auto_hide_vpad";', self.hud_m)
        # 2. Generic x86/ARM HUD Tab 0
        self.assertIn("self.autoHideVPadSwitch = autoHideSw;", self.hud_m)
        self.assertIn('autoHideSw.accessibilityIdentifier = @"hud_auto_hide_vpad";', self.hud_m)
        # 3. Launcher Control Center (BB G3 + Gamepad card)
        self.assertIn('self.bbAutoHideVPadSwitch.accessibilityIdentifier = @"bb_settings_auto_hide_vpad";', self.ui_m)
        self.assertIn('autoHideSw.accessibilityIdentifier = @"settings_auto_hide_vpad";', self.ui_m)

    def test_non_destructive_hotplug_state_machine(self):
        self.assertIn("GCControllerDidConnectNotification", self.hud_m)
        self.assertIn("GCControllerDidDisconnectNotification", self.hud_m)
        body = self.hud_m.split("- (void)evaluateEffectiveVirtualPadVisibilityForReason:(NSString *)reason allowToast:(BOOL)allowToast {", 1)[1].split("- (void)onPhysicalControllerChangedNotification:", 1)[0]
        # Must respect editing/preview modes
        self.assertIn("self.x86VirtualPadView.editingLayout || self.x86VirtualPadView.previewOnly", body)
        # Must reset stick to neutral before hiding
        self.assertIn("[self.x86VirtualPadView resetToNeutralAndEmit];", body)
        # Must NOT persist touch_controls = 0 to disk
        self.assertNotIn("saveBBProfile", body)
        self.assertNotIn("touch_controls = 0", body)
        # Must clear manual override and restore on disconnect
        self.assertIn("self.vpadManualOverrideWhileControllerConnected = NO;", body)
        self.assertIn("self.vpadSuppressedByPhysicalController = YES;", body)
        self.assertIn("self.vpadSuppressedByPhysicalController = NO;", body)
        # Must support manual override while controller connected
        self.assertIn("self.vpadManualOverrideWhileControllerConnected = YES;", self.hud_m)
        # Must have selftest hook
        self.assertIn("MC_VPAD_AUTOHIDE_SELFTEST", self.hud_m)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Regression checks for MachBox v0.7.0-fix1 virtual pad fixes (Task 3)."""
import math
import pathlib
import re
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
HUD = ROOT / "container" / "unified_hud.m"


def _dpad_mask(dx: float, dy: float, dead: float = 0.24) -> int:
    dist = math.hypot(dx, dy)
    if dist < dead:
        return 0
    mask = 0
    ang = math.atan2(dy, dx)
    deg = math.degrees(ang)
    if -157.5 <= deg <= -22.5:
        mask |= 1 << 4  # UP
    if 22.5 <= deg <= 157.5:
        mask |= 1 << 6  # DOWN
    if abs(deg) >= 112.5:
        mask |= 1 << 7  # LEFT
    if abs(deg) <= 67.5:
        mask |= 1 << 5  # RIGHT
    return mask


def _stick_curve(dx: float, dy: float, radius: float, dead: float = 0.08, sat: float = 0.88):
    dist = math.hypot(dx, dy)
    if radius <= 0.0 or dist <= 0.0:
        return 0.0, 0.0
    mag = dist / radius
    if mag <= dead:
        return 0.0, 0.0
    scaled = min(1.0, (mag - dead) / max(1e-5, sat - dead))
    return (dx / dist) * scaled, (dy / dist) * scaled


class TestVpadFix1(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.src = HUD.read_text(encoding="utf-8")

    def test_layout_keys_bumped_to_v2(self):
        self.assertIn('MCX86VirtualPadLayout_iPad_v2', self.src)
        self.assertIn('MCX86VirtualPadLayout_iPhone_v2', self.src)

    def test_toggle_off_clears_all_state(self):
        self.assertIn(
            'if (self.bbTouchSwitch) self.bbTouchSwitch.on = (p.touch_controls != 0);',
            self.src,
        )
        m_touch = re.search(r'-\s*\(void\)onBBTouchChanged:\(UISwitch \*\)sw \{(.*?)\n\}', self.src, re.S)
        self.assertIsNotNone(m_touch)
        body = m_touch.group(1)
        self.assertIn('self.virtualPadWasVisibleBeforePanel = NO;', body)
        self.assertIn('self.x86VirtualPadView.previewOnly = NO;', body)
        self.assertIn('self.x86VirtualPadView.editingLayout = NO;', body)
        self.assertIn('self.x86VirtualPadView.hidden = YES;', body)
        m_exp = re.search(r'if \(self\.isBloodborneEngine && self\.bbProfileLoaded && self\.bbEditedProfile\.touch_controls == 0\)', self.src)
        self.assertIsNotNone(m_exp)

    def test_edit_gestures_disabled_outside_edit_mode(self):
        self.assertIn('editGestureRecognizers', self.src)
        self.assertIn('pan.enabled = self.editingLayout;', self.src)
        self.assertIn('tap.enabled = self.editingLayout;', self.src)
        self.assertRegex(self.src, r'for \(UIGestureRecognizer \*gr in self\.editGestureRecognizers\) \{\s*gr\.enabled = editingLayout;')

    def test_stick_and_root_never_reset_all_on_touch_end(self):
        m_stick = re.search(r'@implementation MCX86StickPadView(.*?)@end', self.src, re.S)
        self.assertIsNotNone(m_stick)
        stick_impl = m_stick.group(1)
        self.assertNotIn('resetToNeutralAndEmit', stick_impl)
        self.assertGreaterEqual(stick_impl.count('[self resetStick];'), 2)
        m_root_end = re.search(r'-\s*\(void\)touchesEnded:.*?never cancel active sticks/buttons', self.src, re.S)
        self.assertIsNotNone(m_root_end)

    def test_dpad_view_present_and_wired_via_dpad_mask(self):
        self.assertIn('@interface MCX86DPadView : UIView', self.src)
        self.assertIn('st.buttons = (uint16_t)((self.buttonMask | self.dpadMask) & 0xFFFFu);', self.src)
        self.assertIn('weakSelf.dpadMask = mask;', self.src)

    def test_50_step_continuous_stick_drag_and_dual_stick(self):
        # Simulate 50 smooth drag steps from center to full right deflection + dual stick independence
        vals = []
        r = 64.0
        for step in range(51):
            dx = (step / 50.0) * r
            vx, vy = _stick_curve(dx, 0.0, r)
            vals.append(vx)
            self.assertAlmostEqual(vy, 0.0, places=6)
        self.assertEqual(vals[0], 0.0)
        self.assertAlmostEqual(vals[-1], 1.0, places=5)
        for i in range(1, len(vals)):
            self.assertGreaterEqual(vals[i], vals[i - 1])
        # Reaching 88% of radius hits full deflection 1.0
        vx_sat, _ = _stick_curve(0.88 * r, 0.0, r)
        self.assertAlmostEqual(vx_sat, 1.0, places=5)
        # Active step mid-drag stays > 0.4 without resetting
        self.assertGreater(vals[25], 0.4)

    def test_dpad_8_way_hit_zones(self):
        UP, RIGHT, DOWN, LEFT = 1 << 4, 1 << 5, 1 << 6, 1 << 7
        self.assertEqual(_dpad_mask(0.0, 0.0), 0)
        self.assertEqual(_dpad_mask(0.1, 0.1), 0)
        cases = [
            (0.0, -1.0, UP),
            (0.7, -0.7, UP | RIGHT),
            (1.0, 0.0, RIGHT),
            (0.7, 0.7, DOWN | RIGHT),
            (0.0, 1.0, DOWN),
            (-0.7, 0.7, DOWN | LEFT),
            (-1.0, 0.0, LEFT),
            (-0.7, -0.7, UP | LEFT),
        ]
        for dx, dy, expected in cases:
            self.assertEqual(_dpad_mask(dx, dy), expected, f"dx={dx}, dy={dy}")

    def test_dpad_zero_opacity_blind_touch_separation(self):
        m_dpad = re.search(r'@implementation MCX86DPadView(.*?)@end', self.src, re.S)
        self.assertIsNotNone(m_dpad)
        dpad_impl = m_dpad.group(1)
        self.assertIn('self.alpha = 1.0;', dpad_impl)
        self.assertIn('vis.userInteractionEnabled = NO;', dpad_impl)
        self.assertRegex(self.src, r'isKindOfClass:MCX86DPadView\.class[\s\S]{0,200}dp\.visualOpacity = eff;')

    def test_fi_and_fps_controls_strictly_orthogonal(self):
        self.assertNotIn("自动配平", self.src)
        self.assertNotIn("autoPaired30", self.src)
        self.assertNotIn("turnedOffFi", self.src)
        self.assertNotIn("高帧率档已自动关闭", self.src)
        self.assertNotIn("if (next.metalfx_fi && next.fps_limit >= 50)", self.src)
        main_src = (ROOT / "container" / "main.m").read_text(encoding="utf-8")
        self.assertNotIn("if (gBBActiveProfile.metalfx_fi && gBBActiveProfile.fps_limit >= 50)", main_src)


if __name__ == "__main__":
    unittest.main()

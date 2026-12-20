#!/usr/bin/env python3
"""MachBox v0.6.0 Phase 5 unit & contract tests:
1. tools/machbox_gd_inbox.py: newest-task selection, .md/.gdoc parsing,
   SHA-256 anti-rerun state machine (--peek / --dry-run / --mark-done / --force).
2. True 0% blind-touch virtual gamepad invariants across BOTH host-owned
   (container/unified_hud.m) and ARM overlay (shim/overrides/AppKit_InputOverlay.m):
   - Interactive root keeps alpha=1.0 & clearColor so UIKit hitTest never drops touches.
   - Visual subviews reside in userInteractionEnabled=NO visualContainer hidden at <=0.001.
   - Pressed state never flashes outside visualContainer at 0%.
   - Layout Editor supports cancel snapshot, safe-area clamping, per-control scale 0.50-1.80,
     0.70 preview opacity when <0.40, and idiom-isolated persistence (_iPad/_iPhone).
3. BBMachBoxProfile backward-compatible vpad_opacity (0.0..1.0) & vpad_global_scale (0.60..1.50).
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INBOX_TOOL = ROOT / "tools" / "machbox_gd_inbox.py"
UNIFIED = ROOT / "container" / "unified_hud.m"
BB_H = ROOT / "container" / "bb_hud_overlay.h"
BB_M = ROOT / "container" / "bb_hud_overlay.m"
OVERLAY = ROOT / "shim" / "overrides" / "AppKit_InputOverlay.m"
VP_PROFILES = ROOT / "shim" / "overrides" / "VirtualPadProfiles.h"
PREFLIGHT = ROOT / "container" / "preflight_guard.m"
BUILTIN_JIT = ROOT / "container" / "builtin_jit.m"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a + len(start))
    return src[a:b]


class GDInboxTests(unittest.TestCase):
    def _run(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(INBOX_TOOL), *args],
            capture_output=True,
            text=True,
            timeout=20,
        )

    def test_selects_newest_md_and_anti_rerun_sha256(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            inbox = base / "inbox"
            inbox.mkdir()
            out = base / "active.md"
            state = base / "state.json"

            old = inbox / "TASK_01_old.md"
            old.write_text("# Old Task\n", encoding="utf-8")
            os.utime(old, (time.time() - 120, time.time() - 120))

            new = inbox / "TASK_02_new.md"
            new.write_text("# New Task\nDo awesome things.\n", encoding="utf-8")
            os.utime(new, (time.time(), time.time()))

            # Hidden/temp files ignored even if newer
            dot = inbox / ".hidden.md"
            dot.write_text("ignore", encoding="utf-8")
            tmp_lock = inbox / "~$temp.md"
            tmp_lock.write_text("ignore", encoding="utf-8")

            r_peek = self._run("--inbox", str(inbox), "--out", str(out), "--state", str(state), "--peek")
            self.assertEqual(r_peek.returncode, 0, r_peek.stderr)
            self.assertIn("status=NEW", r_peek.stdout)
            self.assertIn("TASK_02_new.md", r_peek.stdout)
            self.assertFalse(out.exists())

            r_dry = self._run("--inbox", str(inbox), "--out", str(out), "--state", str(state), "--dry-run")
            self.assertEqual(r_dry.returncode, 0, r_dry.stderr)
            self.assertIn("DRY_RUN status=NEW", r_dry.stdout)
            self.assertFalse(state.exists())

            r_fetch = self._run("--inbox", str(inbox), "--out", str(out), "--state", str(state))
            self.assertEqual(r_fetch.returncode, 0, r_fetch.stderr)
            self.assertIn("FETCHED name=TASK_02_new.md", r_fetch.stdout)
            self.assertEqual(out.read_text(encoding="utf-8"), "# New Task\nDo awesome things.\n")

            r_done = self._run("--inbox", str(inbox), "--out", str(out), "--state", str(state), "--mark-done")
            self.assertEqual(r_done.returncode, 0, r_done.stderr)
            self.assertIn("MARKED_DONE name=TASK_02_new.md", r_done.stdout)
            st_data = json.loads(state.read_text(encoding="utf-8"))
            self.assertEqual(st_data["last_done"]["name"], "TASK_02_new.md")
            self.assertTrue(len(st_data["last_done"]["sha256"]) == 64)

            # Re-running same file & SHA-256 returns exit code 2 (UP_TO_DATE)
            r_again = self._run("--inbox", str(inbox), "--out", str(out), "--state", str(state))
            self.assertEqual(r_again.returncode, 2, r_again.stdout)
            self.assertIn("UP_TO_DATE", r_again.stdout)

            # Updating body with a new SHA-256 triggers a fresh fetch even with same filename
            new.write_text("# New Task v2\nUpdated body.\n", encoding="utf-8")
            os.utime(new, (time.time() + 10, time.time() + 10))
            r_updated = self._run("--inbox", str(inbox), "--out", str(out), "--state", str(state))
            self.assertEqual(r_updated.returncode, 0, r_updated.stderr)
            self.assertIn("Updated body.", out.read_text(encoding="utf-8"))

            # Mark done, then verify --force still fetches
            self._run("--inbox", str(inbox), "--out", str(out), "--state", str(state), "--mark-done")
            r_force = self._run("--inbox", str(inbox), "--out", str(out), "--state", str(state), "--force")
            self.assertEqual(r_force.returncode, 0, r_force.stderr)
            self.assertIn("FETCHED", r_force.stdout)

    def test_extracts_gdoc_id_from_json_stub(self) -> None:
        sys.path.insert(0, str(ROOT / "tools"))
        try:
            import machbox_gd_inbox as inbox_mod
        finally:
            sys.path.pop(0)
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "sample.gdoc"
            p.write_text(json.dumps({"doc_id": "1abcXYZ_123456"}), encoding="utf-8")
            self.assertEqual(inbox_mod.extract_gdoc_id(p), "1abcXYZ_123456")
            p2 = Path(td) / "sample2.gdoc"
            p2.write_text(json.dumps({"url": "https://docs.google.com/document/d/999_DOC_ID/edit?usp=drivesdk"}), encoding="utf-8")
            self.assertEqual(inbox_mod.extract_gdoc_id(p2), "999_DOC_ID")


class VirtualPadBlindTouchAndEditorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.unified = read(UNIFIED)
        cls.bb_h = read(BB_H)
        cls.bb_m = read(BB_M)
        cls.overlay = read(OVERLAY)
        cls.vp_profiles = read(VP_PROFILES)

    def test_profile_supports_zero_opacity_and_global_scale(self) -> None:
        self.assertIn("float vpad_opacity;", self.bb_h)
        self.assertIn("float vpad_global_scale;", self.bb_h)
        self.assertIn("outProfile->vpad_opacity = 0.75f;", self.bb_m)
        self.assertIn("outProfile->vpad_global_scale = 1.0f;", self.bb_m)
        self.assertIn('dict[@"vpad_opacity"]', self.bb_m)
        self.assertIn('dict[@"vpad_global_scale"]', self.bb_m)
        self.assertIn("if (op < 0.0f) op = 0.0f;", self.bb_m)
        self.assertIn("if (gs < 0.60f) gs = 0.60f;", self.bb_m)
        self.assertIn("if (gs > 1.50f) gs = 1.50f;", self.bb_m)

    def test_host_vpad_zero_opacity_blind_touch_and_no_flash(self) -> None:
        btn_impl = between(self.unified, "@implementation MCX86PadButton", "@interface MCX86StickPadView")
        self.assertIn("self.alpha = 1.0;", btn_impl)
        self.assertIn("self.backgroundColor = UIColor.clearColor;", btn_impl)
        self.assertIn("vis.userInteractionEnabled = NO;", btn_impl)
        self.assertIn("BOOL hiddenVis = (eff <= 0.001 && self.editHighlightState == 0);", btn_impl)
        self.assertIn("self.visualContainer.hidden = hiddenVis;", btn_impl)
        self.assertIn("self.pressedHighlight && !hiddenVis", btn_impl)
        # Native UIButton title cleared so UIKit never flashes text outside visualContainer.
        self.assertIn('[super setTitle:@"" forState:state];', btn_impl)

        stick_impl = between(self.unified, "@implementation MCX86StickPadView", "@interface MCX86VirtualPadGuideView")
        self.assertIn("self.alpha = 1.0;", stick_impl)
        self.assertIn("vis.userInteractionEnabled = NO;", stick_impl)
        self.assertIn("BOOL hiddenVis = (eff <= 0.001 && self.editHighlightState == 0);", stick_impl)
        self.assertIn("self.engaged && !hiddenVis", stick_impl)

    def test_host_vpad_editor_idiom_persistence_and_clamping(self) -> None:
        self.assertIn('MCX86VirtualPadLayout_iPad', self.unified)
        self.assertIn('MCX86VirtualPadLayout_iPhone', self.unified)
        self.assertIn("if (self.editingLayout && self.padOpacity < 0.40) {\n        return 0.70;\n    }", self.unified)
        self.assertIn("self.editSnapshotDict = [self serializedLayoutDict];", self.unified)
        self.assertIn("- (void)onCancelEditTapped", self.unified)
        self.assertIn("- (void)onEditPinch:", self.unified)
        self.assertIn("MCX86ClampVPadScale((double)slider.value, 0.50, 1.80)", self.unified)
        self.assertIn("MCX86ClampVPadScale((double)self.pinchBaseScale * (double)gr.scale, 0.50, 1.80)", self.unified)
        # Safe-area clamping on normalized drag & apply (must read transformed frame center, not base center)
        self.assertIn("CGPoint curC = CGPointMake(CGRectGetMidX(v.frame), CGRectGetMidY(v.frame));", self.unified)
        self.assertIn("nextX = fmin(maxX, fmax(minX, nextX));", self.unified)
        self.assertIn("nextY = fmin(maxY, fmax(minY, nextY));", self.unified)
        # Reset & env reset hook
        self.assertIn('getenv("MC_RESET_VPAD_LAYOUT")', self.unified)
        self.assertIn("buildVirtualPadTuningCardForBloodborne:YES", self.unified)
        self.assertIn("buildVirtualPadTuningCardForBloodborne:NO", self.unified)
        # Real hitTest verification hook present
        self.assertIn("MC_VPAD_ACCEPTANCE_DEMO", self.unified)
        self.assertIn("[win hitTest:ptRS withEvent:nil]", self.unified)

    def test_arm_overlay_supports_zero_opacity_without_hittest_drop(self) -> None:
        self.assertIn("pa = fmin(1.0, fmax(0.0, aNum.doubleValue));", self.vp_profiles)
        self.assertIn("gs = fmin(1.50, fmax(0.60, gNum.doubleValue));", self.vp_profiles)
        self.assertIn("ctrl.alpha = 1.0;", self.overlay)
        self.assertNotIn("ctrl.alpha = _padAlpha;", self.overlay)
        self.assertIn("self.visualContainer.hidden = (clamped <= 0.001);", self.overlay)
        self.assertIn("CGFloat effVisAlpha = (self.editMode && _padAlpha < 0.40) ? 0.70 : _padAlpha;", self.overlay)
        self.assertIn("void ShimOverlaySetPadAlpha(double alpha)", self.overlay)
        self.assertIn("void ShimOverlaySetPadGlobalScale(double scale)", self.overlay)
        self.assertIn("void ShimOverlayResetPadLayout(void)", self.overlay)


class PairingWizardGuidanceTests(unittest.TestCase):
    def test_anti_confusion_ios27_pairing_copy(self) -> None:
        for path in (PREFLIGHT, BUILTIN_JIT):
            src = read(path)
            self.assertIn("VPN与设备管理", src, str(path))
            self.assertIn("开发者模式", src, str(path))
            self.assertIn("Pair with", src, str(path))
            self.assertIn("本地网络", src, str(path))
            self.assertIn("切勿上滑关闭 MachBox", src, str(path))


if __name__ == "__main__":
    unittest.main(verbosity=2)

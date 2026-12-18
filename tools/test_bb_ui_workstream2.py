#!/usr/bin/env python3
"""Host-only contract tests for MachBox v0.5.0 Workstream 2 (Bloodborne UI merge).

The UI itself is UIKit/Objective-C and cannot execute on the macOS host, so these
assertions pin the exact source-level invariants that the on-device smoke test
relies on: one shared profile path, non-destructive capsule open/restore, a
dedicated Bloodborne Control Center tab, and film-grain bit 10 persistence.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HUD = ROOT / "container" / "bb_hud_overlay.m"
HUD_H = ROOT / "container" / "bb_hud_overlay.h"
BRIDGE_H = ROOT / "container" / "include" / "bb_machbox_bridge.h"
UI = ROOT / "container" / "ui_components.m"
UI_H = ROOT / "container" / "ui_components.h"
MAIN = ROOT / "container" / "main.m"
BUS = ROOT / "container" / "gamepad_bus.m"
BUS_H = ROOT / "container" / "gamepad_bus.h"


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def slice_between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a + len(start))
    return src[a:b]


class BloodborneUIWorkstream2Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.hud = read(HUD)
        cls.hud_h = read(HUD_H)
        cls.bridge_h = read(BRIDGE_H)
        cls.ui = read(UI)
        cls.ui_h = read(UI_H)
        cls.main = read(MAIN)
        cls.bus = read(BUS)
        cls.bus_h = read(BUS_H)

    # ① Launcher, Control Center and in-game HUD share one profile path.
    def test_single_profile_path_helpers(self) -> None:
        self.assertIn("BBMachBoxProfilePath(NSString *", self.hud_h)
        self.assertIn("machbox_bb_profile.json", self.hud_h)
        helper = slice_between(self.hud, "NSString *BBMachBoxProfilePath(NSString *dataDir) {",
                               "static NSString *BBProfilePath")
        self.assertIn('stringByAppendingPathComponent:@"machbox_bb_profile.json"', helper)
        load = slice_between(self.hud, "void BBMachBoxLoadProfile(", "BOOL BBMachBoxSaveProfile(")
        save = slice_between(self.hud, "BOOL BBMachBoxSaveProfile(", "/* ============================================================================\n * Pass-Through Overlay Window")
        self.assertIn("BBProfilePath(dataDir)", load)
        self.assertIn("BBProfilePath(dataDir)", save)
        self.assertIn("BBMachBoxProfilePath(dataDir)", slice_between(self.hud, "static NSString *BBProfilePath", "void BBMachBoxQueryScreenEDR"))

    def test_lobby_passes_selected_game_dir_to_same_profile(self) -> None:
        self.assertIn("vc.bbDataDir = game.dirPath;", self.main)
        self.assertIn("BBMachBoxLoadProfile(g.dirPath, bbHi, &bbProf);", self.main)
        self.assertIn("BBMachBoxSaveProfile(g.dirPath, &p);", self.main)
        self.assertIn("BBMachBoxLoadProfile(@(gBBDataDirBuf), gBBHighMemAvailable, &gBBActiveProfile);", self.main)
        self.assertIn("dataDir:@(gBBDataDirBuf)", self.main)
        # The old profile sheet must no longer intercept the launcher's Control Center.
        self.assertNotIn("BBMachBoxPresentProfileSheet(self, g.dirPath", self.main)

    def test_library_and_card_control_center_open_native_tab_3(self) -> None:
        branch = slice_between(self.main, "- (void)openSelectedGameControlCenter {", "- (void)openGraphicsSettings {")
        self.assertIn('isEqualToString:@"bb_native"', branch)
        self.assertIn("openGraphicsSettingsAtTab:3", branch)
        self.assertNotIn("BBMachBoxPresentProfileSheet", branch)
        more = slice_between(self.main, "- (void)openSelectedGameMenu {", "- (void)presentMenuWithTitle:")
        self.assertIn("openSelectedGameControlCenter", more)

    # ② Capsule opens the menu; separate right-edge tab restores it and opens the menu.
    def test_capsule_main_area_opens_menu_not_hides_hud(self) -> None:
        capsule = slice_between(self.hud, "- (void)buildCapsule {", "- (void)buildEdgeStrip {")
        self.assertIn("addTarget:self action:@selector(openMenu) forControlEvents:UIControlEventTouchUpInside", capsule)
        self.assertIn("addTarget:self action:@selector(collapseCapsule)", capsule)
        self.assertNotIn("UITapGestureRecognizer *tap", capsule)
        self.assertNotIn("action:@selector(collapseCapsule) forControlEvents", capsule.split("mainBtn")[0])
        open_menu = slice_between(self.hud, "- (void)openMenu {", "- (void)collapseCapsule {")
        self.assertIn("[self openPanel]", open_menu)
        open_panel = slice_between(self.hud, "- (void)openPanel {", "- (void)closePanel {")
        self.assertIn("self.panelView.hidden = NO;", open_panel)
        self.assertIn("if (self.capsuleView.hidden) [self restoreCapsule];", open_panel)

    def test_restore_tab_is_separate_clickable_wake_button(self) -> None:
        strip = slice_between(self.hud, "- (void)buildEdgeStrip {", "- (void)onRestoreTab {")
        self.assertIn("self.restoreTab = strip;", strip)
        self.assertIn("action:@selector(onRestoreTab)", strip)
        self.assertIn('setTitle:@"⚙️"', strip)
        restore = slice_between(self.hud, "- (void)onRestoreTab {", "- (void)onPanCapsule:")
        self.assertIn("[self restoreCapsule]", restore)
        self.assertIn("[self openMenu]", restore)
        collapse = slice_between(self.hud, "- (void)collapseCapsule {", "- (void)restoreCapsule {")
        self.assertIn("self.capsuleView.hidden = YES;", collapse)
        self.assertIn("self.edgeStripView.hidden = NO;", collapse)
        restore_fn = slice_between(self.hud, "- (void)restoreCapsule {", "- (void)buildControlPanel {")
        self.assertIn("self.edgeStripView.hidden = YES;", restore_fn)
        self.assertIn("self.capsuleView.hidden = NO;", restore_fn)

    # ② Window layering, pass-through hit testing and key-window discipline.
    def test_overlay_window_is_topmost_transparent_and_never_steals_key(self) -> None:
        win = slice_between(self.hud, "@implementation BBMachBoxOverlayWindow", "@end")
        self.assertIn("return self.allowsKeyForTextInput;", win)
        self.assertIn("if (self.panelExpanded && self.panelBackdropView)", win)
        self.assertIn("CGRectContainsPoint(self.capsuleView.bounds, pt)", win)
        self.assertIn("CGRectContainsPoint(CGRectInset(self.edgeStripView.bounds, -10.0, -8.0), pt)", win)
        self.assertIn("return nil;\n}", win)
        self.assertIn("win.windowLevel = UIWindowLevelStatusBar + 10.0;", self.hud)
        self.assertIn("UIWindowDidBecomeKeyNotification", self.hud)
        self.assertIn("if (win.hidden) win.hidden = NO;", self.hud)
        self.assertIn("allowsKeyForTextInput = YES;", self.hud)

    # ② Gamepad bus hotkeys.
    def test_gamepad_hotkeys_l3r3_and_select_start_long_press(self) -> None:
        self.assertIn("MCGamepadBusButtonsDidChangeNotification", self.bus_h)
        self.assertIn("MCGamepadBusButtonsKey", self.bus_h)
        self.assertIn("publishButtons:p0.buttons connected:YES", self.bus)
        self.assertIn("publishButtons:(uint16_t)buttons connected:(BOOL)connected", self.bus)
        hot = slice_between(self.hud, "- (void)pollGamepadHotkeys {", "- (void)toggleMenu {")
        self.assertIn("kL3 = 0x0040u, kR3 = 0x0080u, kStart = 0x0010u, kSelect = 0x0020u", hot)
        self.assertIn("now - self.selectStartDownAt >= 0.4", hot)
        self.assertIn("self.l3r3Latch", hot)
        self.assertIn("self.selectStartLongFired", hot)
        toggle = slice_between(self.hud, "- (void)toggleMenu {", "- (void)openMenu {")
        self.assertIn("self.panelView.hidden", toggle)
        self.assertIn("[self openMenu]", toggle)
        self.assertIn("[self closePanel]", toggle)

    # ③ Native Control Center has a dedicated Bloodborne page with the required groups.
    def test_control_center_fourth_bloodborne_tab(self) -> None:
        self.assertIn("🩸 血源引擎与补丁", self.ui)
        self.assertIn("UIStackView *page3 = [UIStackView new];", self.ui)
        self.assertIn("self.tabPages = @[page0, page1, page2, page3];", self.ui)
        self.assertIn("[self buildBloodbornePageIntoStack:page3];", self.ui)
        self.assertIn("@property (nonatomic, copy, nullable) NSString *bbDataDir;", self.ui_h)
        self.assertIn("@property (nonatomic) BOOL bbHighMemoryAvailable;", self.ui_h)
        self.assertIn("MIN((NSInteger)self.tabPages.count - 1, self.initialTabIndex)", self.ui)
        page = slice_between(self.ui, "- (void)buildBloodbornePageIntoStack:", "- (void)bbRefreshBloodborneUI {")
        for group in ("G1 · 性能与 JIT", "G2 · 原启动器特效与补丁", "G3 · 操控 / 震动 / 存档与信息"):
            self.assertIn(group, page)
        for control in (
            "⚡ 自动混合 JIT", "强制混合 JIT", "纯静态",
            "MetalFX 60 帧生成", "帧率上限", "SDR（推荐）", "Auto-HDR uses 64-bit",
            "Compat 540p", "Low 1080p", "Balanced 1080p", "Retina 1260p",
            "跳过开场动画", "动态模糊", "色差", "景深", "SSAO", "屏幕空间反射", "Bloom",
            "游戏内抗锯齿", "胶片颗粒", "Model LOD（4 档）",
            "屏幕虚拟触控手柄默认显示", "触感自动", "仅原生", "音频加强", "关闭",
            "测试左马达", "测试右马达", "测试双震",
            "备份 / 导出并分享血源存档",
        ):
            self.assertIn(control, page)
        self.assertIn("BBMachBoxGameInfoLine", page)
        self.assertIn("bbShareSavesTapped", page)
        self.assertIn("BBMachBoxShareSaves(self, self.bbDataDir", self.ui)

    def test_bloodborne_version_cusa_and_save_backup(self) -> None:
        info = slice_between(self.hud, "NSString *BBMachBoxGameInfoLine(NSString *dataDir) {", "static void BBZipAppendLE16")
        self.assertIn("bb_fingerprint_parse_param_sfo", info)
        self.assertIn("CUSA03173", info)
        self.assertIn("v", info)
        share = slice_between(self.hud, "BOOL BBMachBoxShareSaves(", "/* ============================================================================\n * Pass-Through Overlay Window")
        self.assertIn("bb_fingerprint_resolve_user_dir", share)
        self.assertIn('stringByAppendingPathComponent:@"savedata"', share)
        self.assertIn("UIActivityViewController", share)
        self.assertIn("0x04034b50u", self.hud)
        self.assertIn("0x02014b50u", self.hud)
        self.assertIn("0x06054b50u", self.hud)
        self.assertIn("crc32(", self.hud)

    # ④ Film grain bit 10 survives load/save/live push and maps to the Bloodborne tab.
    def test_film_grain_bit_10_profile_roundtrip(self) -> None:
        self.assertIn("#define BB_MACHBOX_FX_FILM_GRAIN         (1u << 10)", self.bridge_h)
        self.assertIn("uint32_t m = [dict[@\"effects_mask\"] unsignedIntValue] & 0x7FFU;", self.hud)
        self.assertIn('@"effects_mask": @(profile->effects_mask & 0x7FFU)', self.hud)
        self.assertIn("next.effects_mask = mask & 0x7FFU;", self.hud)
        self.assertNotIn("0x3FFU", self.hud)
        page = slice_between(self.ui, "- (void)buildBloodbornePageIntoStack:", "- (void)bbRefreshBloodborneUI {")
        self.assertRegex(page, r'@"bit": @\(BB_MACHBOX_FX_FILM_GRAIN\)')
        self.assertIn("p.effects_mask = mask & 0x7FFU;", self.ui)
        self.assertIn("sw.on = ((p.effects_mask & (uint32_t)sw.tag) != 0)", self.ui)

    def test_screenshot_hook(self) -> None:
        self.assertIn('const char *uiTest = getenv("MC_BB_HUD_UI_TEST");', self.hud)
        self.assertIn("[BB_HUD_UI_TEST] auto-open native Bloodborne menu", self.hud)
        self.assertIn("[weakSelf openMenu];", self.hud)

    def test_no_utun_jit_reason_is_explicit(self) -> None:
        self.assertIn("#define BB_MACHBOX_JIT_REASON_NO_UTUN    5u", self.bridge_h)
        self.assertIn("BB_MACHBOX_JIT_REASON_NO_UTUN", self.hud)
        self.assertIn("未连接回环 VPN", self.hud)

    def test_control_panel_has_an_explicit_preferred_height(self) -> None:
        # A UIScrollView has no intrinsic height: the menu card needs a preferred height,
        # otherwise Auto Layout collapses it to 0 pt and the opened menu is invisible.
        panel = slice_between(self.hud, "- (void)buildControlPanel {", "- (void)syncPanelUI")
        self.assertIn("preferredCardHeight", panel)
        self.assertIn("constraintEqualToConstant:560.0", panel)
        self.assertIn("constraintLessThanOrEqualToAnchor:backdrop.heightAnchor multiplier:0.94", panel)
        self.assertIn("UILayoutPriorityDefaultHigh", panel)

    def test_hud_menu_releases_virtual_pad_touches(self) -> None:
        # Opening the HUD must release the engine's on-screen pad, otherwise a touch cancelled
        # by the overlay window can leave a virtual right stick held in the game.
        opening = slice_between(self.hud, "- (void)openPanel {", "- (void)closePanel {")
        closing = slice_between(self.hud, "- (void)closePanel {", "- (void)selectPreset:")
        self.assertIn("[self sendEngineActionAsync:2]", opening)
        self.assertIn("sendEngineActionAsync:(self.editedProfile.touch_controls ? 3 : 2)", closing)
        self.assertIn("- (void)sendEngineActionAsync:(int)action", self.hud)
        self.assertIn("dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0)", self.hud)
        self.assertIn("BB_MACHBOX_ACTION_TOUCH_HIDE", self.bridge_h)

    def test_single_left_joycon_right_stick_is_neutral(self) -> None:
        src = self.bus
        self.assertIn("leftOnlyJoyCon", src)
        self.assertIn("@\"joy-con (l)\"", src.lower())
        self.assertIn("raw.rx = 0.0f;", src)
        self.assertIn("raw.ry = 0.0f;", src)

    def test_controller_axis_has_ps4_neutral_deadzone(self) -> None:
        fn = slice_between(self.main, "static uint8_t MCBBAxisToOrbis(", "static void MCBBForwardGamepadToEngine(")
        self.assertIn("const double dead = 0.08;", fn)
        self.assertIn("if (fabs(norm) < dead)", fn)
        self.assertIn("128.0 + norm * 127.0", fn)
        self.assertIn("ext.left_x = 128u;", self.main)
        self.assertIn("ext.right_x = 128u;", self.main)

    def test_control_center_refreshes_existing_shared_controls(self) -> None:
        # Existing shared tabs/controls must stay in place.
        self.assertIn("MCLoc(@\"画质帧率\"", self.ui)
        self.assertIn("MCLoc(@\"显示音频\"", self.ui)
        self.assertIn("MCLoc(@\"震动系统\"", self.ui)
        self.assertIn("self.bbFxSwitches", self.ui)
        self.assertIn("[[BBHapticsManager shared] setHapticsMode", self.ui)
        self.assertIn("[[MCControllerHaptics shared] reloadPreferences]", self.ui)
        self.assertIn("BBMachBoxSaveProfile(self.bbDataDir, &p)", self.ui)


if __name__ == "__main__":
    unittest.main(verbosity=2)

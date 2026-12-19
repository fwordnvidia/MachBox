#!/usr/bin/env python3
"""Host-only contract tests for MachBox v0.5.0 Workstream 2 (Bloodborne HUD merge).

The UIKit layer cannot execute on this macOS host, so these assertions pin the
source-level invariants relied on by the on-device smoke test:
  * one MCUnifiedHUD window/capsule for ARM, x86 and Bloodborne,
  * no independent BBMachBox HUD/window/card UI,
  * the unified Bloodborne tab shares BBMachBoxProfile + machbox_bb_profile.json
    with the library Control Center tab 4,
  * the host PS4 virtual pad carries TP-L/TP-R high bits and emits neutral sticks.
"""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
HUD = ROOT / "container" / "bb_hud_overlay.m"
HUD_H = ROOT / "container" / "bb_hud_overlay.h"
UNIFIED = ROOT / "container" / "unified_hud.m"
UNIFIED_H = ROOT / "container" / "unified_hud.h"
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
        cls.unified = read(UNIFIED)
        cls.unified_h = read(UNIFIED_H)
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
        save = self.hud[self.hud.index("BOOL BBMachBoxSaveProfile("):]
        self.assertIn("BBProfilePath(dataDir)", load)
        self.assertIn("BBProfilePath(dataDir)", save)
        self.assertIn("BBMachBoxProfilePath(dataDir)", slice_between(self.hud, "static NSString *BBProfilePath", "void BBMachBoxQueryScreenEDR"))

    def test_legacy_bb_hud_ui_is_removed(self) -> None:
        self.assertNotIn("BBMachBoxHUDController", self.hud_h)
        self.assertNotIn("BBMachBoxHUDController", self.hud)
        self.assertNotIn("BBMachBoxOverlayWindow", self.hud)
        self.assertNotIn("BBMachBoxOverlayViewController", self.hud)
        self.assertNotIn("BBMachBoxPresentProfileSheet", self.hud_h)
        self.assertNotIn("BBMachBoxHUDController", self.main)
        self.assertNotIn("BBMachBoxOverlayWindow", self.main)
        self.assertNotIn("@interface BBMachBoxOverlayWindow", self.hud)
        # Pure data/profile helpers survive; no second UIWindow/controller remains.
        for sym in ("BBMachBoxLoadProfile", "BBMachBoxSaveProfile", "BBMachBoxProfilePath",
                    "BBMachBoxGameInfoLine", "BBMachBoxShareSaves", "BBMachBoxComputeDimensions",
                    "BBMachBoxQueryScreenEDR", "BBMachBoxPresetDisplayTitle",
                    "BBMachBoxCpuModeShortTitle"):
            self.assertIn(sym, self.hud)
        self.assertNotIn("initWithWindowScene:scene", self.hud)

    def test_lobby_passes_selected_game_dir_to_same_profile(self) -> None:
        self.assertIn("vc.bbDataDir = game.dirPath;", self.main)
        self.assertIn("BBMachBoxLoadProfile(g.dirPath, bbHi, &bbProf);", self.main)
        self.assertIn("BBMachBoxSaveProfile(g.dirPath, &p);", self.main)
        self.assertIn("BBMachBoxLoadProfile(@(gBBDataDirBuf), gBBHighMemAvailable, &gBBActiveProfile);", self.main)
        self.assertIn("bbHud.dataDir = @(gBBDataDirBuf);", self.main)
        self.assertIn("bbHud.profile = gBBActiveProfile;", self.main)
        self.assertNotIn("BBMachBoxPresentProfileSheet(self, g.dirPath", self.main)

    def test_library_and_card_control_center_open_native_tab_3(self) -> None:
        branch = slice_between(self.main, "- (void)openSelectedGameControlCenter {", "- (void)openGraphicsSettings {")
        self.assertIn('isEqualToString:@"bb_native"', branch)
        self.assertIn("openGraphicsSettingsAtTab:3", branch)
        self.assertNotIn("BBMachBoxPresentProfileSheet", branch)
        more = slice_between(self.main, "- (void)openSelectedGameMenu {", "- (void)presentMenuWithTitle:")
        self.assertIn("openSelectedGameControlCenter", more)

    # ② Single-box invariant and pass-through window.
    def test_single_capsule_collapsed_and_single_panel_expanded(self) -> None:
        vis = slice_between(self.unified, "- (void)refreshOverlayVisibilityState {",
                            "- (void)switchToTabIndex:")
        expanded = vis[vis.index("if (self.expanded) {"):vis.index("} else if (self.edgeDocked)")]
        self.assertIn("self.unifiedCapsuleView.hidden = YES;", expanded)
        self.assertIn("self.panelView.hidden = NO;", expanded)
        self.assertIn("self.backdropView.hidden = NO;", expanded)
        self.assertIn("// v0.5.0 single-box invariant", vis)
        self.assertIn("self.miniPerfBarView = nil;", vis)
        self.assertIn("self.fullPerfCardView = nil;", vis)
        self.assertIn("self.touchStripView = nil;", vis)
        self.assertIn("self.touchStripButtons = nil;", vis)
        # No second floating perf/mode box is ever attached to the HUD view.
        self.assertNotIn("addSubview:miniPerf", self.unified)
        self.assertNotIn("addSubview:fullPerf", self.unified)
        self.assertNotIn("addSubview:strip", self.unified)
        self.assertNotIn("self.touchStripView.hidden = !self.touchStripExpanded", self.unified)

    def test_pass_through_window_hit_test_keeps_capsule_panel_pad_kbd(self) -> None:
        win = slice_between(self.unified, "@implementation MCHudPassthroughWindow", "@end")
        self.assertIn("machbox_hud_passthrough_should_intercept", win)
        self.assertIn("self.x86VirtualPadView hitTest", win)
        self.assertIn("self.touchPillView", win)
        self.assertIn("self.builtinKeyboardView", win)
        self.assertIn("return nil;", win)
        self.assertIn("- (BOOL)canBecomeKeyWindow", win)
        self.assertNotIn("return YES;", slice_between(win, "- (BOOL)canBecomeKeyWindow", "- (MachBoxOverlayRect)"))

    # ② Unified Bloodborne attach path and profile callbacks.
    def test_main_attaches_bloodborne_through_unified_hud(self) -> None:
        self.assertIn("MCBloodborneHUDContext *bbHud = [MCBloodborneHUDContext new];", self.main)
        self.assertIn("[[MCUnifiedHUDController shared] configureBloodborneContext:bbHud];", self.main)
        self.assertIn("engineKind:MB_ENGINE_BB", self.main)
        self.assertIn("gameTitle:@\"Bloodborne\"", self.main)
        for prop in ("profile", "telemetryV5Fn", "telemetryFn", "setEffectsV5Fn",
                     "setEffectsFn", "setMetalFxFiFn", "sendActionFn", "setHdrFn",
                     "setAudioModeFn", "setSwapOxFn", "submitTextPromptFn",
                     "restartHandler", "exitHandler", "audioModeChangedHandler",
                     "hapticsToggledHandler"):
            self.assertIn(f"bbHud.{prop} =", self.main)
        self.assertIn("presentNativeTextPromptWithActive:(active != 0)", self.main)
        self.assertIn("MCUnifiedHUDController shared] presentNativeTextPromptWithActive", self.main)

    def test_bloodborne_tab_controls(self) -> None:
        page = slice_between(self.unified, "- (void)buildBloodbornePageInto:", "- (void)onBBFiChanged:")
        for item in (
            "MetalFX 2× 智能插帧", "帧率上限", "SDR 推荐",
            "Auto-HDR (10-bit EDR)", "模型细节 LOD",
            "色差", "动态模糊", "景深", "SSAO", "泛光",
            "游戏AA", "胶片颗粒", "动态阴影",
            "屏幕虚拟手柄", "顶部帧率胶囊常驻", "下次启动 CPU 策略", "自动混合 JIT",
            "纯静态", "返回游戏库", "备份并分享血源存档", "保存并热重启",
            "高帧优先", "均衡", "高画质", "物理减负",
        ):
            self.assertIn(item, page)
        self.assertNotIn("64-bit", page)
        self.assertIn("BBMachBoxGameInfoLine", page)
        self.assertIn("@selector(onBBBackToLibrary)", page)
        self.assertIn("UIAlertController", self.unified)
        self.assertIn("BBMachBoxSaveProfile", self.unified)
        self.assertIn("BBMachBoxLoadProfile", self.unified)
        # One realtime telemetry bar, not a duplicate top+bottom CPU/JIT block.
        self.assertNotIn("self.cpuStatusLabel", self.unified)
        self.assertNotIn("self.statsHeaderLabel", self.unified)
        # Strictly three dynamic BB tabs, with no disabled/fifth segment.
        self.assertIn('@"画质与帧率", @"Graphics & FPS"', self.unified)
        self.assertIn('@"操控与触感", @"Controls & Haptics"', self.unified)
        self.assertIn('@"系统与特效", @"System & Effects"', self.unified)
        self.assertNotIn("setEnabled:NO forSegmentAtIndex", self.unified)
        tabs = slice_between(self.unified, "NSArray<NSString *> *tabTitles", "UISegmentedControl *tabSeg")
        self.assertNotIn("血源", tabs)

    def test_film_grain_bit_10_profile_roundtrip(self) -> None:
        self.assertIn("#define BB_MACHBOX_FX_FILM_GRAIN         (1u << 10)", self.bridge_h)
        self.assertIn("uint32_t m = [dict[@\"effects_mask\"] unsignedIntValue] & 0x7FFU;", self.hud)
        self.assertIn('@"effects_mask": @(profile->effects_mask & 0x7FFU)', self.hud)
        self.assertIn("next.effects_mask &= 0x7FFU;", self.unified)
        self.assertIn("effects_mask = mask & 0x7FFU;", self.unified)
        self.assertIn("BB_MACHBOX_ACTION_FILM_GRAIN_ON", self.unified)
        self.assertNotIn("0x3FFU", self.hud)
        page = slice_between(self.ui, "- (void)buildBloodbornePageIntoStack:", "- (void)bbRefreshBloodborneUI {")
        self.assertIn("p.effects_mask = mask & 0x7FFU;", self.ui)
        self.assertIn("sw.on = ((p.effects_mask & (uint32_t)sw.tag) != 0)", self.ui)

    def test_version_cusa_and_save_backup(self) -> None:
        info = slice_between(self.hud, "NSString *BBMachBoxGameInfoLine(NSString *dataDir) {", "static void BBZipAppendLE16")
        self.assertIn("bb_fingerprint_parse_param_sfo", info)
        self.assertIn("CUSA03173", info)
        self.assertIn("v", info)
        share = self.hud[self.hud.index("BOOL BBMachBoxShareSaves("):]
        self.assertIn("bb_fingerprint_resolve_user_dir", share)
        self.assertIn('stringByAppendingPathComponent:@"savedata"', share)
        self.assertIn("UIActivityViewController", share)
        self.assertIn("0x04034b50u", self.hud)
        self.assertIn("0x02014b50u", self.hud)
        self.assertIn("0x06054b50u", self.hud)
        self.assertIn("crc32(", self.hud)
        self.assertIn("@selector(onBBShareSaves)", self.unified)
        self.assertIn("BBMachBoxShareSaves(self, self.bbContext.dataDir", self.unified)

    def test_hdr_has_fp16_label_and_no_64bit_wording(self) -> None:
        page = slice_between(self.unified, "- (void)buildBloodbornePageInto:", "- (void)onBBFiChanged:")
        self.assertIn("SDR 推荐", page)
        self.assertIn("Auto-HDR (10-bit EDR)", page)
        self.assertNotIn("64-bit", page)
        self.assertNotIn("Auto-HDR 64-bit", self.unified)
        self.assertIn("BB_MACHBOX_HDR_PUMBO", self.unified)

    # ② Host PS4 virtual pad + TP-L/TP-R high bits.
    def test_virtual_pad_has_bb_ps4_layout(self) -> None:
        pad = slice_between(self.unified, "@implementation MCX86VirtualPadView", "@interface MCUnifiedHUDViewController")
        self.assertIn("bloodborneLayout:(BOOL)bloodborne", self.unified)
        self.assertIn("bloodborneLayout:isBB", self.unified)
        self.assertIn("0x0040", pad)  # L3
        self.assertIn("0x0080", pad)  # R3
        self.assertIn("0x40000000", pad)  # TP-L
        self.assertIn("0x20000000", pad)  # TP-R
        self.assertIn('@"TP-L"', pad)
        self.assertIn('@"TP-R"', pad)
        self.assertIn('@"Options"', pad)
        self.assertIn('@"L3"', pad)
        self.assertIn('@"R3"', pad)
        self.assertIn("self.bloodborneLayout ? @\"ps\"", pad)

    def test_virtual_pad_neutral_release_and_high_bits(self) -> None:
        pad = slice_between(self.unified, "@implementation MCX86VirtualPadView", "@interface MCUnifiedHUDViewController")
        self.assertIn("- (void)resetToNeutralAndEmit", pad)
        self.assertIn("neutral.lx = 0; neutral.ly = 0; neutral.rx = 0; neutral.ry = 0;", pad)
        self.assertIn("setVirtualPadState:neutral connected:YES", pad)
        self.assertIn("- (void)touchesEnded:", pad)
        self.assertIn("- (void)touchesCancelled:", pad)
        self.assertIn("[self resetToNeutralAndEmit];", pad)
        self.assertIn("[self.x86VirtualPadView resetToNeutralAndEmit];", self.unified)
        self.assertIn("self.x86VirtualPadView.hidden = YES;", self.unified)
        self.assertIn("self.buttonMask |= (uint32_t)b.tag;", pad)
        self.assertIn("self.buttonMask &= ~((uint32_t)b.tag);", pad)
        self.assertIn("@property (nonatomic, assign) uint32_t buttonMask;", self.unified)

    def test_gamepad_bus_preserves_high_bits_and_forwards_touchpad(self) -> None:
        self.assertIn("@property (atomic, readonly) uint32_t lastButtons;", self.bus_h)
        self.assertIn("- (void)publishButtons:(uint32_t)buttons connected:(BOOL)connected", self.bus)
        self.assertIn("uint16_t buttons;", read(ROOT / "container" / "include" / "madeira_bridge.h"))
        self.assertIn("const uint32_t x = st->buttons;", self.main)
        self.assertIn("MACHBOX_HOST_PAD_TOUCHPAD_LEFT", self.main)
        self.assertIn("MACHBOX_HOST_PAD_TOUCHPAD_RIGHT", self.main)
        self.assertIn("0x40000000", slice_between(self.unified, "@implementation MCX86VirtualPadView", "@interface MCUnifiedHUDViewController"))
        self.assertIn("0x20000000", slice_between(self.unified, "@implementation MCX86VirtualPadView", "@interface MCUnifiedHUDViewController"))

    def test_unified_hud_test_hooks(self) -> None:
        self.assertIn('getenv("MC_UNIFIED_HUD_SELFTEST")', self.unified)
        self.assertIn('getenv("MC_UNIFIED_HUD_SELFTEST_DELAY")', self.unified)
        self.assertIn("vpad_push vpad_release menu_open menu_close done", self.unified)
        self.assertIn("selftestPushRightStickX", self.unified)
        self.assertIn("setNormalizedX", self.unified)
        self.assertIn('getenv("MC_UNIFIED_HUD_UI_TEST")', self.unified)
        self.assertIn('getenv("MC_UNIFIED_HUD_UI_TEST_DELAY")', self.unified)
        self.assertIn('getenv("MC_UNIFIED_HUD_UI_TEST_CLOSE")', self.unified)
        self.assertIn('getenv("MC_UNIFIED_HUD_UI_TEST_OPEN_AFTER")', self.unified)
        self.assertIn('getenv("MC_UNIFIED_HUD_UI_TEST_OPEN")', self.unified)
        self.assertIn("[MC_UNIFIED_HUD_UI_TEST] open", self.unified)

    def test_hud_menu_releases_virtual_pad_touches(self) -> None:
        opening = slice_between(self.unified, "- (void)setExpanded:(BOOL)expanded {", "- (void)toggleExpanded")
        self.assertIn("[self.x86VirtualPadView resetToNeutralAndEmit];", opening)
        self.assertIn("self.x86VirtualPadView.hidden = YES;", opening)
        self.assertIn("self.virtualPadWasVisibleBeforePanel = YES;", opening)
        # The engine no longer owns an on-screen pad; releasing the host virtual
        # pad to exact neutral before hiding it is what prevents held sticks.
        self.assertIn("if (self.x86VirtualPadView && !self.x86VirtualPadView.hidden) {", opening)
        self.assertIn("self.x86VirtualPadView.hidden = YES;", opening)

    def test_controller_axis_has_ps4_neutral_deadzone(self) -> None:
        fn = slice_between(self.main, "static uint8_t MCBBAxisToOrbis(", "static void MCBBForwardGamepadToEngine(")
        self.assertIn("const double dead = 0.08;", fn)
        self.assertIn("if (fabs(norm) < dead)", fn)
        self.assertIn("128.0 + norm * 127.0", fn)
        self.assertIn("ext.left_x = 128u;", self.main)
        self.assertIn("ext.right_x = 128u;", self.main)

    def test_single_left_joycon_right_stick_is_neutral(self) -> None:
        src = self.bus
        self.assertIn("leftOnlyJoyCon", src)
        self.assertIn("@\"joy-con (l)\"", src.lower())
        self.assertIn("raw.rx = 0.0f;", src)
        self.assertIn("raw.ry = 0.0f;", src)

    # ③ Native Control Center tab 4 remains the profile editor shared with the HUD.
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

    def test_control_center_refreshes_existing_shared_controls(self) -> None:
        self.assertIn("MCLoc(@\"画质帧率\"", self.ui)
        self.assertIn("MCLoc(@\"显示音频\"", self.ui)
        self.assertIn("MCLoc(@\"震动系统\"", self.ui)
        self.assertIn("self.bbFxSwitches", self.ui)
        self.assertIn("[[BBHapticsManager shared] setHapticsMode", self.ui)
        self.assertIn("[[MCControllerHaptics shared] reloadPreferences]", self.ui)
        self.assertIn("BBMachBoxSaveProfile(self.bbDataDir, &p)", self.ui)


if __name__ == "__main__":
    unittest.main(verbosity=2)

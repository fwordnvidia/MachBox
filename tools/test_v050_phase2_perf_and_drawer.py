#!/usr/bin/env python3
"""v0.5.0 Phase-2 source contracts: tiered BB QoS, zero-dark-cost FI, non-asset
memory patches, and the right-side glass drawer with three dynamic tabs.

These are host-only source-level assertions (UIKit and the iOS engine cannot run in
this unittest process). The device A/B numbers live in the Phase-2 report.
"""
from __future__ import annotations

import os
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UNIFIED = ROOT / "container" / "unified_hud.m"
BB_H = ROOT / "container" / "bb_hud_overlay.h"
BB_M = ROOT / "container" / "bb_hud_overlay.m"
MAIN = ROOT / "container" / "main.m"
RUNTIME = Path(os.environ.get(
    "BLOODBORNE_RUNTIME",
    str(Path(__file__).resolve().parent.parent.parent / "bloodborne-runtime"),
))


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a + len(start))
    return src[a:b]


@unittest.skipUnless(RUNTIME.is_dir(), "bloodborne-runtime checkout not available")
class Phase2PerfContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.threads = read(RUNTIME / "src/runtime_thread.c")
        cls.cpp_threads = read(RUNTIME / "gpu/shim/bbport_threads.h")
        cls.mfx = read(RUNTIME / "gpu/shim/bbport_metalfx.mm")
        cls.mfx_h = read(RUNTIME / "gpu/shim/bbport_metalfx.h")
        cls.present = read(RUNTIME / "gpu/shadps4/video_core/renderer_metal/mtl_present.mm")
        cls.patches = read(RUNTIME / "src/runtime_patches.c")
        cls.main = read(MAIN)
        cls.bb_h = read(BB_H)
        cls.bb_m = read(BB_M)

    def test_three_tier_qos_ladder(self) -> None:
        t = self.threads
        self.assertIn("BB_QOS_MODE", t)
        self.assertIn('const char *v=getenv("BB_QOS_MODE");', t)
        # Tier 1: game, renderer, host recorders/GPU command processor.
        self.assertIn('if (!strcmp(name,"bb:game") || strstr(name,"GXRender") || strstr(name,"VkRecorder") ||', t)
        self.assertIn('strstr(name,"GpuCommandProcessor"))', t)
        # Tier 2: per-frame fork/join workers; USER_INITIATED and zero sleep backoff.
        self.assertIn('strstr(name,"GXWorker")', t)
        self.assertIn('strstr(name,"HavokWorker")', t)
        self.assertIn("pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED,0);", t)
        self.assertIn("pthread_set_qos_class_self_np(QOS_CLASS_UTILITY,0);", t)
        self.assertIn("bb_game_thread_priority();", t)
        # UI elements made in C++ (VkRecorder, GpuCommandProcessor, draw prep) follow the mode.
        self.assertIn("inline int QosMode()", self.cpp_threads)
        self.assertIn('std::getenv("BB_QOS_MODE")', self.cpp_threads)
        self.assertIn("QOS_CLASS_USER_INTERACTIVE", self.cpp_threads)
        self.assertIn("QOS_CLASS_USER_INITIATED", self.cpp_threads)
        # Only UTILITY threads pay the 4-spin / 75 us backoff.
        y = between(t, "static ABI int32_t thread_yield", "static ABI int32_t thread_get_prio")
        self.assertIn('QOS_CLASS_UTILITY', y)
        self.assertIn('usleep(75)', y)

    def test_zero_dark_cost_when_fi_is_off_or_yielded(self) -> None:
        m = self.mfx
        self.assertIn("bool FrameInterpEffective(double sim_dt)", m)
        self.assertIn("void UpdateSteadyPolicy(FrameInterpState& s, double sim_dt, bool reset_hint)", m)
        self.assertIn("FrameInterpEffective(double sim_dt);", self.mfx_h)
        # Both capture entry points bail out in the adaptive steady-yield state.
        scene = between(m, "void CaptureFrameInterpScene(const FrameInterpScene& scene)", "void CaptureFrameInterpUi(")
        self.assertIn("if (s.steady_yielded) {\n            return;", scene)
        ui = between(m, "void CaptureFrameInterpUi(void* command_buffer", "bool EncodeInterpolatedFrame(")
        self.assertIn("if (s.steady_yielded || !s.supported", ui)
        # Present asks the policy before opening a MetalFX command buffer / taking the FI branch.
        self.assertIn("const bool fi_env_enabled = BbMetalFx::IsFrameInterpEnabled();", self.present)
        self.assertIn("const bool fi_enabled = fi_env_enabled && BbMetalFx::FrameInterpEffective(sim_dt_s);", self.present)
        self.assertIn("sim_p50_ms", self.present)

    def test_non_asset_memory_patch_switches(self) -> None:
        p = self.patches
        self.assertIn('env_or("BB_PATCH_LOW_PHYSICS", "0")', p)
        self.assertIn('names_add(&names, "Lower object/corpse physics"', p)
        self.assertIn('env_or("BB_PATCH_PERF", "0")', p)
        self.assertIn('names_add(&names, "Performance Patch (perf increase)"', p)
        self.assertIn('env_or("BB_PATCH_LIGHT_GRID", "0")', p)
        self.assertIn('names_add(&names, "1080p Light Grid (READ NOTES)"', p)
        # The Light Grid patch is skipped when the Performance Patch already contains it.
        grid = p[p.index('BB_PATCH_LIGHT_GRID'):]
        self.assertIn('!names_has(&names, "Performance Patch (perf increase)")', grid[:500])

    def test_low_physics_profile_roundtrip_and_env(self) -> None:
        self.assertIn("int32_t low_physics;", self.bb_h)
        self.assertIn('dict[@"low_physics"]', self.bb_m)
        self.assertIn('@"low_physics": @(profile->low_physics ? 1 : 0)', self.bb_m)
        self.assertIn('setenv("BB_PATCH_LOW_PHYSICS", gBBActiveProfile.low_physics ? "1" : "0", 0);', self.main)


class Phase2DrawerContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.hud = read(UNIFIED)

    def test_right_side_glass_geometry(self) -> None:
        h = self.hud
        self.assertIn("UIBlurEffectStyleSystemThinMaterialDark", h)   # collapsed capsule
        self.assertIn("UIBlurEffectStyleSystemChromeMaterialDark", h)  # expanded drawer
        self.assertIn("panelWidthPref", h)
        self.assertIn("[panel.widthAnchor constraintEqualToConstant:372.0]", h)
        self.assertIn("[panel.widthAnchor constraintLessThanOrEqualToAnchor:self.view.widthAnchor multiplier:0.44]", h)
        self.assertIn("[panel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10]", h)
        self.assertIn("[panel.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-10]", h)
        self.assertIn("[panel.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-10]", h)
        self.assertIn("panel.layer.cornerRadius = 22;", h)
        self.assertIn("panel.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.12].CGColor;", h)
        self.assertIn("panelScrim.backgroundColor = [UIColor colorWithRed:18.0 / 255.0 green:18.0 / 255.0 blue:22.0 / 255.0 alpha:0.68];", h)
        self.assertIn("backdrop.backgroundColor = UIColor.clearColor;", h)
        # No center modal card and no full-screen dimming scrim.
        self.assertNotIn("[panel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor]", h)
        self.assertNotIn("[panel.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor]", h)

    def test_capsule_is_single_mini_pill_and_hidden_when_expanded(self) -> None:
        h = self.hud
        cap = between(h, "// Collapsed state: one frosted-glass mini capsule", "// Semi-hidden edge-dock handle")
        self.assertIn("capsule.layer.cornerRadius = 15;", h)
        self.assertIn("[capsule.heightAnchor constraintEqualToConstant:30]", h)
        self.assertIn("dot.layer.cornerRadius = 3.0;", cap)
        self.assertIn("[dot.widthAnchor constraintEqualToConstant:6.0]", cap)
        self.assertIn("[dot.heightAnchor constraintEqualToConstant:6.0]", cap)
        self.assertIn("monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightSemibold", cap)
        self.assertIn("gearshape.fill", cap)
        self.assertIn("self.unifiedCapsuleView = capsule;", cap)
        vis = between(h, "- (void)refreshOverlayVisibilityState {", "- (void)switchToTabIndex:")
        expanded = vis[vis.index("if (self.expanded) {"):vis.index("} else if (self.edgeDocked)")]
        self.assertIn("self.unifiedCapsuleView.hidden = YES;", expanded)
        self.assertIn("self.panelView.hidden = NO;", expanded)
        # Compose the capsule FPS text with the mode suffix.
        self.assertIn('self.compactFpsLabel.text = [NSString stringWithFormat:@"%@ FPS · %@", fpsCompact, compactMode];', h)

    def test_header_telemetry_and_three_dynamic_tabs(self) -> None:
        h = self.hud
        hdr = between(h, "// Compact header: clean game name", "// The one and only live telemetry line")
        self.assertIn("NSString *rawTitle = (self.gameTitle.length ? self.gameTitle : @\"MachBox\");", hdr)
        self.assertIn("NSRange shortSep = [rawTitle rangeOfString:@\":\"];", hdr)
        self.assertIn("titleLbl.text = displayTitle;", hdr)
        self.assertIn('@"xmark"', hdr)
        self.assertIn("hdrRow.heightAnchor constraintEqualToConstant:44.0", hdr)
        self.assertIn("tempPill.layer.cornerRadius = 12.0", hdr)
        self.assertIn("[tempPill.heightAnchor constraintEqualToConstant:24.0]", hdr)
        self.assertIn("badge.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];", hdr)
        self.assertNotIn("MachBox HUD ·", h)
        # One telemetry line only.
        self.assertEqual(h.count('@"bb_hud_live_status"'), 1)
        self.assertIn("telemetry.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];", h)
        # Three engine-specific tab sets; no fifth tab, no disabled segment.
        tabs = between(h, "NSArray<NSString *> *tabTitles = isBB", "UISegmentedControl *tabSeg")
        self.assertIn('@"画质与帧率", @"Graphics & FPS"', tabs)
        self.assertIn('@"操控与触感", @"Controls & Haptics"', tabs)
        self.assertIn('@"系统与特效", @"System & Effects"', tabs)
        self.assertIn('@"显示与容器", @"Display & Container"', tabs)
        self.assertIn('@"触控与键鼠", @"Touch & Input"', tabs)
        self.assertIn('@"画质与插帧", @"Graphics & Frame Gen"', tabs)
        self.assertNotIn("血源", tabs)
        self.assertNotIn("setEnabled:NO forSegmentAtIndex", h)
        self.assertIn("NSMutableArray<UIStackView *> *pagesMut = [NSMutableArray arrayWithObjects:page0, page1, page2, nil];", h)
        self.assertIn("self.hudTabPages = pages;", h)

    def test_bb_three_pages_content(self) -> None:
        page = between(self.hud, "- (void)buildBloodbornePageInto:", "- (void)onBBFiChanged:")
        # Tab 0 画质与帧率
        for item in ("高帧优先", "均衡", "高画质", "360→540", "360→1080",
                     "540→1080", "630→1260", "30", "60", "无限制",
                     "MetalFX 2× 智能插帧", "SDR 推荐", "Auto-HDR (10-bit EDR)"):
            self.assertIn(item, page)
        # Tab 1 操控与触感
        for item in ("屏幕虚拟手柄", "顶部帧率胶囊常驻", "当前外接手柄", "无马达手柄自动回退机身 Taptic Engine",
                     "关", "自动", "原生", "音频", "轻震", "重震", "音频脉冲"):
            self.assertIn(item, page)
        # Tab 2 系统与特效
        for item in ("画面细节与减负", "模型细节 LOD", "动态阴影", "SSAO", "景深", "泛光",
                     "游戏AA", "色差", "动态模糊", "胶片颗粒", "物理减负",
                     "引擎与会话", "下次启动 CPU 策略", "自动混合 JIT", "纯静态",
                     "保存并热重启", "返回游戏库"):
            self.assertIn(item, page)
        # The red secondary back button uses the specified colour and 40 pt height.
        self.assertIn("backgroundColor = [UIColor colorWithRed:255.0 / 255.0 green:69.0 / 255.0 blue:58.0 / 255.0 alpha:0.18];", page)
        self.assertIn("[back setTitleColor:[UIColor colorWithRed:1.0 green:0.41 blue:0.38 alpha:1.0] forState:UIControlStateNormal];", page)
        self.assertIn("[back.heightAnchor constraintEqualToConstant:40.0]", page)

    def test_segmented_factory_and_section_cards(self) -> None:
        h = self.hud
        self.assertIn("static void MCHudStyleSegmented(UISegmentedControl *seg, BOOL isTopTabBar)", h)
        self.assertIn("seg.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];", h)
        self.assertIn("[UIColor colorWithWhite:1.0 alpha:0.22]", h)
        self.assertIn("[UIColor colorWithRed:0.04 green:0.52 blue:1.00 alpha:0.92]", h)
        self.assertIn("NSForegroundColorAttributeName: [UIColor colorWithRed:0.92 green:0.92 blue:0.96 alpha:0.80]", h)
        self.assertIn("NSForegroundColorAttributeName: UIColor.whiteColor", h)
        self.assertIn("NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium]", h)
        self.assertIn("NSFontAttributeName: [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold]", h)
        self.assertIn("seg.focusEffect = nil;", h)
        self.assertIn("seg.layer.borderWidth = 0;", h)
        self.assertIn("seg.apportionsSegmentWidthsByContent = YES;", h)
        self.assertIn("static UIView *MCHudMakeSectionCard(NSString *title, NSArray<UIView *> *rows)", h)
        self.assertIn("heading.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];", h)
        self.assertIn("card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];", h)
        self.assertIn("card.layer.cornerRadius = 14.0;", h)
        self.assertIn("[row.heightAnchor constraintGreaterThanOrEqualToConstant:42.0].active = YES;", h)
        self.assertIn("divider.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.08];", h)
        self.assertIn("[divider.heightAnchor constraintEqualToConstant:0.5].active = YES;", h)
        self.assertIn("sw.onTintColor = [UIColor colorWithRed:0.19 green:0.82 blue:0.35 alpha:1.0];", h)
        self.assertIn("CGAffineTransformMakeScale(0.88, 0.88)", h)
        # Every segmented control/switch in the tree goes through the factory.
        self.assertIn("MCHudStyleControlTree(self.view, self.hudTabSeg);", h)
        self.assertNotIn("MCHudSegmentedControl", h)

    def test_old_cyan_focus_row_outline_is_gone(self) -> None:
        fn = between(self.hud, "- (void)highlightFocusRow {", "\n- (void)handleHudPadUp")
        self.assertNotIn("borderWidth = (self.expanded", fn)
        self.assertNotIn("0.35 green:0.85 blue:1.0", fn)
        self.assertIn("v.layer.borderWidth = 0.0;", fn)

    def test_drawer_animation_and_old_controls_gone(self) -> None:
        h = self.hud
        expanded = between(h, "- (void)setExpanded:(BOOL)expanded {", "- (void)toggleExpanded")
        self.assertIn("usingSpringWithDamping:0.88", expanded)
        self.assertIn("UIView animateWithDuration:0.22", expanded)
        self.assertIn("CGAffineTransformMakeTranslation(off, 0.0)", expanded)
        # The old centered title, text Done button and five-tab BB configuration are gone.
        self.assertNotIn("MachBox HUD · %@ (%@)", h)
        self.assertNotIn('[doneBtn setTitle:MCLoc(@"完成", @"Done")', h)
        self.assertNotIn("setEnabled:NO forSegmentAtIndex:1", h)
        # Legacy four-page section stacks still feed the three pages for x86/ARM.
        self.assertIn("[self buildBloodborneControlsPageInto:page1];", h)
        self.assertIn("[self buildBloodborneSystemPageInto:page2];", h)


if __name__ == "__main__":
    unittest.main(verbosity=2)

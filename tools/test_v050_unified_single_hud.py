#!/usr/bin/env python3
"""MachBox v0.5.0 CP1 host-only contract tests: single-box MCUnifiedHUD + pure backend.

These pin the source-level invariants that cannot be executed in a macOS unit-test
process (UIKit + the iOS engine build):
  1. Expanding the unified panel hides the collapsed capsule, so the screen shows
     exactly one box (panel) and never a second status/perf/touch pill.
  2. The Bloodborne page renders exactly one live FPS/JIT/temp status line (no
     duplicated CPU/JIT block) and uses the accurate SDR / Auto-HDR (10-bit EDR) wording.
  3. The iOS engine build strips bbport Dear ImGui/OverlayRing and every implicit
     input source (SDL gamepad/sensor, touch->mouse, mouse look, keyboard, pad file)
     so the host external pad is the only input; the host PS4 virtual pad emits
     TP-L/TP-R bits and forces both sticks back to neutral on every release path.
"""
from __future__ import annotations

import os
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAIN = ROOT / "container" / "main.m"
UNIFIED = ROOT / "container" / "unified_hud.m"
BB_DATA = ROOT / "container" / "bb_hud_overlay.m"
BRIDGE_H = ROOT / "container" / "include" / "bb_machbox_bridge.h"

RUNTIME = Path(os.environ.get(
    "BLOODBORNE_RUNTIME",
    "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime",
))


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8")


def between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a + len(start))
    return src[a:b]


@unittest.skipUnless(RUNTIME.is_dir(), "bloodborne-runtime checkout not available")
class UnifiedSingleHudTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.main = read(MAIN)
        cls.unified = read(UNIFIED)
        cls.bb_data = read(BB_DATA)
        cls.bridge_h = read(BRIDGE_H)
        cls.window = read(RUNTIME / "gpu" / "shim" / "window.cpp")
        cls.pad = read(RUNTIME / "src" / "runtime_pad.c")
        cls.overlay = read(RUNTIME / "gpu" / "shim" / "bbport_overlay.cpp")
        cls.mtl_present = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_metal" / "mtl_present.mm")
        cls.vk_presenter = read(RUNTIME / "gpu" / "shadps4" / "video_core" / "renderer_vulkan" / "vk_presenter.cpp")
        cls.bridge_m = read(RUNTIME / "ios" / "machbox_bridge" / "bb_machbox_bridge.m")

    # ① Expanded panel = exactly one box; the collapsed capsule is hidden.
    def test_expanded_panel_hides_capsule_and_no_second_box(self) -> None:
        vis = between(self.unified, "- (void)refreshOverlayVisibilityState {", "- (void)switchToTabIndex:")
        expanded = vis[vis.index("if (self.expanded) {"):vis.index("} else if (self.edgeDocked)")]
        self.assertIn("self.unifiedCapsuleView.hidden = YES;", expanded)
        self.assertIn("self.panelView.hidden = NO;", expanded)
        self.assertIn("self.backdropView.hidden = NO;", expanded)
        # The legacy second boxes are dropped from the hierarchy entirely.
        self.assertIn("self.miniPerfBarView = nil;", vis)
        self.assertIn("self.fullPerfCardView = nil;", vis)
        self.assertIn("self.touchStripView = nil;", vis)
        self.assertNotIn("addSubview:miniPerf", self.unified)
        self.assertNotIn("addSubview:fullPerf", self.unified)
        # One pass-through window, no independent Bloodborne overlay window/controller.
        self.assertEqual(self.unified.count("MCHudPassthroughWindow alloc]"), 1)
        for gone in ("BBMachBoxHUDController", "BBMachBoxOverlayWindow", "BBMachBoxHUDViewController"):
            self.assertNotIn(gone, self.main)
            self.assertNotIn(gone, self.bb_data)
        self.assertIn("MCUnifiedHUDController shared] attachToWindowScene:", self.main)
        for kind in ("MB_ENGINE_ARM", "MB_ENGINE_X86_MADEIRA", "MB_ENGINE_BB"):
            self.assertIn(f"engineKind:{kind}", self.main)
        # Simulator HUD demo hook exists for all three engine kinds.
        self.assertIn('getenv("MC_HUD_DEMO_KIND")', self.main)
        self.assertIn("MC_UNIFIED_HUD_UI_TEST", self.unified)

    # ② One live telemetry line and the new right-side drawer labels.
    def test_single_live_status_and_hdr_wording(self) -> None:
        page = between(self.unified, "- (void)buildBloodbornePageInto:", "- (void)onBBFiChanged:")
        # One live telemetry line for the whole drawer, created in viewDidLoad (not per-tab).
        self.assertIn('telemetry.accessibilityIdentifier = @"bb_hud_live_status";', self.unified)
        self.assertIn('FPS --  ·  ⚡ HYBRID JIT (--)  ·  --p→--p SDR', self.unified)
        self.assertIn("self.hudTelemetryLabel = telemetry;", self.unified)
        self.assertIn("self.bbStatusLabel = telemetry;", self.unified)
        self.assertEqual(self.unified.count('@"bb_hud_live_status"'), 1)
        # The old duplicated CPU/JIT status section heading is gone.
        self.assertNotIn("CPU / JIT 状态", self.unified)
        self.assertNotIn("CPU/JIT 状态", self.unified)
        # Accurate HDR labels; no misleading 64-bit wording.
        self.assertIn("SDR 推荐", page)
        self.assertIn("Auto-HDR (10-bit EDR)", page)
        self.assertNotIn("Auto-HDR 64-bit", self.unified)
        self.assertNotIn("64-bit", page)
        # All BB controls are wired to the shared profile + engine callbacks.
        for item in ("MetalFX 2× 智能插帧", "帧率上限", "模型细节 LOD", "胶片颗粒",
                     "下次启动 CPU 策略", "返回游戏库", "保存并热重启", "物理减负",
                     "屏幕虚拟手柄", "顶部帧率胶囊常驻", "轻震", "重震", "音频脉冲"):
            self.assertIn(item, page)
        self.assertIn("BBMachBoxSaveProfile", self.unified)
        self.assertIn("BBMachBoxLoadProfile", self.unified)
        self.assertIn("machbox_bb_profile.json", self.bb_data)
        # The screen behind the drawer stays live: no full-screen dark scrim.
        self.assertIn("backdrop.backgroundColor = UIColor.clearColor;", self.unified)

    # ③ Host virtual pad: PS4 layout, TP-L/TP-R high bits, forced neutral release.
    def test_host_ps4_pad_touchpad_bits_and_neutral_release(self) -> None:
        pad = between(self.unified, "@implementation MCX86VirtualPadView", "@interface MCUnifiedHUDViewController")
        for item in ('@"TP-L"', '@"TP-R"', "@\"Options\"", "@\"L3\"", "@\"R3\"",
                     "0x40000000", "0x20000000", "0x0040", "0x0080"):
            self.assertIn(item, pad)
        self.assertIn("bloodborneLayout:isBB", self.unified)
        self.assertIn("MACHBOX_HOST_PAD_TOUCHPAD_LEFT", pad)
        self.assertIn("MACHBOX_HOST_PAD_TOUCHPAD_RIGHT", pad)
        # Neutral on finger lift / cancel / hidden / panel expand.
        self.assertIn("- (void)touchesEnded:", pad)
        self.assertIn("- (void)touchesCancelled:", pad)
        self.assertIn("[self resetToNeutralAndEmit];", pad)
        self.assertIn("neutral.lx = 0; neutral.ly = 0; neutral.rx = 0; neutral.ry = 0;", pad)
        self.assertIn("if (hidden) {\n        self.editingLayout = NO;", pad)
        self.assertIn("[self resetToNeutralAndEmit];", between(self.unified, "- (void)setHidden:(BOOL)hidden", "- (void)touchesEnded:"))
        expanded = between(self.unified, "- (void)setExpanded:(BOOL)expanded {", "- (void)toggleExpanded")
        self.assertIn("[self.x86VirtualPadView resetToNeutralAndEmit];", expanded)
        # High bits survive the bus and land in the BB host pad ABI.
        self.assertIn("MACHBOX_HOST_PAD_TOUCHPAD_LEFT", self.main)
        self.assertIn("MACHBOX_HOST_PAD_TOUCHPAD_RIGHT", self.main)
        self.assertIn("BB_MACHBOX_PAD_TOUCHPAD_LEFT", self.main)
        self.assertIn("BB_MACHBOX_PAD_TOUCHPAD_RIGHT", self.main)
        self.assertIn("#define BB_MACHBOX_PAD_TOUCHPAD_LEFT  (1u << 30)", self.bridge_h)
        self.assertIn("#define BB_MACHBOX_PAD_TOUCHPAD_RIGHT (1u << 29)", self.bridge_h)

    # ③ Engine: ImGui/OverlayRing off, SDL/inputs off, host pad only.
    def test_engine_imgui_and_overlay_ring_disabled(self) -> None:
        self.assertIn("bool HostOwned()", self.overlay)
        self.assertIn('std::getenv("BB_HOST_OWNED_INPUT")', self.overlay)
        # Visibility is always false in host-owned mode -> presenter skips overlay pass.
        self.assertIn("return HostOwned() ? false : menu_open.load();", self.overlay)
        self.assertIn("BbOverlay::Visible()", self.vk_presenter)
        # Metal present drops the OverlayRing texture entirely; Scaleform fi_ui_tex stays.
        self.assertIn("static bool HostOwnedNoOverlay()", self.mtl_present)
        self.assertIn("if (HostOwnedNoOverlay()) {\n        info.overlay = {};", self.mtl_present)
        self.assertIn("fi_ui_tex", self.mtl_present)
        # The bridge flips the mode before the engine starts.
        self.assertIn('setenv("BB_HOST_OWNED_INPUT", "1", 1);', self.bridge_m)

    def test_engine_implicit_input_sources_disabled(self) -> None:
        w = self.window
        self.assertIn("ApplyHostOwnedSdlHints()", w)
        self.assertIn('SDL_SetHint(SDL_HINT_TOUCH_MOUSE_EVENTS, "0")', w)
        self.assertIn('SDL_SetHint(SDL_HINT_MOUSE_TOUCH_EVENTS, "0")', w)
        self.assertIn('SDL_SetHint("SDL_ACCELEROMETER_AS_JOYSTICK", "0")', w)
        self.assertIn('SDL_SetHint(SDL_HINT_JOYSTICK_ALLOW_BACKGROUND_EVENTS, "0")', w)
        self.assertIn("SDL_InitSubSystem(host_owned ? SDL_INIT_VIDEO : (SDL_INIT_VIDEO | SDL_INIT_GAMEPAD))", w)
        self.assertNotIn("SDL_INIT_SENSOR", w)

        p = self.pad
        self.assertIn('getenv("BB_HOST_OWNED_INPUT")', p)
        self.assertIn('getenv("BB_ENABLE_TEST_PAD_FILE")', p)
        # Host-owned sample never reaches the SDL keyboard/mouse/SDL-pad path.
        sample = between(p, "static void sample(PadData *d) {", "static ABI int32_t pad_init(")
        self.assertIn("if (host_owned_input()) {\n        sample_host_owned(d);", sample)
        self.assertIn('if (test_enable && !strcmp(test_enable, "1")) {', sample)
        # No unconditional gamepad/sensor init; gamepad polling is gated.
        self.assertNotIn("SDL_INIT_SENSOR", p)
        self.assertNotIn("SDL_INIT_JOYSTICK", p)
        # Device builds force host-owned mode even if the env var were never set.
        self.assertIn("TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR", p)
        self.assertIn("TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR", self.overlay)
        self.assertIn("if (host_owned_input()) return NULL;", p)
        # Neutral defaults (128/128/128/128, triggers 0, buttons 0) when no host pad.
        self.assertIn("d->left_x=d->left_y=d->right_x=d->right_y=128;", p)
        self.assertIn("if (!ext.connected) {\n        return;", p)
        # Host-only touchpad side bits never leak into PadData.buttons.
        self.assertIn("d->buttons&=~(uint32_t)(BB_MACHBOX_PAD_TOUCHPAD_LEFT | BB_MACHBOX_PAD_TOUCHPAD_RIGHT);", p)

    def test_engine_has_no_other_pad_touch_controls(self) -> None:
        touch = read(RUNTIME / "gpu" / "shim" / "bbport_touch_controls.cpp")
        self.assertIn("if (BbOverlay::HostOwned()) return false;", touch)
        bbgpu = read(RUNTIME / "gpu" / "shim" / "bbgpu.cpp")
        self.assertIn("BbOverlay::HostOwned()", bbgpu)


if __name__ == "__main__":
    unittest.main(verbosity=2)

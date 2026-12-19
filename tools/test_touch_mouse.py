#!/usr/bin/env python3
"""Deterministic C + ABI + UI tests for MachBox v0.4.1 touch-mouse engine."""
from __future__ import annotations
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()


import ctypes
import os
import platform
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CONTAINER = os.path.join(ROOT, "container")


C_HARNESS = r'''
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "touch_mouse_core.h"

static void test_aspect_fit_ultrawide_and_ipad(void) {
    // 1) iPhone Air / Pro ultrawide: 2532x1170 showing 1920x1080 (16:9) -> pillarboxed left/right
    MachBoxViewportRect vp;
    machbox_touch_compute_aspect_fit_rect(2532.0f, 1170.0f, 1920.0f, 1080.0f, &vp);
    // Game height fills 1170, width = 1170 * (16/9) = 2080, side bar = (2532 - 2080)/2 = 226
    assert(vp.h > 1169.5f && vp.h < 1170.5f);
    assert(vp.w > 2079.5f && vp.w < 2080.5f);
    assert(vp.x > 225.5f && vp.x < 226.5f);
    assert(vp.y >= -0.1f && vp.y <= 0.1f);

    int32_t nx = -1, ny = -1, px = -1, py = -1;
    // Left black bar clamps to 0
    machbox_touch_map_to_norm65535(&vp, 10.0f, 585.0f, &nx, &ny, &px, &py);
    assert(nx == 0 && px == 0);
    // Exact top-left of game area -> (0, 0)
    machbox_touch_map_to_norm65535(&vp, vp.x, vp.y, &nx, &ny, &px, &py);
    assert(nx == 0 && ny == 0 && px == 0 && py == 0);
    // Exact bottom-right of game area -> (65535, 65535)
    machbox_touch_map_to_norm65535(&vp, vp.x + vp.w, vp.y + vp.h, &nx, &ny, &px, &py);
    assert(nx == 65535 && ny == 65535 && px == 1919 && py == 1079);
    // Right black bar clamps X to 65535
    machbox_touch_map_to_norm65535(&vp, 2520.0f, 0.0f, &nx, &ny, &px, &py);
    assert(nx == 65535 && ny == 0);

    // 2) iPad Pro 4:3: 2732x2048 showing 1920x1080 -> letterboxed top/bottom
    MachBoxViewportRect ipad_vp;
    machbox_touch_compute_aspect_fit_rect(2732.0f, 2048.0f, 1920.0f, 1080.0f, &ipad_vp);
    // Width = 2732, height = 2732 * 9 / 16 = 1536.75, top bar = (2048 - 1536.75) / 2 = 255.625
    assert(ipad_vp.w > 2731.5f && ipad_vp.w < 2732.5f);
    assert(ipad_vp.h > 1536.0f && ipad_vp.h < 1537.5f);
    assert(ipad_vp.x >= -0.1f && ipad_vp.x <= 0.1f);
    assert(ipad_vp.y > 255.0f && ipad_vp.y < 256.5f);

    machbox_touch_map_to_norm65535(&ipad_vp, 0.0f, ipad_vp.y, &nx, &ny, NULL, NULL);
    assert(nx == 0 && ny == 0);
    machbox_touch_map_to_norm65535(&ipad_vp, ipad_vp.w, ipad_vp.y + ipad_vp.h, &nx, &ny, NULL, NULL);
    assert(nx == 65535 && ny == 65535);
    machbox_touch_map_to_norm65535(&ipad_vp, 1366.0f, 2040.0f, &nx, &ny, NULL, NULL);
    assert(ny == 65535);
}

static void test_direct_tap_16ms_hover_and_fast_tap(void) {
    MachBoxViewportRect vp;
    machbox_touch_compute_aspect_fit_rect(2532.0f, 1170.0f, 1920.0f, 1080.0f, &vp);

    MachBoxTouchMouseState st;
    machbox_touch_mouse_init(&st, MB_TOUCH_MOUSE_DIRECT_TAP);

    // 1) Normal hold >= 16ms: t=0 only MOVE_ABS, t=16 emits LEFT_DOWN
    MachBoxTouchMouseOut out;
    machbox_touch_mouse_touch_began(&st, &vp, vp.x + vp.w * 0.5f, vp.y + vp.h * 0.5f, 1000, &out);
    assert(out.count == 1);
    assert(out.events[0].kind == MACHBOX_MOUSE_EV_MOVE_ABS);

    machbox_touch_mouse_tick(&st, 1010, &out);
    assert(out.count == 0);

    machbox_touch_mouse_tick(&st, 1016, &out);
    assert(out.count == 1);
    assert(out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_DOWN);

    machbox_touch_mouse_touch_ended(&st, &vp, vp.x + vp.w * 0.5f, vp.y + vp.h * 0.5f, 1080, &out);
    assert(out.count == 2);
    assert(out.events[0].kind == MACHBOX_MOUSE_EV_MOVE_ABS);
    assert(out.events[1].kind == MACHBOX_MOUSE_EV_LEFT_UP);

    // 2) Fast tap < 16ms: t=0 MOVE_ABS, t=6ms up -> LEFT_DOWN, t=14ms tick -> LEFT_UP
    machbox_touch_mouse_touch_began(&st, &vp, vp.x + 100.0f, vp.y + 100.0f, 2000, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_MOVE_ABS);

    machbox_touch_mouse_touch_ended(&st, &vp, vp.x + 101.0f, vp.y + 101.0f, 2006, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_DOWN);

    machbox_touch_mouse_tick(&st, 2013, &out);
    assert(out.count == 0);

    machbox_touch_mouse_tick(&st, 2014, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_UP);
}

static void test_long_press_right_click_vs_drag_and_two_finger(void) {
    MachBoxViewportRect vp;
    machbox_touch_compute_aspect_fit_rect(2532.0f, 1170.0f, 1920.0f, 1080.0f, &vp);

    MachBoxTouchMouseState st;
    machbox_touch_mouse_init(&st, MB_TOUCH_MOUSE_DIRECT_TAP);

    MachBoxTouchMouseOut out;
    // Stationary 380ms -> cancels left button and triggers RIGHT_DOWN + RIGHT_UP + haptic
    machbox_touch_mouse_touch_began(&st, &vp, vp.x + 500.0f, vp.y + 300.0f, 5000, &out);
    machbox_touch_mouse_tick(&st, 5020, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_DOWN);

    machbox_touch_mouse_tick(&st, 5380, &out);
    assert(out.trigger_haptic_right_click == true);
    assert(out.count == 3);
    assert(out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_UP);
    assert(out.events[1].kind == MACHBOX_MOUSE_EV_RIGHT_DOWN);
    assert(out.events[2].kind == MACHBOX_MOUSE_EV_RIGHT_UP);

    // Drag >= 10pt stays dragging left mouse, never triggers right-click at 400ms
    machbox_touch_mouse_touch_ended(&st, &vp, vp.x + 500.0f, vp.y + 300.0f, 5420, &out);
    machbox_touch_mouse_touch_began(&st, &vp, vp.x + 200.0f, vp.y + 200.0f, 6000, &out);
    machbox_touch_mouse_tick(&st, 6020, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_DOWN);
    machbox_touch_mouse_touch_moved(&st, &vp, vp.x + 225.0f, vp.y + 200.0f, 6100, &out);
    assert(st.moved_past_slop == true);
    machbox_touch_mouse_tick(&st, 6450, &out);
    assert(out.count == 0 && out.trigger_haptic_right_click == false);
    machbox_touch_mouse_touch_ended(&st, &vp, vp.x + 225.0f, vp.y + 200.0f, 6460, &out);
    assert(out.count == 2);
    assert(out.events[0].kind == MACHBOX_MOUSE_EV_MOVE_ABS);
    assert(out.events[1].kind == MACHBOX_MOUSE_EV_LEFT_UP);

    // 2-finger tap < 250ms -> right click
    machbox_touch_mouse_two_finger_began(&st, &vp, vp.x + 400.0f, vp.y + 400.0f, vp.x + 460.0f, vp.y + 400.0f, 7000, &out);
    machbox_touch_mouse_two_finger_ended(&st, &vp, vp.x + 401.0f, vp.y + 400.0f, vp.x + 461.0f, vp.y + 400.0f, 7120, &out);
    assert(out.trigger_haptic_right_click == true);
    assert(out.count >= 2);
    assert(out.events[out.count - 2].kind == MACHBOX_MOUSE_EV_RIGHT_DOWN);
    assert(out.events[out.count - 1].kind == MACHBOX_MOUSE_EV_RIGHT_UP);

    // 2-finger vertical slide -> WHEEL
    machbox_touch_mouse_two_finger_began(&st, &vp, vp.x + 400.0f, vp.y + 400.0f, vp.x + 460.0f, vp.y + 400.0f, 8000, &out);
    machbox_touch_mouse_two_finger_moved(&st, &vp, vp.x + 400.0f, vp.y + 440.0f, vp.x + 460.0f, vp.y + 440.0f, 8050, &out);
    assert(out.count >= 1 && out.events[0].kind == MACHBOX_MOUSE_EV_WHEEL && out.events[0].y != 0);
    machbox_touch_mouse_two_finger_ended(&st, &vp, vp.x + 400.0f, vp.y + 440.0f, vp.x + 460.0f, vp.y + 440.0f, 8320, &out);
    assert(out.trigger_haptic_right_click == false);
}

static void test_trackpad_and_auto_anti_custom_cursor(void) {
    MachBoxViewportRect vp;
    machbox_touch_compute_aspect_fit_rect(2532.0f, 1170.0f, 1920.0f, 1080.0f, &vp);

    MachBoxTouchMouseState st;
    machbox_touch_mouse_init(&st, MB_TOUCH_MOUSE_AUTO);
    assert(machbox_touch_mouse_effective_mode(&st) == MB_TOUCH_MOUSE_DIRECT_TAP);

    // 2D game calls ShowCursor(FALSE) to draw its own custom sprite cursor, without ClipCursor/recenter:
    // Auto mode MUST remain in DIRECT_TAP ("点哪点哪"), NOT switch to 3D!
    MachBoxTouchMouseMode eff = machbox_touch_mouse_update_cursor_state(&st, false, false);
    assert(eff == MB_TOUCH_MOUSE_DIRECT_TAP);

    // True 3D FPS/TPS locks or continually recenters the cursor -> Auto engages CAMERA_3D ("3D转视角")
    eff = machbox_touch_mouse_update_cursor_state(&st, false, true);
    assert(eff == MB_TOUCH_MOUSE_CAMERA_3D);

    MachBoxTouchMouseOut out;
    machbox_touch_mouse_touch_began(&st, &vp, vp.x + 100.0f, vp.y + 100.0f, 9000, &out);
    assert(out.count == 0);
    machbox_touch_mouse_touch_moved(&st, &vp, vp.x + 120.0f, vp.y + 90.0f, 9016, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_MOVE_REL);
    assert(out.events[0].x > 0 && out.events[0].y < 0);

    // Pausing 3D game releases lock -> returns to DIRECT_TAP
    eff = machbox_touch_mouse_update_cursor_state(&st, true, false);
    assert(eff == MB_TOUCH_MOUSE_DIRECT_TAP);

    // Trackpad mode does not teleport cursor on touch_began
    machbox_touch_mouse_set_mode(&st, MB_TOUCH_MOUSE_TRACKPAD_DRAG);
    int32_t before_x = st.cursor_x_norm;
    machbox_touch_mouse_touch_began(&st, &vp, vp.x + 10.0f, vp.y + 10.0f, 9500, &out);
    assert(st.cursor_x_norm == before_x);
    machbox_touch_mouse_touch_moved(&st, &vp, vp.x + 40.0f, vp.y + 10.0f, 9520, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_MOVE_ABS);
    assert(st.cursor_x_norm > before_x);

    // Verify plain-Chinese titles & hints exist
    assert(strstr(machbox_touch_mouse_mode_title_zh(MB_TOUCH_MOUSE_DIRECT_TAP), "点哪点哪") != NULL);
    assert(strstr(machbox_touch_mouse_mode_title_zh(MB_TOUCH_MOUSE_TRACKPAD_DRAG), "拖动光标") != NULL);
    assert(strstr(machbox_touch_mouse_mode_title_zh(MB_TOUCH_MOUSE_CAMERA_3D), "3D转视角") != NULL);
    assert(strstr(machbox_touch_mouse_mode_title_zh(MB_TOUCH_MOUSE_AUTO), "自动") != NULL);
}

static void test_hud_passthrough_hit_rules(void) {
    MachBoxOverlayRect rects[3] = {
        { 360.0f, 12.0f, 124.0f, 30.0f, true },   // visible top touch capsule
        { 240.0f, 48.0f, 360.0f, 36.0f, false },  // collapsed 4-option strip (hidden)
        { 760.0f, 12.0f, 68.0f,  28.0f, true },   // visible HUD pill
    };

    // Collapsed HUD + point in blank area -> false (passes through to game)
    assert(machbox_hud_passthrough_should_intercept(false, 120.0f, 200.0f, rects, 3) == false);
    // Collapsed HUD + point inside visible top touch capsule -> true
    assert(machbox_hud_passthrough_should_intercept(false, 400.0f, 24.0f, rects, 3) == true);
    // Collapsed HUD + point inside hidden 4-option strip -> false
    assert(machbox_hud_passthrough_should_intercept(false, 300.0f, 60.0f, rects, 3) == false);
    // Collapsed HUD + point inside visible 4-option strip -> true
    rects[1].visible = true;
    assert(machbox_hud_passthrough_should_intercept(false, 300.0f, 60.0f, rects, 3) == true);
    // Expanded HUD + point anywhere -> true
    assert(machbox_hud_passthrough_should_intercept(true, 120.0f, 200.0f, rects, 3) == true);
}

static void test_render_view_mapping_and_dynamic_resolutions(void) {
    // When touches arrive in renderView's own local coordinate space (`locationInView:metalView`),
    // safeAreaInsets / parent frame offsets are already handled by UIKit before mapping, so
    // `render_w x render_h` maps cleanly 1:1 across 2x/3x scale and dynamic resolution switches.
    MachBoxViewportRect rv;
    const float resolutions[3][2] = {
        { 1280.0f, 720.0f },
        { 1920.0f, 1080.0f },
        { 800.0f, 600.0f },
    };
    const float scales[2] = { 2.0f, 3.0f };
    for (int s = 0; s < 2; s++) {
        (void)scales[s];
        for (int r = 0; r < 3; r++) {
            float gw = resolutions[r][0];
            float gh = resolutions[r][1];
            float rw = (gw / gh >= 1.5f) ? 693.333f : 524.0f;
            float rh = (gw / gh >= 1.5f) ? 390.0f : 393.0f;
            machbox_touch_viewport_for_render_view(rw, rh, 0.0f, 0.0f, 1.0f, 1.0f, gw, gh, &rv);

            int32_t nx = -1, ny = -1, px = -1, py = -1;
            // Top-left corner
            machbox_touch_map_to_norm65535(&rv, 0.0f, 0.0f, &nx, &ny, &px, &py);
            assert(nx == 0 && ny == 0 && px == 0 && py == 0);
            // Bottom-right corner
            machbox_touch_map_to_norm65535(&rv, rw, rh, &nx, &ny, &px, &py);
            assert(nx == 65535 && ny == 65535);
            assert(abs(px - ((int32_t)gw - 1)) <= 1);
            assert(abs(py - ((int32_t)gh - 1)) <= 1);
            // Center round-trip accuracy <= 1px
            machbox_touch_map_to_norm65535(&rv, rw * 0.5f, rh * 0.5f, &nx, &ny, &px, &py);
            assert(abs(px - ((int32_t)gw / 2)) <= 1);
            assert(abs(py - ((int32_t)gh / 2)) <= 1);
            float bx = 0.0f, by = 0.0f;
            machbox_touch_norm65535_to_view_point(&rv, nx, ny, &bx, &by);
            assert(fabsf(bx - rw * 0.5f) <= 1.0f && fabsf(by - rh * 0.5f) <= 1.0f);
        }
    }

    // Cancelling an active held touch (e.g. keyboard slide-up interruption) MUST emit LEFT_UP
    MachBoxTouchMouseState st;
    machbox_touch_mouse_init(&st, MB_TOUCH_MOUSE_DIRECT_TAP);
    MachBoxTouchMouseOut out;
    machbox_touch_mouse_touch_began(&st, &rv, 200.0f, 150.0f, 10000, &out);
    machbox_touch_mouse_tick(&st, 10020, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_DOWN);
    machbox_touch_mouse_cancel_active(&st, &out);
    assert(out.count == 1 && out.events[0].kind == MACHBOX_MOUSE_EV_LEFT_UP);
    assert(st.left_is_down == false && st.finger_down == false);

    // Portrait (420x912) -> Landscape (912x420) centered 16:9 frame & 1:1 guest pixel check
    MachBoxViewportRect port_vp, land_vp, view_vp;
    machbox_touch_compute_aspect_fit_rect(420.0f, 912.0f, 1920.0f, 1080.0f, &port_vp);
    assert(fabsf((port_vp.w / port_vp.h) - (16.0f / 9.0f)) < 0.01f);

    machbox_touch_compute_aspect_fit_rect(912.0f, 420.0f, 1920.0f, 1080.0f, &land_vp);
    float vpW = floorf(land_vp.w + 0.5f);
    float vpH = floorf(land_vp.h + 0.5f);
    float vpX = floorf((912.0f - vpW) * 0.5f);
    float vpY = floorf((420.0f - vpH) * 0.5f);
    assert(vpX > 0.0f);
    assert(fabsf((912.0f - (vpX + vpW)) - vpX) <= 1.0f);
    assert(fabsf((vpW / vpH) - (16.0f / 9.0f)) < 0.01f);
    assert(vpY >= 0.0f && vpY <= 1.0f);

    // Clicking inside the centered metalView maps with <= 1px error (never 0.613x left-skewed)
    machbox_touch_viewport_for_render_view(vpW, vpH, 0.0f, 0.0f, 1.0f, 1.0f, 1920.0f, 1080.0f, &view_vp);
    int32_t qx = 0, qy = 0, gpx = 0, gpy = 0;
    machbox_touch_map_to_norm65535(&view_vp, vpW * 0.75f, vpH * 0.25f, &qx, &qy, &gpx, &gpy);
    assert(abs(gpx - 1439) <= 1);
    assert(abs(gpy - 270) <= 1);
}

int main(void) {
    test_aspect_fit_ultrawide_and_ipad();
    test_direct_tap_16ms_hover_and_fast_tap();
    test_long_press_right_click_vs_drag_and_two_finger();
    test_trackpad_and_auto_anti_custom_cursor();
    test_hud_passthrough_hit_rules();
    test_render_view_mapping_and_dynamic_resolutions();
    printf("TOUCH_MOUSE_CORE_C_OK\n");
    return 0;
}
'''


class TouchMouseTests(unittest.TestCase):
    def test_pure_c_touch_mouse_state_machine(self):
        with tempfile.TemporaryDirectory() as tmp:
            harness_c = os.path.join(tmp, "test_harness.c")
            harness_bin = os.path.join(tmp, "test_harness")
            with open(harness_c, "w", encoding="utf-8") as f:
                f.write(C_HARNESS)
            cmd = [
                "clang",
                "-std=c11",
                "-Wall",
                "-Werror",
                "-I",
                CONTAINER,
                "-I",
                os.path.join(CONTAINER, "include"),
                os.path.join(CONTAINER, "touch_mouse_core.c"),
                harness_c,
                "-lm",
                "-o",
                harness_bin,
            ]
            c = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(c.returncode, 0, f"clang failed:\n{c.stderr}")
            r = subprocess.run([harness_bin], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, f"harness failed:\n{r.stderr}\n{r.stdout}")
            self.assertIn("TOUCH_MOUSE_CORE_C_OK", r.stdout)

    def test_madeira_stub_abi_touch_mouse_hot_switch(self):
        if platform.system() != "Darwin":
            self.skipTest("host macOS clang test only runs on Darwin")
        arch = "arm64" if platform.machine() == "arm64" else "x86_64"
        with tempfile.TemporaryDirectory() as tmp:
            dylib_path = os.path.join(tmp, "libMadeiraEngine.dylib")
            build_script = os.path.join(ROOT, "tools", "build_madeira_engine.py")
            b = subprocess.run(
                [
                    "python3",
                    build_script,
                    "--out",
                    dylib_path,
                    "--sdk",
                    "host",
                    "--target",
                    f"{arch}-apple-macos13.0",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(b.returncode, 0, f"build_madeira_engine failed:\n{b.stderr}\n{b.stdout}")
            lib = ctypes.CDLL(dylib_path)

            lib.machbox_madeira_set_touch_mouse_mode.argtypes = [ctypes.c_uint32]
            lib.machbox_madeira_set_touch_mouse_mode.restype = ctypes.c_int32
            lib.machbox_madeira_inject_mouse_event.argtypes = [
                ctypes.c_uint32,
                ctypes.c_int32,
                ctypes.c_int32,
                ctypes.c_uint32,
            ]
            lib.machbox_madeira_inject_mouse_event.restype = ctypes.c_int32
            lib.machbox_madeira_is_cursor_locked_for_3d.argtypes = []
            lib.machbox_madeira_is_cursor_locked_for_3d.restype = ctypes.c_bool
            lib.machbox_madeira_get_cursor_pos.argtypes = [
                ctypes.POINTER(ctypes.c_int32),
                ctypes.POINTER(ctypes.c_int32),
                ctypes.POINTER(ctypes.c_int32),
                ctypes.POINTER(ctypes.c_int32),
            ]
            lib.machbox_madeira_get_cursor_pos.restype = ctypes.c_bool

            self.assertEqual(lib.machbox_madeira_set_touch_mouse_mode(0), 0)
            self.assertEqual(lib.machbox_madeira_set_touch_mouse_mode(2), 0)
            self.assertNotEqual(lib.machbox_madeira_set_touch_mouse_mode(99), 0)
            self.assertEqual(lib.machbox_madeira_inject_mouse_event(0, 32768, 32768, 0), 0)
            self.assertEqual(lib.machbox_madeira_inject_mouse_event(2, 32768, 32768, 0), 0)
            self.assertEqual(lib.machbox_madeira_inject_mouse_event(3, 32768, 32768, 0), 0)
            self.assertFalse(lib.machbox_madeira_is_cursor_locked_for_3d())
            cx = ctypes.c_int32()
            cy = ctypes.c_int32()
            cw = ctypes.c_int32()
            ch = ctypes.c_int32()
            self.assertTrue(lib.machbox_madeira_get_cursor_pos(
                ctypes.byref(cx), ctypes.byref(cy), ctypes.byref(cw), ctypes.byref(ch)
            ))
            self.assertEqual((cw.value, ch.value), (1280, 720))
            self.assertTrue(abs(cx.value - 640) <= 1 and abs(cy.value - 360) <= 1)

    def test_plain_chinese_ui_strings_present(self):
        required = [
            "触屏鼠标",
            "点哪点哪",
            "拖动光标",
            "3D转视角",
            "自动",
            "显示顶部触屏快捷胶囊",
            "显示触点准星",
            "弹出键盘",
            "⌨️",
            "手指点哪里就点哪里 · 长按或双指轻点=右键",
            "像触控板一样滑动推着鼠标走 · 轻点=左键",
            "滑动屏幕转动 3D 镜头视角",
            "平时点哪点哪，游戏锁死镜头时自动切 3D 转视角",
        ]
        blob = ""
        for fn in ("touch_mouse_core.c", "unified_hud.m", "main.m"):
            with open(os.path.join(CONTAINER, fn), "r", encoding="utf-8") as f:
                blob += f.read() + "\n"
        for s in required:
            self.assertIn(s, blob, f"Missing required UI string: {s}")

    def test_passthrough_window_and_single_touch_path_contract(self):
        with open(os.path.join(CONTAINER, "unified_hud.m"), "r", encoding="utf-8") as f:
            hud_src = f.read()
        with open(os.path.join(CONTAINER, "main.m"), "r", encoding="utf-8") as f:
            main_src = f.read()

        with open(os.path.join(CONTAINER, "builtin_jit.m"), "r", encoding="utf-8") as f:
            jit_src = f.read()

        for tok in (
            "MCHudPassthroughWindow",
            "- (BOOL)canBecomeKeyWindow",
            "return self.allowsKeyForTextInput;",
            "initWithWindowScene:",
            "hitTest:(CGPoint)point withEvent:(UIEvent *)event",
            "machbox_hud_passthrough_should_intercept",
            "unifiedCapsuleView",
            "gearshape.fill",
            "⌨️",
            "显示触点准星",
            "NSLineBreakByClipping",
        ):
            self.assertIn(tok, hud_src, f"Missing passthrough/capsule contract token: {tok}")

        self.assertNotIn("makeKeyWindow", hud_src)
        self.assertNotIn("makeKeyAndVisible", hud_src)
        self.assertNotIn("pillButton", hud_src)
        self.assertNotIn("@\"HUD · %@", hud_src)
        self.assertIn("inView:self.metalView", main_src)
        self.assertNotIn("forwardTouch:", main_src)
        self.assertNotIn("ml.frame = self.metalView.bounds", main_src)
        self.assertIn("kCAGravityResize", main_src)
        self.assertIn("MCReserveHostEarlyVA()", main_src)
        self.assertIn("MCReleaseHostEarlyVA()", main_src)
        self.assertIn("launchX86InCurrentPIDForGame:", main_src)
        self.assertIn("launchArmInCurrentPIDForGame:", main_src)
        self.assertIn("[self.view.window makeKeyWindow]", main_src)
        self.assertIn("maxAttempts:3", jit_src)


if __name__ == "__main__":
    unittest.main()

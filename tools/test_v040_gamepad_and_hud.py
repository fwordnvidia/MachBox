#!/usr/bin/env python3
"""Host-compiled C/ObjC & contract verification for unified GCController + NS2 + DirectInput + HUD + Shim sync."""
from __future__ import annotations
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()


import os
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))


def _read(rel: str) -> str:
    with open(os.path.join(ROOT, rel), "r", encoding="utf-8") as fh:
        return fh.read()


HOST_TEST_C = r'''
#include <assert.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MACHBOX_MOUSE_EV_MOVE_REL   1u
#define MACHBOX_MOUSE_EV_LEFT_DOWN  2u
#define MACHBOX_MOUSE_EV_LEFT_UP    3u
#define MACHBOX_MOUSE_EV_RIGHT_DOWN 4u
#define MACHBOX_MOUSE_EV_RIGHT_UP   5u

typedef struct {
    uint16_t buttons;
    uint8_t left_trigger;
    uint8_t right_trigger;
    int16_t lx, ly;
    int16_t rx, ry;
    uint8_t connected;
    uint8_t host_buttons;
    uint8_t reserved[2];
} MachBoxGamepadState;

typedef struct {
    bool dpad_up, dpad_down, dpad_left, dpad_right;
    bool btn_start, btn_back, btn_ls, btn_rs, btn_lb, btn_rb, btn_home;
    bool btn_a, btn_b, btn_x, btn_y;
    float lt, rt;
    float lx, ly, rx, ry;
    bool swap_abxy;
} MCGamepadRawSnapshot;

typedef struct {
    bool keys_down[256];
    bool mouse_left_down;
    bool mouse_right_down;
} MCGamepadKbmTracker;

static int16_t mc_pad_axis_i16(float value) {
    if (!isfinite(value)) return 0;
    if (value > 1.0f) value = 1.0f;
    if (value < -1.0f) value = -1.0f;
    float scaled = (value < 0.0f) ? (value * 32768.0f) : (value * 32767.0f);
    long rounded = lroundf(scaled);
    if (rounded > 32767) return 32767;
    if (rounded < -32768) return -32768;
    return (int16_t)rounded;
}

static uint8_t mc_pad_trigger_u8(float value) {
    if (!isfinite(value)) return 0;
    if (value < 0.0f) value = 0.0f;
    if (value > 1.0f) value = 1.0f;
    long r = lroundf(value * 255.0f);
    return (uint8_t)(r > 255 ? 255 : (r < 0 ? 0 : r));
}

static void machbox_gamepad_build_state(const MCGamepadRawSnapshot *raw, MachBoxGamepadState *out_state) {
    memset(out_state, 0, sizeof(*out_state));
    if (!raw) return;
    uint16_t btns = 0;
    if (raw->dpad_up)    btns |= 0x0001u;
    if (raw->dpad_down)  btns |= 0x0002u;
    if (raw->dpad_left)  btns |= 0x0004u;
    if (raw->dpad_right) btns |= 0x0008u;
    if (raw->btn_start)  btns |= 0x0010u;
    if (raw->btn_back)   btns |= 0x0020u;
    if (raw->btn_ls)     btns |= 0x0040u;
    if (raw->btn_rs)     btns |= 0x0080u;
    if (raw->btn_lb)     btns |= 0x0100u;
    if (raw->btn_rb)     btns |= 0x0200u;
    if (raw->btn_home)   btns |= 0x0400u;
    bool outA = raw->swap_abxy ? raw->btn_b : raw->btn_a;
    bool outB = raw->swap_abxy ? raw->btn_a : raw->btn_b;
    bool outX = raw->swap_abxy ? raw->btn_y : raw->btn_x;
    bool outY = raw->swap_abxy ? raw->btn_x : raw->btn_y;
    if (outA) btns |= 0x1000u;
    if (outB) btns |= 0x2000u;
    if (outX) btns |= 0x4000u;
    if (outY) btns |= 0x8000u;
    out_state->buttons = btns;
    out_state->left_trigger = mc_pad_trigger_u8(raw->lt);
    out_state->right_trigger = mc_pad_trigger_u8(raw->rt);
    out_state->lx = mc_pad_axis_i16(raw->lx);
    out_state->ly = mc_pad_axis_i16(raw->ly);
    out_state->rx = mc_pad_axis_i16(raw->rx);
    out_state->ry = mc_pad_axis_i16(raw->ry);
    out_state->connected = 1;
}

static void machbox_gamepad_build_micro_state(float dpad_x, float dpad_y,
                                              bool btn_a, bool btn_b, bool btn_x, bool btn_y,
                                              bool lb, bool rb, bool menu,
                                              bool swap_abxy,
                                              MachBoxGamepadState *out_state) {
    MCGamepadRawSnapshot snap;
    memset(&snap, 0, sizeof(snap));
    snap.lx = dpad_x;
    snap.ly = dpad_y;
    snap.dpad_left = (dpad_x < -0.55f);
    snap.dpad_right = (dpad_x > 0.55f);
    snap.dpad_down = (dpad_y < -0.55f);
    snap.dpad_up = (dpad_y > 0.55f);
    snap.btn_a = btn_a;
    snap.btn_b = btn_b;
    snap.btn_x = btn_x;
    snap.btn_y = btn_y;
    snap.btn_lb = lb;
    snap.btn_rb = rb;
    snap.btn_start = menu;
    snap.swap_abxy = swap_abxy;
    machbox_gamepad_build_state(&snap, out_state);
}

typedef void (*MachBoxKbmKeyEmitFn)(int32_t vk, bool down, void *ctx);
typedef void (*MachBoxKbmMouseEmitFn)(uint32_t kind, int32_t x_val, int32_t y_val, void *ctx);

static void mc_kbm_sync_vk(MCGamepadKbmTracker *tr, uint8_t vk, bool want_down,
                           MachBoxKbmKeyEmitFn key_fn, void *ctx) {
    if (tr->keys_down[vk] == want_down) return;
    tr->keys_down[vk] = want_down;
    if (key_fn) key_fn((int32_t)vk, want_down, ctx);
}

static void machbox_gamepad_kbm_tick(MCGamepadKbmTracker *tracker,
                                     const MachBoxGamepadState *pad,
                                     MachBoxKbmKeyEmitFn key_fn,
                                     MachBoxKbmMouseEmitFn mouse_fn,
                                     void *ctx) {
    if (!pad || !pad->connected) {
        for (uint16_t vk = 0; vk < 256; vk++) {
            if (tracker->keys_down[vk]) {
                tracker->keys_down[vk] = false;
                if (key_fn) key_fn((int32_t)vk, false, ctx);
            }
        }
        if (tracker->mouse_left_down) {
            tracker->mouse_left_down = false;
            if (mouse_fn) mouse_fn(MACHBOX_MOUSE_EV_LEFT_UP, 0, 0, ctx);
        }
        if (tracker->mouse_right_down) {
            tracker->mouse_right_down = false;
            if (mouse_fn) mouse_fn(MACHBOX_MOUSE_EV_RIGHT_UP, 0, 0, ctx);
        }
        return;
    }
    float lx = (float)pad->lx / 32767.0f;
    float ly = (float)pad->ly / 32767.0f;
    float rx = (float)pad->rx / 32767.0f;
    float ry = (float)pad->ry / 32767.0f;
    mc_kbm_sync_vk(tracker, 0x57, (ly > 0.35f), key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x53, (ly < -0.35f), key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x41, (lx < -0.35f), key_fn, ctx);
    mc_kbm_sync_vk(tracker, 0x44, (lx > 0.35f), key_fn, ctx);
    uint16_t b = pad->buttons;
    bool wantL = ((b & 0x1000u) != 0) || (pad->right_trigger > 96);
    bool wantR = ((b & 0x2000u) != 0);
    if (wantL != tracker->mouse_left_down) {
        tracker->mouse_left_down = wantL;
        if (mouse_fn) mouse_fn(wantL ? MACHBOX_MOUSE_EV_LEFT_DOWN : MACHBOX_MOUSE_EV_LEFT_UP, 0, 0, ctx);
    }
    if (wantR != tracker->mouse_right_down) {
        tracker->mouse_right_down = wantR;
        if (mouse_fn) mouse_fn(wantR ? MACHBOX_MOUSE_EV_RIGHT_DOWN : MACHBOX_MOUSE_EV_RIGHT_UP, 0, 0, ctx);
    }
    if (fabsf(rx) > 0.14f || fabsf(ry) > 0.14f) {
        if (mouse_fn) mouse_fn(MACHBOX_MOUSE_EV_MOVE_REL, (int32_t)lroundf(rx * 11.0f), (int32_t)lroundf(-ry * 11.0f), ctx);
    }
}

static int g_key_down_cnt = 0;
static int g_key_up_cnt = 0;
static int g_left_down_cnt = 0;
static int g_left_up_cnt = 0;
static void test_key_emit(int32_t vk, bool down, void *ctx) {
    (void)vk; (void)ctx;
    if (down) g_key_down_cnt++; else g_key_up_cnt++;
}
static void test_mouse_emit(uint32_t kind, int32_t x, int32_t y, void *ctx) {
    (void)x; (void)y; (void)ctx;
    if (kind == MACHBOX_MOUSE_EV_LEFT_DOWN) g_left_down_cnt++;
    if (kind == MACHBOX_MOUSE_EV_LEFT_UP) g_left_up_cnt++;
}

static void machbox_gamepad_enforce_slot0_residency(bool control_enabled,
                                                 bool native_mode,
                                                 bool hud_open,
                                                 MachBoxGamepadState *slots,
                                                 bool *out_present) {
    if (!slots || !out_present) return;
    if (!control_enabled || !native_mode) {
        for (int i = 0; i < 4; i++) {
            out_present[i] = false;
        }
        return;
    }
    if (hud_open) {
        for (int i = 0; i < 4; i++) {
            bool keep = (i == 0) || (slots[i].connected != 0);
            memset(&slots[i], 0, sizeof(slots[i]));
            if (keep) {
                slots[i].connected = 1;
            }
            out_present[i] = keep;
        }
        return;
    }
    if (!slots[0].connected) {
        memset(&slots[0], 0, sizeof(slots[0]));
        slots[0].connected = 1;
    }
    for (int i = 0; i < 4; i++) {
        out_present[i] = (slots[i].connected != 0);
    }
}

int main(void) {
    // 1. ExtendedGamepad + Nintendo ABXY swap
    MCGamepadRawSnapshot ext = {0};
    ext.btn_a = true; // Switch physical A (right) -> swaps to Xbox B when swap_abxy=1
    ext.lx = -0.8f; ext.ly = 1.0f; ext.rt = 0.75f;
    ext.swap_abxy = true;
    MachBoxGamepadState st = {0};
    machbox_gamepad_build_state(&ext, &st);
    assert(st.connected == 1);
    assert((st.buttons & 0x2000u) != 0);
    assert((st.buttons & 0x1000u) == 0);
    assert(st.lx < -20000 && st.ly == 32767 && st.right_trigger >= 190);

    // 2. Single sideways Joy-Con microGamepad mapping
    MachBoxGamepadState micro = {0};
    machbox_gamepad_build_micro_state(-0.9f, 0.0f, true, false, false, false, true, false, true, false, &micro);
    assert(micro.connected == 1);
    assert((micro.buttons & 0x0004u) != 0); // D-pad Left
    assert((micro.buttons & 0x1000u) != 0); // Button A
    assert((micro.buttons & 0x0100u) != 0); // Left Shoulder (SL)
    assert((micro.buttons & 0x0010u) != 0); // Start / Menu
    assert(micro.lx < -25000);

    // 3. KBM mode press & forced clean release when disconnected / HUD open
    MCGamepadKbmTracker tr = {0};
    MachBoxGamepadState kbm_in = {0};
    kbm_in.connected = 1;
    kbm_in.ly = 32767;          // W held
    kbm_in.buttons = 0x1000u;   // Left click held
    machbox_gamepad_kbm_tick(&tr, &kbm_in, test_key_emit, test_mouse_emit, NULL);
    assert(g_key_down_cnt == 1 && g_left_down_cnt == 1);
    machbox_gamepad_kbm_tick(&tr, NULL, test_key_emit, test_mouse_emit, NULL);
    assert(g_key_up_cnt == 1 && g_left_up_cnt == 1);
    assert(!tr.mouse_left_down && !tr.keys_down[0x57]);

    // 4. Slot 0 residency under Native mode vs HUD open vs KBM/Disabled
    MachBoxGamepadState slots[4];
    bool present[4] = {false};
    memset(slots, 0, sizeof(slots));
    machbox_gamepad_enforce_slot0_residency(true, true, false, slots, present);
    assert(present[0] && slots[0].connected == 1);
    assert(!present[1] && !present[2] && !present[3]);

    // Physical input preserved when HUD closed; cleared to neutral while staying connected when HUD open
    slots[0].buttons = 0x1000u;
    slots[1].connected = 1;
    slots[1].buttons = 0x2000u;
    machbox_gamepad_enforce_slot0_residency(true, true, false, slots, present);
    assert(slots[0].buttons == 0x1000u && present[1] && slots[1].buttons == 0x2000u);
    machbox_gamepad_enforce_slot0_residency(true, true, true, slots, present);
    assert(present[0] && slots[0].connected == 1 && slots[0].buttons == 0);
    assert(present[1] && slots[1].connected == 1 && slots[1].buttons == 0);

    // KBM mode or disabled control clears all native slot presence
    machbox_gamepad_enforce_slot0_residency(true, false, false, slots, present);
    assert(!present[0] && !present[1]);
    machbox_gamepad_enforce_slot0_residency(false, true, false, slots, present);
    assert(!present[0] && !present[1]);

    printf("host_gamepad_bus_c_tests=OK\n");
    return 0;
}
'''


class GamepadAndHudConsolidationTest(unittest.TestCase):
    def test_host_compiled_gamepad_bus_mapping_and_kbm_release(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            src = os.path.join(td, "test_gp.c")
            bin_path = os.path.join(td, "test_gp")
            with open(src, "w", encoding="utf-8") as fh:
                fh.write(HOST_TEST_C)
            c_res = subprocess.run(
                ["clang", "-Wall", "-Werror", "-fsanitize=address,undefined", "-g", "-O1", src, "-lm", "-o", bin_path],
                capture_output=True,
                text=True,
            )
            self.assertEqual(c_res.returncode, 0, c_res.stderr)
            r_res = subprocess.run([bin_path], capture_output=True, text=True)
            self.assertEqual(r_res.returncode, 0, r_res.stderr)
            self.assertIn("host_gamepad_bus_c_tests=OK", r_res.stdout)

    def test_gcevent_vc_dinput_fps_and_hud_consolidation_contracts(self) -> None:
        main_m = _read("container/main.m")
        appkit_m = _read("shim/overrides/AppKit.m")
        madeira_mm = _read("container/madeira_full_plugin.mm")
        hud_m = _read("container/unified_hud.m")
        ui_comp = _read("container/ui_components.m")
        ovl_m = _read("shim/overrides/AppKit_InputOverlay.m")
        perf_m = _read("shim/overrides/AppKit_PerfHUD.m")
        shim_loader_m = _read("container/shim_loader.m")
        build_py = _read("tools/build_container.py")

        # 1. Both host VCs inherit GCEventViewController with controllerUserInteractionEnabled = NO
        self.assertIn("@interface MCMadeiraHostViewController : GCEventViewController", main_m)
        self.assertIn("@interface ShimViewController : GCEventViewController", appkit_m)
        self.assertIn("self.controllerUserInteractionEnabled = NO;", main_m)
        self.assertIn("self.controllerUserInteractionEnabled = NO;", appkit_m)

        # 2. Madeira full runtime exports XInput+DInput gamepad setters + Slot 0 seed + live FPS
        self.assertIn('setenv("MADEIRA_DINPUT_PAD"', madeira_mm)
        self.assertIn("winios_gamepad_set_state", madeira_mm)
        self.assertIn("machbox_madeira_set_gamepad_state", madeira_mm)
        self.assertIn("machbox_madeira_set_gamepad_enabled", madeira_mm)
        self.assertIn("machbox_madeira_get_live_perf", madeira_mm)

        # 3. Unified HUD shows live FPS on x86, x86 virtual pad, NS2/Gamepad/ARM graphics & zero handler clobber
        self.assertIn("machbox_madeira_get_live_perf", hud_m)
        self.assertIn("MCX86VirtualPadView", hud_m)
        self.assertNotIn(".pressedChangedHandler =", hud_m)
        self.assertIn("armUpscaleSeg", hud_m)
        self.assertIn("hdrModeSeg", hud_m)
        self.assertIn("debandSeg", hud_m)
        self.assertIn("gamepadControlSwitch", hud_m)
        self.assertIn("gamepadModeSeg", hud_m)
        self.assertIn("gamepadControlSwitch", ui_comp)
        self.assertIn("gamepadWorkModeSeg", ui_comp)

        # 4. Stale ARM shim hot-sync (new inode, src != dst) + legacy panel default suppression
        self.assertIn("MCSyncGameLocalShimsIfNeeded", main_m)
        self.assertIn("mc_sign_new_inode_atomic", shim_loader_m)
        self.assertIn("removeLegacyOverlayControlsIfAny", ovl_m)
        self.assertIn("ShimOverlayEnterPadEditMode", ovl_m)
        self.assertIn("ShimPerfHUDIsUnifiedHosted", perf_m)
        self.assertIn("libMachBoxNS2.dylib", build_py)

    def test_plan1a_control_center_1to1_parity_and_keys(self) -> None:
        hud_m = _read("container/unified_hud.m")
        ui_comp = _read("container/ui_components.m")
        main_m = _read("container/main.m")
        madeira_mm = _read("container/madeira_full_plugin.mm")
        gp_m = _read("container/gamepad_bus.m")

        for key in (
            "MCAutoHDRMode",
            "MCDebandMode",
            "MCSharpnessMode",
            "MCUpscaleMode",
            "MCNativeMetalFXPassthrough",
            "MCFrameCap",
            "MCFrameGenMode",
            "MCExternalMirrorMode",
            "MCSpatialAudioMode",
            "MCHeadTrackingEnabled",
            "MCHapticsMode",
            "MCHapticsStrength",
            "MCHudGamepadHotkey",
            "ns2SplitSeg",
            "setNs2SplitPlayers:",
            "MCPerfOverlayMode",
            "MCPerfSparklineCardView",
            "MCX86VirtualPadAlpha",
            "MCX86VirtualPadOffsets",
        ):
            self.assertIn(key, hud_m, f"unified_hud.m missing Control Center item: {key}")
        self.assertIn("MCNS2SplitPlayers", gp_m)

        for tok in ('MCLoc(@"自动", @"Auto")', '"30"', '"60"', '"80"', '"120"', 'MCLoc(@"不限", @"Unl")'):
            self.assertIn(tok, hud_m)
        self.assertIn("MCHudGamepadHotkey", ui_comp)
        self.assertIn("MCHudGamepadHotkey", main_m)
        self.assertIn("machbox_madeira_set_rumble_enabled", madeira_mm)
        self.assertIn("machbox_madeira_bind_gamepad_slot", madeira_mm)
        self.assertIn("reloadRumbleSettings", gp_m)

    def test_steam_qr_redraw_jump_and_background_keepalive(self) -> None:
        steam_ui = _read("container/steam_store_ui.m")
        cm_rs = _read("crates/machbox-core/src/steam/cm.rs")
        auth_rs = _read("crates/machbox-core/src/steam/auth.rs")
        ffi_rs = _read("crates/machbox-core/src/ffi.rs")

        self.assertIn("new_challenge_url", steam_ui)
        self.assertIn("qrChallengeUrl", steam_ui)
        self.assertNotIn("qrOpenSteamBtn", steam_ui)
        self.assertNotIn("openURL:", steam_ui)
        self.assertIn("authModeSegment", steam_ui)
        self.assertIn("machbox_steam_auth_poll_https_json", steam_ui)
        self.assertIn("beginBackgroundTaskWithName:", steam_ui)
        self.assertIn("UIApplicationDidBecomeActiveNotification", steam_ui)
        self.assertIn("realm=steamglobal", cm_rs)
        self.assertIn("parse_international_cm_serverlist", cm_rs)
        self.assertIn("poll_international_qr_login", auth_rs)
        self.assertIn("poll_international_qr_login", ffi_rs)

    def test_madeira_fail_fast_and_shim_host_signed_fallback(self) -> None:
        pre_py = _read("tools/build_madeira_prebuilt.py")
        eng_py = _read("tools/build_madeira_engine.py")
        bld_py = _read("tools/build_container.py")
        doc_py = _read("tools/machbox_doctor.py")
        shim_m = _read("container/shim_loader.m")

        self.assertIn("unresolved internal symbol", pre_py)
        self.assertIn("_machbox_madeira_set_rumble_enabled", pre_py)
        self.assertIn("bundle_resources", eng_py)
        self.assertIn("--allow-lightweight-madeira", bld_py)
        self.assertIn("madeira_runtime_payload", doc_py)
        self.assertIn("host_signed_copy", shim_m)

    def test_unified_hud_hdr_haptics_canonical_and_kbd_capsule_avoidance(self) -> None:
        hud_m = _read("container/unified_hud.m")
        hap_m = _read("shim/overrides/AppKit_HapticsEngine.m")
        gp_m = _read("container/gamepad_bus.m")
        ui_m = _read("container/ui_components.m")

        # 3-mode HDR hot-syncs defaults + ShimSetGraphicsControls + ShimEnhancerReloadSettings + MCThermalGuard
        hdr_idx = hud_m.index("- (void)onHdrModeSegChanged:(UISegmentedControl *)seg")
        hdr_fn = hud_m[hdr_idx : hdr_idx + 700]
        for key in ('@"off"', '@"nhdr"', '@"pumbo"', '@"bt2446a"', '@"MCAutoHDRMode"'):
            self.assertIn(key, hdr_fn)
        self.assertIn("ShimSetGraphicsControls(-1, (int)idx, -1, -1);", hdr_fn)
        self.assertIn("ShimEnhancerReloadSettings();", hdr_fn)
        self.assertIn("[MCThermalGuard.shared syncControlBlockNow];", hdr_fn)

        # Canonical MCHapticsMode across HUD, Settings, GamepadBus, and AppKit_HapticsEngine
        self.assertIn('@"auto", @"native", @"audio", @"off"', hud_m)
        self.assertIn('@"auto", @"native", @"audio", @"off"', ui_m)
        self.assertNotIn('keys[] = {@"auto", @"rumble", @"audio_assist", @"off"}', hud_m)
        hap_fn_idx = hud_m.index("- (void)onHapticsModeSegChanged:(UISegmentedControl *)seg")
        hap_fn = hud_m[hap_fn_idx : hap_fn_idx + 650]
        self.assertIn("[[MCGamepadBus shared] reloadRumbleSettings];", hap_fn)
        self.assertIn("ShimHapticsReloadSettings();", hap_fn)
        self.assertIn("[MCThermalGuard.shared syncControlBlockNow];", hap_fn)
        self.assertIn("machbox_madeira_set_rumble_enabled", gp_m)
        self.assertIn('[s isEqualToString:@"native"] || [s isEqualToString:@"native_only"]', hap_m)
        self.assertIn('[s isEqualToString:@"rumble"]', hap_m)

        # Floating built-in keyboard capsule avoidance wired across all 3 entry points
        self.assertIn("- (void)positionBuiltinKeyboardAvoidingCapsule", hud_m)
        self.assertGreaterEqual(hud_m.count("[self positionBuiltinKeyboardAvoidingCapsule];"), 3)

        # BOOT_MODE_X86 keeps ARM-only controls hidden and gets its own MetalFX/RCAS/HDR group.
        self.assertIn("armGfx.hidden = isX86;", hud_m)
        self.assertIn('MCHudMakeSectionCard(MCLoc(@"帧率、超分与 2× 插帧"', hud_m)
        self.assertIn("@[fpsCapRow, x86ResRow, x86UpRow, x86FgRow, x86RcasRow, x86HdrRow, x86Note]", hud_m)
        self.assertIn("开启 (10-bit EDR)", hud_m)


if __name__ == "__main__":
    unittest.main()

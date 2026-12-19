#!/usr/bin/env python3
"""Host-compiled C verification and source contract guards for v0.5.0 JIT loopback & global ALPS haptics."""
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
#include <string.h>

static inline float mc_clamp01(float v) {
    return (v < 0.0f) ? 0.0f : ((v > 1.0f) ? 1.0f : v);
}

static inline float mc_map_intensity(float raw, bool is_alps, float strength_scale) {
    if (raw <= 0.02f || strength_scale <= 0.01f) return 0.0f;
    float norm = mc_clamp01((raw - 0.02f) / 0.98f);
    float mapped = is_alps
        ? (0.22f + 0.78f * powf(norm, 0.85f))
        : (0.12f + 0.88f * norm);
    return mc_clamp01(mapped * strength_scale);
}

int main(void) {
    // 1. Deadzone & ALPS lift curve verification
    assert(mc_map_intensity(0.015f, true, 1.0f) == 0.0f);
    assert(mc_map_intensity(0.50f, true, 0.0f) == 0.0f);
    float alps_low = mc_map_intensity(0.05f, true, 1.0f);
    float std_low = mc_map_intensity(0.05f, false, 1.0f);
    assert(alps_low >= 0.24f && alps_low > std_low);
    assert(fabsf(mc_map_intensity(1.0f, true, 1.0f) - 1.0f) < 1e-5f);

    // 2. Two-band low-pass + high-pass RMS DSP test (low bass vs crisp transient)
    const int n = 480;
    float bass_buf[480 * 2];
    float sharp_buf[480 * 2];
    for (int i = 0; i < n; ++i) {
        float t = (float)i / 48000.0f;
        float low = sinf(2.0f * (float)M_PI * 80.0f * t);
        float hi = ((i % 4) < 2) ? 0.8f : -0.8f;
        bass_buf[i * 2 + 0] = low;
        bass_buf[i * 2 + 1] = low;
        sharp_buf[i * 2 + 0] = hi;
        sharp_buf[i * 2 + 1] = hi;
    }

    auto eval_rms = [&](const float *pcm, float *out_low, float *out_high) {
        const float lp_alpha = 0.022f;
        float lp = 0.0f, hp_prev = 0.0f, hp = 0.0f;
        double low_sq = 0.0, high_sq = 0.0;
        for (int i = 0; i < n; ++i) {
            float mono = 0.5f * (pcm[i * 2] + pcm[i * 2 + 1]);
            lp += lp_alpha * (mono - lp);
            hp = 0.88f * (hp + mono - hp_prev);
            hp_prev = mono;
            low_sq += (double)lp * (double)lp;
            high_sq += (double)hp * (double)hp;
        }
        *out_low = sqrtf((float)(low_sq / (double)n));
        *out_high = sqrtf((float)(high_sq / (double)n));
    };

    float bass_lo = 0.0f, bass_hi = 0.0f;
    float sharp_lo = 0.0f, sharp_hi = 0.0f;
    eval_rms(bass_buf, &bass_lo, &bass_hi);
    eval_rms(sharp_buf, &sharp_lo, &sharp_hi);
    assert(bass_lo > bass_hi * 4.0f);
    assert(sharp_hi > sharp_lo * 5.0f);

    printf("HOST_V050_HAPTICS_OK\n");
    return 0;
}
'''


class V050HapticsAndJitTests(unittest.TestCase):
    def test_host_alps_curve_and_dsp(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src = os.path.join(tmp, "test_v050.cpp")
            exe = os.path.join(tmp, "test_v050")
            with open(src, "w", encoding="utf-8") as fh:
                fh.write(HOST_TEST_C)
            subprocess.run(
                ["clang++", "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror", src, "-o", exe],
                check=True,
            )
            res = subprocess.run([exe], check=True, capture_output=True, text=True)
            self.assertIn("HOST_V050_HAPTICS_OK", res.stdout)

    def test_fix2_cold_boot_loopback_and_topbar_jit_pill(self) -> None:
        jit_h = _read("container/builtin_jit.h")
        jit_m = _read("container/builtin_jit.m")
        guard_h = _read("container/preflight_guard.h")
        guard_m = _read("container/preflight_guard.m")
        main_m = _read("container/main.m")

        self.assertIn("MCBuiltinJITHasLocalWireGuardConfig", jit_h)
        self.assertIn("MCLocalWireGuardPort 51821", jit_h)
        self.assertIn("if (timeoutMs <= 0) timeoutMs = 3500;", jit_m)
        self.assertIn("10000", jit_m)
        self.assertIn("NEVER touch 10.7.0.1:62078 TCP", jit_m)

        self.assertIn("standalonePanelMode", guard_h)
        self.assertIn("tapSetupLocalOfflineWireGuard", guard_m)

        self.assertIn("jitTopBtn", main_m)
        self.assertIn("refreshTopBarJitPill", main_m)
        self.assertIn("openJitControlPanel", main_m)
        self.assertIn("if (hasUtun && !timeoutEnv)", main_m)
        self.assertIn("timeoutMs = 7500;", main_m)
        self.assertIn('setenv("BB_JIT_FALLBACK_REASON", "no_utun", 1);', main_m)

    def test_fix3_global_controller_haptics_wiring(self) -> None:
        h_src = _read("container/controller_haptics.h")
        m_src = _read("container/controller_haptics.m")
        bb_hap = _read("container/bb_haptics.m")
        bus_m = _read("container/gamepad_bus.m")
        madeira_full = _read("container/madeira_full_plugin.mm")
        madeira_stub = _read("container/madeira_stub_plugin.c")
        shim_hap = _read("shim/overrides/AppKit_HapticsEngine.m")
        bb_hud = _read("container/bb_hud_overlay.m")
        uni_hud = _read("container/unified_hud.m")
        build_py = _read("tools/build_container.py")

        self.assertIn("machbox_haptics_submit_native_f32", h_src)
        self.assertIn("machbox_haptics_submit_audio_pcm_f32", h_src)
        self.assertIn("machbox_haptics_submit_audio_pcm_s16", h_src)
        self.assertIn("machbox_haptics_has_external", h_src)

        self.assertIn("JoyCon (L)", m_src)
        self.assertIn("JoyCon (R)", m_src)
        self.assertIn("0.20f", m_src)
        self.assertIn("0.72f", m_src)
        self.assertIn("playTestMotorLarge:", m_src)
        self.assertIn("playLeftMotorTestPulse", m_src)
        self.assertIn("playRightMotorTestPulse", m_src)
        self.assertIn("playDualVisceralTestPulse", m_src)
        self.assertIn("fireBurstOnExternalEngine:", m_src)
        self.assertIn("CHHapticEventParameterIDHapticIntensity value:1.0f", m_src)
        self.assertIn("fallbackExternalLocalityLockedWithReason:", m_src)
        self.assertIn("CHHapticEventTypeHapticTransient", m_src)

        self.assertIn("MCControllerHaptics", bb_hap)
        self.assertIn("machbox_madeira_set_rumble_callback", bus_m)
        self.assertIn("MCControllerHaptics", bus_m)
        self.assertIn("machbox_madeira_set_rumble_callback", madeira_full)
        self.assertIn("AudioUnitSetProperty", madeira_full)
        self.assertIn("machbox_madeira_set_rumble_callback", madeira_stub)
        self.assertIn("machbox_haptics_submit_native_f32", shim_hap)
        self.assertIn("machbox_haptics_submit_audio_impulse", shim_hap)
        # The BB overlay was folded into MCUnifiedHUD; haptics test hooks live there now.
        self.assertIn("playLeftMotorTestPulse", uni_hud)
        self.assertIn("playDualVisceralTestPulse", uni_hud)
        self.assertIn("playLeftMotorTestPulse", _read("container/ui_components.m"))
        self.assertIn("openHapticsSettingsTab", _read("container/main.m"))
        self.assertIn("playStereoTestSequence", uni_hud)
        self.assertIn('"-Wl,-export_dynamic"', build_py)
        self.assertIn('"controller_haptics.m"', build_py)

    def test_bb_fi_anti_flicker_and_deadlock_guards(self) -> None:
        bb_root = os.environ.get(
            "BLOODBORNE_RUNTIME",
            os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))),
                         "bloodborne-runtime"),
        )
        if not os.path.isdir(bb_root):
            self.skipTest("local bloodborne-runtime checkout not present")

        def _read_bb(rel: str) -> str:
            with open(os.path.join(bb_root, rel), "r", encoding="utf-8") as f:
                return f.read()

        mfx = _read_bb("gpu/shim/bbport_metalfx.mm")
        mtl = _read_bb("gpu/shadps4/video_core/renderer_metal/mtl_present.mm")
        pad = _read_bb("src/runtime_pad.c")
        aud = _read_bb("src/runtime_audio.c")

        self.assertNotIn("s.slow_streak >= 3", mfx)
        self.assertIn("0.120", mfx)
        self.assertIn("0.100", mfx)
        self.assertIn("ReclaimStaleSlots", mfx)
        self.assertIn("[fi setUITexture:s.ui_ring[curr]]", mfx)

        self.assertIn("overlay_composite_fragment", mtl)
        self.assertIn("AcquireOverlayTexture", mtl)
        self.assertIn("interp_guard", mtl)
        self.assertIn("real_guard", mtl)
        self.assertIn("SDL_CloseGamepad", pad)
        self.assertIn("[BB_AUDIO_HAPTICS] pcm_tap_resolved=", aud)

    def test_lockfree_audio_haptics_and_tier_pool(self) -> None:
        container_dir = os.path.join(ROOT, "container")
        test_c = r'''
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include "controller_haptics_core.h"

static MCHapticsLockFreeAudioState g_st;
static _Atomic int g_wake_count = 0;

static void *producer_thread(void *arg) {
    (void)arg;
    float pcm[480 * 2];
    for (int f = 0; f < 480; ++f) {
        float v = sinf(2.0f * (float)M_PI * 75.0f * ((float)f / 48000.0f));
        pcm[f * 2 + 0] = v;
        pcm[f * 2 + 1] = v;
    }
    int16_t s16[480 * 2];
    for (int f = 0; f < 480 * 2; ++f) {
        s16[f] = (int16_t)(pcm[f] * 30000.0f);
    }
    for (int it = 0; it < 200; ++it) {
        uint64_t t = 1000ULL + (uint64_t)it * 60ULL;
        if ((it & 1) == 0) {
            if (mc_haptics_lf_submit_pcm_f32(&g_st, pcm, 480, 2, t)) {
                atomic_fetch_add(&g_wake_count, 1);
            }
        } else {
            if (mc_haptics_lf_submit_pcm_s16(&g_st, s16, 480, 2, t)) {
                atomic_fetch_add(&g_wake_count, 1);
            }
        }
        float l = 0.0f, h = 0.0f;
        if ((it % 10) == 0) {
            mc_haptics_lf_consume_peaks(&g_st, t + 10ULL, &l, &h);
            atomic_store(&g_st.worker_armed, 0);
        }
    }
    return NULL;
}

int main(void) {
    assert(mc_haptics_quantize_tier(0.10f) == 0);
    assert(mc_haptics_quantize_tier(0.36f) == 0);
    assert(mc_haptics_quantize_tier(0.45f) == 1);
    assert(mc_haptics_quantize_tier(0.65f) == 2);
    assert(mc_haptics_quantize_tier(0.85f) == 3);
    assert(mc_haptics_quantize_tier(0.99f) == 4);

    mc_haptics_lf_init(&g_st);
    assert(mc_haptics_lf_publish_impulse(&g_st, 0.25f, 0.15f, 1000ULL) == true);
    assert(mc_haptics_lf_publish_impulse(&g_st, 0.80f, 0.10f, 1005ULL) == false);
    float lo = 0.0f, hi = 0.0f;
    mc_haptics_lf_consume_peaks(&g_st, 1010ULL, &lo, &hi);
    assert(fabsf(lo - 0.80f) < 0.002f);
    assert(fabsf(hi - 0.15f) < 0.002f);

    mc_haptics_lf_init(&g_st);
    pthread_t th;
    assert(pthread_create(&th, NULL, producer_thread, NULL) == 0);
    pthread_join(th, NULL);
    assert(atomic_load(&g_wake_count) >= 1);

    printf("LOCKFREE_HAPTICS_CORE_OK wakes=%d\n", atomic_load(&g_wake_count));
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            src = os.path.join(tmp, "test_lf.c")
            exe = os.path.join(tmp, "test_lf")
            with open(src, "w", encoding="utf-8") as fh:
                fh.write(test_c)
            subprocess.run(
                ["clang", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
                 f"-I{container_dir}", src, "-lpthread", "-lm", "-o", exe],
                check=True,
            )
            res = subprocess.run([exe], check=True, capture_output=True, text=True)
            self.assertIn("LOCKFREE_HAPTICS_CORE_OK", res.stdout)

        m_src = _read("container/controller_haptics.m")
        self.assertIn("mc_haptics_lf_submit_pcm_f32", m_src)
        self.assertIn("mc_haptics_lf_submit_pcm_s16", m_src)
        self.assertIn("leftBurstPool", m_src)
        self.assertIn("QOS_CLASS_UTILITY", m_src)
        self.assertIn("50ULL * NSEC_PER_MSEC", m_src)


if __name__ == "__main__":
    unittest.main()

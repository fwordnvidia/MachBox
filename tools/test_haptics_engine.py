#!/usr/bin/env python3
"""Host C + Python unit tests for HapticsCore.h (Dual-Layer Taptic Mixer, Fingerprint Rules, SNR Gate)."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import ctypes
import os
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
SHIM_OVERRIDES = os.path.join(ROOT, "shim", "overrides")

C_HARNESS = r"""
#include <math.h>
#include <stdint.h>
#include "HapticsCore.h"
#include "controller_haptics_core.h"

int test_dual_motor_layering_and_expiry(void) {
    ShimDualMotorState s;
    ShimDualLayerCmd cmd;
    shim_dual_motor_reset(&s);

    /* 0. Perceptual boost curve: strictly monotonic, lifts gentle console values, zero stays zero */
    if (shim_haptics_perceptual_boost(0.0f, SHIM_HAPTICS_STRENGTH_HIGH) != 0.0f) return -12;
    float pLow = shim_haptics_perceptual_boost(0.30f, SHIM_HAPTICS_STRENGTH_LOW);
    float pMed = shim_haptics_perceptual_boost(0.30f, SHIM_HAPTICS_STRENGTH_MEDIUM);
    float pHigh = shim_haptics_perceptual_boost(0.30f, SHIM_HAPTICS_STRENGTH_HIGH);
    if (!(pLow < pMed && pMed < pHigh)) return -13;
    if (pMed <= 0.45f || pHigh <= 0.55f) return -14;

    /* 1. Left heavy motor rising edge -> low-sharpness continuous bed + weighted low-sharpness impact thump */
    shim_dual_motor_set(&s, 0, 0, 0.80f, 150ULL, 1000ULL);
    shim_dual_motor_step(&s, SHIM_HAPTICS_STRENGTH_HIGH, 1000ULL, &cmd);
    if (!cmd.anyActive) return -1;
    if (cmd.contIntensity < 0.95f) return -2;
    if (cmd.contSharpness > 0.25f) return -3;
    if (cmd.emitTransient != 1 || cmd.transientSharpness > 0.45f) return -4;

    /* Steady hold on left motor alone must NOT re-emit a rising thump */
    shim_dual_motor_step(&s, SHIM_HAPTICS_STRENGTH_HIGH, 1008ULL, &cmd);
    if (cmd.emitTransient != 0) return -15;

    /* 2. Right motor spike added -> emits crisp high-sharpness transient + keeps L bed */
    shim_dual_motor_set(&s, 1, 0, 0.70f, 120ULL, 1016ULL);
    shim_dual_motor_step(&s, SHIM_HAPTICS_STRENGTH_HIGH, 1016ULL, &cmd);
    if (!cmd.emitTransient) return -5;
    if (cmd.transientSharpness < 0.90f) return -6;
    if (cmd.transientIntensity < 0.80f) return -7;
    if (cmd.contIntensity < 0.80f) return -8;

    /* 3. Strength scaling (LOW < HIGH) */
    float prevHiCont = cmd.contIntensity;
    shim_dual_motor_step(&s, SHIM_HAPTICS_STRENGTH_LOW, 1032ULL, &cmd);
    if (cmd.contIntensity >= prevHiCont * 0.70f) return -9;

    /* 4. Sustained right motor emits another texture pulse after >= 36ms */
    shim_dual_motor_step(&s, SHIM_HAPTICS_STRENGTH_MEDIUM, 1060ULL, &cmd);
    if (!cmd.emitTransient) return -10;

    /* 5. Expiry after duration -> goes completely idle */
    shim_dual_motor_step(&s, SHIM_HAPTICS_STRENGTH_MEDIUM, 1200ULL, &cmd);
    if (cmd.anyActive != 0 || cmd.contIntensity != 0.0f) return -11;
    return 0;
}

int test_fingerprint_rules_and_cooldown(void) {
    ShimHapticFingerprintRule rules[2];
    memset(rules, 0, sizeof(rules));
    /* Rule 0: heavy parry signature (L in [0.7, 1.0], R in [0.6, 1.0], cd 100ms) */
    rules[0].minLeft = 0.7f; rules[0].maxLeft = 1.0f;
    rules[0].minRight = 0.6f; rules[0].maxRight = 1.0f;
    rules[0].cooldownMs = 100ULL;
    /* Rule 1: light tick (L in [0.0, 0.2], R in [0.2, 0.5], cd 80ms) */
    rules[1].minLeft = 0.0f; rules[1].maxLeft = 0.2f;
    rules[1].minRight = 0.2f; rules[1].maxRight = 0.5f;
    rules[1].cooldownMs = 80ULL;

    if (shim_haptics_match_fingerprint(rules, 2, 0.85f, 0.75f, 500ULL) != 0) return -20;
    /* Within cooldown -> -1 */
    if (shim_haptics_match_fingerprint(rules, 2, 0.85f, 0.75f, 540ULL) != -1) return -21;
    /* After cooldown -> 0 */
    if (shim_haptics_match_fingerprint(rules, 2, 0.85f, 0.75f, 610ULL) != 0) return -22;
    /* Second rule */
    if (shim_haptics_match_fingerprint(rules, 2, 0.05f, 0.35f, 620ULL) != 1) return -23;
    /* Unmatched -> -1 */
    if (shim_haptics_match_fingerprint(rules, 2, 0.45f, 0.10f, 620ULL) != -1) return -24;
    return 0;
}

int test_device_taptic_fallback_decision(void) {
    if (!mc_haptics_should_use_device_fallback(false, true, true)) return -40;
    if (mc_haptics_should_use_device_fallback(true, true, true)) return -41;
    if (mc_haptics_should_use_device_fallback(false, false, true)) return -42;
    if (mc_haptics_should_use_device_fallback(false, true, false)) return -43;
    return 0;
}

int test_audio_transient_snr_gate(void) {
    float l[480], r[480];
    ShimAudioTransientGate g;
    shim_audio_transient_reset(&g);

    /* 1. Feed steady 100 Hz BGM at 0.12 RMS for 1.5s -> baseline rises, NO firing */
    uint64_t t = 1000ULL;
    for (int b = 0; b < 150; b++) {
        for (int i = 0; i < 480; i++) {
            float v = 0.17f * sinf(2.0f * 3.14159f * 100.0f * ((float)(b * 480 + i) / 48000.0f));
            l[i] = v; r[i] = v;
        }
        float amp = 0.0f, shp = 0.0f;
        if (shim_audio_transient_process(&g, l, r, 480, 48000.0, t, &amp, &shp) != 0) return -30;
        t += 10ULL;
    }

    /* 2. Press attack button (whiff): steady BGM alone in 25..230ms window MUST NOT fire */
    shim_audio_transient_notify_button(&g, t);
    t += 50ULL;
    {
        float amp = 0.0f, shp = 0.0f;
        if (shim_audio_transient_process(&g, l, r, 480, 48000.0, t, &amp, &shp) != 0) return -31;
    }

    /* 3. Sharp melee impact transient (> 2.15x baseline) at t+80ms -> MUST fire */
    t += 30ULL;
    for (int i = 0; i < 480; i++) {
        float hit = (i < 160) ? 0.75f * sinf(2.0f * 3.14159f * 900.0f * ((float)i / 48000.0f)) : 0.0f;
        l[i] += hit; r[i] += hit;
    }
    {
        float amp = 0.0f, shp = 0.0f;
        if (shim_audio_transient_process(&g, l, r, 480, 48000.0, t, &amp, &shp) != 1) return -32;
        if (amp < 0.30f || amp > 1.0f) return -33;
        if (shp < 0.42f || shp > 0.90f) return -34;
    }

    /* 4. Immediate next block within 95ms debounce -> MUST NOT double-fire */
    t += 20ULL;
    {
        float amp = 0.0f, shp = 0.0f;
        if (shim_audio_transient_process(&g, l, r, 480, 48000.0, t, &amp, &shp) != 0) return -35;
    }

    /* 5. Loud spike WITHOUT recent button press (> 230ms old) -> MUST NOT fire */
    t += 300ULL;
    {
        float amp = 0.0f, shp = 0.0f;
        if (shim_audio_transient_process(&g, l, r, 480, 48000.0, t, &amp, &shp) != 0) return -36;
    }

    return 0;
}
"""


class HapticsEngineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="mc_test_haptics_")
        c_path = os.path.join(cls.tmp, "haptics_harness.c")
        so_path = os.path.join(cls.tmp, "libhaptics_harness.dylib")
        with open(c_path, "w", encoding="utf-8") as f:
            f.write(C_HARNESS)
        subprocess.run(
            ["clang", "-std=c99", "-O2", "-Wall", "-Werror", "-shared", "-I", SHIM_OVERRIDES, "-I", os.path.join(ROOT, "container"), c_path, "-o", so_path],
            check=True,
        )
        cls.lib = ctypes.CDLL(so_path)
        cls.lib.test_dual_motor_layering_and_expiry.restype = ctypes.c_int
        cls.lib.test_fingerprint_rules_and_cooldown.restype = ctypes.c_int
        cls.lib.test_audio_transient_snr_gate.restype = ctypes.c_int
        cls.lib.test_device_taptic_fallback_decision.restype = ctypes.c_int

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_dual_motor_layering_and_expiry(self):
        rc = self.lib.test_dual_motor_layering_and_expiry()
        self.assertEqual(rc, 0, f"dual motor test failed rc={rc}")

    def test_fingerprint_rules_and_cooldown(self):
        rc = self.lib.test_fingerprint_rules_and_cooldown()
        self.assertEqual(rc, 0, f"fingerprint test failed rc={rc}")

    def test_audio_transient_snr_gate(self):
        rc = self.lib.test_audio_transient_snr_gate()
        self.assertEqual(rc, 0, f"audio transient gate failed rc={rc}")


    def test_device_taptic_fallback_decision(self):
        rc = self.lib.test_device_taptic_fallback_decision()
        self.assertEqual(rc, 0, f"device Taptic fallback decision failed rc={rc}")
        src = open(os.path.join(ROOT, "container", "controller_haptics.m"), encoding="utf-8").read()
        self.assertIn("mc_haptics_should_use_device_fallback", src)
        self.assertIn("回退机身 Taptic Engine", src)
        self.assertIn("externalEngineMissing", src)


if __name__ == "__main__":
    unittest.main()

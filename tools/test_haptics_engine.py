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
#include <pthread.h>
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

typedef struct {
    MCHapticsLockFreeAudioState *st;
    _Atomic int wakes;
    _Atomic int stop;
    int id;
} HapticsStressCtx;

static void *haptics_stress_worker(void *arg) {
    HapticsStressCtx *ctx = (HapticsStressCtx *)arg;
    float pcm_f32[128 * 2];
    int16_t pcm_s16[128 * 2];
    for (int i = 0; i < 128; ++i) {
        float v = 0.85f * sinf(2.0f * 3.14159f * 90.0f * ((float)i / 48000.0f));
        pcm_f32[i * 2] = v;
        pcm_f32[i * 2 + 1] = v;
        pcm_s16[i * 2] = (int16_t)(v * 30000.0f);
        pcm_s16[i * 2 + 1] = (int16_t)(v * 30000.0f);
    }
    for (int it = 0; it < 600; ++it) {
        uint64_t t = 5000ULL + (uint64_t)it * 60ULL + (uint64_t)ctx->id;
        if ((it % 3) == 0) {
            if (mc_haptics_lf_submit_pcm_f32(ctx->st, pcm_f32, 128, 2, t)) {
                atomic_fetch_add(&ctx->wakes, 1);
            }
        } else if ((it % 3) == 1) {
            if (mc_haptics_lf_submit_pcm_s16(ctx->st, pcm_s16, 128, 2, t)) {
                atomic_fetch_add(&ctx->wakes, 1);
            }
        } else {
            if (mc_haptics_lf_publish_impulse(ctx->st, 0.90f, 0.80f, t)) {
                atomic_fetch_add(&ctx->wakes, 1);
            }
        }
    }
    return NULL;
}

int test_atomic_engine_running_gate_concurrent_suspend_resume(void) {
    MCHapticsLockFreeAudioState st;
    mc_haptics_lf_init(&st);
    /* Stopped / suspended engine MUST drop every concurrent PCM & impulse event with 0 wakes */
    mc_haptics_lf_set_engine_running(&st, false);
    if (mc_haptics_lf_is_engine_running(&st)) return -50;
    pthread_t th[4];
    HapticsStressCtx ctx[4];
    for (int i = 0; i < 4; ++i) {
        ctx[i].st = &st;
        atomic_init(&ctx[i].wakes, 0);
        atomic_init(&ctx[i].stop, 0);
        ctx[i].id = i;
        if (pthread_create(&th[i], NULL, haptics_stress_worker, &ctx[i]) != 0) return -51;
    }
    for (int i = 0; i < 4; ++i) {
        pthread_join(th[i], NULL);
        if (atomic_load(&ctx[i].wakes) != 0) return -52;
    }
    float lo = 0.0f, hi = 0.0f;
    mc_haptics_lf_consume_peaks(&st, 50000ULL, &lo, &hi);
    if (lo != 0.0f || hi != 0.0f) return -53;

    /* Resume foreground: engine_running = true MUST accept impulses again */
    mc_haptics_lf_set_engine_running(&st, true);
    if (!mc_haptics_lf_is_engine_running(&st)) return -54;
    if (!mc_haptics_lf_publish_impulse(&st, 0.75f, 0.55f, 60000ULL)) return -55;
    mc_haptics_lf_consume_peaks(&st, 60010ULL, &lo, &hi);
    if (lo < 0.70f || hi < 0.50f) return -56;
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
            ["clang", "-std=c11", "-O2", "-Wall", "-Werror", "-shared", "-I", SHIM_OVERRIDES, "-I", os.path.join(ROOT, "container"), c_path, "-lpthread", "-lm", "-o", so_path],
            check=True,
        )
        cls.lib = ctypes.CDLL(so_path)
        cls.lib.test_dual_motor_layering_and_expiry.restype = ctypes.c_int
        cls.lib.test_fingerprint_rules_and_cooldown.restype = ctypes.c_int
        cls.lib.test_audio_transient_snr_gate.restype = ctypes.c_int
        cls.lib.test_device_taptic_fallback_decision.restype = ctypes.c_int
        cls.lib.test_atomic_engine_running_gate_concurrent_suspend_resume.restype = ctypes.c_int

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
        with open(os.path.join(ROOT, "container", "controller_haptics.m"), encoding="utf-8") as f:
            src = f.read()
        self.assertIn("mc_haptics_should_use_device_fallback", src)
        self.assertIn("回退机身 Taptic Engine", src)
        self.assertIn("externalEngineMissing", src)

    def test_atomic_engine_running_gate_concurrent_suspend_resume(self):
        rc = self.lib.test_atomic_engine_running_gate_concurrent_suspend_resume()
        self.assertEqual(rc, 0, f"atomic engine_running suspend/resume test failed rc={rc}")

    def test_corehaptics_exception_guard_and_lifecycle_recovery(self):
        # Verify production sources carry synchronous lifecycle disarm & @catch guards.
        for rel in ("container/controller_haptics.m", "shim/overrides/AppKit_HapticsEngine.m"):
            with open(os.path.join(ROOT, rel), encoding="utf-8") as f:
                src = f.read()
            self.assertIn("UIApplicationWillResignActiveNotification", src, rel)
            self.assertIn("AVAudioSessionInterruptionNotification", src, rel)
            self.assertIn("engine_running", src, rel)
            self.assertIn("@catch (NSException", src, rel)

        # Objective-C mock test reproducing Apple's uncaught CoreHaptics exception on lock/suspend.
        objc_src = r"""
#import <Foundation/Foundation.h>
#include <stdatomic.h>
#include <stdio.h>
#include "controller_haptics_core.h"

static MCHapticsLockFreeAudioState g_st;
static _Atomic uint64_t g_caught = 0;

@interface MockCHPlayer : NSObject
@property (nonatomic, assign) BOOL shouldThrow;
- (BOOL)startAtTime:(double)t error:(NSError **)err;
- (BOOL)sendParameters:(NSArray *)p atTime:(double)t error:(NSError **)err;
@end

@implementation MockCHPlayer
- (BOOL)startAtTime:(double)t error:(NSError **)err {
    (void)t; (void)err;
    if (self.shouldThrow) {
        @throw [NSException exceptionWithName:@"com.apple.CoreHaptics"
                                       reason:@"-[CHHapticEngine(CHHapticEngineInternal) checkEngineRunning:]: self.running"
                                     userInfo:nil];
    }
    return YES;
}
- (BOOL)sendParameters:(NSArray *)p atTime:(double)t error:(NSError **)err {
    (void)p; (void)t; (void)err;
    if (self.shouldThrow) {
        @throw [NSException exceptionWithName:@"com.apple.CoreHaptics"
                                       reason:@"-[CHHapticEngine(CHHapticEngineInternal) checkEngineRunning:]: self.running"
                                     userInfo:nil];
    }
    return YES;
}
@end

static BOOL safe_burst(MockCHPlayer *p) {
    if (!mc_haptics_lf_is_engine_running(&g_st)) return NO;
    @try {
        return [p startAtTime:0.0 error:nil] && [p sendParameters:@[] atTime:0.0 error:nil];
    } @catch (NSException *ex) {
        (void)ex;
        mc_haptics_lf_set_engine_running(&g_st, false);
        atomic_fetch_add(&g_caught, 1);
        return NO;
    }
}

int main(void) {
    @autoreleasepool {
        mc_haptics_lf_init(&g_st);
        MockCHPlayer *player = [MockCHPlayer new];
        player.shouldThrow = YES;

        /* 1. Simulate sudden mid-flight CoreHaptics exception during suspend */
        dispatch_group_t grp = dispatch_group_create();
        for (int t = 0; t < 4; ++t) {
            dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                for (int i = 0; i < 200; ++i) {
                    safe_burst(player);
                }
            });
        }
        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
        if (mc_haptics_lf_is_engine_running(&g_st)) return 10;
        uint64_t caught = atomic_load(&g_caught);
        if (caught == 0 || caught > 8) return 11;

        /* 2. Subsequent bursts while stopped MUST NOT even invoke throwing player */
        if (safe_burst(player)) return 12;
        if (atomic_load(&g_caught) != caught) return 13;

        /* 3. Foreground resume succeeds and clears throwing state */
        player.shouldThrow = NO;
        mc_haptics_lf_set_engine_running(&g_st, true);
        if (!safe_burst(player)) return 14;
        printf("COREHAPTICS_MOCK_OK caught=%llu\n", (unsigned long long)caught);
    }
    return 0;
}
"""
        m_path = os.path.join(self.tmp, "mock_ch.m")
        exe_path = os.path.join(self.tmp, "mock_ch")
        with open(m_path, "w", encoding="utf-8") as f:
            f.write(objc_src)
        subprocess.run(
            ["clang", "-fobjc-arc", "-std=c11", "-O2", "-Wall", "-Werror",
             "-I", os.path.join(ROOT, "container"), m_path, "-framework", "Foundation", "-o", exe_path],
            check=True,
        )
        res = subprocess.run([exe_path], check=True, capture_output=True, text=True)
        self.assertIn("COREHAPTICS_MOCK_OK", res.stdout)


if __name__ == "__main__":
    unittest.main()

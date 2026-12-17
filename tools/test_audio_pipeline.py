#!/usr/bin/env python3
"""Host C + Python unit tests for AudioPipelineCore.h (DSP, Surround Detector, Routing Matrix)."""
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
#include <stdint.h>
#include <stdlib.h>
#include "AudioPipelineCore.h"

int run_decide_route(int mode, int route, uint32_t hwMax, uint32_t gameCh, int trueMulti) {
    return (int)shim_audio_decide_route((ShimSpatialMode)mode, (ShimAudioRouteKind)route, hwMax, gameCh, trueMulti);
}

int test_surround_detector_hysteresis(void) {
    float buf[8][480];
    float *planes[8];
    for (int c = 0; c < 8; c++) {
        planes[c] = buf[c];
        for (int i = 0; i < 480; i++) buf[c][i] = 0.0f;
    }
    /* Strong L/R stereo music/dialogue, completely silent surrounds ch 2..7 */
    for (int i = 0; i < 480; i++) {
        buf[0][i] = 0.6f;
        buf[1][i] = -0.6f;
    }

    ShimSurroundDetector d;
    shim_surround_detector_reset(&d);

    /* 1. Even after 1 second (100 * 10ms) of 8ch stream with silent surrounds -> must remain 0 */
    for (int k = 0; k < 100; k++) {
        if (shim_surround_detector_update(&d, planes, 8, 480, 48000.0) != 0) return -1;
    }

    /* 2. Sub-threshold whisper in surround (-70 dBFS = 0.0003 < 0.001) -> still 0 */
    for (int i = 0; i < 480; i++) buf[4][i] = 0.0003f;
    for (int k = 0; k < 20; k++) {
        if (shim_surround_detector_update(&d, planes, 8, 480, 48000.0) != 0) return -2;
    }

    /* 3. Audible surround signal (-40 dBFS = 0.01) for 50 ms (5 blocks) -> not latched yet (<100ms) */
    for (int i = 0; i < 480; i++) buf[4][i] = 0.01f;
    for (int k = 0; k < 5; k++) {
        if (shim_surround_detector_update(&d, planes, 8, 480, 48000.0) != 0) return -3;
    }
    /* Another 50 ms -> reaches 100 ms latch -> becomes 1! */
    for (int k = 0; k < 5; k++) {
        shim_surround_detector_update(&d, planes, 8, 480, 48000.0);
    }
    if (d.isTrueMultichannel != 1) return -4;

    /* 4. Brief cutscene silence in surrounds for 1 second (100 * 10ms) -> stays latched at 1 */
    for (int i = 0; i < 480; i++) buf[4][i] = 0.0f;
    for (int k = 0; k < 100; k++) {
        if (shim_surround_detector_update(&d, planes, 8, 480, 48000.0) != 1) return -5;
    }

    /* 5. Sustained silence for > 4 seconds (310 more * 10ms = 4.1s total) -> drops back to 0 */
    for (int k = 0; k < 310; k++) {
        shim_surround_detector_update(&d, planes, 8, 480, 48000.0);
    }
    if (d.isTrueMultichannel != 0) return -6;
    return 0;
}

int test_normalize_and_downmix_and_fold(void) {
    /* A. Interleaved Int16 stereo -> planar float32 */
    int16_t s16[4] = { 16384, -16384, 32767, -32768 }; /* 2 frames x 2 ch */
    const void *src16[1] = { s16 };
    float outP[8][4];
    float *outPtrs[8];
    for (int c = 0; c < 8; c++) outPtrs[c] = outP[c];

    shim_audio_normalize_to_planar_f32(src16, 1, 2, 2, 0, 0, 16, outPtrs);
    if (fabsf(outP[0][0] - 0.5f) > 1e-4f) return -10;
    if (fabsf(outP[1][0] + 0.5f) > 1e-4f) return -11;
    if (fabsf(outP[1][1] + 1.0f) > 1e-4f) return -12;
    if (fabsf(outP[4][0]) > 1e-6f) return -13;

    /* B. Mono float32 -> duplicated to L & R */
    float mono[2] = { 0.25f, -0.75f };
    const void *srcMono[1] = { mono };
    shim_audio_normalize_to_planar_f32(srcMono, 1, 1, 2, 1, 1, 32, outPtrs);
    if (fabsf(outP[0][0] - 0.25f) > 1e-6f || fabsf(outP[1][0] - 0.25f) > 1e-6f) return -14;
    if (fabsf(outP[0][1] + 0.75f) > 1e-6f || fabsf(outP[1][1] + 0.75f) > 1e-6f) return -15;

    /* C. ITU-R BS.775 7.1 -> 2.0 downmix */
    float in8[8][2];
    float *in8Ptrs[8];
    for (int c = 0; c < 8; c++) {
        in8Ptrs[c] = in8[c];
        in8[c][0] = 0.0f;
        in8[c][1] = 0.0f;
    }
    /* Test center + LFE + left surround + rear right */
    in8[0][0] = 0.2f; /* L */
    in8[2][0] = 0.4f; /* C */
    in8[3][0] = 0.2f; /* LFE */
    in8[4][0] = 0.2f; /* Ls */
    in8[7][0] = 0.2f; /* Rrs */
    float outL[2], outR[2];
    shim_audio_downmix_to_stereo(in8Ptrs, 8, outL, outR, 2);
    float expectedL = 0.2f + 0.4f * 0.70710678f + 0.2f * 0.5f + 0.2f * 0.70710678f;
    float expectedR = 0.0f + 0.4f * 0.70710678f + 0.2f * 0.5f + 0.2f * 0.70710678f;
    if (fabsf(outL[0] - expectedL) > 1e-5f) return -16;
    if (fabsf(outR[0] - expectedR) > 1e-5f) return -17;

    /* D. 7.1 -> 5.1 fold (Ls' = Ls + 0.7071*Rls, Rs' = Rs + 0.7071*Rrs) */
    in8[4][0] = 0.3f; in8[6][0] = 0.4f;
    in8[5][0] = 0.1f; in8[7][0] = 0.2f;
    float out6[6][2];
    float *out6Ptrs[6];
    for (int c = 0; c < 6; c++) out6Ptrs[c] = out6[c];
    shim_audio_fold_71_to_51(in8Ptrs, out6Ptrs, 2);
    if (fabsf(out6[4][0] - (0.3f + 0.4f * 0.70710678f)) > 1e-5f) return -18;
    if (fabsf(out6[5][0] - (0.1f + 0.2f * 0.70710678f)) > 1e-5f) return -19;

    /* E. Soft clamp keeps extreme peaks bounded without wrap */
    in8[0][1] = 1.0f; in8[2][1] = 1.0f; in8[4][1] = 1.0f; in8[6][1] = 1.0f;
    shim_audio_downmix_to_stereo(in8Ptrs, 8, outL, outR, 2);
    if (outL[1] > 1.0f || outL[1] < 0.85f) return -20;

    return 0;
}

int test_channel_meter(void) {
    float buf[8][64];
    float *planes[8];
    for (int c = 0; c < 8; c++) {
        planes[c] = buf[c];
        for (int i = 0; i < 64; i++) buf[c][i] = 0.0f;
    }
    ShimAudioChannelMeter m;
    shim_audio_meter_reset(&m);
    float dbfs[8];
    uint8_t mask = 0;

    /* 1. Stereo (L+R = 0.5, others silent) -> mask 0x03, L/R ~ -6.02 dBFS, others -96 dBFS */
    for (int i = 0; i < 64; i++) {
        buf[0][i] = 0.5f;
        buf[1][i] = -0.5f;
    }
    shim_audio_meter_accumulate(&m, planes, 8, 64);
    shim_audio_meter_snapshot(&m, dbfs, &mask);
    if (mask != 0x03) return -30;
    if (fabsf(dbfs[0] - (-6.0206f)) > 0.1f || fabsf(dbfs[1] - (-6.0206f)) > 0.1f) return -31;
    if (dbfs[2] > -95.0f || dbfs[7] > -95.0f) return -32;

    /* 2. 5.1 (ch 0..5 active) -> mask 0x3F */
    for (int c = 2; c < 6; c++) {
        for (int i = 0; i < 64; i++) buf[c][i] = 0.1f;
    }
    shim_audio_meter_accumulate(&m, planes, 6, 64);
    shim_audio_meter_snapshot(&m, dbfs, &mask);
    if (mask != 0x3F) return -33;
    if (fabsf(dbfs[4] - (-20.0f)) > 0.1f || dbfs[6] > -95.0f) return -34;

    /* 3. 7.1 (all 8 channels active) -> mask 0xFF */
    for (int c = 6; c < 8; c++) {
        for (int i = 0; i < 64; i++) buf[c][i] = 0.25f;
    }
    shim_audio_meter_accumulate(&m, planes, 8, 64);
    shim_audio_meter_snapshot(&m, dbfs, &mask);
    if (mask != 0xFF) return -35;
    if (fabsf(dbfs[6] - (-12.0412f)) > 0.1f || fabsf(dbfs[7] - (-12.0412f)) > 0.1f) return -36;
    return 0;
}

int test_stage01_masks_beds_and_spatial_silence_fallback(void) {
    /* Verify 0x3F -> spatial_bed_5_1, 0xFF -> spatial_bed_7_1, hysteresis downgrade, and 10-slice spatialBypassed recovery */
    float buf[8][480];
    float *planes[8];
    const float amp24dbfsPeak = 0.0892308f; /* -24 dBFS RMS sine peak */
    for (int c = 0; c < 8; c++) {
        planes[c] = buf[c];
        for (int i = 0; i < 480; i++) buf[c][i] = 0.0f;
    }

    ShimAudioChannelMeter meter;
    ShimSurroundDetector det;
    shim_audio_meter_reset(&meter);
    shim_surround_detector_reset(&det);

    /* 6-channel -24 dBFS active signal for 120 ms (12 * 10ms @ 48kHz) -> mask 0x3F & spatial_bed_5_1 */
    for (int c = 0; c < 6; c++) {
        for (int i = 0; i < 480; i++) buf[c][i] = (i & 1) ? amp24dbfsPeak : -amp24dbfsPeak;
    }
    uint8_t isMulti = 0;
    for (int k = 0; k < 12; k++) {
        shim_audio_meter_accumulate(&meter, planes, 6, 480);
        isMulti = shim_surround_detector_update(&det, planes, 6, 480, 48000.0);
    }
    float dbfs[8];
    uint8_t mask = 0;
    shim_audio_meter_snapshot(&meter, dbfs, &mask);
    if (mask != 0x3F || isMulti != 1) return -40;
    ShimAudioAction act51 = shim_audio_decide_route(SHIM_SPATIAL_AUTO, SHIM_ROUTE_HEADPHONES, 2, 6, isMulti);
    if (act51 != SHIM_ACT_SPATIAL_BED_5_1 || strcmp(shim_audio_action_name(act51), "spatial_bed_5_1") != 0) return -41;

    /* 8-channel -24 dBFS active signal -> mask 0xFF & spatial_bed_7_1 */
    for (int c = 6; c < 8; c++) {
        for (int i = 0; i < 480; i++) buf[c][i] = (i & 1) ? amp24dbfsPeak : -amp24dbfsPeak;
    }
    for (int k = 0; k < 12; k++) {
        shim_audio_meter_accumulate(&meter, planes, 8, 480);
        isMulti = shim_surround_detector_update(&det, planes, 8, 480, 48000.0);
    }
    shim_audio_meter_snapshot(&meter, dbfs, &mask);
    if (mask != 0xFF || isMulti != 1) return -42;
    ShimAudioAction act71 = shim_audio_decide_route(SHIM_SPATIAL_AUTO, SHIM_ROUTE_HEADPHONES, 2, 8, isMulti);
    if (act71 != SHIM_ACT_SPATIAL_BED_7_1 || strcmp(shim_audio_action_name(act71), "spatial_bed_7_1") != 0) return -43;

    /* Surround channels go silent (> 4.0s = 410 * 10ms) -> hysteresis downgrades 7.1 bed to 2.0 */
    for (int c = 2; c < 8; c++) {
        for (int i = 0; i < 480; i++) buf[c][i] = 0.0f;
    }
    for (int k = 0; k < 410; k++) {
        isMulti = shim_surround_detector_update(&det, planes, 8, 480, 48000.0);
    }
    if (isMulti != 0) return -44;
    ShimAudioAction actDown = shim_audio_decide_route(SHIM_SPATIAL_AUTO, SHIM_ROUTE_HEADPHONES, 2, 8, isMulti);
    if (actDown != SHIM_ACT_SPATIAL_BED_STEREO) return -45;

    /* 10-slice AUSpatialMixer silence fallback guard & route-rebuild recovery */
    uint32_t streak = 0;
    uint8_t bypassed = 0;
    /* 9 silent output slices on active input -> not bypassed yet; single audible slice resets streak */
    for (int s = 0; s < 9; s++) {
        if (shim_spatial_silence_guard_step(&streak, &bypassed, 0.08f, 0.0f) != 0) return -46;
    }
    if (streak != 9u || bypassed != 0u) return -47;
    if (shim_spatial_silence_guard_step(&streak, &bypassed, 0.08f, 0.05f) != 0 || streak != 0u) return -48;

    /* 10 consecutive silent output slices on active input -> triggers spatialBypassed = 1 */
    for (int s = 0; s < 9; s++) {
        if (shim_spatial_silence_guard_step(&streak, &bypassed, 0.08f, 0.0f) != 0) return -49;
    }
    if (shim_spatial_silence_guard_step(&streak, &bypassed, 0.08f, 0.0f) != 1 || bypassed != 1u) return -50;
    /* Stays bypassed on subsequent slices until mixer rebuild resets guard */
    if (shim_spatial_silence_guard_step(&streak, &bypassed, 0.08f, 0.05f) != 1) return -51;
    shim_spatial_silence_guard_reset(&streak, &bypassed);
    if (streak != 0u || bypassed != 0u) return -52;
    if (shim_spatial_silence_guard_step(&streak, &bypassed, 0.08f, 0.05f) != 0) return -53;
    return 0;
}
"""


class AudioPipelineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="mc_test_audio_")
        c_path = os.path.join(cls.tmp, "audio_harness.c")
        so_path = os.path.join(cls.tmp, "libaudio_harness.dylib")
        with open(c_path, "w", encoding="utf-8") as f:
            f.write(C_HARNESS)
        subprocess.run(
            ["clang", "-std=c99", "-O2", "-Wall", "-Werror", "-shared", "-I", SHIM_OVERRIDES, c_path, "-o", so_path],
            check=True,
        )
        cls.lib = ctypes.CDLL(so_path)
        cls.lib.run_decide_route.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_int]
        cls.lib.run_decide_route.restype = ctypes.c_int
        cls.lib.test_surround_detector_hysteresis.restype = ctypes.c_int
        cls.lib.test_normalize_and_downmix_and_fold.restype = ctypes.c_int
        cls.lib.test_channel_meter.restype = ctypes.c_int
        cls.lib.test_stage01_masks_beds_and_spatial_silence_fallback.restype = ctypes.c_int

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_surround_detector_hysteresis(self):
        rc = self.lib.test_surround_detector_hysteresis()
        self.assertEqual(rc, 0, f"Surround detector hysteresis failed with rc={rc}")

    def test_pcm_normalize_downmix_and_fold(self):
        rc = self.lib.test_normalize_and_downmix_and_fold()
        self.assertEqual(rc, 0, f"PCM normalize/downmix/fold failed with rc={rc}")

    def test_channel_meter_masks_and_dbfs(self):
        rc = self.lib.test_channel_meter()
        self.assertEqual(rc, 0, f"Channel meter failed with rc={rc}")

    def test_routing_decision_matrix(self):
        OFF, NATIVE, AUTO = 0, 1, 2
        BUILT_IN, HEADPHONES, EXT_STEREO, EXT_MULTI = 0, 1, 2, 3
        PASS_2, LPCM_51, LPCM_71, BED_2, BED_51, BED_71, DOWNMIX_2 = range(7)

        d = self.lib.run_decide_route
        # Mode OFF always avoids spatial & downmixes multichannel games cleanly
        self.assertEqual(d(OFF, HEADPHONES, 2, 2, 0), PASS_2)
        self.assertEqual(d(OFF, HEADPHONES, 2, 8, 1), DOWNMIX_2)
        self.assertEqual(d(OFF, EXT_MULTI, 8, 8, 1), DOWNMIX_2)

        # AirPods / Headphones: true 7.1/5.1 -> AmbienceBed; stereo/fake-8ch -> Bed2 in AUTO, Raw2 in NATIVE
        self.assertEqual(d(AUTO, HEADPHONES, 2, 8, 1), BED_71)
        self.assertEqual(d(AUTO, HEADPHONES, 2, 6, 1), BED_51)
        self.assertEqual(d(AUTO, HEADPHONES, 2, 8, 0), BED_2)   # fake 8ch (silent surrounds) caught!
        self.assertEqual(d(AUTO, HEADPHONES, 2, 2, 0), BED_2)
        self.assertEqual(d(NATIVE, HEADPHONES, 2, 8, 1), BED_71)
        self.assertEqual(d(NATIVE, HEADPHONES, 2, 8, 0), PASS_2) # NATIVE keeps stereo-only stream unspatialized
        self.assertEqual(d(NATIVE, HEADPHONES, 2, 2, 0), PASS_2)

        # HDMI / USB-C Multichannel TV Dock: true 7.1/5.1 -> zero-latency LPCM passthrough; fold 7.1->5.1 on 6ch AVR
        self.assertEqual(d(AUTO, EXT_MULTI, 8, 8, 1), LPCM_71)
        self.assertEqual(d(AUTO, EXT_MULTI, 6, 8, 1), LPCM_51)
        self.assertEqual(d(AUTO, EXT_MULTI, 8, 6, 1), LPCM_51)
        self.assertEqual(d(AUTO, EXT_MULTI, 8, 8, 0), PASS_2)  # fake 8ch -> clean 2.0 LPCM
        self.assertEqual(d(AUTO, EXT_MULTI, 8, 2, 0), PASS_2)  # stereo game -> clean 2.0 LPCM

        # External 2.0 TV / Built-in Speakers
        self.assertEqual(d(AUTO, EXT_STEREO, 2, 8, 1), DOWNMIX_2)
        self.assertEqual(d(AUTO, EXT_STEREO, 2, 2, 0), PASS_2)
        self.assertEqual(d(AUTO, BUILT_IN, 2, 8, 1), BED_71)
        self.assertEqual(d(AUTO, BUILT_IN, 2, 2, 0), PASS_2)

    def test_audiounit_route_change_restarts_stopped_remoteio(self):
        with open(os.path.join(SHIM_OVERRIDES, "AudioUnit.m"), encoding="utf-8") as f:
            src = f.read()
        for needle in (
            "AVAudioSessionRouteChangeNotification",
            "AVAudioSessionInterruptionNotification",
            "AVAudioSessionMediaServicesWereResetNotification",
            "UIApplicationDidBecomeActiveNotification",
            "kAudioOutputUnitProperty_IsRunning",
            "ShimConfigureRemoteIOOutputEx",
            "ShimReconfigureAllActiveUnitsEx(YES)",
            "ShimEnsureStartedUnitsRunning",
            "restartRetryCount < 3",
            "spatialBypassed",
            "ShimAudioPrepareSessionForGuestLaunch",
            "shim_spatial_silence_guard_step",
        ):
            self.assertIn(needle, src)

    def test_stage01_masks_beds_and_spatial_silence_fallback(self):
        rc = self.lib.test_stage01_masks_beds_and_spatial_silence_fallback()
        self.assertEqual(rc, 0, f"Stage 01 masks/beds/silence-fallback failed with rc={rc}")

    def test_surround_audio_probe_compiles_and_runs_dry(self):
        probe_c = os.path.join(HERE, "surround_audio_probe.c")
        probe_bin = os.path.join(self.tmp, "surround_audio_probe")
        r = subprocess.run(
            [
                "clang", "-Wall", "-Wextra", "-Werror", "-O2",
                probe_c,
                "-framework", "AudioToolbox",
                "-framework", "CoreFoundation",
                "-o", probe_bin,
            ],
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, msg=f"surround_audio_probe compile failed:\n{r.stderr}")

        r_help = subprocess.run([probe_bin, "--help"], capture_output=True, text=True)
        self.assertEqual(r_help.returncode, 0)
        self.assertIn("--channels 6|8", r_help.stdout)

        r6 = subprocess.run([probe_bin, "--channels", "6", "--seconds", "10", "--dry-run"], capture_output=True, text=True)
        self.assertEqual(r6.returncode, 0, msg=r6.stderr)
        self.assertIn("expected_mask=0x3F", r6.stdout)
        self.assertIn("dry_run_ok", r6.stdout)

        r8 = subprocess.run([probe_bin, "--channels", "8", "--seconds", "10", "--dry-run"], capture_output=True, text=True)
        self.assertEqual(r8.returncode, 0, msg=r8.stderr)
        self.assertIn("expected_mask=0xFF", r8.stdout)
        self.assertIn("dry_run_ok", r8.stdout)


if __name__ == "__main__":
    unittest.main()

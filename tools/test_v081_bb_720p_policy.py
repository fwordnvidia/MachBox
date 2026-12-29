#!/usr/bin/env python3
"""v0.8.1 Track D: verify Bloodborne explicit-720p eligibility & [BB_MEM_GUARD] policy.

Extracts and compiles the verbatim BBMachBoxExplicit720pEligible and
BBMachBoxApplyExplicit720pPolicy implementations from container/bb_hud_overlay.m
against Foundation on macOS, and verifies the bridge clamp/passthrough behavior in
bloodborne-runtime/ios/machbox_bridge/bb_machbox_bridge.m.
"""
from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
HUD_H = ROOT / "container" / "bb_hud_overlay.h"
HUD_M = ROOT / "container" / "bb_hud_overlay.m"
MAIN_M = ROOT / "container" / "main.m"
RT_BRIDGE_M = pathlib.Path(
    "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/bloodborne-runtime/ios/machbox_bridge/bb_machbox_bridge.m"
)


def extract_between(src: str, start: str, end: str) -> str:
    a = src.index(start)
    b = src.index(end, a + len(start))
    return src[a:b]


def build_and_run_policy_harness() -> subprocess.CompletedProcess[str]:
    hud_h = HUD_H.read_text(encoding="utf-8")
    hud_m = HUD_M.read_text(encoding="utf-8")
    thresholds = extract_between(
        hud_h,
        "#define BB_MACHBOX_HIGH_MEM_AVAIL_BYTES",
        "/* Pure decision helper",
    )
    funcs = extract_between(
        hud_m,
        "BOOL BBMachBoxExplicit720pEligible(",
        "void BBMachBoxQueryHardwareMemoryContext(",
    ) + "\n" + extract_between(
        hud_m,
        "BOOL BBMachBoxApplyExplicit720pPolicy(",
        "void BBMachBoxLoadProfileWithMemoryContext(",
    )

    has_bridge = RT_BRIDGE_M.is_file()
    if has_bridge:
        bridge_m = RT_BRIDGE_M.read_text(encoding="utf-8")
        bridge_clamp = extract_between(
            bridge_m,
            "    if (!(cfg->flags & BB_MACHBOX_FLAG_HIGH_MEM_PROFILE) && oh > 540u) {",
            "    g_cfg_rw = rw;",
        )
        bridge_fn_code = f"""
struct fake_cfg {{
    uint32_t flags;
    uint32_t render_width;
    uint32_t render_height;
    uint32_t output_width;
    uint32_t output_height;
}};

static void run_bridge_clamp_test(uint32_t flags, uint32_t rw_in, uint32_t rh_in,
                                  uint32_t ow_in, uint32_t oh_in,
                                  uint32_t *out_ow, uint32_t *out_oh) {{
    struct fake_cfg c = {{ flags, rw_in, rh_in, ow_in, oh_in }};
    struct fake_cfg *cfg = &c;
    const uint32_t rw = cfg->render_width ? cfg->render_width : 640u;
    const uint32_t rh = cfg->render_height ? cfg->render_height : 360u;
    uint32_t ow = cfg->output_width ? cfg->output_width : 960u;
    uint32_t oh = cfg->output_height ? cfg->output_height : 540u;
{bridge_clamp}
    if (out_ow) *out_ow = ow;
    if (out_oh) *out_oh = oh;
}}
"""
        bridge_test_calls = """
        // Bridge clamp tests (verbatim code from bb_machbox_bridge.m)
        uint32_t bow = 0, boh = 0;
        run_bridge_clamp_test(BB_MACHBOX_FLAG_HIGH_MEM_PROFILE, 1280, 720, 1920, 1080, &bow, &boh);
        assert_true(bow == 1920 && boh == 1080, "Bridge HIGH_MEM_PROFILE keeps 1920x1080");
        run_bridge_clamp_test(0u, 1280, 720, 1920, 1080, &bow, &boh);
        assert_true(bow == 960 && boh == 540, "Bridge missing HIGH_MEM_PROFILE clamps to 960x540");
"""
    else:
        bridge_fn_code = ""
        bridge_test_calls = ""

    harness_src = f"""
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define BB_MACHBOX_ASPECT_16_9 0u
#define BB_MACHBOX_ASPECT_AUTO 1u
#define BB_MACHBOX_FLAG_HIGH_MEM_PROFILE (1u << 0)

{thresholds}

typedef NS_ENUM(NSInteger, BBProfilePreset) {{
    BBProfilePresetLow1080 = 0,
    BBProfilePresetBal1080 = 1,
    BBProfilePresetRet1260 = 2,
    BBProfilePresetCompat540 = 3,
    BBProfilePresetHigh1080 = 4,
    BBProfilePresetNative1080 = 5,
}};

typedef struct {{
    BBProfilePreset preset;
    uint32_t aspect_mode;
    uint32_t render_width;
    uint32_t render_height;
    uint32_t output_width;
    uint32_t output_height;
}} BBMachBoxProfile;

static NSString *BBProfilePath(NSString *dataDir) {{
    return [dataDir stringByAppendingPathComponent:@"machbox_bb_profile.json"];
}}

static void BBMachBoxComputeDimensions(BBProfilePreset preset, uint32_t aspectMode,
                                       uint32_t *outRW, uint32_t *outRH,
                                       uint32_t *outOW, uint32_t *outOH) {{
    (void)aspectMode;
    uint32_t rw = 960, rh = 540, ow = 1920, oh = 1080;
    switch (preset) {{
        case BBProfilePresetLow1080: rw = 640; rh = 360; ow = 1920; oh = 1080; break;
        case BBProfilePresetBal1080: rw = 960; rh = 540; ow = 1920; oh = 1080; break;
        case BBProfilePresetHigh1080: rw = 1280; rh = 720; ow = 1920; oh = 1080; break;
        case BBProfilePresetNative1080: rw = 1916; rh = 1076; ow = 1920; oh = 1080; break;
        case BBProfilePresetRet1260: rw = 1124; rh = 632; ow = 2240; oh = 1260; break;
        case BBProfilePresetCompat540: rw = 640; rh = 360; ow = 960; oh = 540; break;
    }}
    if (outRW) *outRW = rw;
    if (outRH) *outRH = rh;
    if (outOW) *outOW = ow;
    if (outOH) *outOH = oh;
}}

{funcs}

{bridge_fn_code}

static void assert_true(int cond, const char *msg) {{
    if (!cond) {{
        fprintf(stderr, "ASSERTION FAILED: %s\\n", msg);
        exit(1);
    }}
}}

static NSString *write_profile_json(NSString *dir, NSString *json) {{
    NSError *err = nil;
    NSString *path = BBProfilePath(dir);
    BOOL ok = [json writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:&err];
    assert_true(ok, "write_profile_json failed");
    return dir;
}}

static BBMachBoxProfile make_compat_profile(void) {{
    BBMachBoxProfile p;
    memset(&p, 0, sizeof(p));
    p.preset = BBProfilePresetCompat540;
    p.aspect_mode = BB_MACHBOX_ASPECT_16_9;
    BBMachBoxComputeDimensions(p.preset, p.aspect_mode, &p.render_width, &p.render_height, &p.output_width, &p.output_height);
    return p;
}}

int main(void) {{
    @autoreleasepool {{
        const uint64_t MiB = 1ULL << 20;
        BOOL clamped = NO, granted = NO;

        // 1. 12GB iPhone Air (avail >= 4608 MiB) -> eligible
        assert_true(BBMachBoxExplicit720pEligible(12000ULL * MiB, 2, 6000ULL * MiB, &clamped) == YES, "12GB Air avail=6000");
        assert_true(clamped == NO, "12GB Air clamped==NO");

        // 2. 12GB iPhone Air with low avail (< 4608 MiB, 2P) -> not eligible, not clamped
        assert_true(BBMachBoxExplicit720pEligible(12000ULL * MiB, 2, 3600ULL * MiB, &clamped) == NO, "12GB Air 2P avail=3600");
        assert_true(clamped == NO, "12GB Air 2P clamped==NO");

        // 3. 8GB iPad M2 (4P) avail=3600 -> eligible
        assert_true(BBMachBoxExplicit720pEligible(7680ULL * MiB, 4, 3600ULL * MiB, &clamped) == YES, "8GB iPad M2 avail=3600");
        assert_true(clamped == NO, "8GB iPad M2 avail=3600 clamped==NO");

        // 4. 8GB iPad M2 (4P) avail=2800 -> NOT eligible, clamped=YES
        assert_true(BBMachBoxExplicit720pEligible(7680ULL * MiB, 4, 2800ULL * MiB, &clamped) == NO, "8GB iPad M2 avail=2800");
        assert_true(clamped == YES, "8GB iPad M2 avail=2800 clamped==YES");

        // 5. 6GB/2P device avail=3600 -> NOT eligible, clamped=NO
        assert_true(BBMachBoxExplicit720pEligible(6144ULL * MiB, 2, 3600ULL * MiB, &clamped) == NO, "6GB 2P avail=3600");
        assert_true(clamped == NO, "6GB 2P clamped==NO");

        // 6. 8GB/2P device avail=3600 -> NOT eligible, clamped=NO
        assert_true(BBMachBoxExplicit720pEligible(8192ULL * MiB, 2, 3600ULL * MiB, &clamped) == NO, "8GB 2P avail=3600");
        assert_true(clamped == NO, "8GB 2P clamped==NO");

        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [fm createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil];

        // Case A: 8GB iPad M2 avail=3600 + explicit high_1080 -> 1280x720 -> 1920x1080
        NSString *dA = [base stringByAppendingPathComponent:@"A"];
        [fm createDirectoryAtPath:dA withIntermediateDirectories:YES attributes:nil error:nil];
        write_profile_json(dA, @"{{\\"preset\\": \\"high_1080\\"}}");
        BBMachBoxProfile pA = make_compat_profile();
        BOOL appA = BBMachBoxApplyExplicit720pPolicy(dA, 7680ULL * MiB, 4, 3600ULL * MiB, YES, &pA, &granted, &clamped);
        assert_true(appA && granted && !clamped, "Case A granted");
        assert_true(pA.preset == BBProfilePresetHigh1080 && pA.render_width == 1280 && pA.render_height == 720 &&
                    pA.output_width == 1920 && pA.output_height == 1080, "Case A 1280x720->1920x1080");

        // Case B: 8GB iPad M2 avail=3600 + explicit custom 1280x720 -> 1920x1080
        NSString *dB = [base stringByAppendingPathComponent:@"B"];
        [fm createDirectoryAtPath:dB withIntermediateDirectories:YES attributes:nil error:nil];
        write_profile_json(dB, @"{{\\"preset\\": \\"custom\\", \\"render_width\\": 1280, \\"render_height\\": 720, \\"output_width\\": 1920, \\"output_height\\": 1080}}");
        BBMachBoxProfile pB = make_compat_profile();
        BOOL appB = BBMachBoxApplyExplicit720pPolicy(dB, 7680ULL * MiB, 4, 3600ULL * MiB, YES, &pB, &granted, &clamped);
        assert_true(appB && granted && !clamped, "Case B granted");
        assert_true(pB.render_width == 1280 && pB.render_height == 720 &&
                    pB.output_width == 1920 && pB.output_height == 1080, "Case B custom dims");

        // Case C: 8GB iPad M2 avail=3600 + oversized custom 1600x900 -> 2560x1440 capped to 1280x720 -> 1920x1080
        NSString *dC = [base stringByAppendingPathComponent:@"C"];
        [fm createDirectoryAtPath:dC withIntermediateDirectories:YES attributes:nil error:nil];
        write_profile_json(dC, @"{{\\"preset\\": \\"custom\\", \\"render_width\\": 1600, \\"render_height\\": 900, \\"output_width\\": 2560, \\"output_height\\": 1440}}");
        BBMachBoxProfile pC = make_compat_profile();
        BOOL appC = BBMachBoxApplyExplicit720pPolicy(dC, 7680ULL * MiB, 4, 3600ULL * MiB, YES, &pC, &granted, &clamped);
        assert_true(appC && granted && !clamped, "Case C granted capped");
        assert_true(pC.render_width == 1280 && pC.render_height == 720 &&
                    pC.output_width == 1920 && pC.output_height == 1080, "Case C capped to 720p->1080p");

        // Case D: 8GB iPad M2 avail=3600 + no preset + explicit render_width/height
        NSString *dD = [base stringByAppendingPathComponent:@"D"];
        [fm createDirectoryAtPath:dD withIntermediateDirectories:YES attributes:nil error:nil];
        write_profile_json(dD, @"{{\\"render_width\\": 1280, \\"render_height\\": 720}}");
        BBMachBoxProfile pD = make_compat_profile();
        BOOL appD = BBMachBoxApplyExplicit720pPolicy(dD, 7680ULL * MiB, 4, 3600ULL * MiB, YES, &pD, &granted, &clamped);
        assert_true(appD && granted && !clamped, "Case D explicit dims without preset");
        assert_true(pD.render_width == 1280 && pD.render_height == 720 &&
                    pD.output_width == 1920 && pD.output_height == 1080, "Case D default output 1920x1080");

        // Case E: 8GB iPad M2 avail=2800 + explicit high_1080 -> CLAMPED with [BB_MEM_GUARD]
        NSString *dE = [base stringByAppendingPathComponent:@"E"];
        [fm createDirectoryAtPath:dE withIntermediateDirectories:YES attributes:nil error:nil];
        write_profile_json(dE, @"{{\\"preset\\": \\"high_1080\\"}}");
        BBMachBoxProfile pE = make_compat_profile();
        BOOL appE = BBMachBoxApplyExplicit720pPolicy(dE, 7680ULL * MiB, 4, 2800ULL * MiB, YES, &pE, &granted, &clamped);
        assert_true(appE && !granted && clamped, "Case E clamped");
        assert_true(pE.preset == BBProfilePresetCompat540 && pE.output_height == 540, "Case E downgraded compat_540");

        // Case F: 8GB iPad M2 avail=3600 + Auto default (no JSON) -> bal_1080 (540p -> 1080p)
        NSString *dF = [base stringByAppendingPathComponent:@"F"];
        [fm createDirectoryAtPath:dF withIntermediateDirectories:YES attributes:nil error:nil];
        BBMachBoxProfile pF = make_compat_profile();
        BOOL appF = BBMachBoxApplyExplicit720pPolicy(dF, 7680ULL * MiB, 4, 3600ULL * MiB, YES, &pF, &granted, &clamped);
        assert_true(appF && !granted && !clamped, "Case F Auto default on iPad");
        assert_true(pF.preset == BBProfilePresetBal1080 && pF.render_width == 960 && pF.render_height == 540 &&
                    pF.output_width == 1920 && pF.output_height == 1080, "Case F bal_1080");

        // Case G: 8GB non-iPad avail=3600 + Auto default -> stays compat_540
        BBMachBoxProfile pG = make_compat_profile();
        BOOL appG = BBMachBoxApplyExplicit720pPolicy(dF, 7680ULL * MiB, 4, 3600ULL * MiB, NO, &pG, &granted, &clamped);
        assert_true(!appG && !granted && !clamped && pG.preset == BBProfilePresetCompat540, "Case G non-iPad compat_540");

        // Case H: 6GB/2P device avail=3600 + explicit high_1080 -> NOT eligible
        BBMachBoxProfile pH = make_compat_profile();
        BOOL appH = BBMachBoxApplyExplicit720pPolicy(dA, 6144ULL * MiB, 2, 3600ULL * MiB, YES, &pH, &granted, &clamped);
        assert_true(!appH && !granted && !clamped && pH.preset == BBProfilePresetCompat540, "Case H 6GB/2P blocked");

{bridge_test_calls}

        [fm removeItemAtPath:base error:nil];
        printf("ALL_POLICY_CASES_PASSED\\n");
    }}
    return 0;
}}
"""
    with tempfile.TemporaryDirectory(prefix="bb720p_") as td:
        src_path = pathlib.Path(td) / "test_policy.m"
        bin_path = pathlib.Path(td) / "test_policy"
        src_path.write_text(harness_src, encoding="utf-8")
        compile_cmd = [
            "xcrun", "--sdk", "macosx", "clang",
            "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            "-framework", "Foundation",
            str(src_path), "-o", str(bin_path),
        ]
        subprocess.run(compile_cmd, check=True, text=True, capture_output=True)
        return subprocess.run([str(bin_path)], check=True, text=True, capture_output=True)


class TestV081BB720pPolicy(unittest.TestCase):
    def test_compiled_policy_and_bridge_clamp_matrix(self) -> None:
        proc = build_and_run_policy_harness()
        self.assertIn("ALL_POLICY_CASES_PASSED", proc.stdout)
        # Verify explicit [BB_MEM_GUARD] log from Case E
        self.assertIn("[BB_MEM_GUARD] explicit 720p clamped to compat_540", proc.stderr)
        self.assertIn("avail_mb=2800", proc.stderr)
        self.assertIn("threshold_mb=3276", proc.stderr)
        self.assertIn("phys_mb=7680", proc.stderr)
        self.assertIn("perf_cores=4", proc.stderr)
        # Verify bridge clamp log when HIGH_MEM_PROFILE missing (external checkout present)
        if RT_BRIDGE_M.is_file():
            self.assertIn("[BB_MEM_GUARD] bridge clamped output 1920x1080 -> 960x540", proc.stderr)

    def test_main_and_bridge_wiring_and_no_autobalance(self) -> None:
        main_m = MAIN_M.read_text(encoding="utf-8")
        self.assertIn("BBMachBoxLoadProfile(@(gBBDataDirBuf), gBBHighMemAvailable, &gBBActiveProfile);", main_m)
        self.assertIn("BBMachBoxQueryHardwareMemoryContext(&bbPhysBytes, &bbPerfCores, NULL);", main_m)
        self.assertIn("BBMachBoxApplyExplicit720pPolicy(", main_m)
        self.assertIn("gBBLaunchConfig.flags |= BB_MACHBOX_FLAG_HIGH_MEM_PROFILE;", main_m)

        if RT_BRIDGE_M.is_file():
            bridge_m = RT_BRIDGE_M.read_text(encoding="utf-8")
            self.assertIn("[BB_MEM_GUARD] bridge clamped output", bridge_m)
            self.assertIn('setenv("BB_RENDER_RES", buf, 0);', bridge_m)
            self.assertIn('setenv("BB_OUTPUT_RES", buf, 0);', bridge_m)
            # BB_METALFX_FI must pass straight through untouched in bridge.
            self.assertNotIn('setenv("BB_METALFX_FI"', bridge_m)

        for p in (ROOT / "container").rglob("*"):
            if p.suffix not in (".m", ".mm", ".h", ".c"):
                continue
            txt = p.read_text(encoding="utf-8", errors="ignore")
            self.assertNotIn("自动配平", txt, f"{p.name} must not contain 自动配平")


if __name__ == "__main__":
    unittest.main(verbosity=2)

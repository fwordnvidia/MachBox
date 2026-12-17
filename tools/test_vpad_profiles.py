#!/usr/bin/env python3
"""Host Objective-C unit tests for VirtualPadProfiles.h (Global + Per-Game layouts & overrides)."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
SHIM_OVERRIDES = os.path.join(ROOT, "shim", "overrides")

HARNESS_OBJC = r"""
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#import "VirtualPadProfiles.h"

int main(void) {
    @autoreleasepool {
        NSString *suite = [NSString stringWithFormat:@"com.machbox.test.vpad.%@", NSUUID.UUID.UUIDString];
        NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:suite];
        assert(ud != nil);

        // 1. Default global inheritance when no overrides exist
        assert([ShimVPadResolveStyle(ud, @"hades_ii") isEqualToString:@"xbox"]);
        assert([ShimVPadResolveStyle(ud, @"celeste") isEqualToString:@"xbox"]);
        assert(!ShimVPadHasGameOverride(ud, @"hades_ii"));
        assert(!ShimVPadHasGlobalCustomGeometry(ud));

        // 2. Global style & custom geometry propagate to all un-customized games
        ShimVPadSaveGlobalStyle(ud, @"ps");
        NSDictionary *globalGeom = @{
            @"globalScale": @(1.15),
            @"padAlpha": @(0.70),
            @"controls": @{@"a": @{@"cx": @(0.90), @"cy": @(0.80), @"scale": @(1.20)}},
        };
        ShimVPadSaveGlobalGeometry(ud, globalGeom);
        assert(ShimVPadHasGlobalCustomGeometry(ud));
        assert([ShimVPadResolveStyle(ud, @"hades_ii") isEqualToString:@"ps"]);
        assert([ShimVPadResolveStyle(ud, @"celeste") isEqualToString:@"ps"]);
        NSDictionary *resG = ShimVPadResolveGeometry(ud, @"hades_ii");
        assert(fabs([resG[@"globalScale"] doubleValue] - 1.15) < 1e-4);
        assert([resG[@"controls"] count] == 1);

        // 3. Fork / save per-game override for Hades II only -> Celeste continues following global
        NSDictionary *hadesGeom = @{
            @"globalScale": @(0.95),
            @"padAlpha": @(0.50),
            @"controls": @{
                @"opt": @{@"cx": @(0.42), @"cy": @(0.12), @"scale": @(0.90)},
                @"menu": @{@"cx": @(0.58), @"cy": @(0.12), @"scale": @(0.90)},
            },
        };
        ShimVPadSaveGameProfile(ud, @"hades_ii", @"Hades II", @"xbox", hadesGeom);
        assert(ShimVPadHasGameOverride(ud, @"hades_ii"));
        assert(!ShimVPadHasGameOverride(ud, @"celeste"));
        assert([ShimVPadResolveStyle(ud, @"hades_ii") isEqualToString:@"xbox"]);
        assert([ShimVPadResolveStyle(ud, @"celeste") isEqualToString:@"ps"]);

        // 4. Changing global style & global geometry leaves Hades II override untouched
        ShimVPadSaveGlobalStyle(ud, @"ns");
        ShimVPadSaveGlobalGeometry(ud, @{@"globalScale": @(0.85), @"padAlpha": @(1.0), @"controls": @{}});
        assert([ShimVPadResolveStyle(ud, @"celeste") isEqualToString:@"ns"]);
        assert(fabs([ShimVPadResolveGeometry(ud, @"celeste")[@"globalScale"] doubleValue] - 0.85) < 1e-4);
        assert([ShimVPadResolveStyle(ud, @"hades_ii") isEqualToString:@"xbox"]);
        NSDictionary *hadesRes = ShimVPadResolveGeometry(ud, @"hades_ii");
        assert(fabs([hadesRes[@"globalScale"] doubleValue] - 0.95) < 1e-4);
        assert([hadesRes[@"controls"] count] == 2);

        // 5. Clearing global custom geometry preserves per-game overrides
        ShimVPadClearGlobalGeometry(ud);
        assert(!ShimVPadHasGlobalCustomGeometry(ud));
        assert(ShimVPadHasGameOverride(ud, @"hades_ii"));
        assert([ShimVPadResolveGeometry(ud, @"hades_ii")[@"controls"] count] == 2);

        // 6. Listing overrides returns expected metadata
        ShimVPadSaveGameProfile(ud, @"a_game", @"Alpha Game", @"ps", @{@"globalScale": @(1.0), @"padAlpha": @(1.0), @"controls": @{@"x": @{@"cx": @(0.8)}}});
        NSArray<NSDictionary *> *listed = ShimVPadListGameOverrides(ud);
        assert(listed.count == 2);
        assert([listed[0][@"gameId"] isEqualToString:@"a_game"]);
        assert([listed[0][@"customCount"] integerValue] == 1);
        assert([listed[1][@"gameId"] isEqualToString:@"hades_ii"]);
        assert([listed[1][@"customCount"] integerValue] == 2);

        // 7. Clearing Hades II override restores global inheritance for Hades II only
        ShimVPadClearGameOverride(ud, @"hades_ii");
        assert(!ShimVPadHasGameOverride(ud, @"hades_ii"));
        assert([ShimVPadResolveStyle(ud, @"hades_ii") isEqualToString:@"ns"]);
        assert([ShimVPadResolveGeometry(ud, @"hades_ii")[@"controls"] count] == 0);
        assert(ShimVPadHasGameOverride(ud, @"a_game"));

        // 8. Clear all overrides
        ShimVPadClearAllGameOverrides(ud);
        assert(ShimVPadListGameOverrides(ud).count == 0);

        [ud removePersistentDomainForName:suite];
    }
    return 0;
}
"""


class VirtualPadProfilesTests(unittest.TestCase):
    def test_global_and_per_game_layout_resolution_and_isolation(self):
        with tempfile.TemporaryDirectory() as tmp:
            harness = os.path.join(tmp, "test_vpad.m")
            bin_path = os.path.join(tmp, "test_vpad")
            with open(harness, "w", encoding="utf-8") as f:
                f.write(HARNESS_OBJC)
            comp = subprocess.run(
                [
                    "xcrun", "clang", "-fobjc-arc", "-Wall", "-Werror",
                    "-I", SHIM_OVERRIDES,
                    harness,
                    "-framework", "Foundation",
                    "-o", bin_path,
                ],
                capture_output=True, text=True,
            )
            self.assertEqual(comp.returncode, 0, msg=f"compile failed:\n{comp.stderr}")
            run = subprocess.run([bin_path], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, msg=f"test failed:\n{run.stderr}\n{run.stdout}")


if __name__ == "__main__":
    unittest.main()

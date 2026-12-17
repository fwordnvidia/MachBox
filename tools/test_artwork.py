#!/usr/bin/env python3
"""Host unit tests for container/game_artwork.m ICNS chunk extraction."""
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
CONTAINER = os.path.join(ROOT, "container")

HARNESS_OBJC = r"""
#import <Foundation/Foundation.h>
#include <assert.h>
#include <string.h>
#import "game_artwork.h"

static void AppendBE32(NSMutableData *d, uint32_t v) {
    uint8_t b[4] = { (uint8_t)(v >> 24), (uint8_t)(v >> 16), (uint8_t)(v >> 8), (uint8_t)v };
    [d appendBytes:b length:4];
}

static NSData *MakeChunk(const char tag[4], NSData *payload) {
    NSMutableData *c = [NSMutableData new];
    [c appendBytes:tag length:4];
    AppendBE32(c, (uint32_t)(8 + payload.length));
    [c appendData:payload];
    return c;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        static const uint8_t kPngHead[8] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};

        // 1. Null & corrupt safety
        assert(MCExtractBestImageDataFromICNSData(nil) == nil);
        assert(MCExtractBestImageDataFromICNSData([NSData dataWithBytes:"bad!" length:4]) == nil);
        assert(MCExtractBestImageDataFromICNSData([NSData dataWithBytes:"nope123456789012" length:16]) == nil);

        // 2. Synthetic ICNS with non-PNG ic04, small ic07 PNG, and larger ic13 (512px) PNG
        NSMutableData *smallPng = [NSMutableData dataWithBytes:kPngHead length:8];
        [smallPng appendBytes:"SMALL" length:5];
        NSMutableData *hiPng = [NSMutableData dataWithBytes:kPngHead length:8];
        [hiPng appendBytes:"HI512_PAYLOAD" length:13];
        NSData *rawMask = [NSData dataWithBytes:"RAW_ICON_DATA" length:13];

        NSMutableData *body = [NSMutableData new];
        [body appendData:MakeChunk("ic04", rawMask)];
        [body appendData:MakeChunk("ic07", smallPng)];
        [body appendData:MakeChunk("ic13", hiPng)];

        NSMutableData *icns = [NSMutableData new];
        [icns appendBytes:"icns" length:4];
        AppendBE32(icns, (uint32_t)(8 + body.length));
        [icns appendData:body];

        NSData *picked = MCExtractBestImageDataFromICNSData(icns);
        assert(picked != nil);
        assert([picked isEqualToData:hiPng]);

        // 3. Truncated chunk safety
        NSMutableData *trunc = [icns mutableCopy];
        trunc.length = 24;
        assert(MCExtractBestImageDataFromICNSData(trunc) == nil);

        // 4. Real Hades II AppIcon.icns if path passed
        if (argc >= 2 && argv[1][0]) {
            NSData *realIcns = [NSData dataWithContentsOfFile:@(argv[1])];
            if (realIcns.length) {
                NSData *best = MCExtractBestImageDataFromICNSData(realIcns);
                assert(best != nil);
                assert(best.length > 50000);
                const uint8_t *b = (const uint8_t *)best.bytes;
                assert(memcmp(b, kPngHead, 8) == 0);
            }
        }
    }
    return 0;
}
"""


class ArtworkTests(unittest.TestCase):
    def test_icns_extraction(self):
        hades_icns = os.environ.get("HADES_ICNS_PATH", "")
        arg = hades_icns if hades_icns and os.path.exists(hades_icns) else ""
        with tempfile.TemporaryDirectory() as tmp:
            harness = os.path.join(tmp, "test_art.m")
            bin_path = os.path.join(tmp, "test_art")
            with open(harness, "w") as f:
                f.write(HARNESS_OBJC)
            r = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-Wall", "-Werror",
                    "-DMC_ARTWORK_UNIT_TEST=1",
                    "-I", CONTAINER,
                    os.path.join(CONTAINER, "game_artwork.m"),
                    harness,
                    "-framework", "Foundation",
                    "-o", bin_path,
                ],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, msg=f"compile failed:\n{r.stderr}")
            run = subprocess.run([bin_path, arg], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, msg=f"test failed:\n{run.stderr}\n{run.stdout}")


if __name__ == "__main__":
    unittest.main()

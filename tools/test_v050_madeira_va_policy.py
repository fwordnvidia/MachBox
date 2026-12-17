#!/usr/bin/env python3
"""Host-only checks for the Madeira fixed-base exe window / JIT-pool placement policy."""
from __future__ import annotations

import os
import shutil
import struct
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
HEADER_DIR = os.path.join(ROOT, "container")
POLICY_HEADER = os.path.join(HEADER_DIR, "madeira_va_policy.h")
HIGHJIT_DYLIB = os.path.join(ROOT, "build", "madeira-prebuilt-highjit", "libMadeiraEngine.dylib")


def make_pe(path: str, *, image_base: int, size_of_image: int, characteristics: int,
            reloc_size: int = 0) -> None:
    data = bytearray(4096)
    data[0:2] = b"MZ"
    pe = 0x80
    struct.pack_into("<I", data, 0x3C, pe)
    data[pe:pe + 4] = b"PE\0\0"
    struct.pack_into("<H", data, pe + 4, 0x8664)       # AMD64
    struct.pack_into("<H", data, pe + 22, characteristics)
    opt = pe + 24
    struct.pack_into("<H", data, opt, 0x20B)           # PE32+
    struct.pack_into("<Q", data, opt + 24, image_base)
    struct.pack_into("<I", data, opt + 56, size_of_image)
    struct.pack_into("<I", data, opt + 108, 16)        # NumberOfRvaAndSizes
    # Base relocation data directory (index 5) lives at optional header + 112 + 5*8.
    struct.pack_into("<I", data, opt + 112 + 5 * 8 + 4, reloc_size)
    with open(path, "wb") as f:
        f.write(data)


class MadeiraVaPolicyTests(unittest.TestCase):
    def test_pe_window_policy_and_no_overlap(self) -> None:
        if not shutil.which("xcrun") and not shutil.which("clang"):
            self.skipTest("clang is required for the host policy test")
        with tempfile.TemporaryDirectory(prefix="mc_va_policy_") as td:
            p5r_like = os.path.join(td, "p5r_like.exe")
            small = os.path.join(td, "small.exe")
            reloc = os.path.join(td, "reloc.exe")
            high = os.path.join(td, "high.exe")
            make_pe(p5r_like, image_base=0x140000000, size_of_image=0x18133000,
                    characteristics=0x23, reloc_size=0)
            make_pe(small, image_base=0x140000000, size_of_image=0x08000000,
                    characteristics=0x23, reloc_size=0)
            make_pe(reloc, image_base=0x140000000, size_of_image=0x18133000,
                    characteristics=0x22, reloc_size=0x10000)
            make_pe(high, image_base=0x700000000, size_of_image=0x18133000,
                    characteristics=0x23, reloc_size=0)
            src = os.path.join(td, "probe.c")
            exe = os.path.join(td, "probe")
            with open(src, "w", encoding="utf-8") as f:
                f.write(r'''
#include <stdio.h>
#include "madeira_va_policy.h"
int main(int argc, char **argv) {
    for (int i = 1; i < argc; ++i) {
        printf("%llu\n", (unsigned long long)madeira_pe_required_window_bytes(argv[i]));
    }
    const uint64_t win = 0x140000000ULL, pool = 0x159000000ULL;
    printf("overlap=%d,%d,%d\n",
        (int)madeira_va_overlaps(win, 0x19000000ULL, pool, 0x11000000ULL),
        (int)madeira_va_overlaps(win, 0x19000000ULL, 0x148000000ULL, 0x20000000ULL),
        (int)madeira_va_overlaps(win, 0x19000000ULL, 0x100000000ULL, 0x1000000ULL));
    printf("roundup=%llu\n", (unsigned long long)madeira_va_align_up(0x18133000ULL, 0x1000000ULL));
    return 0;
}
''')
            subprocess.run(["clang", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                            "-I", HEADER_DIR, src, "-o", exe], check=True)
            out = subprocess.check_output([exe, p5r_like, small, reloc, high],
                                          text=True).splitlines()
            self.assertEqual([int(x) for x in out[:4]],
                             [0x19000000, 0, 0, 0])
            self.assertEqual(out[4], "overlap=0,1,0")
            # 0x18133000 rounded to 16 MiB is 0x19000000 = 419430400.
            self.assertEqual(int(out[5].split("=")[1]), 0x19000000)

    def test_built_highjit_engine_exports(self) -> None:
        if not os.path.isfile(HIGHJIT_DYLIB):
            self.skipTest("build/madeira-prebuilt-highjit/libMadeiraEngine.dylib not built")
        text = subprocess.check_output(["nm", "-gU", HIGHJIT_DYLIB], text=True)
        syms = {line.split()[-1] for line in text.splitlines() if line.strip()}
        required = {
            "_machbox_madeira_abi_version",
            "_machbox_madeira_adopt_early_va",
            "_machbox_madeira_bind_gamepad_slot",
            "_machbox_madeira_frame_count",
            "_machbox_madeira_get_cursor_pos",
            "_machbox_madeira_get_guest_size",
            "_machbox_madeira_get_live_perf",
            "_machbox_madeira_inject_mouse_event",
            "_machbox_madeira_is_cursor_locked_for_3d",
            "_machbox_madeira_is_full_runtime",
            "_machbox_madeira_is_running",
            "_machbox_madeira_key_event",
            "_machbox_madeira_launch_game",
            "_machbox_madeira_reserve_early_va",
            "_machbox_madeira_set_gamepad_enabled",
            "_machbox_madeira_set_gamepad_state",
            "_machbox_madeira_set_metal_layer",
            "_machbox_madeira_set_rumble_callback",
            "_machbox_madeira_set_rumble_enabled",
            "_machbox_madeira_set_screen_size",
            "_machbox_madeira_set_surface_frame",
            "_machbox_madeira_set_text_input_callback",
            "_machbox_madeira_set_touch_mouse_mode",
            "_machbox_madeira_text_event",
            "_machbox_madeira_touch_event",
        }
        self.assertEqual(sorted(required - syms), [])


if __name__ == "__main__":
    unittest.main()

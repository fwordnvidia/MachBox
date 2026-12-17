#!/usr/bin/env python3
"""Host C tests for Win32 text-input class matching, I-beam detection, and VK mapping."""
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
HEADER = os.path.join(ROOT, "container", "madeira_text_input.h")

C_TEST_DRIVER = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "madeira_text_input.h"

static void test_win32_classes(void) {
    assert(mc_is_win32_text_input_class("Edit"));
    assert(mc_is_win32_text_input_class("EDIT"));
    assert(mc_is_win32_text_input_class("RichEdit20W"));
    assert(mc_is_win32_text_input_class("RICHEDIT50W"));
    assert(mc_is_win32_text_input_class("MsftEdit50W"));
    assert(mc_is_win32_text_input_class("Scintilla"));
    assert(mc_is_win32_text_input_class("TEdit"));
    assert(mc_is_win32_text_input_class("TextBox"));
    assert(mc_is_win32_text_input_class("ComboBox"));
    assert(mc_is_win32_text_input_class("WindowsForms10.EDIT.app.0.141b42a_r6_ad1"));

    assert(!mc_is_win32_text_input_class(NULL));
    assert(!mc_is_win32_text_input_class(""));
    assert(!mc_is_win32_text_input_class("Button"));
    assert(!mc_is_win32_text_input_class("Static"));
    assert(!mc_is_win32_text_input_class("SysListView32"));
    assert(!mc_is_win32_text_input_class("Chrome_WidgetWin_1"));
    assert(!mc_is_win32_text_input_class("LWJGL"));
}

static void set_px(uint32_t *buf, int w, int h, int x, int y, uint32_t argb) {
    if (x >= 0 && x < w && y >= 0 && y < h) {
        buf[(size_t)y * (size_t)w + (size_t)x] = argb;
    }
}

static void test_ibeam_cursor_detector(void) {
    uint32_t buf[32 * 32];

    // 1. Classic 32x32 I-beam cursor with serifs at top/bottom and 2px center stem.
    memset(buf, 0, sizeof(buf));
    for (int x = 12; x <= 20; x++) {
        set_px(buf, 32, 32, x, 6, 0xFFFFFFFFu);
        set_px(buf, 32, 32, x, 25, 0xFFFFFFFFu);
    }
    for (int y = 7; y <= 24; y++) {
        set_px(buf, 32, 32, 16, y, 0xFF000000u);
        set_px(buf, 32, 32, 17, y, 0xFFFFFFFFu);
    }
    assert(mc_is_ibeam_cursor_bgra(buf, 32, 32, 16, 15));

    // 2. Slim 3px sans-serif stem cursor (still tall, thin, center hotspot).
    memset(buf, 0, sizeof(buf));
    for (int y = 6; y <= 25; y++) {
        set_px(buf, 32, 32, 15, y, 0xFFFFFFFFu);
        set_px(buf, 32, 32, 16, y, 0xFF000000u);
        set_px(buf, 32, 32, 17, y, 0xFFFFFFFFu);
    }
    assert(mc_is_ibeam_cursor_bgra(buf, 32, 32, 16, 15));

    // 3. Arrow cursor: top-left hotspot + widening body.
    memset(buf, 0, sizeof(buf));
    for (int y = 2; y <= 18; y++) {
        int span = (y < 14) ? (y - 1) : 5;
        for (int x = 2; x < 2 + span; x++) {
            set_px(buf, 32, 32, x, y, 0xFFFFFFFFu);
        }
    }
    assert(!mc_is_ibeam_cursor_bgra(buf, 32, 32, 2, 2));

    // 4. Pointing hand cursor: hotspot at fingertip (top edge).
    memset(buf, 0, sizeof(buf));
    for (int y = 2; y <= 22; y++) {
        int w = (y < 10) ? 3 : 10;
        for (int x = 14; x < 14 + w; x++) {
            set_px(buf, 32, 32, x, y, 0xFFFFFFFFu);
        }
    }
    assert(!mc_is_ibeam_cursor_bgra(buf, 32, 32, 15, 3));

    // 5. Solid square (crosshair/box) and thick solid rectangle rejected.
    memset(buf, 0, sizeof(buf));
    for (int y = 6; y <= 25; y++) {
        for (int x = 6; x <= 25; x++) {
            set_px(buf, 32, 32, x, y, 0xFFFFFFFFu);
        }
    }
    assert(!mc_is_ibeam_cursor_bgra(buf, 32, 32, 16, 16));

    memset(buf, 0, sizeof(buf));
    for (int y = 6; y <= 25; y++) {
        for (int x = 13; x <= 18; x++) {
            set_px(buf, 32, 32, x, y, 0xFFFFFFFFu);
        }
    }
    assert(!mc_is_ibeam_cursor_bgra(buf, 32, 32, 16, 16));

    assert(!mc_is_ibeam_cursor_bgra(NULL, 32, 32, 16, 16));
    assert(!mc_is_ibeam_cursor_bgra(buf, 6, 6, 3, 3));
}

static void test_vk_mapping(void) {
    uint16_t vk = 0;
    bool shift = false;

    assert(mc_ascii_to_win_vk('a', &vk, &shift) && vk == 'A' && !shift);
    assert(mc_ascii_to_win_vk('Z', &vk, &shift) && vk == 'Z' && shift);
    assert(mc_ascii_to_win_vk('5', &vk, &shift) && vk == '5' && !shift);
    assert(mc_ascii_to_win_vk('@', &vk, &shift) && vk == '2' && shift);
    assert(mc_ascii_to_win_vk('_', &vk, &shift) && vk == 0xBD && shift);
    assert(mc_ascii_to_win_vk(':', &vk, &shift) && vk == 0xBA && shift);
    assert(mc_ascii_to_win_vk('\n', &vk, &shift) && vk == 0x0D && !shift);
    assert(mc_ascii_to_win_vk('\r', &vk, &shift) && vk == 0x0D && !shift);
    assert(mc_ascii_to_win_vk('\t', &vk, &shift) && vk == 0x09 && !shift);
    assert(mc_ascii_to_win_vk('\b', &vk, &shift) && vk == 0x08 && !shift);
    assert(mc_ascii_to_win_vk(0x1B, &vk, &shift) && vk == 0x1B && !shift);

    // Non-ASCII codepoints (CJK, Emoji) must return false -> KEYEVENTF_UNICODE.
    assert(!mc_ascii_to_win_vk(0x4F60u, &vk, &shift));
    assert(!mc_ascii_to_win_vk(0x597Du, &vk, &shift));
    assert(!mc_ascii_to_win_vk(0x1F600u, &vk, &shift));
}

int main(void) {
    test_win32_classes();
    test_ibeam_cursor_detector();
    test_vk_mapping();
    printf("KEYBOARD_AUTOPOPUP_C_TESTS_OK\n");
    return 0;
}
"""


class KeyboardAutoPopupTests(unittest.TestCase):
    def test_header_c_logic(self) -> None:
        self.assertTrue(os.path.isfile(HEADER))
        with tempfile.TemporaryDirectory() as tmp:
            src = os.path.join(tmp, "driver.c")
            exe = os.path.join(tmp, "driver")
            with open(src, "w", encoding="utf-8") as f:
                f.write(C_TEST_DRIVER)
            comp = subprocess.run(
                ["clang", "-Wall", "-Wextra", "-Werror", "-I", os.path.dirname(HEADER), src, "-o", exe],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(comp.returncode, 0, msg=f"clang failed:\n{comp.stderr}")
            res = subprocess.run([exe], capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertIn("KEYBOARD_AUTOPOPUP_C_TESTS_OK", res.stdout)


if __name__ == "__main__":
    unittest.main()

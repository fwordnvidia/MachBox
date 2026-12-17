import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import json
import os
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CONTAINER_DIR = os.path.join(REPO_ROOT, "container")


class KeyboardAndDoctorTests(unittest.TestCase):
    def test_c_soft_kbd_core_fallback_and_diag_ring(self):
        c_harness = r"""
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "builtin_soft_kbd_core.h"
#include "diag_ring.h"

int main(int argc, char **argv) {
    assert(argc >= 2);
    const char *log_path = argv[1];

    // 1. Key resolution tests
    MachBoxSoftKeyAction act;
    assert(machbox_soft_kbd_resolve_key("a", false, &act));
    assert(!act.is_vk && strcmp(act.utf8, "a") == 0);

    assert(machbox_soft_kbd_resolve_key("a", true, &act));
    assert(!act.is_vk && strcmp(act.utf8, "A") == 0);

    assert(machbox_soft_kbd_resolve_key("2", false, &act));
    assert(!act.is_vk && strcmp(act.utf8, "2") == 0);

    assert(machbox_soft_kbd_resolve_key("2", true, &act));
    assert(!act.is_vk && strcmp(act.utf8, "@") == 0);

    assert(machbox_soft_kbd_resolve_key("space", false, &act));
    assert(!act.is_vk && strcmp(act.utf8, " ") == 0);

    assert(machbox_soft_kbd_resolve_key("esc", false, &act) && act.is_vk && act.vk == 0x1B);
    assert(machbox_soft_kbd_resolve_key("tab", false, &act) && act.is_vk && act.vk == 0x09);
    assert(machbox_soft_kbd_resolve_key("bksp", false, &act) && act.is_vk && act.vk == 0x08);
    assert(machbox_soft_kbd_resolve_key("enter", false, &act) && act.is_vk && act.vk == 0x0D);
    assert(machbox_soft_kbd_resolve_key("left", false, &act) && act.is_vk && act.vk == 0x25);
    assert(machbox_soft_kbd_resolve_key("up", false, &act) && act.is_vk && act.vk == 0x26);
    assert(machbox_soft_kbd_resolve_key("right", false, &act) && act.is_vk && act.vk == 0x27);
    assert(machbox_soft_kbd_resolve_key("down", false, &act) && act.is_vk && act.vk == 0x28);
    assert(!machbox_soft_kbd_resolve_key("nonexistent_key", false, &act));

    // 2. 250ms fallback state machine tests
    MachBoxKbdFallbackState st;
    machbox_kbd_fallback_init(&st, 250);
    // becomeFirstResponder == false -> immediate fallback
    assert(machbox_kbd_fallback_begin_request(&st, 1000, false, false) == true);
    // hw keyboard attached -> immediate fallback
    assert(machbox_kbd_fallback_begin_request(&st, 2000, true, true) == true);
    // system keyboard shows at 120ms -> cancels fallback
    assert(machbox_kbd_fallback_begin_request(&st, 3000, true, false) == false);
    assert(machbox_kbd_fallback_poll_timeout(&st, 3100) == false);
    machbox_kbd_fallback_on_system_shown(&st);
    assert(machbox_kbd_fallback_poll_timeout(&st, 3300) == false);
    // system keyboard never shows -> triggers once at >= 250ms
    assert(machbox_kbd_fallback_begin_request(&st, 4000, true, false) == false);
    assert(machbox_kbd_fallback_poll_timeout(&st, 4249) == false);
    assert(machbox_kbd_fallback_poll_timeout(&st, 4250) == true);
    assert(machbox_kbd_fallback_poll_timeout(&st, 4500) == false);

    // 3. Diagnostic ring 150-slot wrap-around & filtering tests
    machbox_diag_reset_for_test();
    machbox_diag_set_log_path(log_path);
    for (int i = 1; i <= 220; i++) {
        MachBoxDiagLevel lvl = (i % 50 == 0) ? MB_DIAG_WARN : MB_DIAG_INFO;
        machbox_diag_log(lvl, "KBD", "event_%d", i);
    }
    assert(machbox_diag_total_count() == 220);

    MachBoxDiagEntry out[MACHBOX_DIAG_RING_CAP];
    size_t n = machbox_diag_copy_recent(out, MACHBOX_DIAG_RING_CAP);
    assert(n == MACHBOX_DIAG_RING_CAP);
    assert(out[0].seq == 71);
    assert(strcmp(out[0].message, "event_71") == 0);
    assert(out[n - 1].seq == 220);
    assert(strcmp(out[n - 1].message, "event_220") == 0);

    char formatted[2048];
    size_t warn_lines = machbox_diag_format_recent(formatted, sizeof(formatted), true, 10);
    assert(warn_lines == 3); // 100, 150, 200 in [71..220]
    assert(strstr(formatted, "event_100") != NULL);
    assert(strstr(formatted, "event_200") != NULL);
    assert(strstr(formatted, "event_220") == NULL);

    printf("C_KEYBOARD_AND_DOCTOR_TESTS_OK\n");
    return 0;
}
"""
        with tempfile.TemporaryDirectory() as tmp:
            harness_c = os.path.join(tmp, "test_kbd_diag.c")
            bin_path = os.path.join(tmp, "test_kbd_diag")
            log_path = os.path.join(tmp, "ring.log")
            with open(harness_c, "w", encoding="utf-8") as f:
                f.write(c_harness)
            compile_cmd = [
                "clang", "-Wall", "-Werror", "-O2",
                f"-I{CONTAINER_DIR}",
                harness_c,
                os.path.join(CONTAINER_DIR, "builtin_soft_kbd_core.c"),
                os.path.join(CONTAINER_DIR, "diag_ring.c"),
                "-pthread",
                "-o", bin_path,
            ]
            subprocess.run(compile_cmd, check=True)
            res = subprocess.run([bin_path, log_path], capture_output=True, text=True, check=True)
            self.assertIn("C_KEYBOARD_AND_DOCTOR_TESTS_OK", res.stdout)
            self.assertTrue(os.path.isfile(log_path))
            with open(log_path, "r", encoding="utf-8") as lf:
                log_lines = lf.read().splitlines()
            self.assertEqual(len(log_lines), 220)
            self.assertIn("event_220", log_lines[-1])

    def test_keyboard_and_doctor_static_contracts(self):
        with open(os.path.join(CONTAINER_DIR, "main.m"), "r", encoding="utf-8") as f:
            main_src = f.read()
        with open(os.path.join(CONTAINER_DIR, "unified_hud.m"), "r", encoding="utf-8") as f:
            hud_src = f.read()
        with open(os.path.join(CONTAINER_DIR, "madeira_full_plugin.mm"), "r", encoding="utf-8") as f:
            plug_src = f.read()
        with open(os.path.join(CONTAINER_DIR, "runtime_doctor.m"), "r", encoding="utf-8") as f:
            doc_src = f.read()

        # Regression guard: kf.userInteractionEnabled = NO broke UIKit becomeFirstResponder
        self.assertNotIn("kf.userInteractionEnabled = NO", main_src)
        self.assertIn("kf.userInteractionEnabled = YES;", main_src)
        self.assertIn("UIKeyboardWillChangeFrameNotification", main_src)
        self.assertIn("MCBuiltinKeyboardSetVisibleNotification", main_src)
        self.assertIn("MCRuntimeDoctorViewController", main_src)

        self.assertIn("cancelsTouchesInView = NO;", hud_src)
        self.assertIn("builtinKeyboardView", hud_src)
        self.assertIn("onTapRuntimeDoctor", hud_src)

        self.assertIn("get_window_input_context", plug_src)
        self.assertIn("NtUserQueryInputContext", plug_src)
        self.assertIn("win32_ime", plug_src)

        for check_id in (
            '"memory"',
            '"jit"',
            '"keyboard"',
            '"display_touch"',
            '"engines"',
            '"audio_input"',
            '"storage"',
            '"recent_errors"',
        ):
            self.assertIn(check_id, doc_src)
        self.assertIn("machbox_doctor_report.json", doc_src)

    def test_machbox_doctor_cli_exits_cleanly(self):
        p = subprocess.run(
            [sys.executable, os.path.join(REPO_ROOT, "tools", "machbox_doctor.py"), "--json"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(p.returncode, 0, msg=f"machbox_doctor.py failed:\n{p.stdout}\n{p.stderr}")
        rep = json.loads(p.stdout)
        self.assertEqual(rep["summary"]["fail"], 0)
        self.assertGreaterEqual(rep["summary"]["ok"], 4)


if __name__ == "__main__":
    unittest.main()

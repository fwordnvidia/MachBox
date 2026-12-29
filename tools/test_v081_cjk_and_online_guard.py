#!/usr/bin/env python3
"""v0.8.1 tests: CJK font registry patcher, generic Steamworks callback queue, MBTI/MBTO, Unicode bridge."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONTAINER = ROOT / "container"


class TestV081CjkAndOnlineGuard(unittest.TestCase):
    def test_font_reg_patcher_idempotent_and_preserves_denuvo_fingerprint(self) -> None:
        sample_reg = (
            "[Software\\\\Microsoft\\\\Cryptography] 1776969663\n"
            '"MachineGuid"="2de3d850-4f7b-4098-92b5-ffbd212a9815"\n'
            "\n"
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion] 1776969663\n"
            '"CurrentBuildNumber"="19045"\n'
            '"ProductId"="12345-oem-0000001-54321"\n'
            "\n"
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\FontLink\\\\SystemLink] 1798164131\n"
            '"Tahoma"=str(7):"SIMSUN.TTC,SimSun\\0MSGOTHIC.TTC,MS UI Gothic\\0"\n'
            '"Microsoft Sans Serif"=str(7):"SIMSUN.TTC,SimSun\\0"\n'
            "\n"
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\FontSubstitutes] 1798164131\n"
            '"Arial"="Tahoma"\n'
            '"MS Shell Dlg"="SimSun"\n'
            '"MS Shell Dlg 2"="Tahoma"\n'
            '"Segoe UI"="Tahoma"\n'
            "\n"
            "[System\\\\CurrentControlSet\\\\Control\\\\ComputerName\\\\ComputerName]\n"
            '"ComputerName"="MACHBOX-PC"\n'
        )
        c_src = r"""
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "madeira_font_reg.h"

int main(int argc, char **argv) {
    assert(argc == 2);
    FILE *f = fopen(argv[1], "rb");
    assert(f);
    fseek(f, 0, SEEK_END);
    long sz = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *in = (char *)malloc((size_t)sz + 1);
    assert(fread(in, 1, (size_t)sz, f) == (size_t)sz);
    in[sz] = 0;
    fclose(f);

    bool ch1 = false;
    char *p1 = mb_reg_patch_cjk_fonts(in, "PingFang.ttc", "PingFang SC", &ch1);
    assert(p1 && ch1);

    /* Denuvo fingerprints preserved verbatim */
    assert(strstr(p1, "\"MachineGuid\"=\"2de3d850-4f7b-4098-92b5-ffbd212a9815\"") != NULL);
    assert(strstr(p1, "\"ProductId\"=\"12345-oem-0000001-54321\"") != NULL);
    assert(strstr(p1, "\"CurrentBuildNumber\"=\"19045\"") != NULL);
    assert(strstr(p1, "\"ComputerName\"=\"MACHBOX-PC\"") != NULL);

    /* FontSubstitutes & SystemLink populated */
    assert(strstr(p1, "\"MS Shell Dlg\"=\"PingFang SC\"") != NULL);
    assert(strstr(p1, "\"MS Shell Dlg 2\"=\"PingFang SC\"") != NULL);
    assert(strstr(p1, "\"Microsoft YaHei\"=\"PingFang SC\"") != NULL);
    assert(strstr(p1, "\"Microsoft YaHei UI\"=\"PingFang SC\"") != NULL);
    assert(strstr(p1, "\"SimSun\"=\"PingFang SC\"") != NULL);
    assert(strstr(p1, "\"MS UI Gothic\"=\"PingFang SC\"") != NULL);
    assert(strstr(p1, "\"Meiryo\"=\"PingFang SC\"") != NULL);
    assert(strstr(p1, "\"Tahoma\"=str(7):\"PingFang.ttc,PingFang SC\\0SIMSUN.TTC,SimSun\\0") != NULL);
    assert(strstr(p1, "\"Segoe UI\"=str(7):\"PingFang.ttc,PingFang SC\\0\"") != NULL);
    assert(strstr(p1, "\"Arial\"=\"Tahoma\"") != NULL);

    /* Second pass MUST be strictly idempotent (changed == false) */
    bool ch2 = true;
    char *p2 = mb_reg_patch_cjk_fonts(p1, "PingFang.ttc", "PingFang SC", &ch2);
    assert(p2 && !ch2);
    assert(strcmp(p1, p2) == 0);

    /* Migration from hvgl-only PingFangUI.ttc/PingFang SC to glyf/CFF Heiti SC */
    const char *stale_pf_reg =
        "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\FontLink\\\\SystemLink] 1798164131\n"
        "\"Tahoma\"=str(7):\"PingFangUI.ttc,PingFang SC\\0SIMSUN.TTC,SimSun\\0\"\n"
        "\"Segoe UI\"=str(7):\"PingFangUI.ttc,PingFang SC\\0\"\n"
        "\"Microsoft Sans Serif\"=str(7):\"PingFangUI.ttc,PingFang SC\\0\"\n"
        "\n"
        "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\FontSubstitutes] 1798164131\n"
        "\"MS Shell Dlg\"=\"PingFang SC\"\n"
        "\"Microsoft YaHei\"=\"PingFang SC\"\n";
    bool ch3 = false;
    char *p3 = mb_reg_patch_cjk_fonts(stale_pf_reg, "STHeiti_Light.ttc", "Heiti SC", &ch3);
    assert(p3 && ch3);
    assert(strstr(p3, "PingFangUI.ttc,PingFang SC") == NULL);
    assert(strstr(p3, "\"Tahoma\"=str(7):\"STHeiti_Light.ttc,Heiti SC\\0SIMSUN.TTC,SimSun\\0\"") != NULL);
    assert(strstr(p3, "\"MS Shell Dlg\"=\"Heiti SC\"") != NULL);
    assert(strstr(p3, "\"Microsoft YaHei\"=\"Heiti SC\"") != NULL);
    bool ch4 = true;
    char *p4 = mb_reg_patch_cjk_fonts(p3, "STHeiti_Light.ttc", "Heiti SC", &ch4);
    assert(p4 && !ch4 && strcmp(p3, p4) == 0);
    free(p3);
    free(p4);

    free(in);
    free(p1);
    free(p2);
    puts("FONT_REG_IDEMPOTENT_OK");
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="v081_fontreg_") as td:
            reg_path = Path(td) / "system.reg"
            reg_path.write_text(sample_reg, encoding="utf-8")
            src_path = Path(td) / "test_font_reg.c"
            src_path.write_text(c_src, encoding="utf-8")
            bin_path = Path(td) / "test_font_reg"
            subprocess.run(
                ["clang", "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-I", str(CONTAINER), str(src_path), "-o", str(bin_path)],
                check=True,
                capture_output=True,
                text=True,
            )
            res = subprocess.run([str(bin_path), str(reg_path)], check=True, capture_output=True, text=True)
            self.assertIn("FONT_REG_IDEMPOTENT_OK", res.stdout)

    def test_steam_bridge_generic_queue_and_gamepad_text_contracts(self) -> None:
        c_src = (ROOT / "tools" / "steam_bridge" / "steamclient64.c").read_text(encoding="utf-8")
        for sym in (
            "MB_CB_QUEUE_CAP 64",
            "g_cb_cs",
            "mb_complete_apicall",
            "mb_enqueue_callback",
            "EncryptedAppTicketResponse_t",
            "GetAuthSessionTicketResponse_t",
            "GetTicketForWebApiResponse_t",
            "HTTPRequestCompleted_t",
            "LeaderboardFindResult_t",
            "LeaderboardScoresDownloaded_t",
            "LeaderboardScoreUploaded_t",
            "GamepadTextInputDismissed_t",
            "mb_utils_ShowGamepadTextInput",
            "mb_utils_GetEnteredGamepadTextLength",
            "mb_utils_GetEnteredGamepadTextInput",
            "mb_utils_ShowFloatingGamepadTextInput",
            "machbox_steam_trace.flag",
            "0x4954424Du",
            "0x4F54424Du",
        ):
            self.assertIn(sym, c_src, f"missing {sym} in steamclient64.c")

    def test_madeira_cjk_patch_reverse_check_and_bridge_exports(self) -> None:
        patch_path = ROOT / "patches" / "madeira_cjk_diag_and_unicode_input.patch"
        self.assertTrue(patch_path.is_file())
        work_dir = ROOT / "build" / "madeira-work"
        if work_dir.is_dir():
            chk = subprocess.run(
                ["patch", "--dry-run", "--batch", "-R", "-p1", "-d", str(work_dir), "-i", str(patch_path)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(chk.returncode, 0, chk.stderr)

        hdr = (CONTAINER / "include" / "madeira_bridge.h").read_text(encoding="utf-8")
        self.assertIn("machbox_madeira_inject_unicode_text", hdr)
        stub = (CONTAINER / "madeira_stub_plugin.c").read_text(encoding="utf-8")
        self.assertIn("machbox_madeira_inject_unicode_text", stub)
        kbd = (CONTAINER / "builtin_soft_kbd.m").read_text(encoding="utf-8")
        self.assertIn("MCGameKeyboardCJKPromptNotification", kbd)
        self.assertIn("中文输入", kbd)
        main_m = (CONTAINER / "main.m").read_text(encoding="utf-8")
        self.assertIn("self.markedTextRange != nil", main_m)
        self.assertIn("injectUnicodeTextIntoMadeira", main_m)
        self.assertIn("[DLOPEN-BOOT] fallback loaded", main_m)

    def test_prebuilt_dylib_exports_unicode_inject(self) -> None:
        dylib = ROOT / "build" / "madeira-prebuilt" / "libMadeiraEngine.dylib"
        if not dylib.is_file():
            self.skipTest("build/madeira-prebuilt/libMadeiraEngine.dylib not built")
        out = subprocess.check_output(["xcrun", "dyld_info", "-exports", str(dylib)], text=True)
        self.assertIn("_machbox_madeira_inject_unicode_text", out)


if __name__ == "__main__":
    unittest.main()

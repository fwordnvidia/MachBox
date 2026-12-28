#!/usr/bin/env python3
"""Unit test for the idempotent MMDevices audio-name cleaner in container/madeira_full_plugin.mm."""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
PLUGIN_MM = os.path.join(ROOT, "container", "madeira_full_plugin.mm")

HARNESS_C = r"""
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

__CLEANER_CODE__

int main(int argc, char **argv) {
    if (argc != 3) {
        fprintf(stderr, "usage: %s <in> <out>\n", argv[0]);
        return 2;
    }
    FILE *fp = fopen(argv[1], "rb");
    if (!fp) {
        perror("fopen in");
        return 2;
    }
    fseek(fp, 0, SEEK_END);
    long sz = ftell(fp);
    fseek(fp, 0, SEEK_SET);
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) return 2;
    size_t nread = fread(buf, 1, (size_t)sz, fp);
    fclose(fp);
    buf[nread] = '\0';

    size_t out_len = 0;
    bool changed = false;
    unsigned fixed = 0;
    char *cleaned = mc_reg_clean_audio_names(buf, nread, &out_len, &changed, &fixed);
    printf("changed=%d fixed=%u in_len=%zu out_len=%zu\n",
           changed ? 1 : 0, fixed, nread, changed ? out_len : nread);
    if (changed && cleaned) {
        FILE *ofp = fopen(argv[2], "wb");
        if (!ofp) {
            perror("fopen out");
            free(cleaned);
            free(buf);
            return 2;
        }
        fwrite(cleaned, 1, out_len, ofp);
        fclose(ofp);
    }
    free(cleaned);
    free(buf);
    return 0;
}
"""


def _nest(kind: str, inner: str, depth: int) -> str:
    s = inner
    for _ in range(depth):
        s = f"{kind} ({s})"
    return s


def _build_harness(tmpdir: str) -> str:
    with open(PLUGIN_MM, "r", encoding="utf-8") as f:
        src = f.read()
    m = re.search(
        r"/\* BEGIN_MC_REG_CLEAN_AUDIO_NAMES \*/(.*?)/\* END_MC_REG_CLEAN_AUDIO_NAMES \*/",
        src,
        re.S,
    )
    if not m:
        raise AssertionError("Could not find BEGIN/END_MC_REG_CLEAN_AUDIO_NAMES markers")
    c_path = os.path.join(tmpdir, "clean_harness.c")
    bin_path = os.path.join(tmpdir, "clean_harness")
    with open(c_path, "w", encoding="utf-8") as f:
        f.write(HARNESS_C.replace("__CLEANER_CODE__", m.group(1)))
    r = subprocess.run(
        ["clang", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", c_path, "-o", bin_path],
        capture_output=True,
        text=True,
    )
    if r.returncode != 0:
        raise AssertionError(f"clang failed:\n{r.stderr}")
    return bin_path


class TestMmdevapiRegClean(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls._tmp = tempfile.TemporaryDirectory(prefix="mb_audio_reg_clean_")
        cls.bin_path = _build_harness(cls._tmp.name)

    @classmethod
    def tearDownClass(cls) -> None:
        cls._tmp.cleanup()

    def _run_once(self, data: bytes) -> tuple[bytes, dict[str, int]]:
        in_p = os.path.join(self._tmp.name, "in.reg")
        out_p = os.path.join(self._tmp.name, "out.reg")
        if os.path.exists(out_p):
            os.remove(out_p)
        with open(in_p, "wb") as f:
            f.write(data)
        r = subprocess.run([self.bin_path, in_p, out_p], capture_output=True, text=True, check=True)
        kv = dict(tok.split("=") for tok in r.stdout.strip().split())
        stats = {k: int(v) for k, v in kv.items()}
        if stats["changed"]:
            with open(out_p, "rb") as f:
                return f.read(), stats
        return data, stats

    def test_legacy_nested_converges_in_one_run_and_is_idempotent(self) -> None:
        nested_iface_25 = _nest("Speakers", "iOS Null", 25)
        nested_dev_26 = _nest("Speakers", "iOS Null", 26)
        nested_iface_66 = _nest("Speakers", "iOS Null", 66)
        nested_dev_67 = _nest("Speakers", "iOS Null", 67)
        nested_mic_iface = _nest("Microphone", "iOS Null", 5)
        nested_mic_dev = _nest("Microphone", "iOS Null", 6)

        protected_header = (
            "WINE REGISTRY Version 2\n"
            ";; All keys relative to \\\\Machine\n\n"
            "[Software\\\\Microsoft\\\\Cryptography]\n"
            "\"MachineGuid\"=\"12345678-aaaa-bbbb-cccc-0123456789ab\"\n\n"
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion]\n"
            "\"ProductId\"=\"00330-80000-00000-AA123\"\n"
            "\"CurrentBuildNumber\"=\"19045\"\n\n"
            "[System\\\\CurrentControlSet\\\\Control\\\\ComputerName\\\\ComputerName]\n"
            "\"ComputerName\"=\"MACHBOX-PC\"\n\n"
        )
        legacy = (
            protected_header
            + "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\MMDevices\\\\Audio\\\\Render\\\\{060C643C-D4EF-4BB4-A62D-C5962B467CAE}\\\\Properties] 1798381927\n"
            + "\"{026E516E-B814-414B-83CD-856D6FEF4822},2\"=\"iOS Null\"\n"
            + "\"{A45C254E-DF1C-4EFD-8020-67D146A850E0},14\"=\"Speakers (iOS Null)\"\n"
            + "\"{A45C254E-DF1C-4EFD-8020-67D146A850E0},2\"=\"Speakers\"\n\n"
            + "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\MMDevices\\\\Audio\\\\Render\\\\{ACE14A78-C701-48DA-A9BA-A110320854F1}\\\\Properties] 1798381927\r\n"
            + f"\"{{026E516E-B814-414B-83CD-856D6FEF4822}},2\"=\"{nested_iface_25}\"\r\n"
            + f"\"{{A45C254E-DF1C-4EFD-8020-67D146A850E0}},14\"=\"{nested_dev_26}\"\r\n\n"
            + "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\MMDevices\\\\Audio\\\\Render\\\\{AE98A8BD-4C06-4545-8E28-A59E45720E90}\\\\Properties] 1798381927\n"
            + f"\"{{026E516E-B814-414B-83CD-856D6FEF4822}},2\"=\"{nested_iface_66}\"\n"
            + f"\"{{A45C254E-DF1C-4EFD-8020-67D146A850E0}},14\"=\"{nested_dev_67}\"\n\n"
            + "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\MMDevices\\\\Audio\\\\Capture\\\\{11111111-2222-3333-4444-555555555555}\\\\Properties] 1798381927\n"
            + f"\"{{026E516E-B814-414B-83CD-856D6FEF4822}},2\"=\"{nested_mic_iface}\"\n"
            + f"\"{{A45C254E-DF1C-4EFD-8020-67D146A850E0}},14\"=\"{nested_mic_dev}\"\n\n"
            + "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\MMDevices\\\\Audio\\\\Render\\\\{99999999-2222-3333-4444-555555555555}\\\\Properties] 1798381927\n"
            + "\"{026E516E-B814-414B-83CD-856D6FEF4822},2\"=\"Speakers (Realtek (R))\"\n"
            + "\"{A45C254E-DF1C-4EFD-8020-67D146A850E0},14\"=\"Speakers (Speakers (Realtek))\"\n\n"
            + "[Software\\\\FakeOtherSection]\n"
            + f"\"{{A45C254E-DF1C-4EFD-8020-67D146A850E0}},14\"=\"{nested_dev_26}\"\n"
        ).encode("utf-8")

        cur = legacy
        for run_idx in range(1, 6):
            nxt, stats = self._run_once(cur)
            if run_idx == 1:
                self.assertEqual(stats["changed"], 1)
                self.assertEqual(stats["fixed"], 6)
                text = nxt.decode("utf-8")
                self.assertTrue(text.startswith(protected_header))
                # CRLF line endings preserved on modified lines!
                self.assertIn('"{026E516E-B814-414B-83CD-856D6FEF4822},2"="iOS Null"\r\n', text)
                self.assertIn('"{A45C254E-DF1C-4EFD-8020-67D146A850E0},14"="Speakers (iOS Null)"\r\n', text)
                # Microphone unwrapped properly
                self.assertIn('"{026E516E-B814-414B-83CD-856D6FEF4822},2"="iOS Null"\n', text)
                self.assertIn('"{A45C254E-DF1C-4EFD-8020-67D146A850E0},14"="Microphone (iOS Null)"\n', text)
                # Non-iOS-Null and non-MMDevices sections untouched byte-for-byte
                self.assertIn('"Speakers (Realtek (R))"', text)
                self.assertIn('"Speakers (Speakers (Realtek))"', text)
                self.assertIn(f"[Software\\\\FakeOtherSection]\n\"{{A45C254E-DF1C-4EFD-8020-67D146A850E0}},14\"=\"{nested_dev_26}\"", text)
                cur = nxt
            else:
                self.assertEqual(stats["changed"], 0, f"run {run_idx} unexpectedly modified system.reg")
                self.assertEqual(stats["fixed"], 0)
                self.assertEqual(len(nxt) - len(cur), 0)
                self.assertEqual(nxt, cur)

    def test_clean_system_reg_zero_diff_across_five_runs(self) -> None:
        clean = (
            "WINE REGISTRY Version 2\n\n"
            "[Software\\\\Microsoft\\\\Cryptography]\n"
            "\"MachineGuid\"=\"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\"\n\n"
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion]\n"
            "\"ProductId\"=\"00330-80000-00000-AA999\"\n"
            "\"CurrentBuildNumber\"=\"19045\"\n\n"
            "[Software\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\MMDevices\\\\Audio\\\\Render\\\\{060C643C-D4EF-4BB4-A62D-C5962B467CAE}\\\\Properties] 1798381927\n"
            "\"{026E516E-B814-414B-83CD-856D6FEF4822},2\"=\"iOS Null\"\n"
            "\"{A45C254E-DF1C-4EFD-8020-67D146A850E0},14\"=\"Speakers (iOS Null)\"\n"
        ).encode("utf-8")
        cur = clean
        for run_idx in range(1, 6):
            nxt, stats = self._run_once(cur)
            self.assertEqual(stats["changed"], 0, f"clean run {run_idx} should be unchanged")
            self.assertEqual(stats["fixed"], 0)
            self.assertEqual(len(nxt) - len(cur), 0)
            self.assertEqual(nxt, cur)

    def test_real_p5r_baseline_if_present(self) -> None:
        sample = "/tmp/ov081_asset_baseline/iphone/p5r_system.reg"
        if not os.path.isfile(sample):
            self.skipTest("no real device baseline sample present")
        with open(sample, "rb") as f:
            raw = f.read()
        run1, s1 = self._run_once(raw)
        self.assertEqual(s1["changed"], 1)
        self.assertGreaterEqual(s1["fixed"], 4)
        self.assertNotIn(b"Speakers (Speakers (", run1)
        for key in (b'"MachineGuid"=', b'"ProductId"=', b'"CurrentBuildNumber"=', b'"ComputerName"='):
            orig_lines = [ln for ln in raw.splitlines(True) if key in ln]
            new_lines = [ln for ln in run1.splitlines(True) if key in ln]
            self.assertEqual(orig_lines, new_lines, f"protected key {key!r} changed!")
        for run_idx in range(2, 6):
            nxt, stats = self._run_once(run1)
            self.assertEqual(stats["changed"], 0, f"real sample run {run_idx} should be idempotent")
            self.assertEqual(len(nxt) - len(run1), 0)
            self.assertEqual(nxt, run1)


if __name__ == "__main__":
    unittest.main(verbosity=2)

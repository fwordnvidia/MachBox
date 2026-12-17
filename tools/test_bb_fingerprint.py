"""Host unit & ASan/UBSan tests for four-layer Bloodborne fingerprint recognizer (container/bb_fingerprint.c)."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import shutil
import struct
import subprocess
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CONTAINER = os.path.join(ROOT, "container")
REAL_EBOOT = "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/_verify_ios/input/CUSA03173/eboot.bin"
EXPECTED_109_SHA256 = "071df19c8880086d97182dbc057bc8cb37badaca57d9112683836b24a0444c0a"

HARNESS_C = r'''
#include <stdio.h>
#include <string.h>
#include "bb_fingerprint.h"

int main(int argc, char *argv[]) {
    if (argc < 2) return 2;
    if (strcmp(argv[1], "--resolve-user") == 0) {
        if (argc < 4) return 2;
        char out_dir[1024] = "";
        int rc = bb_fingerprint_resolve_user_dir(argv[2], argv[3], out_dir, sizeof(out_dir));
        printf("rc=%d\nout_dir=%s\n", rc, out_dir);
        return 0;
    }
    BBFingerprintResult r;
    int ok = bb_fingerprint_scan_dir(argv[1], &r);
    printf("matched=%d\nlayer=%d\nshell=%d\nhas_save=%d\ncompat=%d\ncache_hit=%d\n"
           "title_id=%s\ntitle=%s\napp_ver=%s\napp0=%s\nuser_dir=%s\nsha=%s\nreason=%s\n",
           ok, (int)r.match_layer, r.stripped_pc_launcher_shell, r.has_savedata,
           (int)r.eboot_compat, r.cache_hit, r.title_id, r.title, r.app_ver,
           r.app0_dir, r.detected_user_dir, r.image_sha256, r.compat_reason);
    return 0;
}
'''


def build_psf(entries: dict[str, str]) -> bytes:
    """Build a valid Sony \\0PSF param.sfo binary."""
    keys = sorted(entries.keys())
    key_blob = bytearray()
    data_blob = bytearray()
    table = bytearray()
    for k in keys:
        k_off = len(key_blob)
        key_blob += k.encode("utf-8") + b"\x00"
        val_bytes = entries[k].encode("utf-8") + b"\x00"
        d_off = len(data_blob)
        data_blob += val_bytes
        while len(data_blob) % 4 != 0:
            data_blob += b"\x00"
        table += struct.pack("<HHIII", k_off, 0x0204, len(val_bytes), len(val_bytes), d_off)
    header_size = 20 + len(table)
    key_table_offset = header_size
    pad = (4 - ((key_table_offset + len(key_blob)) % 4)) % 4
    data_table_offset = key_table_offset + len(key_blob) + pad
    header = struct.pack("<IIII I", 0x46535000, 0x00000101, key_table_offset, data_table_offset, len(keys))
    return header + table + key_blob + (b"\x00" * pad) + data_blob


def build_minimal_x86_64_elf(payload: bytes = b"", wrap_fsel: bool = False) -> bytes:
    """Build a minimal valid little-endian x86_64 ELF or plaintext PS4 FSELF."""
    ehdr_size = 64
    phdr_size = 56
    code_off = ehdr_size + phdr_size
    code = payload + b"\xc3"
    vaddr = 0x400000
    ehdr = bytearray(ehdr_size)
    ehdr[0:7] = b"\x7fELF\x02\x01\x01"
    struct.pack_into("<HHIQQQIHHHHHH", ehdr, 16, 2, 62, 1, vaddr + code_off, ehdr_size, 0, 0, ehdr_size, phdr_size, 1, 0, 0, 0)
    # PT_LOAD = 1
    phdr = struct.pack("<IIQQQQQQ", 1, 5, 0, vaddr, vaddr, code_off + len(code), code_off + len(code), 0x1000)
    elf = bytes(ehdr) + phdr + code
    if not wrap_fsel:
        return elf
    seg_off = 32 + 32
    elf_off = seg_off
    flags = 0x800 | (0 << 20)
    self_hdr = bytearray(32)
    self_hdr[0:4] = b"\x4f\x15\x3d\x1d"
    struct.pack_into("<H", self_hdr, 24, 1)
    # SELF segment points into appended ELF
    data_off = elf_off + len(elf)
    self_seg = struct.pack("<QQQQ", flags, data_off, len(elf), len(elf))
    return bytes(self_hdr) + self_seg + elf + elf


def parse_kv(stdout: str) -> dict[str, str]:
    res = {}
    for line in stdout.strip().splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            res[k] = v
    return res


class TestBBFingerprint(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp(prefix="bb_fp_test_")
        harness_c = os.path.join(cls.tmp, "harness.c")
        with open(harness_c, "w", encoding="utf-8") as f:
            f.write(HARNESS_C)
        cls.bin = os.path.join(cls.tmp, "fp_test")
        subprocess.run(
            [
                "clang", "-O1", "-g", "-Wall", "-Wextra", "-Werror",
                "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                f"-I{CONTAINER}",
                harness_c,
                os.path.join(CONTAINER, "bb_fingerprint.c"),
                "-o", cls.bin,
            ],
            check=True,
        )

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def run_scan(self, path: str) -> dict[str, str]:
        p = subprocess.run([self.bin, path], capture_output=True, text=True, check=True)
        return parse_kv(p.stdout)

    def test_1_multiregion_param_sfo(self):
        for tid in ("CUSA00900", "CUSA00207", "CUSA03023", "CUSA03173"):
            d = tempfile.mkdtemp(dir=self.tmp)
            os.makedirs(os.path.join(d, "sce_sys"))
            with open(os.path.join(d, "sce_sys", "param.sfo"), "wb") as f:
                f.write(build_psf({"TITLE_ID": tid, "TITLE": "Bloodborne", "APP_VER": "01.09"}))
            with open(os.path.join(d, "eboot.bin"), "wb") as f:
                f.write(build_minimal_x86_64_elf(b"SPRJ0005"))
            r = self.run_scan(d)
            self.assertEqual(r["matched"], "1", tid)
            self.assertEqual(r["layer"], "1", tid)
            self.assertEqual(r["title_id"], tid)
            self.assertEqual(r["app_ver"], "01.09")
            self.assertEqual(r["compat"], "2")  # synthetic eboot is not v1.09 image

    def test_2_missing_param_sfo_fsel_sprj_fallback(self):
        d = tempfile.mkdtemp(dir=self.tmp)
        os.makedirs(os.path.join(d, "dvdroot_ps4"))
        with open(os.path.join(d, "eboot.bin"), "wb") as f:
            f.write(build_minimal_x86_64_elf(b"xxxxSPRJ0005yyyy", wrap_fsel=True))
        r = self.run_scan(d)
        self.assertEqual(r["matched"], "1")
        self.assertEqual(r["layer"], "2")
        self.assertEqual(r["compat"], "2")

    def test_3_strip_pc_launcher_shell_and_preserve_savedata(self):
        d = tempfile.mkdtemp(dir=self.tmp)
        open(os.path.join(d, "bb-start.exe"), "wb").close()
        open(os.path.join(d, "LanternEngine.exe"), "wb").close()
        app0 = os.path.join(d, "games", "CUSA03173")
        os.makedirs(os.path.join(app0, "dvdroot_ps4"))
        os.makedirs(os.path.join(d, "user", "savedata", "1", "CUSA03173", "SPRJ0005"))
        with open(os.path.join(app0, "eboot.bin"), "wb") as f:
            f.write(build_minimal_x86_64_elf(b"SPRJ0005"))
        r = self.run_scan(d)
        self.assertEqual(r["matched"], "1")
        self.assertEqual(r["shell"], "1")
        self.assertEqual(r["has_save"], "1")
        self.assertEqual(os.path.realpath(r["app0"]), os.path.realpath(app0))
        self.assertEqual(os.path.realpath(r["user_dir"]), os.path.realpath(os.path.join(d, "user")))

    def test_4_reject_other_ps4_games(self):
        # 4a: Dark Souls III with param.sfo
        d1 = tempfile.mkdtemp(dir=self.tmp)
        os.makedirs(os.path.join(d1, "sce_sys"))
        os.makedirs(os.path.join(d1, "dvdroot_ps4"))
        with open(os.path.join(d1, "sce_sys", "param.sfo"), "wb") as f:
            f.write(build_psf({"TITLE_ID": "CUSA03388", "TITLE": "Dark Souls III"}))
        with open(os.path.join(d1, "eboot.bin"), "wb") as f:
            f.write(build_minimal_x86_64_elf(b"FDP"))
        self.assertEqual(self.run_scan(d1)["matched"], "0")

        # 4b: Missing param.sfo and no SPRJ0005
        d2 = tempfile.mkdtemp(dir=self.tmp)
        os.makedirs(os.path.join(d2, "dvdroot_ps4"))
        with open(os.path.join(d2, "eboot.bin"), "wb") as f:
            f.write(build_minimal_x86_64_elf(b"NOT_BLOODBORNE"))
        self.assertEqual(self.run_scan(d2)["matched"], "0")

    def test_5_tampered_and_encrypted_eboot_and_real_109_cache(self):
        # Encrypted SELF (flags & 2) -> BB_EBOOT_ENCRYPTED_OR_INVALID (3)
        d_enc = tempfile.mkdtemp(dir=self.tmp)
        os.makedirs(os.path.join(d_enc, "sce_sys"))
        with open(os.path.join(d_enc, "sce_sys", "param.sfo"), "wb") as f:
            f.write(build_psf({"TITLE_ID": "CUSA03173", "TITLE": "Bloodborne"}))
        hdr = bytearray(64)
        hdr[0:4] = b"\x4f\x15\x3d\x1d"
        struct.pack_into("<H", hdr, 24, 1)
        struct.pack_into("<QQQQ", hdr, 32, 0x802, 0, 0, 0)
        with open(os.path.join(d_enc, "eboot.bin"), "wb") as f:
            f.write(hdr + b"\x00" * 128)
        r_enc = self.run_scan(d_enc)
        self.assertEqual(r_enc["matched"], "1")
        self.assertEqual(r_enc["compat"], "3")

        # Real 1.09 eboot.bin (symlinked into temp dir, keeps original dir clean)
        if os.path.exists(REAL_EBOOT):
            d_real = tempfile.mkdtemp(dir=self.tmp)
            os.makedirs(os.path.join(d_real, "dvdroot_ps4"))
            os.symlink(REAL_EBOOT, os.path.join(d_real, "eboot.bin"))
            r1 = self.run_scan(d_real)
            self.assertEqual(r1["matched"], "1")
            self.assertEqual(r1["layer"], "2")
            self.assertEqual(r1["compat"], "1")
            self.assertEqual(r1["cache_hit"], "0")
            self.assertEqual(r1["sha"], EXPECTED_109_SHA256)
            r2 = self.run_scan(d_real)
            self.assertEqual(r2["compat"], "1")
            self.assertEqual(r2["cache_hit"], "1")
            self.assertEqual(r2["sha"], EXPECTED_109_SHA256)

    def test_6_retail_self_zero_segs_and_u64_overflow(self):
        # 6a: Retail encrypted SELF with self_seg_count == 0 (no 0x800 plaintext segments)
        d_retail = tempfile.mkdtemp(dir=self.tmp)
        os.makedirs(os.path.join(d_retail, "sce_sys"))
        with open(os.path.join(d_retail, "sce_sys", "param.sfo"), "wb") as f:
            f.write(build_psf({"TITLE_ID": "CUSA03179", "TITLE": "Bloodborne"}))
        elf = build_minimal_x86_64_elf(b"SPRJ0005")
        self_hdr = bytearray(32)
        self_hdr[0:4] = b"\x4f\x15\x3d\x1d"
        struct.pack_into("<H", self_hdr, 24, 1)
        # Segment flags without 0x800 plaintext bit -> self_seg_count remains 0
        self_seg = struct.pack("<QQQQ", 0x0, 64, 0, 0)
        with open(os.path.join(d_retail, "eboot.bin"), "wb") as f:
            f.write(bytes(self_hdr) + self_seg + elf)
        r_retail = self.run_scan(d_retail)
        self.assertEqual(r_retail["matched"], "1")
        self.assertEqual(r_retail["title_id"], "CUSA03179")
        self.assertEqual(r_retail["compat"], "3")
        self.assertIn("no plaintext 0x800 segments", r_retail["reason"])

        # 6b: Malformed ELF phdr with vaddr + memsz unsigned 64-bit wraparound
        d_ov = tempfile.mkdtemp(dir=self.tmp)
        os.makedirs(os.path.join(d_ov, "sce_sys"))
        with open(os.path.join(d_ov, "sce_sys", "param.sfo"), "wb") as f:
            f.write(build_psf({"TITLE_ID": "CUSA03173", "TITLE": "Bloodborne"}))
        ehdr = bytearray(64)
        ehdr[0:7] = b"\x7fELF\x02\x01\x01"
        struct.pack_into("<HHIQQQIHHHHHH", ehdr, 16, 2, 62, 1, 0x400000, 64, 0, 0, 64, 56, 1, 0, 0, 0)
        phdr_ov = struct.pack("<IIQQQQQQ", 1, 5, 0, 0xFFFFFFFFFFFFF000, 0, 64, 0x2000, 0x1000)
        with open(os.path.join(d_ov, "eboot.bin"), "wb") as f:
            f.write(bytes(ehdr) + phdr_ov + b"\x00" * 128)
        r_ov = self.run_scan(d_ov)
        self.assertEqual(r_ov["matched"], "1")
        self.assertEqual(r_ov["compat"], "3")
        self.assertIn("overflow", r_ov["reason"])

    def test_7_resolve_user_dir_realpath_confinement(self):
        games_root = tempfile.mkdtemp(dir=self.tmp)
        escape_user = os.path.join(games_root, "user")
        os.makedirs(os.path.join(escape_user, "savedata"))

        game_dir = os.path.join(games_root, "BloodbornePack")
        nested_user = os.path.join(game_dir, "mods", "pack", "user")
        os.makedirs(os.path.join(nested_user, "savedata", "1", "CUSA03173", "SPRJ0005"))

        # Must reject '../user' hint outside game_dir and instead locate 2-level nested user/savedata inside game_dir
        p = subprocess.run(
            [self.bin, "--resolve-user", game_dir, os.path.join(game_dir, "..", "user")],
            capture_output=True, text=True, check=True,
        )
        kv = parse_kv(p.stdout)
        self.assertEqual(kv["rc"], "1")
        self.assertEqual(os.path.realpath(kv["out_dir"]), os.path.realpath(nested_user))

        # Clean game_dir with no savedata -> falls back to <realpath(game_dir)>/user with rc=0
        empty_game = os.path.join(games_root, "CleanGame")
        os.makedirs(empty_game)
        p2 = subprocess.run(
            [self.bin, "--resolve-user", empty_game, os.path.join(empty_game, "..", "user")],
            capture_output=True, text=True, check=True,
        )
        kv2 = parse_kv(p2.stdout)
        self.assertEqual(kv2["rc"], "0")
        self.assertEqual(os.path.realpath(kv2["out_dir"]), os.path.realpath(os.path.join(empty_game, "user")))


if __name__ == "__main__":
    unittest.main(verbosity=2)

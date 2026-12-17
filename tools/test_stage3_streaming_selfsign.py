import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import re
import shutil
import struct
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SELFSIGN_C = ROOT / "container" / "selfsign.c"
MC_SIGN_MAC_C = ROOT / "tools" / "mc_sign_mac.c"
LIBRECOMP_SRC = Path(
    "/Volumes/2tb（游戏）/kurosaki/Developer/_research/bloodborne-native/_verify_ios/out/librecomp.stripped.dylib"
)


class Stage3StreamingSelfSignTests(unittest.TestCase):
    def test_streaming_selfsign_source_eliminates_whole_file_slurp(self):
        src = SELFSIGN_C.read_text(encoding="utf-8")
        idx = src.index("int mc_resign_macho_file(")
        end_idx = src.index("static int resign_dir_walk(", idx)
        body = src[idx:end_idx]
        self.assertNotIn("slurp_file", body)
        self.assertIn("pread_full(", body)
        self.assertIn("MC_STREAM_BUF_SZ", body)
        self.assertIn("statvfs(", src)
        self.assertIn("mc_resign_bb_runners(", src)

    def test_streaming_resign_294mb_librecomp_copy_rss_under_16mib_and_codesign_valid(self):
        if not LIBRECOMP_SRC.is_file():
            self.skipTest(f"Missing frozen 294 MiB fixture: {LIBRECOMP_SRC}")

        tmp_copy = Path("/tmp/test_stage3_librecomp_copy.dylib")
        try:
            shutil.copy2(LIBRECOMP_SRC, tmp_copy)
            os.chmod(tmp_copy, 0o755)
            old_inode = tmp_copy.stat().st_ino

            with tempfile.TemporaryDirectory() as td:
                td_path = Path(td)
                key_pem = td_path / "key.pem"
                cert_pem = td_path / "cert.pem"
                p12_path = td_path / "stage3_test.p12"
                cli_bin = td_path / "mc_sign_mac"

                subprocess.run(
                    [
                        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-keyout", str(key_pem), "-out", str(cert_pem), "-days", "30",
                        "-subj", "/CN=MacContainer Stage3 Test/OU=STAGE3TEAM/O=Test",
                        "-addext", "keyUsage=digitalSignature",
                        "-addext", "extendedKeyUsage=codeSigning",
                    ],
                    check=True,
                    capture_output=True,
                )
                subprocess.run(
                    [
                        "openssl", "pkcs12", "-export",
                        "-inkey", str(key_pem), "-in", str(cert_pem),
                        "-out", str(p12_path), "-passout", "pass:secret123",
                    ],
                    check=True,
                    capture_output=True,
                )
                subprocess.run(
                    [
                        "clang", "-O2", "-arch", "arm64", "-Wall", "-Werror",
                        "-I", str(ROOT / "container"),
                        "-framework", "Security", "-framework", "CoreFoundation",
                        str(SELFSIGN_C), str(MC_SIGN_MAC_C), "-o", str(cli_bin),
                    ],
                    check=True,
                )

                t0 = time.monotonic()
                res = subprocess.run(
                    [
                        "/usr/bin/time", "-l",
                        str(cli_bin), "--p12", str(p12_path), "secret123",
                        str(tmp_copy), "STAGE3TEAM", "STAGE3TEAM.com.kurosaki.macprobe",
                    ],
                    check=True,
                    capture_output=True,
                    text=True,
                )
                elapsed_s = time.monotonic() - t0
                timing_text = res.stdout + "\n" + res.stderr
                rss_m = re.search(r"^\s*(\d+)\s+maximum resident set size", timing_text, re.M)
                foot_m = re.search(r"^\s*(\d+)\s+peak memory footprint", timing_text, re.M)
                self.assertIsNotNone(rss_m, f"Missing max RSS in /usr/bin/time -l output:\n{timing_text}")
                rss_bytes = int(rss_m.group(1))
                foot_bytes = int(foot_m.group(1)) if foot_m else 0
                new_inode = tmp_copy.stat().st_ino
                print(
                    f"[STAGE3_STREAM_SIGN] file_mb={tmp_copy.stat().st_size / (1024*1024):.1f} "
                    f"elapsed_s={elapsed_s:.3f} "
                    f"max_rss_mb={rss_bytes / (1024*1024):.2f} peak_footprint_mb={foot_bytes / (1024*1024):.2f} "
                    f"old_inode={old_inode} new_inode={new_inode}"
                )
                self.assertLess(
                    rss_bytes,
                    16 * 1024 * 1024,
                    f"Expected streaming selfsign RSS < 16 MiB, got {rss_bytes} bytes",
                )
                if foot_bytes > 0:
                    self.assertLess(
                        foot_bytes,
                        8 * 1024 * 1024,
                        f"Expected streaming selfsign peak memory footprint < 8 MiB, got {foot_bytes} bytes",
                    )

                self.assertNotEqual(old_inode, new_inode, "Expected atomic new inode after streaming resign")

                subprocess.run(["codesign", "-vvv", "--strict", str(tmp_copy)], check=True, capture_output=True)
                dv = subprocess.run(["codesign", "-dvvv", str(tmp_copy)], check=True, capture_output=True, text=True)
                info = dv.stdout + dv.stderr
                self.assertIn("TeamIdentifier=STAGE3TEAM", info)
                self.assertIn("Identifier=com.kurosaki.macprobe", info)
        finally:
            if tmp_copy.exists():
                tmp_copy.unlink()

    def test_linkedit_vmsize_16k_aligned_across_page_boundary(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            src_c = td_path / "mini.c"
            src_c.write_text("int mc_mini_sym(void) { return 42; }\n", encoding="utf-8")
            dylib = td_path / "libmini.dylib"
            cli_bin = td_path / "mc_sign_mac"
            key_pem = td_path / "key.pem"
            cert_pem = td_path / "cert.pem"
            p12_path = td_path / "dev.p12"

            subprocess.run(
                ["clang", "-dynamiclib", "-arch", "arm64", str(src_c), "-o", str(dylib)],
                check=True,
                capture_output=True,
            )
            subprocess.run(["codesign", "--remove-signature", str(dylib)], check=True, capture_output=True)

            def read_linkedit(path: Path) -> tuple[int, int, int]:
                raw = path.read_bytes()
                magic, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", raw, 0)
                self.assertEqual(magic, 0xFEEDFACF)
                off = 32
                for _ in range(ncmds):
                    cmd, cmdsize = struct.unpack_from("<II", raw, off)
                    if cmd == 0x19:  # LC_SEGMENT_64
                        segname = raw[off + 8 : off + 24].split(b"\x00", 1)[0]
                        if segname == b"__LINKEDIT":
                            _, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", raw, off + 24)
                            return vmsize, fileoff, filesize
                    off += cmdsize
                raise AssertionError("Missing __LINKEDIT segment")

            _, old_off, old_fsz = read_linkedit(dylib)
            # Pad __LINKEDIT up to just below a 16 KiB boundary so adding LC_CODE_SIGNATURE
            # (with CMS + entitlements) crosses into the next 0x4000 page and forces vmsize growth.
            end_before = old_off + old_fsz
            next_16k = ((end_before + 0x3FFF) & ~0x3FFF)
            if next_16k - end_before < 512:
                next_16k += 0x4000
            target_pad_end = next_16k - 256
            raw_bytes = bytearray(dylib.read_bytes())
            if target_pad_end > len(raw_bytes):
                raw_bytes.extend(b"\x00" * (target_pad_end - len(raw_bytes)))
                # Patch __LINKEDIT filesize/vmsize before signing to reflect padded boundary
                raw_off = 32
                _, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IiiIIIII", raw_bytes, 0)
                for _ in range(ncmds):
                    cmd, cmdsize = struct.unpack_from("<II", raw_bytes, raw_off)
                    if cmd == 0x19 and raw_bytes[raw_off + 8 : raw_off + 24].split(b"\x00", 1)[0] == b"__LINKEDIT":
                        new_fsz = target_pad_end - old_off
                        struct.pack_into("<Q", raw_bytes, raw_off + 32, next_16k - old_off)
                        struct.pack_into("<Q", raw_bytes, raw_off + 48, new_fsz)
                        break
                    raw_off += cmdsize
                dylib.write_bytes(bytes(raw_bytes))

            pre_vmsize, _, pre_filesize = read_linkedit(dylib)
            subprocess.run(
                [
                    "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-keyout", str(key_pem), "-out", str(cert_pem), "-days", "30",
                    "-subj", "/CN=MacContainer Stage3 Test/OU=STAGE3TEAM/O=Test",
                    "-addext", "keyUsage=digitalSignature",
                    "-addext", "extendedKeyUsage=codeSigning",
                ],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                [
                    "openssl", "pkcs12", "-export",
                    "-inkey", str(key_pem), "-in", str(cert_pem),
                    "-out", str(p12_path), "-passout", "pass:secret123",
                ],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                [
                    "clang", "-O2", "-arch", "arm64", "-Wall", "-Werror",
                    "-I", str(ROOT / "container"),
                    "-framework", "Security", "-framework", "CoreFoundation",
                    str(SELFSIGN_C), str(MC_SIGN_MAC_C), "-o", str(cli_bin),
                ],
                check=True,
            )
            subprocess.run(
                [str(cli_bin), "--p12", str(p12_path), "secret123", str(dylib), "STAGE3TEAM", "STAGE3TEAM.com.kurosaki.macprobe"],
                check=True,
                capture_output=True,
            )
            post_vmsize, post_off, post_filesize = read_linkedit(dylib)
            self.assertGreater(post_filesize, pre_filesize)
            self.assertGreater(post_vmsize, pre_vmsize)
            self.assertGreaterEqual(post_vmsize, post_filesize)
            self.assertEqual(post_vmsize & 0x3FFF, 0, f"__LINKEDIT.vmsize {post_vmsize:#x} is not 16 KiB aligned")
            self.assertGreaterEqual(dylib.stat().st_size, post_off + post_filesize)
            subprocess.run(["codesign", "-vvv", "--strict", str(dylib)], check=True, capture_output=True)


if __name__ == "__main__":
    unittest.main()

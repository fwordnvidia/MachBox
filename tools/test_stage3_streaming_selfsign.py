import os
import re
import shutil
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


if __name__ == "__main__":
    unittest.main()

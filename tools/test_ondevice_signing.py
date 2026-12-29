import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import os
import platform
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SELFSIGN_C = ROOT / "container" / "selfsign.c"


class OnDeviceAtomicSigningTests(unittest.TestCase):
    def test_mc_sign_new_inode_atomic_changes_st_ino_and_omits_host_entitlements(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            key_pem = td / "key.pem"
            cert_pem = td / "cert.pem"
            p12_path = td / "dev_test.p12"
            lib_c = td / "plugin.c"
            final_dylib = td / "libPlugin.dylib"
            tmp_dylib = td / "libPlugin.dylib.signing_tmp_unit"
            driver_c = td / "atomic_driver.c"
            driver_bin = td / "atomic_driver"
            support_dir = td / "app_support"
            support_dir.mkdir()

            # 1. Dynamically generate temporary test signing identity (never persisted)
            subprocess.run([
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", str(key_pem), "-out", str(cert_pem), "-days", "30",
                "-subj", "/CN=MachBox Atomic Sign Test/OU=TESTTEAM99/O=MachBoxTest",
                "-addext", "keyUsage=digitalSignature",
                "-addext", "extendedKeyUsage=codeSigning",
            ], check=True, capture_output=True)
            subprocess.run([
                "openssl", "pkcs12", "-export",
                "-inkey", str(key_pem), "-in", str(cert_pem),
                "-out", str(p12_path), "-passout", "pass:testpass123",
            ], check=True, capture_output=True)

            # 2. Build an existing ARM64 Mach-O dylib at final_dylib and a separate staged tmp_dylib
            lib_c.write_text("int plugin_entry(void) { return 42; }\n")
            subprocess.run([
                "clang", "-arch", "arm64", "-dynamiclib", str(lib_c), "-o", str(final_dylib)
            ], check=True)
            subprocess.run([
                "clang", "-arch", "arm64", "-dynamiclib", str(lib_c), "-o", str(tmp_dylib)
            ], check=True)

            old_ino = os.stat(final_dylib).st_ino
            staged_ino = os.stat(tmp_dylib).st_ino
            self.assertNotEqual(old_ino, staged_ino)

            # 3. Compile container/selfsign.c + C driver invoking mc_sign_new_inode_atomic
            driver_c.write_text(
                f'#include "{ROOT / "container" / "selfsign.h"}"\n'
                "#include <stdio.h>\n"
                "#include <stdlib.h>\n"
                "#include <stdint.h>\n"
                "int main(int argc, char **argv) {\n"
                "  const char *sup = argv[1], *p12 = argv[2], *tmp = argv[3], *dst = argv[4];\n"
                "  FILE *f = fopen(p12, \"rb\"); if (!f) return 1;\n"
                "  fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);\n"
                "  uint8_t *buf = malloc((size_t)n); fread(buf, 1, (size_t)n, f); fclose(f);\n"
                "  char team[64] = \"\", cn[256] = \"\", why[256] = \"\";\n"
                "  if (mc_p12_import(sup, buf, (size_t)n, \"testpass123\", team, sizeof team, cn, sizeof cn, why, sizeof why) != 0) {\n"
                "    fprintf(stderr, \"p12 import failed: %s\\n\", why); return 2;\n"
                "  }\n"
                "  SecKeyRef key = NULL; CFArrayRef chain = NULL;\n"
                "  if (mc_load_saved_identity(sup, &key, &chain, team, sizeof team, cn, sizeof cn) != 0) {\n"
                "    fprintf(stderr, \"load identity failed\\n\"); return 3;\n"
                "  }\n"
                "  uint64_t o_ino = 0, n_ino = 0;\n"
                "  if (mc_sign_new_inode_atomic(tmp, dst, \"libPlugin.dylib\", team, key, chain, &o_ino, &n_ino, why, sizeof why) != 0) {\n"
                "    fprintf(stderr, \"mc_sign_new_inode_atomic failed: %s\\n\", why); return 4;\n"
                "  }\n"
                "  printf(\"OLD_INO=%llu NEW_INO=%llu\\n\", (unsigned long long)o_ino, (unsigned long long)n_ino);\n"
                "  if (o_ino == 0 || n_ino == 0 || o_ino == n_ino) return 5;\n"
                "  return 0;\n"
                "}\n"
            )
            subprocess.run([
                "clang", "-arch", platform.machine(), "-DMC_UNIT_TEST", "-Wall", "-Werror",
                "-framework", "Security", "-framework", "CoreFoundation",
                str(SELFSIGN_C), str(driver_c), "-o", str(driver_bin)
            ], check=True)
            res = subprocess.run(
                [str(driver_bin), str(support_dir), str(p12_path), str(tmp_dylib), str(final_dylib)],
                check=True, capture_output=True, text=True,
            )
            print(f"[ondevice_signing] {res.stdout.strip()}")

            # Verify old temp was atomically renamed away and st_ino truly changed
            self.assertFalse(tmp_dylib.exists())
            new_ino = os.stat(final_dylib).st_ino
            self.assertNotEqual(old_ino, new_ino)

            # Verify valid LC_CODE_SIGNATURE + SHA-256 CodeDirectory + TeamID
            cs = subprocess.run(["codesign", "-dvvv", str(final_dylib)], capture_output=True, text=True, check=True)
            info = cs.stdout + cs.stderr
            self.assertIn("Identifier=libPlugin.dylib", info)
            self.assertIn("TeamIdentifier=TESTTEAM99", info)
            self.assertIn("Hash type=sha256", info)
            self.assertIn("Format=Mach-O thin (arm64)", info)

            # Verify NO host-only restricted entitlements were injected into the dylib
            ent = subprocess.run(
                ["codesign", "-d", "--entitlements", "-", "--xml", str(final_dylib)],
                capture_output=True, text=True, check=True,
            ).stdout
            self.assertNotIn("application-identifier", ent)
            self.assertNotIn("increased-memory-limit", ent)

            # Verify LC_CODE_SIGNATURE SuperBlob magic (0xfade0cc0) in Mach-O load commands
            raw = final_dylib.read_bytes()
            ncmds = struct.unpack_from("<I", raw, 16)[0]
            off = 32
            found_sig = False
            for _ in range(ncmds):
                cmd, cmdsize = struct.unpack_from("<II", raw, off)
                if cmd == 0x1d:
                    doff, _ = struct.unpack_from("<II", raw, off + 8)
                    magic = struct.unpack_from(">I", raw, doff)[0]
                    self.assertEqual(magic, 0xfade0cc0)
                    found_sig = True
                    break
                off += cmdsize
            self.assertTrue(found_sig, "Missing LC_CODE_SIGNATURE after atomic sign")


if __name__ == "__main__":
    unittest.main()

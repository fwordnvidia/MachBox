import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import platform
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SELFSIGN_C = ROOT / "container" / "selfsign.c"


class SelfSignTests(unittest.TestCase):
    def test_p12_import_and_macho_resign_verified_by_codesign(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            key_pem = td / "key.pem"
            cert_pem = td / "cert.pem"
            p12_path = td / "test.p12"
            lib_c = td / "lib.c"
            lib_dylib = td / "libtest.dylib"
            driver_c = td / "driver.c"
            driver_bin = td / "driver"
            support_dir = td / "support"
            support_dir.mkdir()

            subprocess.run([
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", str(key_pem), "-out", str(cert_pem), "-days", "30",
                "-subj", "/CN=MacContainer Test/OU=TESTTEAM99/O=Test",
                "-addext", "keyUsage=digitalSignature",
                "-addext", "extendedKeyUsage=codeSigning",
            ], check=True, capture_output=True)
            subprocess.run([
                "openssl", "pkcs12", "-export",
                "-inkey", str(key_pem), "-in", str(cert_pem),
                "-out", str(p12_path), "-passout", "pass:secret123"
            ], check=True, capture_output=True)

            lib_c.write_text("int hello(void) { return 7; }\n")
            subprocess.run([
                "clang", "-arch", "arm64", "-dynamiclib", str(lib_c), "-o", str(lib_dylib)
            ], check=True)

            driver_c.write_text(
                f'#include "{ROOT / "container" / "selfsign.h"}"\n'
                "#include <stdio.h>\n"
                "#include <stdlib.h>\n"
                "#include <string.h>\n"
                "int main(int argc, char **argv) {\n"
                "  FILE *f = fopen(argv[2], \"rb\"); if (!f) return 1;\n"
                "  fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);\n"
                "  uint8_t *buf = malloc((size_t)n); fread(buf, 1, (size_t)n, f); fclose(f);\n"
                "  char team[64] = \"\", cn[256] = \"\", why[256] = \"\";\n"
                "  if (mc_p12_import(argv[1], buf, (size_t)n, \"wrong\", team, sizeof team, cn, sizeof cn, why, sizeof why) != 1) {\n"
                "    fprintf(stderr, \"expected wrong password code 1\\n\"); return 2;\n"
                "  }\n"
                "  if (mc_p12_import(argv[1], buf, (size_t)n, \"secret123\", team, sizeof team, cn, sizeof cn, why, sizeof why) != 0) {\n"
                "    fprintf(stderr, \"import failed: %s\\n\", why); return 3;\n"
                "  }\n"
                "  if (strcmp(team, \"TESTTEAM99\") != 0) { fprintf(stderr, \"bad team %s\\n\", team); return 4; }\n"
                "  SecKeyRef key = NULL; CFArrayRef chain = NULL; char t2[64] = \"\", cn2[256] = \"\";\n"
                "  if (mc_load_saved_identity(argv[1], &key, &chain, t2, sizeof t2, cn2, sizeof cn2) != 0) {\n"
                "    fprintf(stderr, \"load saved failed\\n\"); return 5;\n"
                "  }\n"
                "  if (mc_resign_macho_file(argv[3], NULL, t2, \"TESTTEAM99.com.example.container\", key, chain, why, sizeof why) != 0) {\n"
                "    fprintf(stderr, \"resign failed: %s\\n\", why); return 6;\n"
                "  }\n"
                "  char read_team[64] = \"\";\n"
                "  if (mc_read_macho_team(argv[3], read_team, sizeof read_team) != 0 || strcmp(read_team, \"TESTTEAM99\") != 0) {\n"
                "    fprintf(stderr, \"read_team got '%s'\\n\", read_team); return 7;\n"
                "  }\n"
                "  return 0;\n"
                "}\n"
            )
            subprocess.run([
                "clang", "-arch", platform.machine(), "-DMC_UNIT_TEST", "-Wall", "-Werror",
                "-framework", "Security", "-framework", "CoreFoundation",
                str(SELFSIGN_C), str(driver_c), "-o", str(driver_bin)
            ], check=True)
            subprocess.run([str(driver_bin), str(support_dir), str(p12_path), str(lib_dylib)], check=True)

            cs = subprocess.run(["codesign", "-dvvv", str(lib_dylib)], capture_output=True, text=True, check=True)
            info = cs.stdout + cs.stderr
            self.assertIn("Identifier=com.example.container", info)
            self.assertIn("TeamIdentifier=TESTTEAM99", info)
            self.assertIn("Hash type=sha256", info)
            self.assertIn("Format=Mach-O thin (arm64)", info)

            ent = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(lib_dylib)],
                                 capture_output=True, text=True, check=True).stdout
            self.assertIn("TESTTEAM99.com.example.container", ent)
            self.assertIn("TESTTEAM99", ent)

            # Also verify mc_sign_mac --p12 CLI without touching Login Keychain.
            lib2 = td / "libcli.dylib"
            subprocess.run(["clang", "-arch", "arm64", "-dynamiclib", str(lib_c), "-o", str(lib2)], check=True)
            cli_bin = td / "mc_sign_mac"
            subprocess.run([
                "clang", "-arch", platform.machine(), "-Wall", "-Werror",
                "-I", str(ROOT / "container"),
                "-framework", "Security", "-framework", "CoreFoundation",
                str(SELFSIGN_C), str(ROOT / "tools" / "mc_sign_mac.c"), "-o", str(cli_bin)
            ], check=True)
            subprocess.run([
                str(cli_bin), "--p12", str(p12_path), "secret123",
                str(lib2), "TESTTEAM99", "TESTTEAM99.com.example.container"
            ], check=True)
            cs2 = subprocess.run(["codesign", "-dvvv", str(lib2)], capture_output=True, text=True, check=True)
            self.assertIn("Identifier=com.example.container", cs2.stdout + cs2.stderr)
            self.assertIn("TeamIdentifier=TESTTEAM99", cs2.stdout + cs2.stderr)
            ent2 = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", str(lib2)],
                                  capture_output=True, text=True, check=True).stdout
            self.assertIn("TESTTEAM99.com.example.container", ent2)

    def test_iphone_developer_cert_gets_wwdr_chain(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            key_pem = td / "key.pem"
            cert_pem = td / "cert.pem"
            p12_path = td / "iphone_dev.p12"
            lib_c = td / "lib.c"
            lib_dylib = td / "libiphone.dylib"
            driver_c = td / "driver.c"
            driver_bin = td / "driver"
            support_dir = td / "support"
            support_dir.mkdir()

            subprocess.run([
                "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                "-keyout", str(key_pem), "-out", str(cert_pem), "-days", "30",
                "-subj", "/CN=iPhone Developer: Test User (ABC123DEF4)/OU=TESTTEAM88/O=Test",
                "-addext", "keyUsage=digitalSignature",
                "-addext", "extendedKeyUsage=codeSigning",
            ], check=True, capture_output=True)
            subprocess.run([
                "openssl", "pkcs12", "-export",
                "-inkey", str(key_pem), "-in", str(cert_pem),
                "-out", str(p12_path), "-passout", "pass:secret123"
            ], check=True, capture_output=True)

            lib_c.write_text("int hello(void) { return 9; }\n")
            subprocess.run([
                "clang", "-arch", "arm64", "-dynamiclib", str(lib_c), "-o", str(lib_dylib)
            ], check=True)

            driver_c.write_text(
                f'#include "{ROOT / "container" / "selfsign.h"}"\n'
                "#include <stdio.h>\n"
                "#include <stdlib.h>\n"
                "int main(int argc, char **argv) {\n"
                "  FILE *f = fopen(argv[2], \"rb\"); if (!f) return 1;\n"
                "  fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);\n"
                "  uint8_t *buf = malloc((size_t)n); fread(buf, 1, (size_t)n, f); fclose(f);\n"
                "  char team[64] = \"\", cn[256] = \"\", why[256] = \"\";\n"
                "  int ir = mc_p12_import(argv[1], buf, (size_t)n, \"secret123\", team, sizeof team, cn, sizeof cn, why, sizeof why);\n"
                "  if (ir != 0) { fprintf(stderr, \"import rc=%d why=%s\\n\", ir, why); return 2; }\n"
                "  SecKeyRef key = NULL; CFArrayRef chain = NULL;\n"
                "  if (mc_load_saved_identity(argv[1], &key, &chain, team, sizeof team, cn, sizeof cn) != 0) return 3;\n"
                "  if (CFArrayGetCount(chain) != 3) { fprintf(stderr, \"expected chain len 3, got %ld\\n\", (long)CFArrayGetCount(chain)); return 4; }\n"
                "  if (mc_resign_macho_file(argv[3], NULL, team, \"TESTTEAM88.com.example.container\", key, chain, why, sizeof why) != 0) return 5;\n"
                "  return 0;\n"
                "}\n"
            )
            subprocess.run([
                "clang", "-arch", platform.machine(), "-DMC_UNIT_TEST", "-Wall", "-Werror",
                "-framework", "Security", "-framework", "CoreFoundation",
                str(SELFSIGN_C), str(driver_c), "-o", str(driver_bin)
            ], check=True)
            subprocess.run([str(driver_bin), str(support_dir), str(p12_path), str(lib_dylib)], check=True)

            # Verify CMS slot 0x10000 embeds the 3-cert chain (Leaf + WWDR G3 + Apple Root CA)
            import struct
            raw = lib_dylib.read_bytes()
            off = 32
            ncmds = struct.unpack_from("<I", raw, 16)[0]
            cms_der = b""
            for _ in range(ncmds):
                cmd, cmdsize = struct.unpack_from("<II", raw, off)
                if cmd == 0x1d:
                    doff, dsz = struct.unpack_from("<II", raw, off + 8)
                    sb = raw[doff:doff + dsz]
                    cnt = struct.unpack_from(">I", sb, 8)[0]
                    for i in range(cnt):
                        stype, soff = struct.unpack_from(">II", sb, 12 + i * 8)
                        if stype == 0x10000:
                            slen = struct.unpack_from(">I", sb, soff + 4)[0]
                            cms_der = sb[soff + 8:soff + slen]
                off += cmdsize
            self.assertTrue(len(cms_der) > 2000)
            p7 = subprocess.run(
                ["openssl", "pkcs7", "-inform", "DER", "-print_certs", "-noout"],
                input=cms_der, capture_output=True, check=True,
            )
            certs_txt = p7.stdout.decode("utf-8", "replace")
            self.assertIn("iPhone Developer: Test User", certs_txt)
            self.assertIn("Apple Worldwide Developer Relations Certification Authority", certs_txt)
            self.assertIn("Apple Root CA", certs_txt)


if __name__ == "__main__":
    unittest.main()

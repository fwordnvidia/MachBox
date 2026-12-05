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
                "clang", "-arch", "arm64", "-DMC_UNIT_TEST", "-Wall", "-Werror",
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
                "clang", "-arch", "arm64", "-Wall", "-Werror",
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


if __name__ == "__main__":
    unittest.main()

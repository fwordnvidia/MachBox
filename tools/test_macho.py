import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import platform
import re
import subprocess
import struct
import tempfile
import unittest
from pathlib import Path

from macho import (
    align_string_pool,
    convert_execute_to_dylib,
    fix_zerofill_offsets,
    get_dependents,
    get_exported_symbols,
    get_imports,
    get_indirect_stubs,
    get_install_name,
    get_rpaths,
    is_macho_binary,
    macho_archs,
    patch_metallib_header,
    rewrite_load_commands,
    set_build_version_ios,
    thin_to_arm64,
)


class StringPoolAlignmentTests(unittest.TestCase):
    def binary(self, stroff=164, gap=4):
        pool = b"\0hello\0\0"
        signature = stroff + len(pool) + gap
        data = bytearray(signature + 16)
        struct.pack_into("<8I", data, 0, 0xfeedfacf, 0x100000c, 0, 6, 3, 112, 0, 0)
        struct.pack_into("<II16sQQQQIIII", data, 32,
                         0x19, 72, b"__LINKEDIT", 0, 4096, 144, len(data) - 144, 1, 1, 0, 0)
        struct.pack_into("<6I", data, 104, 2, 24, 144, 0, stroff, len(pool))
        struct.pack_into("<4I", data, 128, 0x1d, 16, signature, 16)
        data[stroff:stroff + len(pool)] = pool
        data[signature:] = b"S" * 16
        return data, stroff, pool, signature

    def repair(self, data):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = Path(directory.name) / "test.dylib"
        path.write_bytes(data)
        return path

    def test_misaligned_linkedit_string_pool_preserves_contents_and_signature(self):
        data, stroff, pool, signature = self.binary()
        path = self.repair(data)
        self.assertTrue(align_string_pool(path))
        result = path.read_bytes()
        self.assertEqual(struct.unpack_from("<I", result, 120)[0], stroff + 4)
        self.assertEqual(result[stroff + 4:stroff + 4 + len(pool)], pool)
        self.assertEqual(result[signature:], data[signature:])
        expected = bytearray(data)
        struct.pack_into("<I", expected, 120, stroff + 4)
        expected[stroff:signature] = bytes(4) + pool
        self.assertEqual(result, expected)
        self.assertFalse(align_string_pool(path))

    def test_aligned_pool_is_unchanged(self):
        data, *_ = self.binary(stroff=168, gap=0)
        path = self.repair(data)
        self.assertFalse(align_string_pool(path))
        self.assertEqual(path.read_bytes(), data)

    def test_insufficient_padding_is_rejected_without_writing(self):
        data, *_ = self.binary(gap=0)
        path = self.repair(data)
        with self.assertRaises(ValueError):
            align_string_pool(path)
        self.assertEqual(path.read_bytes(), data)

    def test_nonzero_padding_is_rejected_without_writing(self):
        data, _, _, signature = self.binary()
        data[signature - 1] = 1
        path = self.repair(data)
        with self.assertRaises(ValueError):
            align_string_pool(path)
        self.assertEqual(path.read_bytes(), data)

    def test_truncated_commands_are_rejected(self):
        data, *_ = self.binary()
        path = self.repair(data[:100])
        with self.assertRaises(ValueError):
            align_string_pool(path)


class ExecuteToDylibTests(unittest.TestCase):
    @unittest.skipUnless(platform.machine() == "arm64", "needs arm64 host for arm64 dlopen execution")
    def test_converts_execute_to_dylib_and_runs_entry_via_dlopen(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            guest_c = td / "guest.c"
            guest_bin = td / "guest.dylib"
            host_c = td / "host.c"
            host_bin = td / "host"
            guest_c.write_text("int main(int argc, char **argv) { return 42 + argc; }\n")
            subprocess.run(["clang", "-arch", "arm64", str(guest_c), "-o", str(guest_bin)], check=True)

            entryoff = convert_execute_to_dylib(guest_bin, "@loader_path/guest.dylib")
            self.assertGreater(entryoff, 0)
            subprocess.run(["codesign", "-f", "-s", "-", str(guest_bin)], check=True)

            hv = subprocess.run(["otool", "-hv", str(guest_bin)], capture_output=True, text=True, check=True).stdout
            self.assertIn("DYLIB", hv)

            host_c.write_text(
                "#include <dlfcn.h>\n"
                "#include <mach-o/dyld.h>\n"
                "#include <stdio.h>\n"
                "#include <stdlib.h>\n"
                "#include <string.h>\n"
                "int main(int argc, char **argv) {\n"
                "  void *h = dlopen(argv[1], RTLD_NOW);\n"
                "  if (!h) { fprintf(stderr, \"%s\\n\", dlerror()); return 1; }\n"
                "  uintptr_t off = (uintptr_t)strtoull(argv[2], NULL, 0);\n"
                "  for (uint32_t i = 0; i < _dyld_image_count(); i++) {\n"
                "    const char *n = _dyld_get_image_name(i);\n"
                "    if (n && strstr(n, \"guest.dylib\")) {\n"
                "      int (*entry)(int, char**) = (int(*)(int,char**))((uintptr_t)_dyld_get_image_header(i) + off);\n"
                "      return entry(3, NULL);\n"
                "    }\n"
                "  }\n"
                "  return 2;\n"
                "}\n"
            )
            subprocess.run(["clang", "-arch", "arm64", str(host_c), "-o", str(host_bin)], check=True)
            res = subprocess.run([str(host_bin), str(guest_bin), hex(entryoff)])
            self.assertEqual(res.returncode, 45)


class MetallibHeaderTests(unittest.TestCase):
    def test_clears_macos_platform_bit_and_leaves_others_untouched(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            mac_lib = td / "mac.metallib"
            mac_raw = b"MTLB\x01\x80\x02\x00" + b"\x00" * 16
            mac_lib.write_bytes(mac_raw)
            self.assertTrue(patch_metallib_header(mac_lib))
            patched = mac_lib.read_bytes()
            self.assertEqual(patched, b"MTLB\x01\x00\x02\x00" + b"\x00" * 16)
            self.assertFalse(patch_metallib_header(mac_lib))
            self.assertEqual(mac_lib.read_bytes(), patched)

            ios_lib = td / "ios.metallib"
            ios_raw = b"MTLB\x01\x00\x02\x00" + b"\x11" * 16
            ios_lib.write_bytes(ios_raw)
            self.assertFalse(patch_metallib_header(ios_lib))
            self.assertEqual(ios_lib.read_bytes(), ios_raw)

            non_mtlb = td / "other.bin"
            non_mtlb.write_bytes(b"ABCD\x01\x80\x02\x00" + b"\x00" * 16)
            self.assertFalse(patch_metallib_header(non_mtlb))
            self.assertEqual(non_mtlb.read_bytes(), b"ABCD\x01\x80\x02\x00" + b"\x00" * 16)

            short_lib = td / "short.metallib"
            short_lib.write_bytes(b"MTLB\x01\x80\x02\x00")
            self.assertFalse(patch_metallib_header(short_lib))
            self.assertEqual(short_lib.read_bytes(), b"MTLB\x01\x80\x02\x00")


class ZerofillOffsetTests(unittest.TestCase):
    def test_clears_zerofill_and_thread_bss_offsets_while_preserving_regular(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "zf.dylib"
            # Header + 1 LC_SEGMENT_64 (72 + 3*80 = 312 bytes)
            data = bytearray(32 + 312 + 64)
            struct.pack_into("<8I", data, 0, 0xfeedfacf, 0x100000c, 0, 6, 1, 312, 0, 0)
            struct.pack_into("<II16sQQQQIIII", data, 32,
                             0x19, 312, b"__DATA", 0x1000, 0x4000, 0x1000, 0x1000, 3, 3, 3, 0)
            # Section 0: regular __data (flags=0x0, offset=0x100) -> untouched
            struct.pack_into("<16s16sQQIIIII3I", data, 104, b"__data", b"__DATA", 0x1000, 0x20, 0x100, 3, 0, 0, 0x0, 0, 0, 0)
            # Section 1: S_ZEROFILL (flags=0x1, offset=0x120) -> cleared
            struct.pack_into("<16s16sQQIIIII3I", data, 184, b"__bss", b"__DATA", 0x1020, 0x40, 0x120, 3, 0, 0, 0x1, 0, 0, 0)
            # Section 2: S_THREAD_LOCAL_ZEROFILL (flags=0x12, offset=0x160) -> cleared
            struct.pack_into("<16s16sQQIIIII3I", data, 264, b"__thread_bss", b"__DATA", 0x1060, 0x20, 0x160, 3, 0, 0, 0x12, 0, 0, 0)
            p.write_bytes(data)

            self.assertEqual(fix_zerofill_offsets(p), 2)
            out = p.read_bytes()
            self.assertEqual(struct.unpack_from("<I", out, 104 + 48)[0], 0x100)
            self.assertEqual(struct.unpack_from("<I", out, 184 + 48)[0], 0)
            self.assertEqual(struct.unpack_from("<I", out, 264 + 48)[0], 0)
            self.assertEqual(fix_zerofill_offsets(p), 0)


@unittest.skipUnless(platform.system() == "Darwin", "needs macOS clang/dyld_info/otool")
class PurePythonMachoOpsTests(unittest.TestCase):
    def test_fat_thin_retag_rewrite_imports_exports_and_stubs(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            src = td / "lib.c"
            fat = td / "libdemo.dylib"
            non_macho = td / "notes.txt"
            non_macho.write_text("hello")
            self.assertFalse(is_macho_binary(non_macho))
            self.assertEqual(macho_archs(non_macho), [])

            src.write_text(
                "#include <stdio.h>\n"
                "#include <stdlib.h>\n"
                "__attribute__((visibility(\"default\"))) int demo_add(int a, int b) {\n"
                "    printf(\"%d\", a + b);\n"
                "    return a + b;\n"
                "}\n"
            )
            subprocess.run([
                "clang", "-arch", "x86_64", "-arch", "arm64", "-dynamiclib",
                "-Wl,-headerpad_max_install_names",
                "-install_name", "@executable_path/../Frameworks/demo.framework/Versions/A/demo",
                "-rpath", "@executable_path/../Frameworks",
                str(src), "-o", str(fat),
            ], check=True)

            self.assertTrue(is_macho_binary(fat))
            self.assertEqual(set(macho_archs(fat)), {"x86_64", "arm64"})
            self.assertIn("@executable_path/../Frameworks/demo.framework/Versions/A/demo", [get_install_name(fat)])
            self.assertIn("@executable_path/../Frameworks", get_rpaths(fat))
            self.assertIn("/usr/lib/libSystem.B.dylib", get_dependents(fat))

            # Thin to arm64 & retag iOS
            self.assertTrue(thin_to_arm64(fat))
            self.assertFalse(thin_to_arm64(fat))
            self.assertEqual(macho_archs(fat), ["arm64"])
            set_build_version_ios(fat, (17, 0, 0), (18, 0, 0))
            otool_l = subprocess.check_output(["otool", "-l", str(fat)], text=True)
            self.assertIn("platform 2", otool_l)

            # Rewrite deps, rpaths, install name, strip signature
            self.assertTrue(rewrite_load_commands(
                fat,
                change_deps={"/usr/lib/libSystem.B.dylib": "@executable_path/Frameworks/libShim_libSystem.dylib"},
                change_rpaths={"@executable_path/../Frameworks": "@loader_path/../Frameworks"},
                add_rpaths=["@loader_path", "@loader_path"],
                new_id="@rpath/libdemo.dylib",
                strip_codesign=True,
            ))
            self.assertEqual(get_install_name(fat), "@rpath/libdemo.dylib")
            self.assertIn("@executable_path/Frameworks/libShim_libSystem.dylib", get_dependents(fat))
            rpaths = get_rpaths(fat)
            self.assertEqual(rpaths, ["@loader_path/../Frameworks", "@loader_path"])

            # Cross-check exports vs nm -gUj
            py_exp = get_exported_symbols(fat)
            nm_exp = set(subprocess.check_output(["nm", "-gUj", str(fat)], text=True).split())
            self.assertEqual(py_exp, nm_exp)
            self.assertIn("_demo_add", py_exp)

            # Cross-check imports vs dyld_info -imports
            py_imps = {(l, s) for l, s, _ in get_imports(fat) if not l.startswith("<")}
            xc_imp_out = subprocess.check_output(["xcrun", "dyld_info", "-arch", "arm64", "-imports", str(fat)], text=True)
            xc_imps = {
                (m.group(2), m.group(1))
                for m in re.finditer(r"^[ \t]+(?:0x[0-9A-F]+\s+)?(\S+)\s+\(from (.+?)\)(.*)$", xc_imp_out, re.M)
                if not m.group(2).startswith("<")
            }
            self.assertEqual(py_imps, xc_imps)

            # Cross-check indirect stubs vs otool -Iv
            py_stubs = get_indirect_stubs(fat)
            iv_out = subprocess.check_output(["xcrun", "otool", "-Iv", "-arch", "arm64", str(fat)], text=True)
            xc_stubs = {}
            in_ts = False
            for line in iv_out.splitlines():
                if line.startswith("Indirect symbols for "):
                    in_ts = "(__TEXT," in line and "stub" in line
                    continue
                if in_ts:
                    m = re.match(r"^\s*0x([0-9a-fA-F]+)\s+\d+\s+(\S+)\s*$", line)
                    if m:
                        xc_stubs[int(m.group(1), 16)] = m.group(2)
            self.assertEqual(py_stubs, xc_stubs)

            subprocess.run(["codesign", "-f", "-s", "-", str(fat)], check=True)


if __name__ == "__main__":
    unittest.main()

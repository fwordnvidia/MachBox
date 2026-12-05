import subprocess
import struct
import tempfile
import unittest
from pathlib import Path

from macho import align_string_pool, convert_execute_to_dylib, fix_zerofill_offsets, patch_metallib_header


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


if __name__ == "__main__":
    unittest.main()

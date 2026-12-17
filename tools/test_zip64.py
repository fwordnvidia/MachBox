import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import hashlib
import os
import platform
import struct
import subprocess
import tempfile
import unittest
import zipfile
import zlib
from pathlib import Path


def _extract_mc_extract_zip(main_m_path: Path) -> str:
    text = main_m_path.read_text(encoding="utf-8")
    start = text.index("static uint16_t MCZipLE16(")
    end = text.index("\n@interface MCGameEntry", start)
    return text[start:end]


def _build_explicit_zip64(out_path: Path, entries):
    """Construct a valid ZIP archive using explicit ZIP64 EOCD, Locator, and 0x0001 CD extra fields."""
    buf = bytearray()
    cd = bytearray()
    for name, payload, deflate in entries:
        nb = name.encode("utf-8")
        crc = zlib.crc32(payload) & 0xFFFFFFFF
        comp = zlib.compressobj(6, zlib.DEFLATED, -zlib.MAX_WBITS)
        comp_bytes = (comp.compress(payload) + comp.flush()) if deflate else payload
        method = 8 if deflate else 0
        lfh_off = len(buf)
        buf.extend(struct.pack(
            "<IHHHHHIIIHH",
            0x04034B50, 45, 0x0800, method, 0, 0, crc,
            len(comp_bytes), len(payload), len(nb), 0,
        ))
        buf.extend(nb)
        buf.extend(comp_bytes)

        # Force 0xFFFFFFFF sentinels + ZIP64 extra block (0x0001) on every CD record!
        z64_extra = struct.pack("<HHQQQ", 0x0001, 24, len(payload), len(comp_bytes), lfh_off)
        cd.extend(struct.pack(
            "<IHHHHHHIIIHHHHHII",
            0x02014B50, (3 << 8) | 45, 45, 0x0800, method, 0, 0, crc,
            0xFFFFFFFF, 0xFFFFFFFF, len(nb), len(z64_extra), 0, 0, 0, 0, 0xFFFFFFFF,
        ))
        cd.extend(nb)
        cd.extend(z64_extra)

    cd_off = len(buf)
    buf.extend(cd)
    z64_eocd_off = len(buf)
    buf.extend(struct.pack(
        "<IQHHIIQQQQ",
        0x06064B50, 44, (3 << 8) | 45, 45, 0, 0, len(entries), len(entries), len(cd), cd_off,
    ))
    buf.extend(struct.pack("<IIQI", 0x07064B50, 0, z64_eocd_off, 1))
    buf.extend(struct.pack("<IHHHHIIH", 0x06054B50, 0, 0, 0xFFFF, 0xFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0))
    out_path.write_bytes(bytes(buf))


@unittest.skipUnless(platform.system() == "Darwin", "needs macOS clang / Foundation to test MCExtractZip")
class MCExtractZipTests(unittest.TestCase):
    def test_standard_zip_and_explicit_zip64_and_multichunk_deflate(self):
        root = Path(__file__).resolve().parents[1]
        snippet = _extract_mc_extract_zip(root / "container" / "main.m")
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            harness_m = td / "zip_harness.m"
            harness_bin = td / "zip_harness"
            harness_m.write_text(
                "#import <Foundation/Foundation.h>\n"
                "#include <stdio.h>\n"
                "#include <zlib.h>\n"
                "static NSString *MCLoc(NSString *zh, NSString *en) { return en; }\n"
                + snippet + "\n"
                "int main(int argc, char **argv) {\n"
                "    @autoreleasepool {\n"
                "        if (argc < 3) return 2;\n"
                "        NSString *err = nil;\n"
                "        BOOL ok = MCExtractZip([NSString stringWithUTF8String:argv[1]],\n"
                "                               [NSString stringWithUTF8String:argv[2]], &err);\n"
                "        if (!ok) { fprintf(stderr, \"ERR: %s\\n\", err ? err.UTF8String : \"unknown\"); return 1; }\n"
                "    }\n"
                "    return 0;\n"
                "}\n",
                encoding="utf-8",
            )
            subprocess.run([
                "clang", "-fobjc-arc", "-Wall", "-Werror",
                "-framework", "Foundation", "-lz", str(harness_m), "-o", str(harness_bin),
            ], check=True)

            # 1. Explicit ZIP64 with >512 KB chunked deflate + store + empty deflate
            big_payload = (b"ZIP64_STREAMING_TEST_BLOCK_" * 28000)  # ~756 KB (> 2x 256KB buffer)
            z64_path = td / "explicit_zip64.zip"
            _build_explicit_zip64(
                z64_path,
                [
                    ("Mac/Contents/Resources/big.bin", big_payload, True),
                    ("Mac/Contents/Resources/raw.dat", b"RAWSTORE1234", False),
                    ("Mac/Contents/Resources/empty.txt", b"", True),
                ],
            )
            out1 = td / "out1"
            subprocess.run([str(harness_bin), str(z64_path), str(out1)], check=True)
            self.assertEqual(
                hashlib.sha256((out1 / "Mac/Contents/Resources/big.bin").read_bytes()).hexdigest(),
                hashlib.sha256(big_payload).hexdigest(),
            )
            self.assertEqual((out1 / "Mac/Contents/Resources/raw.dat").read_bytes(), b"RAWSTORE1234")
            self.assertEqual((out1 / "Mac/Contents/Resources/empty.txt").read_bytes(), b"")

            # 2. Standard zipfile archive
            std_path = td / "standard.zip"
            with zipfile.ZipFile(std_path, "w") as zf:
                zf.writestr("game_manifest.json", '{"id":"std_test"}', compress_type=zipfile.ZIP_DEFLATED)
                zf.writestr("Mac/Contents/Resources/stored.bin", b"STORED_BLOB", compress_type=zipfile.ZIP_STORED)
            out2 = td / "out2"
            subprocess.run([str(harness_bin), str(std_path), str(out2)], check=True)
            self.assertEqual((out2 / "game_manifest.json").read_text(), '{"id":"std_test"}')
            self.assertEqual((out2 / "Mac/Contents/Resources/stored.bin").read_bytes(), b"STORED_BLOB")


if __name__ == "__main__":
    unittest.main()

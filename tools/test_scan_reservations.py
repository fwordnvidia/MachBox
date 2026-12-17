import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import platform
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

import scan_reservations


@unittest.skipUnless(platform.system() == "Darwin" and platform.machine() == "arm64", "needs native Apple arm64")
class ScanReservationsTests(unittest.TestCase):
    def test_detects_all_synthetic_reserve_helpers_without_false_positives(self):
        root = Path(__file__).resolve().parents[1]
        (root / "build").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root / "build") as directory:
            directory = Path(directory)
            plist = directory / "Info.plist"
            plist.write_bytes(plistlib.dumps({"SHIMBoundedReservations": True}))
            binary = directory / "scan-fixture"
            subprocess.run([
                "xcrun", "-sdk", "macosx", "clang", "-arch", "arm64", "-O2",
                "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-framework", "Foundation",
                str(root / "tools/test_reservations.m"), "-o", str(binary),
                "-Wl,-sectcreate,__TEXT,__info_plist," + str(plist),
            ], check=True)

            sites = scan_reservations.scan_binary(str(binary), mmap_syms={"_ShimTestMmap"})
            regs = sorted(s["len_reg"] for s in sites)
            kinds = {s["kind"] for s in sites}
            self.assertEqual(len(sites), 4, f"Expected 4 sites, got {sites}")
            self.assertEqual(regs, [19, 19, 20, 21], f"Unexpected regs: {sites}")
            self.assertIn("span_x1_add", kinds)
            self.assertIn("out_ptr_store", kinds)
            for s in sites:
                self.assertGreater(s["return_offset"], 0)
                self.assertEqual(s["image"], "scan-fixture")


if __name__ == "__main__":
    unittest.main()

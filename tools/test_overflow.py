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


@unittest.skipUnless(platform.system() == "Darwin" and platform.machine() == "arm64", "needs native Apple arm64")
class OverflowMemoryTests(unittest.TestCase):
    def test_unlinked_map_shared_keeps_dirty_pages_out_of_footprint(self):
        root = Path(__file__).resolve().parents[1]
        (root / "build").mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(dir=root / "build") as directory:
            binary = Path(directory) / "test-overflow"
            subprocess.run([
                "xcrun", "-sdk", "macosx", "clang", "-arch", "arm64", "-O2",
                "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-framework", "Foundation",
                str(root / "tools/test_overflow.m"), "-o", str(binary),
            ], check=True)
            result = subprocess.run([str(binary)], capture_output=True, text=True, cwd=root)
            self.assertEqual(result.returncode, 0, result.stderr)
            print(result.stdout.strip())


if __name__ == "__main__":
    unittest.main()

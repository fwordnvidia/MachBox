#!/usr/bin/env python3
"""Unit tests for v0.4.0 Desktop Companion full-Frameworks IPA resigning & metadata."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()


import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class TestCompanionResign(unittest.TestCase):
    def test_synthetic_ipa_resign_iterates_all_21_plus_dylibs_without_entitlements(self):
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            src_c = td_path / "stub.c"
            src_c.write_text("int machbox_dummy(void) { return 42; }\nint main(void) { return machbox_dummy(); }\n")

            app_dir = td_path / "Payload" / "MacContainer.app"
            fw_dir = app_dir / "Frameworks"
            lic_dir = app_dir / "LICENSES"
            fw_dir.mkdir(parents=True)
            lic_dir.mkdir(parents=True)

            main_bin = app_dir / "MacContainer"
            if sys.platform == "darwin" and shutil.which("clang"):
                subprocess.run(["clang", "-arch", "arm64", str(src_c), "-o", str(main_bin)], check=True)
                sample_dylib = td_path / "sample.dylib"
                subprocess.run(["clang", "-arch", "arm64", "-dynamiclib", str(src_c), "-o", str(sample_dylib)], check=True)
                for idx in range(22):
                    shutil.copy2(sample_dylib, fw_dir / f"libTest_{idx}.dylib")
            else:
                main_bin.write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 60)
                for idx in range(22):
                    (fw_dir / f"libTest_{idx}.dylib").write_bytes(b"\xcf\xfa\xed\xfe" + b"\x00" * 60)

            plist_data = {
                "CFBundleExecutable": "MacContainer",
                "CFBundleIdentifier": "com.macosgametoios.maccontainer",
                "CFBundleShortVersionString": "0.4.0",
                "CFBundleURLTypes": [{"CFBundleURLSchemes": ["machbox"]}],
            }
            with open(app_dir / "Info.plist", "wb") as f:
                plistlib.dump(plist_data, f)
            (lic_dir / "LICENSE-MACHBOX-EXCEPTIONS.md").write_text("MachBox GPLv3 Exception\n")

            ipa_in = td_path / "in.ipa"
            with zipfile.ZipFile(ipa_in, "w", zipfile.ZIP_DEFLATED) as zf:
                for p in sorted(app_dir.rglob("*")):
                    if p.is_file():
                        zf.write(p, p.relative_to(td_path).as_posix())

            # Simulate deep Frameworks resigning on extracted payload
            extract_dir = td_path / "extracted"
            with zipfile.ZipFile(ipa_in, "r") as zf:
                zf.extractall(extract_dir)

            ex_app = extract_dir / "Payload" / "MacContainer.app"
            dylibs = sorted((ex_app / "Frameworks").glob("*.dylib"))
            self.assertGreaterEqual(len(dylibs), 21)

            if sys.platform == "darwin" and shutil.which("codesign"):
                ent_plist = td_path / "main.entitlements"
                with open(ent_plist, "wb") as f:
                    plistlib.dump({"com.apple.developer.kernel.increased-memory-limit": True}, f)

                for dl in dylibs:
                    subprocess.run(["codesign", "--force", "--sign", "-", str(dl)], check=True, capture_output=True)
                    chk = subprocess.run(
                        ["codesign", "-d", "--entitlements", "-", "--xml", str(dl)],
                        check=True,
                        capture_output=True,
                        text=True,
                    )
                    self.assertNotIn("increased-memory-limit", chk.stdout + chk.stderr)

                subprocess.run(
                    ["codesign", "--force", "--sign", "-", "--entitlements", str(ent_plist), str(ex_app)],
                    check=True,
                    capture_output=True,
                )
                chk_main = subprocess.run(
                    ["codesign", "-d", "--entitlements", "-", "--xml", str(ex_app)],
                    check=True,
                    capture_output=True,
                    text=True,
                )
                self.assertIn("increased-memory-limit", chk_main.stdout + chk_main.stderr)

            self.assertTrue((ex_app / "LICENSES" / "LICENSE-MACHBOX-EXCEPTIONS.md").is_file())

    def test_real_ci_ipa_metadata_frameworks_and_licenses(self):
        ipa = ROOT / "build" / "ci" / "MachBox-iPad.ipa"
        if not ipa.is_file():
            self.skipTest("build/ci/MachBox-iPad.ipa not built yet")

        with zipfile.ZipFile(ipa, "r") as zf:
            names = zf.namelist()
            info_candidates = [n for n in names if n.startswith("Payload/") and n.endswith(".app/Info.plist")]
            self.assertTrue(info_candidates, "Missing Payload/*.app/Info.plist")
            info = plistlib.loads(zf.read(info_candidates[0]))
            expected_version = (ROOT / "VERSION").read_text(encoding="utf-8").strip()
            self.assertEqual(info.get("CFBundleShortVersionString"), expected_version)
            schemes = [
                s
                for item in info.get("CFBundleURLTypes", [])
                for s in item.get("CFBundleURLSchemes", [])
            ]
            self.assertIn("machbox", schemes)

            app_prefix = info_candidates[0][:-len("Info.plist")]
            fw_dylibs = [n for n in names if n.startswith(app_prefix + "Frameworks/") and n.endswith(".dylib")]
            self.assertGreaterEqual(len(fw_dylibs), 21)
            self.assertIn(app_prefix + "LICENSES/LICENSE-MACHBOX-EXCEPTIONS.md", names)

    def test_unsigned_entitlements_preserve_iml_and_omit_eva(self):
        try:
            import build_container
            ents = build_container.build_unsigned_entitlements("com.macosgametoios.maccontainer", include_iml=True)
            self.assertTrue(ents.get("com.apple.developer.kernel.increased-memory-limit") is True)
            self.assertNotIn("com.apple.developer.kernel.extended-virtual-addressing", ents)
            ents_no_iml = build_container.build_unsigned_entitlements("com.macosgametoios.maccontainer", include_iml=False)
            self.assertNotIn("com.apple.developer.kernel.increased-memory-limit", ents_no_iml)
            self.assertNotIn("com.apple.developer.kernel.extended-virtual-addressing", ents_no_iml)
        finally:
            _sanitize_host_clang_env()


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Host unit tests for tools/store_fetcher.py."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import json
import os
import platform
import plistlib
import shutil
import subprocess
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
import sys
sys.path.insert(0, HERE)
import store_fetcher  # noqa: E402


class StoreFetcherTests(unittest.TestCase):
    def test_parse_steam_appdetails_mac_true_and_false(self):
        payload_mac = json.dumps({
            "1145350": {
                "success": True,
                "data": {
                    "name": "Hades II",
                    "platforms": {"windows": True, "mac": True, "linux": False},
                    "header_image": "https://cdn.example/hades2.jpg",
                },
            }
        })
        r1 = store_fetcher.parse_steam_appdetails_json("1145350", payload_mac)
        self.assertTrue(r1["ok"])
        self.assertTrue(r1["mac_supported"])
        self.assertEqual(r1["name"], "Hades II")

        payload_win_only = json.dumps({
            "999999": {
                "success": True,
                "data": {"name": "WinOnlyGame", "platforms": {"windows": True, "mac": False, "linux": False}},
            }
        })
        r2 = store_fetcher.parse_steam_appdetails_json("999999", payload_win_only)
        self.assertTrue(r2["ok"])
        self.assertFalse(r2["mac_supported"])
        self.assertEqual(r2["hardware_profile"]["demand_tier"], "unknown")
        self.assertEqual(r2["hardware_profile"]["demand_score"], 0)

    def test_parse_steam_requirements_profile_tiers(self):
        light_data = {
            "mac_requirements": {
                "recommended": "<strong>Recommended:</strong><br><ul><li><strong>Memory:</strong> 4 GB RAM</li><li><strong>Graphics:</strong> Intel HD 5000 / 2GB VRAM</li></ul>"
            }
        }
        p_light = store_fetcher.parse_steam_requirements_profile(light_data)
        self.assertEqual(p_light["demand_tier"], "light")
        self.assertEqual(p_light["demand_score"], 15)
        self.assertEqual(p_light["recommended_ram_gb"], 4)
        self.assertEqual(p_light["source"], "mac_recommended")

        med_light_data = {
            "pc_requirements": {
                "recommended": "Memory: 8 GB RAM<br>Graphics: NVIDIA GTX 1060 6GB"
            }
        }
        p_ml = store_fetcher.parse_steam_requirements_profile(med_light_data)
        self.assertEqual(p_ml["demand_tier"], "medium_light")
        self.assertEqual(p_ml["demand_score"], 35)
        self.assertEqual(p_ml["source"], "pc_recommended")

        med_data = {
            "mac_requirements": {
                "minimum": "Memory: 16 GB RAM<br>Graphics: Apple M1 Pro or GTX 1070"
            }
        }
        p_med = store_fetcher.parse_steam_requirements_profile(med_data)
        self.assertEqual(p_med["demand_tier"], "medium")
        self.assertEqual(p_med["demand_score"], 58)
        self.assertEqual(p_med["source"], "mac_minimum")

        heavy_data = {
            "pc_requirements": {
                "recommended": "Memory: 16 GB RAM<br>Graphics: GeForce RTX 3060 / RX 6700 XT"
            }
        }
        p_heavy = store_fetcher.parse_steam_requirements_profile(heavy_data)
        self.assertEqual(p_heavy["demand_tier"], "heavy")
        self.assertEqual(p_heavy["demand_score"], 78)

        ultra_data = {
            "pc_requirements": {
                "recommended": "Memory: 32 GB RAM<br>Graphics: NVIDIA GeForce RTX 4080 or M3 Max"
            }
        }
        p_ultra = store_fetcher.parse_steam_requirements_profile(ultra_data)
        self.assertEqual(p_ultra["demand_tier"], "ultra")
        self.assertEqual(p_ultra["demand_score"], 95)

        self.assertEqual(store_fetcher.parse_steam_requirements_profile({})["demand_tier"], "unknown")

    def test_parse_legendary_info_json(self):
        payload = {
            "game": {
                "app_name": "b7c000",
                "title": "Sample Epic Mac",
                "asset_infos": {"Windows": {}, "Mac": {}},
            }
        }
        r = store_fetcher.parse_legendary_info_json(payload)
        self.assertTrue(r["ok"])
        self.assertTrue(r["mac_supported"])
        self.assertEqual(r["name"], "Sample Epic Mac")

    def test_build_fetch_commands_and_validation(self):
        c1 = store_fetcher.build_steam_fetch_command("depotdownloader", "2379780", "/tmp/dest", "alice")
        self.assertIn("-os", c1)
        self.assertIn("macos", c1)
        self.assertIn("-osarch", c1)
        self.assertIn("arm64", c1)

        c2 = store_fetcher.build_steam_fetch_command("steamcmd", "2379780", "/tmp/dest", "alice")
        self.assertIn("+@sSteamCmdForcePlatformType", c2)
        self.assertIn("macos", c2)

        c3 = store_fetcher.build_epic_fetch_command("MyApp", "/tmp/dest")
        self.assertEqual(c3[1:4], ["install", "--platform", "Mac"])

        with self.assertRaises(ValueError):
            store_fetcher.build_steam_fetch_command("depotdownloader", "123; rm -rf /", "/tmp/dest", "alice")
        with self.assertRaises(ValueError):
            store_fetcher.build_epic_fetch_command("../evil", "/tmp/dest")

    @unittest.skipUnless(platform.system() == "Darwin", "needs clang for arm64 vs x86_64 fixture")
    def test_verify_fetched_macos_app_detects_arm64_and_rejects_x86_only(self):
        tmp = tempfile.mkdtemp(prefix="mc_test_fetch_verify_")
        try:
            src = os.path.join(tmp, "m.c")
            with open(src, "w", encoding="utf-8") as f:
                f.write("int main(void) { return 0; }\n")

            # arm64 bundle -> ok=True
            d_arm = os.path.join(tmp, "arm_dir")
            app_arm = os.path.join(d_arm, "GameArm.app", "Contents", "MacOS")
            os.makedirs(app_arm, exist_ok=True)
            subprocess.run(["clang", "-arch", "arm64", src, "-o", os.path.join(app_arm, "GameArm")], check=True)
            with open(os.path.join(d_arm, "GameArm.app", "Contents", "Info.plist"), "wb") as f:
                plistlib.dump({"CFBundleExecutable": "GameArm", "CFBundleIdentifier": "com.test.arm"}, f)
            v1 = store_fetcher.verify_fetched_macos_app(d_arm)
            self.assertTrue(v1["ok"])
            self.assertEqual(v1["compatibility"], "arm64_native")

            # x86_64 only bundle -> ok=False
            d_x86 = os.path.join(tmp, "x86_dir")
            app_x86 = os.path.join(d_x86, "GameX86.app", "Contents", "MacOS")
            os.makedirs(app_x86, exist_ok=True)
            subprocess.run(["clang", "-arch", "x86_64", src, "-o", os.path.join(app_x86, "GameX86")], check=True)
            with open(os.path.join(d_x86, "GameX86.app", "Contents", "Info.plist"), "wb") as f:
                plistlib.dump({"CFBundleExecutable": "GameX86", "CFBundleIdentifier": "com.test.x86"}, f)
            v2 = store_fetcher.verify_fetched_macos_app(d_x86)
            self.assertFalse(v2["ok"])
            self.assertEqual(v2["compatibility"], "x86_64_only")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()

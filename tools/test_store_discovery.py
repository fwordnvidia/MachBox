import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import json
import os
import plistlib
import platform
import subprocess
import tempfile
import unittest
from pathlib import Path

import store_discovery


def _make_fake_app(app_dir: Path, exe_name: str, bid: str, ver: str, arch_mode: str = "arm64"):
    macos = app_dir / "Contents" / "MacOS"
    macos.mkdir(parents=True, exist_ok=True)
    plist = {
        "CFBundleExecutable": exe_name,
        "CFBundleIdentifier": bid,
        "CFBundleShortVersionString": ver,
        "CFBundleName": exe_name,
    }
    (app_dir / "Contents" / "Info.plist").write_bytes(plistlib.dumps(plist))
    exe_path = macos / exe_name
    if arch_mode == "arm64" and platform.system() == "Darwin":
        src = app_dir / "_tmp.c"
        src.write_text("int main(void) { return 0; }\n")
        subprocess.run(["clang", "-arch", "arm64", str(src), "-o", str(exe_path)], check=True)
        src.unlink()
    elif arch_mode == "universal" and platform.system() == "Darwin":
        src = app_dir / "_tmp.c"
        src.write_text("int main(void) { return 0; }\n")
        subprocess.run(["clang", "-arch", "arm64", "-arch", "x86_64", str(src), "-o", str(exe_path)], check=True)
        src.unlink()
    elif arch_mode == "x86_64" and platform.system() == "Darwin":
        src = app_dir / "_tmp.c"
        src.write_text("int main(void) { return 0; }\n")
        subprocess.run(["clang", "-arch", "x86_64", str(src), "-o", str(exe_path)], check=True)
        src.unlink()
    else:
        # Synthetic thin arm64 Mach-O header (0xFEEDFACF, cputype=0x0100000C)
        import struct
        exe_path.write_bytes(struct.pack("<8I", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0))


class StoreDiscoveryTests(unittest.TestCase):
    def test_vdf_parser_handles_bom_comments_and_escaped_quotes(self):
        vdf = (
            '\ufeff// Steam library manifest\n'
            '"libraryfolders"\n'
            '{\n'
            '\t"0"\n'
            '\t{\n'
            '\t\t"path"\t\t"/mnt/ExtDrive/自定义库/SteamLibrary"\n'
            '\t\t"label"\t\t"My \\"Main\\" Drive"\n'
            '\t}\n'
            '}\n'
        )
        parsed = store_discovery.parse_vdf(vdf)
        self.assertEqual(parsed["libraryfolders"]["0"]["path"], "/mnt/ExtDrive/自定义库/SteamLibrary")
        self.assertEqual(parsed["libraryfolders"]["0"]["label"], 'My "Main" Drive')

    def test_steam_and_epic_and_heroic_discovery_and_helper_ranking(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            # Non-ASCII library folder
            steam_root = td / "外置盘（Games）" / "SteamLibrary"
            steamapps = steam_root / "steamapps"
            common = steamapps / "common"
            cache = steam_root / "appcache" / "librarycache" / "1942280"
            steamapps.mkdir(parents=True)
            cache.mkdir(parents=True)
            (cache / "library_600x900.jpg").write_bytes(b"FAKEJPG")

            # Game 1: Brotato (universal) with GodotWorkshopUtility.app helper alongside it
            brotato_dir = common / "Brotato"
            _make_fake_app(brotato_dir / "GodotWorkshopUtility.app", "GodotWorkshopUtility", "com.test.util", "1.0", "arm64")
            _make_fake_app(brotato_dir / "Brotato.app", "Brotato", "com.test.brotato", "1.1.0", "universal")

            # Game 2: Intel-only game
            intel_dir = common / "OldMacGame"
            _make_fake_app(intel_dir / "OldMacGame.app", "OldMacGame", "com.test.old", "2.0", "x86_64")

            (steamapps / "libraryfolders.vdf").write_text(
                '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"' + str(steam_root) + '"\n\t}\n}\n',
                encoding="utf-8",
            )
            (steamapps / "appmanifest_1942280.acf").write_text(
                '"AppState"\n{\n\t"appid"\t"1942280"\n\t"name"\t"Brotato"\n\t"installdir"\t"Brotato"\n\t"SizeOnDisk"\t"425000000"\n}\n',
                encoding="utf-8",
            )
            (steamapps / "appmanifest_999999.acf").write_text(
                '"AppState"\n{\n\t"appid"\t"999999"\n\t"name"\t"Old Mac Game"\n\t"installdir"\t"OldMacGame"\n\t"SizeOnDisk"\t"120000000"\n}\n',
                encoding="utf-8",
            )

            # Epic Launcher .item + Heroic installed.json
            epic_root = td / "EpicGamesRoot"
            manifests_dir = epic_root / "Manifests"
            manifests_dir.mkdir(parents=True)
            epic_game_dir = td / "EpicInstalled" / "Celeste"
            _make_fake_app(epic_game_dir / "Celeste.app", "Celeste", "com.epic.celeste", "1.4.0", "arm64")
            (epic_game_dir / "cover.png").write_bytes(b"FAKEPNG")
            (manifests_dir / "Celeste.item").write_text(
                json.dumps({
                    "DisplayName": "Celeste",
                    "AppName": "CelesteMac",
                    "InstallLocation": str(epic_game_dir),
                    "LaunchExecutable": "Celeste.app",
                    "InstallSize": 987654321,
                    "AppVersionString": "1.4.0",
                }),
                encoding="utf-8",
            )

            heroic_dir = td / "HeroicInstalled" / "HadesHeroic"
            _make_fake_app(heroic_dir / "HadesHeroic.app", "HadesHeroic", "com.heroic.hades", "1.0", "arm64")
            (epic_root / "installed.json").write_text(
                json.dumps({
                    "HadesApp": {
                        "app_name": "HadesApp",
                        "title": "Hades Heroic",
                        "install_path": str(heroic_dir),
                        "install_size": 5000000000,
                        "version": "1.0",
                    }
                }),
                encoding="utf-8",
            )

            steam_games = store_discovery.discover_steam_games(extra_dirs=[str(steam_root)], include_defaults=False)
            by_name = {g["name"]: g for g in steam_games}
            self.assertIn("Brotato", by_name)
            self.assertIn("Old Mac Game", by_name)
            # Primary .app ranked above GodotWorkshopUtility.app
            self.assertTrue(by_name["Brotato"]["app_path"].endswith("Brotato.app"))
            self.assertTrue(by_name["Brotato"]["compatible"])
            self.assertEqual(by_name["Brotato"]["cover_path"], str(cache / "library_600x900.jpg"))
            if platform.system() == "Darwin":
                self.assertEqual(by_name["Brotato"]["compatibility"], "universal")
                self.assertEqual(by_name["Old Mac Game"]["compatibility"], "intel_only")
                self.assertFalse(by_name["Old Mac Game"]["compatible"])

            epic_games = store_discovery.discover_epic_games(extra_dirs=[str(epic_root)], include_defaults=False)
            en = {g["name"]: g for g in epic_games}
            self.assertIn("Celeste", en)
            self.assertEqual(en["Celeste"]["compatibility"], "native")
            self.assertEqual(en["Celeste"]["cover_path"], str(epic_game_dir / "cover.png"))
            self.assertIn("Hades Heroic", en)
            self.assertEqual(en["Hades Heroic"]["source"], "heroic")


if __name__ == "__main__":
    unittest.main()

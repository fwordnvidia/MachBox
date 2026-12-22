#!/usr/bin/env python3
"""Host-only automated verification suite for MachBox Steam Cloud, Workshop & Online Host."""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BRIDGE_CORE_H = ROOT / "tools" / "steam_bridge" / "steam_ugc_remote_core.h"
STEAM_CLOUD_M = ROOT / "container" / "steam_cloud_manager.m"
STEAM_WS_M = ROOT / "container" / "steam_workshop_ui.m"
STEAM_ONLINE_M = ROOT / "container" / "steam_online_host.m"
UNIFIED_HUD_M = ROOT / "container" / "unified_hud.m"
MAIN_M = ROOT / "container" / "main.m"
MADEIRA_MM = ROOT / "container" / "madeira_full_plugin.mm"


class SteamCloudWorkshopOnlineTests(unittest.TestCase):
    def test_native_c_ugc_and_remotecache_core(self) -> None:
        """Compile and run a host-native C test against steam_ugc_remote_core.h."""
        cc = shutil.which("clang") or shutil.which("cc") or shutil.which("gcc")
        self.assertTrue(cc, "C compiler missing")
        with tempfile.TemporaryDirectory(prefix="mb_steam_core_") as tmp:
            t = Path(tmp)
            ws_base = t / "steamapps" / "workshop"
            for i in range(4):
                d = ws_base / "content" / "2106840" / str(1001 + i)
                d.mkdir(parents=True, exist_ok=True)
                (d / "mod.bin").write_bytes(b"X" * (128 * (i + 1)))

            manifest = {
                "app_id": 2106840,
                "items": [
                    {
                        "id": 1001 + i,
                        "title": f"Mod {i+1}",
                        "enabled": i < 3,  # 3 enabled, 1 disabled
                        "installed": True,
                        "size_bytes": 128 * (i + 1),
                        "time_updated": 1700000000 + i,
                        "manifest_id": 9000 + i,
                    }
                    for i in range(4)
                ],
            }
            (ws_base / "machbox_workshop_manifest.json").write_text(json.dumps(manifest), encoding="utf-8")

            save_root = t / "steam_remote_storage" / "2106840"
            save_root.mkdir(parents=True, exist_ok=True)
            (save_root / "save1.dat").write_bytes(b"abc")

            harness = t / "core_test.c"
            exe = t / "core_test"
            harness.write_text(
                f"""
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "{BRIDGE_CORE_H}"

int main(void) {{
    char sha[41];
    mb_sha1_hex((const uint8_t *)"abc", 3, sha);
    assert(strcmp(sha, "a9993e364706816aba3e25717850c26c9cd0d89d") == 0);

    MBWorkshopItemEntry items[16];
    int n = mb_ugc_core_load("{ws_base}",
                             "C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\workshop\\\\content\\\\2106840",
                             2106840, items, 16);
    assert(n == 3);
    assert(items[0].id == 1001);
    assert(items[1].id == 1002);
    assert(items[2].id == 1003);
    assert(mb_ugc_core_find(items, n, 1001) != NULL);
    assert(mb_ugc_core_find(items, n, 1004) == NULL);
    assert(items[1].size_bytes == 256);
    assert(strstr(items[0].guest_dir, "2106840\\\\1001") != NULL);

    /* Fallback ACF test */
    remove("{ws_base}/machbox_workshop_manifest.json");
    FILE *af = fopen("{ws_base}/appworkshop_2106840.acf", "wb");
    assert(af != NULL);
    fputs("\\"AppWorkshop\\"\\n{{\\n\\t\\"WorkshopItemsInstalled\\"\\n\\t{{\\n\\t\\t\\"1001\\" {{ \\"size\\" \\"128\\" }}\\n\\t\\t\\"1003\\" {{ \\"size\\" \\"384\\" }}\\n\\t}}\\n}}\\n", af);
    fclose(af);
    n = mb_ugc_core_load("{ws_base}", "", 2106840, items, 16);
    assert(n == 2);
    assert(items[0].id == 1001 && items[1].id == 1003);

    /* remotecache.vdf writer test */
    assert(mb_rs_core_write_remotecache("{save_root}/", 2106840) == 1);
    FILE *rc = fopen("{save_root}/remotecache.vdf", "rb");
    assert(rc != NULL);
    char buf[4096] = {{0}};
    fread(buf, 1, sizeof(buf) - 1, rc);
    fclose(rc);
    assert(strstr(buf, "\\"save1.dat\\"") != NULL);
    assert(strstr(buf, "a9993e364706816aba3e25717850c26c9cd0d89d") != NULL);
    /* Must NOT list remotecache.vdf itself */
    assert(strstr(buf, "\\"remotecache.vdf\\"") == NULL);

    printf("CORE_TEST_OK\\n");
    return 0;
}}
""",
                encoding="utf-8",
            )
            res_cc = subprocess.run([cc, "-O2", "-Wall", "-Werror", str(harness), "-o", str(exe)],
                                    capture_output=True, text=True)
            self.assertEqual(res_cc.returncode, 0, res_cc.stderr)
            res_run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(res_run.returncode, 0, res_run.stderr)
            self.assertIn("CORE_TEST_OK", res_run.stdout)

    def test_cloud_workshop_online_contracts_in_objc(self) -> None:
        cloud = STEAM_CLOUD_M.read_text(encoding="utf-8")
        ws = STEAM_WS_M.read_text(encoding="utf-8")
        online = STEAM_ONLINE_M.read_text(encoding="utf-8")
        hud = UNIFIED_HUD_M.read_text(encoding="utf-8")
        main = MAIN_M.read_text(encoding="utf-8")
        madeira = MADEIRA_MM.read_text(encoding="utf-8")

        # Module 1: SaveVault pre-pull snapshot, 3.5s timeout, conflict policy, real byte-level execute FFI
        self.assertIn("pre_steam_cloud_pull", cloud)
        self.assertIn("MC_STEAM_CLOUD_CONFLICT_POLICY", cloud)
        self.assertIn("3500", cloud)
        self.assertIn("machbox_steam_cloud_plan_json", cloud)
        self.assertIn("machbox_steam_cloud_fetch_list_json", cloud)
        self.assertIn("machbox_steam_cloud_sync_execute_json", cloud)
        self.assertIn("activeSteamId64", cloud)
        self.assertIn("winePrefixDirForGameDir", cloud)
        self.assertNotIn('@"steam_id": @(0)', cloud)

        cloud_rs = (ROOT / "crates" / "machbox-core" / "src" / "steam" / "cloud.rs").read_text(encoding="utf-8")
        for sym in (
            "download_cloud_file_bytes",
            "upload_cloud_file_blocks",
            "execute_cloud_pull_with_snapshot",
            ".machbox_ufs_",
            "test_mock_http_cloud_upload_download_zip_and_snapshot_roundtrip",
        ):
            self.assertIn(sym, cloud_rs)

        # Module 2: Workshop dual entry points + ARM/x86 env injection + subscribed online merge
        self.assertIn("machbox_steam_workshop_local_json", ws)
        self.assertIn("machbox_steam_workshop_download_json", ws)
        self.assertIn("fetchSubscribedAndMerge", ws)
        self.assertIn("MACHBOX_WORKSHOP_CONTENT_DIR", main)
        self.assertIn("MACHBOX_WORKSHOP_ROOT", madeira)
        self.assertIn("MACHBOX_STEAM_REMOTE_STORAGE_ROOT", madeira)
        self.assertIn("onTapOpenWorkshop", hud)
        self.assertIn("MACHBOX_STEAM_ID", (ROOT / "tools" / "steam_bridge" / "steamclient64.c").read_text(encoding="utf-8"))

        # Module 3: OfflineBridge default, payload safety guard, steamwebhelper blocker, real CM friends
        self.assertIn("MCSteamRuntimeModeOfflineBridge = 0", (ROOT / "container" / "steam_online_host.h").read_text(encoding="utf-8"))
        self.assertIn("hasOnlineDockPayloadForPrefix", online)
        self.assertIn("machbox_steam_friends_list_json", online)
        # Ensure OnlineMadeiraDock NEVER sets MACHBOX_STEAM_BRIDGE_DISABLE before checking payload!
        payload_idx = online.find("hasOnlineDockPayloadForPrefix:prefixDir")
        disable_idx = online.find('setenv("MACHBOX_STEAM_BRIDGE_DISABLE", "1"')
        self.assertTrue(0 < payload_idx < disable_idx, "must guard OnlineMadeiraDock payload before disabling offline bridge")
        self.assertIn("steamwebhelper.exe", online)
        self.assertIn("GameOverlayRenderer64=disabled", online)
        self.assertIn("MADEIRA_BLOCK_STEAMWEBHELPER", online)
        self.assertIn("MCSteamOnlineHostTerminateSync", online)
        self.assertIn("MCSteamOnlineHostTerminateSync();", hud)
        self.assertIn("+connect_lobby", online)
        self.assertIn("MCSteamOnlineIncomingNotification", hud)
        self.assertIn("MC_STEAM_SUITE_SELFTEST", main)
        self.assertIn("MC_STEAM_SUITE_UI_SHOT", main)

        # Zero backdrop blur / UIVisualEffectView in all new Steam UI code (strip // comments first)
        for name, txt in (("steam_cloud_manager.m", cloud), ("steam_workshop_ui.m", ws), ("steam_online_host.m", online)):
            code_only = "\n".join(ln.split("//", 1)[0] for ln in txt.splitlines())
            self.assertNotIn("CABackdropLayer", code_only, name)
            self.assertNotIn("UIVisualEffectView", code_only, name)

    def test_desktop_mit_license_isolation(self) -> None:
        """Verify desktop/ contains 0 GPL Madeira / steam_bridge / madeira-dock references."""
        desktop_dir = ROOT / "desktop"
        leaks = []
        pattern = re.compile(r"upstream/madeira|libMadeiraEngine|steam_bridge|madeira-dock|\b(container|shim)/")
        for p in desktop_dir.rglob("*"):
            if not p.is_file():
                continue
            if any(part in ("target", "node_modules", ".git") for part in p.parts):
                continue
            if p.suffix not in (".rs", ".toml", ".js", ".html", ".json"):
                continue
            txt = p.read_text(encoding="utf-8", errors="ignore")
            if pattern.search(txt):
                leaks.append(str(p.relative_to(ROOT)))
        self.assertEqual(leaks, [], f"GPL/engine references leaked into MIT desktop/: {leaks}")


if __name__ == "__main__":
    unittest.main(verbosity=2)

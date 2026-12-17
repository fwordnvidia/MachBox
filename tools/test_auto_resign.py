#!/usr/bin/env python3
"""Host unit tests for tools/auto_resign.py and Companion /local/* Tauri endpoints."""
import json
import os
import plistlib
import shutil
import sys
import tempfile
import threading
import unittest
import urllib.request
from datetime import datetime, timedelta, timezone
from types import SimpleNamespace
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "companion"))

import auto_resign  # noqa: E402
import maccontainer_companion as companion  # noqa: E402


class AutoResignTests(unittest.TestCase):
    def test_inspect_cms_wrapped_mobileprovision_free_7day_with_iml(self):
        tmp = tempfile.mkdtemp(prefix="mc_test_prov_")
        try:
            created = datetime(2026, 12, 1, 0, 0, 0, tzinfo=timezone.utc)
            expires = created + timedelta(days=7)
            plist_data = {
                "Name": "iOS Team Provisioning Profile: com.example.maccontainer",
                "UUID": "11111111-2222-3333-4444-555555555555",
                "TeamIdentifier": ["ABCDE12345"],
                "TeamName": "Free Personal Team",
                "CreationDate": created,
                "ExpirationDate": expires,
                "ProvisionedDevices": ["00000000-0000000000000001"],
                "Entitlements": {
                    "application-identifier": "ABCDE12345.com.example.maccontainer",
                    "com.apple.developer.team-identifier": "ABCDE12345",
                    "com.apple.developer.kernel.increased-memory-limit": True,
                    "get-task-allow": True,
                },
            }
            xml_bytes = plistlib.dumps(plist_data)
            # Simulate CMS binary header & trailer around XML plist
            cms_blob = b"\x30\x82\x0a\x00FAKE_CMS_HEADER" + xml_bytes + b"\x00\x00FAKE_CMS_SIG_TRAILER"
            prof_path = os.path.join(tmp, "test.mobileprovision")
            with open(prof_path, "wb") as f:
                f.write(cms_blob)

            now_ts = (expires - timedelta(hours=30)).timestamp()
            info = auto_resign.inspect_mobileprovision(prof_path, now_ts=now_ts)
            self.assertTrue(info["ok"])
            self.assertTrue(info["is_free_account"])
            self.assertTrue(info["has_iml"])
            self.assertFalse(info["has_eva"])
            self.assertEqual(info["team_id"], "ABCDE12345")
            self.assertAlmostEqual(info["hours_remaining"], 30.0, places=1)
            self.assertFalse(info["expired"])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_evaluate_resign_due_usb_and_lan_policy(self):
        cfg = auto_resign.default_resign_config()
        cfg["renew_threshold_hours"] = 48.0

        ok_prof = {"ok": True, "hours_remaining": 120.0, "expired": False}
        r0 = auto_resign.evaluate_resign_due(cfg, ok_prof, usb_connected=True, lan_reachable=True)
        self.assertFalse(r0["due"])
        self.assertEqual(r0["urgency"], "ok")

        soon_prof = {"ok": True, "hours_remaining": 20.0, "expired": False}
        r1 = auto_resign.evaluate_resign_due(cfg, soon_prof, usb_connected=True, lan_reachable=True)
        self.assertTrue(r1["due"])
        self.assertEqual(r1["trigger"], "usb")

        r2 = auto_resign.evaluate_resign_due(cfg, soon_prof, usb_connected=False, lan_reachable=True)
        self.assertTrue(r2["due"])
        self.assertEqual(r2["trigger"], "lan")

        r3 = auto_resign.evaluate_resign_due(cfg, soon_prof, usb_connected=False, lan_reachable=False)
        self.assertFalse(r3["due"])
        self.assertEqual(r3["urgency"], "soon")

        cfg["enabled"] = False
        r4 = auto_resign.evaluate_resign_due(cfg, soon_prof, usb_connected=True, lan_reachable=True)
        self.assertFalse(r4["due"])
        self.assertEqual(r4["urgency"], "disabled")

    def test_companion_local_env_and_onboarding_endpoints(self):
        httpd = companion.create_companion_server(port=0)
        port = httpd.server_address[1]
        t = threading.Thread(target=httpd.serve_forever, daemon=True)
        t.start()
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/local/env", timeout=30) as resp:
                self.assertEqual(resp.headers.get("Access-Control-Allow-Origin"), "*")
                env = json.loads(resp.read().decode("utf-8"))
            self.assertTrue(env["ok"])
            self.assertIn("fetch_tools", env)
            self.assertIn("signing", env)
            self.assertIn("resign_config", env)

            with urllib.request.urlopen(f"http://127.0.0.1:{port}/local/onboarding-check", timeout=30) as resp:
                ob = json.loads(resp.read().decode("utf-8"))
            self.assertTrue(ob["ok"])
            self.assertIn("step1_usb_connected", ob)
            self.assertIn("step2_lan_trusted", ob)
            self.assertIn("step3_iml_granted", ob)
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_windows_pymobiledevice3_discovery_without_no_color_and_bt_sync(self):
        captured_cmds = []

        def fake_run(cmd, **kwargs):
            captured_cmds.append(list(cmd))
            if "usbmux" in cmd:
                payload = [{
                    "Identifier": "00000000-1111222233334444",
                    "ConnectionType": "USB",
                    "DeviceName": "Test iPhone",
                    "ProductType": "iPhone18,4",
                    "ProductVersion": "27.0",
                }]
                return SimpleNamespace(returncode=0, stdout=json.dumps(payload), stderr="")
            if "lockdown" in cmd:
                return SimpleNamespace(
                    returncode=0,
                    stdout=json.dumps({"BluetoothAddress": "AA:BB:CC:11:22:33", "WiFiAddress": "AA:BB:CC:44:55:66"}),
                    stderr="",
                )
            return SimpleNamespace(returncode=1, stdout="", stderr="")

        with mock.patch("auto_resign.platform.system", return_value="Windows"), \
             mock.patch("auto_resign.shutil.which", return_value=""), \
             mock.patch("auto_resign.importlib.util.find_spec", return_value=object()), \
             mock.patch("auto_resign.subprocess.run", side_effect=fake_run):
            devs = auto_resign.discover_usb_devices(timeout=4)
            backends = auto_resign.detect_signing_backends()

        self.assertTrue(backends["usb_tools"]["pymobiledevice3"])
        self.assertEqual(len(devs), 1)
        self.assertEqual(devs[0]["udid"], "00000000-1111222233334444")
        self.assertEqual(devs[0]["bluetooth_address"], "aa:bb:cc:11:22:33")
        for cmd in captured_cmds:
            self.assertNotIn("--no-color", cmd)

        # Sideloadly fallback window estimation using last_renew_at when no .mobileprovision is configured
        cfg = auto_resign.default_resign_config()
        cfg["backend"] = "sideloadly"
        cfg["last_renew_at"] = 1000
        due_soon = auto_resign.evaluate_resign_due(cfg, None, usb_connected=True, now_ts=1000 + 140 * 3600)
        self.assertTrue(due_soon["due"])
        self.assertEqual(due_soon["trigger"], "usb")

        # Auto-sync BT MAC from USB device to MachBox /api/config (matching product_type)
        companion._SYNCED_BOND_HOSTS.clear()
        with mock.patch.object(companion, "set_config", return_value={"ok": True}) as mock_cfg:
            lan_st = {"ok": True, "ns2_enabled": True, "ns2_bond_host": "", "hdr_telemetry": {"hw_machine": "iPhone18,4"}}
            synced = companion._maybe_auto_sync_bond_host("192.0.2.10:18420", lan_st, usb_devs=devs)
            self.assertEqual(synced, "aa:bb:cc:11:22:33")
            self.assertEqual(lan_st["ns2_bond_host"], "aa:bb:cc:11:22:33")
            mock_cfg.assert_called_once()

        # Cross-device guard: USB iPad must NOT overwrite LAN iPhone's ns2_bond_host
        ipad_usb = [{"udid": "00000000-9999888877776666", "name": "Test iPad", "product_type": "iPad14,5", "bluetooth_address": "11:22:33:44:55:66"}]
        with mock.patch.object(companion, "set_config", return_value={"ok": True}) as mock_cfg2:
            lan_iphone = {"ok": True, "ns2_enabled": True, "ns2_bond_host": "", "hdr_telemetry": {"hw_machine": "iPhone18,4"}}
            synced_wrong = companion._maybe_auto_sync_bond_host("192.0.2.10:18420", lan_iphone, usb_devs=ipad_usb)
            self.assertEqual(synced_wrong, "")
            mock_cfg2.assert_not_called()

    def test_resign_tick_does_not_pollute_last_renew_on_failure_or_sideloadly_popup(self):
        cfg = auto_resign.default_resign_config()
        cfg["backend"] = "sideloadly"
        cfg["last_renew_at"] = 1000
        # 1. Failed action must NOT update last_renew_at
        changed = auto_resign.apply_resign_tick_result(
            cfg, {"ok": False, "acted": True, "backend": "xcode", "error": "build failed"}, now_ts=500000
        )
        self.assertTrue(changed)
        self.assertEqual(cfg["last_renew_at"], 1000)
        self.assertEqual(cfg["last_status"], "build failed")

        # 2. Sideloadly GUI launch sets last_prompt_at throttle without faking last_renew_at
        auto_resign.apply_resign_tick_result(
            cfg, {"ok": True, "acted": True, "backend": "sideloadly"}, now_ts=1000 + 140 * 3600
        )
        self.assertEqual(cfg["last_renew_at"], 1000)
        self.assertEqual(cfg["last_prompt_at"], 1000 + 140 * 3600)
        throttled = auto_resign.evaluate_resign_due(cfg, None, usb_connected=True, now_ts=1000 + 141 * 3600)
        self.assertFalse(throttled["due"])
        self.assertEqual(throttled["urgency"], "soon")

        # 3. Real completed resign (lan_p12 / xcode / usb_ipa) updates last_renew_at and clears prompt throttle
        auto_resign.apply_resign_tick_result(
            cfg, {"ok": True, "acted": True, "backend": "lan_p12"}, now_ts=600000
        )
        self.assertEqual(cfg["last_renew_at"], 600000)
        self.assertNotIn("last_prompt_at", cfg)
        self.assertEqual(cfg["last_status"], "ok")

    def test_tauri_bundle_resources_include_all_companion_dependencies(self):
        tauri_conf = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "desktop", "src-tauri", "tauri.conf.json")
        with open(tauri_conf, encoding="utf-8") as f:
            conf = json.load(f)
        resources = conf.get("bundle", {}).get("resources", {})
        targets = set(resources.values())
        for required in (
            "VERSION",
            "tools/base_shims.json",
            "tools/compat_index.json.xz",
            "tools/ios_sdk_index.txt.xz",
            "tools/runners/RpgMakerHost",
            "tools/runners/FNAHost",
            "tools/runners/libsteam_api.dylib",
        ):
            self.assertIn(required, targets)
        self.assertFalse(any(t.endswith(".py") for t in targets), "Pure-Rust Desktop bundle should not require .py files")
        conf_dir = os.path.dirname(tauri_conf)
        for rel_src in resources.keys():
            self.assertTrue(os.path.exists(os.path.join(conf_dir, rel_src)), f"Missing Tauri bundled file: {rel_src}")


if __name__ == "__main__":
    unittest.main()

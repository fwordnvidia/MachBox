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
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/local/env", timeout=5) as resp:
                self.assertEqual(resp.headers.get("Access-Control-Allow-Origin"), "*")
                env = json.loads(resp.read().decode("utf-8"))
            self.assertTrue(env["ok"])
            self.assertIn("fetch_tools", env)
            self.assertIn("signing", env)
            self.assertIn("resign_config", env)

            with urllib.request.urlopen(f"http://127.0.0.1:{port}/local/onboarding-check", timeout=5) as resp:
                ob = json.loads(resp.read().decode("utf-8"))
            self.assertTrue(ob["ok"])
            self.assertIn("step1_usb_connected", ob)
            self.assertIn("step2_lan_trusted", ob)
            self.assertIn("step3_iml_granted", ob)
        finally:
            httpd.shutdown()
            httpd.server_close()


if __name__ == "__main__":
    unittest.main()

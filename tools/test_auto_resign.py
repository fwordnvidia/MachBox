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


class MachBoxDualAccountAutoResignTests(unittest.TestCase):
    def setUp(self):
        import machbox_auto_resign as mbar
        self.mbar = mbar
        self.config = mbar.load_json(os.path.join(HERE, "signing_targets.json"))

    def test_reversed_dual_account_routing(self):
        # Device-level defaults: ipad/appletv -> kurosaki (KJQFM9Q4R2); iphone -> iphone_new (HKB7798C37)
        self.assertEqual(self.mbar.resolve_default_team_for_device("ipad", self.config)["team_id"], "KJQFM9Q4R2")
        self.assertEqual(self.mbar.resolve_default_team_for_device("appletv", self.config)["team_id"], "KJQFM9Q4R2")
        self.assertEqual(self.mbar.resolve_default_team_for_device("iphone", self.config)["team_id"], "HKB7798C37")

        by_id = {t["id"]: t for t in self.config["targets"]}
        self.assertEqual(by_id["ipad_machbox"]["team_id"], "KJQFM9Q4R2")
        self.assertEqual(by_id["ipad_machbox"]["bundle_id"], "com.kurosaki.macprobe")
        self.assertEqual(by_id["appletv_tvplayer"]["team_id"], "KJQFM9Q4R2")
        self.assertEqual(by_id["appletv_tvplayer"]["bundle_id"], "com.yourname.tvplayer.KJQFM9Q4R2")
        self.assertEqual(by_id["iphone_machbox"]["team_id"], "HKB7798C37")
        self.assertEqual(by_id["iphone_machbox"]["bundle_id"], "com.kurosaki.macprobe.hkb7798c37")
        self.assertEqual(by_id["iphone_s2arm"]["team_id"], "HKB7798C37")
        self.assertEqual(by_id["iphone_s2arm"]["bundle_id"], "io.s2arm.games.hkb7798c37")

    def test_cms_expiration_and_84h_renewal_window(self):
        tmp = tempfile.mkdtemp(prefix="mc_dual_prov_")
        try:
            created = datetime(2026, 12, 22, 0, 0, 0, tzinfo=timezone.utc)
            expires = created + timedelta(days=7)
            pl = {
                "Name": "iOS Team Provisioning Profile: com.kurosaki.macprobe",
                "UUID": "aaaa-bbbb",
                "TeamIdentifier": ["KJQFM9Q4R2"],
                "CreationDate": created,
                "ExpirationDate": expires,
                "ProvisionedDevices": ["00008112-0016094934DA201E"],
                "DeveloperCertificates": [b"dummy-cert-bytes"],
                "Entitlements": {
                    "application-identifier": "KJQFM9Q4R2.com.kurosaki.macprobe",
                    "com.apple.developer.kernel.increased-memory-limit": True,
                },
            }
            prof = os.path.join(tmp, "p.mobileprovision")
            with open(prof, "wb") as f:
                f.write(b"\x30\x82FAKE" + plistlib.dumps(pl) + b"SIG")

            import hashlib
            cert_sha1 = hashlib.sha1(b"dummy-cert-bytes").hexdigest().upper()
            info_fresh = self.mbar.inspect_profile(prof, now_ts=(expires - timedelta(hours=100)).timestamp())
            self.assertTrue(info_fresh["ok"])
            self.assertIn(cert_sha1, info_fresh["cert_sha1s"])

            tgt = {"id": "ipad_machbox", "team_id": "KJQFM9Q4R2", "process_match": "MacContainer", "runner_dylibs": ["a.dylib"]}
            prev = {"last_cert_sha1": cert_sha1}
            ev_fresh = self.mbar.evaluate_target_action(tgt, info_fresh, cert_sha1, prev, process_running=False)
            self.assertEqual(ev_fresh["action"], "skip_fresh")
            self.assertFalse(ev_fresh["need_dylib_resign"])

            # <= 84h triggers renew without dylib re-upload when cert unchanged
            info_due = self.mbar.inspect_profile(prof, now_ts=(expires - timedelta(hours=72)).timestamp())
            ev_due = self.mbar.evaluate_target_action(tgt, info_due, cert_sha1, prev, process_running=False)
            self.assertEqual(ev_due["action"], "renew")
            self.assertFalse(ev_due["need_dylib_resign"])

            # Active process defers when > 12h left, renews when <= 12h left or forced
            ev_defer = self.mbar.evaluate_target_action(tgt, info_due, cert_sha1, prev, process_running=True)
            self.assertEqual(ev_defer["action"], "defer_active")
            info_urgent = self.mbar.inspect_profile(prof, now_ts=(expires - timedelta(hours=8)).timestamp())
            ev_urgent = self.mbar.evaluate_target_action(tgt, info_urgent, cert_sha1, prev, process_running=True)
            self.assertEqual(ev_urgent["action"], "renew")
            ev_force = self.mbar.evaluate_target_action(tgt, info_due, cert_sha1, prev, process_running=True, force=True)
            self.assertEqual(ev_force["action"], "renew")

            # Cert rotation forces dylib resign
            other_sha1 = "F" * 40
            ev_rot = self.mbar.evaluate_target_action(tgt, info_fresh, other_sha1, prev, process_running=False)
            self.assertEqual(ev_rot["action"], "renew")
            self.assertTrue(ev_rot["need_dylib_resign"])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_vpn_immune_physical_gateway_and_arp_parser(self):
        ns = (
            "Internet:\n"
            "Destination        Gateway            Flags               Netif Expire\n"
            "default            link#33            UCSg                utun8\n"
            "default            192.168.50.1       UGScIg                en0\n"
            "default            192.168.50.1       UGScIg                en1\n"
            "default            link#30            UCSIg           bridge100\n"
        )
        gws = self.mbar.parse_physical_gateways(ns)
        self.assertEqual(gws, [
            {"interface": "en0", "gateway_ip": "192.168.50.1"},
            {"interface": "en1", "gateway_ip": "192.168.50.1"},
        ])
        arp_out = "? (192.168.50.1) at 58:ea:1f:99:23:10 on en0 ifscope [ethernet]\n"
        self.assertEqual(self.mbar.parse_arp_mac(arp_out, "192.168.50.1"), "58:ea:1f:99:23:10")
        # Single-digit octet padding
        arp_pad = "? (192.168.50.1) at 8:a:f:99:23:1 on en0 ifscope [ethernet]\n"
        self.assertEqual(self.mbar.parse_arp_mac(arp_pad, "192.168.50.1"), "08:0a:0f:99:23:01")
        # EUI-64 fallback when VPN hides arp entry
        summary = "  Router : 192.168.50.1\n  RouterAdvertisement : from fe80::5aea:1fff:fe99:2310, length 104\n"
        self.assertEqual(self.mbar.parse_eui64_mac_from_summary(summary, "192.168.50.1"), "58:ea:1f:99:23:10")

    def test_make_profile_tvos_and_cache_isolation(self):
        with open(os.path.join(HERE, "make_profile.sh"), encoding="utf-8") as f:
            txt = f.read()
        self.assertIn("PLATFORM", txt)
        self.assertIn("SDKROOT: appletvos", txt)
        self.assertIn('TARGETED_DEVICE_FAMILY: "3"', txt)
        self.assertIn("${TEAM}_${UDID}_${BID}.mobileprovision", txt)
        self.assertIn("EFF_NO_IML=1", txt)


if __name__ == "__main__":
    unittest.main()

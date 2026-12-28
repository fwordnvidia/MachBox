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
        self.assertIn("com.apple.developer.kernel.increased-memory-limit", by_id["iphone_s2arm"]["entitlements"])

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
        self.assertIn('print("ok")', txt)
        self.assertIn("rm -rf dd", txt)

    def test_build_launchd_plist_contains_required_env_vars(self):
        pl = self.mbar.build_launchd_plist()
        env = pl["EnvironmentVariables"]
        for key in ("HOME", "USER", "LOGNAME", "DEVELOPER_DIR", "PATH"):
            self.assertIn(key, env)
            self.assertTrue(env[key], f"{key} should be non-empty")
        self.assertEqual(env["DEVELOPER_DIR"], "/Applications/Xcode.app/Contents/Developer")

    def test_sanitize_free_team_entitlements_strips_disallowed_keys(self):
        raw = {
            "application-identifier": "OLDTEAM.io.s2arm.games",
            "com.apple.developer.team-identifier": "OLDTEAM",
            "aps-environment": "development",
            "com.apple.security.application-groups": ["group.io.s2arm.shared"],
            "com.apple.developer.icloud-container-identifiers": ["iCloud.io.s2arm"],
            "com.apple.developer.associated-domains": ["applinks:example.com"],
            "com.apple.developer.kernel.increased-memory-limit": True,
        }
        out = self.mbar.sanitize_free_team_entitlements(raw, "HKB7798C37", "io.s2arm.games.hkb7798c37")
        self.assertEqual(out["application-identifier"], "HKB7798C37.io.s2arm.games.hkb7798c37")
        self.assertEqual(out["com.apple.developer.team-identifier"], "HKB7798C37")
        self.assertTrue(out["get-task-allow"])
        self.assertTrue(out["com.apple.developer.kernel.increased-memory-limit"])
        for forbidden in (
            "aps-environment",
            "com.apple.security.application-groups",
            "com.apple.developer.icloud-container-identifiers",
            "com.apple.developer.associated-domains",
        ):
            self.assertNotIn(forbidden, out)

    def test_resign_app_strips_plugins_and_signs_nested_dylibs_with_zero_entitlements(self):
        tmp = tempfile.mkdtemp(prefix="mc_s2arm_resign_")
        try:
            app = os.path.join(tmp, "S2Arm.app")
            os.makedirs(os.path.join(app, "PlugIns", "S2ArmWidget.appex"))
            os.makedirs(os.path.join(app, "Frameworks", "Foo.framework"))
            os.makedirs(os.path.join(app, "onphone", "s2a_py", "prebuilt", "dsx"))
            os.makedirs(os.path.join(app, "onphone", "s2a_py", "prebuilt", "spvc"))
            for rel in (
                os.path.join("Frameworks", "Foo.framework", "Foo"),
                os.path.join("onphone", "s2a_py", "prebuilt", "dsx", "libdsx.dylib"),
                os.path.join("onphone", "s2a_py", "prebuilt", "spvc", "libspvc_cli.dylib"),
                os.path.join("onphone", "s2a_py", "mod.so"),
            ):
                with open(os.path.join(app, rel), "wb") as f:
                    f.write(b"\x00")
            with open(os.path.join(app, "Info.plist"), "wb") as f:
                f.write(plistlib.dumps({"CFBundleIdentifier": "io.s2arm.games.hkb7798c37"}))

            prof_pl = {
                "TeamIdentifier": ["HKB7798C37"],
                "Entitlements": {
                    "application-identifier": "HKB7798C37.io.s2arm.games.hkb7798c37",
                    "com.apple.developer.team-identifier": "HKB7798C37",
                    "aps-environment": "development",
                    "com.apple.security.application-groups": ["group.bad"],
                    "get-task-allow": True,
                },
            }
            prof = os.path.join(tmp, "test.mobileprovision")
            with open(prof, "wb") as f:
                f.write(plistlib.dumps(prof_pl))

            calls = []
            saved_ent = {}

            def fake_check_output(cmd, **kwargs):
                if cmd[:2] == ["security", "cms"]:
                    return plistlib.dumps(prof_pl)
                raise AssertionError(f"unexpected check_output: {cmd}")

            def fake_run(cmd, **kwargs):
                calls.append(list(cmd))
                if "--entitlements" in cmd:
                    ent_file = cmd[cmd.index("--entitlements") + 1]
                    with open(ent_file, "rb") as ef:
                        saved_ent.update(plistlib.loads(ef.read()))
                return SimpleNamespace(returncode=0, stdout="", stderr="")

            sha1 = "A44C1AD69700F29D211DAD4831C5D2F4410575CA"
            with mock.patch("machbox_auto_resign.subprocess.check_output", side_effect=fake_check_output), \
                 mock.patch("machbox_auto_resign.subprocess.run", side_effect=fake_run):
                self.mbar._resign_app_bundle_in_place(
                    self.mbar.Path(app),
                    self.mbar.Path(prof),
                    sha1,
                    strip_plugins=True,
                    bundle_id="io.s2arm.games.hkb7798c37",
                    team_id="HKB7798C37",
                )

            self.assertFalse(os.path.exists(os.path.join(app, "PlugIns")))
            self.assertTrue(os.path.isfile(os.path.join(app, "embedded.mobileprovision")))
            nested_calls = [c for c in calls if c[0] == "codesign" and "--force" in c and c[-1] != app]
            self.assertGreaterEqual(len(nested_calls), 4)
            for nc in nested_calls:
                self.assertIn(sha1, nc)
                self.assertNotIn("--entitlements", nc)
            nested_targets = [c[-1] for c in nested_calls]
            self.assertTrue(any(t.endswith("libdsx.dylib") for t in nested_targets))
            self.assertTrue(any(t.endswith("libspvc_cli.dylib") for t in nested_targets))
            self.assertTrue(any(t.endswith("mod.so") for t in nested_targets))
            self.assertTrue(any(t.endswith("Foo.framework") for t in nested_targets))
            # Outer app signed with sanitized entitlements and verified --deep --strict
            self.assertNotIn("aps-environment", saved_ent)
            self.assertNotIn("com.apple.security.application-groups", saved_ent)
            self.assertEqual(saved_ent["application-identifier"], "HKB7798C37.io.s2arm.games.hkb7798c37")
            self.assertEqual(calls[-1], ["codesign", "--verify", "--deep", "--strict", app])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_three_slot_guard_swaps_only_sibling_and_refuses_unrelated_apps(self):
        tmp = tempfile.mkdtemp(prefix="mc_slot_guard_")
        try:
            cmds = []

            def fake_run(cmd, **kwargs):
                cmds.append(list(cmd))
                if "copy" in cmd and "from" in cmd:
                    dst = cmd[cmd.index("--destination") + 1]
                    os.makedirs(dst, exist_ok=True)
                    with open(os.path.join(dst, "save.dat"), "wb") as f:
                        f.write(b"ok")
                return SimpleNamespace(returncode=0, stdout="", stderr="")

            installed_with_old = [
                {"bundleIdentifier": "com.kurosaki.macprobe"},
                {"bundleIdentifier": "io.s2arm.games.kjqfm9q4r2"},
                {"bundleIdentifier": "com.kurosaki.civ6dlc"},
            ]
            bdir = self.mbar.prepare_free_device_slot_for_install(
                "00008150-000A3C960178401C",
                "io.s2arm.games.hkb7798c37",
                family_prefix="io.s2arm.games.",
                installed_apps=installed_with_old,
                backup_root=self.mbar.Path(tmp),
                run_cmd=fake_run,
            )
            self.assertIsNotNone(bdir)
            self.assertTrue(any("uninstall" in c and "io.s2arm.games.kjqfm9q4r2" in c for c in cmds))
            self.assertFalse(any("com.kurosaki.macprobe" in c for c in cmds))
            self.assertFalse(any("com.kurosaki.civ6dlc" in c for c in cmds))
            for c in cmds:
                self.assertNotIn("--remove-existing-content", c)

            # Refuse when 3 unrelated apps occupy all slots
            installed_unrelated = [
                {"bundleIdentifier": "com.kurosaki.macprobe"},
                {"bundleIdentifier": "com.example.other"},
                {"bundleIdentifier": "com.kurosaki.civ6dlc"},
            ]
            with self.assertRaises(RuntimeError):
                self.mbar.prepare_free_device_slot_for_install(
                    "00008150-000A3C960178401C",
                    "io.s2arm.games.hkb7798c37",
                    family_prefix="io.s2arm.games.",
                    installed_apps=installed_unrelated,
                    backup_root=self.mbar.Path(tmp),
                    run_cmd=fake_run,
                )
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_renew_target_does_not_uninstall_old_s2arm_when_resign_fails(self):
        tmp = tempfile.mkdtemp(prefix="mc_s2arm_fail_")
        try:
            fake_app = os.path.join(tmp, "S2Arm.app")
            os.makedirs(fake_app)
            with open(os.path.join(fake_app, "Info.plist"), "wb") as f:
                f.write(plistlib.dumps({"CFBundleIdentifier": "io.s2arm.games"}))
            tgt = {
                "id": "iphone_s2arm",
                "team_id": "HKB7798C37",
                "udid": "00008150-000A3C960178401C",
                "bundle_id": "io.s2arm.games.hkb7798c37",
                "app_type": "s2arm",
                "app_path": fake_app,
                "ipa_path": "",
                "platform": "ios",
                "entitlements": [],
            }
            cert = {"sha1": "A" * 40, "presign_cn": "TEST"}
            with mock.patch("machbox_auto_resign._refresh_profile", return_value=self.mbar.Path(tmp) / "p.mobileprovision"), \
                 mock.patch("machbox_auto_resign.inspect_profile", return_value={"ok": True, "expiration": "", "hours_remaining": 168.0}), \
                 mock.patch("machbox_auto_resign._resign_app_bundle_in_place", side_effect=RuntimeError("codesign failed")), \
                 mock.patch("machbox_auto_resign.prepare_free_device_slot_for_install") as mock_slot, \
                 mock.patch("machbox_auto_resign.subprocess.run", return_value=SimpleNamespace(returncode=0)):
                with self.assertRaises(RuntimeError):
                    self.mbar.renew_target(tgt, cert, need_dylib_resign=False)
                mock_slot.assert_not_called()
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_xcode_reauth_error_detection_cooldown_and_status_banner(self):
        self.assertTrue(self.mbar.is_xcode_reauth_error("DVTDeveloperAccountCredentialsError Code=0 missing Xcode-Username"))
        self.assertTrue(self.mbar.is_xcode_reauth_error("error: No Accounts: Add a new account in Accounts settings."))
        self.assertFalse(self.mbar.is_xcode_reauth_error("network timeout"))
        state = {}
        with mock.patch("machbox_auto_resign.subprocess.run") as mock_run:
            self.assertTrue(self.mbar.maybe_notify_reauth_needed("HKB7798C37", state, now_ts=1000.0))
            self.assertFalse(self.mbar.maybe_notify_reauth_needed("HKB7798C37", state, now_ts=1000.0 + 3600.0))
            self.assertTrue(self.mbar.maybe_notify_reauth_needed("HKB7798C37", state, now_ts=1000.0 + 7 * 3600.0))
            self.assertEqual(mock_run.call_count, 2)

        import io
        from contextlib import redirect_stdout
        buf = io.StringIO()
        with mock.patch("machbox_auto_resign.detect_home_lan", return_value={"ok": True, "reason": "matched", "gateways": []}), \
             mock.patch("machbox_auto_resign.discover_signing_identities", return_value={"by_team": {}, "valid_identities": [], "xcode_teams": {}}), \
             mock.patch("machbox_auto_resign.list_online_devices", return_value={}), \
             redirect_stdout(buf):
            self.mbar.show_status(self.config, state)
        self.assertIn("XCODE_ACCOUNT_REAUTH_NEEDED (HKB7798C37)", buf.getvalue())

    def test_find_cached_profile_scans_multiple_dirs_and_matches_cert(self):
        tmp = tempfile.mkdtemp(prefix="mc_prof_scan_")
        try:
            d1 = self.mbar.Path(tmp) / "d1"
            d2 = self.mbar.Path(tmp) / "d2"
            d1.mkdir()
            d2.mkdir()
            expires_old = datetime.now(timezone.utc) + timedelta(hours=24)
            expires_new = datetime.now(timezone.utc) + timedelta(hours=150)
            cert_bytes = b"matching-cert"
            import hashlib
            cert_sha1 = hashlib.sha1(cert_bytes).hexdigest().upper()

            def write_prof(folder, name, exp, cert=cert_bytes, team="HKB7798C37", bid="io.s2arm.games.hkb7798c37"):
                pl = {
                    "TeamIdentifier": [team],
                    "ProvisionedDevices": ["00008150-000A3C960178401C"],
                    "DeveloperCertificates": [cert],
                    "ExpirationDate": exp,
                    "Entitlements": {"application-identifier": f"{team}.{bid}"},
                }
                p = folder / name
                p.write_bytes(b"\x30\x82FAKE" + plistlib.dumps(pl) + b"SIG")
                return p

            write_prof(d1, "old.mobileprovision", expires_old)
            write_prof(d1, "wrong_cert.mobileprovision", expires_new, cert=b"other")
            expected = write_prof(d2, "best.mobileprovision", expires_new)
            tgt = {
                "team_id": "HKB7798C37",
                "udid": "00008150-000A3C960178401C",
                "bundle_id": "io.s2arm.games.hkb7798c37",
            }
            found = self.mbar.find_cached_profile(tgt, cert_sha1=cert_sha1, search_dirs=[d1, d2])
            self.assertEqual(found, expected)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_force_first_install_resigns_dylibs_and_unchanged_cert_skips(self):
        tgt = {
            "id": "iphone_machbox",
            "team_id": "HKB7798C37",
            "process_match": "MacContainer",
            "runner_dylibs": ["libBloodborneEngine.dylib"],
        }
        sha1 = "A" * 40
        ev_first = self.mbar.evaluate_target_action(tgt, None, sha1, prev_state={}, process_running=False, force=True)
        self.assertEqual(ev_first["action"], "renew")
        self.assertTrue(ev_first["need_dylib_resign"])

        ev_same = self.mbar.evaluate_target_action(
            tgt, None, sha1, prev_state={"last_cert_sha1": sha1}, process_running=False, force=True
        )
        self.assertEqual(ev_same["action"], "renew")
        self.assertFalse(ev_same["need_dylib_resign"])

    def test_status_falls_back_when_prev_tmp_profile_missing(self):
        import io
        from contextlib import redirect_stdout
        tmp = tempfile.mkdtemp(prefix="mc_missing_tmp_prof_")
        try:
            expires = datetime.now(timezone.utc) + timedelta(hours=150)
            cert_bytes = b"fallback-cert"
            import hashlib
            cert_sha1 = hashlib.sha1(cert_bytes).hexdigest().upper()
            pl = {
                "TeamIdentifier": ["HKB7798C37"],
                "ProvisionedDevices": ["00008150-000A3C960178401C"],
                "DeveloperCertificates": [cert_bytes],
                "ExpirationDate": expires,
                "Entitlements": {"application-identifier": "HKB7798C37.io.s2arm.games.hkb7798c37"},
            }
            cached = self.mbar.Path(tmp) / "cached.mobileprovision"
            cached.write_bytes(b"\x30\x82FAKE" + plistlib.dumps(pl) + b"SIG")

            state = {
                "targets": {
                    "iphone_s2arm": {
                        "last_cert_sha1": cert_sha1,
                        "profile_path": os.path.join(tmp, "does_not_exist.mobileprovision"),
                    }
                }
            }
            buf = io.StringIO()
            with mock.patch("machbox_auto_resign.detect_home_lan", return_value={"ok": True, "reason": "matched", "gateways": []}), \
                 mock.patch("machbox_auto_resign.discover_signing_identities", return_value={"by_team": {"HKB7798C37": [{"sha1": cert_sha1, "presign_cn": "T"}]}, "valid_identities": [], "xcode_teams": {}}), \
                 mock.patch("machbox_auto_resign.list_online_devices", return_value={"00008150-000A3C960178401C": {"reachable": True, "transport_type": "localNetwork"}}), \
                 mock.patch("machbox_auto_resign.find_cached_profile", return_value=cached) as mock_find, \
                 redirect_stdout(buf):
                self.mbar.show_status(self.config, state)
            self.assertTrue(mock_find.called)
            out = buf.getvalue()
            self.assertIn("iphone_s2arm", out)
            self.assertIn("skip_fresh", out)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_log_deduplicates_when_stdout_is_same_file_as_log_path(self):
        tmp = tempfile.mkdtemp(prefix="mc_log_dedup_")
        try:
            log_file = self.mbar.Path(tmp) / "auto_resign.log"
            with open(log_file, "w+", encoding="utf-8") as f:
                orig_stdout = sys.stdout
                try:
                    sys.stdout = f
                    self.mbar.log("hello-once", log_path=log_file)
                finally:
                    sys.stdout = orig_stdout
            lines = log_file.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(lines), 1)
            self.assertIn("hello-once", lines[0])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_resolve_latest_s2arm_source_prefers_newest_container_or_ipa(self):
        tmp = tempfile.mkdtemp(prefix="mc_s2arm_latest_")
        try:
            lib = self.mbar.Path(tmp)
            old_app = lib / ".container-old" / "S2Arm.app"
            new_app = lib / ".container-new" / "S2Arm.app"
            ipa = lib / "S2Arm.ipa"
            for app, ts in ((old_app, 1000.0), (new_app, 2000.0)):
                app.mkdir(parents=True)
                info = app / "Info.plist"
                info.write_bytes(plistlib.dumps({"CFBundleIdentifier": "io.s2arm.games"}))
                os.utime(info, (ts, ts))
                os.utime(app, (ts, ts))
            ipa.write_bytes(b"PK\x03\x04")
            os.utime(ipa, (1500.0, 1500.0))

            picked_app, picked_ipa = self.mbar._resolve_latest_s2arm_source(old_app, ipa)
            self.assertEqual(picked_app, new_app)
            self.assertIsNone(picked_ipa)

            os.utime(ipa, (3000.0, 3000.0))
            picked_app2, picked_ipa2 = self.mbar._resolve_latest_s2arm_source(old_app, ipa)
            self.assertIsNone(picked_app2)
            self.assertEqual(picked_ipa2, ipa)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_build_s2arm_program_catalogues_schema_and_team(self):
        tmp = tempfile.mkdtemp(prefix="mc_s2arm_cat_")
        try:
            signed_dir = self.mbar.Path(tmp)
            game_dir = signed_dir / "Games" / "01001F5010DFA000"
            game_dir.mkdir(parents=True)
            (game_dir / "icon.jpg").write_bytes(b"ico")
            (game_dir / "banner.jpg").write_bytes(b"ban")
            meta = {
                "name": "宝可梦传说 阿尔宙斯",
                "display_version": "1.1.1",
                "host_abi": 1,
                "chain": "0be3f28548fd",
                "rewriter_id": "d92fc78a8c5913b3",
                "packed_by_version": "v0.8.3",
                "packed_by_build": "a5b58e457",
            }
            new_sha = "abcd1234ef567890" * 4
            mac_cat, dev_cat, vdir = self.mbar._build_s2arm_program_catalogues(
                "01001f5010dfa000", meta, signed_dir, new_sha, "HKB7798C37"
            )
            self.assertEqual(vdir, "v-abcd1234ef567890-s2arm")
            self.assertNotIn("dir", mac_cat)
            self.assertEqual(mac_cat["title_id"], "01001F5010DFA000")
            self.assertEqual(mac_cat["team"], "HKB7798C37")
            self.assertEqual(mac_cat["image"], "S2AImages-01001F5010DFA000.dylib")
            self.assertEqual(mac_cat["image_sha256"], new_sha)
            self.assertEqual(mac_cat["icon"], "Games/01001F5010DFA000/icon.jpg")
            self.assertEqual(mac_cat["banner"], "Games/01001F5010DFA000/banner.jpg")
            self.assertEqual(dev_cat["dir"], vdir)
            self.assertEqual(list(dev_cat.keys())[0], "dir")
            self.assertEqual(dev_cat["team"], "HKB7798C37")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_resolve_installed_machbox_target_avoids_4th_slot_collision(self):
        base_tgt = next(t for t in self.config["targets"] if t["id"] == "iphone_machbox")
        installed_old = [
            {"bundleIdentifier": "com.kurosaki.macprobe"},
            {"bundleIdentifier": "io.s2arm.games.hkb7798c37"},
            {"bundleIdentifier": "com.kurosaki.civ6dlc"},
        ]
        adapted_old = self.mbar.resolve_installed_machbox_target(base_tgt, installed_old, self.config)
        self.assertEqual(adapted_old["bundle_id"], "com.kurosaki.macprobe")
        self.assertEqual(adapted_old["helper_bundle_id"], "com.kurosaki.macprobe.jithelper")
        self.assertEqual(adapted_old["team_id"], "KJQFM9Q4R2")

        installed_new = [
            {"bundleIdentifier": "com.kurosaki.macprobe.hkb7798c37"},
            {"bundleIdentifier": "io.s2arm.games.hkb7798c37"},
            {"bundleIdentifier": "com.kurosaki.civ6dlc"},
        ]
        adapted_new = self.mbar.resolve_installed_machbox_target(base_tgt, installed_new, self.config)
        self.assertEqual(adapted_new["bundle_id"], "com.kurosaki.macprobe.hkb7798c37")
        self.assertEqual(adapted_new["team_id"], "HKB7798C37")

        # When configured target is configured as old bundle ID while new team bundle is installed
        old_cfg_tgt = dict(base_tgt, bundle_id="com.kurosaki.macprobe", team_id="KJQFM9Q4R2", team_key="kurosaki")
        adapted_rev = self.mbar.resolve_installed_machbox_target(old_cfg_tgt, installed_new, self.config)
        self.assertEqual(adapted_rev["bundle_id"], "com.kurosaki.macprobe.hkb7798c37")
        self.assertEqual(adapted_rev["helper_bundle_id"], "com.kurosaki.macprobe.hkb7798c37.jithelper")
        self.assertEqual(adapted_rev["team_id"], "HKB7798C37")

    def test_is_valid_app_bundle_and_locked_device_skips_defer(self):
        tmp = tempfile.mkdtemp(prefix="mc_app_valid_")
        try:
            app = self.mbar.Path(tmp) / "TVPlayer.app"
            app.mkdir()
            self.assertFalse(self.mbar._is_valid_app_bundle(app, "TVPlayer"))
            (app / "Info.plist").write_bytes(b"plist")
            self.assertFalse(self.mbar._is_valid_app_bundle(app, "TVPlayer"))
            (app / "TVPlayer").write_bytes(b"bin")
            self.assertTrue(self.mbar._is_valid_app_bundle(app, "TVPlayer"))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

        locked_out = "Current device lock state:\n• passcodeRequired: true\n" + json.dumps(
            {"result": {"passcodeRequired": True, "unlockedSinceBoot": True}}
        )
        unlocked_out = "Current device lock state:\n• passcodeRequired: false\n" + json.dumps(
            {"result": {"passcodeRequired": False, "unlockedSinceBoot": True}}
        )
        with mock.patch("machbox_auto_resign.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout=locked_out, stderr="")):
            self.assertTrue(self.mbar.is_device_locked("UDID"))
        with mock.patch("machbox_auto_resign.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout=unlocked_out, stderr="")):
            self.assertFalse(self.mbar.is_device_locked("UDID"))
        with mock.patch("machbox_auto_resign.is_device_locked", return_value=True), \
             mock.patch("machbox_auto_resign.subprocess.run") as mock_procs:
            self.assertFalse(self.mbar.is_target_process_running("UDID", "MacContainer"))
            mock_procs.assert_not_called()

    def test_multi_target_parsing_and_run_now_filtering(self):
        import io
        from contextlib import redirect_stderr

        known = [t["id"] for t in self.config["targets"]]
        self.assertIsNone(self.mbar.parse_target_args(None, known))
        self.assertIsNone(self.mbar.parse_target_args([["", " , "]], known))
        self.assertEqual(
            self.mbar.parse_target_args([["ipad_machbox"], ["iphone_machbox"]], known),
            ["ipad_machbox", "iphone_machbox"],
        )
        self.assertEqual(
            self.mbar.parse_target_args([["ipad_machbox", "iphone_machbox"]], known),
            ["ipad_machbox", "iphone_machbox"],
        )
        self.assertEqual(
            self.mbar.parse_target_args([["ipad_machbox,iphone_machbox"]], known),
            ["ipad_machbox", "iphone_machbox"],
        )
        self.assertEqual(
            self.mbar.parse_target_args(
                [[" iphone_machbox, , ipad_machbox "], ["iphone_machbox", "appletv_tvplayer"]],
                known,
            ),
            ["iphone_machbox", "ipad_machbox", "appletv_tvplayer"],
        )
        with self.assertRaisesRegex(ValueError, "unknown target"):
            self.mbar.parse_target_args([["ipad_machbox", "no_such_target"]], known)

        # CLI forms through main()
        tmp = tempfile.mkdtemp(prefix="mc_multi_tgt_")
        try:
            state_path = self.mbar.Path(tmp) / "state.json"
            for argv, expected in (
                (["--state", str(state_path), "--dry-run", "--target", "ipad_machbox", "--target", "iphone_machbox"],
                 ["ipad_machbox", "iphone_machbox"]),
                (["--state", str(state_path), "--dry-run", "--target", "ipad_machbox", "iphone_machbox"],
                 ["ipad_machbox", "iphone_machbox"]),
                (["--state", str(state_path), "--dry-run", "--target", "ipad_machbox,iphone_machbox"],
                 ["ipad_machbox", "iphone_machbox"]),
                (["--state", str(state_path), "--dry-run", "--target", "ipad_machbox, iphone_machbox", "--target", "ipad_machbox"],
                 ["ipad_machbox", "iphone_machbox"]),
            ):
                with mock.patch("machbox_auto_resign.run_now", return_value=0) as mock_run_now:
                    rc = self.mbar.main(argv)
                self.assertEqual(rc, 0)
                self.assertEqual(mock_run_now.call_args.kwargs["only_target"], expected)
                self.assertFalse(mock_run_now.call_args.kwargs["allow_cached_profile_on_reauth"])

            # Default omitted -> None (all targets)
            with mock.patch("machbox_auto_resign.run_now", return_value=0) as mock_run_now:
                self.assertEqual(self.mbar.main(["--state", str(state_path), "--dry-run"]), 0)
                self.assertIsNone(mock_run_now.call_args.kwargs["only_target"])

            # Invalid target -> exit code 2 and clear stderr message
            err_buf = io.StringIO()
            with redirect_stderr(err_buf):
                rc_bad = self.mbar.main(["--state", str(state_path), "--dry-run", "--target", "bad_target"])
            self.assertEqual(rc_bad, 2)
            self.assertIn("unknown target", err_buf.getvalue())
            self.assertIn("bad_target", err_buf.getvalue())

            # run_now() filters execution to selected targets only
            seen_targets = []
            all_devs = {
                t["udid"]: {"reachable": True, "transport_type": "localNetwork"}
                for t in self.config["targets"]
            }

            def fake_renew(tgt, cert_rec, need_dylib_resign, dry_run=False, config=None, allow_cached_profile_on_reauth=False):
                seen_targets.append(tgt["id"])
                return {
                    "ok": True,
                    "dry_run": dry_run,
                    "target": tgt["id"],
                    "team": tgt["team_id"],
                    "cert_sha1": cert_rec["sha1"],
                }

            ids = {
                "by_team": {
                    "KJQFM9Q4R2": [{"sha1": "A" * 40, "presign_cn": "K"}],
                    "HKB7798C37": [{"sha1": "B" * 40, "presign_cn": "H"}],
                },
                "valid_identities": [],
                "xcode_teams": {},
            }
            with mock.patch("machbox_auto_resign.detect_home_lan", return_value={"ok": True, "reason": "matched", "gateways": []}), \
                 mock.patch("machbox_auto_resign.discover_signing_identities", return_value=ids), \
                 mock.patch("machbox_auto_resign.list_online_devices", return_value=all_devs), \
                 mock.patch("machbox_auto_resign.find_cached_profile", return_value=None), \
                 mock.patch("machbox_auto_resign.is_target_process_running", return_value=False), \
                 mock.patch("machbox_auto_resign.renew_target", side_effect=fake_renew):
                rc = self.mbar.run_now(
                    self.config,
                    {"targets": {}},
                    only_target=["iphone_machbox", "ipad_machbox"],
                    dry_run=True,
                    state_path=state_path,
                )
            self.assertEqual(rc, 0)
            self.assertEqual(set(seen_targets), {"ipad_machbox", "iphone_machbox"})
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_make_profile_restore_traps_on_signals_and_failure(self):
        import subprocess as sp

        script_path = os.path.join(HERE, "make_profile.sh")
        with open(script_path, encoding="utf-8") as f:
            txt = f.read()
        self.assertIn("RESTORED=0", txt)
        self.assertIn("trap 'on_signal 130' INT", txt)
        self.assertIn("trap 'on_signal 143' TERM", txt)
        self.assertIn("trap 'on_signal 129' HUP", txt)
        self.assertIn("trap 'cleanup_on_exit' EXIT", txt)

        def run_case(mode):
            tmp = tempfile.mkdtemp(prefix=f"mc_mp_trap_{mode}_")
            try:
                fake_home = os.path.join(tmp, "home")
                fake_bin = os.path.join(tmp, "bin")
                fake_tmp = os.path.join(tmp, "tmp")
                fake_out = os.path.join(tmp, "out")
                prof_dir = os.path.join(fake_home, "Library", "Developer", "Xcode", "UserData", "Provisioning Profiles")
                os.makedirs(prof_dir)
                os.makedirs(fake_bin)
                os.makedirs(fake_tmp)

                orig_prof = os.path.join(prof_dir, "existing.mobileprovision")
                orig_pl = {
                    "TeamIdentifier": ["TESTTEAM01"],
                    "Entitlements": {"application-identifier": "TESTTEAM01.com.example.app"},
                }
                orig_bytes = plistlib.dumps(orig_pl)
                with open(orig_prof, "wb") as f:
                    f.write(orig_bytes)

                # Stub xcodegen, plutil, security, and xcodebuild so real Apple tools/profiles are never touched.
                def write_stub(name, body):
                    p = os.path.join(fake_bin, name)
                    with open(p, "w", encoding="utf-8") as f:
                        f.write("#!/bin/bash\n" + body + "\n")
                    os.chmod(p, 0o755)

                write_stub("xcodegen", "exit 0")
                write_stub("plutil", "cat")
                write_stub("security", 'cat "$4"')
                if mode == "fail":
                    write_stub("xcodebuild", "echo 'error: No Accounts: Add a new account in Accounts settings.'; exit 65")
                elif mode == "INT":
                    write_stub("xcodebuild", "kill -INT $PPID; exit 0")
                elif mode == "TERM":
                    write_stub("xcodebuild", "kill -TERM $PPID; exit 0")
                elif mode == "HUP":
                    write_stub("xcodebuild", "kill -HUP $PPID; exit 0")
                elif mode == "success":
                    new_bytes = plistlib.dumps({
                        "TeamIdentifier": ["TESTTEAM01"],
                        "CreationDate": datetime(2026, 12, 28, 0, 0, 0, tzinfo=timezone.utc),
                        "ExpirationDate": datetime(2027, 1, 4, 0, 0, 0, tzinfo=timezone.utc),
                        "Entitlements": {
                            "application-identifier": "TESTTEAM01.com.example.app",
                            "com.apple.developer.kernel.increased-memory-limit": True,
                        },
                    })
                    new_src = os.path.join(tmp, "fresh.mobileprovision")
                    with open(new_src, "wb") as f:
                        f.write(new_bytes)
                    write_stub(
                        "xcodebuild",
                        f'mkdir -p dd/Build/Products/Debug-iphoneos/App.app && cp "{new_src}" dd/Build/Products/Debug-iphoneos/App.app/embedded.mobileprovision',
                    )

                env = os.environ.copy()
                env["HOME"] = fake_home
                env["TMPDIR"] = fake_tmp
                env["T"] = fake_out
                env["UDID"] = "FAKE-UDID-1234"
                env["TEAM"] = "TESTTEAM01"
                env["PLATFORM"] = "ios"
                env["PATH"] = f"{fake_bin}:{env.get('PATH', '')}"

                # Reset SIGHUP to SIG_DFL via exec wrapper so POSIX non-interactive bash honors trap on HUP
                # even when the parent runner inherits SIGHUP as SIG_IGN.
                proc = sp.run(
                    [
                        sys.executable,
                        "-c",
                        (
                            "import os, signal, sys; "
                            "signal.signal(signal.SIGHUP, signal.SIG_DFL); "
                            "os.execvp('bash', ['bash', *sys.argv[1:]])"
                        ),
                        script_path,
                        "com.example.app",
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                bak_leftovers = [n for n in os.listdir(fake_tmp) if n.startswith("profile_bak_")]
                self.assertEqual(bak_leftovers, [], f"mode={mode} left BAK_DIR behind: {bak_leftovers}")

                if mode == "success":
                    self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                    self.assertFalse(os.path.exists(orig_prof), "success should not overwrite/restore moved-aside old profile")
                    cached = os.path.join(fake_out, "profiles", "TESTTEAM01_FAKE-UDID-1234_com.example.app.mobileprovision")
                    compat = os.path.join(fake_out, "profiles", "com.example.app.mobileprovision")
                    self.assertTrue(os.path.isfile(cached))
                    self.assertTrue(os.path.isfile(compat))
                else:
                    expected_rc = {"fail": 1, "INT": 130, "TERM": 143, "HUP": 129}[mode]
                    self.assertEqual(proc.returncode, expected_rc, f"mode={mode} rc={proc.returncode} out={proc.stdout} err={proc.stderr}")
                    self.assertTrue(os.path.isfile(orig_prof), f"mode={mode} did not restore original profile")
                    with open(orig_prof, "rb") as f:
                        self.assertEqual(f.read(), orig_bytes)
            finally:
                shutil.rmtree(tmp, ignore_errors=True)

        for m in ("fail", "INT", "TERM", "HUP", "success"):
            run_case(m)

    def test_allow_cached_profile_on_reauth_flag_behavior(self):
        import io
        from contextlib import redirect_stdout

        # LaunchAgent plist must leave the flag off by default
        self.assertNotIn("--allow-cached-profile-on-reauth", self.mbar.build_launchd_plist()["ProgramArguments"])

        tmp = tempfile.mkdtemp(prefix="mc_reauth_fb_")
        try:
            cached_prof = self.mbar.Path(tmp) / "cached.mobileprovision"
            cached_prof.write_bytes(b"dummy")
            tgt = {
                "id": "appletv_tvplayer",
                "team_id": "KJQFM9Q4R2",
                "udid": "00008110-0011223344556677",
                "bundle_id": "com.yourname.tvplayer.KJQFM9Q4R2",
                "app_type": "freedom_player",
                "platform": "tvos",
                "repo_path": tmp,
                "entitlements": [],
            }
            cert = {"sha1": "A" * 40, "presign_cn": "K"}
            reauth_err = self.mbar.XcodeReauthRequiredError("KJQFM9Q4R2", "No Accounts: Add a new account")

            # 1. Default (False) fails loudly with XcodeReauthRequiredError
            with mock.patch("machbox_auto_resign._refresh_profile", side_effect=reauth_err), \
                 mock.patch("machbox_auto_resign._is_valid_app_bundle", return_value=True), \
                 mock.patch("machbox_auto_resign._resign_app_bundle_in_place") as mock_resign, \
                 mock.patch("machbox_auto_resign.subprocess.run"):
                with self.assertRaises(self.mbar.XcodeReauthRequiredError):
                    self.mbar.renew_target(tgt, cert, need_dylib_resign=False)
                mock_resign.assert_not_called()

            # 2. Enabled (True) + hours_remaining > 1.0 falls back and logs XCODE_ACCOUNT_REAUTH_NEEDED
            out_buf = io.StringIO()
            with mock.patch("machbox_auto_resign._refresh_profile", side_effect=reauth_err), \
                 mock.patch("machbox_auto_resign.find_cached_profile", return_value=cached_prof), \
                 mock.patch("machbox_auto_resign.inspect_profile", return_value={
                     "ok": True, "team_id": "KJQFM9Q4R2", "cert_sha1s": ["A" * 40],
                     "hours_remaining": 12.5, "expiration": "2026-12-30T00:00:00+00:00",
                 }), \
                 mock.patch("machbox_auto_resign._is_valid_app_bundle", return_value=True), \
                 mock.patch("machbox_auto_resign._resign_app_bundle_in_place") as mock_resign, \
                 mock.patch("machbox_auto_resign.subprocess.run", return_value=SimpleNamespace(returncode=0)), \
                 redirect_stdout(out_buf):
                res = self.mbar.renew_target(
                    tgt, cert, need_dylib_resign=False, allow_cached_profile_on_reauth=True
                )
            self.assertTrue(res["ok"])
            self.assertTrue(res["reauth_fallback_used"])
            self.assertEqual(res["profile_path"], str(cached_prof))
            self.assertIn("XCODE_ACCOUNT_REAUTH_NEEDED", out_buf.getvalue())
            mock_resign.assert_called_once()

            # 3. Enabled (True) + hours_remaining <= 1.0 still fails with XcodeReauthRequiredError
            for rem in (1.0, 0.5, -2.0):
                out_buf_exp = io.StringIO()
                with mock.patch("machbox_auto_resign._refresh_profile", side_effect=reauth_err), \
                     mock.patch("machbox_auto_resign.find_cached_profile", return_value=cached_prof), \
                     mock.patch("machbox_auto_resign.inspect_profile", return_value={
                         "ok": True, "team_id": "KJQFM9Q4R2", "cert_sha1s": ["A" * 40],
                         "hours_remaining": rem, "expiration": "",
                     }), \
                     mock.patch("machbox_auto_resign._resign_app_bundle_in_place") as mock_resign, \
                     redirect_stdout(out_buf_exp):
                    with self.assertRaises(self.mbar.XcodeReauthRequiredError):
                        self.mbar.renew_target(
                            tgt, cert, need_dylib_resign=False, allow_cached_profile_on_reauth=True
                        )
                self.assertIn("XCODE_ACCOUNT_REAUTH_NEEDED", out_buf_exp.getvalue())
                mock_resign.assert_not_called()

            # 4. Enabled (True) + no cached profile still fails with XcodeReauthRequiredError
            with mock.patch("machbox_auto_resign._refresh_profile", side_effect=reauth_err), \
                 mock.patch("machbox_auto_resign.find_cached_profile", return_value=None):
                with self.assertRaises(self.mbar.XcodeReauthRequiredError):
                    self.mbar.renew_target(
                        tgt, cert, need_dylib_resign=False, allow_cached_profile_on_reauth=True
                    )

            # 5. run_now keeps reauth_needed set (does not clear it) when fallback was used
            state_path = self.mbar.Path(tmp) / "state.json"
            state = {"targets": {}}
            devs = {tgt["udid"]: {"reachable": True, "transport_type": "localNetwork"}}
            ids = {"by_team": {"KJQFM9Q4R2": [cert]}, "valid_identities": [], "xcode_teams": {}}
            cfg = {**self.config, "targets": [tgt]}
            with mock.patch("machbox_auto_resign.detect_home_lan", return_value={"ok": True, "reason": "matched", "gateways": []}), \
                 mock.patch("machbox_auto_resign.discover_signing_identities", return_value=ids), \
                 mock.patch("machbox_auto_resign.list_online_devices", return_value=devs), \
                 mock.patch("machbox_auto_resign.find_cached_profile", return_value=cached_prof), \
                 mock.patch("machbox_auto_resign.inspect_profile", return_value={
                     "ok": True, "team_id": "KJQFM9Q4R2", "cert_sha1s": ["A" * 40],
                     "hours_remaining": 20.0, "expiration": "2026-12-30T00:00:00+00:00",
                 }), \
                 mock.patch("machbox_auto_resign.is_target_process_running", return_value=False), \
                 mock.patch("machbox_auto_resign._refresh_profile", side_effect=reauth_err), \
                 mock.patch("machbox_auto_resign._is_valid_app_bundle", return_value=True), \
                 mock.patch("machbox_auto_resign._resign_app_bundle_in_place"), \
                 mock.patch("machbox_auto_resign.subprocess.run", return_value=SimpleNamespace(returncode=0)):
                rc = self.mbar.run_now(
                    cfg,
                    state,
                    allow_cached_profile_on_reauth=True,
                    state_path=state_path,
                )
            self.assertEqual(rc, 0)
            self.assertIn("KJQFM9Q4R2", state.get("reauth_needed") or {})

            # 6. CLI flag plumbing
            with mock.patch("machbox_auto_resign.run_now", return_value=0) as mock_run_now:
                self.assertEqual(
                    self.mbar.main(["--state", str(state_path), "--run-now", "--allow-cached-profile-on-reauth"]),
                    0,
                )
                self.assertTrue(mock_run_now.call_args.kwargs["allow_cached_profile_on_reauth"])
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()

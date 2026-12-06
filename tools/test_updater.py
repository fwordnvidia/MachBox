#!/usr/bin/env python3
"""Unit tests for dual-channel updater logic and Companion loopback update endpoints."""
import http.server
import json
import os
import socketserver
import sys
import tempfile
import threading
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
COMPANION_DIR = os.path.abspath(os.path.join(HERE, "..", "companion"))
sys.path.insert(0, HERE)
sys.path.insert(0, COMPANION_DIR)

import maccontainer_companion as companion  # noqa: E402
import updater  # noqa: E402


SAMPLE_RELEASES = [
    {
        "tag_name": "v0.1.0",
        "name": "v0.1.0 Stable",
        "prerelease": False,
        "draft": False,
        "published_at": "2026-12-05T10:00:00Z",
        "html_url": "https://github.com/fwordnvidia/macos-game-to-ios/releases/tag/v0.1.0",
        "body": "Initial release",
        "assets": [],
    },
    {
        "tag_name": "v0.2.1",
        "name": "MatchBox v0.2.1 (Stable)",
        "prerelease": False,
        "draft": False,
        "published_at": "2026-12-06T04:00:00Z",
        "html_url": "https://github.com/fwordnvidia/macos-game-to-ios/releases/tag/v0.2.1",
        "body": "Stable release notes",
        "assets": [
            {"name": "MatchBox-iPad.ipa", "size": 1000, "browser_download_url": "https://example.invalid/MatchBox-iPad.ipa"},
            {"name": "MatchBox-iPhone.ipa", "size": 900, "browser_download_url": "https://example.invalid/MatchBox-iPhone.ipa"},
            {"name": "MatchBox.Desktop_0.2.1_aarch64.dmg", "size": 2000, "browser_download_url": "https://example.invalid/MatchBox.dmg"},
            {"name": "MatchBox.Desktop_0.2.1_x64-setup.exe", "size": 2500, "browser_download_url": "https://example.invalid/MatchBox.exe"},
        ],
    },
    {
        "tag_name": "v0.3.0-beta.1",
        "name": "MatchBox v0.3.0-beta.1 (Early Access)",
        "prerelease": True,
        "draft": False,
        "published_at": "2026-12-06T04:30:00Z",
        "html_url": "https://github.com/fwordnvidia/macos-game-to-ios/releases/tag/v0.3.0-beta.1",
        "body": "Spatial Audio + Haptics + Deband early access",
        "assets": [
            {"name": "MatchBox-iPad.ipa", "size": 1200, "browser_download_url": "https://example.invalid/MatchBox-iPad-beta.ipa"},
            {"name": "MatchBox-Companion.zip", "size": 500, "browser_download_url": "https://example.invalid/MatchBox-Companion.zip"},
        ],
    },
    {
        "tag_name": "v0.4.0-draft",
        "name": "Draft",
        "prerelease": False,
        "draft": True,
        "assets": [],
    },
]


class UpdaterTests(unittest.TestCase):
    def test_version_ordering_and_prerelease_precedence(self):
        self.assertTrue(updater.is_newer("0.2.1", "0.2.0"))
        self.assertTrue(updater.is_newer("0.2.1", "0.2.1-beta.1"))
        self.assertFalse(updater.is_newer("0.2.1-beta.1", "0.2.1"))
        self.assertTrue(updater.is_newer("0.3.0-beta.2", "0.3.0-beta.1"))
        self.assertTrue(updater.is_newer("0.3.0-beta.1", "0.2.1"))
        self.assertFalse(updater.is_newer("0.2.1", "0.2.1"))

    def test_dual_channel_selection_and_asset_mapping(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = os.path.join(td, "update_config.json")

            st_res = updater.check_for_updates(
                channel="stable",
                current_version="0.2.0",
                releases_override=SAMPLE_RELEASES,
                config_path=cfg_path,
            )
            self.assertTrue(st_res["ok"])
            self.assertEqual(st_res["latest_tag"], "v0.2.1")
            self.assertFalse(st_res["is_prerelease"])
            self.assertTrue(st_res["update_available"])
            self.assertEqual(st_res["assets"]["ipad_ipa"]["name"], "MatchBox-iPad.ipa")
            self.assertEqual(st_res["assets"]["macos_dmg"]["name"], "MatchBox.Desktop_0.2.1_aarch64.dmg")
            self.assertEqual(st_res["assets"]["windows_installer"]["name"], "MatchBox.Desktop_0.2.1_x64-setup.exe")

            # On stable channel with 0.2.1, v0.3.0-beta.1 is ignored
            st_cur = updater.check_for_updates(
                channel="stable",
                current_version="0.2.1",
                releases_override=SAMPLE_RELEASES,
                config_path=cfg_path,
            )
            self.assertEqual(st_cur["latest_tag"], "v0.2.1")
            self.assertFalse(st_cur["update_available"])

            # Switching to beta channel discovers v0.3.0-beta.1
            beta_res = updater.check_for_updates(
                channel="beta",
                current_version="0.2.1",
                releases_override=SAMPLE_RELEASES,
                config_path=cfg_path,
            )
            self.assertEqual(beta_res["latest_tag"], "v0.3.0-beta.1")
            self.assertTrue(beta_res["is_prerelease"])
            self.assertTrue(beta_res["update_available"])

    def test_config_persistence_and_streamed_download(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = os.path.join(td, "cfg", "update.json")
            saved = updater.save_update_config({"channel": "beta", "auto_check": False, "skipped_version": "0.3.0-beta.1"}, config_path=cfg_path)
            self.assertEqual(saved["channel"], "beta")
            self.assertFalse(saved["auto_check"])
            loaded = updater.load_update_config(config_path=cfg_path)
            self.assertEqual(loaded["skipped_version"], "0.3.0-beta.1")

            payload = b"PK\x03\x04MockMatchBoxIPA" * 128

            class Handler(http.server.BaseHTTPRequestHandler):
                def do_GET(self):
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)

                def log_message(self, *args):
                    pass

            srv = socketserver.TCPServer(("127.0.0.1", 0), Handler)
            port = srv.server_address[1]
            t = threading.Thread(target=srv.serve_forever, daemon=True)
            t.start()
            try:
                dl_dir = os.path.join(td, "downloads")
                res = updater.download_update_asset(
                    f"http://127.0.0.1:{port}/MatchBox-iPad.ipa",
                    dest_dir=dl_dir,
                )
                self.assertTrue(res["ok"])
                self.assertEqual(res["size"], len(payload))
                self.assertTrue(os.path.isfile(res["path"]))
                with open(res["path"], "rb") as f:
                    self.assertEqual(f.read(), payload)
            finally:
                srv.shutdown()
                srv.server_close()

    def test_companion_update_config_roundtrip(self):
        with tempfile.TemporaryDirectory() as td:
            cfg_path = os.path.join(td, "upd.json")
            orig_fn = companion.updater._default_config_path
            companion.updater._default_config_path = lambda: cfg_path
            try:
                srv = companion.create_companion_server(0)
                port = srv.server_address[1]
                t = threading.Thread(target=srv.serve_forever, daemon=True)
                t.start()
                try:
                    import urllib.request
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/local/update/config") as r:
                        data = json.loads(r.read().decode("utf-8"))
                    self.assertTrue(data["ok"])
                    self.assertEqual(data["app_name"], "MatchBox")

                    req = urllib.request.Request(
                        f"http://127.0.0.1:{port}/local/update/config",
                        data=json.dumps({"channel": "beta", "auto_check": True}).encode("utf-8"),
                        headers={"Content-Type": "application/json"},
                        method="POST",
                    )
                    with urllib.request.urlopen(req) as r:
                        res = json.loads(r.read().decode("utf-8"))
                    self.assertTrue(res["ok"])
                    self.assertEqual(res["config"]["channel"], "beta")
                finally:
                    srv.shutdown()
                    srv.server_close()
            finally:
                companion.updater._default_config_path = orig_fn


if __name__ == "__main__":
    unittest.main()

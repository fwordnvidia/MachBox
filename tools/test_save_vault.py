#!/usr/bin/env python3
"""Unit and integration tests for tools/save_vault.py and Companion /local/saves/* routes."""
import base64
import http.server
import io
import json
import os
import shutil
import socketserver
import sys
import tempfile
import threading
import unittest
import urllib.parse
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "companion"))

import save_vault  # noqa: E402
import maccontainer_companion as companion  # noqa: E402


def _make_zip_bytes(entries):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for rel, data in entries.items():
            zf.writestr(rel, data)
    return buf.getvalue()


class SaveVaultTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="mc_test_vault_")
        self.vault_dir = os.path.join(self.tmp, "vault")
        self.pc_dir = os.path.join(self.tmp, "pc_saves", "hades_ii")
        self.userdata_dir = os.path.join(self.tmp, "steam_userdata")
        os.makedirs(self.vault_dir, exist_ok=True)
        os.makedirs(self.pc_dir, exist_ok=True)
        self._old_env = {
            "MACHBOX_SAVE_VAULT_DIR": os.environ.get("MACHBOX_SAVE_VAULT_DIR"),
            "MACHBOX_STEAM_USERDATA": os.environ.get("MACHBOX_STEAM_USERDATA"),
        }
        os.environ["MACHBOX_SAVE_VAULT_DIR"] = self.vault_dir
        os.environ["MACHBOX_STEAM_USERDATA"] = self.userdata_dir

        # Write realistic initial PC saves (>1KB so size-drop check exercises)
        with open(os.path.join(self.pc_dir, "Profile1.sav"), "wb") as f:
            f.write(b"MASTER_PC_SAVE_" + b"X" * 2048)
        with open(os.path.join(self.pc_dir, "settings.json"), "w", encoding="utf-8") as f:
            json.dump({"difficulty": "hell", "hours": 85}, f)
        with open(os.path.join(self.pc_dir, "pc_only_config.ini"), "w", encoding="utf-8") as f:
            f.write("fullscreen=1\n")

        save_vault.register_custom_game(
            game_id="custom_hades_ii",
            name="Hades II",
            pc_save_dir=self.pc_dir,
            ios_rel_path="Library/Application Support/Supergiant Games/Hades II",
            store="steam",
            process_names=["Hades II"],
            steam_appid="1145350",
        )

    def tearDown(self):
        for k, v in self._old_env.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_steam_userdata_discovery_and_remotecache_vdf(self):
        app_dir = os.path.join(self.userdata_dir, "12345678", "999999")
        remote_dir = os.path.join(app_dir, "remote")
        os.makedirs(remote_dir, exist_ok=True)
        with open(os.path.join(remote_dir, "slot0.sav"), "wb") as f:
            f.write(b"STEAMCLOUD" * 50)
        vdf_text = """"999999"
{
\t"ChangeNumber"\t"42"
\t"slot0.sav"
\t{
\t\t"size"\t"500"
\t\t"syncstate"\t"1"
\t}
}
"""
        with open(os.path.join(app_dir, "remotecache.vdf"), "w", encoding="utf-8") as f:
            f.write(vdf_text)

        games = save_vault.discover_save_games()
        by_id = {g["game_id"]: g for g in games}
        self.assertIn("custom_hades_ii", by_id)
        self.assertIn("steam_999999", by_id)
        rc = by_id["steam_999999"]["remotecache"]
        self.assertTrue(rc["has_remotecache"])
        self.assertEqual(rc["change_number"], "42")
        self.assertEqual(len(rc["files"]), 1)
        self.assertFalse(rc["pending_sync"])

    def test_snapshot_lock_rolling_prune_and_undoable_rollback(self):
        save_vault.save_config({"max_snapshots": 3})

        # First snapshot becomes initial_pc_master and auto-locked
        r1 = save_vault.create_snapshot("custom_hades_ii", reason="manual_backup")
        self.assertTrue(r1["ok"])
        s1 = r1["snapshot"]
        self.assertEqual(s1["reason"], "initial_pc_master")
        self.assertTrue(s1["locked"])

        # Modify PC save 4 times -> unlocked snapshots should prune to max_snapshots=3, while locked s1 stays
        created_ids = []
        for idx in range(1, 5):
            with open(os.path.join(self.pc_dir, "Profile1.sav"), "wb") as f:
                f.write(f"V{idx}_SAVE_".encode("utf-8") + b"Y" * 2048)
            r = save_vault.create_snapshot("custom_hades_ii", reason="manual_backup", note=f"gen {idx}")
            self.assertTrue(r["ok"])
            created_ids.append(r["snapshot"]["snapshot_id"])

        snaps = save_vault.list_snapshots("custom_hades_ii")
        ids = {s["snapshot_id"] for s in snaps}
        self.assertIn(s1["snapshot_id"], ids)  # locked master preserved!
        unlocked = [s for s in snaps if not s.get("locked")]
        self.assertEqual(len(unlocked), 3)

        # Running process guard blocks rollback
        blocked_rb = save_vault.rollback_to_snapshot(
            "custom_hades_ii", s1["snapshot_id"], process_checker=lambda _: True
        )
        self.assertFalse(blocked_rb["ok"])
        self.assertTrue(blocked_rb["blocked"])

        # Perform actual rollback back to initial_pc_master (v4 currently on disk)
        rb = save_vault.rollback_to_snapshot(
            "custom_hades_ii", s1["snapshot_id"], process_checker=lambda _: False
        )
        self.assertTrue(rb["ok"])
        self.assertIsNotNone(rb["pre_rollback_backup"])
        self.assertEqual(rb["pre_rollback_backup"]["reason"], "pre_rollback_backup")

        with open(os.path.join(self.pc_dir, "Profile1.sav"), "rb") as f:
            self.assertTrue(f.read().startswith(b"MASTER_PC_SAVE_"))
        # PC-only unrelated file is untouched
        self.assertTrue(os.path.isfile(os.path.join(self.pc_dir, "pc_only_config.ini")))

        # Undo rollback by rolling back to pre_rollback_backup -> restores V4!
        undo_id = rb["pre_rollback_backup"]["snapshot_id"]
        rb2 = save_vault.rollback_to_snapshot("custom_hades_ii", undo_id, process_checker=lambda _: False)
        self.assertTrue(rb2["ok"])
        with open(os.path.join(self.pc_dir, "Profile1.sav"), "rb") as f:
            self.assertTrue(f.read().startswith(b"V4_SAVE_"))

    def test_six_layer_safety_guards_and_staged_apply(self):
        # Establish baseline snapshot & base_hash
        meta = save_vault.load_game_meta("custom_hades_ii")
        _, _, h_pc = save_vault._scan_dir_stats(self.pc_dir)
        meta["base_hash"] = h_pc
        save_vault.save_game_meta("custom_hades_ii", meta)

        # 1. Crash flag -> block
        good_zip = _make_zip_bytes({
            "Profile1.sav": b"MOBILE_CLEAN_" + b"Z" * 2048,
            "settings.json": b'{"difficulty":"normal","hours":90}',
        })
        st_crash = save_vault.stage_incoming_zip("custom_hades_ii", good_zip, clean_exit=False, incoming_base_hash=h_pc)
        self.assertEqual(st_crash["report"]["severity"], "block")
        res_apply_blocked = save_vault.apply_staged_to_pc("custom_hades_ii", force=False, process_checker=lambda _: False)
        self.assertFalse(res_apply_blocked["ok"])

        # 2. 0-byte file -> block
        zero_zip = _make_zip_bytes({"Profile1.sav": b""})
        st_zero = save_vault.stage_incoming_zip("custom_hades_ii", zero_zip, clean_exit=True, incoming_base_hash=h_pc)
        self.assertEqual(st_zero["report"]["severity"], "block")

        # 3. Corrupt JSON / invalid SQLite -> block
        bad_json_zip = _make_zip_bytes({
            "Profile1.sav": b"X" * 2048,
            "settings.json": b"{broken json",
            "db.sqlite": b"NOT_SQLITE",
        })
        st_bad = save_vault.stage_incoming_zip("custom_hades_ii", bad_json_zip, clean_exit=True, incoming_base_hash=h_pc)
        self.assertEqual(st_bad["report"]["severity"], "block")
        self.assertGreaterEqual(len(st_bad["report"]["blocks"]), 2)

        # 4. >40% shrink warning -> warn
        tiny_zip = _make_zip_bytes({
            "Profile1.sav": b"SMALL",
            "settings.json": b'{"ok":true}',
        })
        st_warn = save_vault.stage_incoming_zip("custom_hades_ii", tiny_zip, clean_exit=True, incoming_base_hash=h_pc)
        self.assertEqual(st_warn["report"]["severity"], "warn")

        # 5. Unlinked fresh mobile save (incoming_base_hash="") -> conflict
        st_fresh = save_vault.stage_incoming_zip("custom_hades_ii", good_zip, clean_exit=True, incoming_base_hash="")
        self.assertEqual(st_fresh["report"]["severity"], "conflict")

        # 6. 3-way divergence: PC changes after h_pc AND mobile also has non-matching changes -> conflict
        with open(os.path.join(self.pc_dir, "Profile1.sav"), "wb") as f:
            f.write(b"PC_ADVANCED_" + b"P" * 2048)
        st_div = save_vault.stage_incoming_zip("custom_hades_ii", good_zip, clean_exit=True, incoming_base_hash=h_pc)
        self.assertEqual(st_div["report"]["severity"], "conflict")

        # Verify pc_readonly refuses unforced apply even on clean staged save
        _, _, h_pc_now = save_vault._scan_dir_stats(self.pc_dir)
        meta = save_vault.load_game_meta("custom_hades_ii")
        meta["base_hash"] = h_pc_now
        save_vault.save_game_meta("custom_hades_ii", meta)
        save_vault.stage_incoming_zip("custom_hades_ii", good_zip, clean_exit=True, incoming_base_hash=h_pc_now)

        save_vault.save_config({"safety_mode": "pc_readonly"})
        ro_res = save_vault.apply_staged_to_pc("custom_hades_ii", force=False, process_checker=lambda _: False)
        self.assertFalse(ro_res["ok"])

        # Switch to safe_confirm & apply -> creates pre_apply_backup, writes mobile saves, keeps pc_only_config.ini
        save_vault.save_config({"safety_mode": "safe_confirm"})
        ap_res = save_vault.apply_staged_to_pc("custom_hades_ii", force=False, process_checker=lambda _: False)
        self.assertTrue(ap_res["ok"])
        self.assertIsNotNone(ap_res["pre_apply_backup"])
        self.assertTrue(os.path.isfile(os.path.join(self.pc_dir, "pc_only_config.ini")))
        with open(os.path.join(self.pc_dir, "Profile1.sav"), "rb") as f:
            self.assertTrue(f.read().startswith(b"MOBILE_CLEAN_"))

    def test_webdav_roundtrip(self):
        store = {}
        auth_expected = "Basic " + base64.b64encode(b"alice:secret").decode("ascii")

        class MockWebDAVHandler(http.server.BaseHTTPRequestHandler):
            def do_MKCOL(self):
                if self.headers.get("Authorization") != auth_expected:
                    self.send_response(401)
                    self.end_headers()
                    return
                self.send_response(201)
                self.end_headers()

            def do_PUT(self):
                if self.headers.get("Authorization") != auth_expected:
                    self.send_response(401)
                    self.end_headers()
                    return
                n = int(self.headers.get("Content-Length", "0"))
                store[self.path] = self.rfile.read(n)
                self.send_response(201)
                self.end_headers()

            def do_GET(self):
                if self.headers.get("Authorization") != auth_expected:
                    self.send_response(401)
                    self.end_headers()
                    return
                blob = store.get(self.path)
                if blob is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(blob)))
                self.end_headers()
                self.wfile.write(blob)

            def log_message(self, fmt, *args):
                pass

        class ReusableTCP(socketserver.ThreadingTCPServer):
            allow_reuse_address = True

        httpd = ReusableTCP(("127.0.0.1", 0), MockWebDAVHandler)
        port = httpd.server_address[1]
        t = threading.Thread(target=httpd.serve_forever, daemon=True)
        t.start()
        try:
            save_vault.save_config({
                "channel": "webdav",
                "safety_mode": "safe_confirm",
                "webdav": {
                    "url": f"http://127.0.0.1:{port}",
                    "username": "alice",
                    "password": "secret",
                    "remote_path": "/MachBox_Saves",
                },
            })
            probe = save_vault.test_webdav_connection()
            self.assertTrue(probe["ok"])

            push = save_vault.sync_webdav_push("custom_hades_ii")
            self.assertTrue(push["ok"])
            self.assertIn("/MachBox_Saves/custom_hades_ii/latest.zip", store)

            pull = save_vault.sync_webdav_pull("custom_hades_ii", process_checker=lambda _: False)
            self.assertTrue(pull["ok"])
            self.assertFalse(pull["auto_applied"])
            self.assertTrue(pull["staged"]["report"]["identical_to_pc"])
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_lan_push_pull_and_companion_endpoints(self):
        ios_store = {"zip": b"", "base_hash": "", "clean_exit": "1"}

        class MockIPadSaveHandler(http.server.BaseHTTPRequestHandler):
            def _json(self, code, obj):
                b = json.dumps(obj).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(b)))
                self.end_headers()
                self.wfile.write(b)

            def do_POST(self):
                parsed = urllib.parse.urlparse(self.path)
                if parsed.path == "/api/saves/push":
                    n = int(self.headers.get("Content-Length", "0"))
                    ios_store["zip"] = self.rfile.read(n)
                    ios_store["base_hash"] = self.headers.get("X-Base-Hash", "")
                    self._json(200, {"ok": True, "copied_files": 3})
                else:
                    self._json(404, {"ok": False})

            def do_GET(self):
                parsed = urllib.parse.urlparse(self.path)
                if parsed.path == "/api/saves/pull":
                    blob = ios_store["zip"]
                    self.send_response(200)
                    self.send_header("Content-Type", "application/zip")
                    self.send_header("Content-Length", str(len(blob)))
                    self.send_header("X-Clean-Exit", ios_store["clean_exit"])
                    self.send_header("X-Base-Hash", ios_store["base_hash"])
                    self.send_header("X-Source-Device", "iPhone Air")
                    self.end_headers()
                    self.wfile.write(blob)
                else:
                    self._json(404, {"ok": False})

            def log_message(self, fmt, *args):
                pass

        class ReusableTCP(socketserver.ThreadingTCPServer):
            allow_reuse_address = True

        ipad_srv = ReusableTCP(("127.0.0.1", 0), MockIPadSaveHandler)
        ipad_port = ipad_srv.server_address[1]
        threading.Thread(target=ipad_srv.serve_forever, daemon=True).start()

        comp_srv = companion.create_companion_server(port=0)
        comp_port = comp_srv.server_address[1]
        threading.Thread(target=comp_srv.serve_forever, daemon=True).start()

        try:
            ipad_url = f"127.0.0.1:{ipad_port}"
            pr = save_vault.push_pc_save_to_ios(ipad_url, "custom_hades_ii")
            self.assertTrue(pr["ok"])
            self.assertGreater(len(ios_store["zip"]), 0)

            # Simulate mobile progress update using the same base_hash -> auto_apply works cleanly!
            ios_store["zip"] = _make_zip_bytes({
                "Profile1.sav": b"IPHONE_RUN_42_" + b"M" * 2048,
                "settings.json": b'{"difficulty":"hell","hours":87}',
            })
            save_vault.save_config({"safety_mode": "auto_apply"})
            pl = save_vault.pull_ios_save_to_pc(ipad_url, "custom_hades_ii", process_checker=lambda _: False)
            self.assertTrue(pl["ok"])
            self.assertTrue(pl["auto_applied"])
            with open(os.path.join(self.pc_dir, "Profile1.sav"), "rb") as f:
                self.assertTrue(f.read().startswith(b"IPHONE_RUN_42_"))

            # Verify Companion HTTP API routes /local/saves/*
            with urllib.request.urlopen(f"http://127.0.0.1:{comp_port}/local/saves/overview") as resp:
                ov = json.loads(resp.read().decode("utf-8"))
                self.assertTrue(ov["ok"])
                self.assertGreaterEqual(len(ov["games"]), 1)

            req_b = urllib.request.Request(
                f"http://127.0.0.1:{comp_port}/local/saves/backup",
                data=json.dumps({"game_id": "custom_hades_ii"}).encode("utf-8"),
                method="POST",
                headers={"Content-Type": "application/json"},
            )
            with urllib.request.urlopen(req_b) as resp:
                bk = json.loads(resp.read().decode("utf-8"))
                self.assertTrue(bk["ok"])

            with urllib.request.urlopen(f"http://127.0.0.1:{comp_port}/local/saves/snapshots?game_id=custom_hades_ii") as resp:
                sn = json.loads(resp.read().decode("utf-8"))
                self.assertTrue(sn["ok"])
                self.assertGreaterEqual(len(sn["snapshots"]), 2)
        finally:
            ipad_srv.shutdown()
            ipad_srv.server_close()
            comp_srv.shutdown()
            comp_srv.server_close()


if __name__ == "__main__":
    unittest.main()

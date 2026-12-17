#!/usr/bin/env python3
"""Host unit tests for base_shims.json support in pack_game.py and companion LAN client."""
import os as _os, sys as _sys
if _os.path.dirname(_os.path.abspath(__file__)) not in _sys.path:
    _sys.path.insert(0, _os.path.dirname(_os.path.abspath(__file__)))
from _host_clang import sanitize_host_clang_env as _sanitize_host_clang_env
_sanitize_host_clang_env()

import http.server
import json
import os
import plistlib
import platform
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
sys.path.insert(0, HERE)
sys.path.insert(0, os.path.join(ROOT, "companion"))

import pack_game  # noqa: E402
import maccontainer_companion as companion  # noqa: E402


class CompanionTests(unittest.TestCase):
    def test_load_base_shims_from_json_without_nm(self):
        tmp = tempfile.mkdtemp(prefix="mc_test_shims_")
        try:
            app_dir = os.path.join(tmp, "MacContainer.app")
            fw_dir = os.path.join(app_dir, "Frameworks")
            os.makedirs(fw_dir, exist_ok=True)
            with open(os.path.join(app_dir, "base_shims.json"), "w", encoding="utf-8") as f:
                json.dump({"shims": {"AppKit": ["_NSApp", "_NSApplicationMain"], "IOKit": ["_IOServiceGetMatchingServices"]}}, f)

            exports, paths = pack_game.load_base_shims(fw_dir)
            self.assertIn("AppKit", exports)
            self.assertIn("_NSApp", exports["AppKit"])
            self.assertIn("IOKit", exports)
            self.assertEqual(paths, {})  # no physical dylibs present -> no invalid -reexport_library paths
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    def test_companion_zip_and_streaming_push(self):
        tmp = tempfile.mkdtemp(prefix="mc_test_comp_")
        received = {}

        class MockIPadHandler(http.server.BaseHTTPRequestHandler):
            def _json(self, code, obj):
                data = json.dumps(obj).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                if self.path == "/api/status":
                    self._json(200, {"ok": True, "games_count": 2, "team": "TESTTEAM1"})
                else:
                    self._json(404, {"ok": False})

            def do_POST(self):
                n = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(n)
                parsed = urllib.parse.urlparse(self.path)
                if parsed.path == "/api/import/game":
                    zout = os.path.join(tmp, "uploaded.zip")
                    with open(zout, "wb") as f:
                        f.write(body)
                    received["zip"] = zout
                    received["x_filename"] = self.headers.get("X-Filename")
                    self._json(200, {"ok": True, "game_id": "sample_game"})
                elif parsed.path == "/api/import/p12":
                    received["p12"] = body
                    received["p12_pw"] = self.headers.get("X-P12-Password")
                    self._json(200, {"ok": True, "team": "TESTTEAM1", "cn": "Mock Cert"})
                elif parsed.path == "/api/config":
                    received["config"] = json.loads(body.decode("utf-8"))
                    self._json(200, {"ok": True})
                else:
                    self._json(404, {"ok": False})

            def log_message(self, fmt, *args):
                pass

        class ReusableTCP(socketserver.ThreadingTCPServer):
            allow_reuse_address = True

        httpd = ReusableTCP(("127.0.0.1", 0), MockIPadHandler)
        port = httpd.server_address[1]
        t = threading.Thread(target=httpd.serve_forever, daemon=True)
        t.start()

        try:
            ipad_url = f"127.0.0.1:{port}"
            st = companion.get_status(ipad_url)
            self.assertTrue(st["ok"])
            self.assertEqual(st["team"], "TESTTEAM1")

            # Build packaged mock game directory
            game_dir = os.path.join(tmp, "sample_game")
            os.makedirs(os.path.join(game_dir, "Mac/Contents/Resources"), exist_ok=True)
            with open(os.path.join(game_dir, "game_manifest.json"), "w", encoding="utf-8") as f:
                json.dump({"id": "sample_game", "name": "Sample"}, f)
            with open(os.path.join(game_dir, "Mac/Contents/Resources/tex.png"), "wb") as f:
                f.write(b"PNGDATA" * 1024)
            with open(os.path.join(game_dir, "Mac/Contents/Resources/data.txt"), "w", encoding="utf-8") as f:
                f.write("hello companion\n" * 100)
            with open(os.path.join(game_dir, ".DS_Store"), "wb") as f:
                f.write(b"junk")

            res = companion.push_dir(ipad_url, game_dir)
            self.assertTrue(res["ok"])
            self.assertEqual(res["game_id"], "sample_game")
            with zipfile.ZipFile(received["zip"], "r") as zf:
                names = set(zf.namelist())
                self.assertIn("game_manifest.json", names)
                self.assertIn("Mac/Contents/Resources/tex.png", names)
                self.assertIn("Mac/Contents/Resources/data.txt", names)
                self.assertNotIn(".DS_Store", names)
                self.assertEqual(zf.getinfo("Mac/Contents/Resources/tex.png").compress_type, zipfile.ZIP_STORED)
                self.assertEqual(zf.getinfo("Mac/Contents/Resources/data.txt").compress_type, zipfile.ZIP_DEFLATED)

            p12_file = os.path.join(tmp, "cert.p12")
            with open(p12_file, "wb") as f:
                f.write(b"P12BYTES")
            p12_res = companion.push_p12(ipad_url, p12_file, password="secret")
            self.assertTrue(p12_res["ok"])
            self.assertEqual(received["p12"], b"P12BYTES")
            self.assertEqual(received["p12_pw"], "secret")

            cfg_res = companion.set_config(
                ipad_url,
                upscale="balanced",
                frame_cap="60",
                frame_gen="2x",
                spatial_audio="auto",
                head_tracking=True,
                haptics_mode="auto",
                haptics_strength="high",
                perf_hud=True,
            )
            self.assertTrue(cfg_res["ok"])
            self.assertEqual(
                received["config"],
                {
                    "upscale": "balanced",
                    "frame_cap": "60",
                    "frame_gen": "2x",
                    "spatial_audio": "auto",
                    "head_tracking": True,
                    "haptics_mode": "auto",
                    "haptics_strength": "high",
                    "perf_hud": True,
                },
            )
        finally:
            httpd.shutdown()
            httpd.server_close()
            shutil.rmtree(tmp, ignore_errors=True)

    @unittest.skipUnless(platform.system() == "Darwin", "needs macOS clang for mock .app fixture")
    def test_store_scan_and_one_click_pack_only_routes_and_cli(self):
        tmp = tempfile.mkdtemp(prefix="mc_test_store_comp_")
        try:
            steam_root = os.path.join(tmp, "SteamLib")
            steamapps = os.path.join(steam_root, "steamapps")
            game_dir = os.path.join(steamapps, "common", "MiniGame")
            app_dir = os.path.join(game_dir, "MiniGame.app")
            macos_dir = os.path.join(app_dir, "Contents", "MacOS")
            os.makedirs(macos_dir, exist_ok=True)
            c_src = os.path.join(tmp, "mini.c")
            with open(c_src, "w", encoding="utf-8") as f:
                f.write("int main(void) { return 0; }\n")
            subprocess.run(["clang", "-arch", "arm64", c_src, "-o", os.path.join(macos_dir, "MiniGame")], check=True)
            with open(os.path.join(app_dir, "Contents", "Info.plist"), "wb") as f:
                plistlib.dump({
                    "CFBundleExecutable": "MiniGame",
                    "CFBundleIdentifier": "com.example.minigame",
                    "CFBundleShortVersionString": "1.2",
                    "CFBundleName": "MiniGame",
                }, f)
            with open(os.path.join(steamapps, "appmanifest_55555.acf"), "w", encoding="utf-8") as f:
                f.write('"AppState"\n{\n\t"appid"\t"55555"\n\t"name"\t"MiniGame"\n\t"installdir"\t"MiniGame"\n\t"SizeOnDisk"\t"123456"\n}\n')

            # Start companion web server on ephemeral port via serve_web or test CLI directly:
            out_zip = os.path.join(tmp, "MiniGame.zip")
            companion.main([
                "import-store",
                "--pack-only",
                "--game", "MiniGame",
                "--extra-steam-dir", steam_root,
                "--out", out_zip,
            ])
            self.assertTrue(os.path.isfile(out_zip))
            with zipfile.ZipFile(out_zip, "r") as zf:
                names = set(zf.namelist())
                self.assertIn("game_manifest.json", names)
                self.assertIn("Mac/Contents/MacOS/MiniGame.dylib", names)

            # Test async job helper directly as used by Web UI /local/import-store + /local/job/<id>
            jid = companion._start_import_job({
                "app_path": app_dir,
                "pack_only": True,
                "out_zip": os.path.join(tmp, "MiniGameJob.zip"),
            })
            for _ in range(80):
                with companion._JOBS_LOCK:
                    job = dict(companion._JOBS[jid])
                if job["done"]:
                    break
                time.sleep(0.1)
            self.assertTrue(job["done"])
            self.assertTrue(job["ok"], f"job failed: {job}")
            self.assertTrue(os.path.isfile(os.path.join(tmp, "MiniGameJob.zip")))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    unittest.main()

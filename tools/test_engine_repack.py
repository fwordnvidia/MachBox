#!/usr/bin/env python3
"""Unit tests for Phase 1 L1 zero-JIT engine repacker (tools/engine_repack.py)."""
import io
import os
import plistlib
import shutil
import stat
import struct
import sys
import tempfile
import threading
import unittest
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import engine_repack as er
import macho
from test_engine_inspector import make_godot_pck, make_minimal_pe64


def make_mock_arm64_macho():
    """Minimal Mach-O 64-bit ARM64 header recognizable by macho.macho_archs."""
    # MH_MAGIC_64 (0xfeedfacf), CPU_TYPE_ARM64 (0x0100000c), subtype 0, MH_EXECUTE=2, ncmds=0, sizeofcmds=0, flags=0, reserved=0
    return struct.pack("<IIIIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 0, 0, 0, 0) + b"\x00" * 64


def make_mock_runner_app(path, exe_name="love", extra_framework=None):
    macos_dir = os.path.join(path, "Contents", "MacOS")
    res_dir = os.path.join(path, "Contents", "Resources")
    os.makedirs(macos_dir, exist_ok=True)
    os.makedirs(res_dir, exist_ok=True)
    if extra_framework:
        os.makedirs(os.path.join(path, "Contents", "Frameworks", extra_framework), exist_ok=True)
    exe_p = os.path.join(macos_dir, exe_name)
    with open(exe_p, "wb") as f:
        f.write(make_mock_arm64_macho())
    os.chmod(exe_p, 0o755)
    with open(os.path.join(path, "Contents", "Info.plist"), "wb") as f:
        plistlib.dump({
            "CFBundleExecutable": exe_name,
            "CFBundleName": exe_name,
            "CFBundleIdentifier": f"org.test.{exe_name}",
        }, f)
    return path


class EngineRepackTests(unittest.TestCase):
    def test_repack_love2d_from_windows_fused_exe(self):
        with tempfile.TemporaryDirectory() as td:
            runner = make_mock_runner_app(os.path.join(td, "runner", "love.app"), "love", extra_framework="love.framework")
            win_dir = os.path.join(td, "WinBalatro")
            os.makedirs(win_dir)
            zbuf = io.BytesIO()
            with zipfile.ZipFile(zbuf, "w") as zf:
                zf.writestr("main.lua", "local st = require 'luasteam'\nassert(st:init())\n")
                zf.writestr("conf.lua", "function love.conf(t) t.window.title='Test' end\n")
            fused = make_minimal_pe64() + zbuf.getvalue()
            for fn, blob in (
                ("Balatro.exe", fused),
                ("love.dll", make_minimal_pe64()),
                ("luasteam.dll", make_minimal_pe64()),
            ):
                with open(os.path.join(win_dir, fn), "wb") as f:
                    f.write(blob)

            out_app = os.path.join(td, "OutBalatro.app")
            res = er.repack_game(win_dir, out_app, engine="auto", runner_dir=runner, allow_download=False)
            self.assertEqual(res["engine"], "love2d")
            self.assertIn("luasteam.lua", res["injected_shims"])
            self.assertIn("https.lua", res["injected_shims"])
            self.assertTrue(os.path.isfile(res["love_output"]))

            # Verify output .love is clean ZIP containing main.lua + injected offline luasteam.lua
            with zipfile.ZipFile(res["love_output"], "r") as zf:
                names = set(zf.namelist())
                self.assertIn("main.lua", names)
                self.assertIn("luasteam.lua", names)
                self.assertIn("https.lua", names)

            # No Windows .dll leaked into output .app
            for _r, _d, fs in os.walk(out_app):
                for fn in fs:
                    self.assertFalse(fn.lower().endswith(".dll"))

    def test_repack_godot_fused_and_custom_fork_rejection(self):
        with tempfile.TemporaryDirectory() as td:
            runner = make_mock_runner_app(os.path.join(td, "runners", "4.3.0", "Godot.app"), "Godot")
            win_dir = os.path.join(td, "WinGodot")
            os.makedirs(win_dir)
            pck = make_godot_pck(4, 3, 0)
            fused = make_minimal_pe64() + pck + struct.pack("<Q4s", len(pck), b"GDPC")
            with open(os.path.join(win_dir, "MyGodot.exe"), "wb") as f:
                f.write(fused)

            out_app = os.path.join(td, "MyGodot.app")
            res = er.repack_game(win_dir, out_app, engine="auto", runner_dir=os.path.join(td, "runners"), allow_download=False)
            self.assertEqual(res["engine"], "godot4")
            self.assertEqual(res["engine_version"], "4.3.0")
            self.assertTrue(os.path.isfile(res["pck_output"]))
            with open(res["pck_output"], "rb") as f:
                self.assertEqual(f.read(), pck)

            # Custom fork 3.7.0 must be rejected cleanly
            fork_dir = os.path.join(td, "ForkGodot")
            os.makedirs(fork_dir)
            with open(os.path.join(fork_dir, "Brotato.pck"), "wb") as f:
                f.write(make_godot_pck(3, 7, 0))
            with self.assertRaises(er.RepackError):
                er.repack_game(fork_dir, os.path.join(td, "Bad.app"), engine="godot", runner_dir=runner)

    def test_repack_rpgmaker_mv_and_mz(self):
        prebuilt = os.path.join(os.path.dirname(os.path.abspath(__file__)), "runners", "RpgMakerHost")
        if not os.path.isfile(prebuilt) and not shutil.which("xcrun"):
            self.skipTest("Neither prebuilt RpgMakerHost nor xcrun available")
        with tempfile.TemporaryDirectory() as td:
            # MV layout
            mv_dir = os.path.join(td, "WinMV")
            os.makedirs(os.path.join(mv_dir, "www", "js"))
            with open(os.path.join(mv_dir, "Game.exe"), "wb") as f:
                f.write(make_minimal_pe64())
            with open(os.path.join(mv_dir, "nw.dll"), "wb") as f:
                f.write(make_minimal_pe64())
            with open(os.path.join(mv_dir, "www", "index.html"), "w", encoding="utf-8") as f:
                f.write("<html><body>MV</body></html>")
            with open(os.path.join(mv_dir, "www", "js", "rpg_core.js"), "w", encoding="utf-8") as f:
                f.write("console.log('MV');")

            out_mv = os.path.join(td, "OutMV.app")
            res_mv = er.repack_game(mv_dir, out_mv, engine="auto")
            self.assertEqual(res_mv["engine"], "rpgmaker_mv")
            exe_p = os.path.join(out_mv, "Contents", "MacOS", "RpgMakerHost")
            self.assertTrue(os.path.isfile(exe_p))
            self.assertIn("arm64", macho.macho_archs(exe_p))
            self.assertTrue(os.path.isfile(os.path.join(out_mv, "Contents", "Resources", "www", "index.html")))

            # MZ layout
            mz_dir = os.path.join(td, "WinMZ")
            os.makedirs(os.path.join(mz_dir, "js"))
            with open(os.path.join(mz_dir, "Game.exe"), "wb") as f:
                f.write(make_minimal_pe64())
            with open(os.path.join(mz_dir, "index.html"), "w", encoding="utf-8") as f:
                f.write("<html><body>MZ</body></html>")
            with open(os.path.join(mz_dir, "js", "rmmz_core.js"), "w", encoding="utf-8") as f:
                f.write("console.log('MZ');")

            out_mz = os.path.join(td, "OutMZ.app")
            res_mz = er.repack_game(mz_dir, out_mz, engine="auto")
            self.assertEqual(res_mz["engine"], "rpgmaker_mz")
            self.assertTrue(os.path.isfile(os.path.join(out_mz, "Contents", "Resources", "www", "js", "rmmz_core.js")))
            # Ensure Windows .exe was NOT copied into www/
            self.assertFalse(os.path.exists(os.path.join(out_mz, "Contents", "Resources", "www", "Game.exe")))

    def test_repair_broken_windows_framework_symlink_stubs(self):
        with tempfile.TemporaryDirectory() as td:
            app = make_mock_runner_app(os.path.join(td, "love.app"), "love")
            fw = os.path.join(app, "Contents", "Frameworks", "love.framework")
            ver_a = os.path.join(fw, "Versions", "A")
            os.makedirs(os.path.join(ver_a, "Resources"), exist_ok=True)
            with open(os.path.join(ver_a, "love"), "wb") as f:
                f.write(make_mock_arm64_macho())
            with open(os.path.join(ver_a, "Resources", "Info.plist"), "wb") as f:
                plistlib.dump({"CFBundleIdentifier": "org.love2d.love"}, f)
            # Simulate zipfile.extractall() on Windows writing S_IFLNK targets as text stub files
            with open(os.path.join(fw, "Versions", "Current"), "wb") as f:
                f.write(b"A")
            with open(os.path.join(fw, "love"), "wb") as f:
                f.write(b"Versions/Current/love")
            with open(os.path.join(fw, "Resources"), "wb") as f:
                f.write(b"Versions/Current/Resources")

            er._repair_framework_symlinks_in_app(app)
            repaired_bin = os.path.join(fw, "love")
            self.assertTrue(os.path.isfile(repaired_bin))
            self.assertIn("arm64", macho.macho_archs(repaired_bin))
            self.assertTrue(os.path.isfile(os.path.join(fw, "Info.plist")))
            self.assertFalse(os.path.exists(os.path.join(fw, "Versions")))

    def test_deep_love_luasteam_scan_and_arm64_app_repack(self):
        import engine_inspector as ei
        with tempfile.TemporaryDirectory() as td:
            src_app = make_mock_runner_app(os.path.join(td, "BalatroLike.app"), "LoveGame")
            # Embed unpatched LÖVE 11.5 jitsetup warmup loop inside love.framework/love
            fw_bin = os.path.join(src_app, "Contents", "Frameworks", "love.framework", "love")
            os.makedirs(os.path.dirname(fw_bin), exist_ok=True)
            with open(fw_bin, "wb") as f:
                f.write(make_mock_arm64_macho() + b"\x00for i=1, 100 do end\x00")
            # Add custom icon + leftover Steam binaries
            res_dir = os.path.join(src_app, "Contents", "Resources")
            os.makedirs(res_dir, exist_ok=True)
            with open(os.path.join(res_dir, "GameIcon.icns"), "wb") as f:
                f.write(b"icns_mock_payload")
            info_p = os.path.join(src_app, "Contents", "Info.plist")
            with open(info_p, "rb") as fp:
                info = plistlib.load(fp)
            info["CFBundleIconFile"] = "GameIcon.icns"
            with open(info_p, "wb") as fp:
                plistlib.dump(info, fp)
            with open(os.path.join(src_app, "Contents", "MacOS", "luasteam.so"), "wb") as f:
                f.write(b"old_steam_plugin")
            with open(os.path.join(src_app, "Contents", "Frameworks", "libsteam_api.dylib"), "wb") as f:
                f.write(b"old_steam_dylib")

            # Build a .love archive with 95 dummy files before engine/steam_wrap.lua
            love_p = os.path.join(res_dir, "Game.love")
            with zipfile.ZipFile(love_p, "w") as zf:
                zf.writestr("main.lua", "function love.draw() end\n")
                for idx in range(95):
                    zf.writestr(f"cards/card_{idx:03d}.lua", f"return {idx}\n")
                zf.writestr("engine/steam_wrap.lua", "local s = require('luasteam')\nreturn s\n")

            li = ei.inspect_love_archive(love_p)
            self.assertTrue(li["is_love"])
            self.assertTrue(li["requires_luasteam"])

            out_app = os.path.join(td, "RepackedBalatro.app")
            meta = er.repack_love2d(src_app, out_app, runner_dir=src_app, allow_download=False)
            self.assertIn("luasteam.lua", meta["injected_shims"])
            # Verify Zero-JIT binary patch applied to love.framework
            patched_fw = os.path.join(out_app, "Contents", "Frameworks", "love.framework", "love")
            with open(patched_fw, "rb") as f:
                raw_fw = f.read()
            self.assertNotIn(b"for i=1, 100 do end", raw_fw)
            self.assertIn(b"jit.off()          ", raw_fw)
            # Verify custom icon preserved and Steam binaries stripped
            self.assertTrue(os.path.isfile(os.path.join(out_app, "Contents", "Resources", "GameIcon.icns")))
            self.assertFalse(os.path.exists(os.path.join(out_app, "Contents", "MacOS", "luasteam.so")))
            self.assertFalse(os.path.exists(os.path.join(out_app, "Contents", "Frameworks", "libsteam_api.dylib")))
            self.assertIn("76561197960287930", er.LUASTEAM_OFFLINE_LUA)
            self.assertIn("parseUint64", er.LUASTEAM_OFFLINE_LUA)

    def test_download_godot_template_range_and_materialize_app(self):
        # Build mock Godot 4 macos.zip with $binary/$usage_descriptions/$highres placeholders + release/debug bins
        inner_buf = io.BytesIO()
        raw_plist = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>$binary</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundleIdentifier</key><string>$bundle_identifier</string>
  <key>CFBundleShortVersionString</key><string>$short_version</string>
  <key>CFBundleVersion</key><string>$version</string>
$usage_descriptions
  <key>NSHighResolutionCapable</key>
$highres
</dict></plist>"""
        with zipfile.ZipFile(inner_buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("macos_template.app/Contents/Info.plist", raw_plist)
            zf.writestr("macos_template.app/Contents/MacOS/godot_macos_release.universal", make_mock_arm64_macho())
            zf.writestr("macos_template.app/Contents/MacOS/godot_macos_debug.universal", make_mock_arm64_macho())
            zf.writestr("macos_template.app/Contents/Resources/icon.icns", b"ICNS_DATA")
        inner_bytes = inner_buf.getvalue()

        outer_buf = io.BytesIO()
        with zipfile.ZipFile(outer_buf, "w", compression=zipfile.ZIP_STORED) as zf:
            zf.writestr("templates/other_large_file.bin", b"\x55" * (256 * 1024))
            zf.writestr("templates/macos.zip", inner_bytes)
        outer_bytes = outer_buf.getvalue()

        range_requests = []

        class RangeHandler(BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass

            def do_GET(self):
                rng = self.headers.get("Range")
                if not rng or not rng.startswith("bytes="):
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(outer_bytes)))
                    self.end_headers()
                    self.wfile.write(outer_bytes)
                    return
                spec = rng[6:].split(",")[0]
                s_str, e_str = spec.split("-", 1)
                start = int(s_str) if s_str else 0
                end = int(e_str) if e_str else len(outer_bytes) - 1
                end = min(end, len(outer_bytes) - 1)
                chunk = outer_bytes[start : end + 1]
                range_requests.append((start, end))
                self.send_response(206)
                self.send_header("Accept-Ranges", "bytes")
                self.send_header("Content-Range", f"bytes {start}-{end}/{len(outer_bytes)}")
                self.send_header("Content-Length", str(len(chunk)))
                self.end_headers()
                self.wfile.write(chunk)

        srv = ThreadingHTTPServer(("127.0.0.1", 0), RangeHandler)
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            with tempfile.TemporaryDirectory() as td:
                dst_zip = os.path.join(td, "tpl_macos.zip")
                url = f"http://127.0.0.1:{srv.server_address[1]}/Godot_v4.1.1-stable_export_templates.tpz"
                chosen = er._download_zip_member_range(url, ("templates/macos.zip", "templates/osx.zip"), dst_zip)
                self.assertEqual(chosen, "templates/macos.zip")
                with open(dst_zip, "rb") as f:
                    self.assertEqual(f.read(), inner_bytes)
                # Verify Range extraction fetched probe + EOCD + member window (<= 4 requests)
                self.assertLessEqual(len(range_requests), 4)

                dst_app = os.path.join(td, "runners", "4.1.1", "Godot.app")
                er._materialize_godot_template_app(dst_zip, dst_app, version="4.1.1-stable")
                exe_p = os.path.join(dst_app, "Contents", "MacOS", "Godot")
                self.assertTrue(os.path.isfile(exe_p))
                self.assertFalse(os.path.exists(os.path.join(dst_app, "Contents", "MacOS", "godot_macos_debug.universal")))
                self.assertIn("arm64", macho.macho_archs(exe_p))
                with open(os.path.join(dst_app, "Contents", "Info.plist"), "rb") as f:
                    plist = plistlib.load(f)
                self.assertEqual(plist["CFBundleExecutable"], "Godot")
                self.assertEqual(plist["CFBundleShortVersionString"], "4.1.1")
                self.assertTrue(plist["NSHighResolutionCapable"])
        finally:
            srv.shutdown()
            srv.server_close()

    def test_extract_fused_godot4_pck_rebases_file_base(self):
        with tempfile.TemporaryDirectory() as td:
            prefix = make_minimal_pe64() + (b"\x00" * 1024)
            start = len(prefix)
            # Construct Godot 4 PCK v2 with absolute exe-relative file_base = start + 256
            header_plus_dir = 256
            abs_file_base = start + header_plus_dir
            pck_hdr = struct.pack("<4sIIIIIQ", b"GDPC", 2, 4, 1, 1, 0, abs_file_base) + (b"\x00" * 64)
            entry_path = b"res://project.binary\x00"
            entry_meta = struct.pack("<I", len(entry_path)) + entry_path + struct.pack("<QQ16sI", 0, 4, b"\x00" * 16, 0)
            raw_hdr_dir = pck_hdr + struct.pack("<I", 1) + entry_meta
            self.assertLessEqual(len(raw_hdr_dir), header_plus_dir)
            pad = b"\x00" * (header_plus_dir - len(raw_hdr_dir))
            pck_blob = raw_hdr_dir + pad + b"ECFG"
            fused_exe = os.path.join(td, "Game.exe")
            out_pck = os.path.join(td, "Godot.pck")
            with open(fused_exe, "wb") as f:
                f.write(prefix + pck_blob + struct.pack("<Q4s", len(pck_blob), b"GDPC"))

            er._extract_godot_pck(fused_exe, out_pck)
            with open(out_pck, "rb") as f:
                hdr = f.read(32)
                magic, ver, _maj, _min, _pat, flags, new_file_base = struct.unpack("<4sIIIIIQ", hdr)
                self.assertEqual(magic, b"GDPC")
                self.assertEqual(ver, 2)
                self.assertEqual(flags, 0)
                self.assertEqual(new_file_base, header_plus_dir)
                f.seek(new_file_base)
                self.assertEqual(f.read(4), b"ECFG")

    def test_luasteam_offline_lua_oop_typecheck_and_call(self):
        """Offline luasteam stub must not fail Lua OOP checks (v.is and v:is(Class)) or unknown table calls."""
        lua = er.LUASTEAM_OFFLINE_LUA
        self.assertIn('k == "is"', lua)
        self.assertIn('k == "is_a"', lua)
        self.assertIn("__call", lua)

    def test_repack_godot3_disables_msaa_and_godot4_injects_steam_stub(self):
        with tempfile.TemporaryDirectory() as td:
            runners = os.path.join(td, "runners")
            make_mock_runner_app(os.path.join(runners, "3.5.3", "Godot.app"), "Godot")
            make_mock_runner_app(os.path.join(runners, "4.1.1", "Godot.app"), "Godot")

            # 1. Godot 3 repack generates override.cfg with quality/filters/msaa=0
            pck3 = make_godot_pck(3, 5, 3)
            win3 = os.path.join(td, "WinBanana3")
            os.makedirs(win3)
            with open(os.path.join(win3, "Banana3.exe"), "wb") as f:
                f.write(make_minimal_pe64() + pck3 + struct.pack("<Q4s", len(pck3), b"GDPC"))
            out3 = os.path.join(td, "Out3.app")
            res3 = er.repack_game(win3, out3, engine="auto", runner_dir=runners, allow_download=False)
            self.assertTrue(res3["godot3_msaa_disabled"])
            ov3 = os.path.join(out3, "Contents", "MacOS", "override.cfg")
            self.assertTrue(os.path.isfile(ov3))
            with open(ov3, encoding="utf-8") as f:
                self.assertIn("quality/filters/msaa=0", f.read())

            # 2. Godot 4 repack with Steam.steamInit (no autoload/Steam\0) injects _machbox_steam_stub.gd
            pck4 = make_godot_pck(4, 1, 1) + b"\x00Steam.steamInit(false)\x00GodotSteam\x00"
            win4 = os.path.join(td, "WinSteam4")
            os.makedirs(win4)
            with open(os.path.join(win4, "Steam4.exe"), "wb") as f:
                f.write(make_minimal_pe64() + pck4 + struct.pack("<Q4s", len(pck4), b"GDPC"))
            out4 = os.path.join(td, "Out4.app")
            res4 = er.repack_game(win4, out4, engine="auto", runner_dir=runners, allow_download=False)
            self.assertTrue(res4["godotsteam_stub_injected"])
            ov4 = os.path.join(out4, "Contents", "MacOS", "override.cfg")
            with open(ov4, encoding="utf-8") as f:
                self.assertIn('Steam="*res://_machbox_steam_stub.gd"', f.read())
            self.assertTrue(os.path.isfile(os.path.join(out4, "Contents", "MacOS", "_machbox_steam_stub.gd")))

            # 3. Godot 4 repack that already defines autoload/Steam\0 must skip injection
            pck4_has = make_godot_pck(4, 1, 1) + b"\x00autoload/Steam\x00Steam.steamInit(false)\x00"
            win4_has = os.path.join(td, "WinHasSteam4")
            os.makedirs(win4_has)
            with open(os.path.join(win4_has, "HasSteam4.exe"), "wb") as f:
                f.write(make_minimal_pe64() + pck4_has + struct.pack("<Q4s", len(pck4_has), b"GDPC"))
            out4_has = os.path.join(td, "Out4Has.app")
            res4_has = er.repack_game(win4_has, out4_has, engine="auto", runner_dir=runners, allow_download=False)
            self.assertFalse(res4_has["godotsteam_stub_injected"])
            self.assertFalse(os.path.exists(os.path.join(out4_has, "Contents", "MacOS", "_machbox_steam_stub.gd")))

    def test_repack_fna_framework_and_net8_and_safety_gates(self):
        import json

        with tempfile.TemporaryDirectory() as td:
            fna_runner = make_mock_runner_app(os.path.join(td, "runner", "FNAHost.app"), "FNAHost")
            fw_dir = os.path.join(fna_runner, "Contents", "Frameworks")
            os.makedirs(fw_dir, exist_ok=True)
            for dylib in (
                "libcoreclr.dylib",
                "libSDL2-2.0.0.dylib",
                "libFNA3D.0.dylib",
                "libFAudio.0.dylib",
                "libsteam_api.dylib",
            ):
                with open(os.path.join(fw_dir, dylib), "wb") as f:
                    f.write(make_mock_arm64_macho())

            # 1. .NET Framework 4.x layout (Celeste.exe IL_ONLY=1 + FNA.dll + Content/)
            win_fw = os.path.join(td, "CelesteWin")
            os.makedirs(os.path.join(win_fw, "Content"))
            with open(os.path.join(win_fw, "Content", "test.xnb"), "wb") as f:
                f.write(b"XNBw")
            for fn in ("Celeste.exe", "FNA.dll"):
                with open(os.path.join(win_fw, fn), "wb") as f:
                    f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            for fn in ("SDL2.dll", "steam_api64.dll"):
                with open(os.path.join(win_fw, fn), "wb") as f:
                    f.write(make_minimal_pe64(is_dotnet=False))

            out_fw = os.path.join(td, "OutCeleste.app")
            res_fw = er.repack_game(win_fw, out_fw, engine="auto", runner_dir=fna_runner, allow_download=False)
            self.assertEqual(res_fw["engine"], "fna")
            self.assertEqual(res_fw["entry_assembly"], "Celeste.exe")
            self.assertTrue(res_fw["has_steamworks"])
            self.assertEqual(set(res_fw["stripped_native"]), {"SDL2.dll", "steam_api64.dll"})

            game_out = os.path.join(out_fw, "Contents", "Resources", "game")
            self.assertTrue(os.path.isfile(os.path.join(game_out, "Celeste.exe")))
            self.assertTrue(os.path.isfile(os.path.join(game_out, "FNA.dll")))
            self.assertTrue(os.path.isfile(os.path.join(game_out, "Content", "test.xnb")))
            self.assertFalse(os.path.exists(os.path.join(game_out, "SDL2.dll")))
            self.assertFalse(os.path.exists(os.path.join(game_out, "steam_api64.dll")))

            with open(res_fw["manifest_path"], encoding="utf-8") as f:
                manifest = json.load(f)
            self.assertEqual(manifest["entry_assembly"], "Celeste.exe")
            self.assertNotIn("MONO_ENV_OPTIONS", manifest["env"])

            # 2. .NET 6/8 apphost layout (Stardew Valley.dll + runtimeconfig.json + native .exe)
            win_net8 = os.path.join(td, "StardewWin")
            os.makedirs(win_net8)
            with open(os.path.join(win_net8, "Stardew Valley.exe"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=False))
            with open(os.path.join(win_net8, "Stardew Valley.dll"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            with open(os.path.join(win_net8, "FNA.dll"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            with open(os.path.join(win_net8, "Stardew Valley.runtimeconfig.json"), "w", encoding="utf-8") as f:
                f.write('{"runtimeOptions":{"tfm":"net6.0"}}')

            out_net8 = os.path.join(td, "OutStardew.app")
            res_net8 = er.repack_game(win_net8, out_net8, engine="fna", runner_dir=fna_runner, allow_download=False)
            self.assertEqual(res_net8["entry_assembly"], "Stardew Valley.dll")
            self.assertIn("Stardew Valley.exe", res_net8["stripped_native"])
            game_net8 = os.path.join(out_net8, "Contents", "Resources", "game")
            self.assertFalse(os.path.exists(os.path.join(game_net8, "Stardew Valley.exe")))
            self.assertTrue(os.path.isfile(os.path.join(game_net8, "Stardew Valley.dll")))
            self.assertTrue(os.path.isfile(os.path.join(game_net8, "Stardew Valley.runtimeconfig.json")))

            # 3. Safety gates: mixed-mode IL_ONLY=0 and blocking native plugin rejected
            win_mixed = os.path.join(td, "MixedWin")
            os.makedirs(win_mixed)
            with open(os.path.join(win_mixed, "Game.exe"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=False))
            with self.assertRaises(er.RepackError):
                er.repack_fna(win_mixed, os.path.join(td, "OutMixed.app"), runner_dir=fna_runner, allow_download=False)

            win_plug = os.path.join(td, "PlugWin")
            os.makedirs(win_plug)
            with open(os.path.join(win_plug, "Game.exe"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            with open(os.path.join(win_plug, "BlockingNative.dll"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=False))
            with self.assertRaises(er.RepackError):
                er.repack_fna(win_plug, os.path.join(td, "OutPlug.app"), runner_dir=fna_runner, allow_download=False)

    def test_steam_api_stub_exports_and_runtime_values(self):
        import ctypes
        import platform
        import subprocess

        stub_dylib = os.path.join(HERE, "runners", "libsteam_api.dylib")
        self.assertTrue(os.path.isfile(stub_dylib), f"missing {stub_dylib}")
        nm_out = subprocess.check_output(["nm", "-gU", stub_dylib], text=True)
        for sym in (
            "_SteamAPI_Init",
            "_SteamAPI_ISteamUser_GetSteamID",
            "_SteamAPI_ISteamFriends_GetPersonaName",
            "_SteamAPI_ISteamApps_BIsSubscribedApp",
        ):
            self.assertIn(sym, nm_out)

        if platform.machine() != "arm64":
            self.skipTest(f"arm64 stub dylib runtime check requires arm64 host (got {platform.machine()})")

        lib = ctypes.CDLL(stub_dylib)
        lib.SteamAPI_Init.restype = ctypes.c_bool
        lib.SteamAPI_ISteamUser_GetSteamID.argtypes = [ctypes.c_void_p]
        lib.SteamAPI_ISteamUser_GetSteamID.restype = ctypes.c_uint64
        lib.SteamAPI_ISteamFriends_GetPersonaName.argtypes = [ctypes.c_void_p]
        lib.SteamAPI_ISteamFriends_GetPersonaName.restype = ctypes.c_char_p
        lib.SteamAPI_ISteamApps_BIsSubscribedApp.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        lib.SteamAPI_ISteamApps_BIsSubscribedApp.restype = ctypes.c_bool

        self.assertTrue(lib.SteamAPI_Init())
        self.assertEqual(lib.SteamAPI_ISteamUser_GetSteamID(None), 76561197960287930)
        self.assertEqual(lib.SteamAPI_ISteamFriends_GetPersonaName(None), b"Player")
        self.assertTrue(lib.SteamAPI_ISteamApps_BIsSubscribedApp(None, 480))


if __name__ == "__main__":
    unittest.main()

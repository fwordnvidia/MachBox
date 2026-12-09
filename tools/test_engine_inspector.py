#!/usr/bin/env python3
"""Unit tests for Phase 0 tools/engine_inspector.py & tools/compat_index.json.xz."""
import io
import os
import struct
import sys
import tempfile
import unittest
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import engine_inspector as ei


def make_minimal_pe64(
    *,
    sections=None,
    is_dotnet=False,
    il_only=True,
    imports=(),
):
    """Build a valid minimal PE32+ (x86_64) binary for deterministic PE anatomy tests."""
    sections = list(sections or [(b".text", 0x60000020, b"\x90" * 64)])
    pe_off = 0x80
    num_sec = len(sections)
    # Optional header size = 240 bytes (standard PE32+ with 16 data directories)
    opt_size = 240
    hdr_end = pe_off + 24 + opt_size + num_sec * 40
    sec_raw_start = ((hdr_end + 0x1FF) // 0x200) * 0x200

    buf = bytearray(sec_raw_start)
    buf[0:2] = b"MZ"
    struct.pack_into("<I", buf, 0x3C, pe_off)
    buf[pe_off:pe_off + 4] = b"PE\x00\x00"
    # COFF header: Machine=AMD64 (0x8664), NumberOfSections, ..., SizeOfOptionalHeader
    struct.pack_into("<HHIIIHH", buf, pe_off + 4, 0x8664, num_sec, 0, 0, 0, opt_size, 0x22)
    opt_off = pe_off + 24
    struct.pack_into("<H", buf, opt_off, 0x20B)  # PE32+
    struct.pack_into("<I", buf, opt_off + 108, 16)  # NumberOfRvaAndSizes

    # Append extra synthetic data for CLR / Import table inside a .rdata section if needed
    extra_sections = list(sections)
    rva_cursor = 0x1000
    raw_cursor = sec_raw_start
    sec_records = []

    def add_sec(name_b, chars, payload):
        nonlocal rva_cursor, raw_cursor
        aligned = payload + b"\x00" * ((0x200 - (len(payload) % 0x200)) % 0x200)
        if not aligned:
            aligned = b"\x00" * 0x200
        rec = (name_b[:8].ljust(8, b"\x00"), len(payload), rva_cursor, len(aligned), raw_cursor, chars, aligned)
        sec_records.append(rec)
        rva_cursor += ((max(len(aligned), 0x1000) + 0xFFF) // 0x1000) * 0x1000
        raw_cursor += len(aligned)
        return rec

    for name_b, chars, payload in extra_sections:
        add_sec(name_b, chars, payload)

    if is_dotnet or imports:
        meta_rva = rva_cursor
        meta = bytearray(0x400)
        cursor = 0
        if is_dotnet:
            clr_rva = meta_rva + cursor
            clr_flags = 0x00000001 if il_only else 0x00000000
            struct.pack_into("<IHHII", meta, cursor, 72, 2, 5, 0, 0)
            struct.pack_into("<I", meta, cursor + 16, clr_flags)
            # Data Directory #14 (CLR Runtime Header) at opt_off + 112 + 14*8
            struct.pack_into("<II", buf, opt_off + 112 + 14 * 8, clr_rva, 72)
            cursor += 0x80
        if imports:
            imp_rva = meta_rva + cursor
            str_cursor = cursor + (len(imports) + 1) * 20
            for idx, dll_name in enumerate(imports):
                name_rva = meta_rva + str_cursor
                bname = dll_name.encode("ascii") + b"\x00"
                meta[str_cursor:str_cursor + len(bname)] = bname
                str_cursor += len(bname)
                struct.pack_into("<IIIII", meta, cursor + idx * 20, 0, 0, 0, name_rva, 0)
            # Data Directory #1 (Import Table) at opt_off + 112 + 1*8
            struct.pack_into("<II", buf, opt_off + 112 + 1 * 8, imp_rva, (len(imports) + 1) * 20)
        # Re-adjust num_sec in COFF header and rebuild header size if needed
        # Simpler: put .rdata right into sections before computing headers
        return make_minimal_pe64_with_meta(sections, is_dotnet=is_dotnet, il_only=il_only, imports=imports)

    sec_table_off = opt_off + opt_size
    for i, (nb, vsz, rva, rsz, roff, chars, payload) in enumerate(sec_records):
        struct.pack_into("<8sIIIIIIHHI", buf, sec_table_off + i * 40, nb, vsz, rva, rsz, roff, 0, 0, 0, 0, chars)
        buf.extend(payload)
    return bytes(buf)


def make_minimal_pe64_with_meta(sections, *, is_dotnet=False, il_only=True, imports=()):
    all_secs = list(sections) + [(b".rdata", 0x40000040, b"\x00" * 0x400)]
    pe_off = 0x80
    num_sec = len(all_secs)
    opt_size = 240
    hdr_end = pe_off + 24 + opt_size + num_sec * 40
    sec_raw_start = ((hdr_end + 0x1FF) // 0x200) * 0x200
    buf = bytearray(sec_raw_start)
    buf[0:2] = b"MZ"
    struct.pack_into("<I", buf, 0x3C, pe_off)
    buf[pe_off:pe_off + 4] = b"PE\x00\x00"
    struct.pack_into("<HHIIIHH", buf, pe_off + 4, 0x8664, num_sec, 0, 0, 0, opt_size, 0x22)
    opt_off = pe_off + 24
    struct.pack_into("<H", buf, opt_off, 0x20B)
    struct.pack_into("<I", buf, opt_off + 108, 16)

    rva_cursor = 0x1000
    raw_cursor = sec_raw_start
    sec_table_off = opt_off + opt_size

    for i, (name_b, chars, payload) in enumerate(all_secs):
        if i == len(all_secs) - 1:
            meta = bytearray(0x400)
            cursor = 0
            if is_dotnet:
                clr_rva = rva_cursor + cursor
                clr_flags = 0x00000001 if il_only else 0x00000000
                struct.pack_into("<IHHII", meta, cursor, 72, 2, 5, 0, 0)
                struct.pack_into("<I", meta, cursor + 16, clr_flags)
                struct.pack_into("<II", buf, opt_off + 112 + 14 * 8, clr_rva, 72)
                cursor += 0x80
            if imports:
                imp_rva = rva_cursor + cursor
                str_cursor = cursor + (len(imports) + 1) * 20
                for j, dll_name in enumerate(imports):
                    name_rva = rva_cursor + str_cursor
                    bname = dll_name.encode("ascii") + b"\x00"
                    meta[str_cursor:str_cursor + len(bname)] = bname
                    str_cursor += len(bname)
                    struct.pack_into("<IIIII", meta, cursor + j * 20, 0, 0, 0, name_rva, 0)
                struct.pack_into("<II", buf, opt_off + 112 + 1 * 8, imp_rva, (len(imports) + 1) * 20)
            payload = bytes(meta)
        aligned = payload + b"\x00" * ((0x200 - (len(payload) % 0x200)) % 0x200)
        if not aligned:
            aligned = b"\x00" * 0x200
        struct.pack_into(
            "<8sIIIIIIHHI",
            buf,
            sec_table_off + i * 40,
            name_b[:8].ljust(8, b"\x00"),
            len(payload),
            rva_cursor,
            len(aligned),
            raw_cursor,
            0, 0, 0, 0,
            chars,
        )
        buf.extend(aligned)
        rva_cursor += ((max(len(aligned), 0x1000) + 0xFFF) // 0x1000) * 0x1000
        raw_cursor += len(aligned)
    return bytes(buf)


def make_godot_pck(major, minor, patch=0, fmt_ver=2):
    hdr = struct.pack("<4sIIII", b"GDPC", fmt_ver, major, minor, patch) + b"\x00" * 64
    return hdr


def _wb(path, data):
    with open(path, "wb") as f:
        f.write(data)


def _wt(path, text):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


class EngineInspectorTests(unittest.TestCase):
    def test_bundled_compat_index_lookup(self):
        idx = ei.load_compat_index()
        self.assertGreaterEqual(len(idx.get("apps", {})), 150)
        balatro = ei.lookup_compat_index(app_id="2379780", index=idx)
        self.assertIsNotNone(balatro)
        self.assertEqual(balatro["tier"], "L1")
        self.assertEqual(balatro["repack_engine"], "love2d")

        hades2 = ei.lookup_compat_index(app_id="1145350", index=idx)
        self.assertEqual(hades2["tier"], "L0")

        gtav_enh = ei.lookup_compat_index(app_id="3240220", index=idx)
        self.assertEqual(gtav_enh["tier"], "L5")
        self.assertEqual(gtav_enh["anti_cheat"], "battleye")

    def test_appinfo_heuristics_vr_battleye_launcher_legacy(self):
        # VR-only
        r_vr = ei.inspect_appinfo_entry("9990001", {
            "common": {"name": "Synth VR", "onlyvrsupport": 1, "oslist": "windows"},
            "config": {"launch": {"0": {"type": "vr", "executable": "vr.exe"}}},
        })
        self.assertEqual(r_vr["tier"], "L5")
        self.assertEqual(r_vr["engine"], "vr_only")

        # BattlEye _BE.exe
        r_be = ei.inspect_appinfo_entry("9990002", {
            "common": {"name": "Synth Shooter", "oslist": "windows"},
            "config": {"launch": {"0": {"executable": "Bin/Shooter_BE.exe"}}},
        })
        self.assertEqual(r_be["tier"], "L5")
        self.assertEqual(r_be["anti_cheat"], "battleye")

        # EA App URI
        r_ea = ei.inspect_appinfo_entry("9990003", {
            "common": {"name": "Synth EA", "oslist": "windows"},
            "config": {"launch": {"0": {"executable": "steam2ea://launchgame/9990003"}}},
        })
        self.assertEqual(r_ea["tier"], "L4")
        self.assertEqual(r_ea["engine"], "third_party_launcher")

        # Legacy 32-bit Mac zombie
        r_32 = ei.inspect_appinfo_entry("20", {
            "common": {"name": "Team Fortress Classic", "oslist": "windows,macos,linux"},
            "config": {"launch": {"0": {"executable": "hl.exe"}, "1": {"executable": "hl.sh", "config": {"oslist": "macos"}}}},
        })
        self.assertEqual(r_32["tier"], "L3")
        self.assertEqual(r_32["engine"], "legacy_mac_32bit")

    def test_pe_binary_dotnet_drm_and_directx(self):
        with tempfile.TemporaryDirectory() as td:
            # Pure .NET IL_ONLY=1
            il_path = os.path.join(td, "Celeste.exe")
            _wb(il_path, make_minimal_pe64(is_dotnet=True, il_only=True))
            r_il = ei.inspect_pe_binary(il_path)
            self.assertTrue(r_il["is_pe"])
            self.assertTrue(r_il["is_dotnet"])
            self.assertTrue(r_il["is_il_only"])

            # Mixed-mode C++/CLI IL_ONLY=0
            mix_path = os.path.join(td, "Mixed.exe")
            _wb(mix_path, make_minimal_pe64(is_dotnet=True, il_only=False))
            r_mix = ei.inspect_pe_binary(mix_path)
            self.assertTrue(r_mix["is_dotnet"])
            self.assertFalse(r_mix["is_il_only"])

            # Denuvo section + D3D12 import
            den_path = os.path.join(td, "AAA.exe")
            _wb(den_path, make_minimal_pe64(
                sections=[(b".text", 0x60000020, b"\x90" * 64), (b".denuvo", 0x60000020, b"\xCC" * 64)],
                imports=("d3d12.dll",),
            ))
            r_den = ei.inspect_pe_binary(den_path)
            self.assertIn(".denuvo", r_den["drm_markers"])
            self.assertIn("d3d12", r_den["gfx_apis"])

    def test_godot_pck_and_fused_exe_guards(self):
        with tempfile.TemporaryDirectory() as td:
            # Official Godot 4.3.0 fused Windows .exe -> L1
            g_ok = os.path.join(td, "godot_ok")
            os.makedirs(g_ok)
            pck = make_godot_pck(4, 3, 0)
            pe = make_minimal_pe64()
            fused = pe + pck + struct.pack("<Q4s", len(pck), b"GDPC")
            _wb(os.path.join(g_ok, "Game.exe"), fused)
            res_ok = ei.inspect_installed_game(g_ok)
            self.assertEqual(res_ok["tier"], "L1")
            self.assertEqual(res_ok["repack_engine"], "godot")
            self.assertEqual(res_ok["engine_version"], "4.3.0")

            # Custom fork Godot 3.7.0 (like Brotato Windows) -> auto-downgraded to L3
            g_fork = os.path.join(td, "godot_fork")
            os.makedirs(g_fork)
            _wb(os.path.join(g_fork, "Brotato.pck"), make_godot_pck(3, 7, 0))
            res_fork = ei.inspect_installed_game(g_fork)
            self.assertEqual(res_fork["tier"], "L3")
            self.assertFalse(res_fork["repack_supported"])

            # Hybrid Godot 4.3.0 + .gdextension -> auto-downgraded to L3
            g_hyb = os.path.join(td, "godot_hyb")
            os.makedirs(g_hyb)
            _wb(os.path.join(g_hyb, "Game.pck"), make_godot_pck(4, 3, 0))
            _wt(os.path.join(g_hyb, "fmod.gdextension"), "[configuration]\n")
            res_hyb = ei.inspect_installed_game(g_hyb)
            self.assertEqual(res_hyb["tier"], "L3")
            self.assertFalse(res_hyb["repack_supported"])

    def test_love2d_fused_and_unknown_plugin_veto(self):
        with tempfile.TemporaryDirectory() as td:
            zbuf = io.BytesIO()
            with zipfile.ZipFile(zbuf, "w") as zf:
                zf.writestr("main.lua", "local st = require 'luasteam'\nfunction love.draw() end\n")
            fused = make_minimal_pe64() + zbuf.getvalue()

            # Clean Love2D Windows folder -> L1
            d_clean = os.path.join(td, "love_clean")
            os.makedirs(d_clean)
            _wb(os.path.join(d_clean, "Balatro.exe"), fused)
            _wb(os.path.join(d_clean, "love.dll"), make_minimal_pe64())
            _wb(os.path.join(d_clean, "luasteam.dll"), make_minimal_pe64())
            r_clean = ei.inspect_installed_game(d_clean)
            self.assertEqual(r_clean["tier"], "L1")
            self.assertEqual(r_clean["repack_engine"], "love2d")
            self.assertTrue(r_clean["requires_luasteam"])

            # Unknown proprietary x86 plugin -> vetoed to L3
            _wb(os.path.join(d_clean, "proprietary_physics_x64.dll"), make_minimal_pe64())
            r_veto = ei.inspect_installed_game(d_clean)
            self.assertEqual(r_veto["tier"], "L3")
            self.assertFalse(r_veto["repack_supported"])
            self.assertTrue(any("proprietary_physics_x64.dll" in p for p in r_veto["blocking_plugins"]))

    def test_gamemaker_vm_vs_yyc(self):
        with tempfile.TemporaryDirectory() as td:
            # VM build: non-empty CODE chunk (count=5)
            vm_dir = os.path.join(td, "gm_vm")
            os.makedirs(vm_dir)
            gen8 = b"GEN8" + struct.pack("<I", 4) + b"\x00" * 4
            code = b"CODE" + struct.pack("<I", 12) + struct.pack("<III", 5, 0, 0)
            body = gen8 + code
            _wb(os.path.join(vm_dir, "data.win"), b"FORM" + struct.pack("<I", len(body)) + body)
            r_vm = ei.inspect_installed_game(vm_dir)
            self.assertEqual(r_vm["tier"], "L2")
            self.assertEqual(r_vm["engine"], "gamemaker_vm")

            # YYC build: empty CODE chunk (count=0)
            yyc_dir = os.path.join(td, "gm_yyc")
            os.makedirs(yyc_dir)
            code0 = b"CODE" + struct.pack("<I", 4) + struct.pack("<I", 0)
            body0 = gen8 + code0
            _wb(os.path.join(yyc_dir, "data.win"), b"FORM" + struct.pack("<I", len(body0)) + body0)
            r_yyc = ei.inspect_installed_game(yyc_dir)
            self.assertEqual(r_yyc["tier"], "L3")
            self.assertEqual(r_yyc["engine"], "gamemaker_yyc")

    def test_appstore_exclusive_guard_and_love_ufs_heuristics(self):
        # 1. If a custom/stale index claims L0 native Mac but Steam appinfo shows Windows-only, downgrade safely
        stale_index = {
            "apps": {
                "999001": {
                    "app_id": "999001",
                    "name": "Fake AppStore Exclusive",
                    "engine": "decima",
                    "gfx_api": "metal",
                    "tier": "L0",
                    "mac_arm64": True,
                    "win_tier": "L4",
                    "win_gfx_api": "d3d12",
                }
            },
            "title_slugs": {},
        }
        r_guard = ei.inspect_appinfo_entry(999001, {
            "common": {"name": "Fake AppStore Exclusive", "oslist": "windows"},
            "config": {"launch": {"0": {"executable": "ds.exe"}}},
        }, index=stale_index)
        self.assertEqual(r_guard["tier"], "L4")
        self.assertEqual(r_guard["gfx_api"], "d3d12")
        self.assertFalse(r_guard["mac_arm64_known"])

        # 2. Love2D Contents/MacOS/love launch detected offline without index
        r_love = ei.inspect_appinfo_entry(246420, {
            "common": {"name": "Kingdom Rush", "oslist": "windows,macos"},
            "config": {"launch": {"0": {"executable": "Kingdom Rush.app/Contents/MacOS/love"}}},
        }, index={})
        self.assertEqual(r_love["tier"], "L1")
        self.assertEqual(r_love["engine"], "love2d")
        self.assertTrue(r_love["repack_supported"])

        # 3. UFS savefiles infer Unreal / Unity engine offline without index
        r_ue = ei.inspect_appinfo_entry(999002, {
            "common": {"name": "Sample UE Game", "oslist": "windows"},
            "config": {"launch": {"0": {"executable": "Game.exe"}}},
            "ufs": {"savefiles": {"0": {"root": "WinAppDataLocal", "path": "Game/Saved/SaveGames", "pattern": "*.sav"}}},
        }, index={})
        self.assertEqual(r_ue["tier"], "L3")
        self.assertEqual(r_ue["engine"], "unreal")

        r_uni = ei.inspect_appinfo_entry(999003, {
            "common": {"name": "Sample Unity Game", "oslist": "windows"},
            "config": {"launch": {"0": {"executable": "Game.exe"}}},
            "ufs": {"savefiles": {"0": {"root": "WinAppDataLocalLow", "path": "Studio/Game"}}},
        }, index={})
        self.assertEqual(r_uni["tier"], "L3")
        self.assertEqual(r_uni["engine"], "unity_unknown")

        # 4. SDK sample & Realms of Ruin / Subnautica verified corrections in bundled index
        r_sdk = ei.inspect_appinfo_entry(480, {
            "common": {"name": "Spacewar", "oslist": "windows,macos"},
            "config": {"launch": {"0": {"executable": "SteamWorksExample.exe"}}},
        }, index={})
        self.assertEqual(r_sdk["tier"], "L5")

        r_ds = ei.inspect_appinfo_entry(1850570, {
            "common": {"name": "DEATH STRANDING DIRECTOR'S CUT", "oslist": "windows"},
            "config": {"launch": {"0": {"executable": "ds.exe"}}},
        })
        self.assertEqual(r_ds["tier"], "L4")

        r_sub = ei.inspect_appinfo_entry(264710, {
            "common": {"name": "Subnautica", "oslist": "windows,macos"},
        })
        self.assertEqual(r_sub["tier"], "L3")

    def test_fna_monogame_and_dotnet_il_classification_and_safety_gates(self):
        with tempfile.TemporaryDirectory() as td:
            # 1. Clean .NET Framework FNA game -> L2 repack_supported
            fna_dir = os.path.join(td, "Celeste")
            os.makedirs(fna_dir)
            for fn in ("Celeste.exe", "FNA.dll"):
                with open(os.path.join(fna_dir, fn), "wb") as f:
                    f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            for fn in ("SDL2.dll", "FNA3D.dll", "FAudio.dll", "steam_api64.dll"):
                with open(os.path.join(fna_dir, fn), "wb") as f:
                    f.write(make_minimal_pe64(is_dotnet=False))
            r_fna = ei.inspect_installed_game(fna_dir)
            self.assertEqual(r_fna["tier"], "L2")
            self.assertEqual(r_fna["engine"], "fna_monogame")
            self.assertTrue(r_fna["repack_supported"])
            self.assertEqual(r_fna["repack_engine"], "fna")

            # 2. Clean .NET 8 apphost + managed IL entry -> L2 dotnet_il repack_supported
            net8_dir = os.path.join(td, "Net8Game")
            os.makedirs(net8_dir)
            with open(os.path.join(net8_dir, "MyGame.exe"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=False))
            with open(os.path.join(net8_dir, "MyGame.dll"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            with open(os.path.join(net8_dir, "MyGame.runtimeconfig.json"), "w", encoding="utf-8") as f:
                f.write('{"runtimeOptions":{"tfm":"net8.0"}}')
            r_net8 = ei.inspect_installed_game(net8_dir)
            self.assertEqual(r_net8["tier"], "L2")
            self.assertEqual(r_net8["engine"], "dotnet_il")
            self.assertTrue(r_net8["repack_supported"])
            self.assertEqual(r_net8["repack_engine"], "fna")

            # 3. Mixed-mode C++/CLI assembly (IL_ONLY=0) -> downgraded to L3
            mixed_dir = os.path.join(td, "MixedFNA")
            os.makedirs(mixed_dir)
            with open(os.path.join(mixed_dir, "FNA.dll"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            with open(os.path.join(mixed_dir, "Game.exe"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=False))
            r_mixed = ei.inspect_installed_game(mixed_dir)
            self.assertEqual(r_mixed["tier"], "L3")
            self.assertFalse(r_mixed["repack_supported"])

            # 4. Unknown native x86 plugin DLL -> vetoed to L3
            plug_dir = os.path.join(td, "PluginFNA")
            os.makedirs(plug_dir)
            for fn in ("Game.exe", "FNA.dll"):
                with open(os.path.join(plug_dir, fn), "wb") as f:
                    f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            with open(os.path.join(plug_dir, "CustomPhysicsPlugin.dll"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=False))
            r_plug = ei.inspect_installed_game(plug_dir)
            self.assertEqual(r_plug["tier"], "L3")
            self.assertFalse(r_plug["repack_supported"])

            # 5. Self-contained .NET 6/8 runtime native DLLs (Stardew-style) remain L2
            sc_dir = os.path.join(td, "SelfContainedMonoGame")
            os.makedirs(sc_dir)
            with open(os.path.join(sc_dir, "Stardew Valley.exe"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=False))
            with open(os.path.join(sc_dir, "Stardew Valley.dll"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            with open(os.path.join(sc_dir, "MonoGame.Framework.dll"), "wb") as f:
                f.write(make_minimal_pe64(is_dotnet=True, il_only=True))
            with open(os.path.join(sc_dir, "Stardew Valley.runtimeconfig.json"), "w", encoding="utf-8") as f:
                f.write('{"runtimeOptions":{"tfm":"net6.0"}}')
            for rt_dll in (
                "coreclr.dll",
                "clrjit.dll",
                "msquic.dll",
                "System.IO.Compression.Native.dll",
                "Microsoft.DiaSymReader.Native.amd64.dll",
                "libSkiaSharp.dll",
                "liblwjgl_lz4.dll",
            ):
                with open(os.path.join(sc_dir, rt_dll), "wb") as f:
                    f.write(make_minimal_pe64(is_dotnet=False))
            r_sc = ei.inspect_installed_game(sc_dir)
            self.assertEqual(r_sc["tier"], "L2")
            self.assertEqual(r_sc["engine"], "fna_monogame")
            self.assertTrue(r_sc["repack_supported"])
            self.assertEqual(r_sc["repack_engine"], "fna")


if __name__ == "__main__":
    unittest.main()

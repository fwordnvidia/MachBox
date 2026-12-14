#!/usr/bin/env python3
"""[FROZEN IN v0.4.0] Multi-layer game engine, architecture, graphics API, and anti-cheat inspector (Phase 0).

NOTE: Starting in MachBox v0.4.0, `crates/machbox-core` (`crates/machbox-core/src/inspector.rs`)
is the single production source of truth for L0-L5 classification and engine detection across
desktop and iOS. This Python script is frozen for historical regression tests only; new engine
rules must be implemented in `crates/machbox-core`.

Supports:
1. Instant offline lookup via bundled tools/compat_index.json.xz.
2. Zero-network local Steam binary VDF parsing (appinfo.vdf v27-v29, packageinfo.vdf v27-v28).
3. Uninstalled manifest/file-tree sniffing (DepotDownloader -manifest-only / Epic .manifest).
4. Deterministic 4-step local binary anatomy (Mach-O arch + gfx API, PE CLR IL_ONLY + imports +
   DRM/entropy, Godot GDPC, Love2D ZIP + Lua native requires, RPG Maker MV/MZ, Ren'Py,
   GameMaker FORM/CODE VM vs YYC, JVM/JAR, unknown native x86 plugin veto, anti-cheat veto).
"""
import json
import lzma
import math
import os
import plistlib
import re
import struct
import sys
import zipfile
from collections import Counter

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import macho  # noqa: E402

DEFAULT_INDEX_PATH = os.path.join(HERE, "compat_index.json.xz")

BADGE_GREEN = "green_no_jit"
BADGE_YELLOW = "yellow_jit"
BADGE_RED = "red_geek"
BADGE_GRAY = "gray_unsupported"

TIER_TO_BADGE = {
    "L0": BADGE_GREEN,
    "L1": BADGE_GREEN,
    "L2": BADGE_GREEN,
    "L3": BADGE_YELLOW,
    "L4": BADGE_RED,
    "L5": BADGE_GRAY,
}

_INDEX_CACHE = None


def norm_slug(name):
    return re.sub(r"[^a-z0-9]+", "", (name or "").lower())


def load_compat_index(path=DEFAULT_INDEX_PATH):
    global _INDEX_CACHE
    if path == DEFAULT_INDEX_PATH and _INDEX_CACHE is not None:
        return _INDEX_CACHE
    if not path or not os.path.isfile(path):
        return {
            "schema_version": 1,
            "known_replaceable_native_libs": [],
            "anticheat_markers": {},
            "official_godot_minors": ["3.5", "3.6", "4.0", "4.1", "4.2", "4.3", "4.4", "4.5"],
            "legacy_32bit_mac_appids": [],
            "apps": {},
            "title_slugs": {},
        }
    with lzma.open(path, "rb") as f:
        data = json.loads(f.read().decode("utf-8"))
    if path == DEFAULT_INDEX_PATH:
        _INDEX_CACHE = data
    return data


def lookup_compat_index(app_id="", name="", index=None):
    idx = index if index is not None else load_compat_index()
    apps = idx.get("apps") or {}
    aid = str(app_id or "").strip()
    if aid and aid in apps:
        return dict(apps[aid])
    slug = norm_slug(name)
    if slug:
        mapped = (idx.get("title_slugs") or {}).get(slug)
        if mapped and mapped in apps:
            return dict(apps[mapped])
    return None


# ---------------------------------------------------------------------------
# Steam Binary VDF Parsers (appinfo.vdf v27/v28/v29 & packageinfo.vdf v27/v28)
# ---------------------------------------------------------------------------

def _parse_bin_kv_table(buf, off, strings=None):
    """Parse a binary VDF key-value map. If strings is None, keys are inline C strings."""
    out = {}
    n = len(buf)
    while off < n:
        t = buf[off]
        off += 1
        if t == 0x08:
            break
        if strings is not None:
            if off + 4 > n:
                break
            k_idx = struct.unpack_from("<I", buf, off)[0]
            off += 4
            key = strings[k_idx] if k_idx < len(strings) else str(k_idx)
        else:
            end = buf.find(b"\x00", off)
            if end < 0:
                break
            key = buf[off:end].decode("utf-8", errors="replace")
            off = end + 1

        if t == 0x00:
            val, off = _parse_bin_kv_table(buf, off, strings=strings)
        elif t == 0x01:
            end = buf.find(b"\x00", off)
            if end < 0:
                break
            val = buf[off:end].decode("utf-8", errors="replace")
            off = end + 1
        elif t == 0x02:
            if off + 4 > n:
                break
            val = struct.unpack_from("<I", buf, off)[0]
            off += 4
        elif t == 0x03:
            if off + 4 > n:
                break
            val = struct.unpack_from("<f", buf, off)[0]
            off += 4
        elif t == 0x04:
            if off + 4 > n:
                break
            val = struct.unpack_from("<I", buf, off)[0]
            off += 4
        elif t == 0x05:
            end = buf.find(b"\x00\x00", off)
            val = ""
            off = (end + 2) if end >= 0 else n
        elif t == 0x06:
            if off + 4 > n:
                break
            val = struct.unpack_from("<I", buf, off)[0]
            off += 4
        elif t == 0x07:
            if off + 8 > n:
                break
            val = struct.unpack_from("<Q", buf, off)[0]
            off += 8
        elif t == 0x0A:
            if off + 8 > n:
                break
            val = struct.unpack_from("<q", buf, off)[0]
            off += 8
        else:
            break
        out[key] = val
    return out, off


def parse_steam_appinfo_vdf(path):
    """Parse Steam's local binary appinfo.vdf (v27, v28, v29) -> dict[int, dict]."""
    if not path or not os.path.isfile(path):
        return {}
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 12:
        return {}
    magic, _universe = struct.unpack_from("<II", data, 0)
    version = magic & 0xFF
    strings = None
    if version >= 0x29:  # v29 (0x07564429): string table offset at bytes 8..16
        if len(data) < 16:
            return {}
        str_off = struct.unpack_from("<q", data, 8)[0]
        if str_off <= 16 or str_off + 4 > len(data):
            return {}
        str_cnt = struct.unpack_from("<I", data, str_off)[0]
        pos = str_off + 4
        strings = []
        for _ in range(str_cnt):
            end = data.find(b"\x00", pos)
            if end < 0:
                break
            strings.append(data[pos:end].decode("utf-8", errors="replace"))
            pos = end + 1
        cur = 16
        limit = str_off
        entry_hdr = 60  # state(4)+upd(4)+token(8)+sha_txt(20)+change(4)+sha_bin(20)
    elif version == 0x28:  # v28 (0x07564428)
        cur = 8
        limit = len(data)
        entry_hdr = 60
    elif version == 0x27:  # v27 (0x07564427)
        cur = 8
        limit = len(data)
        entry_hdr = 40  # no binary sha1
    else:
        return {}

    apps = {}
    while cur + 8 <= limit:
        appid, size = struct.unpack_from("<II", data, cur)
        if appid == 0:
            break
        body_start = cur + 8
        next_cur = body_start + size
        if next_cur > limit or size < entry_hdr:
            break
        try:
            kv, _ = _parse_bin_kv_table(data, body_start + entry_hdr, strings=strings)
            apps[appid] = kv.get("appinfo", kv)
        except Exception:
            pass
        cur = next_cur
    return apps


def parse_steam_packageinfo_vdf(path):
    """Parse Steam's local binary packageinfo.vdf (v27/v28) -> set[int] of owned AppIDs."""
    if not path or not os.path.isfile(path):
        return set()
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 12:
        return set()
    magic, _universe = struct.unpack_from("<II", data, 0)
    version = magic & 0xFF
    if version == 0x28:
        hdr_len = 36  # pkgid(4)+sha1(20)+changenum(4)+token(8)
    elif version == 0x27:
        hdr_len = 28  # pkgid(4)+sha1(20)+changenum(4)
    else:
        return set()

    cur = 8
    owned = set()
    n = len(data)
    while cur + 4 <= n:
        pkgid = struct.unpack_from("<I", data, cur)[0]
        if pkgid == 0xFFFFFFFF:
            break
        if cur + hdr_len >= n:
            break
        kv, next_cur = _parse_bin_kv_table(data, cur + hdr_len, strings=None)
        if next_cur <= cur:
            break
        cur = next_cur
        sub = kv.get(str(pkgid), kv)
        if isinstance(sub, dict):
            appids_map = sub.get("appids")
            if isinstance(appids_map, dict):
                for v in appids_map.values():
                    try:
                        owned.add(int(v))
                    except (TypeError, ValueError):
                        pass
    return owned


# ---------------------------------------------------------------------------
# Binary Anatomy Helpers (PE, Godot GDPC, Love2D ZIP, GameMaker FORM, Mach-O)
# ---------------------------------------------------------------------------

def _shannon_entropy(blob):
    if not blob:
        return 0.0
    counts = Counter(blob)
    total = float(len(blob))
    return -sum((c / total) * math.log2(c / total) for c in counts.values())


def inspect_pe_binary(path):
    """Pure-Python PE (.exe/.dll) header, CLR .NET IL_ONLY, imports, DRM & entropy inspector."""
    res = {
        "is_pe": False,
        "arch": "unknown",
        "is_dotnet": False,
        "is_il_only": False,
        "sections": [],
        "drm_markers": [],
        "max_exec_entropy": 0.0,
        "imports": [],
        "gfx_apis": [],
        "has_embedded_zip": False,
        "has_embedded_gdpc": False,
    }
    if not path or not os.path.isfile(path):
        return res
    try:
        fsize = os.path.getsize(path)
        with open(path, "rb") as f:
            head = f.read(min(fsize, 65536))
            if len(head) < 0x40 or head[:2] != b"MZ":
                return res
            pe_off = struct.unpack_from("<I", head, 0x3C)[0]
            if pe_off + 24 > len(head) or head[pe_off:pe_off + 4] != b"PE\x00\x00":
                return res
            res["is_pe"] = True
            machine, nsec, _ts, _sym, _nsym, opt_sz, _chars = struct.unpack_from("<HHIIIHH", head, pe_off + 4)
            res["arch"] = {0x8664: "x86_64", 0x014C: "i386", 0xAA64: "arm64"}.get(machine, hex(machine))

            opt_off = pe_off + 24
            if opt_off + opt_sz > len(head):
                f.seek(0)
                head = f.read(min(fsize, max(65536, opt_off + opt_sz + nsec * 40 + 4096)))
            opt_magic = struct.unpack_from("<H", head, opt_off)[0] if opt_sz >= 2 else 0
            is_pe32_plus = (opt_magic == 0x20B)
            dd_off = opt_off + (112 if is_pe32_plus else 96)
            num_rva = struct.unpack_from("<I", head, dd_off - 4)[0] if dd_off <= len(head) else 0

            def get_dd(idx):
                if idx < num_rva and dd_off + (idx + 1) * 8 <= len(head):
                    return struct.unpack_from("<II", head, dd_off + idx * 8)
                return (0, 0)

            imp_rva, imp_sz = get_dd(1)
            clr_rva, clr_sz = get_dd(14)

            sec_off = opt_off + opt_sz
            sections = []
            for i in range(min(nsec, 96)):
                so = sec_off + i * 40
                if so + 40 > len(head):
                    break
                sname = head[so:so + 8].split(b"\x00", 1)[0].decode("latin1", errors="replace")
                vsz, vrva, rsz, roff = struct.unpack_from("<IIII", head, so + 8)
                schars = struct.unpack_from("<I", head, so + 36)[0]
                sections.append((sname, vrva, vsz, roff, rsz, schars))
                res["sections"].append(sname)
                low_s = sname.lower()
                for marker in (".denuvo", ".vmp0", ".vmp1", ".themida", ".bind", ".upx0", ".enigma"):
                    if low_s.startswith(marker):
                        res["drm_markers"].append(sname)

            def rva_to_off(rva):
                for _sn, vrva, vsz, roff, rsz, _sc in sections:
                    span = max(vsz, rsz)
                    if vrva <= rva < vrva + span:
                        return roff + (rva - vrva)
                return None

            # Entropy on executable code sections (sampled up to 256 KB per section)
            for _sn, _vrva, _vsz, roff, rsz, schars in sections:
                if (schars & 0x20000000) and rsz > 0 and roff < fsize:
                    f.seek(roff)
                    sample = f.read(min(rsz, 262144))
                    ent = _shannon_entropy(sample)
                    if ent > res["max_exec_entropy"]:
                        res["max_exec_entropy"] = round(ent, 3)

            # CLR (.NET) Header inspection: Data Directory #14
            if clr_rva and clr_sz >= 16:
                clr_foff = rva_to_off(clr_rva)
                if clr_foff is not None and clr_foff + 20 <= fsize:
                    f.seek(clr_foff)
                    clr_hdr = f.read(20)
                    if len(clr_hdr) >= 20:
                        _cb, _maj, _min, _meta_rva, _meta_sz, flags = struct.unpack_from("<IHHIII", clr_hdr, 0)
                        res["is_dotnet"] = True
                        res["is_il_only"] = bool(flags & 0x00000001)

            # Import Directory Table DLL names
            if imp_rva and imp_sz >= 20:
                imp_foff = rva_to_off(imp_rva)
                if imp_foff is not None and imp_foff < fsize:
                    f.seek(imp_foff)
                    imp_blob = f.read(min(imp_sz + 20, 65536))
                    imports = []
                    for pos in range(0, len(imp_blob) - 19, 20):
                        orig_ft, _ts, _fwd, name_rva, _ft = struct.unpack_from("<IIIII", imp_blob, pos)
                        if orig_ft == 0 and name_rva == 0:
                            break
                        n_foff = rva_to_off(name_rva)
                        if n_foff is not None and n_foff < fsize:
                            f.seek(n_foff)
                            raw_n = f.read(128).split(b"\x00", 1)[0]
                            dll = raw_n.decode("latin1", errors="replace").strip().lower()
                            if dll:
                                imports.append(dll)
                    res["imports"] = sorted(set(imports))
                    gfx = []
                    for dll in res["imports"]:
                        if dll.startswith("d3d12"):
                            gfx.append("d3d12")
                        elif dll.startswith("d3d11"):
                            gfx.append("d3d11")
                        elif dll.startswith("d3d10"):
                            gfx.append("d3d10")
                        elif dll.startswith("d3d9"):
                            gfx.append("d3d9")
                        elif dll.startswith("vulkan"):
                            gfx.append("vulkan")
                        elif dll.startswith("opengl32"):
                            gfx.append("opengl")
                    res["gfx_apis"] = sorted(set(gfx))

            # Check tail for embedded Godot GDPC trailer or Love2D PKZIP EOCD
            tail_sz = min(fsize, 65536)
            f.seek(fsize - tail_sz)
            tail = f.read(tail_sz)
            if len(tail) >= 12 and tail[-4:] == b"GDPC":
                res["has_embedded_gdpc"] = True
            if b"PK\x05\x06" in tail:
                res["has_embedded_zip"] = True
    except OSError:
        pass
    return res


def inspect_godot_pck(path, official_minors=None):
    """Read Godot GDPC header from a .pck file OR an executable with embedded GDPC trailer."""
    res = {
        "is_godot_pck": False,
        "embedded": False,
        "pck_offset": 0,
        "pck_size": 0,
        "fmt_version": 0,
        "major": 0,
        "minor": 0,
        "patch": 0,
        "godot_version": "",
        "is_official_minor": False,
    }
    if not path or not os.path.isfile(path):
        return res
    try:
        fsize = os.path.getsize(path)
        with open(path, "rb") as f:
            hdr = f.read(20)
            if len(hdr) >= 20 and hdr[:4] == b"GDPC":
                fmt_v, maj, minv, patch = struct.unpack_from("<IIII", hdr, 4)
                res.update({
                    "is_godot_pck": True,
                    "embedded": False,
                    "pck_offset": 0,
                    "pck_size": fsize,
                    "fmt_version": fmt_v,
                    "major": maj,
                    "minor": minv,
                    "patch": patch,
                    "godot_version": f"{maj}.{minv}.{patch}",
                })
            elif fsize >= 32:
                f.seek(fsize - 12)
                trailer = f.read(12)
                if trailer[8:12] == b"GDPC":
                    pck_sz = struct.unpack_from("<Q", trailer, 0)[0]
                    pck_off = fsize - 12 - pck_sz
                    if 0 <= pck_off < fsize - 20:
                        f.seek(pck_off)
                        ehdr = f.read(20)
                        if len(ehdr) >= 20 and ehdr[:4] == b"GDPC":
                            fmt_v, maj, minv, patch = struct.unpack_from("<IIII", ehdr, 4)
                            res.update({
                                "is_godot_pck": True,
                                "embedded": True,
                                "pck_offset": pck_off,
                                "pck_size": pck_sz,
                                "fmt_version": fmt_v,
                                "major": maj,
                                "minor": minv,
                                "patch": patch,
                                "godot_version": f"{maj}.{minv}.{patch}",
                            })
        if res["is_godot_pck"]:
            minors = set(official_minors or ("3.0", "3.1", "3.2", "3.3", "3.4", "3.5", "3.6", "4.0", "4.1", "4.2", "4.3", "4.4", "4.5"))
            res["is_official_minor"] = f"{res['major']}.{res['minor']}" in minors
    except OSError:
        pass
    return res


def inspect_love_archive(path):
    """Detect standalone .love ZIP or fused .exe containing a Love2D ZIP (main.lua/conf.lua)."""
    res = {
        "is_love": False,
        "embedded": False,
        "has_main_lua": False,
        "has_conf_lua": False,
        "requires_luasteam": False,
        "requires_https": False,
        "uses_ffi_load": False,
        "entry_count": 0,
    }
    if not path or not os.path.isfile(path):
        return res
    try:
        if not zipfile.is_zipfile(path):
            return res
        with zipfile.ZipFile(path, "r") as zf:
            names = zf.namelist()
            lower_set = {n.lower().lstrip("./") for n in names}
            has_main = "main.lua" in lower_set
            has_conf = "conf.lua" in lower_set
            if not (has_main or has_conf):
                return res
            res["is_love"] = True
            res["has_main_lua"] = has_main
            res["has_conf_lua"] = has_conf
            res["entry_count"] = len(names)
            with open(path, "rb") as fp:
                res["embedded"] = fp.read(2) != b"PK"

            # Scan main.lua, conf.lua, steam/network/engine .lua scripts, and remaining .lua files (up to 250 files)
            lua_files = [n for n in names if n.lower().endswith(".lua")]
            priority = [
                n for n in lua_files
                if n.lower() in ("main.lua", "conf.lua")
                or "/" not in n
                or any(tok in n.lower() for tok in ("steam", "http", "net", "engine/", "init"))
            ]
            priority_set = set(priority)
            others = [n for n in lua_files if n not in priority_set]
            for fn in (priority + others)[:250]:
                try:
                    if zf.getinfo(fn).file_size > 2 * 1024 * 1024:
                        continue
                    txt = zf.read(fn).decode("utf-8", errors="ignore")
                except Exception:
                    continue
                if re.search(r"""require\s*\(?\s*['"]luasteam['"]""", txt):
                    res["requires_luasteam"] = True
                if re.search(r"""require\s*\(?\s*['"]https['"]""", txt):
                    res["requires_https"] = True
                if re.search(r"""ffi\.load\s*\(""", txt):
                    res["uses_ffi_load"] = True
    except (OSError, zipfile.BadZipFile):
        pass
    return res


def inspect_gamemaker_data(path):
    """Inspect GameMaker IFF FORM archive (data.win / game.ios / game.unx) for VM CODE bytecode."""
    res = {
        "is_gamemaker": False,
        "has_code_bytecode": False,
        "chunks": [],
    }
    if not path or not os.path.isfile(path):
        return res
    try:
        fsize = os.path.getsize(path)
        with open(path, "rb") as f:
            hdr = f.read(8)
            if len(hdr) < 8 or hdr[:4] != b"FORM":
                return res
            total_sz = struct.unpack_from("<I", hdr, 4)[0]
            end_pos = min(fsize, 8 + total_sz)
            pos = 8
            seen_gen8 = False
            while pos + 8 <= end_pos:
                f.seek(pos)
                ch = f.read(8)
                if len(ch) < 8:
                    break
                cname = ch[:4].decode("latin1", errors="replace")
                csz = struct.unpack_from("<I", ch, 4)[0]
                res["chunks"].append(cname)
                if cname == "GEN8":
                    seen_gen8 = True
                elif cname in ("CODE", "BCOD"):
                    # In YYC builds CODE chunk exists with 0 entries (size <= 4)
                    if csz > 8:
                        f.seek(pos + 8)
                        cnt_raw = f.read(4)
                        if len(cnt_raw) == 4 and struct.unpack_from("<I", cnt_raw, 0)[0] > 0:
                            res["has_code_bytecode"] = True
                pos += 8 + csz
            res["is_gamemaker"] = seen_gen8
    except OSError:
        pass
    return res


def inspect_macho_graphics(app_path):
    """Inspect a macOS .app bundle's primary executable & frameworks for CPU archs and graphics API."""
    res = {
        "archs": [],
        "gfx_api": "unknown",
        "has_metal": False,
        "has_moltenvk": False,
        "has_opengl": False,
        "has_webkit": False,
        "exe_path": "",
        "all_deps": [],
    }
    if not app_path or not os.path.isdir(app_path):
        return res
    info_p = os.path.join(app_path, "Contents", "Info.plist")
    if not os.path.isfile(info_p):
        return res
    try:
        with open(info_p, "rb") as f:
            info = plistlib.load(f)
    except Exception:
        return res
    exe = info.get("CFBundleExecutable", "")
    exe_p = os.path.join(app_path, "Contents", "MacOS", exe) if exe else ""
    if not exe_p or not os.path.isfile(exe_p):
        return res
    res["exe_path"] = exe_p
    res["archs"] = macho.macho_archs(exe_p)

    # Collect dependents from main executable + top-level dylibs/frameworks inside Contents/Frameworks & MacOS
    scan_bins = [exe_p]
    for sub in ("Frameworks", "MacOS"):
        sdir = os.path.join(app_path, "Contents", sub)
        if not os.path.isdir(sdir):
            continue
        for root, dirs, files in os.walk(sdir):
            depth = root[len(sdir):].count(os.sep)
            if depth > 3:
                dirs[:] = []
                continue
            for fn in files:
                if fn.endswith(".dSYM") or fn.startswith("._"):
                    continue
                fp = os.path.join(root, fn)
                if fp != exe_p and macho.is_macho_binary(fp):
                    scan_bins.append(fp)
                    if len(scan_bins) >= 24:
                        break
            if len(scan_bins) >= 24:
                break

    deps = set()
    non_sdl_deps = set()
    for b in scan_bins:
        bn_low = os.path.basename(b).lower()
        is_sdl_helper = bn_low in ("sdl2", "libsdl2.dylib", "libsdl2-2.0.0.dylib", "sdl3", "libsdl3.dylib") or "/sdl2.framework/" in b.lower() or "/sdl3.framework/" in b.lower()
        try:
            for d in macho.get_dependents(b):
                deps.add(d)
                if not is_sdl_helper:
                    non_sdl_deps.add(d)
        except Exception:
            pass
    res["all_deps"] = sorted(deps)
    joined = "\n".join(deps).lower()
    joined_primary = "\n".join(non_sdl_deps).lower() if non_sdl_deps else joined
    # SDL2/SDL3 frameworks always link Metal.framework for SDL_Metal_CreateView even when
    # the host engine (e.g. LÖVE 11.5) renders exclusively via OpenGL.framework.
    res["has_metal"] = ("/metal.framework/" in joined_primary) or ("/metalkit.framework/" in joined_primary) or ("/metalfx.framework/" in joined_primary)
    res["has_moltenvk"] = "moltenvk" in joined
    res["has_opengl"] = "/opengl.framework/" in joined_primary or "/opengl.framework/" in joined
    res["has_webkit"] = "/webkit.framework/" in joined_primary
    # Also check embedded MoltenVK dylib filename
    if not res["has_moltenvk"]:
        for b in scan_bins:
            if "moltenvk" in os.path.basename(b).lower():
                res["has_moltenvk"] = True
                break

    if res["has_metal"] or res["has_moltenvk"]:
        res["gfx_api"] = "moltenvk" if (res["has_moltenvk"] and not res["has_metal"]) else "metal"
    elif res["has_webkit"]:
        res["gfx_api"] = "webview"
    elif res["has_opengl"]:
        res["gfx_api"] = "opengl"
    return res


# ---------------------------------------------------------------------------
# Helpers: Anti-Cheat & Native Library Whitelist Checking
# ---------------------------------------------------------------------------

def _detect_anticheat_in_paths(rel_paths, index=None):
    idx = index if index is not None else load_compat_index()
    ac_map = idx.get("anticheat_markers") or {}
    lower_paths = [p.replace("\\", "/").lower() for p in rel_paths]
    for ac_name, markers in ac_map.items():
        for p in lower_paths:
            parts = p.split("/")
            base = parts[-1] if parts else p
            for m in markers:
                ml = m.lower()
                if base == ml or ml in parts:
                    return ac_name
    return ""


def _base_lib_stem(filename):
    bn = os.path.basename(filename).lower()
    for ext in (".dll", ".dylib", ".so", ".bundle", ".framework"):
        if bn.endswith(ext):
            bn = bn[:-len(ext)]
            break
    # Strip trailing version suffixes like .0, .2.0, -x64
    bn = re.sub(r"(\.\d+)+$", "", bn)
    return bn


def _find_unknown_native_plugins(native_files, index=None, extra_allowed=()):
    """Return list of non-whitelisted native binary relative paths."""
    idx = index if index is not None else load_compat_index()
    allowed = set(idx.get("known_replaceable_native_libs") or [])
    allowed.update(s.lower() for s in extra_allowed)
    blocking = []
    for rel in native_files:
        stem = _base_lib_stem(rel)
        low_rel = rel.replace("\\", "/").lower()
        # Ignore known runtime subtrees & self-contained .NET runtime native DLLs replaced by host MonoVM
        if any(seg in low_rel for seg in ("/nwjs/", "/swiftshader/", "/locales/", "d3dcompiler", "api-ms-win-", "ext-ms-win-")):
            continue
        if stem in allowed:
            continue
        # Allow versioned SDL2/FMOD/Python/Mono/UnityPlayer + .NET 6/8 self-contained native stems
        if re.match(
            r"^(lib)?(sdl2|fmod|openal|steam_api|eossdk|galaxy|python3|mono|bink2|ogg|vorbis|theora|freetype|mpg123|lua|love|"
            r"coreclr|clrjit|clretwrc|hostfxr|hostpolicy|mscordaccore|mscordbi|mscorrc|dbgshim|msquic|"
            r"microsoft\.diasymreader\.native|system\.io\.compression\.native|system\.globalization\.native|system\.native|"
            r"ucrtbase|vcruntime|msvcp|concrt|skiasharp|lwjgl_lz4)",
            stem,
        ):
            continue
        blocking.append(rel)
    return sorted(set(blocking))


def _make_result(
    tier,
    engine="unknown",
    engine_version="",
    gfx_api="unknown",
    repack_supported=False,
    repack_engine="",
    confidence="heuristic",
    blocking_plugins=None,
    anti_cheat="",
    reason_zh="",
    reason_en="",
    extra=None,
):
    out = {
        "tier": tier,
        "badge": TIER_TO_BADGE.get(tier, BADGE_YELLOW),
        "engine": engine,
        "engine_version": engine_version,
        "gfx_api": gfx_api,
        "repack_supported": bool(repack_supported),
        "repack_engine": repack_engine or "",
        "needs_jit": tier in ("L3", "L4"),
        "confidence": confidence,
        "blocking_plugins": list(blocking_plugins or []),
        "anti_cheat": anti_cheat or "",
        "reason_zh": reason_zh,
        "reason_en": reason_en,
    }
    if extra:
        out.update(extra)
    return out


# ---------------------------------------------------------------------------
# Uninstalled Inspection (appinfo.vdf entry OR manifest file list)
# ---------------------------------------------------------------------------

def inspect_appinfo_entry(app_id, info, index=None):
    """Classify an uninstalled Steam game from local appinfo.vdf + bundled compat_index."""
    idx = index if index is not None else load_compat_index()
    aid = str(app_id)
    common = (info.get("common") or {}) if isinstance(info, dict) else {}
    config = (info.get("config") or {}) if isinstance(info, dict) else {}
    depots = (info.get("depots") or {}) if isinstance(info, dict) else {}
    ufs = (info.get("ufs") or {}) if isinstance(info, dict) else {}
    name = str(common.get("name") or f"App {aid}")

    oslist_raw = str(common.get("oslist") or "").lower()
    os_set = {s.strip() for s in oslist_raw.split(",") if s.strip()}
    osarch = str(common.get("osarch") or "").strip()
    macos_64 = str(common.get("macos_game_64bit") or "").strip()

    launches = []
    launch_types = []
    launch_os = set()
    mac_exes = []
    win_exes = []
    for v in (config.get("launch") or {}).values():
        if not isinstance(v, dict):
            continue
        exe = str(v.get("executable") or "").strip()
        ltype = str(v.get("type") or "").strip().lower()
        lcfg = v.get("config") or {}
        los = str(lcfg.get("oslist") or "").lower() if isinstance(lcfg, dict) else ""
        if exe:
            launches.append(exe)
            if ltype:
                launch_types.append(ltype)
            if "macos" in los or exe.lower().endswith(".app") or ".app/" in exe.lower():
                mac_exes.append(exe)
                launch_os.add("macos")
            if "windows" in los or exe.lower().endswith(".exe"):
                win_exes.append(exe)
                launch_os.add("windows")

    # Depot OS / arch check (count non-empty macOS depots too when manifests specify size)
    mac_depot_64 = False
    mac_depot_32 = False
    has_mac_depot = False
    for k, dv in depots.items():
        if not str(k).isdigit() or not isinstance(dv, dict):
            continue
        dcfg = dv.get("config") or {}
        if not isinstance(dcfg, dict):
            continue
        dos = str(dcfg.get("oslist") or "").lower()
        darch = str(dcfg.get("osarch") or "").strip()
        if "macos" in dos:
            has_mac_depot = True
            if darch == "64":
                mac_depot_64 = True
            elif darch == "32":
                mac_depot_32 = True

    has_macos_on_steam = ("macos" in os_set) or ("macos" in launch_os) or has_mac_depot

    # Extract Steam Cloud UFS savefile hints (Unity / Unreal / Godot / Ren'Py)
    ufs_tokens = []
    for sv in (ufs.get("savefiles") or {}).values() if isinstance(ufs, dict) else ():
        if not isinstance(sv, dict):
            continue
        for fk in ("root", "path", "pattern"):
            val = sv.get(fk)
            if val:
                ufs_tokens.append(str(val).lower())
    joined_ufs = " ".join(ufs_tokens)

    # 1. Check bundled curated index first
    indexed = lookup_compat_index(app_id=aid, name=name, index=idx)
    if indexed:
        tier = indexed["tier"]
        gfx_api = indexed.get("gfx_api", "unknown")
        reason_zh = indexed.get("notes_zh", "")
        reason_en = indexed.get("notes_en", "")
        mac_arm64_known = bool(indexed.get("mac_arm64"))

        # Guard against Mac App Store-exclusive ARM64 builds (e.g. Death Stranding DC):
        # if index claims L0 native Mac but Steam metadata shows zero macOS support,
        # route strictly to the Steam Windows build tier instead of falsely showing L0.
        if tier == "L0" and not has_macos_on_steam:
            tier = indexed.get("win_tier") or ("L4" if indexed.get("win_gfx_api") == "d3d12" else "L3")
            gfx_api = indexed.get("win_gfx_api") or ("d3d12" if tier == "L4" else "d3d11")
            mac_arm64_known = False
            reason_zh = f"原生 ARM64 仅限 Mac App Store 独占，Steam 仅含 Windows 版；{reason_zh}".strip("；")
            reason_en = f"ARM64 Mac build is App Store exclusive; Steam ships Windows-only; {reason_en}".strip("; ")

        repack_eng = indexed.get("repack_engine", "")
        return _make_result(
            tier=tier,
            engine=indexed.get("engine", "unknown"),
            gfx_api=gfx_api,
            repack_supported=bool(repack_eng),
            repack_engine=repack_eng,
            confidence=indexed.get("confidence", "indexed"),
            anti_cheat=indexed.get("anti_cheat", ""),
            reason_zh=reason_zh,
            reason_en=reason_en,
            extra={
                "source": "compat_index",
                "mac_arm64_known": mac_arm64_known,
                "mac_32bit_only": bool(indexed.get("mac_32bit_only")),
            },
        )

    joined_launches = " ".join(launches).lower()

    # Heuristic 0: VR-only titles (common.onlyvrsupport == 1 or every launch entry is VR/OpenXR)
    only_vr = str(common.get("onlyvrsupport") or "").strip() == "1"
    all_vr_launches = bool(launch_types) and all(t in ("vr", "openvr", "othervr", "openxr", "editor") for t in launch_types) and any(t in ("vr", "openvr", "othervr", "openxr") for t in launch_types)
    if only_vr or all_vr_launches:
        return _make_result(
            "L5", engine="vr_only", gfx_api="d3d11", confidence="inspected", anti_cheat="vr_only",
            reason_zh="独占 VR / OpenXR 游戏（无平面屏模式），不支持在 iPhone/iPad 端侧直跑",
            reason_en="VR-only / OpenXR title without flatscreen mode; unsupported on iOS flatscreen",
            extra={"source": "appinfo_vdf", "vr_only": True},
        )

    # Heuristic 0b: SDK sample / Public Test Server empty-oslist stubs
    if "steamworksexample.exe" in joined_launches:
        return _make_result(
            "L5", engine="steamworks_sdk", gfx_api="opengl", confidence="inspected",
            reason_zh="Steamworks SDK 开发测试示例程序，非正式可玩游戏",
            reason_en="Steamworks SDK developer example app; not a playable game",
            extra={"source": "appinfo_vdf"},
        )
    if not os_set and ("public test" in name.lower() or name.lower().endswith(" pts")):
        return _make_result(
            "L5", engine="public_test_client", gfx_api="d3d11", confidence="heuristic",
            reason_zh="测试服 (PTS) 专用客户端（Steam oslist 为空），通常随测试结束停用",
            reason_en="Public Test Server (PTS) client with empty oslist; typically inactive",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 1: Anti-cheat launch executables (EAC, BattlEye _BE.exe, etc.)
    if any(k in joined_launches for k in ("easyanticheat", "start_protected_game", "battleye", "beservice")) or re.search(r"_be\.exe\b", joined_launches):
        ac = "battleye" if ("battleye" in joined_launches or "beservice" in joined_launches or re.search(r"_be\.exe\b", joined_launches)) else "eac"
        return _make_result(
            "L5", engine="native_cpp", gfx_api="d3d11", confidence="heuristic", anti_cheat=ac,
            reason_zh=f"启动项检测到内核反作弊 ({ac.upper()})，端侧不可运行，建议局域网串流",
            reason_en=f"Launch config references kernel anti-cheat ({ac.upper()}); use LAN streaming",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 1b: Third-party mandatory launcher URI (EA App / Ubisoft Connect)
    if any(proto in joined_launches for proto in ("steam2ea://", "uplay://", "ubisoftconnect://")):
        launcher_name = "EA App" if "steam2ea://" in joined_launches else "Ubisoft Connect"
        return _make_result(
            "L4", engine="third_party_launcher", gfx_api="d3d11", confidence="heuristic",
            reason_zh=f"强依赖第三方桌面启动器 ({launcher_name}) 与在线校验，仅限极客模式实验或局域网串流",
            reason_en=f"Requires third-party desktop launcher ({launcher_name}); Geek Mode experimental or LAN streaming",
            extra={"source": "appinfo_vdf", "third_party_launcher": launcher_name},
        )

    # Heuristic 2: JVM / Java launch executable (e.g. jre/bin/javaw.exe)
    if re.search(r"(^|[/\\])(jre|jdk)[/\\]|javaw?(\.exe)?\b|\.jar\b", joined_launches):
        return _make_result(
            "L3", engine="jvm", gfx_api="opengl", confidence="heuristic",
            reason_zh="检测到 Java/JVM 启动项，需 JIT/JVM 运行环境",
            reason_en="Java/JVM launcher detected; requires JIT/JVM runtime",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 2b: Love2D (e.g. Game.app/Contents/MacOS/love or love.exe)
    if "/contents/macos/love" in joined_launches or re.search(r"(^|[/\\])love(\.exe)?\b", joined_launches):
        return _make_result(
            "L1", engine="love2d", gfx_api="opengl", repack_supported=True, repack_engine="love2d",
            confidence="heuristic",
            reason_zh="启动配置含 LÖVE 宿主二进制 (Contents/MacOS/love)，支持 L1 免 JIT 一键换壳",
            reason_en="Love2D host binary detected in launch metadata; supports L1 zero-JIT repack",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 3: Godot utility or .pck hint in launches
    if "godot" in joined_launches:
        return _make_result(
            "L1", engine="godot", gfx_api="metal", repack_supported=True, repack_engine="godot",
            confidence="heuristic",
            reason_zh="启动配置含 Godot 标识（安装后将自动校验 GDPC 版本与插件）",
            reason_en="Godot engine detected in launch metadata (version & plugins verified on install)",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 4: RPG Maker MV/MZ / NW.js
    if re.search(r"\b(nw\.exe|game\.nw|rpgmv|rpgmz)\b", joined_launches):
        return _make_result(
            "L1", engine="rpgmaker", gfx_api="webview", repack_supported=True, repack_engine="rpgmaker",
            confidence="heuristic",
            reason_zh="检测到 NW.js / RPG Maker 特征，支持 L1 原生 WKWebView 免 JIT 换壳",
            reason_en="NW.js / RPG Maker detected; supports L1 WKWebView repack without JIT",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 5: Ren'Py
    if "renpy" in joined_launches or "renpy/" in joined_ufs:
        return _make_result(
            "L1", engine="renpy", gfx_api="opengl", repack_supported=True, repack_engine="renpy",
            confidence="heuristic",
            reason_zh="检测到 Ren'Py 启动或存档特征，支持 L1 免 JIT 换壳",
            reason_en="Ren'Py engine detected; supports L1 zero-JIT repack",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 6: Unreal Engine shipping path OR UFS Saved/SaveGames pattern
    if "binaries/win64/" in joined_launches or "win64-shipping.exe" in joined_launches or "saved/savegames" in joined_ufs:
        return _make_result(
            "L3", engine="unreal", gfx_api="d3d11", confidence="heuristic",
            reason_zh="检测到 Unreal Engine 目录/存档结构，需 L3/L4 JIT 转译（安装后进一步区分 DX11/DX12）",
            reason_en="Unreal Engine layout/save path detected; requires L3/L4 JIT translation",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 7: Legacy 32-bit macOS zombie trap
    legacy_ids = set(idx.get("legacy_32bit_mac_appids") or [])
    if aid in legacy_ids or (
        "macos" in os_set
        and (mac_depot_32 or (not mac_depot_64 and osarch != "64" and macos_64 != "1" and any(e.endswith(".sh") for e in mac_exes)))
    ):
        return _make_result(
            "L3", engine="legacy_mac_32bit", gfx_api="d3d9", confidence="heuristic",
            reason_zh="Steam 标有 Mac 但疑似废弃 32 位包，需改用 Win 版走 L3 转译",
            reason_en="Steam lists macOS but appears to be defunct 32-bit Mac build; use Windows build via L3",
            extra={"source": "appinfo_vdf", "mac_32bit_only": True},
        )

    # Heuristic 8: Paradox dowser launcher (used by both Clausewitz AND Unity games like Lamplighters League)
    if "dowser" in joined_launches:
        return _make_result(
            "L3", engine="paradox_launcher", gfx_api="d3d11", confidence="heuristic",
            reason_zh="Paradox 启动器 (dowser) 封装，安装后将进一步识别底层引擎与 ARM64 切片",
            reason_en="Paradox dowser launcher detected; underlying engine & ARM64 slice verified on install",
            extra={"source": "appinfo_vdf"},
        )

    # Heuristic 8b: Steam Cloud WinAppDataLocalLow / .es3 strongly indicates Unity (engine hint only; keeps safe L3 tier)
    inferred_engine = None
    if "winappdatalocallow" in joined_ufs or "savefile.es3" in joined_ufs:
        inferred_engine = "unity_unknown"
    elif "godot/app_userdata" in joined_ufs:
        inferred_engine = "godot"

    # Heuristic 9: Has macOS 64-bit depot or .app launch -> candidate L0/L3 (cannot know ARM64 vs Intel x86_64 until header check!)
    if has_macos_on_steam and (osarch == "64" or mac_depot_64 or macos_64 == "1" or bool(mac_exes)):
        return _make_result(
            "L3", engine=inferred_engine or "unknown_mac_or_win", gfx_api="unknown", confidence="heuristic",
            reason_zh="提供 macOS 版（未下载无法确认是 ARM64 还是 Intel x86_64，安装或轻量探测主程序头即可确定）",
            reason_en="macOS build listed (ARM64 vs Intel x86_64 unverified until main binary header probe)",
            extra={"source": "appinfo_vdf", "mac_listed_64": True},
        )

    return _make_result(
        "L3", engine=inferred_engine or "windows_x86", gfx_api="d3d11", confidence="heuristic",
        reason_zh="仅 Windows x86 版本（未下载，安装或拉取 Manifest 清单后可识别是否支持 L1/L2 免 JIT 换壳）",
        reason_en="Windows-only title (uninstalled; install or inspect depot manifest to check L1/L2 zero-JIT eligibility)",
        extra={"source": "appinfo_vdf"},
    )


def inspect_file_list(rel_paths, app_id="", name="", index=None):
    """Classify an uninstalled game from its Depot/Manifest relative file list."""
    idx = index if index is not None else load_compat_index()
    norm_paths = [p.replace("\\", "/").lstrip("./") for p in (rel_paths or []) if p]
    low_paths = [p.lower() for p in norm_paths]

    # 1. Anti-cheat veto
    ac = _detect_anticheat_in_paths(norm_paths, index=idx)
    if ac:
        return _make_result(
            "L5", engine="native_cpp", gfx_api="d3d11", confidence="inspected", anti_cheat=ac,
            reason_zh=f"文件清单命中内核反作弊 ({ac.upper()})，不支持端侧运行，建议局域网串流",
            reason_en=f"Manifest contains kernel anti-cheat ({ac.upper()}); use LAN streaming",
        )

    native_bins = [p for p in norm_paths if p.lower().endswith((".dll", ".dylib", ".so", ".bundle"))]
    unknown_native = _find_unknown_native_plugins(native_bins, index=idx)

    # 2. Love2D
    if any(p.endswith(".love") or os.path.basename(p) == "love.dll" or "love.framework/" in p for p in low_paths):
        if unknown_native:
            return _make_result(
                "L3", engine="love2d", gfx_api="opengl", confidence="inspected",
                blocking_plugins=unknown_native[:8],
                reason_zh=f"Love2D 含未知原生插件 ({', '.join(os.path.basename(x) for x in unknown_native[:3])})，降级为 L3",
                reason_en="Love2D with unknown native plugin(s); downgraded to L3",
            )
        return _make_result(
            "L1", engine="love2d", gfx_api="opengl", repack_supported=True, repack_engine="love2d",
            confidence="inspected",
            reason_zh="Love2D 纯 Lua 游戏（无未知原生插件），支持 L1 免 JIT 一键换壳",
            reason_en="Love2D game with no unknown native plugins; supports L1 zero-JIT repack",
        )

    # 3. RPG Maker MV / MZ
    is_mv = any(p.endswith("www/js/rpg_core.js") for p in low_paths)
    is_mz = any(p.endswith("js/rmmz_core.js") for p in low_paths)
    if is_mv or is_mz:
        eng = "rpgmaker_mz" if is_mz else "rpgmaker_mv"
        return _make_result(
            "L1", engine=eng, gfx_api="webview", repack_supported=True, repack_engine="rpgmaker",
            confidence="inspected",
            reason_zh=f"RPG Maker {'MZ' if is_mz else 'MV'} HTML5 游戏，支持 L1 原生 WKWebView 免 JIT 换壳",
            reason_en=f"RPG Maker {'MZ' if is_mz else 'MV'} HTML5 game; supports L1 WKWebView zero-JIT repack",
        )

    # 4. Ren'Py
    if any(p.startswith("renpy/") or "/renpy/" in p for p in low_paths) and any(p.endswith((".rpa", ".rpy", ".rpyb", ".rpyc")) for p in low_paths):
        return _make_result(
            "L1", engine="renpy", gfx_api="opengl", repack_supported=True, repack_engine="renpy",
            confidence="inspected",
            reason_zh="Ren'Py 视觉小说引擎，支持 L1 免 JIT 换壳",
            reason_en="Ren'Py visual novel; supports L1 zero-JIT repack",
        )

    # 5. Godot
    if any(p.endswith(".pck") for p in low_paths):
        has_dotnet = any("data_" in p and p.endswith(".dll") for p in low_paths) or any(p.endswith("godotsharp.dll") for p in low_paths)
        has_gdext = any(p.endswith(".gdextension") or p.endswith(".gdnlib") for p in low_paths)
        if has_dotnet or has_gdext or unknown_native:
            return _make_result(
                "L3", engine="godot_hybrid", gfx_api="vulkan", confidence="inspected",
                blocking_plugins=unknown_native[:8],
                reason_zh="Godot 含 C#/.NET 或原生 GDExtension 插件，无法纯 GDScript 换壳，归入 L3",
                reason_en="Godot with C#/.NET or native GDExtension plugin(s); routed to L3",
            )
        return _make_result(
            "L1", engine="godot", gfx_api="metal", repack_supported=True, repack_engine="godot",
            confidence="inspected",
            reason_zh="Godot 纯 GDScript (.pck) 且无原生扩展，支持 L1 免 JIT 一键换壳",
            reason_en="Pure GDScript Godot (.pck) without native extensions; supports L1 zero-JIT repack",
        )

    # 6. JVM / Java
    if any(p.endswith(".jar") for p in low_paths) and any("jre/" in p or "java" in os.path.basename(p) for p in low_paths):
        return _make_result(
            "L3", engine="jvm", gfx_api="opengl", confidence="inspected",
            reason_zh="Java/JVM (.jar + JRE) 游戏，需 JIT/JVM 运行环境",
            reason_en="Java/JVM (.jar + JRE) game; requires JIT/JVM runtime",
        )

    # 7. FNA / MonoGame
    if any(os.path.basename(p) in ("fna.dll", "monogame.framework.dll", "fna3d.dll") for p in low_paths):
        if unknown_native:
            return _make_result(
                "L3", engine="fna_monogame", gfx_api="opengl", confidence="inspected",
                blocking_plugins=unknown_native[:8],
                reason_zh=f"FNA/MonoGame 含未知原生插件 ({', '.join(os.path.basename(x) for x in unknown_native[:3])})，降级为 L3",
                reason_en="FNA/MonoGame with unknown native plugin(s); downgraded to L3",
            )
        return _make_result(
            "L2", engine="fna_monogame", gfx_api="opengl",
            repack_supported=True, repack_engine="fna", confidence="inspected",
            reason_zh="FNA/MonoGame (.NET IL) 托管游戏，支持 L2 Mono 解释器免 JIT 换壳",
            reason_en="FNA/MonoGame (.NET IL) managed title; supports L2 Mono interpreter zero-JIT repack",
        )

    # 8. Unity Mono vs IL2CPP
    if any("gameassembly.dll" in p or "il2cpp_data/" in p for p in low_paths):
        return _make_result(
            "L3", engine="unity_il2cpp", gfx_api="d3d11", confidence="inspected",
            reason_zh="Unity IL2CPP (x86 原生机器码)，需 L3 转译",
            reason_en="Unity IL2CPP native x86 binary; requires L3 translation",
        )
    if any("_data/managed/assembly-csharp.dll" in p or "/data/managed/assembly-csharp.dll" in p for p in low_paths):
        if unknown_native:
            return _make_result(
                "L3", engine="unity_mono", gfx_api="d3d11", confidence="inspected",
                blocking_plugins=unknown_native[:8],
                reason_zh=f"Unity Mono 含闭源原生插件 ({', '.join(os.path.basename(x) for x in unknown_native[:3])})，降级为 L3",
                reason_en="Unity Mono with proprietary native plugin(s); downgraded to L3",
            )
        return _make_result(
            "L2", engine="unity_mono", gfx_api="d3d11", confidence="inspected",
            reason_zh="Unity Mono 纯托管程序集（无未知原生插件），属 L2 候选",
            reason_en="Clean Unity Mono managed build; L2 candidate",
        )

    # 9. GameMaker
    if any(os.path.basename(p) in ("data.win", "game.ios", "game.unx") for p in low_paths):
        return _make_result(
            "L2", engine="gamemaker_vm", gfx_api="d3d11", confidence="heuristic",
            reason_zh="检测到 GameMaker 数据包（需校验 FORM/CODE 段区分 VM 与 YYC）",
            reason_en="GameMaker data archive detected (inspect FORM/CODE chunk for VM vs YYC)",
        )

    # 10. Unreal
    if any("engine/binaries/" in p or p.endswith(".utoc") for p in low_paths):
        is_ue5 = any(p.endswith(".utoc") or "d3d12core.dll" in p for p in low_paths)
        return _make_result(
            "L4" if is_ue5 else "L3",
            engine="unreal5" if is_ue5 else "unreal4",
            gfx_api="d3d12" if is_ue5 else "d3d11",
            confidence="inspected",
            reason_zh="Unreal Engine 5 (DX12 极客实验区)" if is_ue5 else "Unreal Engine 4 (DX11 L3 转译区)",
            reason_en="Unreal Engine 5 (DX12 Geek Lab)" if is_ue5 else "Unreal Engine 4 (DX11 L3)",
        )

    indexed = lookup_compat_index(app_id=app_id, name=name, index=idx)
    if indexed:
        return _make_result(
            tier=indexed["tier"],
            engine=indexed.get("engine", "unknown"),
            gfx_api=indexed.get("gfx_api", "unknown"),
            repack_supported=bool(indexed.get("repack_engine")),
            repack_engine=indexed.get("repack_engine", ""),
            confidence=indexed.get("confidence", "indexed"),
            anti_cheat=indexed.get("anti_cheat", ""),
            reason_zh=indexed.get("notes_zh", ""),
            reason_en=indexed.get("notes_en", ""),
        )

    return _make_result(
        "L3", engine="native_x86", gfx_api="d3d11", confidence="heuristic",
        reason_zh="原生 x86 程序，归入 L3 兼容转译区",
        reason_en="Native x86 binary; routed to L3 translation",
    )


# ---------------------------------------------------------------------------
# 4-Step Deterministic Local Installed Binary Anatomy Gatekeeper
# ---------------------------------------------------------------------------

def _walk_game_files(root_dir, max_files=4000, max_depth=6):
    rel_paths = []
    if not root_dir or not os.path.isdir(root_dir):
        return rel_paths
    base_depth = root_dir.rstrip(os.sep).count(os.sep)
    for cur, dirs, files in os.walk(root_dir):
        if cur.count(os.sep) - base_depth >= max_depth:
            dirs[:] = []
        # Skip huge asset-only folders that never hold binaries/engine markers
        dirs[:] = [d for d in sorted(dirs) if d not in ("_CodeSignature", "__pycache__", ".git") and not d.endswith(".dSYM")]
        for fn in sorted(files):
            if fn.startswith("._"):
                continue
            full = os.path.join(cur, fn)
            rel_paths.append(os.path.relpath(full, root_dir).replace(os.sep, "/"))
            if len(rel_paths) >= max_files:
                return rel_paths
    return rel_paths


def inspect_installed_game(install_dir, app_path="", app_id="", name="", store="steam", index=None):
    """Run deterministic 4-step binary anatomy on a local game folder or .app/.exe/.love/.pck."""
    idx = index if index is not None else load_compat_index()

    # Support passing a single file (.exe / .love / .pck) or .app directly
    single_file = ""
    if install_dir and os.path.isfile(install_dir):
        single_file = os.path.abspath(install_dir)
        install_dir = os.path.dirname(single_file)
    elif install_dir and install_dir.rstrip(os.sep).endswith(".app") and os.path.isdir(install_dir):
        if not app_path:
            app_path = install_dir

    # Auto-discover primary macOS .app inside install_dir if caller did not pass app_path
    if not app_path and install_dir and os.path.isdir(install_dir):
        helper_words = ("crash", "dowser", "launcher", "unins", "workshoputility", "updater", "helper", "redist")
        cand_apps = []
        base_depth = install_dir.rstrip(os.sep).count(os.sep)
        for cur, dirs, _files in os.walk(install_dir):
            depth = cur.count(os.sep) - base_depth
            apps_here = [d for d in sorted(dirs) if d.endswith(".app")]
            for d in apps_here:
                ap = os.path.join(cur, d)
                if os.path.isfile(os.path.join(ap, "Contents", "Info.plist")):
                    low_d = d.lower()
                    is_helper = any(w in low_d for w in helper_words)
                    cand_apps.append((1 if is_helper else 0, depth, ap))
            # Don't descend inside .app bundles or beyond depth 2
            dirs[:] = [d for d in dirs if not d.endswith(".app") and depth < 2]
        if cand_apps:
            cand_apps.sort()
            app_path = cand_apps[0][2]

    rel_paths = _walk_game_files(install_dir) if install_dir and os.path.isdir(install_dir) else []
    low_map = {p.lower(): p for p in rel_paths}

    # --- Step 1: Anti-cheat veto ---
    ac = _detect_anticheat_in_paths(rel_paths, index=idx)
    if ac:
        return _make_result(
            "L5", engine="native_cpp", gfx_api="d3d11", confidence="inspected", anti_cheat=ac,
            reason_zh=f"本地扫描检测到内核反作弊 ({ac.upper()})，不支持端侧直跑，建议局域网串流",
            reason_en=f"Detected kernel anti-cheat ({ac.upper()}) on disk; use LAN streaming",
        )

    # --- Step 2: Inspect macOS .app bundle if present ---
    mac_gfx = inspect_macho_graphics(app_path) if app_path and os.path.isdir(app_path) else None
    mac_has_arm64 = bool(mac_gfx and "arm64" in mac_gfx["archs"])

    # Detect specific engines inside install_dir / app_path
    love_files = [p for p in rel_paths if p.lower().endswith(".love")]
    pck_files = [p for p in rel_paths if p.lower().endswith(".pck")]
    exe_files = [p for p in rel_paths if p.lower().endswith(".exe")]
    jar_files = [p for p in rel_paths if p.lower().endswith(".jar")]
    gm_files = [p for p in rel_paths if os.path.basename(p).lower() in ("data.win", "game.ios", "game.unx")]

    if single_file:
        bn = os.path.relpath(single_file, install_dir).replace(os.sep, "/")
        if bn.lower().endswith(".love") and bn not in love_files:
            love_files.insert(0, bn)
        elif bn.lower().endswith(".pck") and bn not in pck_files:
            pck_files.insert(0, bn)
        elif bn.lower().endswith(".exe") and bn not in exe_files:
            exe_files.insert(0, bn)

    # Filter out utility .pck / .exe helpers
    def _is_helper(p):
        low = os.path.basename(p).lower()
        return any(w in low for w in ("workshoputility", "crashhandler", "unins", "redist", "dowser", "launcher", "mod-uploader", "mts-launcher"))

    primary_pcks = [p for p in pck_files if not _is_helper(p)] or pck_files
    primary_exes = [p for p in exe_files if not _is_helper(p)] or exe_files

    # Inspect Love2D payload (.love OR fused .exe)
    love_info = None
    love_src = ""
    for lf in love_files:
        li = inspect_love_archive(os.path.join(install_dir, lf))
        if li["is_love"]:
            love_info, love_src = li, lf
            break
    if not love_info:
        for ef in primary_exes[:5]:
            li = inspect_love_archive(os.path.join(install_dir, ef))
            if li["is_love"]:
                love_info, love_src = li, ef
                break

    # Inspect Godot GDPC payload (.pck OR fused .exe)
    godot_info = None
    godot_src = ""
    official_minors = idx.get("official_godot_minors")
    for pf in primary_pcks[:4]:
        gi = inspect_godot_pck(os.path.join(install_dir, pf), official_minors=official_minors)
        if gi["is_godot_pck"]:
            godot_info, godot_src = gi, pf
            break
    if not godot_info:
        for ef in primary_exes[:4]:
            gi = inspect_godot_pck(os.path.join(install_dir, ef), official_minors=official_minors)
            if gi["is_godot_pck"]:
                godot_info, godot_src = gi, ef
                break

    # Check native binary files for unknown x86 plugin veto
    # (Skip Mach-O binaries that ALREADY contain an arm64 slice!)
    x86_native_files = []
    for p in rel_paths:
        low = p.lower()
        if low.endswith(".dll"):
            pe_i = inspect_pe_binary(os.path.join(install_dir, p))
            if pe_i["is_pe"] and not pe_i["is_dotnet"]:
                x86_native_files.append(p)
        elif low.endswith((".dylib", ".so")):
            fp = os.path.join(install_dir, p)
            if macho.is_macho_binary(fp) and "arm64" not in macho.macho_archs(fp):
                x86_native_files.append(p)
        elif ".bundle/contents/macos/" in low:
            fp = os.path.join(install_dir, p)
            if macho.is_macho_binary(fp) and "arm64" not in macho.macho_archs(fp):
                # Report the .bundle path cleanly
                b_idx = low.find(".bundle/")
                x86_native_files.append(p[:b_idx + len(".bundle")])

    unknown_x86 = _find_unknown_native_plugins(x86_native_files, index=idx)

    # --- Step 3A: If a macOS arm64 .app ALREADY exists on disk ---
    if mac_has_arm64:
        engine = "native_arm64"
        eng_ver = ""
        repack_supported = False
        repack_engine = ""
        tier = "L0"
        gfx_api = mac_gfx["gfx_api"]

        if love_info:
            if any(os.path.basename(p).lower() in ("luasteam.so", "luasteam.dylib", "luasteam.dll") for p in rel_paths):
                love_info["requires_luasteam"] = True
            engine = "love2d"
            tier = "L1" if love_info["requires_luasteam"] else "L0"
            repack_supported = True
            repack_engine = "love2d"
            r_zh = (
                "ARM64 Love2D (OpenGL→GLES3 桥接 + 自动注入离线 luasteam 垫片，免 JIT 畅玩)"
                if love_info["requires_luasteam"]
                else "ARM64 Love2D (OpenGL→GLES3 桥接，免 JIT 畅玩)"
            )
            r_en = (
                "ARM64 Love2D (OpenGL->GLES3 bridge + auto offline luasteam shim, zero-JIT)"
                if love_info["requires_luasteam"]
                else "ARM64 Love2D (OpenGL->GLES3 bridge, zero-JIT)"
            )
            return _make_result(
                tier, engine=engine, gfx_api=gfx_api, repack_supported=repack_supported,
                repack_engine=repack_engine, confidence="inspected",
                reason_zh=r_zh, reason_en=r_en,
                extra={"archs": mac_gfx["archs"], "love_src": love_src, "requires_luasteam": love_info["requires_luasteam"]},
            )

        if godot_info:
            has_dotnet = any("data_" in p.lower() and p.lower().endswith(".dll") for p in rel_paths)
            engine = f"godot{godot_info['major']}_dotnet" if has_dotnet else f"godot{godot_info['major']}"
            eng_ver = godot_info["godot_version"]
        elif any("gameassembly.dylib" in p.lower() or "il2cpp_data/" in p.lower() for p in rel_paths):
            engine = "unity_il2cpp"
        elif any("managed/assembly-csharp.dll" in p.lower() for p in rel_paths):
            engine = "unity_mono"

        if gfx_api == "opengl":
            # ARM64 binary using legacy Desktop OpenGL -> runs via MachBox OpenGL->GLES3 bridge
            r_zh = f"原生 ARM64 ({engine}{(' ' + eng_ver) if eng_ver else ''})，使用 OpenGL 需走 OpenGLES3 桥接渲染"
            r_en = f"Native ARM64 ({engine}{(' ' + eng_ver) if eng_ver else ''}) using OpenGL (via OpenGLES3 shim bridge)"
        else:
            r_zh = f"原生 ARM64 {gfx_api.upper()} ({engine}{(' ' + eng_ver) if eng_ver else ''})，免 JIT 原生直跑"
            r_en = f"Native ARM64 {gfx_api.upper()} ({engine}{(' ' + eng_ver) if eng_ver else ''}); zero-JIT native run"

        return _make_result(
            "L0", engine=engine, engine_version=eng_ver, gfx_api=gfx_api,
            repack_supported=False, confidence="inspected",
            reason_zh=r_zh, reason_en=r_en,
            extra={"archs": mac_gfx["archs"]},
        )

    # --- Step 3B: Non-ARM64 (Windows x86/x64 OR Intel-only macOS .app) ---
    # 1. Love2D (Windows fused .exe / standalone .love / Intel-only Mac Love2D .app)
    if love_info:
        if unknown_x86:
            return _make_result(
                "L3", engine="love2d", gfx_api="opengl", confidence="inspected",
                blocking_plugins=unknown_x86[:8],
                reason_zh=f"Love2D 含闭源原生 x86 插件 ({', '.join(os.path.basename(x) for x in unknown_x86[:3])})，自动降级为 L3",
                reason_en="Love2D with proprietary x86 native plugin(s); auto-downgraded to L3",
                extra={"love_src": love_src},
            )
        return _make_result(
            "L1", engine="love2d", gfx_api="opengl", repack_supported=True, repack_engine="love2d",
            confidence="inspected",
            reason_zh="检测到 Love2D 跨平台脚本包（免 JIT 一键换壳至 ARM64 底座 + OpenGLES3 桥接）",
            reason_en="Love2D payload detected; supports 1-click zero-JIT ARM64 repack + OpenGLES3 bridge",
            extra={"love_src": love_src, "requires_luasteam": love_info["requires_luasteam"]},
        )

    # 2. RPG Maker MV / MZ (HTML5 + NW.js)
    is_mv = any(p.endswith("www/js/rpg_core.js") for p in low_map)
    is_mz = any(p.endswith("js/rmmz_core.js") for p in low_map)
    if is_mv or is_mz:
        eng = "rpgmaker_mz" if is_mz else "rpgmaker_mv"
        return _make_result(
            "L1", engine=eng, gfx_api="webview", repack_supported=True, repack_engine="rpgmaker",
            confidence="inspected",
            reason_zh=f"RPG Maker {'MZ' if is_mz else 'MV'} HTML5 游戏，支持 L1 一键替换原生 WKWebView 免 JIT 运行",
            reason_en=f"RPG Maker {'MZ' if is_mz else 'MV'} HTML5 game; supports L1 native WKWebView zero-JIT repack",
        )

    # 3. Ren'Py
    if any(p.startswith("renpy/") or "/renpy/" in p for p in low_map) and any(p.endswith((".rpa", ".rpy", ".rpyb", ".rpyc")) for p in low_map):
        if unknown_x86:
            return _make_result(
                "L3", engine="renpy", gfx_api="opengl", confidence="inspected",
                blocking_plugins=unknown_x86[:8],
                reason_zh="Ren'Py 含未知 x86 原生扩展，降级为 L3",
                reason_en="Ren'Py with unknown x86 native extension; downgraded to L3",
            )
        return _make_result(
            "L1", engine="renpy", gfx_api="opengl", repack_supported=True, repack_engine="renpy",
            confidence="inspected",
            reason_zh="Ren'Py 视觉小说，支持 L1 免 JIT 一键换壳",
            reason_en="Ren'Py visual novel; supports L1 zero-JIT repack",
        )

    # 4. Godot (.pck or fused .exe)
    if godot_info:
        has_dotnet = any("data_" in p and p.endswith(".dll") for p in low_map) or any(p.endswith("godotsharp.dll") for p in low_map)
        has_gdext = any(p.endswith((".gdextension", ".gdnlib")) for p in low_map)
        eng_ver = godot_info["godot_version"]
        if has_dotnet or has_gdext or unknown_x86:
            return _make_result(
                "L3", engine=f"godot{godot_info['major']}_hybrid", engine_version=eng_ver,
                gfx_api="metal" if godot_info["major"] >= 4 else "opengl",
                confidence="inspected", blocking_plugins=unknown_x86[:8],
                reason_zh=f"Godot {eng_ver} 含 C#/.NET 或原生 GDExtension 插件，无法纯脚本换壳，归入 L3",
                reason_en=f"Godot {eng_ver} uses C#/.NET or native GDExtension; routed to L3",
                extra={"godot_src": godot_src},
            )
        if not godot_info["is_official_minor"]:
            return _make_result(
                "L3", engine=f"godot{godot_info['major']}_custom", engine_version=eng_ver,
                gfx_api="opengl" if godot_info["major"] < 4 else "metal",
                confidence="inspected",
                reason_zh=f"Godot 定制分支版本 ({eng_ver}，无官方同版本模板)，为防模块缺失降级为 L3",
                reason_en=f"Custom/forked Godot version ({eng_ver}); downgraded to L3 to avoid missing custom modules",
                extra={"godot_src": godot_src},
            )
        return _make_result(
            "L1", engine=f"godot{godot_info['major']}", engine_version=eng_ver,
            gfx_api="metal" if godot_info["major"] >= 4 else "opengl",
            repack_supported=True, repack_engine="godot", confidence="inspected",
            reason_zh=f"纯 GDScript Godot {eng_ver} (.pck)，无原生扩展，支持 L1 免 JIT 一键换壳",
            reason_en=f"Pure GDScript Godot {eng_ver} (.pck) without native extensions; supports L1 zero-JIT repack",
            extra={"godot_src": godot_src},
        )

    # 5. JVM / Java (.jar + JRE)
    if jar_files and any("jre/" in p or os.path.basename(p) in ("java", "javaw.exe", "java.exe") for p in low_map):
        return _make_result(
            "L3", engine="jvm", gfx_api="opengl", confidence="inspected",
            reason_zh=f"Java/JVM 游戏 ({os.path.basename(jar_files[0])})，需 JIT/JVM 运行环境",
            reason_en=f"Java/JVM game ({os.path.basename(jar_files[0])}); requires JIT/JVM runtime",
        )

    # 6. GameMaker (data.win / game.ios / game.unx)
    if gm_files:
        gm = inspect_gamemaker_data(os.path.join(install_dir, gm_files[0]))
        if gm["is_gamemaker"]:
            if gm["has_code_bytecode"] and not unknown_x86:
                return _make_result(
                    "L2", engine="gamemaker_vm", gfx_api="d3d11", confidence="inspected",
                    reason_zh="GameMaker VM 字节码模式（FORM/CODE 校验通过），属 Phase 2 L2 免 JIT 候选",
                    reason_en="GameMaker VM bytecode verified (non-empty FORM/CODE); Phase 2 L2 candidate",
                )
            return _make_result(
                "L3", engine="gamemaker_yyc" if not gm["has_code_bytecode"] else "gamemaker_vm",
                gfx_api="d3d11", confidence="inspected", blocking_plugins=unknown_x86[:8],
                reason_zh="GameMaker YYC 原生编译或含未知 x86 插件，归入 L3 转译区",
                reason_en="GameMaker YYC native binary or unknown x86 plugin(s); routed to L3",
            )

    # 7. Inspect primary PE .exe (or .NET 6/8 apphost sibling <stem>.dll via .runtimeconfig.json)
    primary_pe = None
    for ef in primary_exes[:4]:
        pi = inspect_pe_binary(os.path.join(install_dir, ef))
        if pi["is_pe"]:
            primary_pe = pi
            break
    if not (primary_pe and primary_pe["is_dotnet"]):
        for lp, orig_p in low_map.items():
            if not lp.endswith(".runtimeconfig.json"):
                continue
            cand_low = lp[: -len(".runtimeconfig.json")] + ".dll"
            if cand_low in low_map:
                pi = inspect_pe_binary(os.path.join(install_dir, low_map[cand_low]))
                if pi["is_pe"] and pi["is_dotnet"]:
                    primary_pe = pi
                    break

    # DRM / heavy packer veto
    if primary_pe and (primary_pe["drm_markers"] or primary_pe["max_exec_entropy"] >= 7.75):
        markers = primary_pe["drm_markers"]
        is_denuvo = any("denuvo" in m.lower() for m in markers)
        if is_denuvo:
            return _make_result(
                "L5", engine="native_cpp", gfx_api=(primary_pe["gfx_apis"][0] if primary_pe["gfx_apis"] else "d3d12"),
                confidence="inspected", anti_cheat="denuvo",
                reason_zh="检测到 Denuvo 强加密区段，端侧 JIT 开销过大，建议局域网串流",
                reason_en="Denuvo DRM section detected; use LAN streaming",
            )

    # 8. .NET FNA / MonoGame / XNA (CLR IL_ONLY verification!)
    has_fna = any(os.path.basename(p) in ("fna.dll", "monogame.framework.dll", "fna3d.dll") for p in low_map)
    if has_fna or (primary_pe and primary_pe["is_dotnet"]):
        if primary_pe and primary_pe["is_dotnet"] and not primary_pe["is_il_only"]:
            return _make_result(
                "L3", engine="dotnet_mixed", gfx_api="d3d11", confidence="inspected",
                reason_zh="检测到混合托管 C++/CLI 程序集 (IL_ONLY=0)，无法纯托管离线 AOT，归入 L3",
                reason_en="Mixed-mode C++/CLI assembly (IL_ONLY=0); downgraded to L3",
            )
        if unknown_x86:
            return _make_result(
                "L3", engine="fna_monogame" if has_fna else "dotnet_il", gfx_api="opengl",
                confidence="inspected", blocking_plugins=unknown_x86[:8],
                reason_zh=f".NET 托管游戏但含未知原生 x86 插件 ({', '.join(os.path.basename(x) for x in unknown_x86[:3])})，降级为 L3",
                reason_en=".NET managed title with unknown native x86 plugin(s); downgraded to L3",
            )
        return _make_result(
            "L2", engine="fna_monogame" if has_fna else "dotnet_il", gfx_api="opengl",
            repack_supported=True, repack_engine="fna",
            confidence="inspected",
            reason_zh="纯 .NET IL 托管程序集 (IL_ONLY=1，无未知原生插件)，支持 L2 Mono 解释器免 JIT 换壳",
            reason_en="Pure .NET IL assembly (IL_ONLY=1, clean native deps); supports L2 Mono interpreter zero-JIT repack",
        )

    # 9. Unity Mono vs IL2CPP
    has_unity_il2cpp = any("gameassembly.dll" in p or "gameassembly.dylib" in p or "il2cpp_data/" in p for p in low_map)
    has_unity_mono = any("managed/assembly-csharp.dll" in p for p in low_map)
    if has_unity_il2cpp:
        return _make_result(
            "L3", engine="unity_il2cpp",
            gfx_api=(mac_gfx["gfx_api"] if mac_gfx and mac_gfx["gfx_api"] != "unknown" else "d3d11"),
            confidence="inspected",
            reason_zh="Unity IL2CPP (x86_64 原生机器码)，需 L3 转译",
            reason_en="Unity IL2CPP x86_64 binary; requires L3 translation",
        )
    if has_unity_mono:
        if unknown_x86:
            return _make_result(
                "L3", engine="unity_mono",
                gfx_api=(mac_gfx["gfx_api"] if mac_gfx and mac_gfx["gfx_api"] != "unknown" else "d3d11"),
                confidence="inspected", blocking_plugins=unknown_x86[:8],
                reason_zh=f"Unity Mono 但含闭源原生 x86 插件 ({', '.join(os.path.basename(x) for x in unknown_x86[:3])})，自动降级为 L3",
                reason_en=f"Unity Mono with proprietary x86 native plugin(s) ({', '.join(os.path.basename(x) for x in unknown_x86[:3])}); downgraded to L3",
            )
        return _make_result(
            "L2", engine="unity_mono",
            gfx_api=(mac_gfx["gfx_api"] if mac_gfx and mac_gfx["gfx_api"] != "unknown" else "d3d11"),
            confidence="inspected",
            reason_zh="Unity Mono 纯托管程序集（无未知原生插件），属 Phase 2 L2 候选",
            reason_en="Clean Unity Mono managed build; Phase 2 L2 candidate",
        )

    # 10. DirectX generation / Unreal / Clausewitz / Fallback
    gfx_api = "unknown"
    if primary_pe and primary_pe["gfx_apis"]:
        if "d3d12" in primary_pe["gfx_apis"] and "d3d11" not in primary_pe["gfx_apis"]:
            gfx_api = "d3d12"
        elif "d3d11" in primary_pe["gfx_apis"]:
            gfx_api = "d3d11"
        elif "vulkan" in primary_pe["gfx_apis"]:
            gfx_api = "vulkan"
        elif "d3d9" in primary_pe["gfx_apis"]:
            gfx_api = "d3d9"
        else:
            gfx_api = primary_pe["gfx_apis"][0]
    elif mac_gfx and mac_gfx["gfx_api"] != "unknown":
        gfx_api = mac_gfx["gfx_api"]

    indexed = lookup_compat_index(app_id=app_id, name=name, index=idx)
    if indexed and indexed["tier"] in ("L3", "L4", "L5"):
        return _make_result(
            tier=indexed["tier"],
            engine=indexed.get("engine", "native_cpp"),
            gfx_api=gfx_api if gfx_api != "unknown" else indexed.get("gfx_api", "d3d11"),
            confidence="inspected",
            anti_cheat=indexed.get("anti_cheat", ""),
            reason_zh=indexed.get("notes_zh", ""),
            reason_en=indexed.get("notes_en", ""),
            extra={"archs": mac_gfx["archs"] if mac_gfx else ([primary_pe["arch"]] if primary_pe else [])},
        )

    if gfx_api == "d3d12":
        return _make_result(
            "L4", engine="native_x86_dx12", gfx_api="d3d12", confidence="inspected",
            reason_zh="纯 DirectX 12 原生 x86_64 游戏，归入 L4 极客实验区",
            reason_en="DirectX 12-only x86_64 binary; routed to L4 Geek Lab",
        )

    archs = mac_gfx["archs"] if mac_gfx else ([primary_pe["arch"]] if primary_pe else [])
    return _make_result(
        "L3", engine="native_x86", gfx_api=gfx_api if gfx_api != "unknown" else "d3d11",
        confidence="inspected",
        reason_zh=f"原生 x86_64 编译游戏 ({gfx_api.upper()})，需 L3 JIT 转译运行",
        reason_en=f"Native x86_64 compiled binary ({gfx_api.upper()}); requires L3 JIT translation",
        extra={"archs": archs},
    )


def main():
    import argparse
    ap = argparse.ArgumentParser(description="Inspect a game directory, .app, .exe, .love, or .pck")
    ap.add_argument("target", help="Game install directory or .app/.exe/.love/.pck path")
    ap.add_argument("--app-id", default="")
    ap.add_argument("--name", default="")
    args = ap.parse_args()
    res = inspect_installed_game(args.target, app_id=args.app_id, name=args.name)
    print(json.dumps(res, indent=2, ensure_ascii=False))


if __name__ == "__main__":
    main()

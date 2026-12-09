#!/usr/bin/env python3
"""Read-only discovery of installed Steam, Epic Games Launcher, and Heroic/Legendary macOS games."""
import json
import os
import plistlib
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import macho  # noqa: E402
import engine_inspector as ei  # noqa: E402

HELPER_PENALTY_WORDS = (
    "utility",
    "crash",
    "helper",
    "updater",
    "launcher",
    "benchmark",
    "mod",
    "editor",
    "uninstall",
    "redist",
    "bootstrap",
    "reporter",
    "setup",
)


def parse_vdf(text):
    """Parse Valve VDF/ACF text into nested Python dicts (case-preserving keys)."""
    tokens = []
    i = 0
    n = len(text)
    if text.startswith("\ufeff"):
        i = 1
    while i < n:
        c = text[i]
        if c in " \t\r\n":
            i += 1
        elif c == "/" and i + 1 < n and text[i + 1] == "/":
            nl = text.find("\n", i + 2)
            i = n if nl < 0 else nl + 1
        elif c in "{}":
            tokens.append(c)
            i += 1
        elif c == '"':
            i += 1
            buf = []
            while i < n:
                ch = text[i]
                if ch == "\\" and i + 1 < n:
                    nxt = text[i + 1]
                    buf.append({"n": "\n", "t": "\t", "r": "\r", "\\": "\\", '"': '"'}.get(nxt, nxt))
                    i += 2
                elif ch == '"':
                    i += 1
                    break
                else:
                    buf.append(ch)
                    i += 1
            tokens.append(("S", "".join(buf)))
        else:
            j = i
            while j < n and text[j] not in ' \t\r\n{}"':
                j += 1
            tokens.append(("S", text[i:j]))
            i = j

    pos = 0
    total = len(tokens)

    def parse_map():
        nonlocal pos
        out = {}
        while pos < total:
            tok = tokens[pos]
            if tok == "}":
                pos += 1
                break
            if isinstance(tok, tuple):
                key = tok[1]
                pos += 1
                if pos < total and tokens[pos] == "{":
                    pos += 1
                    val = parse_map()
                elif pos < total and isinstance(tokens[pos], tuple):
                    val = tokens[pos][1]
                    pos += 1
                else:
                    val = ""
                out[key] = val
            else:
                pos += 1
        return out

    return parse_map()


def load_vdf(path):
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        return parse_vdf(f.read())


def _norm(s):
    return re.sub(r"[^a-z0-9]+", "", (s or "").lower())


def find_app_bundles(root_dir, max_depth=3):
    """Find .app bundle directories under root_dir up to max_depth without descending into .app."""
    apps = []
    if not root_dir or not os.path.isdir(root_dir):
        return apps
    if root_dir.rstrip(os.sep).endswith(".app") and os.path.isdir(os.path.join(root_dir, "Contents")):
        return [os.path.abspath(root_dir)]
    root_depth = root_dir.rstrip(os.sep).count(os.sep)
    for cur, dirs, _ in os.walk(root_dir):
        cur_depth = cur.count(os.sep) - root_depth
        if cur_depth > max_depth:
            dirs[:] = []
            continue
        found = []
        for d in sorted(dirs):
            if d.endswith(".app"):
                p = os.path.join(cur, d)
                if os.path.isdir(os.path.join(p, "Contents")):
                    apps.append(p)
                found.append(d)
        for d in found:
            dirs.remove(d)
    return apps


def select_primary_app(app_paths, game_name="", hint_exe=""):
    """Rank .app bundles so the actual game bundle wins over crash/workshop/updater utilities."""
    if not app_paths:
        return None
    norm_game = _norm(game_name)
    norm_hint = _norm(os.path.splitext(os.path.basename(hint_exe or ""))[0])

    def score(app_p):
        stem = os.path.splitext(os.path.basename(app_p))[0]
        ns = _norm(stem)
        s = 0
        if norm_hint and (ns == norm_hint or norm_hint in ns):
            s += 120
        if norm_game and ns == norm_game:
            s += 100
        elif norm_game and (norm_game in ns or ns in norm_game):
            s += 40
        low = stem.lower()
        for w in HELPER_PENALTY_WORDS:
            if w in low:
                s -= 80
        depth = len(os.path.normpath(app_p).split(os.sep))
        s -= depth * 2
        info_p = os.path.join(app_p, "Contents", "Info.plist")
        if os.path.isfile(info_p):
            try:
                with open(info_p, "rb") as f:
                    info = plistlib.load(f)
                exe = info.get("CFBundleExecutable", "")
                exe_p = os.path.join(app_p, "Contents", "MacOS", exe)
                if exe and os.path.isfile(exe_p):
                    s += 25
                    archs = macho.macho_archs(exe_p)
                    if "arm64" in archs:
                        s += 15
            except Exception:
                pass
        return (s, -len(app_p))

    return max(app_paths, key=score)


def _inspect_app_bundle(app_path):
    """Return (exe_name, bundle_id, version, archs, compatibility) for a macOS .app."""
    if not app_path or not os.path.isdir(app_path):
        return "", "", "", [], "no_macos_app"
    info_p = os.path.join(app_path, "Contents", "Info.plist")
    if not os.path.isfile(info_p):
        return "", "", "", [], "no_macos_app"
    try:
        with open(info_p, "rb") as f:
            info = plistlib.load(f)
    except Exception:
        return "", "", "", [], "no_macos_app"

    exe = info.get("CFBundleExecutable", "") or ""
    bid = info.get("CFBundleIdentifier", "") or ""
    ver = str(info.get("CFBundleShortVersionString") or info.get("CFBundleVersion") or "")
    exe_p = os.path.join(app_path, "Contents", "MacOS", exe) if exe else ""
    if not exe_p or not os.path.isfile(exe_p):
        return exe, bid, ver, [], "no_macos_app"

    archs = macho.macho_archs(exe_p)
    if "arm64" in archs:
        compat = "native" if archs == ["arm64"] else "universal"
    elif "x86_64" in archs or "i386" in archs:
        compat = "intel_only"
    else:
        compat = "unknown"
    return exe, bid, ver, archs, compat


def _find_steam_cover(steam_roots, app_id):
    if not app_id:
        return ""
    names_in_sub = ("library_600x900_2x.jpg", "library_600x900.jpg", "library_capsule.jpg", "header.jpg", "library_hero.jpg")
    flat_names = (f"{app_id}_library_600x900.jpg", f"{app_id}_header.jpg", f"{app_id}_library_hero.jpg")
    for sr in steam_roots:
        lc = os.path.join(sr, "appcache", "librarycache")
        if not os.path.isdir(lc):
            continue
        sub = os.path.join(lc, str(app_id))
        if os.path.isdir(sub):
            for fn in names_in_sub:
                p = os.path.join(sub, fn)
                if os.path.isfile(p):
                    return p
            for fn in sorted(os.listdir(sub)):
                if fn.lower().endswith((".jpg", ".jpeg", ".png")):
                    return os.path.join(sub, fn)
        for fn in flat_names:
            p = os.path.join(lc, fn)
            if os.path.isfile(p):
                return p
    return ""


def _default_steam_candidates():
    home = os.path.expanduser("~")
    cands = [
        os.path.join(home, "Library", "Application Support", "Steam"),
        os.path.join(home, ".local", "share", "Steam"),
        os.path.join(home, ".steam", "steam"),
    ]
    for env_k in ("PROGRAMFILES(X86)", "ProgramFiles(x86)", "PROGRAMFILES", "LOCALAPPDATA"):
        base = os.environ.get(env_k)
        if base:
            cands.append(os.path.join(base, "Steam"))
    if sys.platform == "darwin" and os.path.isdir("/Volumes"):
        try:
            for vol in sorted(os.listdir("/Volumes")):
                vp = os.path.join("/Volumes", vol)
                for sub in ("SteamLibrary", "Steam"):
                    cand = os.path.join(vp, sub)
                    if os.path.isdir(os.path.join(cand, "steamapps")):
                        cands.append(cand)
        except OSError:
            pass
    return cands


def _normalize_library_roots(extra_dirs, subfolder_marker="steamapps"):
    out = []
    for raw in extra_dirs or ():
        if not raw:
            continue
        p = os.path.abspath(os.path.expanduser(raw))
        if not os.path.isdir(p):
            continue
        if os.path.basename(p.rstrip(os.sep)) == subfolder_marker:
            out.append(os.path.dirname(p.rstrip(os.sep)))
        elif os.path.isdir(os.path.join(p, subfolder_marker)):
            out.append(p)
        elif os.path.isdir(os.path.join(p, "SteamLibrary", subfolder_marker)):
            out.append(os.path.join(p, "SteamLibrary"))
        else:
            out.append(p)
    return out


def discover_steam_games(extra_dirs=None, include_defaults=True):
    """Discover installed Steam games from libraryfolders.vdf, appmanifest_*.acf, and extra_dirs."""
    lib_roots = []
    steam_appcache_roots = []
    seen_libs = set()

    def add_lib(p):
        if not p:
            return
        rp = os.path.realpath(p)
        if rp not in seen_libs and os.path.isdir(p):
            seen_libs.add(rp)
            lib_roots.append(p)
            if os.path.isdir(os.path.join(p, "appcache", "librarycache")):
                steam_appcache_roots.append(p)

    seeds = _normalize_library_roots(extra_dirs, "steamapps")
    if include_defaults:
        seeds += _default_steam_candidates()
    for s in seeds:
        if not os.path.isdir(s):
            continue
        add_lib(s)
        vdf = os.path.join(s, "steamapps", "libraryfolders.vdf")
        if os.path.isfile(vdf):
            try:
                parsed = load_vdf(vdf)
                lf = parsed.get("libraryfolders") or parsed.get("LibraryFolders") or parsed
                if isinstance(lf, dict):
                    for val in lf.values():
                        if isinstance(val, dict) and val.get("path"):
                            add_lib(val["path"])
                        elif isinstance(val, str) and os.path.isdir(val):
                            add_lib(val)
            except Exception:
                pass

    games = []
    seen_ids = set()
    for lib in lib_roots:
        steamapps = os.path.join(lib, "steamapps")
        if not os.path.isdir(steamapps):
            continue
        try:
            entries = sorted(os.listdir(steamapps))
        except OSError:
            continue
        for fn in entries:
            if not (fn.startswith("appmanifest_") and fn.endswith(".acf")):
                continue
            acf_path = os.path.join(steamapps, fn)
            try:
                parsed = load_vdf(acf_path)
            except Exception:
                continue
            state = parsed.get("AppState") or parsed
            if not isinstance(state, dict):
                continue
            appid = str(state.get("appid") or "")
            name = state.get("name") or state.get("installdir") or appid
            installdir = state.get("installdir") or ""
            if not appid or appid in seen_ids or not installdir:
                continue
            install_root = os.path.join(steamapps, "common", installdir)
            if not os.path.isdir(install_root):
                continue
            # Filter out Steamworks Common Redistributables
            if appid == "228980":
                continue

            seen_ids.add(appid)
            apps = find_app_bundles(install_root, max_depth=3)
            primary_app = select_primary_app(apps, game_name=name)
            exe, bid, ver, archs, compat = _inspect_app_bundle(primary_app)
            try:
                size_bytes = int(state.get("SizeOnDisk") or 0)
            except ValueError:
                size_bytes = 0
            cover = _find_steam_cover(steam_appcache_roots, appid)
            games.append({
                "store": "steam",
                "source": "steam",
                "app_id": appid,
                "name": name,
                "install_dir": install_root,
                "app_path": primary_app or "",
                "exe_name": exe,
                "bundle_id": bid,
                "version": ver,
                "archs": archs,
                "compatibility": compat,
                "compatible": compat in ("native", "universal"),
                "size_bytes": size_bytes,
                "cover_path": cover,
            })

    return games


def _epic_manifest_dirs(extra_dirs=None, include_defaults=True):
    home = os.path.expanduser("~")
    cands = []
    for d in extra_dirs or ():
        p = os.path.abspath(os.path.expanduser(d))
        if os.path.isdir(os.path.join(p, "Manifests")):
            cands.append(os.path.join(p, "Manifests"))
        elif os.path.isdir(os.path.join(p, "Data", "Manifests")):
            cands.append(os.path.join(p, "Data", "Manifests"))
        elif os.path.basename(p.rstrip(os.sep)) == "Manifests":
            cands.append(p)
    if include_defaults:
        cands += [
            "/Users/Shared/Epic Games/EpicGamesLauncher/Data/Manifests",
            os.path.join(home, "Library", "Application Support", "Epic", "EpicGamesLauncher", "Data", "Manifests"),
        ]
        prog_data = os.environ.get("PROGRAMDATA")
        if prog_data:
            cands.append(os.path.join(prog_data, "Epic", "EpicGamesLauncher", "Data", "Manifests"))
    return [c for c in cands if os.path.isdir(c)]


def _heroic_installed_files(extra_dirs=None, include_defaults=True):
    home = os.path.expanduser("~")
    cands = []
    for d in extra_dirs or ():
        p = os.path.abspath(os.path.expanduser(d))
        for sub in ("installed.json", os.path.join("legendaryConfig", "legendary", "installed.json")):
            cand = os.path.join(p, sub)
            if os.path.isfile(cand):
                cands.append(cand)
    if include_defaults:
        cands += [
            os.path.join(home, "Library", "Application Support", "heroic", "legendaryConfig", "legendary", "installed.json"),
            os.path.join(home, ".config", "heroic", "legendaryConfig", "legendary", "installed.json"),
            os.path.join(home, ".config", "legendary", "installed.json"),
        ]
        appdata = os.environ.get("APPDATA")
        if appdata:
            cands.append(os.path.join(appdata, "heroic", "legendaryConfig", "legendary", "installed.json"))
    return [c for c in cands if os.path.isfile(c)]


def _find_epic_cover(install_loc, app_name, app_path):
    # Check custom cover in install folder or Heroic image cache
    for fn in ("cover.jpg", "cover.png", "hero.jpg", "hero.png"):
        p = os.path.join(install_loc, fn) if install_loc else ""
        if p and os.path.isfile(p):
            return p
    if app_name:
        home = os.path.expanduser("~")
        cache_dir = os.path.join(home, "Library", "Application Support", "heroic", "images-cache")
        if os.path.isdir(cache_dir):
            for fn in sorted(os.listdir(cache_dir)):
                if app_name.lower() in fn.lower() and fn.lower().endswith((".jpg", ".png", ".webp")):
                    return os.path.join(cache_dir, fn)
    return ""


def discover_epic_games(extra_dirs=None, include_defaults=True):
    """Discover installed Epic Games Launcher and Heroic/Legendary games (and custom Epic folders)."""
    games = []
    seen_paths = set()

    def register_epic(source, app_id, name, install_loc, launch_exe="", size_bytes=0, version_hint=""):
        if not install_loc or not os.path.isdir(install_loc):
            return
        rp = os.path.realpath(install_loc)
        if rp in seen_paths:
            return
        seen_paths.add(rp)
        apps = find_app_bundles(install_loc, max_depth=3)
        primary_app = select_primary_app(apps, game_name=name, hint_exe=launch_exe)
        exe, bid, ver, archs, compat = _inspect_app_bundle(primary_app)
        games.append({
            "store": "epic",
            "source": source,
            "app_id": str(app_id or _norm(name)),
            "name": name or os.path.basename(install_loc),
            "install_dir": install_loc,
            "app_path": primary_app or "",
            "exe_name": exe,
            "bundle_id": bid,
            "version": ver or version_hint,
            "archs": archs,
            "compatibility": compat,
            "compatible": compat in ("native", "universal"),
            "size_bytes": int(size_bytes or 0),
            "cover_path": _find_epic_cover(install_loc, app_id, primary_app),
        })

    # 1. Epic Games Launcher .item manifests
    for mdir in _epic_manifest_dirs(extra_dirs, include_defaults=include_defaults):
        try:
            items = sorted(os.listdir(mdir))
        except OSError:
            continue
        for fn in items:
            if not fn.endswith(".item"):
                continue
            try:
                with open(os.path.join(mdir, fn), "r", encoding="utf-8", errors="replace") as f:
                    item = json.load(f)
            except Exception:
                continue
            if not isinstance(item, dict):
                continue
            loc = item.get("InstallLocation") or ""
            name = item.get("DisplayName") or item.get("AppName") or ""
            aid = item.get("CatalogItemId") or item.get("AppName") or os.path.splitext(fn)[0]
            register_epic(
                "epic_launcher",
                aid,
                name,
                loc,
                launch_exe=item.get("LaunchExecutable") or "",
                size_bytes=item.get("InstallSize") or 0,
                version_hint=item.get("AppVersionString") or "",
            )

    # 2. LauncherInstalled.dat
    dat_cands = []
    for d in extra_dirs or ():
        cand = os.path.join(os.path.abspath(os.path.expanduser(d)), "LauncherInstalled.dat")
        if os.path.isfile(cand):
            dat_cands.append(cand)
    if include_defaults:
        dat_cands.append("/Users/Shared/Epic Games/UnrealEngineLauncher/LauncherInstalled.dat")
        prog_data = os.environ.get("PROGRAMDATA")
        if prog_data:
            dat_cands.append(os.path.join(prog_data, "Epic", "UnrealEngineLauncher", "LauncherInstalled.dat"))
    for dat in dat_cands:
        if not os.path.isfile(dat):
            continue
        try:
            with open(dat, "r", encoding="utf-8", errors="replace") as f:
                obj = json.load(f)
            for ent in obj.get("InstallationList", []):
                if isinstance(ent, dict) and ent.get("InstallLocation"):
                    register_epic(
                        "epic_launcher",
                        ent.get("AppName") or ent.get("ArtifactId") or "",
                        ent.get("AppName") or os.path.basename(ent["InstallLocation"]),
                        ent["InstallLocation"],
                        version_hint=ent.get("AppVersion") or "",
                    )
        except Exception:
            pass

    # 3. Heroic / Legendary installed.json
    for jf in _heroic_installed_files(extra_dirs, include_defaults=include_defaults):
        try:
            with open(jf, "r", encoding="utf-8", errors="replace") as f:
                obj = json.load(f)
            if not isinstance(obj, dict):
                continue
            for app_name, meta in obj.items():
                if not isinstance(meta, dict):
                    continue
                loc = meta.get("install_path") or ""
                if not loc:
                    continue
                register_epic(
                    "heroic",
                    meta.get("app_name") or app_name,
                    meta.get("title") or app_name,
                    loc,
                    launch_exe=meta.get("executable") or "",
                    size_bytes=meta.get("install_size") or 0,
                    version_hint=meta.get("version") or "",
                )
        except Exception:
            pass

    # 4. Direct folder scan for /Users/Shared/Epic Games and explicit extra_dirs
    folder_seeds = []
    if include_defaults and sys.platform == "darwin" and os.path.isdir("/Users/Shared/Epic Games"):
        folder_seeds.append("/Users/Shared/Epic Games")
    for d in extra_dirs or ():
        p = os.path.abspath(os.path.expanduser(d))
        if os.path.isdir(p):
            folder_seeds.append(p)
    skip_dirs = {"EpicGamesLauncher", "UnrealEngineLauncher", "DirectXRedist"}
    for base in folder_seeds:
        if base.rstrip(os.sep).endswith(".app"):
            parent = os.path.dirname(base.rstrip(os.sep))
            register_epic("folder", _norm(base), os.path.splitext(os.path.basename(base))[0], parent)
            continue
        try:
            subs = sorted(os.listdir(base))
        except OSError:
            continue
        for sub in subs:
            if sub in skip_dirs or sub.startswith("."):
                continue
            sp = os.path.join(base, sub)
            if not os.path.isdir(sp):
                continue
            rp = os.path.realpath(sp)
            if rp in seen_paths:
                continue
            if sub.endswith(".app") and os.path.isdir(os.path.join(sp, "Contents")):
                register_epic("folder", _norm(sub), os.path.splitext(sub)[0], sp)
            elif find_app_bundles(sp, max_depth=2):
                register_epic("folder", _norm(sub), sub, sp)

    return games


def _enrich_installed_game(g, index=None):
    """Attach Phase 0 compatibility tier, 4-color badge, engine & L1 repack metadata."""
    insp = ei.inspect_installed_game(
        g.get("install_dir") or g.get("app_path") or "",
        app_path=g.get("app_path") or "",
        app_id=g.get("app_id") or "",
        name=g.get("name") or "",
        store=g.get("store") or "steam",
        index=index,
    )
    g.update({
        "installed": True,
        "tier": insp["tier"],
        "badge": insp["badge"],
        "engine": insp["engine"],
        "engine_version": insp["engine_version"],
        "gfx_api": insp["gfx_api"],
        "repack_supported": insp["repack_supported"],
        "repack_engine": insp["repack_engine"],
        "needs_jit": insp["needs_jit"],
        "confidence": insp["confidence"],
        "blocking_plugins": insp["blocking_plugins"],
        "anti_cheat": insp["anti_cheat"],
        "reason_zh": insp["reason_zh"],
        "reason_en": insp["reason_en"],
        "target_path": g.get("app_path") or g.get("install_dir") or "",
    })
    # Keep legacy compatible=True for native/universal AND enable it for L1 zero-JIT repackable titles
    if insp["repack_supported"]:
        g["compatible"] = True
        if not g.get("target_path"):
            g["target_path"] = g.get("install_dir") or ""
    return g


def discover_uninstalled_steam_games(extra_dirs=None, installed_ids=None, include_defaults=True, index=None):
    """Discover owned-but-uninstalled Steam games strictly from local appcache VDFs (zero network, zero PII)."""
    idx = index if index is not None else ei.load_compat_index()
    installed_set = {str(x) for x in (installed_ids or ())}
    roots = _normalize_library_roots(extra_dirs, "steamapps")
    if include_defaults:
        roots += _default_steam_candidates()

    appinfo_path = ""
    pkginfo_path = ""
    cache_roots = []
    seen_r = set()
    for r in roots:
        if not r or not os.path.isdir(r):
            continue
        rp = os.path.realpath(r)
        if rp in seen_r:
            continue
        seen_r.add(rp)
        ac = os.path.join(r, "appcache")
        if os.path.isdir(ac):
            cache_roots.append(r)
            if not appinfo_path and os.path.isfile(os.path.join(ac, "appinfo.vdf")):
                appinfo_path = os.path.join(ac, "appinfo.vdf")
            if not pkginfo_path and os.path.isfile(os.path.join(ac, "packageinfo.vdf")):
                pkginfo_path = os.path.join(ac, "packageinfo.vdf")

    if not appinfo_path:
        return []
    appinfo = ei.parse_steam_appinfo_vdf(appinfo_path)
    owned_ids = ei.parse_steam_packageinfo_vdf(pkginfo_path) if pkginfo_path else set(appinfo.keys())

    out = []
    for aid_int in sorted(owned_ids):
        aid = str(aid_int)
        if aid in installed_set or aid == "228980":
            continue
        info = appinfo.get(aid_int)
        if not info:
            continue
        common = info.get("common") or {}
        if str(common.get("type") or "").lower() != "game":
            continue
        name = str(common.get("name") or f"App {aid}")
        insp = ei.inspect_appinfo_entry(aid, info, index=idx)
        cover = _find_steam_cover(cache_roots, aid)
        out.append({
            "store": "steam",
            "source": "steam_uninstalled",
            "installed": False,
            "app_id": aid,
            "name": name,
            "install_dir": "",
            "app_path": "",
            "target_path": "",
            "exe_name": "",
            "bundle_id": "",
            "version": "",
            "archs": [],
            "compatibility": "uninstalled",
            "compatible": False,
            "size_bytes": 0,
            "cover_path": cover,
            "tier": insp["tier"],
            "badge": insp["badge"],
            "engine": insp["engine"],
            "engine_version": insp["engine_version"],
            "gfx_api": insp["gfx_api"],
            "repack_supported": insp["repack_supported"],
            "repack_engine": insp["repack_engine"],
            "needs_jit": insp["needs_jit"],
            "confidence": insp["confidence"],
            "blocking_plugins": insp["blocking_plugins"],
            "anti_cheat": insp["anti_cheat"],
            "reason_zh": insp["reason_zh"],
            "reason_en": insp["reason_en"],
        })
    return out


def discover_all_games(
    stores=("steam", "epic"),
    extra_steam_dirs=None,
    extra_epic_dirs=None,
    include_defaults=True,
    include_uninstalled=False,
):
    """Discover and merge games from Steam and Epic/Heroic, sorted by Phase 0 tier & compatibility."""
    stores_set = {s.lower() for s in stores}
    idx = ei.load_compat_index()
    out = []
    installed_steam_ids = set()
    if "steam" in stores_set or "all" in stores_set:
        st_games = discover_steam_games(extra_dirs=extra_steam_dirs, include_defaults=include_defaults)
        for g in st_games:
            _enrich_installed_game(g, index=idx)
            if g.get("app_id"):
                installed_steam_ids.add(str(g["app_id"]))
        out.extend(st_games)
        if include_uninstalled:
            out.extend(
                discover_uninstalled_steam_games(
                    extra_dirs=extra_steam_dirs,
                    installed_ids=installed_steam_ids,
                    include_defaults=include_defaults,
                    index=idx,
                )
            )
    if "epic" in stores_set or "all" in stores_set:
        ep_games = discover_epic_games(extra_dirs=extra_epic_dirs, include_defaults=include_defaults)
        for g in ep_games:
            _enrich_installed_game(g, index=idx)
        out.extend(ep_games)

    compat_rank = {"native": 0, "universal": 1, "intel_only": 2, "unknown": 3, "no_macos_app": 4, "uninstalled": 5}
    tier_rank = {"L0": 0, "L1": 1, "L2": 2, "L3": 3, "L4": 4, "L5": 5}
    seen_apps = set()
    deduped = []
    for g in out:
        key = os.path.realpath(g["app_path"]) if g.get("app_path") else (g["store"], g["app_id"], g.get("install_dir", ""))
        if key in seen_apps:
            continue
        seen_apps.add(key)
        deduped.append(g)

    deduped.sort(
        key=lambda g: (
            0 if g.get("installed", True) else 1,
            tier_rank.get(g.get("tier", "L3"), 9),
            compat_rank.get(g.get("compatibility", "unknown"), 9),
            g["name"].lower(),
            g["store"],
        )
    )
    return deduped

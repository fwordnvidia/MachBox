#!/usr/bin/env python3
"""[FROZEN IN v0.4.0] MachBox Cross-Platform Safe Save Vault, Time Machine Backup, 1-Click Rollback & Sync.

NOTE: Starting in MachBox v0.4.0, `crates/machbox-core` (`crates/machbox-core/src/save_vault.rs`)
is the single production source of truth for Save Vault safety checks, snapshot integrity, and
rollback logic. This Python module is frozen for historical regression tests only.
"""
import base64
import hashlib
import http.client
import io
import json
import os
import pathlib
import platform
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import xml.etree.ElementTree as ET
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)
import store_discovery  # noqa: E402

EXCLUDED_DIRS = {
    "MacContainer",
    "PSOCache",
    "ShaderCache",
    "Caches",
    "Cache",
    "GPUCache",
    "Code Cache",
    "Logs",
    "SplashScreen",
}

EXCLUDED_SUFFIXES = (
    ".tmp",
    ".part",
    ".lock",
    ".metallib",
    ".metal",
    ".icloud",
)

KNOWN_GAME_SAVES = [
    {
        "game_id": "hades_ii",
        "name": "Hades II",
        "steam_appid": "1145350",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/Supergiant Games/Hades II"],
        "win_paths": ["%USERPROFILE%/Saved Games/Hades II"],
        "ios_rel_path": "Library/Application Support/Supergiant Games/Hades II",
        "process_names": ["Hades II", "HadesII", "Hades II.exe"],
    },
    {
        "game_id": "hades",
        "name": "Hades",
        "steam_appid": "1145360",
        "epic_app_name": "Hades",
        "mac_paths": ["~/Library/Application Support/Supergiant Games/Hades"],
        "win_paths": ["%USERPROFILE%/Documents/Saved Games/Hades", "%USERPROFILE%/Saved Games/Hades"],
        "ios_rel_path": "Library/Application Support/Supergiant Games/Hades",
        "process_names": ["Hades", "Hades.exe"],
    },
    {
        "game_id": "balatro",
        "name": "Balatro",
        "steam_appid": "2379780",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/Balatro"],
        "win_paths": ["%APPDATA%/Balatro"],
        "ios_rel_path": "Library/Application Support/Balatro",
        "process_names": ["Balatro", "Balatro.exe"],
    },
    {
        "game_id": "hollow_knight",
        "name": "Hollow Knight",
        "steam_appid": "367520",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/unity.Team Cherry.Hollow Knight"],
        "win_paths": ["%USERPROFILE%/AppData/LocalLow/Team Cherry/Hollow Knight"],
        "ios_rel_path": "Library/Application Support/unity.Team Cherry.Hollow Knight",
        "process_names": ["hollow_knight", "Hollow Knight", "hollow_knight.exe"],
    },
    {
        "game_id": "stardew_valley",
        "name": "Stardew Valley",
        "steam_appid": "413150",
        "epic_app_name": "",
        "mac_paths": ["~/.config/StardewValley/Saves", "~/Library/Application Support/StardewValley/Saves"],
        "win_paths": ["%APPDATA%/StardewValley/Saves"],
        "ios_rel_path": "Library/Application Support/StardewValley/Saves",
        "process_names": ["Stardew Valley", "StardewModdingAPI", "Stardew Valley.exe"],
    },
    {
        "game_id": "celeste",
        "name": "Celeste",
        "steam_appid": "504230",
        "epic_app_name": "Celeste",
        "mac_paths": ["~/Library/Application Support/Celeste/Saves"],
        "win_paths": ["%LOCALAPPDATA%/Celeste/Saves"],
        "ios_rel_path": "Library/Application Support/Celeste/Saves",
        "process_names": ["Celeste", "Celeste.exe"],
    },
    {
        "game_id": "slay_the_spire",
        "name": "Slay the Spire",
        "steam_appid": "646570",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/SlayTheSpire"],
        "win_paths": ["%LOCALAPPDATA%/SlayTheSpire"],
        "ios_rel_path": "Documents/Saves/SlayTheSpire",
        "process_names": ["SlayTheSpire", "Slay the Spire", "SlayTheSpire.exe"],
    },
    {
        "game_id": "dead_cells",
        "name": "Dead Cells",
        "steam_appid": "588650",
        "epic_app_name": "Dead Cells",
        "mac_paths": ["~/Library/Application Support/Dead Cells"],
        "win_paths": ["%LOCALAPPDATA%/Dead Cells"],
        "ios_rel_path": "Library/Application Support/Dead Cells",
        "process_names": ["deadcells", "Dead Cells", "deadcells.exe"],
    },
    {
        "game_id": "factorio",
        "name": "Factorio",
        "steam_appid": "427520",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/factorio/saves"],
        "win_paths": ["%APPDATA%/Factorio/saves"],
        "ios_rel_path": "Library/Application Support/factorio/saves",
        "process_names": ["factorio", "Factorio", "factorio.exe"],
    },
    {
        "game_id": "terraria",
        "name": "Terraria",
        "steam_appid": "105600",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/Terraria"],
        "win_paths": ["%USERPROFILE%/Documents/My Games/Terraria"],
        "ios_rel_path": "Library/Application Support/Terraria",
        "process_names": ["Terraria", "Terraria.bin.osx", "Terraria.exe"],
    },
    {
        "game_id": "dave_the_diver",
        "name": "DAVE THE DIVER",
        "steam_appid": "1868140",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/nexon/DAVE THE DIVER"],
        "win_paths": ["%USERPROFILE%/AppData/LocalLow/nexon/DAVE THE DIVER"],
        "ios_rel_path": "Library/Application Support/nexon/DAVE THE DIVER",
        "process_names": ["DaveTheDiver", "DAVE THE DIVER", "DaveTheDiver.exe"],
    },
    {
        "game_id": "disco_elysium",
        "name": "Disco Elysium",
        "steam_appid": "632470",
        "epic_app_name": "Disco Elysium",
        "mac_paths": ["~/Library/Application Support/unity.ZAUM Studio.Disco Elysium/SaveGames"],
        "win_paths": ["%USERPROFILE%/AppData/LocalLow/ZAUM Studio/Disco Elysium/SaveGames"],
        "ios_rel_path": "Library/Application Support/unity.ZAUM Studio.Disco Elysium/SaveGames",
        "process_names": ["Disco Elysium", "DiscoElysium", "Disco Elysium.exe"],
    },
    {
        "game_id": "baldurs_gate_3",
        "name": "Baldur's Gate 3",
        "steam_appid": "1086940",
        "epic_app_name": "",
        "mac_paths": ["~/Documents/Larian Studios/Baldur's Gate 3/PlayerProfiles/Public/Savegames/Story"],
        "win_paths": ["%LOCALAPPDATA%/Larian Studios/Baldur's Gate 3/PlayerProfiles/Public/Savegames/Story"],
        "ios_rel_path": "Documents/Saves/BG3",
        "process_names": ["Baldur's Gate 3", "bg3", "bg3.exe", "bg3_dx11.exe"],
    },
    {
        "game_id": "subnautica",
        "name": "Subnautica",
        "steam_appid": "264710",
        "epic_app_name": "Subnautica",
        "mac_paths": ["~/Library/Application Support/Unknown Worlds/Subnautica/Subnautica/SavedGames"],
        "win_paths": ["%USERPROFILE%/AppData/LocalLow/Unknown Worlds/Subnautica/Subnautica/SavedGames"],
        "ios_rel_path": "Library/Application Support/Unknown Worlds/Subnautica/Subnautica/SavedGames",
        "process_names": ["Subnautica", "Subnautica.exe"],
    },
    {
        "game_id": "tunic",
        "name": "TUNIC",
        "steam_appid": "553420",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/unity.Andrew Shouldice.Secret Legend/SAVES"],
        "win_paths": ["%USERPROFILE%/AppData/LocalLow/Andrew Shouldice/Secret Legend/SAVES"],
        "ios_rel_path": "Library/Application Support/unity.Andrew Shouldice.Secret Legend/SAVES",
        "process_names": ["Secret Legend", "TUNIC", "Secret Legend.exe"],
    },
    {
        "game_id": "cuphead",
        "name": "Cuphead",
        "steam_appid": "268910",
        "epic_app_name": "",
        "mac_paths": ["~/Library/Application Support/unity.Studio MDHR.Cuphead"],
        "win_paths": ["%APPDATA%/Cuphead"],
        "ios_rel_path": "Library/Application Support/unity.Studio MDHR.Cuphead",
        "process_names": ["Cuphead", "Cuphead.exe"],
    },
]


def get_vault_root():
    env = os.environ.get("MACHBOX_SAVE_VAULT_DIR", "").strip()
    if env:
        return os.path.abspath(os.path.expanduser(env))
    return os.path.abspath(os.path.expanduser("~/Documents/MachBox_SaveVault"))


def safe_game_id(game_id):
    cleaned = re.sub(r"[^a-zA-Z0-9._-]+", "_", (game_id or "default").strip())
    return cleaned.strip("._") or "default"


def _expand_path(raw):
    if not raw:
        return ""
    s = os.path.expandvars(str(raw))
    # Expand %VAR% even on non-Windows hosts if present in env or map cleanly
    def _repl(m):
        k = m.group(1)
        if k in os.environ:
            return os.environ[k]
        home = os.path.expanduser("~")
        fallback = {
            "USERPROFILE": home,
            "APPDATA": os.path.join(home, "AppData", "Roaming"),
            "LOCALAPPDATA": os.path.join(home, "AppData", "Local"),
        }
        return fallback.get(k, m.group(0))

    s = re.sub(r"%([A-Za-z0-9_]+)%", _repl, s)
    return os.path.abspath(os.path.expanduser(s))


def _atomic_write_bytes(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".mc_tmp_", dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_path, path)
    except Exception:
        try:
            if os.path.exists(tmp_path):
                os.remove(tmp_path)
        except Exception:
            pass
        raise


def _atomic_write_json(path, obj):
    blob = (json.dumps(obj, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    _atomic_write_bytes(path, blob)


def _read_json(path, default=None):
    try:
        with open(path, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {} if default is None else default


def _default_icloud_dir():
    base = os.path.expanduser("~/Library/Mobile Documents/com~apple~CloudDocs")
    if platform.system().lower() == "darwin" and os.path.isdir(base):
        cand = os.path.join(base, "MachBox_Saves")
        return cand
    return ""


def default_config():
    sys_name = platform.system().lower()
    icloud = _default_icloud_dir()
    channel = "icloud" if (sys_name == "darwin" and icloud) else "lan"
    return {
        "safety_mode": "safe_confirm",  # safe_confirm | pc_readonly | auto_apply
        "channel": channel,             # lan | icloud | webdav
        "icloud_dir": icloud,
        "webdav": {
            "url": "",
            "username": "",
            "password": "",
            "remote_path": "/MachBox_Saves",
        },
        "max_snapshots": 20,
        "custom_games": {},
    }


def _config_path():
    return os.path.join(get_vault_root(), "save_vault_config.json")


def load_config():
    cfg = default_config()
    raw = _read_json(_config_path(), {})
    if isinstance(raw, dict):
        if raw.get("safety_mode") in ("safe_confirm", "pc_readonly", "auto_apply"):
            cfg["safety_mode"] = raw["safety_mode"]
        if raw.get("channel") in ("lan", "icloud", "webdav"):
            cfg["channel"] = raw["channel"]
        if isinstance(raw.get("icloud_dir"), str):
            cfg["icloud_dir"] = raw["icloud_dir"]
        if isinstance(raw.get("webdav"), dict):
            wd = dict(cfg["webdav"])
            for k in ("url", "username", "password", "remote_path"):
                if isinstance(raw["webdav"].get(k), str):
                    wd[k] = raw["webdav"][k]
            cfg["webdav"] = wd
        if isinstance(raw.get("max_snapshots"), int) and 3 <= raw["max_snapshots"] <= 200:
            cfg["max_snapshots"] = raw["max_snapshots"]
        if isinstance(raw.get("custom_games"), dict):
            cfg["custom_games"] = raw["custom_games"]
    return cfg


def save_config(patch):
    cfg = load_config()
    if isinstance(patch, dict):
        if patch.get("safety_mode") in ("safe_confirm", "pc_readonly", "auto_apply"):
            cfg["safety_mode"] = patch["safety_mode"]
        if patch.get("channel") in ("lan", "icloud", "webdav"):
            cfg["channel"] = patch["channel"]
        if "icloud_dir" in patch and isinstance(patch["icloud_dir"], str):
            cfg["icloud_dir"] = _expand_path(patch["icloud_dir"]) if patch["icloud_dir"].strip() else ""
        if isinstance(patch.get("webdav"), dict):
            wd = dict(cfg["webdav"])
            for k in ("url", "username", "password", "remote_path"):
                if k in patch["webdav"] and isinstance(patch["webdav"][k], str):
                    wd[k] = patch["webdav"][k].strip() if k != "password" else patch["webdav"][k]
            if not wd["remote_path"]:
                wd["remote_path"] = "/MachBox_Saves"
            if not wd["remote_path"].startswith("/"):
                wd["remote_path"] = "/" + wd["remote_path"]
            cfg["webdav"] = wd
        if isinstance(patch.get("max_snapshots"), int) and 3 <= patch["max_snapshots"] <= 200:
            cfg["max_snapshots"] = patch["max_snapshots"]
        if isinstance(patch.get("custom_games"), dict):
            cfg["custom_games"] = patch["custom_games"]
    _atomic_write_json(_config_path(), cfg)
    return cfg


def public_config():
    """Config redacted only if needed, keeping UI editable."""
    return load_config()


def should_exclude_rel_path(rel_path):
    if not rel_path:
        return True
    norm = rel_path.replace("\\", "/").strip("/")
    if not norm:
        return True
    parts = [p for p in norm.split("/") if p]
    if any(p in ("..", ".") for p in parts):
        return True
    for p in parts:
        if p in EXCLUDED_DIRS or p.startswith(".cloudsync_tmp"):
            return True
    base = parts[-1]
    if base == ".DS_Store" or base.startswith("._"):
        return True
    low = base.lower()
    if any(low.endswith(suf) for suf in EXCLUDED_SUFFIXES):
        return True
    return False


def _game_vault_dir(game_id):
    return os.path.join(get_vault_root(), "games", safe_game_id(game_id))


def _game_meta_path(game_id):
    return os.path.join(_game_vault_dir(game_id), "meta.json")


def _game_snapshots_dir(game_id):
    return os.path.join(_game_vault_dir(game_id), "snapshots")


def _game_staged_dir(game_id):
    return os.path.join(_game_vault_dir(game_id), "staged")


def load_game_meta(game_id):
    sid = safe_game_id(game_id)
    meta = _read_json(_game_meta_path(sid), {})
    if not isinstance(meta, dict):
        meta = {}
    meta.setdefault("game_id", sid)
    meta.setdefault("name", game_id)
    meta.setdefault("pc_save_dir", "")
    meta.setdefault("ios_rel_path", "Documents/Saves")
    meta.setdefault("store", "custom")
    meta.setdefault("steam_appid", "")
    meta.setdefault("process_names", [])
    meta.setdefault("base_hash", "")
    meta.setdefault("generation", 0)
    meta.setdefault("last_sync_at", 0)
    meta.setdefault("snapshots", [])
    meta.setdefault("staged_mobile", None)
    return meta


def save_game_meta(game_id, meta):
    sid = safe_game_id(game_id)
    _atomic_write_json(_game_meta_path(sid), meta)
    return meta


def register_custom_game(game_id, name, pc_save_dir, ios_rel_path="", store="custom", process_names=None, steam_appid=""):
    sid = safe_game_id(game_id or name)
    pc_abs = _expand_path(pc_save_dir)
    if not ios_rel_path:
        ios_rel_path = f"Documents/Saves/{sid}"
    cfg = load_config()
    custom = dict(cfg.get("custom_games") or {})
    entry = {
        "game_id": sid,
        "name": (name or sid).strip(),
        "pc_save_dir": pc_abs,
        "ios_rel_path": ios_rel_path.strip("/"),
        "store": store or "custom",
        "steam_appid": str(steam_appid or ""),
        "process_names": list(process_names or []),
    }
    custom[sid] = entry
    cfg["custom_games"] = custom
    _atomic_write_json(_config_path(), cfg)

    meta = load_game_meta(sid)
    meta["name"] = entry["name"]
    meta["pc_save_dir"] = entry["pc_save_dir"]
    meta["ios_rel_path"] = entry["ios_rel_path"]
    meta["store"] = entry["store"]
    meta["steam_appid"] = entry["steam_appid"]
    meta["process_names"] = entry["process_names"]
    save_game_meta(sid, meta)
    return entry


def unregister_custom_game(game_id):
    sid = safe_game_id(game_id)
    cfg = load_config()
    custom = dict(cfg.get("custom_games") or {})
    existed = sid in custom
    custom.pop(sid, None)
    cfg["custom_games"] = custom
    _atomic_write_json(_config_path(), cfg)
    return {"ok": True, "removed": existed}


def _steam_userdata_roots(extra_steam_userdata=None):
    roots = []
    if extra_steam_userdata:
        roots.extend([_expand_path(p) for p in extra_steam_userdata if p])
    env_ud = os.environ.get("MACHBOX_STEAM_USERDATA", "").strip()
    if env_ud:
        roots.append(_expand_path(env_ud))
    sys_name = platform.system().lower()
    if sys_name == "darwin":
        roots.append(os.path.expanduser("~/Library/Application Support/Steam/userdata"))
    elif sys_name == "windows":
        for base in (os.environ.get("ProgramFiles(x86)"), os.environ.get("ProgramFiles"), "C:/Program Files (x86)", "D:/Steam"):
            if base:
                roots.append(os.path.join(base, "Steam", "userdata"))
                roots.append(os.path.join(base, "userdata"))
    else:
        roots.append(os.path.expanduser("~/.local/share/Steam/userdata"))
    out = []
    seen = set()
    for r in roots:
        ar = os.path.abspath(r)
        if ar not in seen and os.path.isdir(ar):
            seen.add(ar)
            out.append(ar)
    return out


def parse_steam_remotecache(app_userdata_dir):
    """Parse Steam remotecache.vdf inside userdata/<uid>/<appid>/."""
    vdf_path = os.path.join(app_userdata_dir, "remotecache.vdf")
    info = {
        "has_remotecache": False,
        "change_number": "",
        "files": [],
        "pending_sync": False,
    }
    if not os.path.isfile(vdf_path):
        return info
    try:
        parsed = store_discovery.load_vdf(vdf_path)
    except Exception:
        return info
    info["has_remotecache"] = True
    root = parsed.get(os.path.basename(app_userdata_dir))
    if not isinstance(root, dict):
        # sometimes keyed by string appid or first dict value
        for v in parsed.values():
            if isinstance(v, dict):
                root = v
                break
    if not isinstance(root, dict):
        return info
    info["change_number"] = str(root.get("ChangeNumber") or root.get("changenumber") or "")
    for rel, meta in root.items():
        if not isinstance(meta, dict):
            continue
        sync_state = str(meta.get("syncstate") or "")
        if sync_state and sync_state not in ("1", "0"):
            info["pending_sync"] = True
        info["files"].append({
            "rel_path": rel.replace("\\", "/"),
            "size": int(meta.get("size") or 0),
            "sha": str(meta.get("sha") or ""),
            "localtime": int(meta.get("localtime") or 0),
            "remotetime": int(meta.get("remotetime") or 0),
            "syncstate": sync_state,
        })
    return info


def _scan_dir_stats(save_dir):
    """Return (files_list, total_bytes, tree_hash) excluding caches/symlinks."""
    if not save_dir or not os.path.isdir(save_dir):
        return [], 0, ""
    entries = []
    total_bytes = 0
    root_abs = os.path.abspath(save_dir)
    for cur, dirs, files in os.walk(root_abs, followlinks=False):
        rel_cur = os.path.relpath(cur, root_abs)
        if rel_cur == ".":
            rel_cur = ""
        # Prune excluded directories in-place
        kept_dirs = []
        for d in sorted(dirs):
            full_d = os.path.join(cur, d)
            if os.path.islink(full_d):
                continue
            rel_d = f"{rel_cur}/{d}".strip("/")
            if d in EXCLUDED_DIRS or d.startswith(".cloudsync_tmp") or should_exclude_rel_path(rel_d):
                continue
            kept_dirs.append(d)
        dirs[:] = kept_dirs

        for fn in sorted(files):
            full_f = os.path.join(cur, fn)
            if os.path.islink(full_f):
                continue
            rel_f = (f"{rel_cur}/{fn}".strip("/")).replace("\\", "/")
            if should_exclude_rel_path(rel_f):
                continue
            try:
                st = os.stat(full_f)
            except OSError:
                continue
            h = hashlib.sha256()
            with open(full_f, "rb") as fp:
                while True:
                    chunk = fp.read(65536)
                    if not chunk:
                        break
                    h.update(chunk)
            fsha = h.hexdigest()
            entries.append({
                "rel_path": rel_f,
                "full_path": full_f,
                "size": int(st.st_size),
                "mtime": float(st.st_mtime),
                "sha256": fsha,
            })
            total_bytes += int(st.st_size)

    tree_h = hashlib.sha256()
    for e in sorted(entries, key=lambda x: x["rel_path"]):
        tree_h.update(f"{e['rel_path']}|{e['size']}|{e['sha256']}\n".encode("utf-8"))
    tree_hash = tree_h.hexdigest() if entries else ""
    return entries, total_bytes, tree_hash


def _format_size(sz):
    val = float(sz or 0)
    for unit in ("B", "KB", "MB", "GB"):
        if val < 1024.0 or unit == "GB":
            return f"{int(val)} {unit}" if unit == "B" else f"{val:.1f} {unit}"
        val /= 1024.0
    return f"{sz} B"


def _resolve_game_entry(game_id, extra_steam_userdata=None):
    all_games = discover_save_games(extra_steam_userdata=extra_steam_userdata)
    sid = safe_game_id(game_id)
    for g in all_games:
        if g["game_id"] == sid or g["game_id"] == game_id:
            return g
    meta = load_game_meta(sid)
    if meta.get("pc_save_dir"):
        entries, total_bytes, tree_hash = _scan_dir_stats(meta["pc_save_dir"])
        return {
            "game_id": sid,
            "name": meta.get("name") or sid,
            "store": meta.get("store") or "custom",
            "steam_appid": meta.get("steam_appid") or "",
            "pc_save_dir": meta["pc_save_dir"],
            "ios_rel_path": meta.get("ios_rel_path") or f"Documents/Saves/{sid}",
            "process_names": meta.get("process_names") or [],
            "file_count": len(entries),
            "total_bytes": total_bytes,
            "size_human": _format_size(total_bytes),
            "tree_hash": tree_hash,
            "pc_exists": os.path.isdir(meta["pc_save_dir"]),
            "remotecache": None,
        }
    return None


def discover_save_games(extra_steam_userdata=None):
    """Discover known macOS/Windows local save dirs, Steam userdata remote dirs, and user-registered games."""
    cfg = load_config()
    sys_name = platform.system().lower()
    results = []
    by_id = {}

    def _add_or_update(info):
        sid = safe_game_id(info["game_id"])
        meta = load_game_meta(sid)
        pc_dir = info.get("pc_save_dir") or meta.get("pc_save_dir") or ""
        entries, total_bytes, tree_hash = _scan_dir_stats(pc_dir)
        snaps = list_snapshots(sid)
        has_locked = any(s.get("locked") for s in snaps)
        item = {
            "game_id": sid,
            "name": info.get("name") or meta.get("name") or sid,
            "store": info.get("store") or meta.get("store") or "custom",
            "steam_appid": str(info.get("steam_appid") or meta.get("steam_appid") or ""),
            "epic_app_name": str(info.get("epic_app_name") or ""),
            "pc_save_dir": pc_dir,
            "ios_rel_path": info.get("ios_rel_path") or meta.get("ios_rel_path") or f"Documents/Saves/{sid}",
            "process_names": list(info.get("process_names") or meta.get("process_names") or []),
            "pc_exists": bool(pc_dir and os.path.isdir(pc_dir)),
            "file_count": len(entries),
            "total_bytes": total_bytes,
            "size_human": _format_size(total_bytes),
            "tree_hash": tree_hash,
            "base_hash": meta.get("base_hash") or "",
            "generation": int(meta.get("generation") or 0),
            "last_sync_at": int(meta.get("last_sync_at") or 0),
            "snapshot_count": len(snaps),
            "has_locked_master": has_locked,
            "staged_mobile": meta.get("staged_mobile"),
            "remotecache": info.get("remotecache"),
            "needs_attention": bool(meta.get("staged_mobile")),
            "diverged_since_sync": bool(meta.get("base_hash") and tree_hash and meta.get("base_hash") != tree_hash),
        }
        # Persist resolved path cleanly into meta if unset
        if pc_dir and not meta.get("pc_save_dir"):
            meta["pc_save_dir"] = pc_dir
            meta["name"] = item["name"]
            meta["ios_rel_path"] = item["ios_rel_path"]
            meta["store"] = item["store"]
            meta["steam_appid"] = item["steam_appid"]
            meta["process_names"] = item["process_names"]
            save_game_meta(sid, meta)
        by_id[sid] = item

    # 1. Known native game save locations
    for spec in KNOWN_GAME_SAVES:
        cand_list = spec["mac_paths"] if sys_name == "darwin" else (spec["win_paths"] if sys_name == "windows" else spec["mac_paths"] + spec["win_paths"])
        found_dir = ""
        for raw_p in cand_list:
            expanded = _expand_path(raw_p)
            if os.path.isdir(expanded):
                found_dir = expanded
                break
        if found_dir:
            _add_or_update({
                "game_id": spec["game_id"],
                "name": spec["name"],
                "store": "steam" if spec.get("steam_appid") else "epic",
                "steam_appid": spec.get("steam_appid", ""),
                "epic_app_name": spec.get("epic_app_name", ""),
                "pc_save_dir": found_dir,
                "ios_rel_path": spec["ios_rel_path"],
                "process_names": spec.get("process_names", []),
            })

    # 2. Steam Cloud userdata/<uid>/<appid>/remote
    known_by_appid = {str(x.get("steam_appid")): x for x in KNOWN_GAME_SAVES if x.get("steam_appid")}
    for ud_root in _steam_userdata_roots(extra_steam_userdata):
        for uid in sorted(os.listdir(ud_root)):
            uid_dir = os.path.join(ud_root, uid)
            if not uid.isdigit() or not os.path.isdir(uid_dir):
                continue
            for appid in sorted(os.listdir(uid_dir)):
                if not appid.isdigit():
                    continue
                app_dir = os.path.join(uid_dir, appid)
                remote_dir = os.path.join(app_dir, "remote")
                if not os.path.isdir(remote_dir):
                    continue
                rc = parse_steam_remotecache(app_dir)
                known = known_by_appid.get(appid)
                if known and known["game_id"] in by_id:
                    # Prefer native save if already populated, otherwise attach remotecache info
                    by_id[known["game_id"]]["remotecache"] = rc
                    continue
                sid = f"steam_{appid}" if not known else known["game_id"]
                gname = known["name"] if known else f"Steam App {appid}"
                _add_or_update({
                    "game_id": sid,
                    "name": gname,
                    "store": "steam_cloud",
                    "steam_appid": appid,
                    "pc_save_dir": remote_dir,
                    "ios_rel_path": (known["ios_rel_path"] if known else f"Documents/Saves/Steam_{appid}"),
                    "process_names": (known.get("process_names", []) if known else []),
                    "remotecache": rc,
                })

    # 3. User-registered custom games (overrides or extends)
    for sid, cg in (cfg.get("custom_games") or {}).items():
        if isinstance(cg, dict):
            _add_or_update(cg)

    # 4. Also surface any existing vault games whose meta exists even if temporarily empty
    games_dir = os.path.join(get_vault_root(), "games")
    if os.path.isdir(games_dir):
        for sid in sorted(os.listdir(games_dir)):
            if sid in by_id:
                continue
            meta = load_game_meta(sid)
            if meta.get("pc_save_dir") or meta.get("snapshots") or meta.get("staged_mobile"):
                _add_or_update(meta)

    results = sorted(by_id.values(), key=lambda x: (0 if x.get("staged_mobile") else 1, -x.get("snapshot_count", 0), x.get("name", "").lower()))
    return results


def is_game_running(process_names):
    """Best-effort check whether any target game executable is currently running on Mac/Win/Linux."""
    names = [n.strip().lower() for n in (process_names or []) if n and n.strip()]
    if not names:
        return False
    sys_name = platform.system().lower()
    try:
        if sys_name == "windows":
            out = subprocess.check_output(["tasklist", "/FO", "CSV", "/NH"], text=True, errors="replace", timeout=5)
            low = out.lower()
            return any(n in low for n in names)
        else:
            out = subprocess.check_output(["ps", "-A", "-o", "comm="], text=True, errors="replace", timeout=5)
            lines = [os.path.basename(line.strip()).lower() for line in out.splitlines() if line.strip()]
            for proc in lines:
                for n in names:
                    stem = n[:-4] if n.endswith(".exe") else n
                    if proc == n or proc == stem or stem in proc:
                        return True
    except Exception:
        return False
    return False


def _write_dir_to_zip(source_dir, zip_path):
    entries, total_bytes, tree_hash = _scan_dir_stats(source_dir)
    os.makedirs(os.path.dirname(zip_path), exist_ok=True)
    fd, tmp_zip = tempfile.mkstemp(prefix=".mc_zip_", suffix=".zip", dir=os.path.dirname(zip_path))
    os.close(fd)
    try:
        with zipfile.ZipFile(tmp_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            for e in entries:
                mt = time.localtime(max(e["mtime"], 315532800))  # clamp >= 1980-01-01
                zi = zipfile.ZipInfo(e["rel_path"], date_time=mt[:6])
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.external_attr = (0o644) << 16
                with open(e["full_path"], "rb") as fp:
                    zf.writestr(zi, fp.read())
        os.replace(tmp_zip, zip_path)
    except Exception:
        try:
            if os.path.exists(tmp_zip):
                os.remove(tmp_zip)
        except Exception:
            pass
        raise
    return len(entries), total_bytes, tree_hash


def create_snapshot(game_id, reason="manual_backup", source_device=None, lock=None, note="", pc_save_dir=None):
    """Atomically snapshot PC save directory into MachBox_SaveVault with rolling pruning and locked master protection."""
    sid = safe_game_id(game_id)
    meta = load_game_meta(sid)
    save_dir = _expand_path(pc_save_dir) if pc_save_dir else meta.get("pc_save_dir")
    if not save_dir:
        resolved = _resolve_game_entry(sid)
        if resolved:
            save_dir = resolved["pc_save_dir"]
            meta["pc_save_dir"] = save_dir
            meta["name"] = resolved["name"]
            meta["ios_rel_path"] = resolved["ios_rel_path"]
            meta["process_names"] = resolved.get("process_names", [])
    if not save_dir or not os.path.isdir(save_dir):
        return {"ok": False, "error": f"PC save directory not found for {sid}: {save_dir or '(unset)'}"}

    entries, total_bytes, tree_hash = _scan_dir_stats(save_dir)
    if not entries:
        return {"ok": False, "error": "PC save directory contains no save files to back up."}

    existing = list(meta.get("snapshots") or [])
    is_first = (len(existing) == 0)
    eff_reason = "initial_pc_master" if is_first and reason in ("manual_backup", "pre_sync_backup", "pre_apply_backup") else reason
    eff_lock = True if is_first else bool(lock)

    snap_id = f"{time.strftime('%Y%m%d_%H%M%S')}_{uuid.uuid4().hex[:6]}"
    snap_path = os.path.join(_game_snapshots_dir(sid), f"{snap_id}.zip")
    file_count, total_bytes, tree_hash = _write_dir_to_zip(save_dir, snap_path)
    zip_size = os.path.getsize(snap_path)

    rec = {
        "snapshot_id": snap_id,
        "created_at": int(time.time()),
        "reason": eff_reason,
        "source_device": source_device or socket.gethostname(),
        "locked": eff_lock,
        "note": note or "",
        "file_count": file_count,
        "total_bytes": total_bytes,
        "zip_bytes": zip_size,
        "size_human": _format_size(total_bytes),
        "tree_hash": tree_hash,
        "file": f"{snap_id}.zip",
    }
    existing.insert(0, rec)

    # Prune only unlocked snapshots beyond max_snapshots
    max_keep = int(load_config().get("max_snapshots") or 20)
    unlocked_indices = [i for i, s in enumerate(existing) if not s.get("locked")]
    if len(unlocked_indices) > max_keep:
        to_drop = set(unlocked_indices[max_keep:])
        kept = []
        for idx, s in enumerate(existing):
            if idx in to_drop:
                p = os.path.join(_game_snapshots_dir(sid), s.get("file") or f"{s['snapshot_id']}.zip")
                try:
                    if os.path.isfile(p):
                        os.remove(p)
                except Exception:
                    pass
            else:
                kept.append(s)
        existing = kept

    meta["snapshots"] = existing
    save_game_meta(sid, meta)
    return {"ok": True, "snapshot": rec}


def list_snapshots(game_id):
    sid = safe_game_id(game_id)
    meta = load_game_meta(sid)
    snaps = []
    sdir = _game_snapshots_dir(sid)
    for s in (meta.get("snapshots") or []):
        fname = s.get("file") or f"{s.get('snapshot_id')}.zip"
        if os.path.isfile(os.path.join(sdir, fname)):
            snaps.append(s)
    return snaps


def toggle_snapshot_lock(game_id, snapshot_id, locked):
    sid = safe_game_id(game_id)
    meta = load_game_meta(sid)
    found = None
    for s in (meta.get("snapshots") or []):
        if s.get("snapshot_id") == snapshot_id:
            s["locked"] = bool(locked)
            found = s
            break
    if not found:
        return {"ok": False, "error": f"Snapshot not found: {snapshot_id}"}
    save_game_meta(sid, meta)
    return {"ok": True, "snapshot": found}


def _safe_extract_zip_atomic(zip_path, dest_dir):
    """Extract zip entries into dest_dir atomically without deleting unrelated existing files."""
    if not os.path.isfile(zip_path):
        raise FileNotFoundError(f"Archive missing: {zip_path}")
    os.makedirs(dest_dir, exist_ok=True)
    dest_abs = os.path.abspath(dest_dir)
    restored = 0
    with zipfile.ZipFile(zip_path, "r") as zf:
        bad = zf.testzip()
        if bad is not None:
            raise ValueError(f"Corrupt ZIP entry: {bad}")
        for zi in zf.infolist():
            if zi.is_dir():
                continue
            rel = zi.filename.replace("\\", "/").lstrip("/")
            if not rel or should_exclude_rel_path(rel):
                continue
            # Path traversal guard
            target = os.path.abspath(os.path.join(dest_abs, rel))
            if not (target == dest_abs or target.startswith(dest_abs + os.sep)):
                raise ValueError(f"Unsafe ZIP path traversal: {zi.filename}")
            os.makedirs(os.path.dirname(target), exist_ok=True)
            data = zf.read(zi.filename)
            _atomic_write_bytes(target, data)
            # Restore original timestamp when present
            try:
                dt = zi.date_time
                ts = time.mktime((dt[0], dt[1], dt[2], dt[3], dt[4], dt[5], -1, -1, -1))
                os.utime(target, (ts, ts))
            except Exception:
                pass
            restored += 1
    return restored


def rollback_to_snapshot(game_id, snapshot_id, process_checker=None):
    """Safely restore PC save dir from snapshot after creating an undoable pre_rollback_backup."""
    sid = safe_game_id(game_id)
    meta = load_game_meta(sid)
    save_dir = meta.get("pc_save_dir") or ""
    if not save_dir:
        resolved = _resolve_game_entry(sid)
        if resolved:
            save_dir = resolved["pc_save_dir"]
    if not save_dir:
        return {"ok": False, "error": f"PC save directory unknown for {sid}"}

    checker = process_checker or is_game_running
    if checker(meta.get("process_names") or []):
        return {"ok": False, "blocked": True, "error": "Target game appears to be running on PC. Close it before rolling back saves."}

    snap_rec = next((s for s in (meta.get("snapshots") or []) if s.get("snapshot_id") == snapshot_id), None)
    if not snap_rec:
        return {"ok": False, "error": f"Snapshot not found: {snapshot_id}"}
    snap_path = os.path.join(_game_snapshots_dir(sid), snap_rec.get("file") or f"{snapshot_id}.zip")
    if not os.path.isfile(snap_path):
        return {"ok": False, "error": f"Snapshot archive missing on disk: {snap_path}"}

    # Verify CRC before making any backup or modification
    try:
        with zipfile.ZipFile(snap_path, "r") as zf:
            bad = zf.testzip()
            if bad is not None:
                return {"ok": False, "error": f"Snapshot archive failed integrity check at entry: {bad}"}
    except Exception as exc:
        return {"ok": False, "error": f"Invalid snapshot ZIP: {exc}"}

    # Step 1: Always snapshot current PC save state BEFORE rollback so rollback itself can be undone
    pre_backup = None
    cur_entries, _, _ = _scan_dir_stats(save_dir)
    if cur_entries:
        bres = create_snapshot(sid, reason="pre_rollback_backup", note=f"Before rollback to {snapshot_id}", pc_save_dir=save_dir)
        if not bres.get("ok"):
            return {"ok": False, "error": f"Pre-rollback safety backup failed: {bres.get('error')}"}
        pre_backup = bres["snapshot"]

    # Step 2: Restore files atomically (never deleting unrelated files)
    restored_count = _safe_extract_zip_atomic(snap_path, save_dir)
    _, _, new_hash = _scan_dir_stats(save_dir)

    meta = load_game_meta(sid)
    meta["base_hash"] = new_hash
    meta["generation"] = int(meta.get("generation") or 0) + 1
    meta["last_sync_at"] = int(time.time())
    save_game_meta(sid, meta)

    return {
        "ok": True,
        "game_id": sid,
        "restored_snapshot_id": snapshot_id,
        "restored_files": restored_count,
        "pre_rollback_backup": pre_backup,
        "tree_hash": new_hash,
    }


def _validate_member_payload(rel_path, data):
    low = rel_path.lower()
    if len(data) == 0:
        return f"Zero-byte file detected: {rel_path}"
    if low.endswith(".json"):
        try:
            json.loads(data.decode("utf-8"))
        except Exception as exc:
            return f"Corrupt JSON file {rel_path}: {exc}"
    elif low.endswith(".xml"):
        try:
            ET.fromstring(data.decode("utf-8"))
        except Exception as exc:
            return f"Corrupt XML file {rel_path}: {exc}"
    elif low.endswith((".sqlite", ".sqlite3", ".db")):
        if not data.startswith(b"SQLite format 3\x00"):
            return f"Invalid SQLite header in {rel_path}"
    elif low.endswith(".zip"):
        try:
            with zipfile.ZipFile(io.BytesIO(data), "r") as nested:
                if nested.testzip() is not None:
                    return f"Corrupt nested ZIP {rel_path}"
        except Exception as exc:
            return f"Invalid nested ZIP {rel_path}: {exc}"
    return None


def inspect_archive_safety(game_id, zip_path, clean_exit=True, incoming_base_hash=""):
    """6-layer safety inspection for incoming mobile/cloud saves before touching PC."""
    sid = safe_game_id(game_id)
    meta = load_game_meta(sid)
    save_dir = meta.get("pc_save_dir") or ""
    pc_entries, pc_bytes, pc_hash = _scan_dir_stats(save_dir)

    warnings = []
    blocks = []
    conflicts = []
    file_count = 0
    total_bytes = 0
    in_hash_acc = hashlib.sha256()
    incoming_files = []

    if clean_exit is False:
        blocks.append("Mobile session ended abnormally (crash or force-kill); save upload blocked until a clean mobile save.")

    try:
        with zipfile.ZipFile(zip_path, "r") as zf:
            bad = zf.testzip()
            if bad is not None:
                blocks.append(f"Incoming ZIP failed CRC integrity check at {bad}.")
            for zi in sorted(zf.infolist(), key=lambda x: x.filename):
                if zi.is_dir():
                    continue
                rel = zi.filename.replace("\\", "/").lstrip("/")
                if not rel or should_exclude_rel_path(rel):
                    continue
                if ".." in pathlib.PurePosixPath(rel).parts:
                    blocks.append(f"Unsafe relative path in archive: {rel}")
                    continue
                data = zf.read(zi.filename)
                file_count += 1
                total_bytes += len(data)
                fsha = hashlib.sha256(data).hexdigest()
                incoming_files.append((rel, len(data), fsha))
                err_msg = _validate_member_payload(rel, data)
                if err_msg:
                    blocks.append(err_msg)
    except Exception as exc:
        blocks.append(f"Cannot read incoming archive: {exc}")

    if file_count == 0:
        blocks.append("Incoming archive contains zero valid save files.")

    for rel, sz, fsha in sorted(incoming_files, key=lambda x: x[0]):
        in_hash_acc.update(f"{rel}|{sz}|{fsha}\n".encode("utf-8"))
    incoming_tree_hash = in_hash_acc.hexdigest() if incoming_files else ""

    # Size drop > 40% relative to non-trivial PC baseline
    if pc_bytes > 1024 and total_bytes < int(pc_bytes * 0.60):
        drop_pct = int(round((1.0 - (total_bytes / float(pc_bytes))) * 100))
        warnings.append(
            f"Incoming save size dropped by {drop_pct}% ({_format_size(total_bytes)} vs PC {_format_size(pc_bytes)}); possible empty or truncated save."
        )

    # 3-way lineage / conflict check
    base_hash = meta.get("base_hash") or ""
    if pc_entries:
        if not incoming_base_hash:
            conflicts.append("Incoming mobile save has no common PC baseline hash (looks like an unlinked fresh save).")
        elif base_hash and pc_hash != base_hash and incoming_tree_hash != base_hash and incoming_tree_hash != pc_hash:
            conflicts.append("Both PC and mobile saves have changed independently since the last sync.")
        elif incoming_base_hash and pc_hash and base_hash and incoming_base_hash != base_hash and incoming_tree_hash != pc_hash:
            conflicts.append("Incoming save descends from an older baseline than the current PC save.")

    if blocks:
        severity = "block"
    elif conflicts:
        severity = "conflict"
    elif warnings:
        severity = "warn"
    else:
        severity = "ok"

    identical_to_pc = bool(pc_hash and incoming_tree_hash == pc_hash)
    return {
        "ok": True,
        "severity": severity,
        "safe_to_auto_apply": (severity == "ok"),
        "identical_to_pc": identical_to_pc,
        "blocks": blocks,
        "conflicts": conflicts,
        "warnings": warnings,
        "incoming_files": file_count,
        "incoming_bytes": total_bytes,
        "incoming_size_human": _format_size(total_bytes),
        "incoming_tree_hash": incoming_tree_hash,
        "pc_files": len(pc_entries),
        "pc_bytes": pc_bytes,
        "pc_size_human": _format_size(pc_bytes),
        "pc_tree_hash": pc_hash,
    }


def stage_incoming_zip(game_id, zip_bytes_or_path, source_device="iPhone/iPad", clean_exit=True, incoming_base_hash=""):
    """Store an incoming mobile/cloud archive into staged/ and evaluate all 6 safety checks."""
    sid = safe_game_id(game_id)
    meta = load_game_meta(sid)
    if not meta.get("pc_save_dir"):
        resolved = _resolve_game_entry(sid)
        if resolved:
            meta["pc_save_dir"] = resolved["pc_save_dir"]
            meta["name"] = resolved["name"]
            meta["ios_rel_path"] = resolved["ios_rel_path"]
            meta["process_names"] = resolved.get("process_names", [])

    staged_id = f"staged_{time.strftime('%Y%m%d_%H%M%S')}_{uuid.uuid4().hex[:6]}"
    staged_dir = _game_staged_dir(sid)
    os.makedirs(staged_dir, exist_ok=True)
    staged_zip = os.path.join(staged_dir, f"{staged_id}.zip")

    if isinstance(zip_bytes_or_path, (bytes, bytearray)):
        _atomic_write_bytes(staged_zip, bytes(zip_bytes_or_path))
    else:
        shutil.copy2(str(zip_bytes_or_path), staged_zip)

    report = inspect_archive_safety(
        sid,
        staged_zip,
        clean_exit=clean_exit,
        incoming_base_hash=incoming_base_hash,
    )
    staged_rec = {
        "staged_id": staged_id,
        "zip_path": staged_zip,
        "received_at": int(time.time()),
        "source_device": source_device or "Mobile",
        "clean_exit": bool(clean_exit),
        "incoming_base_hash": incoming_base_hash or "",
        "report": report,
    }
    meta["staged_mobile"] = staged_rec
    save_game_meta(sid, meta)
    return staged_rec


def discard_staged(game_id):
    sid = safe_game_id(game_id)
    meta = load_game_meta(sid)
    st = meta.get("staged_mobile")
    if isinstance(st, dict) and st.get("zip_path") and os.path.isfile(st["zip_path"]):
        try:
            os.remove(st["zip_path"])
        except Exception:
            pass
    meta["staged_mobile"] = None
    save_game_meta(sid, meta)
    return {"ok": True, "game_id": sid}


def apply_staged_to_pc(game_id, force=False, process_checker=None):
    """Apply staged mobile/cloud archive onto PC ONLY after mandatory pre_apply_backup + guards."""
    sid = safe_game_id(game_id)
    meta = load_game_meta(sid)
    staged = meta.get("staged_mobile")
    if not isinstance(staged, dict) or not os.path.isfile(staged.get("zip_path") or ""):
        return {"ok": False, "error": "No staged incoming save awaiting review."}

    cfg = load_config()
    if cfg.get("safety_mode") == "pc_readonly" and not force:
        return {
            "ok": False,
            "blocked": True,
            "error": "PC Read-Only Vault mode is active. Switch mode or explicitly force apply.",
        }

    checker = process_checker or is_game_running
    if checker(meta.get("process_names") or []):
        return {
            "ok": False,
            "blocked": True,
            "error": "Target game is currently running on PC. Close the game before applying saves.",
        }

    report = staged.get("report") or {}
    sev = report.get("severity") or "block"
    if sev != "ok" and not force:
        return {
            "ok": False,
            "blocked": True,
            "severity": sev,
            "report": report,
            "error": "Safety check flagged issues; inspect details and confirm override if intended.",
        }

    save_dir = meta.get("pc_save_dir") or ""
    if not save_dir:
        resolved = _resolve_game_entry(sid)
        if resolved:
            save_dir = resolved["pc_save_dir"]
    if not save_dir:
        return {"ok": False, "error": f"PC save directory unknown for {sid}"}

    # Mandatory pre_apply_backup before overwriting PC
    pre_backup = None
    cur_entries, _, _ = _scan_dir_stats(save_dir)
    if cur_entries:
        bres = create_snapshot(
            sid,
            reason="pre_apply_backup",
            note=f"Before applying save from {staged.get('source_device', 'Mobile')}",
            pc_save_dir=save_dir,
        )
        if not bres.get("ok"):
            return {"ok": False, "error": f"Pre-apply backup failed: {bres.get('error')}"}
        pre_backup = bres["snapshot"]

    copied = _safe_extract_zip_atomic(staged["zip_path"], save_dir)
    _, _, new_hash = _scan_dir_stats(save_dir)

    meta = load_game_meta(sid)
    meta["base_hash"] = new_hash
    meta["generation"] = int(meta.get("generation") or 0) + 1
    meta["last_sync_at"] = int(time.time())
    try:
        os.remove(staged["zip_path"])
    except Exception:
        pass
    meta["staged_mobile"] = None
    save_game_meta(sid, meta)

    return {
        "ok": True,
        "game_id": sid,
        "copied_files": copied,
        "pre_apply_backup": pre_backup,
        "tree_hash": new_hash,
    }


def _normalize_ipad_url(ipad_url):
    u = (ipad_url or "").strip()
    if not u:
        raise ValueError("Missing iPhone/iPad LAN address")
    if "://" not in u:
        u = "http://" + u
    p = urllib.parse.urlparse(u)
    host = p.hostname or u
    port = p.port or 18420
    return host, port


def push_pc_save_to_ios(ipad_url, game_id):
    """Backup PC master if first time, pack PC save dir, and push via LAN POST /api/saves/push."""
    g = _resolve_game_entry(game_id)
    if not g or not g.get("pc_exists"):
        return {"ok": False, "error": f"PC save folder missing for {game_id}"}
    sid = g["game_id"]
    if not list_snapshots(sid):
        create_snapshot(sid, reason="initial_pc_master", lock=True, pc_save_dir=g["pc_save_dir"])

    fd, tmp_zip = tempfile.mkstemp(prefix=".mc_push_", suffix=".zip", dir=get_vault_root())
    os.close(fd)
    try:
        file_count, total_bytes, tree_hash = _write_dir_to_zip(g["pc_save_dir"], tmp_zip)
        with open(tmp_zip, "rb") as fp:
            blob = fp.read()
        host, port = _normalize_ipad_url(ipad_url)
        qs = urllib.parse.urlencode({"game_id": sid, "save_rel": g["ios_rel_path"]})
        conn = http.client.HTTPConnection(host, port, timeout=60)
        try:
            conn.request(
                "POST",
                f"/api/saves/push?{qs}",
                body=blob,
                headers={
                    "Content-Type": "application/zip",
                    "Content-Length": str(len(blob)),
                    "X-Base-Hash": tree_hash,
                    "X-Source-Device": socket.gethostname(),
                },
            )
            resp = conn.getresponse()
            raw = resp.read().decode("utf-8", errors="replace")
            res = json.loads(raw) if raw.strip().startswith("{") else {"ok": False, "error": raw}
        finally:
            conn.close()
        if res.get("ok"):
            meta = load_game_meta(sid)
            meta["base_hash"] = tree_hash
            meta["last_sync_at"] = int(time.time())
            meta["generation"] = int(meta.get("generation") or 0) + 1
            save_game_meta(sid, meta)
            res["pushed_files"] = file_count
            res["pushed_bytes"] = total_bytes
            res["tree_hash"] = tree_hash
        return res
    finally:
        try:
            os.remove(tmp_zip)
        except Exception:
            pass


def pull_ios_save_to_pc(ipad_url, game_id, process_checker=None):
    """Pull save archive from iOS LAN /api/saves/pull into safe staging (auto-applies ONLY in auto_apply + severity=='ok')."""
    g = _resolve_game_entry(game_id)
    if not g:
        return {"ok": False, "error": f"Unknown game: {game_id}"}
    sid = g["game_id"]
    host, port = _normalize_ipad_url(ipad_url)
    qs = urllib.parse.urlencode({"game_id": sid, "save_rel": g["ios_rel_path"]})
    conn = http.client.HTTPConnection(host, port, timeout=60)
    try:
        conn.request("GET", f"/api/saves/pull?{qs}")
        resp = conn.getresponse()
        body = resp.read()
        if resp.status >= 400:
            err = json.loads(body.decode("utf-8", errors="replace")).get("error", f"HTTP {resp.status}")
            return {"ok": False, "error": err}
        clean_hdr = (resp.getheader("X-Clean-Exit") or "1").strip().lower()
        clean_exit = clean_hdr not in ("0", "false", "no")
        base_hash = (resp.getheader("X-Base-Hash") or "").strip()
        src_dev = (resp.getheader("X-Source-Device") or "iPhone/iPad").strip()
    finally:
        conn.close()

    staged = stage_incoming_zip(sid, body, source_device=src_dev, clean_exit=clean_exit, incoming_base_hash=base_hash)
    cfg = load_config()
    if cfg.get("safety_mode") == "auto_apply" and staged["report"].get("safe_to_auto_apply"):
        applied = apply_staged_to_pc(sid, force=False, process_checker=process_checker)
        return {
            "ok": applied.get("ok", False),
            "auto_applied": bool(applied.get("ok")),
            "staged": None if applied.get("ok") else staged,
            "apply_result": applied,
        }
    return {
        "ok": True,
        "auto_applied": False,
        "staged": staged,
    }


def _sync_local_folder_atomic(src_dir, dst_dir):
    entries, total_bytes, tree_hash = _scan_dir_stats(src_dir)
    os.makedirs(dst_dir, exist_ok=True)
    copied = 0
    for e in entries:
        target = os.path.join(dst_dir, e["rel_path"].replace("/", os.sep))
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(e["full_path"], "rb") as fp:
            data = fp.read()
        _atomic_write_bytes(target, data)
        try:
            os.utime(target, (e["mtime"], e["mtime"]))
        except Exception:
            pass
        copied += 1
    return copied, total_bytes, tree_hash


def sync_icloud_push(game_id):
    """Push PC saves into configured iCloud Drive folder matching iOS MCCloudSync layout."""
    cfg = load_config()
    icloud_root = cfg.get("icloud_dir") or ""
    if not icloud_root:
        return {"ok": False, "error": "iCloud Drive folder is not configured."}
    g = _resolve_game_entry(game_id)
    if not g or not g.get("pc_exists"):
        return {"ok": False, "error": f"PC save folder missing for {game_id}"}
    sid = g["game_id"]
    if not list_snapshots(sid):
        create_snapshot(sid, reason="initial_pc_master", lock=True, pc_save_dir=g["pc_save_dir"])

    remote_dir = os.path.join(icloud_root, sid, g["ios_rel_path"].replace("/", os.sep))
    copied, total_bytes, tree_hash = _sync_local_folder_atomic(g["pc_save_dir"], remote_dir)
    # Write lightweight baseline manifest next to iCloud folder for 3-way check
    meta_file = os.path.join(icloud_root, sid, "_machbox_sync_meta.json")
    _atomic_write_json(meta_file, {
        "game_id": sid,
        "base_hash": tree_hash,
        "clean_exit": True,
        "source_device": socket.gethostname(),
        "updated_at": int(time.time()),
    })
    meta = load_game_meta(sid)
    meta["base_hash"] = tree_hash
    meta["last_sync_at"] = int(time.time())
    meta["generation"] = int(meta.get("generation") or 0) + 1
    save_game_meta(sid, meta)
    return {"ok": True, "copied_files": copied, "total_bytes": total_bytes, "tree_hash": tree_hash, "remote_dir": remote_dir}


def sync_icloud_pull(game_id, process_checker=None):
    """Stage saves from configured iCloud Drive folder with 6-layer safety inspection."""
    cfg = load_config()
    icloud_root = cfg.get("icloud_dir") or ""
    if not icloud_root:
        return {"ok": False, "error": "iCloud Drive folder is not configured."}
    g = _resolve_game_entry(game_id)
    if not g:
        return {"ok": False, "error": f"Unknown game: {game_id}"}
    sid = g["game_id"]
    remote_dir = os.path.join(icloud_root, sid, g["ios_rel_path"].replace("/", os.sep))
    if not os.path.isdir(remote_dir):
        return {"ok": False, "error": f"No iCloud saves found at {remote_dir}"}

    sync_meta = _read_json(os.path.join(icloud_root, sid, "_machbox_sync_meta.json"), {})
    fd, tmp_zip = tempfile.mkstemp(prefix=".mc_ic_pull_", suffix=".zip", dir=get_vault_root())
    os.close(fd)
    try:
        _write_dir_to_zip(remote_dir, tmp_zip)
        staged = stage_incoming_zip(
            sid,
            tmp_zip,
            source_device=sync_meta.get("source_device") or "iCloud Drive",
            clean_exit=bool(sync_meta.get("clean_exit", True)),
            incoming_base_hash=str(sync_meta.get("base_hash") or ""),
        )
    finally:
        try:
            os.remove(tmp_zip)
        except Exception:
            pass

    if cfg.get("safety_mode") == "auto_apply" and staged["report"].get("safe_to_auto_apply"):
        applied = apply_staged_to_pc(sid, force=False, process_checker=process_checker)
        return {
            "ok": applied.get("ok", False),
            "auto_applied": bool(applied.get("ok")),
            "staged": None if applied.get("ok") else staged,
            "apply_result": applied,
        }
    return {"ok": True, "auto_applied": False, "staged": staged}


# ---- WebDAV Client (stdlib urllib) ----

def _webdav_headers(wd):
    hdrs = {"User-Agent": "MachBox-SaveVault/1.0"}
    user = wd.get("username") or ""
    pw = wd.get("password") or ""
    if user or pw:
        tok = base64.b64encode(f"{user}:{pw}".encode("utf-8")).decode("ascii")
        hdrs["Authorization"] = f"Basic {tok}"
    return hdrs


def _webdav_join(base_url, remote_path, *parts):
    base = (base_url or "").rstrip("/")
    rpath = "/" + "/".join([p.strip("/") for p in [remote_path, *parts] if p and p.strip("/")])
    return base + rpath


def _webdav_request(url, method, wd, data=None, extra_headers=None, timeout=25):
    hdrs = _webdav_headers(wd)
    if extra_headers:
        hdrs.update(extra_headers)
    req = urllib.request.Request(url, data=data, method=method, headers=hdrs)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def _webdav_ensure_dirs(wd, *rel_segs):
    base_url = wd.get("url") or ""
    rpath = wd.get("remote_path") or "/MachBox_Saves"
    cur = ""
    for seg in [p.strip("/") for p in [rpath, *rel_segs] if p and p.strip("/")]:
        cur = f"{cur}/{seg}"
        url = base_url.rstrip("/") + cur
        code, _ = _webdav_request(url, "MKCOL", wd)
        # 201 Created, 405 Already exists, 301/409 depending on server
        if code not in (200, 201, 204, 301, 405):
            # tolerate servers returning 409 if parent handled differently; fail only on auth/not found
            if code in (401, 403):
                raise PermissionError(f"WebDAV authentication failed ({code})")


def test_webdav_connection(override_cfg=None):
    wd = dict(load_config().get("webdav") or {})
    if isinstance(override_cfg, dict):
        wd.update({k: v for k, v in override_cfg.items() if isinstance(v, str)})
    url = (wd.get("url") or "").strip()
    if not url:
        return {"ok": False, "error": "WebDAV URL is required."}
    try:
        _webdav_ensure_dirs(wd)
        probe_url = _webdav_join(url, wd.get("remote_path") or "/MachBox_Saves", ".machbox_probe.txt")
        code, _ = _webdav_request(probe_url, "PUT", wd, data=b"MachBox SaveVault OK\n", extra_headers={"Content-Type": "text/plain"})
        if code not in (200, 201, 204):
            return {"ok": False, "error": f"WebDAV PUT probe returned HTTP {code}"}
        code_get, body = _webdav_request(probe_url, "GET", wd)
        if code_get != 200 or b"MachBox SaveVault OK" not in body:
            return {"ok": False, "error": f"WebDAV GET verification failed (HTTP {code_get})"}
        return {"ok": True, "url": _webdav_join(url, wd.get("remote_path") or "/MachBox_Saves"), "message": "WebDAV read/write verified"}
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def sync_webdav_push(game_id):
    cfg = load_config()
    wd = cfg.get("webdav") or {}
    if not (wd.get("url") or "").strip():
        return {"ok": False, "error": "WebDAV server is not configured."}
    g = _resolve_game_entry(game_id)
    if not g or not g.get("pc_exists"):
        return {"ok": False, "error": f"PC save folder missing for {game_id}"}
    sid = g["game_id"]
    if not list_snapshots(sid):
        create_snapshot(sid, reason="initial_pc_master", lock=True, pc_save_dir=g["pc_save_dir"])

    fd, tmp_zip = tempfile.mkstemp(prefix=".mc_wd_push_", suffix=".zip", dir=get_vault_root())
    os.close(fd)
    try:
        file_count, total_bytes, tree_hash = _write_dir_to_zip(g["pc_save_dir"], tmp_zip)
        with open(tmp_zip, "rb") as fp:
            blob = fp.read()
        _webdav_ensure_dirs(wd, sid)
        zip_url = _webdav_join(wd["url"], wd.get("remote_path") or "/MachBox_Saves", sid, "latest.zip")
        man_url = _webdav_join(wd["url"], wd.get("remote_path") or "/MachBox_Saves", sid, "manifest.json")

        c1, _ = _webdav_request(zip_url, "PUT", wd, data=blob, extra_headers={"Content-Type": "application/zip"})
        if c1 not in (200, 201, 204):
            return {"ok": False, "error": f"WebDAV upload latest.zip failed (HTTP {c1})"}
        manifest_obj = {
            "game_id": sid,
            "name": g["name"],
            "ios_rel_path": g["ios_rel_path"],
            "base_hash": tree_hash,
            "clean_exit": True,
            "source_device": socket.gethostname(),
            "file_count": file_count,
            "total_bytes": total_bytes,
            "updated_at": int(time.time()),
        }
        c2, _ = _webdav_request(
            man_url,
            "PUT",
            wd,
            data=json.dumps(manifest_obj, ensure_ascii=False, indent=2).encode("utf-8"),
            extra_headers={"Content-Type": "application/json"},
        )
        if c2 not in (200, 201, 204):
            return {"ok": False, "error": f"WebDAV upload manifest.json failed (HTTP {c2})"}

        meta = load_game_meta(sid)
        meta["base_hash"] = tree_hash
        meta["last_sync_at"] = int(time.time())
        meta["generation"] = int(meta.get("generation") or 0) + 1
        save_game_meta(sid, meta)
        return {"ok": True, "pushed_files": file_count, "pushed_bytes": total_bytes, "tree_hash": tree_hash, "remote_url": zip_url}
    finally:
        try:
            os.remove(tmp_zip)
        except Exception:
            pass


def sync_webdav_pull(game_id, process_checker=None):
    cfg = load_config()
    wd = cfg.get("webdav") or {}
    if not (wd.get("url") or "").strip():
        return {"ok": False, "error": "WebDAV server is not configured."}
    g = _resolve_game_entry(game_id)
    if not g:
        return {"ok": False, "error": f"Unknown game: {game_id}"}
    sid = g["game_id"]

    zip_url = _webdav_join(wd["url"], wd.get("remote_path") or "/MachBox_Saves", sid, "latest.zip")
    man_url = _webdav_join(wd["url"], wd.get("remote_path") or "/MachBox_Saves", sid, "manifest.json")

    c_zip, zip_blob = _webdav_request(zip_url, "GET", wd)
    if c_zip != 200 or not zip_blob:
        return {"ok": False, "error": f"No remote WebDAV save archive found (HTTP {c_zip})"}
    c_man, man_blob = _webdav_request(man_url, "GET", wd)
    man = {}
    if c_man == 200 and man_blob:
        try:
            man = json.loads(man_blob.decode("utf-8"))
        except Exception:
            man = {}

    staged = stage_incoming_zip(
        sid,
        zip_blob,
        source_device=str(man.get("source_device") or "WebDAV Cloud"),
        clean_exit=bool(man.get("clean_exit", True)),
        incoming_base_hash=str(man.get("base_hash") or ""),
    )
    if cfg.get("safety_mode") == "auto_apply" and staged["report"].get("safe_to_auto_apply"):
        applied = apply_staged_to_pc(sid, force=False, process_checker=process_checker)
        return {
            "ok": applied.get("ok", False),
            "auto_applied": bool(applied.get("ok")),
            "staged": None if applied.get("ok") else staged,
            "apply_result": applied,
        }
    return {"ok": True, "auto_applied": False, "staged": staged}


def sync_push(game_id, ipad_url="", channel=None):
    ch = channel or load_config().get("channel") or "lan"
    if ch == "lan":
        return push_pc_save_to_ios(ipad_url, game_id)
    if ch == "icloud":
        return sync_icloud_push(game_id)
    if ch == "webdav":
        return sync_webdav_push(game_id)
    return {"ok": False, "error": f"Unsupported sync channel: {ch}"}


def sync_pull(game_id, ipad_url="", channel=None, process_checker=None):
    ch = channel or load_config().get("channel") or "lan"
    if ch == "lan":
        return pull_ios_save_to_pc(ipad_url, game_id, process_checker=process_checker)
    if ch == "icloud":
        return sync_icloud_pull(game_id, process_checker=process_checker)
    if ch == "webdav":
        return sync_webdav_pull(game_id, process_checker=process_checker)
    return {"ok": False, "error": f"Unsupported sync channel: {ch}"}


def get_overview():
    cfg = load_config()
    games = discover_save_games()
    sys_name = platform.system().lower()
    recommended_channel = "icloud" if (sys_name == "darwin" and cfg.get("icloud_dir")) else "lan"
    return {
        "ok": True,
        "platform": sys_name,
        "recommended_channel": recommended_channel,
        "vault_root": get_vault_root(),
        "config": cfg,
        "games": games,
        "pending_review_count": sum(1 for g in games if g.get("staged_mobile")),
        "total_snapshots": sum(int(g.get("snapshot_count") or 0) for g in games),
    }


def summary_line():
    cfg = load_config()
    return {
        "vault_root": get_vault_root(),
        "channel": cfg.get("channel"),
        "safety_mode": cfg.get("safety_mode"),
    }

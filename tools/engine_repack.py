#!/usr/bin/env python3
"""[FROZEN IN v0.4.0] Phase 1 L1 Zero-JIT Engine Repacker for MachBox.

NOTE: Starting in MachBox v0.4.0, `crates/machbox-core` (`crates/machbox-core/src/repack.rs`)
is the single production source of truth across desktop and iOS. This Python script is frozen
for historical regression tests only; new repackers and rules must go into `crates/machbox-core`.

Converts cross-platform Windows / Intel-Mac script-engine games (Love2D, Godot,
RPG Maker MV/MZ, Ren'Py) into clean native arm64 macOS .app bundles ready for
pack_game.py — zero JIT required on iOS.
"""
import argparse
import io
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import engine_inspector as ei  # noqa: E402
import macho  # noqa: E402

DEFAULT_RUNNERS_ROOT = os.path.expanduser("~/.maccontainer/runners")
LOVE2D_OFFICIAL_URL = "https://github.com/love2d/love/releases/download/11.5/love-11.5-macos.zip"
GODOT_EXPORT_TEMPLATE_URL_TMPL = (
    "https://github.com/godotengine/godot/releases/download/{tag}/Godot_v{tag}_export_templates.tpz"
)
# Official Godot tags carrying Apple Silicon (arm64 / universal) macOS export templates.
GODOT_PATCH_TAGS = {
    "3.5": "3.5.3-stable",
    "3.6": "3.6-stable",
    "4.0": "4.0.4-stable",
    "4.1": "4.1.4-stable",
    "4.2": "4.2.2-stable",
    "4.3": "4.3-stable",
    "4.4": "4.4.1-stable",
    "4.5": "4.5.1-stable",
}

# Pure-Lua offline stub for luasteam (eliminates Windows luasteam.dll / macOS
# Steam client init requirement, preventing frame-1 love.event.quit() on iOS).
LUASTEAM_OFFLINE_LUA = """-- Auto-injected by MachBox L1 Love2D Repacker (offline Steam shim)
local luasteam = {}

local function make_noop_table(name)
  local t = {}
  setmetatable(t, {
    __call = function(...) return nil end,
    __index = function(self, key)
      local fn = function(...)
        if key == "init" or key == "storeStats" or key == "requestCurrentStats"
           or key == "setAchievement" or key == "clearAchievement"
           or key == "setStatInt" or key == "setStatFloat" then
          return true
        end
        if key == "getAchievement" then
          return true, false
        end
        if key == "getStatInt" or key == "getStatFloat" then
          return true, 0
        end
        if key == "getPersonaName" then
          return "Player"
        end
        if key == "getCurrentGameLanguage" then
          return "english"
        end
        if key == "getSteamID" then
          return setmetatable({ id = "76561197960287930" }, {
            __tostring = function() return "76561197960287930" end
          })
        end
        if key == "parseUint64" then
          return "76561197960287930"
        end
        if key == "loggedOn" or key == "isSubscribedApp" or key == "isDlcInstalled" then
          return true
        end
        if key == "isOverlayEnabled" or key == "isSteamInBigPictureMode" or key == "isSteamRunningOnSteamDeck" then
          return false
        end
        return nil
      end
      rawset(self, key, fn)
      return fn
    end
  })
  return t
end

function luasteam.init() return true end
function luasteam.shutdown() end
function luasteam.runCallbacks() end

luasteam.user = make_noop_table("user")
luasteam.userStats = make_noop_table("userStats")
luasteam.friends = make_noop_table("friends")
luasteam.apps = make_noop_table("apps")
luasteam.utils = make_noop_table("utils")
luasteam.core = make_noop_table("core")
luasteam.extra = make_noop_table("extra")
luasteam.input = make_noop_table("input")
luasteam.ugc = make_noop_table("ugc")
luasteam.remoteStorage = make_noop_table("remoteStorage")

setmetatable(luasteam, {
  __index = function(self, k)
    if k == "is" or k == "is_a" or k == "super" or k == "class" then
      return nil
    end
    local sub = make_noop_table(k)
    rawset(self, k, sub)
    return sub
  end
})

return luasteam
"""

HTTPS_OFFLINE_LUA = """-- Auto-injected by MachBox L1 Love2D Repacker (offline https shim)
local https = {}
function https.request(url, options)
  return 0, "", {}
end
return https
"""

# Pure-GDScript offline Steam autoload singleton for Godot 4 games that script against
# GodotSteam without bundling a native arm64 iOS GDExtension.
GODOT_STEAM_OFFLINE_GD = """# Auto-injected by MachBox L1 Godot Repacker (offline GodotSteam autoload stub)
extends Node

signal lobby_created(connect_status, lobby_id)
signal lobby_joined(lobby_id, permissions, locked, response)
signal lobby_chat_update(lobby_id, changed_id, making_change_id, chat_state)
signal lobby_data_update(success, lobby_id, member_id)
signal p2p_session_request(remote_id)
signal p2p_session_connect_fail(steam_id, session_error)
signal join_requested(lobby_id, steam_id)
signal persona_state_change(steam_id, flags)
signal current_stats_received(game_id, result, user_id)
signal user_stats_received(game_id, result, user_id)
signal leaderboard_find_result(handle, found)
signal leaderboard_scores_downloaded(message, handle, result)
signal leaderboard_score_uploaded(success, handle, score_details)

const LOBBY_TYPE_PRIVATE := 0
const LOBBY_TYPE_FRIENDS_ONLY := 1
const LOBBY_TYPE_PUBLIC := 2
const LOBBY_TYPE_INVISIBLE := 3

const P2P_SEND_UNRELIABLE := 0
const P2P_SEND_UNRELIABLE_NO_DELAY := 1
const P2P_SEND_RELIABLE := 2
const P2P_SEND_RELIABLE_WITH_BUFFERING := 3

const CHAT_ROOM_ENTER_RESPONSE_SUCCESS := 1

const _OFFLINE_STEAM_ID := 76561197960287930
var _stats_int := {}
var _stats_float := {}
var _achievements := {}
var _lobby_data := {}

func steamInit(_retrieve_stats: bool = true) -> Dictionary:
\treturn {"status": 1, "verbal": "Steamworks active (MachBox offline stub)."}

func steamInitEx(_retrieve_stats: bool = true, _app_id: int = 0) -> Dictionary:
\treturn {"status": 0, "verbal": "Steamworks active (MachBox offline stub)."}

func isSteamRunning() -> bool:
\treturn true

func run_callbacks() -> void:
\tpass

func getSteamID() -> int:
\treturn _OFFLINE_STEAM_ID

func getPersonaName() -> String:
\treturn "Player"

func getFriendPersonaName(_steam_id: int) -> String:
\treturn "Player"

func getCurrentGameLanguage() -> String:
\treturn "english"

func isSubscribed() -> bool:
\treturn true

func isSubscribedApp(_app_id: int = 0) -> bool:
\treturn true

func isAppInstalled(_app_id: int = 0) -> bool:
\treturn true

func isDlcInstalled(_dlc_id: int = 0) -> bool:
\treturn true

func getAchievement(ach_name: String) -> Dictionary:
\treturn {"ret": true, "achieved": bool(_achievements.get(ach_name, false))}

func setAchievement(ach_name: String) -> bool:
\t_achievements[ach_name] = true
\treturn true

func clearAchievement(ach_name: String) -> bool:
\t_achievements.erase(ach_name)
\treturn true

func storeStats() -> bool:
\treturn true

func requestCurrentStats() -> bool:
\treturn true

func getStatInt(stat_name: String) -> int:
\treturn int(_stats_int.get(stat_name, 0))

func setStatInt(stat_name: String, value: int) -> bool:
\t_stats_int[stat_name] = value
\treturn true

func getStatFloat(stat_name: String) -> float:
\treturn float(_stats_float.get(stat_name, 0.0))

func setStatFloat(stat_name: String, value: float) -> bool:
\t_stats_float[stat_name] = value
\treturn true

func findLeaderboard(_lb_name: String) -> void:
\tpass

func uploadLeaderboardScore(_score: int, _keep_best: bool = true, _details: PackedInt32Array = PackedInt32Array(), _handle: int = 0) -> void:
\tpass

func downloadLeaderboardEntries(_start: int, _end: int, _type: int = 0, _handle: int = 0) -> void:
\tpass

func createLobby(_lobby_type: int = 0, _max_members: int = 4) -> void:
\tpass

func joinLobby(_lobby_id: int) -> void:
\tpass

func leaveLobby(_lobby_id: int) -> void:
\tpass

func getNumLobbyMembers(_lobby_id: int) -> int:
\treturn 0

func getLobbyMemberByIndex(_lobby_id: int, _index: int) -> int:
\treturn 0

func getLobbyOwner(_lobby_id: int) -> int:
\treturn _OFFLINE_STEAM_ID

func getLobbyData(_lobby_id: int, key: String) -> String:
\treturn str(_lobby_data.get(key, ""))

func setLobbyData(_lobby_id: int, key: String, value: String) -> bool:
\t_lobby_data[key] = value
\treturn true

func setLobbyJoinable(_lobby_id: int, _joinable: bool) -> bool:
\treturn true

func getAvailableP2PPacketSize(_channel: int = 0) -> int:
\treturn 0

func readP2PPacket(_packet_size: int, _channel: int = 0) -> Dictionary:
\treturn {}

func sendP2PPacket(_remote_id: int, _data: PackedByteArray, _send_type: int = 2, _channel: int = 0) -> bool:
\treturn false

func acceptP2PSessionWithUser(_remote_id: int) -> bool:
\treturn false

func closeP2PSessionWithUser(_remote_id: int) -> bool:
\treturn false

func allowP2PPacketRelay(_allow: bool) -> bool:
\treturn false

func activateGameOverlay(_dialog: String = "") -> void:
\tpass

func activateGameOverlayInviteDialog(_lobby_id: int) -> void:
\tpass

func setRichPresence(_key: String, _value: String) -> bool:
\treturn true

func clearRichPresence() -> void:
\tpass

func getNumberOfCurrentPlayers() -> void:
\tpass
"""


def _pck_needs_godotsteam_stub(pck_path):
    """Return True if a Godot 4 .pck references GodotSteam APIs without defining an autoload/Steam singleton."""
    if not pck_path or not os.path.isfile(pck_path):
        return False
    has_steam_refs = False
    has_autoload_steam = False
    tail = b""
    markers = (b"GodotSteam", b"Steam.steamInit", b"Steam.run_callbacks")
    with open(pck_path, "rb") as f:
        while True:
            chunk = f.read(4 * 1024 * 1024)
            if not chunk:
                break
            buf = tail + chunk
            if not has_steam_refs and any(m in buf for m in markers):
                has_steam_refs = True
            if b"autoload/Steam\x00" in buf:
                has_autoload_steam = True
                break
            tail = buf[-256:]
    return has_steam_refs and not has_autoload_steam


class RepackError(RuntimeError):
    """Raised when an L1 engine repack cannot proceed safely."""


def _safe_bundle_name(name):
    cleaned = re.sub(r"[^A-Za-z0-9 _.-]+", "", name or "").strip(" .")
    return cleaned or "RepackedGame"


def _safe_bundle_id(name):
    slug = re.sub(r"[^a-zA-Z0-9]+", "-", (name or "game").lower()).strip("-") or "game"
    return f"com.machbox.repack.{slug[:40]}"


def _find_zip_offset_in_file(path):
    """Return byte offset of embedded ZIP archive (fused .exe) or 0 if pure ZIP, else -1."""
    if not os.path.isfile(path):
        return -1
    fsize = os.path.getsize(path)
    if fsize < 22:
        return -1
    with open(path, "rb") as f:
        head = f.read(4)
        if head == b"PK\x03\x04":
            return 0
        tail_sz = min(fsize, 65557)
        f.seek(fsize - tail_sz)
        tail = f.read(tail_sz)
    eocd = tail.rfind(b"PK\x05\x06")
    if eocd < 0 or eocd + 22 > len(tail):
        return -1
    cd_size, cd_off = struct.unpack_from("<II", tail, eocd + 12)
    eocd_abs = (fsize - tail_sz) + eocd
    # ZIP base offset inside fused PE = eocd_abs - (cd_off + cd_size)
    base = eocd_abs - (cd_off + cd_size)
    if base < 0 or base >= fsize:
        return -1
    with open(path, "rb") as f:
        f.seek(base)
        if f.read(4) == b"PK\x03\x04":
            return base
    return -1


def _extract_clean_love_zip(src_path, dst_love_path, inject_luasteam=True, inject_https=True):
    """Extract pure .love ZIP from a .love file or fused .exe, injecting offline Lua shims."""
    zip_off = _find_zip_offset_in_file(src_path)
    if zip_off < 0:
        raise RepackError(f"No valid Love2D ZIP archive found in {src_path}")

    with open(src_path, "rb") as f:
        f.seek(zip_off)
        raw_zip = f.read()

    # Validate & optionally inject offline luasteam.lua / https.lua
    injected = []
    in_buf = io.BytesIO(raw_zip)
    with zipfile.ZipFile(in_buf, "r") as zin:
        names = set(zin.namelist())
        names_lower = {n.lower() for n in names}
        if "main.lua" not in names_lower:
            raise RepackError(f"Archive {src_path} does not contain main.lua")

        need_luasteam = inject_luasteam and "luasteam.lua" not in names_lower
        need_https = inject_https and "https.lua" not in names_lower

        if not need_luasteam and not need_https:
            with open(dst_love_path, "wb") as out_f:
                out_f.write(raw_zip)
            return injected

        # Rewrite cleanly with injected pure-Lua shims at archive root
        with zipfile.ZipFile(dst_love_path, "w") as zout:
            for item in zin.infolist():
                data = zin.read(item.filename)
                zi = zipfile.ZipInfo(item.filename, date_time=item.date_time)
                zi.compress_type = item.compress_type
                zi.external_attr = item.external_attr
                zout.writestr(zi, data)
            if need_luasteam:
                zout.writestr("luasteam.lua", LUASTEAM_OFFLINE_LUA.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
                injected.append("luasteam.lua")
            if need_https:
                zout.writestr("https.lua", HTTPS_OFFLINE_LUA.encode("utf-8"), compress_type=zipfile.ZIP_DEFLATED)
                injected.append("https.lua")
    return injected


def _read_plist(path):
    with open(path, "rb") as f:
        return plistlib.load(f)


def _write_plist(info, path):
    with open(path, "wb") as f:
        plistlib.dump(info, f)


def _repair_framework_symlinks_in_app(app_path):
    """Repair macOS .framework symlinks flattened into text stubs when extracted from ZIP on Windows."""
    fw_roots = []
    for root, dirs, _files in os.walk(app_path):
        for d in list(dirs):
            if d.endswith(".framework"):
                fw_roots.append(os.path.join(root, d))
    for fw in fw_roots:
        versions_dir = os.path.join(fw, "Versions")
        if not os.path.isdir(versions_dir):
            continue
        cur = os.path.join(versions_dir, "Current")
        real = None
        if os.path.islink(cur):
            cand = os.path.realpath(cur)
            if os.path.isdir(cand):
                real = cand
        elif os.path.isdir(cur):
            real = cur
        elif os.path.isfile(cur) and os.path.getsize(cur) < 64:
            try:
                with open(cur, "r", encoding="utf-8", errors="ignore") as f:
                    target = f.read().strip()
                cand = os.path.join(versions_dir, target)
                if target and os.path.isdir(cand):
                    real = cand
            except OSError:
                pass
        if real is None:
            for entry in sorted(os.listdir(versions_dir)):
                if entry == "Current":
                    continue
                cand = os.path.join(versions_dir, entry)
                if os.path.isdir(cand):
                    real = cand
                    break
        if not real or not os.path.isdir(real):
            continue
        for entry in list(os.listdir(fw)):
            p = os.path.join(fw, entry)
            if os.path.islink(p):
                os.remove(p)
            elif os.path.isfile(p) and os.path.getsize(p) < 256 and not macho.is_macho_binary(p):
                try:
                    with open(p, "rb") as f:
                        raw = f.read()
                    if raw.startswith((b"Versions/", b"Resources/", b"Headers/")) or b"Versions/" in raw:
                        os.remove(p)
                except OSError:
                    pass
        for entry in list(os.listdir(real)):
            src = os.path.join(real, entry)
            dst = os.path.join(fw, entry)
            if os.path.exists(dst) or os.path.islink(dst):
                if os.path.isdir(dst) and not os.path.islink(dst):
                    shutil.rmtree(dst, ignore_errors=True)
                else:
                    os.remove(dst)
            shutil.move(src, dst)
        shutil.rmtree(versions_dir, ignore_errors=True)
        res_plist = os.path.join(fw, "Resources", "Info.plist")
        top_plist = os.path.join(fw, "Info.plist")
        if os.path.isfile(res_plist) and not os.path.exists(top_plist):
            shutil.move(res_plist, top_plist)
        shutil.rmtree(os.path.join(fw, "_CodeSignature"), ignore_errors=True)


def _extract_macos_zip(zip_path, dest_dir):
    """Extract a macOS .zip preserving symlinks on POSIX and dereferencing frameworks cleanly on Windows."""
    symlinks = []
    dest_root = os.path.abspath(dest_dir)
    with zipfile.ZipFile(zip_path, "r") as zf:
        for zi in zf.infolist():
            mode = (zi.external_attr >> 16) & 0o170000
            if mode == 0o120000:
                target = zf.read(zi.filename).decode("utf-8", errors="replace").strip()
                symlinks.append((zi.filename, target))
                continue
            out_path = os.path.abspath(os.path.join(dest_root, zi.filename))
            if out_path != dest_root and not out_path.startswith(dest_root + os.sep):
                continue
            if zi.is_dir():
                os.makedirs(out_path, exist_ok=True)
                continue
            os.makedirs(os.path.dirname(out_path), exist_ok=True)
            with zf.open(zi, "r") as src, open(out_path, "wb") as dst:
                shutil.copyfileobj(src, dst)
            unix_perm = (zi.external_attr >> 16) & 0o777
            if sys.platform != "win32" and unix_perm:
                try:
                    os.chmod(out_path, unix_perm)
                except OSError:
                    pass
    if sys.platform != "win32":
        for rel, target in symlinks:
            link_path = os.path.abspath(os.path.join(dest_root, rel))
            if link_path != dest_root and not link_path.startswith(dest_root + os.sep):
                continue
            os.makedirs(os.path.dirname(link_path), exist_ok=True)
            if os.path.lexists(link_path):
                if os.path.isdir(link_path) and not os.path.islink(link_path):
                    shutil.rmtree(link_path, ignore_errors=True)
                else:
                    os.remove(link_path)
            os.symlink(target, link_path)
    else:
        for _root, dirs, _files in os.walk(dest_root):
            for d in list(dirs):
                if d.endswith(".app"):
                    _repair_framework_symlinks_in_app(os.path.join(_root, d))
        # Materialize remaining non-framework relative file/dir symlinks (e.g. libfoo.dylib -> libfoo.1.dylib) on Windows
        for rel, target in symlinks:
            if ".framework/" in rel.replace("\\", "/"):
                continue
            link_path = os.path.abspath(os.path.join(dest_root, rel))
            if link_path == dest_root or not link_path.startswith(dest_root + os.sep):
                continue
            if os.path.exists(link_path):
                continue
            resolved = os.path.abspath(os.path.join(os.path.dirname(link_path), target.replace("/", os.sep)))
            if not resolved.startswith(dest_root + os.sep) or not os.path.exists(resolved):
                continue
            os.makedirs(os.path.dirname(link_path), exist_ok=True)
            if os.path.isdir(resolved):
                shutil.copytree(resolved, link_path)
            else:
                shutil.copy2(resolved, link_path)


def _is_valid_arm64_love_app(app_path):
    if not app_path or not os.path.isdir(app_path):
        return False
    info_p = os.path.join(app_path, "Contents", "Info.plist")
    if not os.path.isfile(info_p):
        return False
    try:
        info = _read_plist(info_p)
    except Exception:
        return False
    exe = info.get("CFBundleExecutable", "")
    exe_p = os.path.join(app_path, "Contents", "MacOS", exe) if exe else ""
    if not exe_p or not os.path.isfile(exe_p):
        return False
    archs = macho.macho_archs(exe_p)
    if "arm64" not in archs:
        return False
    love_fw = os.path.join(app_path, "Contents", "Frameworks", "love.framework")
    if not os.path.isdir(love_fw):
        return False
    if os.path.isdir(os.path.join(love_fw, "Versions")) and sys.platform == "win32":
        _repair_framework_symlinks_in_app(app_path)
    return True


def _seed_love2d_runner_from_template(src_app, cache_app):
    """Copy a clean arm64 Love2D .app template into runner cache (stripping any game .love files)."""
    if os.path.isdir(cache_app):
        shutil.rmtree(cache_app, ignore_errors=True)
    os.makedirs(os.path.dirname(cache_app), exist_ok=True)
    shutil.copytree(
        src_app,
        cache_app,
        symlinks=(sys.platform != "win32"),
        ignore=lambda d, names: [
            n for n in names
            if n.lower().endswith(".love") or n == "_CodeSignature" or n.startswith("._")
        ],
    )
    if sys.platform == "win32":
        _repair_framework_symlinks_in_app(cache_app)
    # Also remove any game-specific native dylibs like luasteam.so inside Resources/MacOS if present
    for sub in ("Resources", "MacOS"):
        sdir = os.path.join(cache_app, "Contents", sub)
        if os.path.isdir(sdir):
            for fn in list(os.listdir(sdir)):
                if fn.lower() in ("luasteam.so", "luasteam.dylib", "https.so", "libsteam_api.dylib"):
                    try:
                        os.remove(os.path.join(sdir, fn))
                    except OSError:
                        pass
    return cache_app


def resolve_love2d_runner(runner_dir=None, allow_download=True):
    """Locate or obtain a clean arm64 Love2D 11.5 macOS .app runner template."""
    candidates = []
    if runner_dir:
        rd = os.path.abspath(runner_dir)
        candidates.extend([rd, os.path.join(rd, "love.app"), os.path.join(rd, "love2d", "love.app")])
    cache_app = os.path.join(DEFAULT_RUNNERS_ROOT, "love2d", "love.app")
    candidates.append(cache_app)
    candidates.append("/Applications/love.app")

    for c in candidates:
        if _is_valid_arm64_love_app(c):
            return c

    # Auto-seed from any local arm64 Love2D .app (e.g. Steam Library Balatro.app) if present
    local_probes = [
        "/Applications/love.app",
        os.path.expanduser("~/Applications/love.app"),
    ]
    for steam_root in (
        os.path.expanduser("~/Library/Application Support/Steam/steamapps/common"),
    ):
        if os.path.isdir(steam_root):
            for entry in sorted(os.listdir(steam_root)):
                ep = os.path.join(steam_root, entry)
                if not os.path.isdir(ep):
                    continue
                for sub in sorted(os.listdir(ep)):
                    if sub.endswith(".app"):
                        local_probes.append(os.path.join(ep, sub))

    for probe in local_probes:
        if _is_valid_arm64_love_app(probe):
            return _seed_love2d_runner_from_template(probe, cache_app)

    if allow_download:
        os.makedirs(os.path.dirname(cache_app), exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="machbox_love_dl_") as td:
            zip_p = os.path.join(td, "love-11.5-macos.zip")
            urllib.request.urlretrieve(LOVE2D_OFFICIAL_URL, zip_p)
            _extract_macos_zip(zip_p, td)
            for root, dirs, _ in os.walk(td):
                for d in dirs:
                    if d.lower() == "love.app":
                        cand = os.path.join(root, d)
                        if _is_valid_arm64_love_app(cand):
                            return _seed_love2d_runner_from_template(cand, cache_app)

    raise RepackError(
        "No arm64 Love2D runner template found. Place love.app in ~/.maccontainer/runners/love2d/love.app "
        "or pass --runner-dir."
    )


def _find_love_source(source_path):
    """Locate .love file or fused .exe containing a Love2D archive inside source_path."""
    if os.path.isfile(source_path):
        li = ei.inspect_love_archive(source_path)
        if li["is_love"]:
            return source_path, li
        raise RepackError(f"File is not a valid Love2D archive or fused executable: {source_path}")

    # Directory or .app bundle
    love_cands = []
    exe_cands = []
    for root, dirs, files in os.walk(source_path):
        dirs[:] = [d for d in sorted(dirs) if d not in ("_CodeSignature", "__pycache__")]
        for fn in sorted(files):
            low = fn.lower()
            full = os.path.join(root, fn)
            if low.endswith(".love"):
                love_cands.append(full)
            elif low.endswith(".exe"):
                exe_cands.append(full)

    for p in love_cands + exe_cands:
        li = ei.inspect_love_archive(p)
        if li["is_love"]:
            return p, li
    raise RepackError(f"No Love2D .love archive or fused .exe found inside {source_path}")


def repack_love2d(source_path, out_app_path, *, game_name=None, runner_dir=None, allow_download=True):
    """Repack a Love2D game (Windows fused .exe / .love / Intel .app) into a clean arm64 .app."""
    source_path = os.path.abspath(source_path)
    out_app_path = os.path.abspath(out_app_path)
    love_src, love_info = _find_love_source(source_path)

    # Check unknown native plugins if source is a Windows/Intel folder (exclude standard/replaceable libs)
    if os.path.isdir(source_path) and not source_path.endswith(".app"):
        insp = ei.inspect_installed_game(source_path)
        if insp["blocking_plugins"]:
            raise RepackError(
                f"Love2D game contains unsupported native x86 plugin(s): {', '.join(insp['blocking_plugins'][:4])}"
            )

    if not runner_dir and _is_valid_arm64_love_app(source_path):
        runner_app = source_path
    else:
        try:
            runner_app = resolve_love2d_runner(runner_dir=runner_dir, allow_download=allow_download)
        except RepackError:
            if _is_valid_arm64_love_app(source_path):
                runner_app = source_path
            else:
                raise

    if not game_name:
        base = os.path.basename(source_path.rstrip(os.sep))
        for ext in (".app", ".exe", ".love"):
            if base.lower().endswith(ext):
                base = base[:-len(ext)]
                break
        game_name = _safe_bundle_name(base)

    shutil.rmtree(out_app_path, ignore_errors=True)
    os.makedirs(os.path.dirname(out_app_path), exist_ok=True)
    shutil.copytree(
        runner_app,
        out_app_path,
        symlinks=(sys.platform != "win32"),
        ignore=lambda d, names: [
            n for n in names
            if n.lower().endswith(".love") or n == "_CodeSignature" or n.startswith("._")
        ],
    )
    if sys.platform == "win32":
        _repair_framework_symlinks_in_app(out_app_path)

    res_dir = os.path.join(out_app_path, "Contents", "Resources")
    os.makedirs(res_dir, exist_ok=True)
    dst_love = os.path.join(res_dir, f"{game_name}.love")
    injected = _extract_clean_love_zip(
        love_src,
        dst_love,
        inject_luasteam=bool(love_info.get("requires_luasteam") or True),
        inject_https=True,
    )

    # Preserve non-Steam arm64 helper dylibs (e.g. libkcolorspace/libkrequest) from an existing .app bundle
    if os.path.isdir(source_path) and source_path.lower().endswith(".app") and runner_app != source_path:
        src_fw_dir = os.path.join(source_path, "Contents", "Frameworks")
        dst_fw_dir = os.path.join(out_app_path, "Contents", "Frameworks")
        skip_names = {"luasteam.so", "luasteam.dylib", "https.so", "libsteam_api.dylib"}
        if os.path.isdir(src_fw_dir):
            os.makedirs(dst_fw_dir, exist_ok=True)
            for fn in sorted(os.listdir(src_fw_dir)):
                if fn.lower().endswith(".dylib") and fn.lower() not in skip_names:
                    sp = os.path.join(src_fw_dir, fn)
                    dp = os.path.join(dst_fw_dir, fn)
                    if os.path.isfile(sp) and not os.path.exists(dp) and "arm64" in macho.macho_archs(sp):
                        shutil.copy2(sp, dp)

    # Strip any leftover x86/Mac luasteam.so in Frameworks or MacOS so Lua require() resolves our injected .lua shim
    for sub in ("MacOS", "Frameworks", "Resources"):
        sdir = os.path.join(out_app_path, "Contents", sub)
        if os.path.isdir(sdir):
            for fn in list(os.listdir(sdir)):
                if fn.lower() in ("luasteam.so", "luasteam.dylib", "https.so", "libsteam_api.dylib"):
                    try:
                        os.remove(os.path.join(sdir, fn))
                    except OSError:
                        pass

    # Patch LÖVE 11.5 embedded jitsetup.lua inside love.framework:
    # LÖVE already calls jit.off() on arm64, but runs 5 dead "for i=1, 100 do end"
    # JIT warmup loops BEFORE jit.off(), crashing on Zero-JIT iOS with SIGILL.
    # Same-length in-place replacement disables JIT cleanly before any mcode mmap.
    love_fw_dir = os.path.join(out_app_path, "Contents", "Frameworks", "love.framework")
    if os.path.isdir(love_fw_dir):
        needle = b"for i=1, 100 do end"
        repl = b"jit.off()          "
        for root, _dirs, files in os.walk(love_fw_dir):
            for fn in files:
                if fn == "love":
                    fp = os.path.join(root, fn)
                    if not os.path.islink(fp) and os.path.isfile(fp):
                        with open(fp, "rb") as f:
                            raw = f.read()
                        if needle in raw:
                            with open(fp, "wb") as f:
                                f.write(raw.replace(needle, repl))

    info_p = os.path.join(out_app_path, "Contents", "Info.plist")
    info = _read_plist(info_p)
    info["CFBundleName"] = game_name
    info["CFBundleDisplayName"] = game_name
    info["CFBundleIdentifier"] = _safe_bundle_id(game_name)
    # Preserve custom .icns icon when repacking an existing macOS .app bundle (e.g. Balatro.app)
    if os.path.isdir(source_path) and source_path.lower().endswith(".app"):
        src_plist_p = os.path.join(source_path, "Contents", "Info.plist")
        if os.path.isfile(src_plist_p):
            try:
                src_info = _read_plist(src_plist_p)
                icon_name = src_info.get("CFBundleIconFile", "")
                if icon_name:
                    icon_fn = icon_name if icon_name.lower().endswith(".icns") else f"{icon_name}.icns"
                    src_icns = os.path.join(source_path, "Contents", "Resources", icon_fn)
                    if os.path.isfile(src_icns):
                        shutil.copy2(src_icns, os.path.join(res_dir, icon_fn))
                        info["CFBundleIconFile"] = icon_name
            except Exception:
                pass
    # Remove UTExportedTypeDeclarations if present (avoids LaunchServices clutter)
    info.pop("UTExportedTypeDeclarations", None)
    _write_plist(info, info_p)

    return {
        "engine": "love2d",
        "out_app": out_app_path,
        "game_name": game_name,
        "love_source": love_src,
        "love_output": dst_love,
        "runner_template": runner_app,
        "injected_shims": injected,
        "requires_luasteam": bool(love_info.get("requires_luasteam")),
    }


def _extract_godot_pck(src_path, dst_pck_path):
    """Copy standalone .pck or carve embedded GDPC payload from a fused Windows .exe."""
    gi = ei.inspect_godot_pck(src_path)
    if not gi["is_godot_pck"]:
        raise RepackError(f"Not a valid Godot GDPC .pck or fused executable: {src_path}")
    with open(src_path, "rb") as f:
        is_standalone = f.read(4) == b"GDPC"
    if is_standalone:
        shutil.copy2(src_path, dst_pck_path)
        return gi
    # Fused .exe: read trailer [8-byte pck_size][4-byte 'GDPC']
    fsize = os.path.getsize(src_path)
    with open(src_path, "rb") as f:
        f.seek(fsize - 12)
        pck_size = struct.unpack("<Q", f.read(8))[0]
        start = fsize - 12 - pck_size
        if start < 0:
            raise RepackError(f"Corrupt fused Godot GDPC trailer in {src_path}")
        f.seek(start)
        with open(dst_pck_path, "wb") as out_f:
            rem = pck_size
            while rem > 0:
                chunk = f.read(min(rem, 1 << 20))
                if not chunk:
                    break
                out_f.write(chunk)
                rem -= len(chunk)
    if start > 0:
        _rebase_carved_pck_offsets(dst_pck_path, start, pck_size)
    return gi


def _rebase_carved_pck_offsets(pck_path, start, pck_size):
    """Adjust absolute exe-relative offsets after carving a fused Godot .pck."""
    with open(pck_path, "r+b") as pf:
        hdr = pf.read(32)
        if len(hdr) < 32:
            return
        magic, ver, _maj, _min, _pat, flags, file_base = struct.unpack("<4sIIIIIQ", hdr)
        if magic != b"GDPC":
            return
        if ver >= 2:
            if not (flags & 0x2) and file_base >= start:
                pf.seek(24)
                pf.write(struct.pack("<Q", file_base - start))
            return
        # PCK v0/v1: header is 4(magic) + 4*4(ver,maj,min,pat) + 16*4(reserved) = 84 bytes
        pf.seek(84)
        cnt_raw = pf.read(4)
        if len(cnt_raw) < 4:
            return
        nfiles = struct.unpack("<I", cnt_raw)[0]
        if nfiles == 0 or nfiles > 1_000_000:
            return
        ofs_positions = []
        for _ in range(nfiles):
            plen_raw = pf.read(4)
            if len(plen_raw) < 4:
                return
            plen = struct.unpack("<I", plen_raw)[0]
            if pf.seek(plen, os.SEEK_CUR) <= 0:
                return
            ofs_pos = pf.tell()
            meta = pf.read(32)  # ofs(8) + sz(8) + md5(16)
            if len(meta) < 32:
                return
            ofs = struct.unpack("<Q", meta[:8])[0]
            if not (start <= ofs < start + pck_size):
                return
            ofs_positions.append((ofs_pos, ofs - start))
        for ofs_pos, new_ofs in ofs_positions:
            pf.seek(ofs_pos)
            pf.write(struct.pack("<Q", new_ofs))


def _find_godot_source(source_path):
    if os.path.isfile(source_path):
        gi = ei.inspect_godot_pck(source_path)
        if gi["is_godot_pck"]:
            return source_path, gi
        raise RepackError(f"File is not a Godot .pck or fused .exe: {source_path}")
    pcks, exes = [], []
    for root, dirs, files in os.walk(source_path):
        dirs[:] = [d for d in sorted(dirs) if d not in ("_CodeSignature", "__pycache__")]
        for fn in sorted(files):
            low = fn.lower()
            full = os.path.join(root, fn)
            if low.endswith(".pck"):
                pcks.append(full)
            elif low.endswith(".exe"):
                exes.append(full)
    for p in pcks + exes:
        gi = ei.inspect_godot_pck(p)
        if gi["is_godot_pck"]:
            return p, gi
    raise RepackError(f"No Godot .pck or fused executable found in {source_path}")


def _http_probe_size(url, timeout=30):
    """Return (total_size, supports_range) via a 1-byte GET Range probe."""
    use_curl = bool(shutil.which("curl")) and not url.startswith(("http://127.0.0.1", "http://localhost"))
    if use_curl:
        r = subprocess.run(
            ["curl", "-sL", "-D", "-", "-o", os.devnull, "-r", "0-0", "--max-time", str(timeout), url],
            capture_output=True,
        )
        if r.returncode != 0:
            raise RepackError(f"curl probe failed ({r.returncode}): {r.stderr.decode('utf-8', 'ignore')}")
        hdrs = r.stdout.decode("utf-8", errors="replace")
        crs = [ln.split(":", 1)[1].strip() for ln in hdrs.splitlines() if ln.lower().startswith("content-range:")]
        if crs and "/" in crs[-1]:
            tail = crs[-1].split("/")[-1].strip()
            if tail.isdigit():
                return int(tail), True
        cls = [ln.split(":", 1)[1].strip() for ln in hdrs.splitlines() if ln.lower().startswith("content-length:")]
        return (int(cls[-1]) if cls and cls[-1].isdigit() else 0), False

    req = urllib.request.Request(url, headers={"Range": "bytes=0-0", "User-Agent": "MachBox/1.0", "Connection": "close"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        cr = resp.headers.get("Content-Range", "")
        if "/" in cr:
            tail = cr.split("/")[-1].strip()
            if tail.isdigit():
                return int(tail), True
        cl = resp.headers.get("Content-Length", "0")
        return (int(cl) if cl.isdigit() else 0), False


def _http_read_range(url, start, end, timeout=120):
    use_curl = bool(shutil.which("curl")) and not url.startswith(("http://127.0.0.1", "http://localhost"))
    if use_curl:
        r = subprocess.run(
            ["curl", "-sfL", "-r", f"{start}-{end}", "--max-time", str(timeout), url],
            capture_output=True,
        )
        if r.returncode != 0:
            raise RepackError(f"curl range download failed ({r.returncode}) for {url}")
        return r.stdout

    req = urllib.request.Request(
        url, headers={"Range": f"bytes={start}-{end}", "User-Agent": "MachBox/1.0", "Connection": "close"}
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


class _HttpRangeFile(io.RawIOBase):
    """Seekable HTTP Range reader backed by tail + single-member prefetch windows for zipfile.ZipFile."""

    def __init__(self, url, size):
        self.url = url
        self.size = int(size)
        self.pos = 0
        self._tail = None
        self._tail_start = 0
        self._win_start = 0
        self._win_data = b""

    def readable(self):
        return True

    def seekable(self):
        return True

    def seek(self, offset, whence=io.SEEK_SET):
        if whence == io.SEEK_SET:
            self.pos = offset
        elif whence == io.SEEK_CUR:
            self.pos += offset
        elif whence == io.SEEK_END:
            self.pos = self.size + offset
        return self.pos

    def tell(self):
        return self.pos

    def prefetch_window(self, start, end):
        start = max(0, int(start))
        end = min(self.size - 1, int(end))
        if end >= start:
            self._win_start = start
            self._win_data = _http_read_range(self.url, start, end, timeout=300)

    def read(self, n=-1):
        if n is None or n < 0:
            n = self.size - self.pos
        if n <= 0 or self.pos >= self.size:
            return b""
        end = min(self.size - 1, self.pos + n - 1)
        if self._win_data and self._win_start <= self.pos and (end + 1) <= (self._win_start + len(self._win_data)):
            off = self.pos - self._win_start
            chunk = self._win_data[off : off + (end - self.pos + 1)]
            self.pos += len(chunk)
            return chunk
        tail_sz = min(131072, self.size)
        tail_start = self.size - tail_sz
        if self.pos >= tail_start:
            if self._tail is None:
                self._tail = _http_read_range(self.url, tail_start, self.size - 1)
                self._tail_start = tail_start
            chunk = self._tail[self.pos - self._tail_start : end - self._tail_start + 1]
            self.pos += len(chunk)
            return chunk
        data = _http_read_range(self.url, self.pos, end)
        self.pos += len(data)
        return data


def _download_zip_member_range(url, member_names, dst_path):
    """Download a single member from a remote ZIP/TPZ using HTTP Range when supported."""
    os.makedirs(os.path.dirname(dst_path), exist_ok=True)
    size, supports_range = _http_probe_size(url)
    if supports_range and size > 0:
        rf = _HttpRangeFile(url, size)
        with zipfile.ZipFile(rf, "r") as zf:
            names = set(zf.namelist())
            chosen = next((m for m in member_names if m in names), None)
            if not chosen:
                raise RepackError(f"None of {member_names} found in {url}")
            info = zf.getinfo(chosen)
            # Prefetch exact member range (LFH + name + extra + data descriptor margin) in 1 HTTP request
            m_start = info.header_offset
            m_end = min(size - 1, m_start + 512 + info.compress_size + 4096)
            rf.prefetch_window(m_start, m_end)
            with zf.open(chosen, "r") as src, open(dst_path, "wb") as dst:
                shutil.copyfileobj(src, dst, length=1 << 20)
            return chosen

    # Fallback: full download if server does not advertise byte ranges
    with tempfile.TemporaryDirectory(prefix="machbox_dl_") as tmp:
        full_tpz = os.path.join(tmp, "archive.tpz")
        req = urllib.request.Request(url, headers={"User-Agent": "MachBox/1.0"})
        with urllib.request.urlopen(req, timeout=180) as resp, open(full_tpz, "wb") as out_f:
            shutil.copyfileobj(resp, out_f, length=1 << 20)
        with zipfile.ZipFile(full_tpz, "r") as zf:
            names = set(zf.namelist())
            chosen = next((m for m in member_names if m in names), None)
            if not chosen:
                raise RepackError(f"None of {member_names} found in {url}")
            with zf.open(chosen, "r") as src, open(dst_path, "wb") as dst:
                shutil.copyfileobj(src, dst, length=1 << 20)
            return chosen


def _materialize_godot_template_app(inner_zip_path, dst_app_dir, *, version="4.0.0"):
    """Extract official macos.zip / osx.zip template into a clean arm64 Godot.app."""
    dst_app_dir = os.path.abspath(dst_app_dir)
    os.makedirs(os.path.dirname(dst_app_dir), exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="machbox_godot_tpl_") as tmp:
        _extract_macos_zip(inner_zip_path, tmp)
        src_app = None
        for root, dirs, _files in os.walk(tmp):
            for d in sorted(dirs):
                if d in ("macos_template.app", "osx_template.app") or d.endswith(".app"):
                    cand = os.path.join(root, d)
                    if os.path.isfile(os.path.join(cand, "Contents", "Info.plist")):
                        src_app = cand
                        break
            if src_app:
                break
        if not src_app:
            raise RepackError(f"No macOS .app template found inside {inner_zip_path}")

        macos_dir = os.path.join(src_app, "Contents", "MacOS")
        bins = sorted(f for f in os.listdir(macos_dir) if os.path.isfile(os.path.join(macos_dir, f)))
        release_bin = None
        for pref in ("godot_macos_release.universal", "godot_osx_release.64", "Godot"):
            if pref in bins:
                release_bin = pref
                break
        if not release_bin:
            release_bin = next((b for b in bins if "release" in b.lower()), bins[0] if bins else None)
        if not release_bin:
            raise RepackError(f"No Godot binary found in {macos_dir}")

        target_exe = os.path.join(macos_dir, "Godot")
        for b in bins:
            bp = os.path.join(macos_dir, b)
            if b == release_bin:
                if b != "Godot":
                    shutil.move(bp, target_exe)
            else:
                os.remove(bp)
        os.chmod(target_exe, 0o755)

        archs = macho.macho_archs(target_exe)
        if "arm64" not in archs:
            raise RepackError(
                f"Downloaded Godot template {version} binary has no arm64 slice (archs={archs})"
            )

        info_p = os.path.join(src_app, "Contents", "Info.plist")
        with open(info_p, "r", encoding="utf-8", errors="replace") as f:
            raw_plist = f.read()
        ver_str = str(version or "4.0.0").split("-")[0]
        subs = {
            "$usage_descriptions": "",
            "$highres": "\t<true/>",
            "$binary": "Godot",
            "$name": "Godot",
            "$bundle_identifier": "org.godotengine.template",
            "$identifier": "org.godotengine.template",
            "$short_version": ver_str,
            "$version": ver_str,
            "$signature": "????",
            "$app_category": "games",
            "$min_version": "11.0",
            "$copyright": "",
            "$info": "Godot Engine",
            "$platfbuild": "15F31d",
            "$sdkver": "14.5",
            "$sdkbuild": "23F73",
            "$sdkname": "macosx14.5",
            "$xcodever": "1540",
            "$xcodebuild": "15F31d",
        }
        for k, v in subs.items():
            raw_plist = raw_plist.replace(k, v)
        info = plistlib.loads(raw_plist.encode("utf-8"))
        _write_plist(info, info_p)

        shutil.rmtree(dst_app_dir, ignore_errors=True)
        shutil.copytree(src_app, dst_app_dir, symlinks=(sys.platform != "win32"))
        if sys.platform == "win32":
            _repair_framework_symlinks_in_app(dst_app_dir)
    return dst_app_dir


def _godot_candidate_tags(version):
    parts = [int(p) for p in re.findall(r"\d+", str(version or ""))[:3]]
    major = parts[0] if len(parts) >= 1 else 4
    minor_num = parts[1] if len(parts) >= 2 else 0
    minor = f"{major}.{minor_num}"
    tags = []
    if len(parts) >= 3 and (major >= 4 or (major == 3 and minor_num >= 5)):
        tags.append(f"{major}.{minor_num}.{parts[2]}-stable")
    if minor in GODOT_PATCH_TAGS:
        tags.append(GODOT_PATCH_TAGS[minor])
    elif major == 3 and minor_num < 5:
        tags.append(GODOT_PATCH_TAGS["3.5"])
    seen = []
    for t in tags:
        if t not in seen:
            seen.append(t)
    return seen


def resolve_godot_runner(version, runner_dir=None, exact_only=False, allow_download=True):
    """Locate or download a matching arm64 Godot macOS template .app."""
    parts = (version or "").split(".")
    minor = ".".join(parts[:2]) if len(parts) >= 2 else version
    cands = []
    if runner_dir:
        rd = os.path.abspath(runner_dir)
        cands.append(os.path.join(rd, version, "Godot.app"))
        if os.path.basename(rd) == "Godot.app" and os.path.basename(os.path.dirname(rd)) == version:
            cands.append(rd)
        if not exact_only:
            cands.extend([
                rd,
                os.path.join(rd, "Godot.app"),
                os.path.join(rd, minor, "Godot.app"),
            ])
    cands.append(os.path.join(DEFAULT_RUNNERS_ROOT, "godot", version, "Godot.app"))
    if not exact_only:
        cands.extend([
            os.path.join(DEFAULT_RUNNERS_ROOT, "godot", minor, "Godot.app"),
            os.path.join(DEFAULT_RUNNERS_ROOT, "godot", "Godot.app"),
        ])
    for c in cands:
        if os.path.isdir(c) and os.path.isfile(os.path.join(c, "Contents", "Info.plist")):
            info = _read_plist(os.path.join(c, "Contents", "Info.plist"))
            exe = info.get("CFBundleExecutable", "")
            exe_p = os.path.join(c, "Contents", "MacOS", exe) if exe else ""
            if exe_p and os.path.isfile(exe_p) and "arm64" in macho.macho_archs(exe_p):
                if sys.platform == "win32":
                    _repair_framework_symlinks_in_app(c)
                return c

    if allow_download and not exact_only:
        cache_dir = os.path.join(DEFAULT_RUNNERS_ROOT, "godot", version or minor)
        dst_app = os.path.join(cache_dir, "Godot.app")
        last_err = None
        for tag in _godot_candidate_tags(version):
            url = GODOT_EXPORT_TEMPLATE_URL_TMPL.format(tag=tag)
            try:
                os.makedirs(cache_dir, exist_ok=True)
                tpl_zip = os.path.join(cache_dir, f"godot_{tag}_macos.zip")
                _download_zip_member_range(url, ("templates/macos.zip", "templates/osx.zip"), tpl_zip)
                _materialize_godot_template_app(tpl_zip, dst_app, version=tag)
                try:
                    os.remove(tpl_zip)
                except OSError:
                    pass
                return dst_app
            except Exception as exc:
                last_err = exc
        if last_err:
            raise RepackError(
                f"Failed to download arm64 Godot {version} macOS template ({last_err}). "
                f"Place Godot.app in ~/.maccontainer/runners/godot/{version}/Godot.app or pass --runner-dir."
            )

    raise RepackError(
        f"No arm64 Godot {version} macOS export template found. "
        f"Place Godot.app in ~/.maccontainer/runners/godot/{version}/Godot.app or pass --runner-dir."
    )


def repack_godot(source_path, out_app_path, *, game_name=None, runner_dir=None, allow_download=True):
    """Repack a pure GDScript Godot .pck / fused .exe into a matching-version arm64 .app."""
    source_path = os.path.abspath(source_path)
    out_app_path = os.path.abspath(out_app_path)
    pck_src, gi = _find_godot_source(source_path)

    exact_runner = None
    try:
        exact_runner = resolve_godot_runner(gi["godot_version"], runner_dir=runner_dir, exact_only=True, allow_download=False)
    except RepackError:
        exact_runner = None

    if not gi["is_official_minor"] and not exact_runner:
        raise RepackError(
            f"Godot version {gi['godot_version']} is a custom/forked engine build; "
            "cannot safely repack with an official template (routed to L3)."
        )

    if os.path.isdir(source_path):
        insp = ei.inspect_installed_game(source_path)
        allow_custom = bool(exact_runner and insp.get("engine", "").endswith("_custom") and not insp.get("blocking_plugins"))
        if not allow_custom and (insp["tier"] != "L1" or insp["repack_engine"] != "godot"):
            raise RepackError(f"Godot repack rejected by safety gate: {insp['reason_en']}")

    runner_app = exact_runner or resolve_godot_runner(gi["godot_version"], runner_dir=runner_dir, allow_download=allow_download)

    if not game_name:
        base = os.path.basename(source_path.rstrip(os.sep))
        for ext in (".app", ".exe", ".pck"):
            if base.lower().endswith(ext):
                base = base[:-len(ext)]
                break
        game_name = _safe_bundle_name(base)

    shutil.rmtree(out_app_path, ignore_errors=True)
    os.makedirs(os.path.dirname(out_app_path), exist_ok=True)
    shutil.copytree(runner_app, out_app_path, symlinks=(sys.platform != "win32"))
    if sys.platform == "win32":
        _repair_framework_symlinks_in_app(out_app_path)

    info_p = os.path.join(out_app_path, "Contents", "Info.plist")
    info = _read_plist(info_p)
    exe = info.get("CFBundleExecutable", "Godot")
    res_dir = os.path.join(out_app_path, "Contents", "Resources")
    os.makedirs(res_dir, exist_ok=True)
    # Godot macOS template auto-loads Contents/Resources/<CFBundleExecutable>.pck
    dst_pck = os.path.join(res_dir, f"{exe}.pck")
    _extract_godot_pck(pck_src, dst_pck)

    macos_dir = os.path.join(out_app_path, "Contents", "MacOS")
    override_path = os.path.join(macos_dir, "override.cfg")
    existing_override = ""
    if os.path.isfile(override_path):
        with open(override_path, "r", encoding="utf-8", errors="ignore") as f:
            existing_override = f.read().rstrip()

    override_sections = [existing_override] if existing_override else []
    godot3_msaa_disabled = False
    godotsteam_stub_injected = False

    if gi["major"] == 3:
        if "quality/filters/msaa" not in existing_override:
            override_sections.append("[rendering]\nquality/filters/msaa=0")
        godot3_msaa_disabled = True
    elif gi["major"] == 4 and _pck_needs_godotsteam_stub(dst_pck):
        for stub_dst in (
            os.path.join(out_app_path, "_machbox_steam_stub.gd"),
            os.path.join(macos_dir, "_machbox_steam_stub.gd"),
        ):
            with open(stub_dst, "w", encoding="utf-8") as f:
                f.write(GODOT_STEAM_OFFLINE_GD)
        if 'Steam="' not in existing_override:
            override_sections.append('[autoload]\nSteam="*res://_machbox_steam_stub.gd"')
        godotsteam_stub_injected = True

    written_override = None
    if override_sections:
        with open(override_path, "w", encoding="utf-8") as f:
            f.write("\n\n".join(override_sections) + "\n")
        written_override = override_path

    info["CFBundleName"] = game_name
    info["CFBundleDisplayName"] = game_name
    info["CFBundleIdentifier"] = _safe_bundle_id(game_name)
    _write_plist(info, info_p)

    return {
        "engine": f"godot{gi['major']}",
        "engine_version": gi["godot_version"],
        "out_app": out_app_path,
        "game_name": game_name,
        "pck_source": pck_src,
        "pck_output": dst_pck,
        "runner_template": runner_app,
        "override_cfg": written_override,
        "godot3_msaa_disabled": godot3_msaa_disabled,
        "godotsteam_stub_injected": godotsteam_stub_injected,
    }


def _find_rpgmaker_www(source_path):
    """Return (www_dir, variant) for RPG Maker MV or MZ, else raise RepackError."""
    # MV: <dir>/www/index.html + www/js/rpg_core.js
    mv_www = os.path.join(source_path, "www")
    if os.path.isfile(os.path.join(mv_www, "index.html")) and os.path.isfile(os.path.join(mv_www, "js", "rpg_core.js")):
        return mv_www, "rpgmaker_mv"
    # Direct www/ passed
    if os.path.isfile(os.path.join(source_path, "index.html")) and os.path.isfile(os.path.join(source_path, "js", "rpg_core.js")):
        return source_path, "rpgmaker_mv"
    # MZ: <dir>/index.html + js/rmmz_core.js
    if os.path.isfile(os.path.join(source_path, "index.html")) and os.path.isfile(os.path.join(source_path, "js", "rmmz_core.js")):
        return source_path, "rpgmaker_mz"
    # macOS .app NW.js layout: Contents/Resources/app.nw/
    app_nw = os.path.join(source_path, "Contents", "Resources", "app.nw")
    if os.path.isdir(app_nw):
        return _find_rpgmaker_www(app_nw)
    raise RepackError(f"No RPG Maker MV/MZ web payload (index.html + rpg_core.js/rmmz_core.js) found in {source_path}")


def _build_or_get_rpgmaker_host(runner_dir=None):
    """Compile tools/rpgmaker_host.m into an arm64 macOS binary (cached in ~/.maccontainer/runners/rpgmaker)."""
    for cand_dir in (
        os.path.abspath(runner_dir) if runner_dir else None,
        os.path.join(HERE, "runners"),
    ):
        if cand_dir:
            cand = os.path.join(cand_dir, "RpgMakerHost")
            if os.path.isfile(cand) and "arm64" in macho.macho_archs(cand):
                return cand

    cache_dir = os.path.join(DEFAULT_RUNNERS_ROOT, "rpgmaker")
    os.makedirs(cache_dir, exist_ok=True)
    host_src = os.path.join(HERE, "rpgmaker_host.m")
    host_bin = os.path.join(cache_dir, "RpgMakerHost")

    need_build = not os.path.isfile(host_bin)
    if not need_build and os.path.isfile(host_src):
        if os.path.getmtime(host_src) > os.path.getmtime(host_bin):
            need_build = True

    if need_build:
        if not os.path.isfile(host_src):
            raise RepackError(f"Missing RPG Maker host source: {host_src}")
        if not shutil.which("xcrun"):
            raise RepackError(
                "Missing prebuilt arm64 RpgMakerHost binary in tools/runners/RpgMakerHost "
                "(Xcode is required to compile rpgmaker_host.m)."
            )
        cmd = [
            "xcrun", "-sdk", "macosx", "clang",
            "-arch", "arm64", "-target", "arm64-apple-macos11.0",
            "-fobjc-arc", "-O2",
            "-framework", "Cocoa", "-framework", "WebKit",
            host_src, "-o", host_bin,
        ]
        r = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0:
            raise RepackError(f"Failed to compile rpgmaker_host.m:\n{r.stderr[-1500:]}")
    return host_bin


def repack_rpgmaker(source_path, out_app_path, *, game_name=None, runner_dir=None):
    """Repack an RPG Maker MV/MZ game into a native arm64 WKWebView macOS .app."""
    source_path = os.path.abspath(source_path)
    out_app_path = os.path.abspath(out_app_path)
    www_src, variant = _find_rpgmaker_www(source_path)
    host_bin = _build_or_get_rpgmaker_host(runner_dir=runner_dir)

    if not game_name:
        base = os.path.basename(source_path.rstrip(os.sep))
        if base.lower().endswith(".app"):
            base = base[:-4]
        game_name = _safe_bundle_name(base)

    shutil.rmtree(out_app_path, ignore_errors=True)
    macos_dir = os.path.join(out_app_path, "Contents", "MacOS")
    res_www = os.path.join(out_app_path, "Contents", "Resources", "www")
    os.makedirs(macos_dir, exist_ok=True)

    dst_exe = os.path.join(macos_dir, "RpgMakerHost")
    shutil.copy2(host_bin, dst_exe)
    os.chmod(dst_exe, 0o755)

    # Copy web payload, skipping NW.js / Chromium x86 binaries
    skip_exts = (".exe", ".dll", ".pak", ".bin", ".so", ".dylib")
    skip_dirs = {"locales", "swiftshader", "_CodeSignature", "nwjs"}

    def _ignore(cur, names):
        out = []
        for n in names:
            nl = n.lower()
            if n in skip_dirs or nl.startswith("._"):
                out.append(n)
            elif os.path.isfile(os.path.join(cur, n)) and nl.endswith(skip_exts):
                out.append(n)
        return out

    shutil.copytree(www_src, res_www, ignore=_ignore)

    info = {
        "CFBundleExecutable": "RpgMakerHost",
        "CFBundleName": game_name,
        "CFBundleDisplayName": game_name,
        "CFBundleIdentifier": _safe_bundle_id(game_name),
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
    }
    _write_plist(info, os.path.join(out_app_path, "Contents", "Info.plist"))

    return {
        "engine": variant,
        "out_app": out_app_path,
        "game_name": game_name,
        "www_source": www_src,
        "www_output": res_www,
    }


def repack_renpy(source_path, out_app_path, *, game_name=None, runner_dir=None):
    """Repack a Ren'Py visual novel into a clean arm64 Ren'Py macOS .app."""
    source_path = os.path.abspath(source_path)
    out_app_path = os.path.abspath(out_app_path)
    game_dir = os.path.join(source_path, "game")
    renpy_dir = os.path.join(source_path, "renpy")
    if not (os.path.isdir(game_dir) and os.path.isdir(renpy_dir)):
        raise RepackError(f"Ren'Py repack requires game/ and renpy/ directories in {source_path}")

    cands = []
    if runner_dir:
        rd = os.path.abspath(runner_dir)
        cands.extend([rd, os.path.join(rd, "RenPy.app")])
    cands.append(os.path.join(DEFAULT_RUNNERS_ROOT, "renpy", "RenPy.app"))
    runner_app = None
    for c in cands:
        if os.path.isdir(c) and os.path.isfile(os.path.join(c, "Contents", "Info.plist")):
            runner_app = c
            break
    if not runner_app:
        raise RepackError(
            "No arm64 Ren'Py runner template found. Place RenPy.app in ~/.maccontainer/runners/renpy/RenPy.app "
            "or pass --runner-dir."
        )

    if not game_name:
        game_name = _safe_bundle_name(os.path.basename(source_path.rstrip(os.sep)))

    shutil.rmtree(out_app_path, ignore_errors=True)
    shutil.copytree(runner_app, out_app_path, symlinks=(sys.platform != "win32"))
    if sys.platform == "win32":
        _repair_framework_symlinks_in_app(out_app_path)
    autorun = os.path.join(out_app_path, "Contents", "Resources", "autorun")
    os.makedirs(autorun, exist_ok=True)
    shutil.rmtree(os.path.join(autorun, "game"), ignore_errors=True)
    shutil.copytree(game_dir, os.path.join(autorun, "game"))

    info_p = os.path.join(out_app_path, "Contents", "Info.plist")
    info = _read_plist(info_p)
    info["CFBundleName"] = game_name
    info["CFBundleDisplayName"] = game_name
    info["CFBundleIdentifier"] = _safe_bundle_id(game_name)
    _write_plist(info, info_p)

    return {
        "engine": "renpy",
        "out_app": out_app_path,
        "game_name": game_name,
        "runner_template": runner_app,
    }


def _is_valid_arm64_fna_app(app_path):
    if not app_path or not os.path.isdir(app_path):
        return False
    info_p = os.path.join(app_path, "Contents", "Info.plist")
    if not os.path.isfile(info_p):
        return False
    info = _read_plist(info_p)
    exe = info.get("CFBundleExecutable", "FNAHost")
    exe_p = os.path.join(app_path, "Contents", "MacOS", exe)
    fw_dir = os.path.join(app_path, "Contents", "Frameworks")
    has_mono = any(
        os.path.isfile(os.path.join(fw_dir, rt))
        for rt in ("libcoreclr.dylib", "libmonosgen-2.0.dylib")
    )
    return os.path.isfile(exe_p) and "arm64" in macho.macho_archs(exe_p) and has_mono


def resolve_fna_runner(runner_dir=None, allow_download=True):
    """Locate or build an arm64 zero-JIT FNAHost.app runner template."""
    candidates = []
    if runner_dir:
        rd = os.path.abspath(runner_dir)
        candidates.extend([rd, os.path.join(rd, "FNAHost.app"), os.path.join(rd, "fna", "FNAHost.app")])
    cache_app = os.path.join(DEFAULT_RUNNERS_ROOT, "fna", "FNAHost.app")
    candidates.append(cache_app)

    for c in candidates:
        if _is_valid_arm64_fna_app(c):
            return c

    if allow_download:
        import build_fna_runner as bfr  # noqa: E402
        return bfr.build_fna_runner(out_app=cache_app, runner_dir=runner_dir)

    raise RepackError(
        "No arm64 FNAHost.app runner template found. Run python3 tools/build_fna_runner.py "
        "or place FNAHost.app in ~/.maccontainer/runners/fna/FNAHost.app or pass --runner-dir."
    )


_FNA_FRAMEWORK_DLLS = frozenset({
    "fna.dll", "monogame.framework.dll", "fna3d.dll",
    "steamworks.net.dll", "facepunch.steamworks.win64.dll", "facepunch.steamworks.posix.dll",
    "facepunch.steamworks.dll", "csteamworks.dll",
    "newtonsoft.json.dll", "nvorbis.dll", "mono.cecil.dll", "0harmony.dll",
    "mscorlib.dll", "netstandard.dll", "system.private.corelib.dll",
})


def _find_fna_entry(source_path):
    """Return (game_root, entry_rel_path, meta) for an FNA / MonoGame / pure .NET IL title."""
    game_root = source_path
    if os.path.isdir(source_path) and source_path.lower().endswith(".app"):
        res_dir = os.path.join(source_path, "Contents", "Resources")
        macos_dir = os.path.join(source_path, "Contents", "MacOS")
        if any(f.lower().endswith((".dll", ".exe", ".runtimeconfig.json")) for f in os.listdir(res_dir) if os.path.isfile(os.path.join(res_dir, f))):
            game_root = res_dir
        elif os.path.isdir(os.path.join(res_dir, "game")):
            game_root = os.path.join(res_dir, "game")
        elif os.path.isdir(macos_dir):
            game_root = macos_dir

    if os.path.isfile(source_path):
        game_root = os.path.dirname(source_path)
        files = [os.path.basename(source_path)]
    elif os.path.isdir(game_root):
        files = sorted(
            f for f in os.listdir(game_root)
            if not f.startswith("._") and os.path.isfile(os.path.join(game_root, f))
        )
    else:
        raise RepackError(f"FNA/MonoGame source path does not exist: {source_path}")

    low_map = {f.lower(): f for f in files}
    helper_tokens = ("crashhandler", "unins", "redist", "dowser", "mod-uploader", "updater")

    # 1. Check *.runtimeconfig.json -> matching managed <stem>.dll (.NET 6/8 titles e.g. Stardew Valley)
    entry_rel = None
    for f in files:
        if f.lower().endswith(".runtimeconfig.json"):
            stem = f[:-len(".runtimeconfig.json")]
            cand = low_map.get(f"{stem}.dll".lower())
            if cand:
                pe = ei.inspect_pe_binary(os.path.join(game_root, cand))
                if not pe["is_pe"] or (pe["is_dotnet"] and pe["is_il_only"]):
                    entry_rel = cand
                    break

    # 2. Check primary non-helper .NET IL_ONLY=1 .exe (.NET Framework / MonoGame / FNA titles)
    if not entry_rel:
        for f in files:
            low = f.lower()
            if not low.endswith(".exe") or any(h in low for h in helper_tokens):
                continue
            pe = ei.inspect_pe_binary(os.path.join(game_root, f))
            if pe["is_pe"] and pe["is_dotnet"] and pe["is_il_only"]:
                entry_rel = f
                break

    # 3. Single custom .dll fallback if caller passed or dropped a managed .dll directly
    if not entry_rel:
        if os.path.isfile(source_path) and source_path.lower().endswith(".dll"):
            entry_rel = os.path.basename(source_path)
        else:
            cands = [
                f for f in files
                if f.lower().endswith(".dll")
                and f.lower() not in _FNA_FRAMEWORK_DLLS
                and not f.lower().startswith("system.")
                and not f.lower().startswith("microsoft.")
            ]
            if len(cands) == 1:
                entry_rel = cands[0]

    if not entry_rel:
        raise RepackError(f"No managed .NET IL entry assembly (.exe/.dll) found in {game_root}")

    all_low = set()
    for _r, _d, fs in os.walk(game_root):
        for fn in fs:
            all_low.add(fn.lower())
    if "fna.dll" in all_low or "fna3d.dll" in all_low:
        eng_variant = "fna"
    elif "monogame.framework.dll" in all_low:
        eng_variant = "monogame"
    else:
        eng_variant = "dotnet_il"

    meta = {
        "engine_variant": eng_variant,
        "has_steamworks": any(
            tok in fn for fn in all_low for tok in ("steam_api", "steamworks", "csteamworks")
        ),
        "has_fmod": any("fmod" in fn for fn in all_low),
        "has_openal": any("openal" in fn or "soft_oal" in fn for fn in all_low),
    }
    return game_root, entry_rel, meta


def repack_fna(source_path, out_app_path, *, game_name=None, runner_dir=None, allow_download=True):
    """Repack an FNA / MonoGame / pure .NET IL game into an arm64 zero-JIT FNAHost.app."""
    source_path = os.path.abspath(source_path)
    out_app_path = os.path.abspath(out_app_path)

    if os.path.isdir(source_path):
        insp = ei.inspect_installed_game(source_path)
        if insp["blocking_plugins"] or insp["engine"] == "dotnet_mixed" or insp["engine"] not in ("fna_monogame", "dotnet_il"):
            raise RepackError(f"FNA/.NET IL repack rejected by safety gate: {insp['reason_en']}")

    game_root, entry_rel, meta = _find_fna_entry(source_path)
    runner_app = resolve_fna_runner(runner_dir=runner_dir, allow_download=allow_download)

    if not game_name:
        base = os.path.basename(source_path.rstrip(os.sep))
        for ext in (".app", ".exe", ".dll"):
            if base.lower().endswith(ext):
                base = base[:-len(ext)]
                break
        game_name = _safe_bundle_name(base)

    shutil.rmtree(out_app_path, ignore_errors=True)
    os.makedirs(os.path.dirname(out_app_path), exist_ok=True)
    shutil.copytree(
        runner_app,
        out_app_path,
        symlinks=(sys.platform != "win32"),
        ignore=lambda d, names: [
            n for n in names if n == "_CodeSignature" or n.startswith("._")
        ],
    )
    if sys.platform == "win32":
        _repair_framework_symlinks_in_app(out_app_path)

    res_dir = os.path.join(out_app_path, "Contents", "Resources")
    dst_game = os.path.join(res_dir, "game")
    shutil.rmtree(dst_game, ignore_errors=True)

    skip_dirs = {
        "_CodeSignature", "__pycache__", ".git",
        "x64", "x86", "lib64", "lib",
        "win-x64", "win-x86", "win-arm64",
        "linux-x64", "linux-arm64", "osx-x64", "osx",
    }

    host_fw_prefixes = ("libsdl2", "libfna3d", "libfaudio", "libsteam_api", "libopenal")

    def _should_skip_native(full_path):
        low = full_path.lower()
        bn = os.path.basename(low)
        if low.endswith((".so", ".pdb", ".xml")) or ".so." in bn:
            return True
        if low.endswith(".dylib"):
            if any(bn.startswith(p) for p in host_fw_prefixes):
                return True
            return "arm64" not in macho.macho_archs(full_path)
        if low.endswith((".exe", ".dll")):
            pe = ei.inspect_pe_binary(full_path)
            if pe["is_pe"] and not pe["is_dotnet"]:
                return True
        return False

    stripped_native = []

    def _ignore_game(cur, names):
        out = []
        for n in names:
            nl = n.lower()
            full = os.path.join(cur, n)
            if n.startswith("._"):
                out.append(n)
                continue
            if os.path.isdir(full) and nl in skip_dirs:
                out.append(n)
                stripped_native.append(os.path.relpath(full, game_root).replace(os.sep, "/"))
            elif os.path.isfile(full) and _should_skip_native(full):
                out.append(n)
                stripped_native.append(os.path.relpath(full, game_root).replace(os.sep, "/"))
        return out

    shutil.copytree(game_root, dst_game, ignore=_ignore_game, symlinks=False)

    manifest = {
        "schema_version": 1,
        "engine": meta["engine_variant"],
        "entry_assembly": entry_rel,
        "has_steamworks": bool(meta["has_steamworks"]),
        "env": {
            "FNA3D_FORCE_DRIVER": "OpenGL",
            "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT": "1",
        },
        "dllmap": {
            "SDL2": "libSDL2-2.0.0.dylib",
            "SDL2.dll": "libSDL2-2.0.0.dylib",
            "FNA3D": "libFNA3D.0.dylib",
            "FNA3D.dll": "libFNA3D.0.dylib",
            "FAudio": "libFAudio.0.dylib",
            "FAudio.dll": "libFAudio.0.dylib",
            "steam_api": "libsteam_api.dylib",
            "steam_api.dll": "libsteam_api.dylib",
            "steam_api64": "libsteam_api.dylib",
            "steam_api64.dll": "libsteam_api.dylib",
            "CSteamworks": "libsteam_api.dylib",
            "CSteamworks.dll": "libsteam_api.dylib",
            "openal32": "libopenal.1.dylib",
            "openal32.dll": "libopenal.1.dylib",
            "soft_oal": "libopenal.1.dylib",
            "soft_oal.dll": "libopenal.1.dylib",
            "OpenAL": "libopenal.1.dylib",
        },
    }
    manifest_p = os.path.join(res_dir, "fna_manifest.json")
    with open(manifest_p, "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=2, ensure_ascii=False)

    info_p = os.path.join(out_app_path, "Contents", "Info.plist")
    info = _read_plist(info_p)
    info["CFBundleName"] = game_name
    info["CFBundleDisplayName"] = game_name
    info["CFBundleIdentifier"] = _safe_bundle_id(game_name)
    _write_plist(info, info_p)

    return {
        "engine": meta["engine_variant"],
        "out_app": out_app_path,
        "game_name": game_name,
        "entry_assembly": entry_rel,
        "runner_template": runner_app,
        "manifest_path": manifest_p,
        "stripped_native": stripped_native,
        "has_steamworks": bool(meta["has_steamworks"]),
    }


def repack_game(source_path, out_app_path, *, engine="auto", game_name=None, runner_dir=None, allow_download=True):
    """Unified L1/L2 zero-JIT repacker entry point."""
    source_path = os.path.abspath(source_path)
    chosen = (engine or "auto").lower().strip()
    if chosen == "auto":
        insp = ei.inspect_installed_game(source_path)
        if insp.get("repack_supported") and insp.get("repack_engine"):
            chosen = insp["repack_engine"]
        elif insp.get("engine", "").endswith("_custom") and "godot" in insp.get("engine", "") and not insp.get("blocking_plugins"):
            chosen = "godot"
        else:
            raise RepackError(
                f"Source is not eligible for L1/L2 zero-JIT repack (tier={insp['tier']}, "
                f"engine={insp['engine']}): {insp['reason_en']}"
            )

    if chosen == "love2d":
        return repack_love2d(source_path, out_app_path, game_name=game_name, runner_dir=runner_dir, allow_download=allow_download)
    if chosen == "godot":
        return repack_godot(source_path, out_app_path, game_name=game_name, runner_dir=runner_dir, allow_download=allow_download)
    if chosen == "rpgmaker":
        return repack_rpgmaker(source_path, out_app_path, game_name=game_name, runner_dir=runner_dir)
    if chosen == "renpy":
        return repack_renpy(source_path, out_app_path, game_name=game_name, runner_dir=runner_dir)
    if chosen == "fna":
        return repack_fna(source_path, out_app_path, game_name=game_name, runner_dir=runner_dir, allow_download=allow_download)
    raise RepackError(f"Unsupported repack engine: {chosen}")


def main():
    ap = argparse.ArgumentParser(description="MachBox L1/L2 zero-JIT engine repacker")
    ap.add_argument("source", help="Game folder, fused .exe, .love, .pck, or .app")
    ap.add_argument("out_app", help="Output arm64 macOS .app path")
    ap.add_argument("--engine", default="auto", choices=["auto", "love2d", "godot", "rpgmaker", "renpy", "fna"])
    ap.add_argument("--name", default=None, help="Override display name")
    ap.add_argument("--runner-dir", default=None, help="Custom directory containing arm64 engine runner templates")
    ap.add_argument("--no-download", action="store_true", help="Disable automatic runner download")
    args = ap.parse_args()
    res = repack_game(
        args.source,
        args.out_app,
        engine=args.engine,
        game_name=args.name,
        runner_dir=args.runner_dir,
        allow_download=not args.no_download,
    )
    print(json.dumps(res, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Cross-platform (Windows & macOS) macOS ARM64 game fetcher for Steam & Epic.

Allows Windows (and Mac) users to check whether an owned Steam AppID or Epic game
offers a native macOS Apple Silicon (arm64 / Universal) depot/build, download the
macOS .app payload via legitimate user-authenticated open-source tools
(DepotDownloader, SteamCMD, or Legendary), and verify arm64 Mach-O slices before
handing off to the Zero-Xcode pack_game pipeline.
"""
import html
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import store_discovery  # noqa: E402


TOOL_INFO = {
    "depotdownloader": {
        "names": ["DepotDownloader", "DepotDownloader.exe"],
        "install_url": "https://github.com/SteamRE/DepotDownloader/releases",
        "store": "steam",
    },
    "steamcmd": {
        "names": ["steamcmd", "steamcmd.exe", "steamcmd.sh"],
        "install_url": "https://developer.valvesoftware.com/wiki/SteamCMD",
        "store": "steam",
    },
    "legendary": {
        "names": ["legendary", "legendary.exe"],
        "install_url": "https://github.com/derrod/legendary/releases",
        "store": "epic",
    },
}


def _candidate_tool_dirs():
    dirs = []
    home = os.path.expanduser("~")
    dirs.append(os.path.join(home, ".maccontainer", "tools"))
    sys_name = platform.system()
    if sys_name == "Windows":
        local_app = os.environ.get("LOCALAPPDATA", "")
        prog_files = os.environ.get("ProgramFiles", r"C:\Program Files")
        prog_x86 = os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")
        for base in [local_app, prog_files, prog_x86, r"C:\Tools", r"C:\steamcmd"]:
            if base:
                dirs.append(base)
                dirs.append(os.path.join(base, "DepotDownloader"))
                dirs.append(os.path.join(base, "SteamCMD"))
                dirs.append(os.path.join(base, "Legendary"))
    elif sys_name == "Darwin":
        dirs.extend(["/opt/homebrew/bin", "/usr/local/bin", os.path.join(home, "bin")])
    else:
        dirs.extend(["/usr/local/bin", os.path.join(home, ".local", "bin")])
    return dirs


def detect_fetch_tools(extra_dirs=None):
    """Discover installed DepotDownloader, SteamCMD, and Legendary CLIs."""
    search_dirs = list(extra_dirs or []) + _candidate_tool_dirs()
    out = {}
    for key, spec in TOOL_INFO.items():
        found = None
        for nm in spec["names"]:
            hit = shutil.which(nm)
            if hit:
                found = hit
                break
            for d in search_dirs:
                cand = os.path.join(d, nm)
                if os.path.isfile(cand):
                    found = cand
                    break
            if found:
                break
        out[key] = {
            "available": bool(found),
            "path": found or "",
            "install_url": spec["install_url"],
            "store": spec["store"],
        }
    return out


def _strip_steam_req_html(raw_html):
    """Strip Steam requirement HTML into clean newline-separated lines."""
    if not raw_html or not isinstance(raw_html, str):
        return ""
    txt = re.sub(r"(?i)<br\s*/?>|</li>|</p>", "\n", raw_html)
    txt = re.sub(r"<[^>]+>", " ", txt)
    txt = html.unescape(txt)
    lines = [re.sub(r"\s+", " ", ln).strip() for ln in txt.splitlines()]
    return "\n".join(ln for ln in lines if ln)


def _extract_req_field(clean_text, keys):
    for ln in clean_text.splitlines():
        for k in keys:
            m = re.match(rf"^(?:{k})\s*[:：]\s*(.+)$", ln, flags=re.IGNORECASE)
            if m:
                return m.group(1).strip()
    return ""


def _parse_ram_gb(text):
    if not text:
        return 0
    best = 0
    for m in re.finditer(r"(\d+)\s*(GB|MB)\s*(?:RAM|Memory|内存)?", text, flags=re.IGNORECASE):
        val = int(m.group(1))
        unit = m.group(2).upper()
        gb = max(1, (val + 512) // 1024) if unit == "MB" else val
        if gb > best:
            best = gb
    return best


def _score_gpu_requirement(gpu_text, full_text, ram_gb):
    blob = f"{gpu_text}\n{full_text}".lower()
    # Explicit GPU hierarchy from highest demand -> lightest
    if re.search(
        r"\brtx\s*(?:30[789]0|40[789]0|50[789]0)(?:\s*ti|\s*super)?\b"
        r"|\brx\s*(?:6800|69\d0|7800|7900)\b"
        r"|\bapple\s*m[345]\s*(?:max|ultra)\b"
        r"|\bm[345]\s*(?:max|ultra)\b",
        blob,
    ):
        return "ultra", 95
    if re.search(
        r"\brtx\s*(?:20[78]0|3060|4060)(?:\s*ti|\s*super)?\b"
        r"|\brx\s*(?:67\d0|7600|7700)\b"
        r"|\bapple\s*(?:m2\s*max|m[345]\s*pro|m1\s*max)\b"
        r"|\b(?:m2\s*max|m[345]\s*pro|m1\s*max)\b",
        blob,
    ):
        return "heavy", 78
    if re.search(
        r"\bgtx\s*(?:10[78]0|1660)(?:\s*ti|\s*super)?\b"
        r"|\brtx\s*(?:2060|3050|4050)(?:\s*ti|\s*super)?\b"
        r"|\brx\s*(?:5600|5700|6600|6650)(?:\s*xt)?\b"
        r"|\bintel\s*arc\s*a[57]\d0\b"
        r"|\bapple\s*(?:m1\s*pro|m2\s*pro|m[345])\b"
        r"|\b(?:m1\s*pro|m2\s*pro)\b",
        blob,
    ):
        return "medium", 58
    if re.search(
        r"\bgtx\s*(?:9[78]0|1050|1060|1650)(?:\s*ti|\s*super)?\b"
        r"|\brx\s*(?:4[78]0|5[789]0|5500|6500)(?:\s*xt)?\b"
        r"|\br9\s*(?:280|290|380|390)\b"
        r"|\bapple\s*m[12]\b"
        r"|\b(?:m1|m2)\s*(?:gpu|chip|processor|or better)?\b",
        blob,
    ):
        return "medium_light", 35
    if re.search(
        r"\bintel\s*(?:hd|uhd|iris)\b"
        r"|\bgtx\s*(?:4\d0|5\d0|6\d0|7\d0|9[56]0)(?:\s*ti)?\b"
        r"|\bgt\s*\d{3,4}\b"
        r"|\bradeon\s*hd\b"
        r"|\brx\s*(?:460|5[456]0)\b"
        r"|\bintegrated\b",
        blob,
    ):
        return "light", 15

    # VRAM heuristic on GPU text
    vram_gb = _parse_ram_gb(gpu_text)
    if vram_gb >= 12:
        return "ultra", 95
    if vram_gb >= 8:
        return "heavy", 78
    if vram_gb >= 6:
        return "medium", 58
    if vram_gb >= 4:
        return "medium_light", 35
    if vram_gb in (1, 2):
        return "light", 15

    # RAM fallback if GPU string didn't match known cards
    if ram_gb >= 32:
        return "heavy", 78
    if ram_gb >= 16:
        return "medium", 58
    if ram_gb >= 8:
        return "medium_light", 35
    if ram_gb >= 1:
        return "light", 15
    return "unknown", 0


def parse_steam_requirements_profile(data):
    """Extract a coarse hardware demand profile from Steam mac_requirements / pc_requirements."""
    if not isinstance(data, dict):
        return {
            "demand_tier": "unknown",
            "demand_score": 0,
            "recommended_gpu": "",
            "recommended_ram_gb": 0,
            "source": "none",
        }

    candidates = [
        ("mac_recommended", (data.get("mac_requirements") or {}).get("recommended")),
        ("pc_recommended", (data.get("pc_requirements") or {}).get("recommended")),
        ("mac_minimum", (data.get("mac_requirements") or {}).get("minimum")),
        ("pc_minimum", (data.get("pc_requirements") or {}).get("minimum")),
    ]
    chosen_src = "none"
    clean_text = ""
    for src_name, raw in candidates:
        stripped = _strip_steam_req_html(raw)
        if stripped:
            chosen_src = src_name
            clean_text = stripped
            break

    if not clean_text:
        return {
            "demand_tier": "unknown",
            "demand_score": 0,
            "recommended_gpu": "",
            "recommended_ram_gb": 0,
            "source": "none",
        }

    gpu_line = _extract_req_field(clean_text, ["Graphics", "Video Card", "GPU", "显卡", "图形"])
    ram_line = _extract_req_field(clean_text, ["Memory", "RAM", "内存"])
    ram_gb = _parse_ram_gb(ram_line)
    tier, score = _score_gpu_requirement(gpu_line, clean_text, ram_gb)

    return {
        "demand_tier": tier,
        "demand_score": int(score),
        "recommended_gpu": gpu_line[:140],
        "recommended_ram_gb": int(ram_gb),
        "source": chosen_src,
    }


def parse_steam_appdetails_json(app_id, payload):
    """Parse Steam store appdetails JSON for macOS platform support, artwork, and specs profile."""
    aid = str(app_id).strip()
    if isinstance(payload, (bytes, bytearray)):
        payload = json.loads(payload.decode("utf-8", errors="replace"))
    elif isinstance(payload, str):
        payload = json.loads(payload)
    if not isinstance(payload, dict) or aid not in payload:
        return {"ok": False, "store": "steam", "app_id": aid, "mac_supported": False, "error": "AppID not found"}
    entry = payload[aid]
    if not isinstance(entry, dict) or not entry.get("success"):
        return {"ok": False, "store": "steam", "app_id": aid, "mac_supported": False, "error": "Steam returned success=false"}
    data = entry.get("data") or {}
    plats = data.get("platforms") or {}
    mac_ok = bool(plats.get("mac"))
    return {
        "ok": True,
        "store": "steam",
        "app_id": aid,
        "name": data.get("name") or f"App {aid}",
        "mac_supported": mac_ok,
        "platforms": {
            "windows": bool(plats.get("windows")),
            "mac": mac_ok,
            "linux": bool(plats.get("linux")),
        },
        "header_image": data.get("header_image") or "",
        "short_description": data.get("short_description") or "",
        "hardware_profile": parse_steam_requirements_profile(data),
    }


def check_steam_macos_support(app_id, timeout=10):
    """Query Steam public store appdetails endpoint for macOS availability."""
    aid = str(app_id).strip()
    if not re.fullmatch(r"\d+", aid):
        return {"ok": False, "store": "steam", "app_id": aid, "mac_supported": False, "error": "Invalid numeric Steam AppID"}
    url = f"https://store.steampowered.com/api/appdetails?appids={aid}&l=english"
    req = urllib.request.Request(url, headers={"User-Agent": "MachBox-Desktop/1.0"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
        return parse_steam_appdetails_json(aid, raw)
    except (urllib.error.URLError, TimeoutError, ValueError) as exc:
        return {"ok": False, "store": "steam", "app_id": aid, "mac_supported": False, "error": str(exc)}


def parse_legendary_info_json(payload, app_name=""):
    """Parse `legendary info <app> --json` output for macOS platform availability."""
    if isinstance(payload, (bytes, bytearray)):
        payload = json.loads(payload.decode("utf-8", errors="replace"))
    elif isinstance(payload, str):
        payload = json.loads(payload)
    if not isinstance(payload, dict):
        return {"ok": False, "store": "epic", "app_id": app_name, "mac_supported": False, "error": "Invalid JSON"}

    game = payload.get("game") or {}
    asset_infos = game.get("asset_infos") or payload.get("asset_infos") or {}
    if isinstance(asset_infos, dict):
        plats = list(asset_infos.keys())
    else:
        plats = []
    mac_ok = any(str(p).lower() == "mac" for p in plats)
    meta = game.get("metadata") or payload.get("metadata") or {}
    title = game.get("title") or meta.get("title") or app_name or "Epic Game"
    aid = game.get("app_name") or app_name
    return {
        "ok": True,
        "store": "epic",
        "app_id": str(aid),
        "name": str(title),
        "mac_supported": mac_ok,
        "platforms": {"mac": mac_ok, "available": plats},
    }


def check_epic_macos_support(app_name, legendary_path=None, timeout=15):
    """Query Epic macOS build availability via installed Legendary CLI."""
    name = str(app_name).strip()
    if not name or not re.fullmatch(r"[A-Za-z0-9._:-]+", name):
        return {"ok": False, "store": "epic", "app_id": name, "mac_supported": False, "error": "Invalid Epic app name"}
    exe = legendary_path or detect_fetch_tools()["legendary"]["path"]
    if not exe:
        return {
            "ok": False,
            "store": "epic",
            "app_id": name,
            "mac_supported": False,
            "error": "Legendary CLI not installed",
            "install_url": TOOL_INFO["legendary"]["install_url"],
        }
    try:
        r = subprocess.run([exe, "info", name, "--json"], capture_output=True, text=True, timeout=timeout)
        if r.returncode != 0:
            err = (r.stderr or r.stdout or f"exit {r.returncode}").strip()
            return {"ok": False, "store": "epic", "app_id": name, "mac_supported": False, "error": err}
        return parse_legendary_info_json(r.stdout, app_name=name)
    except (OSError, subprocess.TimeoutExpired, ValueError) as exc:
        return {"ok": False, "store": "epic", "app_id": name, "mac_supported": False, "error": str(exc)}


def build_steam_fetch_command(tool, app_id, dest_dir, username, os_arch="arm64", exe_path=None):
    """Construct safe argv list to download macOS depot using user credentials."""
    aid = str(app_id).strip()
    if not re.fullmatch(r"\d+", aid):
        raise ValueError(f"Invalid Steam AppID: {app_id!r}")
    dest = os.path.abspath(dest_dir)
    user = str(username or "").strip()
    t = str(tool).lower()
    if t == "depotdownloader":
        cmd = [exe_path or "DepotDownloader", "-app", aid, "-os", "macos", "-osarch", os_arch, "-dir", dest]
        if user:
            cmd.extend(["-username", user])
        cmd.append("-remember-password")
        return cmd
    if t == "steamcmd":
        cmd = [
            exe_path or "steamcmd",
            "+@sSteamCmdForcePlatformType", "macos",
            "+force_install_dir", dest,
        ]
        if user:
            cmd.extend(["+login", user])
        else:
            cmd.extend(["+login", "anonymous"])
        cmd.extend(["+app_update", aid, "validate", "+quit"])
        return cmd
    raise ValueError(f"Unsupported Steam fetch tool: {tool}")


def build_epic_fetch_command(app_name, dest_dir, exe_path=None):
    """Construct safe argv list to download macOS Epic build via Legendary."""
    name = str(app_name).strip()
    if not name or not re.fullmatch(r"[A-Za-z0-9._:-]+", name):
        raise ValueError(f"Invalid Epic app name: {app_name!r}")
    dest = os.path.abspath(dest_dir)
    return [exe_path or "legendary", "install", "--platform", "Mac", "--base-path", dest, "-y", name]


def verify_fetched_macos_app(dest_dir, game_name=""):
    """Inspect downloaded directory for a valid Apple Silicon arm64 .app bundle."""
    apps = store_discovery.find_app_bundles(dest_dir, max_depth=4)
    primary = store_discovery.select_primary_app(apps, game_name=game_name)
    if not primary:
        return {
            "ok": False,
            "compatibility": "no_app",
            "archs": [],
            "app_path": "",
            "exe_path": "",
            "error": "No macOS .app bundle found in downloaded directory",
        }
    exe_name, bid, ver, archs, raw_compat = store_discovery._inspect_app_bundle(primary)
    ok = ("arm64" in archs)
    if raw_compat == "native":
        compat = "arm64_native"
    elif raw_compat == "universal":
        compat = "universal"
    elif raw_compat == "intel_only":
        compat = "x86_64_only"
    else:
        compat = raw_compat or "no_app"
    exe_p = os.path.join(primary, "Contents", "MacOS", exe_name) if exe_name else ""
    res = {
        "ok": ok,
        "compatibility": compat,
        "archs": archs,
        "app_path": primary,
        "exe_path": exe_p,
        "bundle_id": bid,
        "version": ver,
        "name": os.path.splitext(os.path.basename(primary))[0],
    }
    if not ok:
        res["error"] = (
            f"Downloaded .app lacks Apple Silicon arm64 slice (archs={res['archs']}, compatibility={compat}). "
            "x86_64-only titles require Stage 2 translation."
        )
    return res


def fetch_and_verify_macos_app(
    store,
    app_id,
    dest_dir,
    username="",
    tool=None,
    os_arch="arm64",
    log_fn=None,
    timeout=3600,
):
    """Download macOS app payload via authenticated CLI and validate arm64 Mach-O."""
    tools = detect_fetch_tools()
    s = str(store).lower().strip()
    os.makedirs(dest_dir, exist_ok=True)

    if s == "steam":
        chosen = tool
        if not chosen:
            chosen = "depotdownloader" if tools["depotdownloader"]["available"] else (
                "steamcmd" if tools["steamcmd"]["available"] else "depotdownloader"
            )
        tinfo = tools.get(chosen) or {}
        if not tinfo.get("available"):
            raise RuntimeError(
                f"{chosen} not found on PATH. Install from {tinfo.get('install_url', TOOL_INFO['depotdownloader']['install_url'])}"
            )
        cmd = build_steam_fetch_command(chosen, app_id, dest_dir, username, os_arch=os_arch, exe_path=tinfo["path"])
    elif s == "epic":
        tinfo = tools["legendary"]
        if not tinfo.get("available"):
            raise RuntimeError(
                f"legendary CLI not found on PATH. Install from {tinfo['install_url']}"
            )
        cmd = build_epic_fetch_command(app_id, dest_dir, exe_path=tinfo["path"])
    else:
        raise ValueError(f"Unsupported store: {store}")

    if log_fn:
        log_fn(f"Running: {' '.join(cmd)}")

    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    tail = []
    assert proc.stdout is not None
    try:
        for line in proc.stdout:
            ln = line.rstrip("\r\n")
            tail.append(ln)
            if len(tail) > 40:
                tail.pop(0)
            if log_fn and ln:
                log_fn(ln)
        rc = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        proc.kill()
        raise RuntimeError("Download timed out")

    if rc != 0:
        raise RuntimeError(f"Fetch tool exited with code {rc}: " + " | ".join(tail[-5:]))

    verified = verify_fetched_macos_app(dest_dir)
    if not verified["ok"]:
        raise RuntimeError(verified.get("error") or "arm64 verification failed")
    return verified

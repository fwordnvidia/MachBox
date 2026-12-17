#!/usr/bin/env python3
"""Dual-channel (stable / beta) release checker and downloader for MachBox."""
import json
import os
import platform
import re
import time
import urllib.error
import urllib.request

APP_NAME = "MachBox"
GITHUB_REPO = "fwordnvidia/MachBox"
DEFAULT_CHANNEL = "stable"
VALID_CHANNELS = ("stable", "beta")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))

_PRERELEASE_RE = re.compile(r"-(?:alpha|beta|rc|preview)", re.IGNORECASE)
_VERSION_RE = re.compile(r"^\s*v?(\d+(?:\.\d+)*)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?\s*$")


def _default_config_path():
    return os.path.join(os.path.expanduser("~"), ".machbox", "update_config.json")


def _default_download_dir():
    return os.path.join(os.path.expanduser("~"), "Downloads", "MachBox-Updates")


def get_current_version(version_file=None):
    """Read the active MachBox version string from VERSION (fallback 0.4.0)."""
    cands = []
    if version_file:
        cands.append(version_file)
    cands.extend([
        os.path.join(ROOT, "VERSION"),
        os.path.join(HERE, "VERSION"),
    ])
    for path in cands:
        if path and os.path.isfile(path):
            try:
                with open(path, "r", encoding="utf-8") as f:
                    val = f.read().strip()
                if val:
                    return val.lstrip("vV")
            except OSError:
                pass
    return "0.4.0"


def parse_version(raw):
    """Parse v?MAJOR.MINOR.PATCH(-prerelease)? into a comparable tuple.

    Stable releases have higher precedence than pre-releases with the same
    core version tuple (is_stable = 1 vs 0).
    """
    text = (raw or "").strip()
    m = _VERSION_RE.match(text)
    if not m:
        nums = tuple(int(x) for x in re.findall(r"\d+", text)[:4]) or (0, 0, 0)
        while len(nums) < 3:
            nums = nums + (0,)
        is_stable = 0 if _PRERELEASE_RE.search(text) else 1
        return (nums[:3], is_stable, ())

    core_parts = [int(p) for p in m.group(1).split(".")]
    while len(core_parts) < 3:
        core_parts.append(0)
    core = tuple(core_parts[:3])
    pre = m.group(2)
    if not pre:
        return (core, 1, ())

    tokens = []
    for tok in pre.split("."):
        if tok.isdigit():
            tokens.append((0, int(tok), ""))
        else:
            tokens.append((1, 0, tok.lower()))
    return (core, 0, tuple(tokens))


def is_newer(candidate, current):
    """Return True iff candidate represents a strictly newer version than current."""
    return parse_version(candidate) > parse_version(current)


def default_channel_for_version(version):
    return "beta" if "-" in (version or "") else DEFAULT_CHANNEL


def load_update_config(config_path=None):
    path = config_path or _default_config_path()
    default_ch = default_channel_for_version(get_current_version())
    cfg = {
        "channel": default_ch,
        "auto_check": True,
        "last_check_ts": 0,
        "skipped_version": "",
    }
    if os.path.isfile(path):
        try:
            with open(path, "r", encoding="utf-8") as f:
                loaded = json.load(f)
            if isinstance(loaded, dict):
                ch = loaded.get("channel")
                if ch in VALID_CHANNELS:
                    cfg["channel"] = ch
                if "auto_check" in loaded:
                    cfg["auto_check"] = bool(loaded["auto_check"])
                if isinstance(loaded.get("last_check_ts"), (int, float)):
                    cfg["last_check_ts"] = int(loaded["last_check_ts"])
                if isinstance(loaded.get("skipped_version"), str):
                    cfg["skipped_version"] = loaded["skipped_version"]
        except (OSError, json.JSONDecodeError):
            pass
    return cfg


def save_update_config(patch, config_path=None):
    path = config_path or _default_config_path()
    cfg = load_update_config(config_path=path)
    if isinstance(patch, dict):
        if patch.get("channel") in VALID_CHANNELS:
            cfg["channel"] = patch["channel"]
        if "auto_check" in patch and patch["auto_check"] is not None:
            cfg["auto_check"] = bool(patch["auto_check"])
        if isinstance(patch.get("last_check_ts"), (int, float)):
            cfg["last_check_ts"] = int(patch["last_check_ts"])
        if isinstance(patch.get("skipped_version"), str):
            cfg["skipped_version"] = patch["skipped_version"].strip()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
    return cfg


def is_prerelease_release(rel):
    if not isinstance(rel, dict):
        return False
    if bool(rel.get("prerelease")):
        return True
    tag = str(rel.get("tag_name") or "")
    return bool(_PRERELEASE_RE.search(tag))


def extract_release_assets(rel):
    """Map release assets to structured platform buckets."""
    out = {
        "ipad_ipa": None,
        "iphone_ipa": None,
        "universal_ipa": None,
        "macos_dmg": None,
        "windows_installer": None,
        "companion_zip": None,
        "shims_zip": None,
        "manifest_json": None,
        "all": [],
    }
    if not isinstance(rel, dict):
        return out
    for a in rel.get("assets") or []:
        name = str(a.get("name") or "")
        url = str(a.get("browser_download_url") or "")
        size = int(a.get("size") or 0)
        if not name or not url:
            continue
        item = {"name": name, "url": url, "size": size}
        out["all"].append(item)
        low = name.lower()
        if low.endswith(".ipa"):
            if "ipad" in low and not out["ipad_ipa"]:
                out["ipad_ipa"] = item
            elif "iphone" in low and not out["iphone_ipa"]:
                out["iphone_ipa"] = item
            elif "ipad" not in low and "iphone" not in low:
                cur_univ = (out["universal_ipa"] or {}).get("name", "").lower()
                if not out["universal_ipa"] or ("universal" in low and "universal" not in cur_univ):
                    out["universal_ipa"] = item
        elif low.endswith(".dmg") and not out["macos_dmg"]:
            out["macos_dmg"] = item
        elif (low.endswith(".exe") or low.endswith(".msi")) and not out["windows_installer"]:
            out["windows_installer"] = item
        elif "companion" in low and low.endswith(".zip") and not out["companion_zip"]:
            out["companion_zip"] = item
        elif "shims" in low and low.endswith(".zip") and not out["shims_zip"]:
            out["shims_zip"] = item
        elif low == "release_manifest.json":
            out["manifest_json"] = item
    if not out["ipad_ipa"]:
        out["ipad_ipa"] = out["universal_ipa"]
    if not out["iphone_ipa"]:
        out["iphone_ipa"] = out["universal_ipa"]
    return out


def select_latest_release(releases, channel=DEFAULT_CHANNEL):
    """Pick the highest-version non-draft release allowed on the requested channel."""
    ch = channel if channel in VALID_CHANNELS else DEFAULT_CHANNEL
    candidates = []
    for rel in releases or []:
        if not isinstance(rel, dict) or rel.get("draft"):
            continue
        tag = str(rel.get("tag_name") or "").strip()
        if not tag:
            continue
        if ch == "stable" and is_prerelease_release(rel):
            continue
        candidates.append((parse_version(tag), rel))
    if not candidates:
        return None
    candidates.sort(key=lambda pair: pair[0], reverse=True)
    return candidates[0][1]


def _pick_desktop_asset(assets):
    sys_name = platform.system().lower()
    if sys_name == "darwin":
        return assets.get("macos_dmg") or assets.get("companion_zip")
    if sys_name == "windows":
        return assets.get("windows_installer") or assets.get("companion_zip")
    return assets.get("companion_zip")


def check_for_updates(channel=None, current_version=None, repo=GITHUB_REPO,
                      timeout=8, releases_override=None, config_path=None):
    """Query GitHub Releases and compare against current_version for the given channel."""
    cfg = load_update_config(config_path=config_path)
    ch = channel if channel in VALID_CHANNELS else cfg["channel"]
    cur = (current_version or get_current_version()).lstrip("vV")

    if releases_override is not None:
        releases = releases_override
    else:
        url = f"https://api.github.com/repos/{repo}/releases?per_page=20"
        req = urllib.request.Request(
            url,
            headers={
                "Accept": "application/vnd.github+json",
                "User-Agent": f"{APP_NAME}/{cur}",
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                releases = json.loads(resp.read().decode("utf-8"))
        except (urllib.error.URLError, TimeoutError, OSError, json.JSONDecodeError) as exc:
            return {
                "ok": False,
                "error": str(exc),
                "app_name": APP_NAME,
                "repo": repo,
                "channel": ch,
                "current_version": cur,
                "update_available": False,
                "config": cfg,
            }

    rel = select_latest_release(releases, channel=ch)
    now_ts = int(time.time())
    if config_path is not None or releases_override is None:
        try:
            cfg = save_update_config({"last_check_ts": now_ts}, config_path=config_path)
        except OSError:
            pass

    if not rel:
        return {
            "ok": True,
            "app_name": APP_NAME,
            "repo": repo,
            "channel": ch,
            "current_version": cur,
            "latest_version": "",
            "latest_tag": "",
            "is_prerelease": False,
            "update_available": False,
            "release_url": f"https://github.com/{repo}/releases",
            "release_name": "",
            "published_at": "",
            "release_notes": "",
            "assets": extract_release_assets({}),
            "recommended_desktop_asset": None,
            "ios_assets": {},
            "config": cfg,
        }

    latest_tag = str(rel.get("tag_name") or "").strip()
    latest_ver = latest_tag.lstrip("vV")
    assets = extract_release_assets(rel)
    pre = is_prerelease_release(rel)
    upd = is_newer(latest_ver, cur)

    return {
        "ok": True,
        "app_name": APP_NAME,
        "repo": repo,
        "channel": ch,
        "current_version": cur,
        "latest_version": latest_ver,
        "latest_tag": latest_tag,
        "is_prerelease": pre,
        "update_available": upd,
        "skipped": bool(cfg.get("skipped_version") and cfg["skipped_version"].lstrip("vV") == latest_ver),
        "release_url": str(rel.get("html_url") or f"https://github.com/{repo}/releases/tag/{latest_tag}"),
        "release_name": str(rel.get("name") or latest_tag),
        "published_at": str(rel.get("published_at") or ""),
        "release_notes": str(rel.get("body") or ""),
        "assets": assets,
        "recommended_desktop_asset": _pick_desktop_asset(assets),
        "ios_assets": {
            "ipad_ipa": assets.get("ipad_ipa"),
            "iphone_ipa": assets.get("iphone_ipa"),
        },
        "config": cfg,
    }


def _sanitize_filename(name):
    base = os.path.basename((name or "").strip())
    base = re.sub(r"[^A-Za-z0-9._-]+", "_", base).strip("._")
    return base or "machbox_update.bin"


def download_update_asset(url, filename=None, dest_dir=None, progress_cb=None, timeout=60):
    """Stream an update archive/installer from HTTP(S) to disk via .part atomic rename."""
    if not isinstance(url, str) or not (url.startswith("https://") or url.startswith("http://")):
        raise ValueError("Update URL must start with http:// or https://")

    out_dir = os.path.abspath(dest_dir or _default_download_dir())
    os.makedirs(out_dir, exist_ok=True)
    raw_name = filename or urllib.request.urlparse(url).path.rsplit("/", 1)[-1]
    safe_name = _sanitize_filename(raw_name)
    dst = os.path.join(out_dir, safe_name)
    part = dst + ".part"

    req = urllib.request.Request(url, headers={"User-Agent": f"{APP_NAME}/{get_current_version()}"})
    written = 0
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            total = int(resp.headers.get("Content-Length") or 0)
            with open(part, "wb") as f:
                while True:
                    chunk = resp.read(256 * 1024)
                    if not chunk:
                        break
                    f.write(chunk)
                    written += len(chunk)
                    if progress_cb:
                        progress_cb(written, total)
        os.replace(part, dst)
    except Exception:
        if os.path.exists(part):
            try:
                os.remove(part)
            except OSError:
                pass
        raise

    return {
        "ok": True,
        "path": dst,
        "filename": safe_name,
        "size": written,
    }

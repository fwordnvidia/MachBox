#!/usr/bin/env python3
"""Cross-platform zero-Xcode Steam/Epic one-click importer & LAN companion for MacContainer."""
import argparse
import http.client
import http.server
import json
import os
import re
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid
import webbrowser
import zipfile

COMP_DIR = os.path.dirname(os.path.abspath(__file__))
ROOT_DIR = os.path.abspath(os.path.join(COMP_DIR, ".."))
TOOLS_DIR = os.path.join(ROOT_DIR, "tools")
for _p in (TOOLS_DIR, ROOT_DIR, COMP_DIR):
    if os.path.isdir(_p) and _p not in sys.path:
        sys.path.insert(0, _p)

import pack_game  # noqa: E402
import store_discovery  # noqa: E402
import store_fetcher  # noqa: E402
import auto_resign  # noqa: E402
import updater  # noqa: E402
import save_vault  # noqa: E402

ALREADY_COMPRESSED_EXTS = {
    ".png", ".jpg", ".jpeg", ".webp", ".gif",
    ".mp4", ".mov", ".m4v", ".webm",
    ".ogg", ".mp3", ".aac", ".m4a", ".flac", ".bank",
    ".zip", ".7z", ".gz", ".bz2", ".xz",
    ".assets", ".resource", ".pak", ".ress",
}

_JOBS = {}
_JOBS_LOCK = threading.Lock()


def normalize_ipad_url(ipad_url):
    u = (ipad_url or "").strip()
    if not u:
        raise ValueError("Missing iPad URL or IP address")
    if "://" not in u:
        u = f"http://{u}"
    parsed = urllib.parse.urlparse(u)
    host = parsed.hostname
    port = parsed.port or 18420
    if not host:
        raise ValueError(f"Invalid iPad URL: {ipad_url}")
    return host, port, f"http://{host}:{port}"


def _open_conn(ipad_url, timeout=30):
    host, port, _ = normalize_ipad_url(ipad_url)
    return http.client.HTTPConnection(host, port, timeout=timeout)


def _read_json_response(resp):
    raw = resp.read()
    text = raw.decode("utf-8", errors="replace")
    try:
        data = json.loads(text) if text.strip() else {}
    except json.JSONDecodeError:
        data = {"ok": False, "raw": text}
    if resp.status >= 400 and not isinstance(data, dict):
        data = {"ok": False, "status": resp.status, "error": text}
    elif resp.status >= 400 and "ok" not in data:
        data["ok"] = False
    return data


def get_status(ipad_url, timeout=8):
    conn = _open_conn(ipad_url, timeout=timeout)
    try:
        conn.request("GET", "/api/status")
        return _read_json_response(conn.getresponse())
    finally:
        conn.close()


def _stream_file_post(ipad_url, path, file_path, headers=None, timeout=1800, chunk_size=65536, progress_cb=None):
    total = os.path.getsize(file_path)
    req_headers = {
        "Content-Type": "application/octet-stream",
        "Content-Length": str(total),
    }
    if headers:
        req_headers.update(headers)
    conn = _open_conn(ipad_url, timeout=timeout)
    try:
        conn.putrequest("POST", path)
        for k, v in req_headers.items():
            conn.putheader(k, v)
        conn.endheaders()
        sent = 0
        last_pct = -1
        with open(file_path, "rb") as f:
            while True:
                buf = f.read(chunk_size)
                if not buf:
                    break
                conn.send(buf)
                sent += len(buf)
                if progress_cb and total > 0:
                    pct = int(sent * 20 / total)
                    if pct != last_pct or sent == total:
                        last_pct = pct
                        progress_cb(
                            "upload",
                            f"Uploading {sent / (1024 * 1024):.1f} / {total / (1024 * 1024):.1f} MB",
                            sent / total,
                        )
        return _read_json_response(conn.getresponse())
    finally:
        conn.close()


def zip_game_dir(game_dir, zip_path, progress_cb=None):
    game_dir = os.path.abspath(game_dir)
    if not os.path.isdir(game_dir):
        raise FileNotFoundError(f"Game directory not found: {game_dir}")
    has_manifest = any(
        os.path.isfile(os.path.join(game_dir, fn))
        for fn in ("game_manifest.json", "manifest.json")
    )
    if not has_manifest:
        raise ValueError(f"Missing game_manifest.json or manifest.json in {game_dir}")

    all_files = []
    for root, dirs, files in os.walk(game_dir):
        dirs.sort()
        files.sort()
        for fn in files:
            if fn == ".DS_Store" or fn.startswith("._"):
                continue
            full = os.path.join(root, fn)
            if os.path.islink(full):
                continue
            all_files.append(full)

    total = max(1, len(all_files))
    os.makedirs(os.path.dirname(os.path.abspath(zip_path)), exist_ok=True)
    with zipfile.ZipFile(zip_path, "w", allowZip64=True) as zf:
        for i, full in enumerate(all_files, 1):
            rel = os.path.relpath(full, game_dir).replace(os.sep, "/")
            ext = os.path.splitext(full)[1].lower()
            comp = zipfile.ZIP_STORED if ext in ALREADY_COMPRESSED_EXTS else zipfile.ZIP_DEFLATED
            zf.write(full, arcname=rel, compress_type=comp)
            if progress_cb and (i % 50 == 0 or i == len(all_files)):
                progress_cb("zip", f"Zipping {i}/{total}: {rel}", i / total)
    return zip_path


def push_zip(ipad_url, zip_path, timeout=1800, progress_cb=None):
    zip_path = os.path.abspath(zip_path)
    if not os.path.isfile(zip_path):
        raise FileNotFoundError(f"Zip file not found: {zip_path}")
    fn = os.path.basename(zip_path)
    q = urllib.parse.quote(fn, safe="")
    return _stream_file_post(
        ipad_url,
        f"/api/import/game?filename={q}",
        zip_path,
        headers={"X-Filename": q},
        timeout=timeout,
        progress_cb=progress_cb,
    )


def push_dir(ipad_url, game_dir, timeout=1800, progress_cb=None):
    game_dir = os.path.abspath(game_dir)
    base = os.path.basename(game_dir.rstrip(os.sep)) or "game"
    tmp_dir = tempfile.mkdtemp(prefix="mc_comp_zip_")
    try:
        zpath = os.path.join(tmp_dir, f"{base}.zip")
        zip_game_dir(game_dir, zpath, progress_cb=progress_cb)
        return push_zip(ipad_url, zpath, timeout=timeout, progress_cb=progress_cb)
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def push_p12(ipad_url, p12_path, password="", timeout=60):
    p12_path = os.path.abspath(p12_path)
    if not os.path.isfile(p12_path):
        raise FileNotFoundError(f"PKCS#12 file not found: {p12_path}")
    return _stream_file_post(
        ipad_url,
        "/api/import/p12",
        p12_path,
        headers={"X-P12-Password": password or ""},
        timeout=timeout,
    )


def set_config(
    ipad_url,
    upscale=None,
    sharpness=None,
    frame_cap=None,
    frame_gen=None,
    auto_hdr=None,
    deband=None,
    ext_mirror=None,
    spatial_audio=None,
    head_tracking=None,
    haptics_mode=None,
    haptics_strength=None,
    perf_hud=None,
    timeout=15,
):
    payload = {}
    if upscale is not None:
        payload["upscale"] = str(upscale)
    if sharpness is not None:
        payload["sharpness"] = str(sharpness)
    if frame_cap is not None:
        payload["frame_cap"] = str(frame_cap)
    if frame_gen is not None:
        payload["frame_gen"] = str(frame_gen)
    if auto_hdr is not None:
        payload["auto_hdr"] = str(auto_hdr)
    if deband is not None:
        payload["deband"] = str(deband)
    if ext_mirror is not None:
        payload["ext_mirror"] = str(ext_mirror)
    if spatial_audio is not None:
        payload["spatial_audio"] = str(spatial_audio)
    if head_tracking is not None:
        payload["head_tracking"] = bool(head_tracking)
    if haptics_mode is not None:
        payload["haptics_mode"] = str(haptics_mode)
    if haptics_strength is not None:
        payload["haptics_strength"] = str(haptics_strength)
    if perf_hud is not None:
        payload["perf_hud"] = bool(perf_hud)
    body = json.dumps(payload).encode("utf-8")
    conn = _open_conn(ipad_url, timeout=timeout)
    try:
        conn.request(
            "POST",
            "/api/config",
            body=body,
            headers={"Content-Type": "application/json", "Content-Length": str(len(body))},
        )
        return _read_json_response(conn.getresponse())
    finally:
        conn.close()


def _format_size(sz):
    sz = int(sz or 0)
    if sz <= 0:
        return "--"
    for unit in ("B", "KB", "MB", "GB", "TB"):
        if sz < 1024.0 or unit == "TB":
            return f"{sz:.1f} {unit}" if unit not in ("B", "KB") else f"{int(sz)} {unit}"
        sz /= 1024.0
    return "--"


def _default_shims_json():
    for cand in (
        os.path.join(TOOLS_DIR, "base_shims.json"),
        os.path.join(COMP_DIR, "base_shims.json"),
        os.path.join(ROOT_DIR, "base_shims.json"),
    ):
        if os.path.isfile(cand):
            return cand
    return None


def pack_and_import_app(
    app_path,
    ipad_url=None,
    *,
    pack_only=False,
    out_zip=None,
    cover_path=None,
    shims_json=None,
    sdk_index=None,
    container=None,
    allow_network=False,
    steam_app_id=None,
    hardware_profile=None,
    progress_cb=None,
):
    """Pack a macOS .app (zero Xcode) and either write a ZIP or push directly to iPad/iPhone."""
    if not pack_only and not ipad_url:
        raise ValueError("Device URL (--ipad) is required unless --pack-only is set")

    tmp_dir = tempfile.mkdtemp(prefix="mc_store_import_")
    try:
        packed_dir = os.path.join(tmp_dir, "packed")
        stem = os.path.splitext(os.path.basename(app_path.rstrip(os.sep)))[0]
        target_zip = out_zip or os.path.join(tmp_dir, f"{stem}.zip")
        if os.path.isdir(target_zip):
            target_zip = os.path.join(target_zip, f"{stem}.zip")

        def fwd_pack(stage, msg, frac=None):
            if progress_cb:
                scaled = None if frac is None else (frac * (1.0 if pack_only else 0.55))
                progress_cb(stage, msg, scaled)

        info = pack_game.pack_game_api(
            app_path,
            packed_dir,
            container=container,
            shims_json=shims_json or _default_shims_json(),
            sdk_index=sdk_index,
            unsigned=True,
            no_xcode=True,
            allow_network=allow_network,
            artwork=cover_path,
            zip_out=target_zip,
            steam_app_id=steam_app_id,
            hardware_profile=hardware_profile,
            progress_cb=fwd_pack,
        )
        if pack_only:
            return {"ok": True, "pack_only": True, "zip_path": info["zip_path"], "manifest": info["manifest"]}

        def fwd_push(stage, msg, frac=None):
            if progress_cb:
                scaled = None if frac is None else (0.55 + frac * 0.45)
                progress_cb(stage, msg, scaled)

        res = push_zip(ipad_url, target_zip, progress_cb=fwd_push)
        res["packed_manifest"] = info["manifest"]
        return res
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)


def _start_import_job(params):
    job_id = uuid.uuid4().hex[:12]
    with _JOBS_LOCK:
        _JOBS[job_id] = {
            "id": job_id,
            "stage": "queued",
            "message": "Queued",
            "progress": 0.0,
            "logs": [],
            "done": False,
            "ok": False,
            "result": None,
            "error": None,
        }

    def update(stage, msg, frac=None):
        with _JOBS_LOCK:
            j = _JOBS[job_id]
            j["stage"] = stage
            j["message"] = msg
            if frac is not None:
                j["progress"] = max(0.0, min(1.0, float(frac)))
            logs = j["logs"]
            if not logs or logs[-1] != msg:
                logs.append(msg)
                if len(logs) > 40:
                    del logs[:len(logs) - 40]

    def worker():
        try:
            res = pack_and_import_app(
                params["app_path"],
                ipad_url=params.get("ipad"),
                pack_only=bool(params.get("pack_only")),
                out_zip=params.get("out_zip"),
                cover_path=params.get("cover_path"),
                shims_json=params.get("shims_json"),
                progress_cb=update,
            )
            with _JOBS_LOCK:
                j = _JOBS[job_id]
                j["done"] = True
                j["ok"] = bool(res.get("ok", True))
                j["progress"] = 1.0
                j["stage"] = "done"
                j["result"] = res
                if not j["ok"]:
                    j["error"] = res.get("error") or "Import failed"
        except Exception as exc:
            with _JOBS_LOCK:
                j = _JOBS[job_id]
                j["done"] = True
                j["ok"] = False
                j["stage"] = "error"
                j["error"] = str(exc)
                j["logs"].append(f"ERROR: {exc}")

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    return job_id


def _start_fetch_and_import_job(params):
    job_id = uuid.uuid4().hex[:12]
    with _JOBS_LOCK:
        _JOBS[job_id] = {
            "id": job_id,
            "stage": "queued",
            "message": "Queued macOS ARM64 download",
            "progress": 0.0,
            "logs": [],
            "done": False,
            "ok": False,
            "result": None,
            "error": None,
        }

    def update(stage, msg, frac=None):
        with _JOBS_LOCK:
            j = _JOBS[job_id]
            j["stage"] = stage
            j["message"] = msg
            if frac is not None:
                j["progress"] = max(0.0, min(1.0, float(frac)))
            logs = j["logs"]
            if not logs or logs[-1] != msg:
                logs.append(msg)
                if len(logs) > 60:
                    del logs[:len(logs) - 60]

    def worker():
        try:
            store = params.get("store", "steam")
            app_id = params.get("app_id", "")
            dest_dir = os.path.expanduser(
                params.get("dest_dir") or os.path.join("~", ".maccontainer", "downloads", f"{store}_{app_id}")
            )
            update("fetching", f"Fetching macOS arm64 payload for {store}:{app_id}...", 0.08)
            verified = store_fetcher.fetch_and_verify_macos_app(
                store=store,
                app_id=app_id,
                dest_dir=dest_dir,
                username=params.get("username", ""),
                tool=params.get("tool") or None,
                log_fn=lambda ln: update("fetching", ln, 0.35),
            )
            update("verified", f"Verified arm64: {verified['name']} ({','.join(verified['archs'])})", 0.50)
            hw_profile = None
            steam_aid = None
            if store == "steam" and re.fullmatch(r"\d+", str(app_id).strip()):
                steam_aid = str(app_id).strip()
                try:
                    meta = store_fetcher.check_steam_macos_support(steam_aid, timeout=6)
                    if meta.get("ok") and isinstance(meta.get("hardware_profile"), dict):
                        hw_profile = meta["hardware_profile"]
                except Exception:
                    hw_profile = None
            res = pack_and_import_app(
                verified["app_path"],
                ipad_url=params.get("ipad"),
                pack_only=bool(params.get("pack_only")),
                out_zip=params.get("out_zip"),
                steam_app_id=steam_aid,
                hardware_profile=hw_profile,
                progress_cb=lambda st, msg, fr=None: update(st, msg, 0.50 + 0.50 * (fr or 0.0)),
            )
            res["verified_arm64"] = verified
            with _JOBS_LOCK:
                j = _JOBS[job_id]
                j["done"] = True
                j["ok"] = bool(res.get("ok", True))
                j["progress"] = 1.0
                j["stage"] = "done"
                j["result"] = res
                if not j["ok"]:
                    j["error"] = res.get("error") or "Import failed"
        except Exception as exc:
            with _JOBS_LOCK:
                j = _JOBS[job_id]
                j["done"] = True
                j["ok"] = False
                j["stage"] = "error"
                j["error"] = str(exc)
                j["logs"].append(f"ERROR: {exc}")

    t = threading.Thread(target=worker, daemon=True)
    t.start()
    return job_id


def _start_update_download_job(opts):
    job_id = str(uuid.uuid4())[:8]
    with _JOBS_LOCK:
        _JOBS[job_id] = {
            "id": job_id,
            "done": False,
            "ok": False,
            "stage": "queued",
            "progress": 0.0,
            "message": "Preparing update download...",
            "logs": [],
            "result": None,
            "error": None,
        }

    def worker():
        try:
            url = opts.get("url") or ""
            filename = opts.get("filename") or None
            kind = str(opts.get("kind") or "").lower()
            auto_open = bool(opts.get("auto_open"))

            def on_prog(written, total):
                frac = (written / total) if total > 0 else 0.35
                with _JOBS_LOCK:
                    j = _JOBS[job_id]
                    j["stage"] = "downloading"
                    j["progress"] = min(0.95, 0.05 + 0.90 * frac)
                    j["message"] = f"Downloading {filename or 'update'}: {written / (1024 * 1024):.1f} MB"

            with _JOBS_LOCK:
                _JOBS[job_id]["stage"] = "downloading"
                _JOBS[job_id]["logs"].append(f"Downloading {url}")
            res = updater.download_update_asset(url, filename=filename, progress_cb=on_prog)
            dl_path = res["path"]
            if kind in ("ipad_ipa", "iphone_ipa"):
                rcfg = auto_resign.load_resign_config()
                rcfg["ipa_path"] = dl_path
                if kind == "iphone_ipa":
                    rcfg["iphone_mode"] = True
                auto_resign.save_resign_config(rcfg)
                with _JOBS_LOCK:
                    _JOBS[job_id]["logs"].append(f"Synced new IPA path to 7-Day Auto-Resign: {dl_path}")
            if auto_open:
                if sys.platform == "darwin":
                    subprocess.Popen(["open", dl_path])
                elif os.name == "nt":
                    os.startfile(dl_path)  # type: ignore[attr-defined]
            with _JOBS_LOCK:
                j = _JOBS[job_id]
                j["done"] = True
                j["ok"] = True
                j["stage"] = "done"
                j["progress"] = 1.0
                j["message"] = f"Downloaded: {res['filename']}"
                j["result"] = res
        except Exception as exc:
            with _JOBS_LOCK:
                j = _JOBS[job_id]
                j["done"] = True
                j["ok"] = False
                j["stage"] = "error"
                j["error"] = str(exc)
                j["logs"].append(f"ERROR: {exc}")

    threading.Thread(target=worker, daemon=True).start()
    return job_id


def _web_dashboard_html():
    return """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title data-i18n="title">MachBox Companion (Zero-Xcode)</title>
<style>
body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;background:#0c1118;color:#eef3f8;margin:0;padding:18px;}
.wrap{max-width:920px;margin:0 auto;}
.card{background:#151c27;border:1px solid #273245;border-radius:14px;padding:18px;margin-bottom:16px;}
.head-row{display:flex;align-items:center;justify-content:space-between;gap:12px;}
.lang-btn{width:auto;margin:0;padding:6px 12px;font-size:12px;background:#243044;border:1px solid #3c4a64;color:#dce6f5;border-radius:8px;cursor:pointer;}
.lang-btn:hover{background:#303f58;}
h1{font-size:21px;margin:0 0 6px;} h2{font-size:16px;margin:0 0 10px;color:#6de0d4;}
.muted{font-size:13px;color:#98a6bc;line-height:1.45;}
input,select,button{width:100%;box-sizing:border-box;padding:10px 12px;margin-top:8px;border-radius:10px;border:1px solid #313d54;background:#0f141d;color:#fff;font-size:14px;}
button{background:#218c83;border:none;font-weight:600;cursor:pointer;} button:hover{background:#28a59b;}
button.sec{background:#243044;border:1px solid #3c4a64;} button.sec:hover{background:#31405a;}
button:disabled{opacity:.42;cursor:not-allowed;}
.row{display:grid;grid-template-columns:1fr 1fr;gap:10px;}
.row3{display:grid;grid-template-columns:1fr 1fr 1fr;gap:10px;}
.chk{display:flex;align-items:center;gap:8px;margin-top:8px;font-size:13px;color:#c8d4e6;}
.chk input{width:auto;margin:0;}
.games-grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(265px,1fr));gap:12px;margin-top:14px;}
.gcard{background:#101620;border:1px solid #263246;border-radius:12px;padding:12px;display:flex;flex-direction:column;gap:8px;}
.ghead{display:flex;gap:10px;align-items:center;}
.gcov{width:48px;height:68px;border-radius:8px;object-fit:cover;background:#1b2434;flex-shrink:0;display:flex;align-items:center;justify-content:center;font-size:20px;color:#5fd4c8;}
.gtitle{font-weight:700;font-size:14px;line-height:1.25;word-break:break-word;}
.badges{display:flex;flex-wrap:wrap;gap:5px;margin-top:4px;}
.badge{font-size:11px;padding:2px 7px;border-radius:99px;background:#1f2a3b;color:#b8c7dc;}
.b-steam{background:#183354;color:#82c0ff;} .b-epic{background:#2e2646;color:#cfb3ff;}
.b-ok{background:#153e35;color:#5ee8c8;} .b-warn{background:#472025;color:#ff9ba3;}
.gactions{display:grid;grid-template-columns:1fr 1fr;gap:8px;margin-top:auto;}
.gactions button{margin-top:0;padding:8px 10px;font-size:12px;}
.prog-wrap{margin-top:12px;display:none;}
.prog-bar{height:8px;background:#0a0e14;border-radius:99px;overflow:hidden;border:1px solid #273245;}
.prog-fill{height:100%;width:0%;background:linear-gradient(90deg,#218c83,#5ee8c8);transition:width .25s;}
pre{background:#090c11;border-radius:10px;padding:10px;font-size:12px;overflow:auto;color:#bfece7;max-height:160px;margin:8px 0 0;}
</style></head><body><div class="wrap">
<div class="card">
  <div class="head-row">
    <h1 data-i18n="title">MachBox Cross-Platform Companion</h1>
    <button class="lang-btn" id="langToggle" onclick="toggleLang()">中文 / EN</button>
  </div>
  <div class="muted" data-i18n="subtitle">Zero Xcode needed: 1-click import from Steam &amp; Epic/Heroic libraries, or push packed games, .zip, .p12 certs, and graphics presets over LAN.</div>
  <div class="row">
    <input id="ipad" data-i18n-ph="ipad_ph" placeholder="Device URL, e.g. 192.168.1.50:18420">
    <button onclick="checkStatus()" data-i18n="connect_btn">Connect &amp; Query Status</button>
  </div>
  <pre id="status" data-i18n="not_connected">Not connected</pre>
</div>

<div class="card">
  <h2 data-i18n="store_title">Steam &amp; Epic / Heroic One-Click Import (Zero Xcode)</h2>
  <div class="row3">
    <select id="storeFilter">
      <option value="all" data-i18n="st_all">All Stores (Steam + Epic)</option>
      <option value="steam">Steam</option>
      <option value="epic">Epic / Heroic</option>
    </select>
    <input id="extraDir" data-i18n-ph="extra_ph" placeholder="Optional custom Steam/Epic folder">
    <button onclick="scanStores()" data-i18n="scan_btn">Scan Installed Libraries</button>
  </div>
  <label class="chk"><input type="checkbox" id="compatOnly" checked onchange="renderGames()"><span data-i18n="compat_only">Show Apple Silicon / Universal compatible games only</span></label>
  <div id="gamesMeta" class="muted" style="margin-top:8px;"></div>
  <div id="gamesGrid" class="games-grid"></div>
  <div id="jobWrap" class="prog-wrap">
    <div class="muted" id="jobText"></div>
    <div class="prog-bar"><div id="jobFill" class="prog-fill"></div></div>
    <pre id="jobLog"></pre>
  </div>
</div>

<div class="card">
  <h2 data-i18n="g_title">Manual Push: Packed Directory, .app, or .zip</h2>
  <input id="gamePath" data-i18n-ph="g_ph" placeholder="Local path, e.g. /Applications/Game.app or /path/to/game.zip">
  <button onclick="pushPath()" data-i18n="g_btn">Pack / Zip &amp; Push to Device</button>
  <div class="muted" id="pushMsg"></div>
</div>

<div class="card">
  <h2 data-i18n="p_title">Push .p12 Certificate</h2>
  <div class="row">
    <input id="p12Path" data-i18n-ph="p_path" placeholder="Path to local .p12 file">
    <input id="p12Pass" type="password" data-i18n-ph="p_pass" placeholder="Certificate password (optional)">
  </div>
  <button onclick="pushP12()" data-i18n="p_btn">Push Certificate</button>
  <div class="muted" id="p12Msg"></div>
</div>

<div class="card">
  <h2 data-i18n="c_title">Remote Graphics &amp; PerfHUD Presets</h2>
  <div class="row3">
    <select id="upscale"><option value="off" data-i18n="u_off">Scale: Native</option><option value="quality">Quality 75%</option><option value="balanced">Balanced 67%</option><option value="performance">Performance 50%</option></select>
    <select id="sharpness"><option value="off">RCAS: Off</option><option value="low">RCAS Low</option><option value="medium">RCAS Medium</option><option value="high">RCAS High</option></select>
    <select id="auto_hdr"><option value="off">Auto HDR: Off</option><option value="nhdr">NHDR</option><option value="pumbo">Pumbo HDR</option><option value="bt2446a">BT.2446A</option></select>
  </div>
  <div class="row3">
    <select id="frame_cap"><option value="0" data-i18n="fc_0">Frame Cap: Unlimited</option><option value="30">30 FPS</option><option value="60">60 FPS</option></select>
    <select id="frame_gen"><option value="off" data-i18n="fg_off">Frame Gen: Off</option><option value="2x" data-i18n="fg_2x">Frame Gen: Optical Flow 2x</option></select>
    <select id="deband"><option value="off" data-i18n="db_off">Deband: Off</option><option value="low" selected data-i18n="db_low">Deband: Low (Rec)</option><option value="medium" data-i18n="db_med">Deband: Medium</option></select>
  </div>
  <div class="row3">
    <select id="spatial_audio"><option value="auto" data-i18n="sa_auto">Spatial Audio: Auto (Rec)</option><option value="native" data-i18n="sa_nat">Spatial: Native 7.1</option><option value="off" data-i18n="sa_off">Spatial: Off (2.0)</option></select>
    <select id="head_tracking"><option value="false" data-i18n="ht_off">Head Tracking: Off</option><option value="true" data-i18n="ht_on">Head Tracking: On</option></select>
    <select id="perf_hud"><option value="true" data-i18n="hud_on">PerfHUD: On</option><option value="false" data-i18n="hud_off">PerfHUD: Off</option></select>
  </div>
  <div class="row">
    <select id="haptics_mode"><option value="auto" data-i18n="hp_auto">Haptics: Auto (Rec)</option><option value="native" data-i18n="hp_nat">Haptics: Native</option><option value="audio" data-i18n="hp_aud">Haptics: Audio Assist</option><option value="off" data-i18n="hp_off">Haptics: Off</option></select>
    <select id="haptics_strength"><option value="low" data-i18n="hs_low">Strength: Low</option><option value="medium" selected data-i18n="hs_med">Strength: Med (Rec)</option><option value="high" data-i18n="hs_hi">Strength: High</option></select>
  </div>
  <button onclick="applyCfg()" data-i18n="c_btn">Apply to Device</button>
  <div class="muted" id="cfgMsg"></div>
</div>
</div>
<script>
const I18N={
  zh:{title:'MachBox 跨平台伴侣端 (无需 Xcode)',subtitle:'纯 Python 零 Xcode 打包转换：支持 Steam / Epic / Heroic 一键扫描与无线导入，或推送已打包目录、.zip、.p12 证书及画质设定。',
      ipad_ph:'设备地址，例如 192.168.1.50:18420',connect_btn:'连接并读取状态',not_connected:'未连接',
      store_title:'Steam & Epic / Heroic 游戏库一键导入',st_all:'全部平台 (Steam + Epic)',extra_ph:'可选：自定义 SteamLibrary / Epic 文件夹路径',
      scan_btn:'扫描已安装游戏',compat_only:'仅显示支持 Apple Silicon (arm64 / 通用二进制) 的游戏',
      g_title:'手动推送：本地 .app / 已打包目录 / .zip',g_ph:'本地绝对路径，如 /path/to/Game.app 或 game.zip',g_btn:'一键打包 / 推送到设备',
      p_title:'推送 .p12 证书到设备',p_path:'本机 .p12 文件路径',p_pass:'证书密码（可留空）',p_btn:'推送证书',
      c_title:'远程设置画质与性能 HUD',u_off:'超分: 原生关闭',fc_0:'锁帧: 不限',fg_off:'插帧: 关闭',fg_2x:'插帧: 光流 2×',db_off:'去色带: 关闭',db_low:'去色带: 低 (推荐)',db_med:'去色带: 中',sa_auto:'空间音频: 自动 7.1/HRTF',sa_nat:'空间音频: 仅原生 7.1',sa_off:'空间音频: 关闭 (2.0)',ht_off:'头部追踪: 关闭',ht_on:'头部追踪: 开启',hp_auto:'Taptic触感: 自动',hp_nat:'Taptic触感: 仅原生',hp_aud:'Taptic触感: 音频辅助',hp_off:'Taptic触感: 关闭',hs_low:'触感强度: 弱',hs_med:'触感强度: 中 (推荐)',hs_hi:'触感强度: 强',hud_on:'性能 HUD: 开启',hud_off:'性能 HUD: 关闭',c_btn:'应用到设备',
      pushing:'打包/传输中，请保持设备端 MachBox 前台显示...',pushing_p12:'上传证书中...',
      imp_btn:'一键导入',zip_btn:'仅打包 ZIP',scanning:'正在扫描本机 Steam / Epic 游戏库...',
      need_ipad:'请先在顶部输入设备的局域网 IP 和端口',zip_prompt:'输入输出 ZIP 文件路径（可留空存入系统临时目录）',
      c_native:'Apple Silicon 原生',c_uni:'通用架构 (含 arm64)',c_intel:'仅 Intel x86_64',c_none:'无 Mac 客户端',
      found_fmt:'共发现 {total} 款游戏，其中 {ok} 款支持 iOS arm64 一键导入。',btn:'English'},
  en:{title:'MachBox Cross-Platform Companion (Zero-Xcode)',subtitle:'Pure-Python Zero-Xcode packer: 1-click scan & import from Steam & Epic/Heroic, or push packed dirs, .zip, .p12 certs, and graphics presets over LAN.',
      ipad_ph:'Device URL, e.g. 192.168.1.50:18420',connect_btn:'Connect & Query Status',not_connected:'Not connected',
      store_title:'Steam & Epic / Heroic One-Click Import',st_all:'All Stores (Steam + Epic)',extra_ph:'Optional custom SteamLibrary / Epic folder',
      scan_btn:'Scan Installed Libraries',compat_only:'Show Apple Silicon / Universal compatible games only',
      g_title:'Manual Push: .app Bundle, Packed Dir, or .zip',g_ph:'Local path, e.g. /path/to/Game.app or game.zip',g_btn:'Pack / Zip & Push to Device',
      p_title:'Push .p12 Certificate',p_path:'Path to local .p12 file',p_pass:'Certificate password (optional)',p_btn:'Push Certificate',
      c_title:'Remote Graphics & PerfHUD Presets',u_off:'Scale: Native',fc_0:'Frame Cap: Unlimited',fg_off:'Frame Gen: Off',fg_2x:'Frame Gen: Optical Flow 2x',db_off:'Deband: Off',db_low:'Deband: Low (Rec)',db_med:'Deband: Medium',sa_auto:'Spatial Audio: Auto (Rec)',sa_nat:'Spatial: Native 7.1',sa_off:'Spatial: Off (2.0)',ht_off:'Head Tracking: Off',ht_on:'Head Tracking: On',hp_auto:'Haptics: Auto (Rec)',hp_nat:'Haptics: Native',hp_aud:'Haptics: Audio Assist',hp_off:'Haptics: Off',hs_low:'Strength: Low',hs_med:'Strength: Med (Rec)',hs_hi:'Strength: High',hud_on:'PerfHUD: On',hud_off:'PerfHUD: Off',c_btn:'Apply to Device',
      pushing:'Packing / transferring, keep MachBox open on your device...',pushing_p12:'Uploading certificate...',
      imp_btn:'1-Click Import',zip_btn:'Pack ZIP',scanning:'Scanning Steam / Epic libraries...',
      need_ipad:'Enter device IP:port at top first',zip_prompt:'Optional output .zip path (leave blank for temp folder)',
      c_native:'Apple Silicon Native',c_uni:'Universal (arm64)',c_intel:'Intel x86_64 Only',c_none:'No macOS App',
      found_fmt:'Found {total} installed games ({ok} compatible with Apple Silicon arm64).',btn:'中文'}
};
let curLang=localStorage.getItem('mc_comp_lang')||((navigator.language||'en').toLowerCase().startsWith('zh')?'zh':'en');
let lastGames=[];
function tr(k){return (I18N[curLang]&&I18N[curLang][k])||I18N.en[k]||k;}
function applyLang(){
  document.documentElement.lang=(curLang==='zh'?'zh-CN':'en');
  document.title=tr('title');
  document.querySelectorAll('[data-i18n]').forEach(el=>{el.textContent=tr(el.getAttribute('data-i18n'));});
  document.querySelectorAll('[data-i18n-ph]').forEach(el=>{el.placeholder=tr(el.getAttribute('data-i18n-ph'));});
  document.getElementById('langToggle').textContent=tr('btn');
  renderGames();
}
function toggleLang(){curLang=(curLang==='zh'?'en':'zh');localStorage.setItem('mc_comp_lang',curLang);applyLang();}
async function api(path, body){
  const r = await fetch(path, {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(body)});
  return await r.json();
}
function ipadUrl(){ return document.getElementById('ipad').value.trim(); }
async function checkStatus(){
  const j = await api('/local/status', {ipad: ipadUrl()});
  document.getElementById('status').textContent = JSON.stringify(j, null, 2);
}
async function scanStores(){
  const meta=document.getElementById('gamesMeta'); meta.textContent=tr('scanning');
  const st=document.getElementById('storeFilter').value;
  const ex=document.getElementById('extraDir').value.trim();
  const j=await api('/local/scan-stores',{store:st,extra_dir:ex});
  lastGames=j.games||[];
  renderGames();
}
function compatBadge(g){
  if(g.compatibility==='native') return '<span class="badge b-ok">'+tr('c_native')+'</span>';
  if(g.compatibility==='universal') return '<span class="badge b-ok">'+tr('c_uni')+'</span>';
  if(g.compatibility==='intel_only') return '<span class="badge b-warn">'+tr('c_intel')+'</span>';
  return '<span class="badge b-warn">'+tr('c_none')+'</span>';
}
function renderGames(){
  const grid=document.getElementById('gamesGrid');
  const meta=document.getElementById('gamesMeta');
  if(!lastGames.length){grid.innerHTML='';return;}
  const okCount=lastGames.filter(g=>g.compatible).length;
  meta.textContent=tr('found_fmt').replace('{total}',lastGames.length).replace('{ok}',okCount);
  const onlyOk=document.getElementById('compatOnly').checked;
  const shown=onlyOk?lastGames.filter(g=>g.compatible):lastGames;
  grid.innerHTML='';
  shown.forEach((g,idx)=>{
    const card=document.createElement('div'); card.className='gcard';
    const cov=g.cover_path?'<img class="gcov" src="/local/cover?path='+encodeURIComponent(g.cover_path)+'">':'<div class="gcov">🎮</div>';
    const sb=g.store==='steam'?'<span class="badge b-steam">Steam</span>':'<span class="badge b-epic">Epic</span>';
    const sz='<span class="badge">'+(g.size_human||'--')+'</span>';
    const vr=g.version?'<span class="badge">v'+g.version+'</span>':'';
    card.innerHTML='<div class="ghead">'+cov+'<div><div class="gtitle"></div><div class="badges">'+sb+compatBadge(g)+sz+vr+'</div></div></div>'+
      '<div class="gactions"><button class="imp-b"'+(g.compatible?'':' disabled')+'>'+tr('imp_btn')+'</button>'+
      '<button class="sec zip-b"'+(g.compatible?'':' disabled')+'>'+tr('zip_btn')+'</button></div>';
    card.querySelector('.gtitle').textContent=g.name;
    card.querySelector('.imp-b').onclick=()=>startStoreJob(g,false);
    card.querySelector('.zip-b').onclick=()=>startStoreJob(g,true);
    grid.appendChild(card);
  });
}
async function startStoreJob(g, packOnly){
  const dev=ipadUrl();
  if(!packOnly && !dev){ alert(tr('need_ipad')); return; }
  let outZip='';
  if(packOnly){
    const ans=prompt(tr('zip_prompt'),'');
    if(ans===null) return;
    outZip=ans.trim();
  }
  const wrap=document.getElementById('jobWrap'); wrap.style.display='block';
  document.getElementById('jobFill').style.width='5%';
  document.getElementById('jobText').textContent=g.name+'...';
  const res=await api('/local/import-store',{ipad:dev,app_path:g.app_path,cover_path:g.cover_path,pack_only:packOnly,out_zip:outZip});
  if(!res.ok){ document.getElementById('jobLog').textContent=JSON.stringify(res,null,2); return; }
  pollJob(res.job_id);
}
async function pollJob(id){
  const r=await fetch('/local/job/'+id);
  const j=await r.json();
  document.getElementById('jobFill').style.width=Math.round((j.progress||0)*100)+'%';
  document.getElementById('jobText').textContent='['+j.stage+'] '+j.message;
  document.getElementById('jobLog').textContent=(j.logs||[]).join('\\n')+(j.done?'\\n'+JSON.stringify(j.result||{error:j.error},null,2):'');
  if(!j.done){ setTimeout(()=>pollJob(id), 700); }
  else if(j.ok && ipadUrl()){ checkStatus(); }
}
async function pushPath(){
  const m = document.getElementById('pushMsg'); m.textContent = tr('pushing');
  const p = document.getElementById('gamePath').value.trim();
  if(p.endsWith('.app')){
    const r = await api('/local/import-store',{ipad:ipadUrl(),app_path:p,pack_only:false});
    if(r.job_id){ document.getElementById('jobWrap').style.display='block'; pollJob(r.job_id); }
    m.textContent=JSON.stringify(r);
    return;
  }
  const j = await api('/local/push-game', {ipad: ipadUrl(), path: p});
  m.textContent = JSON.stringify(j);
  checkStatus();
}
async function pushP12(){
  const m = document.getElementById('p12Msg'); m.textContent = tr('pushing_p12');
  const j = await api('/local/push-p12', {ipad: ipadUrl(), path: document.getElementById('p12Path').value.trim(), password: document.getElementById('p12Pass').value});
  m.textContent = JSON.stringify(j);
  checkStatus();
}
async function applyCfg(){
  const j = await api('/local/config', {
    ipad: ipadUrl(),
    upscale: document.getElementById('upscale').value,
    sharpness: document.getElementById('sharpness').value,
    auto_hdr: document.getElementById('auto_hdr').value,
    deband: document.getElementById('deband').value,
    frame_cap: document.getElementById('frame_cap').value,
    frame_gen: document.getElementById('frame_gen').value,
    spatial_audio: document.getElementById('spatial_audio').value,
    head_tracking: document.getElementById('head_tracking').value === 'true',
    haptics_mode: document.getElementById('haptics_mode').value,
    haptics_strength: document.getElementById('haptics_strength').value,
    perf_hud: document.getElementById('perf_hud').value === 'true'
  });
  document.getElementById('cfgMsg').textContent = JSON.stringify(j);
  checkStatus();
}
applyLang();
</script></body></html>"""


def _build_env_snapshot():
    cfg = auto_resign.load_resign_config()
    pinfo = auto_resign.inspect_mobileprovision(cfg.get("profile_path") or "") if cfg.get("profile_path") else {"ok": False}
    usb_devs = auto_resign.discover_usb_devices()
    eval_res = auto_resign.evaluate_resign_due(cfg, pinfo, usb_connected=len(usb_devs) > 0, lan_reachable=False)
    return {
        "ok": True,
        "app_name": updater.APP_NAME,
        "app_version": updater.get_current_version(),
        "update_config": updater.load_update_config(),
        "fetch_tools": store_fetcher.detect_fetch_tools(),
        "signing": auto_resign.detect_signing_backends(),
        "usb_devices": usb_devs,
        "resign_config": cfg,
        "profile_info": pinfo,
        "resign_eval": eval_res,
        "save_vault_summary": save_vault.summary_line(),
    }


def create_companion_server(port=18430):
    class Handler(http.server.BaseHTTPRequestHandler):
        def _send_cors(self):
            self.send_header("Access-Control-Allow-Origin", "*")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")

        def _send_json(self, code, obj):
            data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self._send_cors()
            self.end_headers()
            self.wfile.write(data)

        def do_OPTIONS(self):
            self.send_response(204)
            self._send_cors()
            self.send_header("Content-Length", "0")
            self.end_headers()

        def do_GET(self):
            parsed = urllib.parse.urlparse(self.path)
            qs = urllib.parse.parse_qs(parsed.query)
            if parsed.path == "/":
                html = _web_dashboard_html().encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(html)))
                self._send_cors()
                self.end_headers()
                self.wfile.write(html)
            elif parsed.path == "/local/env":
                self._send_json(200, _build_env_snapshot())
            elif parsed.path == "/local/onboarding-check":
                ipad = (qs.get("ipad") or [""])[0]
                env = _build_env_snapshot()
                lan_status = None
                if ipad:
                    try:
                        lan_status = get_status(ipad, timeout=4)
                    except Exception as exc:
                        lan_status = {"ok": False, "error": str(exc)}
                usb_devs = env["usb_devices"]
                dev_mode_ok = any(d.get("developer_mode") == "enabled" for d in usb_devs)
                pinfo = env["profile_info"]
                lan_ok = bool(lan_status and lan_status.get("ok"))
                cert_ok = bool((lan_status and lan_status.get("cert_loaded")) or (pinfo and pinfo.get("ok")))
                self._send_json(200, {
                    "ok": True,
                    "step1_usb_connected": len(usb_devs) > 0,
                    "step1_developer_mode": dev_mode_ok,
                    "step2_lan_trusted": lan_ok,
                    "step3_iml_granted": bool(pinfo and pinfo.get("has_iml")),
                    "step3_cert_synced": cert_ok,
                    "usb_devices": usb_devs,
                    "lan_status": lan_status,
                    "profile_info": pinfo,
                    "signing": env["signing"],
                })
            elif parsed.path == "/local/update/config":
                self._send_json(200, {
                    "ok": True,
                    "app_name": updater.APP_NAME,
                    "app_version": updater.get_current_version(),
                    "repo": updater.GITHUB_REPO,
                    "config": updater.load_update_config(),
                })
            elif parsed.path == "/local/update/check":
                ch = (qs.get("channel") or [None])[0]
                self._send_json(200, updater.check_for_updates(channel=ch))
            elif parsed.path == "/local/saves/overview":
                self._send_json(200, save_vault.get_overview())
            elif parsed.path == "/local/saves/snapshots":
                gid = (qs.get("game_id") or [""])[0]
                self._send_json(200, {
                    "ok": True,
                    "game_id": gid,
                    "snapshots": save_vault.list_snapshots(gid),
                    "meta": save_vault.load_game_meta(gid),
                })
            elif parsed.path == "/local/cover":
                img_path = (qs.get("path") or [""])[0]
                ext = os.path.splitext(img_path)[1].lower()
                if img_path and ext in (".jpg", ".jpeg", ".png", ".webp") and os.path.isfile(img_path):
                    ctype = {".png": "image/png", ".webp": "image/webp"}.get(ext, "image/jpeg")
                    with open(img_path, "rb") as f:
                        blob = f.read()
                    self.send_response(200)
                    self.send_header("Content-Type", ctype)
                    self.send_header("Content-Length", str(len(blob)))
                    self._send_cors()
                    self.end_headers()
                    self.wfile.write(blob)
                else:
                    self._send_json(404, {"ok": False, "error": "cover not found"})
            elif parsed.path.startswith("/local/job/"):
                jid = parsed.path[len("/local/job/"):]
                with _JOBS_LOCK:
                    job = dict(_JOBS.get(jid) or {})
                if job:
                    self._send_json(200, {"ok": True, **job})
                else:
                    self._send_json(404, {"ok": False, "error": "job not found"})
            else:
                self._send_json(404, {"ok": False, "error": "not found"})

        def do_POST(self):
            n = int(self.headers.get("Content-Length", "0") or "0")
            raw = self.rfile.read(n) if n > 0 else b"{}"
            try:
                body = json.loads(raw.decode("utf-8"))
                ipad = body.get("ipad", "")
                if self.path == "/local/status":
                    self._send_json(200, get_status(ipad))
                elif self.path == "/local/scan-stores":
                    st = body.get("store", "all")
                    stores = ("steam", "epic") if st == "all" else (st,)
                    ex = body.get("extra_dir")
                    extra = [ex] if ex else None
                    games = store_discovery.discover_all_games(
                        stores=stores,
                        extra_steam_dirs=extra,
                        extra_epic_dirs=extra,
                    )
                    if body.get("compatible_only"):
                        games = [g for g in games if g["compatible"]]
                    for g in games:
                        g["size_human"] = _format_size(g.get("size_bytes", 0))
                    self._send_json(200, {"ok": True, "games": games})
                elif self.path == "/local/import-store":
                    app_p = os.path.expanduser(body.get("app_path", ""))
                    if not app_p or not os.path.isdir(app_p):
                        raise FileNotFoundError(f".app bundle not found: {app_p}")
                    jid = _start_import_job({
                        "ipad": ipad,
                        "app_path": app_p,
                        "cover_path": body.get("cover_path") or None,
                        "pack_only": bool(body.get("pack_only")),
                        "out_zip": body.get("out_zip") or None,
                    })
                    self._send_json(200, {"ok": True, "job_id": jid})
                elif self.path == "/local/fetch/check":
                    st = str(body.get("store", "steam")).lower()
                    aid = str(body.get("app_id", "")).strip()
                    if st == "steam":
                        self._send_json(200, store_fetcher.check_steam_macos_support(aid))
                    elif st == "epic":
                        self._send_json(200, store_fetcher.check_epic_macos_support(aid))
                    else:
                        self._send_json(400, {"ok": False, "error": f"unsupported store: {st}"})
                elif self.path == "/local/fetch/start":
                    jid = _start_fetch_and_import_job({
                        "store": body.get("store", "steam"),
                        "app_id": body.get("app_id", ""),
                        "username": body.get("username", ""),
                        "tool": body.get("tool") or None,
                        "dest_dir": body.get("dest_dir") or None,
                        "ipad": ipad,
                        "pack_only": bool(body.get("pack_only")),
                        "out_zip": body.get("out_zip") or None,
                    })
                    self._send_json(200, {"ok": True, "job_id": jid})
                elif self.path == "/local/resign/config":
                    saved = auto_resign.save_resign_config(body)
                    pinfo = auto_resign.inspect_mobileprovision(saved.get("profile_path") or "") if saved.get("profile_path") else {"ok": False}
                    self._send_json(200, {"ok": True, "resign_config": saved, "profile_info": pinfo})
                elif self.path == "/local/resign/tick":
                    cfg = auto_resign.load_resign_config()
                    force = bool(body.get("force"))
                    res = auto_resign.run_resign_action(cfg, ipad_url=ipad, push_p12_fn=push_p12, force=force)
                    if res.get("acted"):
                        cfg["last_renew_at"] = int(time.time())
                        cfg["last_status"] = "ok" if res.get("ok") else str(res.get("error") or "failed")
                        auto_resign.save_resign_config(cfg)
                    self._send_json(200, res)
                elif self.path == "/local/resign/sideloadly":
                    ipa = body.get("ipa_path") or auto_resign.load_resign_config().get("ipa_path") or ""
                    self._send_json(200, auto_resign.launch_sideloadly_with_ipa(ipa))
                elif self.path == "/local/update/config":
                    saved = updater.save_update_config(body)
                    self._send_json(200, {"ok": True, "config": saved})
                elif self.path == "/local/update/download":
                    jid = _start_update_download_job(body)
                    self._send_json(200, {"ok": True, "job_id": jid})
                elif self.path == "/local/saves/config":
                    saved = save_vault.save_config(body)
                    self._send_json(200, {"ok": True, "config": saved})
                elif self.path == "/local/saves/webdav-test":
                    self._send_json(200, save_vault.test_webdav_connection(body.get("webdav") or body))
                elif self.path == "/local/saves/register":
                    entry = save_vault.register_custom_game(
                        game_id=body.get("game_id") or "",
                        name=body.get("name") or "",
                        pc_save_dir=body.get("pc_save_dir") or "",
                        ios_rel_path=body.get("ios_rel_path") or "",
                        store=body.get("store") or "custom",
                        process_names=body.get("process_names") or [],
                        steam_appid=body.get("steam_appid") or "",
                    )
                    self._send_json(200, {"ok": True, "game": entry})
                elif self.path == "/local/saves/backup":
                    res = save_vault.create_snapshot(
                        body.get("game_id") or "",
                        reason=body.get("reason") or "manual_backup",
                        lock=body.get("lock"),
                        note=body.get("note") or "",
                    )
                    self._send_json(200 if res.get("ok") else 400, res)
                elif self.path == "/local/saves/snapshot-lock":
                    res = save_vault.toggle_snapshot_lock(
                        body.get("game_id") or "",
                        body.get("snapshot_id") or "",
                        bool(body.get("locked")),
                    )
                    self._send_json(200 if res.get("ok") else 404, res)
                elif self.path == "/local/saves/rollback":
                    res = save_vault.rollback_to_snapshot(
                        body.get("game_id") or "",
                        body.get("snapshot_id") or "",
                    )
                    self._send_json(200 if res.get("ok") else 400, res)
                elif self.path == "/local/saves/sync-push":
                    res = save_vault.sync_push(
                        body.get("game_id") or "",
                        ipad_url=ipad,
                        channel=body.get("channel"),
                    )
                    self._send_json(200 if res.get("ok") else 400, res)
                elif self.path == "/local/saves/sync-pull":
                    res = save_vault.sync_pull(
                        body.get("game_id") or "",
                        ipad_url=ipad,
                        channel=body.get("channel"),
                    )
                    self._send_json(200 if res.get("ok") else 400, res)
                elif self.path == "/local/saves/apply-staged":
                    res = save_vault.apply_staged_to_pc(
                        body.get("game_id") or "",
                        force=bool(body.get("force")),
                    )
                    self._send_json(200 if res.get("ok") else 400, res)
                elif self.path == "/local/saves/discard-staged":
                    res = save_vault.discard_staged(body.get("game_id") or "")
                    self._send_json(200, res)
                elif self.path == "/local/push-game":
                    p = os.path.expanduser(body.get("path", ""))
                    res = push_dir(ipad, p) if os.path.isdir(p) else push_zip(ipad, p)
                    self._send_json(200, res)
                elif self.path == "/local/push-p12":
                    p = os.path.expanduser(body.get("path", ""))
                    res = push_p12(ipad, p, password=body.get("password", ""))
                    self._send_json(200, res)
                elif self.path == "/local/config":
                    res = set_config(
                        ipad,
                        upscale=body.get("upscale"),
                        sharpness=body.get("sharpness"),
                        frame_cap=body.get("frame_cap"),
                        frame_gen=body.get("frame_gen"),
                        auto_hdr=body.get("auto_hdr"),
                        deband=body.get("deband"),
                        ext_mirror=body.get("ext_mirror"),
                        spatial_audio=body.get("spatial_audio"),
                        head_tracking=body.get("head_tracking"),
                        haptics_mode=body.get("haptics_mode"),
                        haptics_strength=body.get("haptics_strength"),
                        perf_hud=body.get("perf_hud"),
                    )
                    self._send_json(200, res)
                else:
                    self._send_json(404, {"ok": False, "error": "unknown route"})
            except Exception as exc:
                self._send_json(400, {"ok": False, "error": str(exc)})

        def log_message(self, fmt, *args):
            pass

    class ReusableTCP(socketserver.ThreadingTCPServer):
        allow_reuse_address = True

    return ReusableTCP(("127.0.0.1", port), Handler)


def serve_web(port=18430, open_browser=False):
    with create_companion_server(port=port) as httpd:
        actual_port = httpd.server_address[1]
        url = f"http://127.0.0.1:{actual_port}/"
        print(f"MachBox Companion Web UI listening on {url}", flush=True)
        if open_browser:
            webbrowser.open(url)
        httpd.serve_forever()


def _select_store_game(games, query):
    q = (query or "").strip()
    if not q:
        raise ValueError("Pass --game <name-or-appid-.app>")
    if os.path.isdir(q) and q.rstrip(os.sep).endswith(".app"):
        return {"name": os.path.basename(q), "app_path": os.path.abspath(q), "cover_path": "", "compatible": True}
    ql = q.lower()
    exact = [g for g in games if g["app_id"].lower() == ql or g["name"].lower() == ql]
    cands = exact or [g for g in games if ql in g["name"].lower() or ql in g["app_id"].lower()]
    if not cands:
        raise LookupError(f"No matching game found for '{q}'")
    compat = [g for g in cands if g["compatible"]]
    return compat[0] if compat else cands[0]


def main(argv=None):
    ap = argparse.ArgumentParser(description="MacContainer cross-platform zero-Xcode companion")
    sub = ap.add_subparsers(dest="cmd")

    p_st = sub.add_parser("status", help="Query iPad LAN server status")
    p_st.add_argument("--ipad", required=True)

    p_sc = sub.add_parser("scan", help="Scan Steam and Epic/Heroic libraries")
    p_sc.add_argument("--store", choices=["all", "steam", "epic"], default="all")
    p_sc.add_argument("--extra-steam-dir", action="append", default=[])
    p_sc.add_argument("--extra-epic-dir", action="append", default=[])
    p_sc.add_argument("--compatible-only", action="store_true")
    p_sc.add_argument("--json", action="store_true")

    p_is = sub.add_parser("import-store", help="1-click pack & import a Steam/Epic game (zero Xcode)")
    p_is.add_argument("--ipad", default=None)
    p_is.add_argument("--game", required=True, help="Game name, AppID, or path to .app bundle")
    p_is.add_argument("--store", choices=["all", "steam", "epic"], default="all")
    p_is.add_argument("--extra-steam-dir", action="append", default=[])
    p_is.add_argument("--extra-epic-dir", action="append", default=[])
    p_is.add_argument("--shims-json", default=None)
    p_is.add_argument("--sdk-index", default=None)
    p_is.add_argument("--pack-only", action="store_true")
    p_is.add_argument("--out", default=None, help="Output .zip path or directory when --pack-only")
    p_is.add_argument("--allow-network", action="store_true")

    p_pz = sub.add_parser("push-zip", help="Upload a packaged .zip game archive to iPad")
    p_pz.add_argument("--ipad", required=True)
    p_pz.add_argument("zip_path")

    p_pd = sub.add_parser("push-dir", help="Zip a packaged game directory and upload to iPad")
    p_pd.add_argument("--ipad", required=True)
    p_pd.add_argument("game_dir")

    p_pp = sub.add_parser("pack-and-push", help="Zero-Xcode pack a macOS .app and push to iPad")
    p_pp.add_argument("--ipad", required=True)
    p_pp.add_argument("mac_app")
    p_pp.add_argument("--container", default=None)
    p_pp.add_argument("--shims-json", default=None)
    p_pp.add_argument("--unsigned", action="store_true")

    p_p12 = sub.add_parser("push-p12", help="Upload a .p12 signing identity to iPad")
    p_p12.add_argument("--ipad", required=True)
    p_p12.add_argument("p12_path")
    p_p12.add_argument("--password", default="")

    p_cfg = sub.add_parser("config", help="Update iPad graphics/HUD settings over LAN")
    p_cfg.add_argument("--ipad", required=True)
    p_cfg.add_argument("--upscale", choices=["off", "quality", "balanced", "performance"])
    p_cfg.add_argument("--sharpness", choices=["off", "low", "medium", "high"])
    p_cfg.add_argument("--auto-hdr", choices=["off", "nhdr", "pumbo", "bt2446a"])
    p_cfg.add_argument("--deband", choices=["off", "low", "medium"])
    p_cfg.add_argument("--frame-cap", choices=["0", "30", "60"])
    p_cfg.add_argument("--frame-gen", choices=["off", "2x"])
    p_cfg.add_argument("--spatial-audio", choices=["auto", "native", "off"])
    p_cfg.add_argument("--head-tracking", choices=["on", "off"])
    p_cfg.add_argument("--haptics-mode", choices=["auto", "native", "audio", "off"])
    p_cfg.add_argument("--haptics-strength", choices=["low", "medium", "high"])
    p_cfg.add_argument("--perf-hud", choices=["true", "false"])

    p_web = sub.add_parser("web", help="Launch local web companion UI")
    p_web.add_argument("--port", type=int, default=18430)
    p_web.add_argument("--open", action="store_true")

    args = ap.parse_args(argv)
    cmd = args.cmd or "web"

    if cmd == "status":
        print(json.dumps(get_status(args.ipad), indent=2, ensure_ascii=False))
    elif cmd == "scan":
        stores = ("steam", "epic") if args.store == "all" else (args.store,)
        games = store_discovery.discover_all_games(
            stores=stores,
            extra_steam_dirs=args.extra_steam_dir,
            extra_epic_dirs=args.extra_epic_dir,
        )
        if args.compatible_only:
            games = [g for g in games if g["compatible"]]
        if args.json:
            print(json.dumps(games, indent=2, ensure_ascii=False))
        else:
            for g in games:
                mark = "✓" if g["compatible"] else "✗"
                print(
                    f"[{g['store']:5s}] {mark} {g['compatibility']:12s} | "
                    f"{','.join(g['archs']) or '-':13s} | {_format_size(g['size_bytes']):8s} | "
                    f"{g['name']} (id={g['app_id']})"
                )
    elif cmd == "import-store":
        stores = ("steam", "epic") if args.store == "all" else (args.store,)
        games = store_discovery.discover_all_games(
            stores=stores,
            extra_steam_dirs=args.extra_steam_dir,
            extra_epic_dirs=args.extra_epic_dir,
        )
        game = _select_store_game(games, args.game)
        if not game.get("compatible"):
            raise RuntimeError(
                f"{game['name']} is not compatible with Apple Silicon arm64 "
                f"(compatibility={game.get('compatibility')}, archs={game.get('archs')})"
            )
        res = pack_and_import_app(
            game["app_path"],
            ipad_url=args.ipad,
            pack_only=args.pack_only,
            out_zip=args.out,
            cover_path=game.get("cover_path") or None,
            shims_json=args.shims_json,
            sdk_index=args.sdk_index,
            allow_network=args.allow_network,
        )
        print(json.dumps(res, indent=2, ensure_ascii=False))
    elif cmd == "push-zip":
        print(json.dumps(push_zip(args.ipad, args.zip_path), indent=2, ensure_ascii=False))
    elif cmd == "push-dir":
        print(json.dumps(push_dir(args.ipad, args.game_dir), indent=2, ensure_ascii=False))
    elif cmd == "pack-and-push":
        res = pack_and_import_app(
            args.mac_app,
            ipad_url=args.ipad,
            shims_json=args.shims_json,
            container=args.container,
        )
        print(json.dumps(res, indent=2, ensure_ascii=False))
    elif cmd == "push-p12":
        print(json.dumps(push_p12(args.ipad, args.p12_path, args.password), indent=2, ensure_ascii=False))
    elif cmd == "config":
        hud = None if args.perf_hud is None else (args.perf_hud == "true")
        ht = None if args.head_tracking is None else (args.head_tracking == "on")
        print(
            json.dumps(
                set_config(
                    args.ipad,
                    upscale=args.upscale,
                    sharpness=args.sharpness,
                    frame_cap=args.frame_cap,
                    frame_gen=args.frame_gen,
                    auto_hdr=args.auto_hdr,
                    deband=args.deband,
                    spatial_audio=args.spatial_audio,
                    head_tracking=ht,
                    haptics_mode=args.haptics_mode,
                    haptics_strength=args.haptics_strength,
                    perf_hud=hud,
                ),
                indent=2,
                ensure_ascii=False,
            )
        )
    else:
        port = getattr(args, "port", 18430)
        do_open = getattr(args, "open", False)
        serve_web(port=port, open_browser=do_open)


if __name__ == "__main__":
    main()

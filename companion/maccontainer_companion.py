#!/usr/bin/env python3
"""Cross-platform zero-Xcode LAN companion for MacContainer (macOS / Windows / Android)."""
import argparse
import http.client
import http.server
import json
import os
import shutil
import socketserver
import subprocess
import sys
import tempfile
import urllib.parse
import webbrowser
import zipfile


ALREADY_COMPRESSED_EXTS = {
    ".png", ".jpg", ".jpeg", ".webp", ".gif",
    ".mp4", ".mov", ".m4v", ".webm",
    ".ogg", ".mp3", ".aac", ".m4a", ".flac", ".bank",
    ".zip", ".7z", ".gz", ".bz2", ".xz",
    ".assets", ".resource", ".pak", ".ress",
}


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


def _stream_file_post(ipad_url, path, file_path, headers=None, timeout=1800, chunk_size=65536):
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
        with open(file_path, "rb") as f:
            while True:
                buf = f.read(chunk_size)
                if not buf:
                    break
                conn.send(buf)
        return _read_json_response(conn.getresponse())
    finally:
        conn.close()


def zip_game_dir(game_dir, zip_path):
    game_dir = os.path.abspath(game_dir)
    if not os.path.isdir(game_dir):
        raise FileNotFoundError(f"Game directory not found: {game_dir}")
    has_manifest = any(
        os.path.isfile(os.path.join(game_dir, fn))
        for fn in ("game_manifest.json", "manifest.json")
    )
    if not has_manifest:
        raise ValueError(f"Missing game_manifest.json or manifest.json in {game_dir}")

    os.makedirs(os.path.dirname(os.path.abspath(zip_path)), exist_ok=True)
    with zipfile.ZipFile(zip_path, "w", allowZip64=False) as zf:
        for root, dirs, files in os.walk(game_dir):
            dirs.sort()
            files.sort()
            for fn in files:
                if fn == ".DS_Store" or fn.startswith("._"):
                    continue
                full = os.path.join(root, fn)
                if os.path.islink(full):
                    continue
                rel = os.path.relpath(full, game_dir).replace(os.sep, "/")
                ext = os.path.splitext(fn)[1].lower()
                comp = zipfile.ZIP_STORED if ext in ALREADY_COMPRESSED_EXTS else zipfile.ZIP_DEFLATED
                zf.write(full, arcname=rel, compress_type=comp)
    return zip_path


def push_zip(ipad_url, zip_path, timeout=1800):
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
    )


def push_dir(ipad_url, game_dir, timeout=1800):
    game_dir = os.path.abspath(game_dir)
    base = os.path.basename(game_dir.rstrip(os.sep)) or "game"
    tmp_dir = tempfile.mkdtemp(prefix="mc_comp_zip_")
    try:
        zpath = os.path.join(tmp_dir, f"{base}.zip")
        zip_game_dir(game_dir, zpath)
        return push_zip(ipad_url, zpath, timeout=timeout)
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


def set_config(ipad_url, upscale=None, frame_cap=None, frame_gen=None, perf_hud=None, timeout=15):
    payload = {}
    if upscale is not None:
        payload["upscale"] = str(upscale)
    if frame_cap is not None:
        payload["frame_cap"] = str(frame_cap)
    if frame_gen is not None:
        payload["frame_gen"] = str(frame_gen)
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


def _web_dashboard_html():
    return """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title data-i18n="title">MacContainer Companion (Zero-Xcode)</title>
<style>
body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif;background:#0e1218;color:#eef3f8;margin:0;padding:20px;}
.wrap{max-width:780px;margin:0 auto;}
.card{background:#181e28;border:1px solid #2b3446;border-radius:14px;padding:18px;margin-bottom:16px;}
.head-row{display:flex;align-items:center;justify-content:space-between;gap:12px;}
.lang-btn{width:auto;margin:0;padding:6px 12px;font-size:12px;background:#263042;border:1px solid #3c4862;color:#dce6f5;}
.lang-btn:hover{background:#323d54;}
h1{font-size:21px;margin:0 0 6px;} h2{font-size:16px;margin:0 0 10px;color:#6de0d4;}
.muted{font-size:13px;color:#98a6bc;line-height:1.5;}
input,select,button{width:100%;box-sizing:border-box;padding:10px 12px;margin-top:8px;border-radius:10px;border:1px solid #323d52;background:#10151d;color:#fff;font-size:14px;}
button{background:#218c83;border:none;font-weight:600;cursor:pointer;} button:hover{background:#28a59b;}
.row{display:grid;grid-template-columns:1fr 1fr;gap:10px;}
pre{background:#090c11;border-radius:10px;padding:12px;font-size:12px;overflow:auto;color:#bfece7;}
</style></head><body><div class="wrap">
<div class="card">
  <div class="head-row">
    <h1 data-i18n="title">MacContainer Cross-Platform Companion</h1>
    <button class="lang-btn" id="langToggle" onclick="toggleLang()">中文 / EN</button>
  </div>
  <div class="muted" data-i18n="subtitle">Zero Xcode needed: push packed game folders, .zip archives, .p12 signing certs, and graphics presets directly from macOS / Windows / Android to your device's LAN import server.</div>
  <div class="row">
    <input id="ipad" data-i18n-ph="ipad_ph" placeholder="Device URL, e.g. 192.168.1.50:18420">
    <button onclick="checkStatus()" data-i18n="connect_btn">Connect & Query Status</button>
  </div>
  <pre id="status" data-i18n="not_connected">Not connected</pre>
</div>
<div class="card">
  <h2 data-i18n="g_title">Push Packed Game Directory or .zip</h2>
  <input id="gamePath" data-i18n-ph="g_ph" placeholder="Local path, e.g. D:\\Games\\my_game or /path/to/game.zip">
  <button onclick="pushPath()" data-i18n="g_btn">Zip & Push to Device</button>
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
  <h2 data-i18n="c_title">Remote Graphics & PerfHUD Presets</h2>
  <div class="row">
    <select id="upscale"><option value="off" data-i18n="u_off">Scale: Native</option><option value="quality">Quality 75%</option><option value="balanced">Balanced 67%</option><option value="performance">Performance 50%</option></select>
    <select id="frame_cap"><option value="0" data-i18n="fc_0">Frame Cap: Unlimited</option><option value="30">30 FPS</option><option value="60">60 FPS</option></select>
  </div>
  <div class="row">
    <select id="frame_gen"><option value="off" data-i18n="fg_off">Frame Gen: Off</option><option value="2x" data-i18n="fg_2x">Frame Gen: Optical Flow 2x</option></select>
    <select id="perf_hud"><option value="true" data-i18n="hud_on">PerfHUD: On</option><option value="false" data-i18n="hud_off">PerfHUD: Off</option></select>
  </div>
  <button onclick="applyCfg()" data-i18n="c_btn">Apply to Device</button>
  <div class="muted" id="cfgMsg"></div>
</div>
</div>
<script>
const I18N={
  zh:{title:'MacContainer 跨平台伴侣端',subtitle:'无需 Xcode：从 macOS / Windows / Android 本机直接将打包游戏目录、.zip、.p12 证书及画质设定无线推送到设备局域网导入服务。',
      ipad_ph:'设备地址，例如 192.168.1.50:18420',connect_btn:'连接并读取状态',not_connected:'未连接',
      g_title:'推送本机已打包游戏目录或 .zip 文件',g_ph:'本机绝对路径，如 D:\\\\Games\\\\my_game 或 /path/to/game.zip',g_btn:'一键打包并推送到设备',
      p_title:'推送 .p12 证书到设备',p_path:'本机 .p12 文件路径',p_pass:'证书密码（可留空）',p_btn:'推送证书',
      c_title:'远程设置画质与性能 HUD',u_off:'超分: 原生关闭',fc_0:'锁帧: 不限',fg_off:'插帧: 关闭',fg_2x:'插帧: 光流 2×',hud_on:'性能 HUD: 开启',hud_off:'性能 HUD: 关闭',c_btn:'应用到设备',
      pushing:'打包/传输中，请保持设备端 MacContainer 前台显示...',pushing_p12:'上传证书中...',btn:'English'},
  en:{title:'MacContainer Cross-Platform Companion',subtitle:'Zero Xcode needed: push packed game folders, .zip archives, .p12 signing certs, and graphics presets directly from macOS / Windows / Android to the device LAN import server.',
      ipad_ph:'Device URL, e.g. 192.168.1.50:18420',connect_btn:'Connect & Query Status',not_connected:'Not connected',
      g_title:'Push Packed Game Directory or .zip',g_ph:'Local path, e.g. D:\\\\Games\\\\my_game or /path/to/game.zip',g_btn:'Zip & Push to Device',
      p_title:'Push .p12 Certificate',p_path:'Path to local .p12 file',p_pass:'Certificate password (optional)',p_btn:'Push Certificate',
      c_title:'Remote Graphics & PerfHUD Presets',u_off:'Scale: Native',fc_0:'Frame Cap: Unlimited',fg_off:'Frame Gen: Off',fg_2x:'Frame Gen: Optical Flow 2x',hud_on:'PerfHUD: On',hud_off:'PerfHUD: Off',c_btn:'Apply to Device',
      pushing:'Packing / transferring, keep MacContainer open on your device...',pushing_p12:'Uploading certificate...',btn:'中文'}
};
let curLang=localStorage.getItem('mc_comp_lang')||((navigator.language||'en').toLowerCase().startsWith('zh')?'zh':'en');
function tr(k){return (I18N[curLang]&&I18N[curLang][k])||I18N.en[k]||k;}
function applyLang(){
  document.documentElement.lang=(curLang==='zh'?'zh-CN':'en');
  document.title=tr('title');
  document.querySelectorAll('[data-i18n]').forEach(el=>{el.textContent=tr(el.getAttribute('data-i18n'));});
  document.querySelectorAll('[data-i18n-ph]').forEach(el=>{el.placeholder=tr(el.getAttribute('data-i18n-ph'));});
  document.getElementById('langToggle').textContent=tr('btn');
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
async function pushPath(){
  const m = document.getElementById('pushMsg'); m.textContent = tr('pushing');
  const j = await api('/local/push-game', {ipad: ipadUrl(), path: document.getElementById('gamePath').value.trim()});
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
    frame_cap: document.getElementById('frame_cap').value,
    frame_gen: document.getElementById('frame_gen').value,
    perf_hud: document.getElementById('perf_hud').value === 'true'
  });
  document.getElementById('cfgMsg').textContent = JSON.stringify(j);
  checkStatus();
}
applyLang();
</script></body></html>"""


def serve_web(port=18430, open_browser=False):
    class Handler(http.server.BaseHTTPRequestHandler):
        def _send_json(self, code, obj):
            data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/" or self.path.startswith("/?"):
                html = _web_dashboard_html().encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.send_header("Content-Length", str(len(html)))
                self.end_headers()
                self.wfile.write(html)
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
                        frame_cap=body.get("frame_cap"),
                        frame_gen=body.get("frame_gen"),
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

    url = f"http://127.0.0.1:{port}/"
    print(f"MacContainer Companion Web UI listening on {url}")
    if open_browser:
        webbrowser.open(url)
    with ReusableTCP(("127.0.0.1", port), Handler) as httpd:
        httpd.serve_forever()


def main(argv=None):
    ap = argparse.ArgumentParser(description="MacContainer cross-platform zero-Xcode companion")
    sub = ap.add_subparsers(dest="cmd")

    p_st = sub.add_parser("status", help="Query iPad LAN server status")
    p_st.add_argument("--ipad", required=True)

    p_pz = sub.add_parser("push-zip", help="Upload a packaged .zip game archive to iPad")
    p_pz.add_argument("--ipad", required=True)
    p_pz.add_argument("zip_path")

    p_pd = sub.add_parser("push-dir", help="Zip a packaged game directory and upload to iPad")
    p_pd.add_argument("--ipad", required=True)
    p_pd.add_argument("game_dir")

    p_pp = sub.add_parser("pack-and-push", help="Run tools/pack_game.py on a macOS .app and push to iPad")
    p_pp.add_argument("--ipad", required=True)
    p_pp.add_argument("mac_app")
    p_pp.add_argument("--container", default=None)
    p_pp.add_argument("--unsigned", action="store_true")

    p_p12 = sub.add_parser("push-p12", help="Upload a .p12 signing identity to iPad")
    p_p12.add_argument("--ipad", required=True)
    p_p12.add_argument("p12_path")
    p_p12.add_argument("--password", default="")

    p_cfg = sub.add_parser("config", help="Update iPad graphics/HUD settings over LAN")
    p_cfg.add_argument("--ipad", required=True)
    p_cfg.add_argument("--upscale", choices=["off", "quality", "balanced", "performance"])
    p_cfg.add_argument("--frame-cap", choices=["0", "30", "60"])
    p_cfg.add_argument("--frame-gen", choices=["off", "2x"])
    p_cfg.add_argument("--perf-hud", choices=["true", "false"])

    p_web = sub.add_parser("web", help="Launch local web companion UI")
    p_web.add_argument("--port", type=int, default=18430)
    p_web.add_argument("--open", action="store_true")

    args = ap.parse_args(argv)
    cmd = args.cmd or "web"

    if cmd == "status":
        print(json.dumps(get_status(args.ipad), indent=2, ensure_ascii=False))
    elif cmd == "push-zip":
        print(json.dumps(push_zip(args.ipad, args.zip_path), indent=2, ensure_ascii=False))
    elif cmd == "push-dir":
        print(json.dumps(push_dir(args.ipad, args.game_dir), indent=2, ensure_ascii=False))
    elif cmd == "pack-and-push":
        pack_py = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "tools", "pack_game.py")
        if not os.path.isfile(pack_py):
            raise RuntimeError(f"pack_game.py not found at {pack_py}")
        tmp_out = tempfile.mkdtemp(prefix="mc_pack_out_")
        try:
            game_out = os.path.join(tmp_out, "packed_game")
            cmd_line = [sys.executable, pack_py, args.mac_app, game_out]
            if args.container:
                cmd_line.extend(["--container", args.container])
            if args.unsigned:
                cmd_line.append("--unsigned")
            subprocess.check_call(cmd_line)
            print(json.dumps(push_dir(args.ipad, game_out), indent=2, ensure_ascii=False))
        finally:
            shutil.rmtree(tmp_out, ignore_errors=True)
    elif cmd == "push-p12":
        print(json.dumps(push_p12(args.ipad, args.p12_path, args.password), indent=2, ensure_ascii=False))
    elif cmd == "config":
        hud = None if args.perf_hud is None else (args.perf_hud == "true")
        print(json.dumps(set_config(args.ipad, args.upscale, args.frame_cap, args.frame_gen, hud), indent=2, ensure_ascii=False))
    else:
        port = getattr(args, "port", 18430)
        do_open = getattr(args, "open", False)
        serve_web(port=port, open_browser=do_open)


if __name__ == "__main__":
    main()

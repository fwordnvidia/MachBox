#!/usr/bin/env python3
"""Free-account provisioning profile inspector & 7-day USB/LAN Auto-Resign scheduler.

Works cross-platform (macOS & Windows) using pure Python stdlib plist parsing for
.mobileprovision files, detecting IML (increased-memory-limit), remaining validity,
connected USB iOS devices, and executing resign/renewal via Xcode, Sideloadly, or
MacContainer LAN .p12 certificate sync.
"""
import importlib.util
import json
import os
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))

DEFAULT_CONFIG_PATH = os.path.join(os.path.expanduser("~"), ".maccontainer", "resign_config.json")


def default_resign_config():
    return {
        "enabled": True,
        "trigger_usb": True,
        "trigger_lan": True,
        "renew_threshold_hours": 48.0,
        "backend": "auto",  # auto | xcode | sideloadly | sidestore | lan_p12
        "profile_path": "",
        "p12_path": "",
        "bundle_id": "",
        "team_id": "",
        "identity": "",
        "udid": "",
        "ipa_path": "",
        "iphone_mode": False,
        "last_renew_at": 0,
        "last_status": "idle",
    }


def load_resign_config(path=None):
    p = os.path.abspath(path or DEFAULT_CONFIG_PATH)
    cfg = default_resign_config()
    if os.path.isfile(p):
        try:
            with open(p, "r", encoding="utf-8") as f:
                loaded = json.load(f)
            if isinstance(loaded, dict):
                for k in cfg:
                    if k in loaded:
                        cfg[k] = loaded[k]
        except (OSError, ValueError):
            pass
    return cfg


def save_resign_config(cfg, path=None):
    p = os.path.abspath(path or DEFAULT_CONFIG_PATH)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    merged = default_resign_config()
    if isinstance(cfg, dict):
        for k in merged:
            if k in cfg:
                merged[k] = cfg[k]
    with open(p, "w", encoding="utf-8") as f:
        json.dump(merged, f, indent=2, ensure_ascii=False)
    return merged


def inspect_mobileprovision(path, now_ts=None):
    """Parse CMS-wrapped .mobileprovision directly in pure Python (macOS & Windows)."""
    if not path or not os.path.isfile(path):
        return {"ok": False, "path": path or "", "error": "Profile file not found"}
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except OSError as exc:
        return {"ok": False, "path": path, "error": str(exc)}

    start = raw.find(b"<?xml")
    if start < 0:
        start = raw.find(b"<plist")
    end = raw.find(b"</plist>")
    if start < 0 or end < 0 or end < start:
        return {"ok": False, "path": path, "error": "Invalid .mobileprovision plist payload"}

    xml_bytes = raw[start : end + len(b"</plist>")]
    try:
        d = plistlib.loads(xml_bytes)
    except Exception as exc:
        return {"ok": False, "path": path, "error": f"Plist parse error: {exc}"}

    ents = d.get("Entitlements") or {}
    cdate = d.get("CreationDate")
    edate = d.get("ExpirationDate")
    now = float(now_ts if now_ts is not None else time.time())

    def _to_ts(dt):
        if isinstance(dt, datetime):
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return dt.timestamp()
        return 0.0

    c_ts = _to_ts(cdate)
    e_ts = _to_ts(edate)
    total_days = round((e_ts - c_ts) / 86400.0, 2) if (c_ts > 0 and e_ts > c_ts) else 0.0
    hours_rem = round((e_ts - now) / 3600.0, 2) if e_ts > 0 else 0.0
    expired = bool(e_ts > 0 and now >= e_ts)
    is_free = bool(total_days > 0.0 and total_days <= 14.0)

    team_ids = d.get("TeamIdentifier") or []
    team_id = str(team_ids[0]) if team_ids else str(ents.get("com.apple.developer.team-identifier") or "")
    has_iml = bool(ents.get("com.apple.developer.kernel.increased-memory-limit"))
    has_eva = bool(ents.get("com.apple.developer.kernel.extended-virtual-addressing"))

    return {
        "ok": True,
        "path": os.path.abspath(path),
        "name": str(d.get("Name") or ""),
        "uuid": str(d.get("UUID") or ""),
        "team_id": team_id,
        "team_name": str(d.get("TeamName") or ""),
        "app_id": str(ents.get("application-identifier") or ""),
        "creation_date": cdate.isoformat() if hasattr(cdate, "isoformat") else "",
        "expiration_date": edate.isoformat() if hasattr(edate, "isoformat") else "",
        "expiration_ts": e_ts,
        "total_days": total_days,
        "hours_remaining": hours_rem,
        "expired": expired,
        "is_free_account": is_free,
        "has_iml": has_iml,
        "has_eva": has_eva,
        "entitlement_keys": sorted(str(k) for k in ents.keys()),
        "device_count": len(d.get("ProvisionedDevices") or []),
    }


def _find_sideloadly():
    sys_name = platform.system()
    if sys_name == "Darwin":
        for p in ["/Applications/Sideloadly.app", os.path.expanduser("~/Applications/Sideloadly.app")]:
            if os.path.exists(p):
                return p
    elif sys_name == "Windows":
        local_app = os.environ.get("LOCALAPPDATA", "")
        prog_files = os.environ.get("ProgramFiles", r"C:\Program Files")
        prog_x86 = os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")
        for base in [local_app, prog_files, prog_x86]:
            if not base:
                continue
            for exe in ("Sideloadly.exe", "sideloadly.exe"):
                cand = os.path.join(base, "Sideloadly", exe)
                if os.path.isfile(cand):
                    return cand
    return shutil.which("sideloadly") or ""


def _clean_sub_env():
    env = dict(os.environ)
    env["NO_COLOR"] = "1"
    env["FORCE_COLOR"] = "0"
    env["TERM"] = "dumb"
    env["PYTHONUTF8"] = "1"
    return env


def _strip_ansi(text):
    return re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text or "")


def auto_detect_local_ipa(iphone_mode=False):
    names = ["MachBox-iPhone.ipa", "MachBox-iPad.ipa"] if iphone_mode else ["MachBox-iPad.ipa", "MachBox-iPhone.ipa"]
    dl_dir = os.path.join(os.path.expanduser("~"), ".maccontainer", "downloads")
    for base in (ROOT, os.path.join(ROOT, "dist"), dl_dir):
        if not os.path.isdir(base):
            continue
        for fn in names:
            p = os.path.join(base, fn)
            if os.path.isfile(p):
                return os.path.abspath(p)
    return ""


def detect_signing_backends():
    """Detect available signing / USB tools on macOS & Windows."""
    sys_name = platform.system()
    has_xcode = False
    if sys_name == "Darwin" and shutil.which("xcrun") and shutil.which("codesign"):
        r = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True)
        has_xcode = (r.returncode == 0)

    sideloadly_path = _find_sideloadly()
    idevice_id = shutil.which("idevice_id") or ""
    pymobile_bin = shutil.which("pymobiledevice3") or ""
    pymobile_mod = importlib.util.find_spec("pymobiledevice3") is not None

    return {
        "os": sys_name,
        "xcode": {"available": has_xcode},
        "sideloadly": {
            "available": bool(sideloadly_path),
            "path": sideloadly_path,
            "install_url": "https://sideloadly.io/",
        },
        "sidestore": {"install_url": "https://sidestore.io/"},
        "usb_tools": {
            "devicectl": bool(sys_name == "Darwin" and shutil.which("xcrun")),
            "idevice_id": bool(idevice_id),
            "pymobiledevice3": bool(pymobile_bin or pymobile_mod),
        },
    }


def _enrich_device_lockdown_info(dev, timeout=4):
    """Best-effort fetch of Bluetooth/Wi-Fi MAC addresses for NS2 controller host bonding."""
    udid = dev.get("udid") or ""
    if not udid or dev.get("bluetooth_address"):
        return dev
    env = _clean_sub_env()
    if importlib.util.find_spec("pymobiledevice3") is not None:
        try:
            r = subprocess.run(
                [sys.executable, "-m", "pymobiledevice3", "lockdown", "info", "--udid", udid],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                env=env,
                timeout=timeout,
            )
            if r.returncode == 0 and r.stdout.strip():
                info = json.loads(_strip_ansi(r.stdout))
                if isinstance(info, dict):
                    bt = str(info.get("BluetoothAddress") or "").strip().lower()
                    wf = str(info.get("WiFiAddress") or "").strip().lower()
                    if bt:
                        dev["bluetooth_address"] = bt
                    if wf:
                        dev["wifi_address"] = wf
                    if not dev.get("product_type") and info.get("ProductType"):
                        dev["product_type"] = str(info["ProductType"])
                    if not dev.get("ios_version") and info.get("ProductVersion"):
                        dev["ios_version"] = str(info["ProductVersion"])
                    return dev
        except (OSError, subprocess.TimeoutExpired, ValueError):
            pass
    if shutil.which("ideviceinfo"):
        try:
            r = subprocess.run(
                ["ideviceinfo", "-u", udid, "-k", "BluetoothAddress"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=timeout,
            )
            bt = r.stdout.strip().lower() if r.returncode == 0 else ""
            if bt and ":" in bt:
                dev["bluetooth_address"] = bt
        except (OSError, subprocess.TimeoutExpired):
            pass
    return dev


def discover_usb_devices(timeout=6):
    """List USB-connected iPhones/iPads using xcrun devicectl, idevice_id, or pymobiledevice3."""
    devices = []
    seen = set()

    if platform.system() == "Darwin" and shutil.which("xcrun"):
        try:
            r = subprocess.run(
                ["xcrun", "devicectl", "list", "devices", "--json-output", "-"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=timeout,
            )
            if r.returncode == 0 and r.stdout.strip():
                obj = json.loads(r.stdout)
                for item in (obj.get("result") or {}).get("devices") or []:
                    conn = item.get("connectionProperties") or {}
                    transport = str(conn.get("transportType") or "").lower()
                    hw = item.get("hardwareProperties") or {}
                    dev_props = item.get("deviceProperties") or {}
                    udid = str(hw.get("udid") or item.get("identifier") or "")
                    if not udid or udid in seen:
                        continue
                    is_usb = (transport in ("wired", "usb") or str(conn.get("pairingState") or "") == "paired")
                    if transport and transport != "wired":
                        continue
                    seen.add(udid)
                    devices.append({
                        "udid": udid,
                        "name": str(dev_props.get("name") or "iOS Device"),
                        "product_type": str(hw.get("productType") or ""),
                        "ios_version": str(dev_props.get("osVersionNumber") or ""),
                        "developer_mode": str(dev_props.get("developerModeStatus") or "unknown"),
                        "connection": "usb" if is_usb else transport or "wired",
                    })
        except (OSError, subprocess.TimeoutExpired, ValueError):
            pass

    if not devices and importlib.util.find_spec("pymobiledevice3") is not None:
        try:
            r = subprocess.run(
                [sys.executable, "-m", "pymobiledevice3", "usbmux", "list"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                env=_clean_sub_env(),
                timeout=timeout,
            )
            if r.returncode == 0 and r.stdout.strip():
                items = json.loads(_strip_ansi(r.stdout))
                if isinstance(items, list):
                    for item in items:
                        if not isinstance(item, dict):
                            continue
                        if str(item.get("ConnectionType") or "USB").upper() != "USB":
                            continue
                        udid = str(item.get("UniqueDeviceID") or item.get("Identifier") or "")
                        if not udid or udid in seen:
                            continue
                        seen.add(udid)
                        devices.append({
                            "udid": udid,
                            "name": str(item.get("DeviceName") or "iOS Device (USB)"),
                            "product_type": str(item.get("ProductType") or ""),
                            "ios_version": str(item.get("ProductVersion") or ""),
                            "developer_mode": "unknown",
                            "connection": "usb",
                        })
        except (OSError, subprocess.TimeoutExpired, ValueError):
            pass

    if not devices and shutil.which("idevice_id"):
        try:
            r = subprocess.run(
                ["idevice_id", "-l"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=timeout,
            )
            if r.returncode == 0:
                for line in r.stdout.splitlines():
                    u = line.strip()
                    if u and u not in seen:
                        seen.add(u)
                        devices.append({
                            "udid": u,
                            "name": "iOS Device (USB)",
                            "product_type": "",
                            "ios_version": "",
                            "developer_mode": "unknown",
                            "connection": "usb",
                        })
        except (OSError, subprocess.TimeoutExpired):
            pass

    for dev in devices:
        _enrich_device_lockdown_info(dev, timeout=min(4, timeout))

    return devices


def evaluate_resign_due(config, profile_info, usb_connected=False, lan_reachable=False, now_ts=None):
    """Pure decision helper for the 7-day USB + LAN Auto-Resign daemon."""
    if not config or not config.get("enabled", True):
        return {
            "due": False,
            "trigger": "none",
            "urgency": "disabled",
            "hours_remaining": profile_info.get("hours_remaining", 0.0) if profile_info else 0.0,
            "reason": "Auto-resign is disabled",
        }

    thresh = float(config.get("renew_threshold_hours", 48.0))
    now = float(now_ts if now_ts is not None else time.time())
    if not profile_info or not profile_info.get("ok"):
        # Sideloadly / Windows fallback: estimate remaining 7-day window from last_renew_at when present
        last_renew = float(config.get("last_renew_at") or 0.0)
        if last_renew > 0.0 and str(config.get("backend") or "auto").lower() in ("auto", "sideloadly"):
            hours = round(max(0.0, 168.0 - max(0.0, (now - last_renew) / 3600.0)), 2)
            expired = hours <= 0.0
            urgency = "expired" if expired else ("soon" if hours <= thresh else "ok")
            if not expired and hours > thresh:
                return {
                    "due": False,
                    "trigger": "none",
                    "urgency": "ok",
                    "hours_remaining": hours,
                    "reason": f"~{hours:.1f}h remaining since last renew (> {thresh:.0f}h threshold)",
                }
            last_prompt = float(config.get("last_prompt_at") or 0.0)
            if last_prompt > 0.0 and (now - last_prompt) < 6.0 * 3600.0:
                return {
                    "due": False,
                    "trigger": "none",
                    "urgency": urgency,
                    "hours_remaining": hours,
                    "reason": f"Sideloadly prompt recently opened (~{hours:.1f}h left; awaiting manual confirmation)",
                }
            if usb_connected and config.get("trigger_usb", True):
                return {
                    "due": True,
                    "trigger": "usb",
                    "urgency": urgency,
                    "hours_remaining": hours,
                    "reason": f"USB connected (~{hours:.1f}h left since last Sideloadly renew)",
                }
            if lan_reachable and config.get("trigger_lan", True):
                return {
                    "due": True,
                    "trigger": "lan",
                    "urgency": urgency,
                    "hours_remaining": hours,
                    "reason": f"Same-LAN device reachable (~{hours:.1f}h left since last renew)",
                }
        return {
            "due": False,
            "trigger": "none",
            "urgency": "no_profile",
            "hours_remaining": 0.0,
            "reason": "No .mobileprovision profile configured",
        }

    hours = float(profile_info.get("hours_remaining", 0.0))
    expired = bool(profile_info.get("expired") or hours <= 0.0)
    urgency = "expired" if expired else ("soon" if hours <= thresh else "ok")

    if not expired and hours > thresh:
        return {
            "due": False,
            "trigger": "none",
            "urgency": "ok",
            "hours_remaining": hours,
            "reason": f"{hours:.1f}h remaining (> {thresh:.0f}h threshold)",
        }

    if usb_connected and config.get("trigger_usb", True):
        return {
            "due": True,
            "trigger": "usb",
            "urgency": urgency,
            "hours_remaining": hours,
            "reason": f"USB connected with {hours:.1f}h remaining",
        }

    if lan_reachable and config.get("trigger_lan", True):
        return {
            "due": True,
            "trigger": "lan",
            "urgency": urgency,
            "hours_remaining": hours,
            "reason": f"Same-LAN device reachable with {hours:.1f}h remaining",
        }

    return {
        "due": False,
        "trigger": "none",
        "urgency": urgency,
        "hours_remaining": hours,
        "reason": f"Renewal needed ({hours:.1f}h left), waiting for USB or LAN device",
    }


def launch_sideloadly_with_ipa(ipa_path=""):
    """Launch Sideloadly UI (pre-loading the IPA when given)."""
    sl = _find_sideloadly()
    if not sl:
        return {"ok": False, "error": "Sideloadly is not installed", "install_url": "https://sideloadly.io/"}
    if not ipa_path:
        cfg = load_resign_config()
        ipa_path = auto_detect_local_ipa(iphone_mode=bool(cfg.get("iphone_mode")))
    ipa = os.path.abspath(ipa_path) if ipa_path and os.path.isfile(ipa_path) else ""
    try:
        if platform.system() == "Darwin":
            cmd = ["open", "-a", sl]
            if ipa:
                cmd.append(ipa)
            subprocess.Popen(cmd)
        else:
            cmd = [sl]
            if ipa:
                cmd.append(ipa)
            subprocess.Popen(cmd)
        return {"ok": True, "path": sl, "ipa": ipa}
    except OSError as exc:
        return {"ok": False, "error": str(exc)}


def install_ipa_usb(ipa_path, udid="", timeout=240):
    """Install a pre-signed .ipa/.app onto a USB-connected iOS device via devicectl or pymobiledevice3."""
    if not ipa_path or not os.path.exists(ipa_path):
        return {"ok": False, "error": f"IPA/app not found: {ipa_path}"}
    abs_ipa = os.path.abspath(ipa_path)
    if platform.system() == "Darwin" and shutil.which("xcrun") and udid:
        r = subprocess.run(
            ["xcrun", "devicectl", "device", "install", "app", "--device", udid, abs_ipa],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
        if r.returncode == 0:
            return {"ok": True, "tool": "devicectl", "udid": udid, "path": abs_ipa}
        return {"ok": False, "tool": "devicectl", "error": (r.stderr or r.stdout)[-1200:]}

    if importlib.util.find_spec("pymobiledevice3") is not None:
        cmd = [sys.executable, "-m", "pymobiledevice3", "apps", "install"]
        if udid:
            cmd += ["--udid", udid]
        cmd.append(abs_ipa)
        r = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            env=_clean_sub_env(),
            timeout=timeout,
        )
        if r.returncode == 0:
            return {"ok": True, "tool": "pymobiledevice3", "udid": udid, "path": abs_ipa}
        return {"ok": False, "tool": "pymobiledevice3", "error": (r.stderr or r.stdout)[-1200:]}

    return {"ok": False, "error": "No USB installer available (install pymobiledevice3 or Xcode)"}


def apply_resign_tick_result(cfg, res, now_ts=None):
    """Update resign config state after run_resign_action without polluting last_renew_at on failure or GUI-only launch."""
    if not isinstance(cfg, dict) or not isinstance(res, dict) or not res.get("acted"):
        return False
    now = int(now_ts if now_ts is not None else time.time())
    ok = bool(res.get("ok"))
    backend = str(res.get("backend") or "").lower()
    if ok:
        if backend == "sideloadly":
            cfg["last_prompt_at"] = now
            cfg["last_status"] = "sideloadly_launched"
        else:
            cfg["last_renew_at"] = now
            cfg.pop("last_prompt_at", None)
            cfg["last_status"] = "ok"
    else:
        cfg["last_status"] = str(res.get("error") or "failed")
    return True


def run_resign_action(cfg, ipad_url="", push_p12_fn=None, force=False, log_fn=None):
    """Execute certificate renewal or sync using the configured backend."""
    prof_path = cfg.get("profile_path") or ""
    pinfo = inspect_mobileprovision(prof_path) if prof_path else {"ok": False}
    usb_devs = discover_usb_devices()
    usb_ok = len(usb_devs) > 0
    lan_ok = bool(ipad_url)

    eval_res = evaluate_resign_due(cfg, pinfo, usb_connected=usb_ok, lan_reachable=lan_ok)
    if not force and not eval_res["due"]:
        return {"ok": True, "acted": False, "evaluation": eval_res, "profile": pinfo, "usb_devices": usb_devs}

    backends = detect_signing_backends()
    backend = str(cfg.get("backend") or "auto").lower()
    if backend == "auto":
        if backends["xcode"]["available"] and prof_path and cfg.get("bundle_id"):
            backend = "xcode"
        elif cfg.get("p12_path") and lan_ok and push_p12_fn:
            backend = "lan_p12"
        elif backends["sideloadly"]["available"]:
            backend = "sideloadly"

    if log_fn:
        log_fn(f"Running auto-resign backend={backend} trigger={eval_res['trigger']} usb={usb_ok} lan={lan_ok}")

    if backend == "xcode":
        team = cfg.get("team_id") or pinfo.get("team_id") or ""
        bid = cfg.get("bundle_id") or ""
        udid = cfg.get("udid") or (usb_devs[0]["udid"] if usb_devs else "")
        ident = cfg.get("identity") or ""
        if not (prof_path and bid and team and ident and udid):
            return {
                "ok": False,
                "acted": False,
                "error": "Xcode resign requires profile_path, bundle_id, team_id, identity, and USB udid",
                "evaluation": eval_res,
            }
        out_dir = os.path.join(os.path.expanduser("~"), ".maccontainer", "resign_build", bid)
        app_out = os.path.join(out_dir, "MacContainer.app")
        cmd = [
            sys.executable,
            os.path.join(ROOT, "tools", "build_container.py"),
            app_out,
            bid,
            "--profile", prof_path,
            "--team", team,
            "--identity", ident,
        ]
        if cfg.get("iphone_mode"):
            cmd.append("--iphone")
        r = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0:
            return {"ok": False, "acted": True, "backend": "xcode", "error": (r.stderr or r.stdout)[-1200:]}
        inst = install_ipa_usb(app_out, udid=udid)
        if not inst.get("ok"):
            return {"ok": False, "acted": True, "backend": "xcode", "error": inst.get("error", "USB install failed")}
        # Also sync matching .p12 to device over LAN if configured so guest .dylib signatures stay aligned
        p12_res = None
        if cfg.get("p12_path") and os.path.isfile(cfg["p12_path"]) and ipad_url and push_p12_fn:
            try:
                p12_res = push_p12_fn(ipad_url, cfg["p12_path"], "")
            except Exception as exc:
                p12_res = {"ok": False, "error": str(exc)}
        return {"ok": True, "acted": True, "backend": "xcode", "installed": True, "udid": udid, "p12_sync": p12_res}

    if backend == "sideloadly":
        ipa_path = cfg.get("ipa_path") or auto_detect_local_ipa(
            iphone_mode=bool(cfg.get("iphone_mode")) or any("iphone" in (d.get("product_type") or "").lower() for d in usb_devs)
        )
        sl_res = launch_sideloadly_with_ipa(ipa_path)
        return {"ok": sl_res.get("ok", False), "acted": True, "backend": "sideloadly", "detail": sl_res}

    if backend == "usb_ipa":
        ipa_path = cfg.get("ipa_path") or auto_detect_local_ipa(iphone_mode=bool(cfg.get("iphone_mode")))
        udid = cfg.get("udid") or (usb_devs[0]["udid"] if usb_devs else "")
        res = install_ipa_usb(ipa_path, udid=udid)
        return {"ok": bool(res.get("ok")), "acted": True, "backend": "usb_ipa", "detail": res, "error": res.get("error")}

    if backend == "lan_p12" and cfg.get("p12_path") and ipad_url and push_p12_fn:
        res = push_p12_fn(ipad_url, cfg["p12_path"], "")
        return {"ok": bool(res.get("ok")), "acted": True, "backend": "lan_p12", "detail": res}

    return {
        "ok": False,
        "acted": False,
        "backend": backend,
        "evaluation": eval_res,
        "error": "No actionable signing backend configured (configure Xcode profile, .p12, or Sideloadly)",
    }

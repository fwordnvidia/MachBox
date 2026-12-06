#!/usr/bin/env python3
"""Free-account provisioning profile inspector & 7-day USB/LAN Auto-Resign scheduler.

Works cross-platform (macOS & Windows) using pure Python stdlib plist parsing for
.mobileprovision files, detecting IML (increased-memory-limit), remaining validity,
connected USB iOS devices, and executing resign/renewal via Xcode, Sideloadly, or
MacContainer LAN .p12 certificate sync.
"""
import json
import os
import platform
import plistlib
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
            cand = os.path.join(base, "Sideloadly", "Sideloadly.exe")
            if os.path.isfile(cand):
                return cand
    return shutil.which("sideloadly") or ""


def detect_signing_backends():
    """Detect available signing / USB tools on macOS & Windows."""
    sys_name = platform.system()
    has_xcode = False
    if sys_name == "Darwin" and shutil.which("xcrun") and shutil.which("codesign"):
        r = subprocess.run(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], capture_output=True)
        has_xcode = (r.returncode == 0)

    sideloadly_path = _find_sideloadly()
    idevice_id = shutil.which("idevice_id") or ""
    pymobile = shutil.which("pymobiledevice3") or ""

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
            "pymobiledevice3": bool(pymobile),
        },
    }


def discover_usb_devices(timeout=4):
    """List USB-connected iPhones/iPads using xcrun devicectl, idevice_id, or pymobiledevice3."""
    devices = []
    seen = set()

    if platform.system() == "Darwin" and shutil.which("xcrun"):
        try:
            r = subprocess.run(
                ["xcrun", "devicectl", "list", "devices", "--json-output", "-"],
                capture_output=True,
                text=True,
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

    if not devices and shutil.which("idevice_id"):
        try:
            r = subprocess.run(["idevice_id", "-l"], capture_output=True, text=True, timeout=timeout)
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

    return devices


def evaluate_resign_due(config, profile_info, usb_connected=False, lan_reachable=False):
    """Pure decision helper for the 7-day USB + LAN Auto-Resign daemon."""
    if not config or not config.get("enabled", True):
        return {
            "due": False,
            "trigger": "none",
            "urgency": "disabled",
            "hours_remaining": profile_info.get("hours_remaining", 0.0) if profile_info else 0.0,
            "reason": "Auto-resign is disabled",
        }

    if not profile_info or not profile_info.get("ok"):
        return {
            "due": False,
            "trigger": "none",
            "urgency": "no_profile",
            "hours_remaining": 0.0,
            "reason": "No .mobileprovision profile configured",
        }

    hours = float(profile_info.get("hours_remaining", 0.0))
    thresh = float(config.get("renew_threshold_hours", 48.0))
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
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            return {"ok": False, "acted": True, "backend": "xcode", "error": (r.stderr or r.stdout)[-1200:]}
        inst = subprocess.run(
            ["xcrun", "devicectl", "device", "install", "app", "--device", udid, app_out],
            capture_output=True,
            text=True,
        )
        if inst.returncode != 0:
            return {"ok": False, "acted": True, "backend": "xcode", "error": (inst.stderr or inst.stdout)[-1200:]}
        # Also sync matching .p12 to device over LAN if configured so guest .dylib signatures stay aligned
        p12_res = None
        if cfg.get("p12_path") and os.path.isfile(cfg["p12_path"]) and ipad_url and push_p12_fn:
            try:
                p12_res = push_p12_fn(ipad_url, cfg["p12_path"], "")
            except Exception as exc:
                p12_res = {"ok": False, "error": str(exc)}
        return {"ok": True, "acted": True, "backend": "xcode", "installed": True, "udid": udid, "p12_sync": p12_res}

    if backend == "sideloadly":
        sl_res = launch_sideloadly_with_ipa(cfg.get("ipa_path") or "")
        return {"ok": sl_res.get("ok", False), "acted": True, "backend": "sideloadly", "detail": sl_res}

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

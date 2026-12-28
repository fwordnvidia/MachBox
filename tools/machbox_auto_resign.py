#!/usr/bin/env python3
"""MachBox Dual-Account Weekly LAN Wireless Auto-Resign Daemon.

Features:
- Reversed dual-account Personal Team quota routing (tools/signing_targets.json):
    * kurosaki (KJQFM9Q4R2): iPad Pro 11" M2 (MachBox) + Apple TV 4K (Freedom Player)
    * iphone_new (HKB7798C37): iPhone Air (MachBox, S2Arm, and default new iPhone apps)
- VPN-immune home LAN detection using physical en* default routes from netstat + ARP MAC
  (never relies solely on Wi-Fi SSID because Mac mini uses wired Ethernet + utun VPN).
- CMS .mobileprovision ExpirationDate parsing; triggers renewal when remaining <= 84h (3.5d)
  or when the team's 40-hex certificate SHA-1 rotates.
- Active-process deferral guard: skips wireless overwrite when the target app is running and
  profile has > 12h remaining (unless --force).
- Skips 300MB runner dylib re-upload on routine weekly renewals when cert SHA-1 is unchanged.
- Zero-sudo user-level launchd agent (gui/$(id -u), StartInterval=1800, RunAtLoad=true).
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path
from typing import Any, Optional

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parent
DEFAULT_CONFIG = HERE / "signing_targets.json"
DEFAULT_STATE = Path.home() / ".local" / "share" / "machbox" / "auto_resign_state.json"
DEFAULT_LOG = Path.home() / "Library" / "Logs" / "MachBox" / "auto_resign.log"
AGENT_LABEL = "com.kurosaki.machbox.autoresign"
AGENT_PLIST = Path.home() / "Library" / "LaunchAgents" / f"{AGENT_LABEL}.plist"
PROFILE_CACHE_DIR = Path("/tmp/machbox_autoresign_profiles")
XCODEGEN_BIN = "/Volumes/2tb（游戏）/kurosaki/.local/xcodegen-pkg/xcodegen/bin"
DEFAULT_DEVELOPER_DIR = "/Applications/Xcode.app/Contents/Developer"
REAUTH_NOTIFY_COOLDOWN_SEC = 6 * 3600

FREE_TEAM_ALLOWED_ENTITLEMENTS = frozenset({
    "application-identifier",
    "com.apple.developer.team-identifier",
    "get-task-allow",
    "com.apple.developer.kernel.increased-memory-limit",
    "com.apple.developer.kernel.extended-virtual-addressing",
})


class XcodeReauthRequiredError(RuntimeError):
    """Raised when Xcode / provisioning fails because the Apple ID session needs re-login."""

    def __init__(self, team_id: str, message: str):
        super().__init__(message)
        self.team_id = team_id


def is_xcode_reauth_error(text: str) -> bool:
    if not text:
        return False
    low = text.lower()
    markers = (
        "dvtdeveloperaccountcredentialserror",
        "missing xcode-username",
        "authentication failed",
        "your session has expired",
        "failed to log in",
        "no signing certificate",
        "account credentials",
        "no accounts",
        "add a new account",
    )
    return any(m in low for m in markers)


def maybe_notify_reauth_needed(team_id: str, state: dict[str, Any], now_ts: Optional[float] = None) -> bool:
    """Rate-limited macOS notification (6h cooldown) when Xcode requires Apple ID re-auth."""
    now = now_ts if now_ts is not None else datetime.datetime.now(datetime.timezone.utc).timestamp()
    reauth_map = state.setdefault("reauth_needed", {})
    rec = reauth_map.get(team_id) or {}
    last_notified = float(rec.get("last_notified_ts") or 0.0)
    if last_notified > 0.0 and (now - last_notified) < REAUTH_NOTIFY_COOLDOWN_SEC:
        return False
    rec["last_notified_ts"] = now
    reauth_map[team_id] = rec
    try:
        msg = f"Team {team_id} 需要重新在 Xcode → Settings → Accounts 登录以继续自动续签"
        subprocess.run(
            [
                "osascript",
                "-e",
                f'display notification "{msg}" with title "MachBox Auto-Resign"',
            ],
            capture_output=True,
            timeout=5,
        )
    except Exception:
        pass
    return True


def sanitize_free_team_entitlements(
    raw_ent: dict[str, Any],
    team_id: str,
    bundle_id: str,
) -> dict[str, Any]:
    """Keep only free Personal Team-safe entitlements and normalize team/app identifiers."""
    out: dict[str, Any] = {}
    for k, v in (raw_ent or {}).items():
        if k in FREE_TEAM_ALLOWED_ENTITLEMENTS:
            if k in (
                "com.apple.developer.kernel.increased-memory-limit",
                "com.apple.developer.kernel.extended-virtual-addressing",
            ) and not bool(v):
                continue
            out[k] = v
    if team_id and bundle_id:
        out["application-identifier"] = f"{team_id}.{bundle_id}"
        out["com.apple.developer.team-identifier"] = team_id
    elif "application-identifier" not in out and raw_ent.get("application-identifier"):
        out["application-identifier"] = raw_ent["application-identifier"]
    if "get-task-allow" not in out:
        out["get-task-allow"] = True
    return out


def log(msg: str, log_path: Optional[Path] = DEFAULT_LOG) -> None:
    ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"[{ts}] {msg}"
    print(line, flush=True)
    if log_path is not None:
        try:
            if log_path.exists():
                try:
                    st_out = os.fstat(sys.stdout.fileno())
                    st_log = log_path.stat()
                    if st_out.st_dev == st_log.st_dev and st_out.st_ino == st_log.st_ino:
                        return
                except Exception:
                    pass
            log_path.parent.mkdir(parents=True, exist_ok=True)
            with log_path.open("a", encoding="utf-8") as f:
                f.write(line + "\n")
        except OSError:
            pass


def load_json(path: str | Path, default: Any = None) -> Any:
    p = Path(path)
    if not p.is_file():
        return default
    try:
        return json.loads(p.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def save_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(f".tmp.{os.getpid()}")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def parse_physical_gateways(netstat_out: str) -> list[dict[str, str]]:
    """Extract default IPv4 gateways bound to physical en* interfaces (ignoring utun* VPN)."""
    out: list[dict[str, str]] = []
    seen: set[tuple[str, str]] = set()
    for raw in netstat_out.splitlines():
        parts = raw.split()
        if len(parts) < 4 or parts[0] != "default":
            continue
        gw, iface = parts[1], parts[3]
        if not iface.startswith("en"):
            continue
        if not re.match(r"^\d+\.\d+\.\d+\.\d+$", gw):
            continue
        key = (iface, gw)
        if key not in seen:
            seen.add(key)
            out.append({"interface": iface, "gateway_ip": gw})
    return out


def parse_arp_mac(arp_out: str, gw_ip: str) -> str:
    """Return normalized lowercase MAC address for gw_ip from `arp -n` output."""
    for raw in arp_out.splitlines():
        if f"({gw_ip})" in raw:
            m = re.search(r"\bat\s+([0-9a-fA-F:]{11,17})\b", raw)
            if m:
                return ":".join(part.zfill(2).lower() for part in m.group(1).split(":"))
    return ""


def parse_eui64_mac_from_summary(summary_out: str, gw_ip: str) -> str:
    """Fallback for macOS when ARP table omits router under utun VPN: derive MAC from RA EUI-64."""
    if f"Router : {gw_ip}" not in summary_out and f"{{{gw_ip}}}" not in summary_out:
        return ""
    m = re.search(r"from\s+fe80::([0-9a-fA-F:]+)", summary_out)
    if not m:
        return ""
    parts = [p.zfill(4) for p in m.group(1).split(":") if p]
    if len(parts) != 4 or parts[1][2:4].lower() != "ff" or parts[2][0:2].lower() != "fe":
        return ""
    b0 = int(parts[0][0:2], 16) ^ 0x02
    b1 = int(parts[0][2:4], 16)
    b2 = int(parts[1][0:2], 16)
    b3 = int(parts[2][2:4], 16)
    b4 = int(parts[3][0:2], 16)
    b5 = int(parts[3][2:4], 16)
    return f"{b0:02x}:{b1:02x}:{b2:02x}:{b3:02x}:{b4:02x}:{b5:02x}"


def detect_home_lan(expected_ip: str = "", expected_mac: str = "") -> dict[str, Any]:
    """Detect whether the host Mac is connected to the configured home LAN (wired or Wi-Fi)."""
    netstat_bin = "/usr/sbin/netstat" if os.path.exists("/usr/sbin/netstat") else "netstat"
    arp_bin = "/usr/sbin/arp" if os.path.exists("/usr/sbin/arp") else "arp"
    ping_bin = "/sbin/ping" if os.path.exists("/sbin/ping") else "ping"
    ipcfg_bin = "/usr/sbin/ipconfig" if os.path.exists("/usr/sbin/ipconfig") else "ipconfig"
    try:
        ns = subprocess.check_output([netstat_bin, "-rn", "-f", "inet"], text=True, timeout=5)
    except Exception as exc:
        return {"ok": False, "reason": f"netstat_error:{exc}", "gateways": []}
    gws = parse_physical_gateways(ns)
    exp_mac_norm = expected_mac.strip().lower()
    if exp_mac_norm:
        exp_mac_norm = ":".join(part.zfill(2) for part in exp_mac_norm.split(":"))
    enriched: list[dict[str, str]] = []
    matched = False
    for g in gws:
        mac = ""
        try:
            arp_res = subprocess.run([arp_bin, "-an"], capture_output=True, text=True, timeout=5)
            mac = parse_arp_mac(arp_res.stdout, g["gateway_ip"])
            if not mac and (not expected_ip or g["gateway_ip"] == expected_ip):
                subprocess.run([ping_bin, "-b", g["interface"], "-c", "1", "-t", "1", g["gateway_ip"]], capture_output=True, timeout=3)
                arp_res2 = subprocess.run([arp_bin, "-an"], capture_output=True, text=True, timeout=5)
                mac = parse_arp_mac(arp_res2.stdout, g["gateway_ip"])
            if not mac:
                sum_res = subprocess.run([ipcfg_bin, "getsummary", g["interface"]], capture_output=True, text=True, timeout=5)
                mac = parse_eui64_mac_from_summary(sum_res.stdout, g["gateway_ip"])
        except Exception:
            mac = ""
        item = {**g, "gateway_mac": mac}
        enriched.append(item)
        ip_ok = (not expected_ip) or (g["gateway_ip"] == expected_ip)
        mac_ok = (not exp_mac_norm) or (mac == exp_mac_norm)
        if ip_ok and mac_ok:
            matched = True
    if not expected_ip and not exp_mac_norm and enriched:
        matched = True
    return {
        "ok": matched,
        "expected_ip": expected_ip,
        "expected_mac": exp_mac_norm,
        "gateways": enriched,
        "reason": "matched" if matched else "gateway_mismatch",
    }


def resolve_default_team_for_device(device_class: str, config: dict[str, Any]) -> Optional[dict[str, Any]]:
    """Route ipad/appletv -> kurosaki (KJQFM9Q4R2); iphone -> iphone_new (HKB7798C37)."""
    dc = (device_class or "").strip().lower()
    teams = config.get("teams") or {}
    for key, info in teams.items():
        defaults = [d.lower() for d in (info.get("default_for_devices") or [])]
        if dc in defaults:
            return {"team_key": key, **info}
    return None


def discover_signing_identities() -> dict[str, Any]:
    """Enumerate valid codesigning SHA-1 identities and Xcode Personal Teams."""
    by_team: dict[str, list[dict[str, str]]] = {}
    all_valid: list[dict[str, str]] = []
    try:
        ident_out = subprocess.check_output(
            ["security", "find-identity", "-v", "-p", "codesigning"], text=True, timeout=10
        )
        valid_sha1s = set(re.findall(r"\b([0-9A-F]{40})\b", ident_out))
    except Exception:
        valid_sha1s = set()

    if valid_sha1s:
        try:
            pem_out = subprocess.check_output(
                ["security", "find-certificate", "-a", "-Z", "-p"], text=True, timeout=10
            )
            for blk in re.split(r"(?=SHA-1 hash: )", pem_out):
                m_sha = re.search(r"SHA-1 hash:\s*([0-9A-F]{40})", blk)
                m_pem = re.search(
                    r"(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)", blk, re.S
                )
                if not m_sha or not m_pem or m_sha.group(1) not in valid_sha1s:
                    continue
                sha1 = m_sha.group(1)
                subj = subprocess.check_output(
                    ["openssl", "x509", "-noout", "-subject"],
                    input=m_pem.group(1),
                    text=True,
                    timeout=5,
                )
                m_ou = re.search(r"OU\s*=\s*([A-Z0-9]{10})", subj)
                m_cn = re.search(r"CN\s*=\s*([^,\n/]+)", subj)
                team_id = m_ou.group(1) if m_ou else ""
                cn_full = m_cn.group(1).strip() if m_cn else sha1
                m_tag = re.search(r"\(([A-Z0-9]{10})\)", cn_full)
                presign_cn = m_tag.group(1) if m_tag else cn_full
                rec = {"sha1": sha1, "team_id": team_id, "cn": cn_full, "presign_cn": presign_cn}
                all_valid.append(rec)
                if team_id:
                    by_team.setdefault(team_id, []).append(rec)
        except Exception:
            pass

    xcode_teams: dict[str, dict[str, Any]] = {}
    try:
        raw = subprocess.check_output(
            ["defaults", "export", "com.apple.dt.Xcode", "-"], timeout=5
        )
        pl = plistlib.loads(raw)
        team_map = pl.get("IDEProvisioningTeamByIdentifier") or {}
        for _, entries in team_map.items():
            if isinstance(entries, list):
                for ent in entries:
                    tid = ent.get("teamID")
                    if tid:
                        xcode_teams[tid] = {
                            "team_id": tid,
                            "team_name": ent.get("teamName", ""),
                            "is_free": bool(ent.get("isFreeProvisioningTeam", False)),
                        }
    except Exception:
        pass

    return {"valid_identities": all_valid, "by_team": by_team, "xcode_teams": xcode_teams}


def _extract_plist_from_profile_bytes(raw: bytes) -> dict[str, Any]:
    start = raw.find(b"<?xml")
    end = raw.find(b"</plist>")
    if start < 0 or end < 0:
        raise ValueError("plist payload not found in mobileprovision")
    return plistlib.loads(raw[start : end + len(b"</plist>")])


def inspect_profile(path: str | Path, now_ts: Optional[float] = None) -> dict[str, Any]:
    """Parse a .mobileprovision via `security cms -D -i` (with XML fallback for unit tests)."""
    p = Path(path)
    if not p.is_file():
        return {"ok": False, "path": str(p), "reason": "missing"}
    pl: Optional[dict[str, Any]] = None
    try:
        cms_out = subprocess.check_output(
            ["security", "cms", "-D", "-i", str(p)], stderr=subprocess.DEVNULL, timeout=10
        )
        pl = plistlib.loads(cms_out)
    except Exception:
        try:
            pl = _extract_plist_from_profile_bytes(p.read_bytes())
        except Exception as exc:
            return {"ok": False, "path": str(p), "reason": f"parse_error:{exc}"}

    now_dt = (
        datetime.datetime.fromtimestamp(now_ts, tz=datetime.timezone.utc)
        if now_ts is not None
        else datetime.datetime.now(datetime.timezone.utc)
    )
    exp = pl.get("ExpirationDate")
    if isinstance(exp, datetime.datetime) and exp.tzinfo is None:
        exp = exp.replace(tzinfo=datetime.timezone.utc)
    hours_rem = (exp - now_dt).total_seconds() / 3600.0 if isinstance(exp, datetime.datetime) else -1.0
    certs = [hashlib.sha1(c).hexdigest().upper() for c in (pl.get("DeveloperCertificates") or [])]
    ent = pl.get("Entitlements") or {}
    teams = pl.get("TeamIdentifier") or []
    return {
        "ok": True,
        "path": str(p),
        "name": pl.get("Name", ""),
        "uuid": pl.get("UUID", ""),
        "team_id": teams[0] if teams else "",
        "app_id": ent.get("application-identifier", ""),
        "has_iml": bool(ent.get("com.apple.developer.kernel.increased-memory-limit", False)),
        "provisioned_devices": list(pl.get("ProvisionedDevices") or []),
        "cert_sha1s": certs,
        "expiration": exp.isoformat() if isinstance(exp, datetime.datetime) else "",
        "hours_remaining": round(hours_rem, 2),
        "expired": hours_rem <= 0.0,
    }


def list_online_devices(timeout: int = 15) -> dict[str, dict[str, Any]]:
    """Return map of UDID -> metadata for physical devices via devicectl JSON."""
    proc = subprocess.run(
        ["xcrun", "devicectl", "list", "devices", "--json-output", "-", "--timeout", str(timeout)],
        capture_output=True,
        text=True,
        timeout=timeout + 10,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"devicectl list devices failed ({proc.returncode}): {proc.stderr.strip()}")
    data = json.loads(proc.stdout)
    out: dict[str, dict[str, Any]] = {}
    for dev in (data.get("result") or {}).get("devices") or []:
        hw = dev.get("hardwareProperties") or {}
        if hw.get("reality") != "physical":
            continue
        udid = hw.get("udid")
        if not udid:
            continue
        cp = dev.get("connectionProperties") or {}
        dp = dev.get("deviceProperties") or {}
        pairing = cp.get("pairingState") or ""
        transport = cp.get("transportType") or ""
        tunnel = cp.get("tunnelState") or ""
        # Physical devices show available (paired) over localNetwork or connected over wired/tunnel.
        reachable = (pairing == "paired") and (
            tunnel in ("connected", "available") or transport in ("wired", "localNetwork")
        )
        out[udid] = {
            "udid": udid,
            "name": dp.get("name") or udid,
            "platform": hw.get("platform") or "",
            "product_type": hw.get("productType") or "",
            "pairing_state": pairing,
            "transport_type": transport,
            "tunnel_state": tunnel,
            "reachable": reachable,
        }
    return out


def is_device_locked(udid: str, timeout: int = 10) -> bool:
    """Return True when devicectl reports passcodeRequired=True for the device."""
    try:
        proc = subprocess.run(
            ["xcrun", "devicectl", "device", "info", "lockState", "--device", udid, "--json-output", "-"],
            capture_output=True,
            text=True,
            timeout=timeout + 5,
        )
        if proc.returncode != 0:
            return False
        raw = proc.stdout
        idx = raw.find("{")
        if idx < 0:
            return False
        data = json.loads(raw[idx:])
        result = data.get("result") or {}
        return bool(result.get("passcodeRequired", False))
    except Exception:
        return False


def is_target_process_running(udid: str, process_match: str, timeout: int = 15) -> bool:
    if not process_match:
        return False
    if is_device_locked(udid, timeout=min(timeout, 10)):
        return False
    try:
        proc = subprocess.run(
            ["xcrun", "devicectl", "device", "info", "processes", "--device", udid, "--timeout", str(timeout)],
            capture_output=True,
            text=True,
            timeout=timeout + 10,
        )
        if proc.returncode != 0:
            return False
        pat = process_match.lower()
        for line in proc.stdout.splitlines():
            if pat in line.lower():
                return True
        return False
    except Exception:
        return False


def evaluate_target_action(
    target: dict[str, Any],
    profile_info: Optional[dict[str, Any]],
    cert_sha1: Optional[str],
    prev_state: Optional[dict[str, Any]],
    process_running: bool,
    force: bool = False,
    threshold_hours: float = 84.0,
    active_defer_min_hours: float = 12.0,
) -> dict[str, Any]:
    """Decide renew / defer_active / skip_fresh / blocked_no_cert and whether dylibs need resign."""
    if not cert_sha1:
        return {
            "action": "blocked_no_cert",
            "reason": f"no valid codesigning cert in Keychain for team {target.get('team_id')}",
            "need_dylib_resign": False,
        }

    prev_sha1 = (prev_state or {}).get("last_cert_sha1") or ""
    cert_rotated = bool(prev_sha1 and prev_sha1 != cert_sha1) or (
        bool(profile_info and profile_info.get("ok"))
        and cert_sha1 not in (profile_info.get("cert_sha1s") or [])
    )
    need_dylib_resign = bool(target.get("runner_dylibs")) and (
        cert_rotated or (not prev_sha1 and not force)
    )
    if target.get("runner_dylibs") and prev_sha1 == cert_sha1:
        need_dylib_resign = False

    if force:
        return {
            "action": "renew",
            "reason": "forced",
            "need_dylib_resign": bool(target.get("runner_dylibs")) and (prev_sha1 != cert_sha1),
        }

    if not profile_info or not profile_info.get("ok"):
        return {
            "action": "renew",
            "reason": "profile_missing_or_invalid",
            "need_dylib_resign": bool(target.get("runner_dylibs")) and (prev_sha1 != cert_sha1),
        }

    hrs = float(profile_info.get("hours_remaining", -1.0))
    if cert_rotated:
        return {
            "action": "renew",
            "reason": f"cert_rotated ({prev_sha1[:8]}->{cert_sha1[:8]})",
            "need_dylib_resign": bool(target.get("runner_dylibs")),
        }
    if hrs > threshold_hours:
        return {
            "action": "skip_fresh",
            "reason": f"fresh ({hrs:.1f}h > {threshold_hours:.1f}h)",
            "need_dylib_resign": False,
        }
    if process_running and hrs > active_defer_min_hours:
        return {
            "action": "defer_active",
            "reason": f"active_process ({target.get('process_match')}) with {hrs:.1f}h > {active_defer_min_hours:.1f}h left",
            "need_dylib_resign": False,
        }
    return {
        "action": "renew",
        "reason": f"due ({hrs:.1f}h <= {threshold_hours:.1f}h)",
        "need_dylib_resign": need_dylib_resign,
    }


def find_cached_profile(
    target: dict[str, Any],
    cert_sha1: Optional[str] = None,
    search_dirs: Optional[list[Path]] = None,
) -> Optional[Path]:
    udid = target["udid"]
    team = target["team_id"]
    bid = target["bundle_id"]
    exact_candidates = [
        PROFILE_CACHE_DIR / "profiles" / f"{team}_{udid}_{bid}.mobileprovision",
        Path(f"/tmp/machbox_ipad_profiles/profiles/{bid}.mobileprovision"),
        Path(f"/tmp/machbox_iphone_profiles_{team}/profiles/{team}_{udid}_{bid}.mobileprovision"),
    ]
    scan_dirs = search_dirs if search_dirs is not None else [
        PROFILE_CACHE_DIR / "profiles",
        Path.home() / "Library" / "Developer" / "Xcode" / "UserData" / "Provisioning Profiles",
        Path.home() / "Library" / "MobileDevice" / "Provisioning Profiles",
    ]
    seen: set[Path] = set()
    best: Optional[tuple[float, Path]] = None
    want_exact_app_id = f"{team}.{bid}"
    want_wildcard_app_id = f"{team}.*"

    all_paths: list[Path] = []
    for c in exact_candidates:
        if search_dirs is None and c.is_file():
            all_paths.append(c)
    for d in scan_dirs:
        if not d.is_dir():
            continue
        for p in sorted(d.glob("*.mobileprovision")):
            all_paths.append(p)

    for p in all_paths:
        rp = p.resolve()
        if rp in seen or not p.is_file():
            continue
        seen.add(rp)
        info = inspect_profile(p)
        if not info.get("ok"):
            continue
        if info.get("team_id") != team:
            continue
        if udid not in (info.get("provisioned_devices") or []):
            continue
        app_id = info.get("app_id") or ""
        if app_id not in (want_exact_app_id, want_wildcard_app_id):
            continue
        if cert_sha1 and cert_sha1.upper() not in [c.upper() for c in (info.get("cert_sha1s") or [])]:
            continue
        hrs = float(info.get("hours_remaining", -1.0))
        # Prefer exact app-id match slightly over wildcard when hours are comparable
        score = hrs + (0.01 if app_id == want_exact_app_id else 0.0)
        if best is None or score > best[0]:
            best = (score, p)

    if best is not None:
        return best[1]
    if search_dirs is None:
        for c in exact_candidates:
            if c.is_file():
                return c
    return None


def _env_with_xcodegen() -> dict[str, str]:
    env = os.environ.copy()
    env["PATH"] = f"{XCODEGEN_BIN}:{env.get('PATH', '')}"
    env.setdefault("DEVELOPER_DIR", DEFAULT_DEVELOPER_DIR)
    return env


def _refresh_profile(team: str, udid: str, bid: str, platform: str, entitlements: list[str], no_iml: bool) -> Path:
    env = _env_with_xcodegen()
    env["T"] = str(PROFILE_CACHE_DIR)
    env["UDID"] = udid
    env["TEAM"] = team
    env["PLATFORM"] = platform
    env["NO_IML"] = "1" if no_iml else "0"
    cmd = ["bash", str(HERE / "make_profile.sh"), bid, *entitlements]
    r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        combined = f"{r.stdout}\n{r.stderr}"
        if is_xcode_reauth_error(combined):
            raise XcodeReauthRequiredError(team, f"make_profile.sh auth required for {bid} ({team}): {combined.strip()}")
        raise RuntimeError(f"make_profile.sh failed for {bid}: {combined}")
    out = PROFILE_CACHE_DIR / "profiles" / f"{team}_{udid}_{bid}.mobileprovision"
    if not out.is_file():
        raise RuntimeError(f"expected profile not produced: {out}")
    return out


def _refresh_profile_or_cached(
    *,
    tid: str,
    target: dict[str, Any],
    team: str,
    udid: str,
    bid: str,
    platform: str,
    entitlements: list[str],
    no_iml: bool,
    cert_sha1: str,
    allow_cached_profile_on_reauth: bool,
) -> tuple[Path, bool]:
    """Refresh provisioning profile; optionally fall back to a cached profile (>1.0h left) on reauth error."""
    try:
        prof = _refresh_profile(
            team=team,
            udid=udid,
            bid=bid,
            platform=platform,
            entitlements=entitlements,
            no_iml=no_iml,
        )
        return prof, False
    except XcodeReauthRequiredError as exc:
        if not allow_cached_profile_on_reauth:
            raise
        lookup_target = {**target, "team_id": team, "udid": udid, "bundle_id": bid}
        fallback_prof = find_cached_profile(lookup_target, cert_sha1=cert_sha1)
        fallback_info = inspect_profile(fallback_prof) if fallback_prof is not None else None
        hrs_rem = (
            float(fallback_info.get("hours_remaining", -1.0))
            if (fallback_info and fallback_info.get("ok"))
            else -1.0
        )
        team_ok = True
        cert_ok = True
        if fallback_info and fallback_info.get("ok"):
            if fallback_info.get("team_id") and fallback_info.get("team_id") != team:
                team_ok = False
            info_certs = fallback_info.get("cert_sha1s") or []
            if cert_sha1 and info_certs and cert_sha1.upper() not in [c.upper() for c in info_certs]:
                cert_ok = False
        if (
            fallback_prof is None
            or not fallback_info
            or not fallback_info.get("ok")
            or not team_ok
            or not cert_ok
            or hrs_rem <= 1.0
        ):
            log(
                f"[{tid}] XCODE_ACCOUNT_REAUTH_NEEDED ({exc.team_id}): no usable cached profile for {bid} "
                f"(hours_remaining={hrs_rem:.1f}h <= 1.0h, team_ok={team_ok}, cert_ok={cert_ok}); failing"
            )
            raise
        log(
            f"[{tid}] XCODE_ACCOUNT_REAUTH_NEEDED ({exc.team_id}): falling back to cached profile "
            f"{fallback_prof} ({hrs_rem:.1f}h remaining)"
        )
        return fallback_prof, True


def parse_target_args(raw_targets: Any, known_targets: list[str]) -> Optional[list[str]]:
    """Flatten, strip, drop empties, deduplicate (order-preserving), and validate --target values."""
    if not raw_targets:
        return None
    if isinstance(raw_targets, str):
        groups = [[raw_targets]]
    else:
        groups = [[item] if isinstance(item, str) else list(item) for item in raw_targets]
    tokens: list[str] = []
    for grp in groups:
        for entry in grp:
            for part in str(entry).split(","):
                cleaned = part.strip()
                if cleaned:
                    tokens.append(cleaned)
    if not tokens:
        return None
    deduped = list(dict.fromkeys(tokens))
    known_set = set(known_targets)
    unknown = [t for t in deduped if t not in known_set]
    if unknown:
        raise ValueError(
            f"unknown target(s): {', '.join(unknown)} (known: {', '.join(known_targets)})"
        )
    return deduped


def list_nested_signables(app_path: Path) -> list[Path]:
    """Return all nested .dylib, .so, and .framework paths deepest-first (excluding symlinks)."""
    items: list[Path] = []
    for root, dirs, files in os.walk(app_path, followlinks=False):
        root_p = Path(root)
        # Skip .appex and _CodeSignature internals if any
        for d in list(dirs):
            dp = root_p / d
            if dp.is_symlink():
                dirs.remove(d)
                continue
            if dp.suffix == ".framework":
                items.append(dp)
        for fn in files:
            fp = root_p / fn
            if fp.is_symlink():
                continue
            if fp.suffix in (".dylib", ".so"):
                items.append(fp)
    # Sign deepest items first so enclosing .framework seals remain valid.
    items.sort(key=lambda p: (-len(p.parts), str(p)))
    return items


def _resign_app_bundle_in_place(
    app_path: Path,
    profile_path: Path,
    cert_sha1: str,
    *,
    strip_plugins: bool = False,
    bundle_id: Optional[str] = None,
    team_id: Optional[str] = None,
) -> None:
    """Embed fresh .mobileprovision, strip PlugIns if requested, recursively sign all
    nested .dylib/.so/.framework with 0 entitlements, then sign outer .app with sanitized
    free-team entitlements and verify --deep --strict."""
    if strip_plugins:
        plugins_dir = app_path / "PlugIns"
        if plugins_dir.exists() or plugins_dir.is_symlink():
            shutil.rmtree(plugins_dir)
    shutil.copy2(profile_path, app_path / "embedded.mobileprovision")
    raw = subprocess.check_output(["security", "cms", "-D", "-i", str(profile_path)], timeout=10)
    pl = plistlib.loads(raw)
    eff_team = team_id or ((pl.get("TeamIdentifier") or [""])[0])
    eff_bid = bundle_id or ""
    if not eff_bid:
        info_plist = app_path / "Info.plist"
        if info_plist.is_file():
            try:
                eff_bid = str(plistlib.loads(info_plist.read_bytes()).get("CFBundleIdentifier") or "")
            except Exception:
                eff_bid = ""
    sanitized_ent = sanitize_free_team_entitlements(pl.get("Entitlements") or {}, eff_team, eff_bid)
    ent_xml = plistlib.dumps(sanitized_ent)
    with tempfile.NamedTemporaryFile(suffix=".plist", delete=False) as tf:
        tf.write(ent_xml)
        ent_path = Path(tf.name)
    try:
        # Sign every nested .dylib/.so/.framework deepest-first with ZERO entitlements.
        for item in list_nested_signables(app_path):
            subprocess.run(
                ["codesign", "--force", "--sign", cert_sha1, "--timestamp=none", str(item)],
                check=True,
                timeout=90,
            )
        subprocess.run(
            [
                "codesign", "--force", "--sign", cert_sha1, "--timestamp=none",
                "--entitlements", str(ent_path), str(app_path),
            ],
            check=True,
            timeout=90,
        )
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app_path)], check=True, timeout=90)
    finally:
        ent_path.unlink(missing_ok=True)


def list_installed_user_apps(udid: str, timeout: int = 20) -> list[dict[str, Any]]:
    proc = subprocess.run(
        ["xcrun", "devicectl", "device", "info", "apps", "--device", udid, "--json-output", "-", "--timeout", str(timeout)],
        capture_output=True,
        text=True,
        timeout=timeout + 10,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"devicectl device info apps failed ({proc.returncode}): {proc.stderr.strip()}")
    data = json.loads(proc.stdout)
    apps = (data.get("result") or {}).get("apps") or []
    out: list[dict[str, Any]] = []
    for a in apps:
        bid = a.get("bundleIdentifier") or ""
        if not bid or bid.startswith("com.apple."):
            continue
        out.append(a)
    return out


def prepare_free_device_slot_for_install(
    udid: str,
    target_bundle_id: str,
    *,
    family_prefix: str = "io.s2arm.games.",
    installed_apps: Optional[list[dict[str, Any]]] = None,
    backup_root: Optional[Path] = None,
    run_cmd=subprocess.run,
) -> Optional[Path]:
    """3-slot free-sideload guard (call ONLY AFTER new .app passes codesign --verify --deep --strict).
    If target_bundle_id is not installed and 3 non-Apple apps occupy the free slots, backs up
    an older same-family app's Documents/ and uninstalls ONLY that sibling. Never removes
    unrelated user apps."""
    apps = installed_apps if installed_apps is not None else list_installed_user_apps(udid)
    installed_bids = [a.get("bundleIdentifier") or "" for a in apps if a.get("bundleIdentifier")]
    if target_bundle_id in installed_bids:
        return None
    if len(installed_bids) < 3:
        return None

    old_sibling = next(
        (b for b in installed_bids if family_prefix and b.startswith(family_prefix) and b != target_bundle_id),
        None,
    )
    if not old_sibling:
        raise RuntimeError(
            f"All {len(installed_bids)} free sideload slots occupied ({installed_bids}); "
            f"refusing to delete unrelated user app to install {target_bundle_id}"
        )

    broot = backup_root or Path(tempfile.mkdtemp(prefix="s2arm_docs_backup_"))
    broot.mkdir(parents=True, exist_ok=True)
    docs_dir = broot / "Documents"
    log(f"[slot-guard] Backing up Documents/ from {old_sibling} -> {docs_dir}")
    # NEVER use --remove-existing-content with devicectl!
    run_cmd(
        [
            "xcrun", "devicectl", "device", "copy", "from",
            "--device", udid, "--timeout", "60",
            "--domain-type", "appDataContainer", "--domain-identifier", old_sibling,
            "--source", "Documents",
            "--destination", str(docs_dir),
        ],
        capture_output=True,
        text=True,
        timeout=90,
    )
    log(f"[slot-guard] Uninstalling older sibling {old_sibling} to free 1 of 3 slots for {target_bundle_id}")
    res = run_cmd(
        [
            "xcrun", "devicectl", "device", "uninstall", "app",
            "--device", udid, "--timeout", "30", old_sibling,
        ],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if getattr(res, "returncode", 0) != 0:
        raise RuntimeError(f"failed to uninstall older sibling {old_sibling}: {getattr(res, 'stderr', '')}")
    return docs_dir if docs_dir.is_dir() and any(docs_dir.iterdir()) else None


def _resolve_latest_s2arm_source(app_src: Path, ipa: Path) -> tuple[Optional[Path], Optional[Path]]:
    """Select the newest valid S2Arm.app or S2Arm.ipa across app_src, ipa, and sibling .container-*/S2Arm.app dirs."""
    best_app: Optional[tuple[float, Path]] = None
    best_ipa: Optional[tuple[float, Path]] = None

    app_candidates: list[Path] = []
    if str(app_src) and app_src.is_dir():
        app_candidates.append(app_src)
    if str(ipa) and ipa.parent.is_dir():
        for cand in sorted(ipa.parent.glob(".container-*/S2Arm.app")):
            if cand.is_dir():
                app_candidates.append(cand)

    seen_apps: set[Path] = set()
    for cand in app_candidates:
        rc = cand.resolve()
        if rc in seen_apps:
            continue
        seen_apps.add(rc)
        info = cand / "Info.plist"
        if not info.is_file():
            continue
        try:
            mt = max(cand.stat().st_mtime, info.stat().st_mtime)
        except OSError:
            continue
        if best_app is None or mt > best_app[0]:
            best_app = (mt, cand)

    if str(ipa) and ipa.is_file():
        try:
            best_ipa = (ipa.stat().st_mtime, ipa)
        except OSError:
            pass

    if best_app and best_ipa:
        if best_app[0] >= best_ipa[0]:
            return best_app[1], None
        return None, best_ipa[1]
    if best_app:
        return best_app[1], None
    if best_ipa:
        return None, best_ipa[1]
    return None, None


def _cert_der_sha256_16(cert_sha1: str) -> str:
    """Compute first 16 hex chars of SHA-256 over the leaf certificate DER matching cert_sha1."""
    try:
        pem_out = subprocess.check_output(
            ["security", "find-certificate", "-a", "-Z", "-p"], text=True, timeout=10
        )
        want = cert_sha1.strip().upper()
        for blk in re.split(r"(?=SHA-1 hash: )", pem_out):
            m_sha = re.search(r"SHA-1 hash:\s*([0-9A-F]{40})", blk)
            m_pem = re.search(r"(-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----)", blk, re.S)
            if m_sha and m_pem and m_sha.group(1) == want:
                der = subprocess.check_output(
                    ["openssl", "x509", "-outform", "DER"],
                    input=m_pem.group(1).encode("utf-8"),
                    timeout=5,
                )
                return hashlib.sha256(der).hexdigest()[:16]
    except Exception:
        pass
    return cert_sha1.strip().lower()[:16]


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _build_s2arm_program_catalogues(
    gid: str,
    meta: dict[str, Any],
    signed_dir: Path,
    new_sha: str,
    team: str,
) -> tuple[dict[str, Any], dict[str, Any], str]:
    """Return (mac_catalogue, device_catalogue, vdir) matching S2Arm's exact schema."""
    gid_u = gid.upper()
    vdir = f"v-{new_sha[:16]}-s2arm"
    mac_cat: dict[str, Any] = {
        "schema": 1,
        "title_id": gid_u,
        "name": meta.get("name", ""),
        "display_version": meta.get("display_version", ""),
        "host_abi": meta.get("host_abi", 1),
        "chain": meta.get("chain", ""),
        "rewriter_id": meta.get("rewriter_id", ""),
        "image": f"S2AImages-{gid_u}.dylib",
        "image_sha256": new_sha,
        "team": team,
    }
    for k in ("packed_by_version", "packed_by_build"):
        if meta.get(k):
            mac_cat[k] = meta[k]
    if (signed_dir / "Games" / gid_u / "icon.jpg").is_file():
        mac_cat["icon"] = f"Games/{gid_u}/icon.jpg"
    if (signed_dir / "Games" / gid_u / "banner.jpg").is_file():
        mac_cat["banner"] = f"Games/{gid_u}/banner.jpg"
    device_cat: dict[str, Any] = {"dir": vdir, **mac_cat}
    return mac_cat, device_cat, vdir


def _device_s2arm_catalogue_team(udid: str, bid: str, gid: str) -> Optional[str]:
    """Pull Library/Application Support/S2Arm/games/<gid>/program/catalogue.json and return its team."""
    with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
        tmp = Path(tf.name)
    try:
        r = subprocess.run(
            [
                "xcrun", "devicectl", "device", "copy", "from",
                "--device", udid, "--timeout", "20",
                "--domain-type", "appDataContainer", "--domain-identifier", bid,
                "--source", f"Library/Application Support/S2Arm/games/{gid}/program/catalogue.json",
                "--destination", str(tmp),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
        if r.returncode != 0 or not tmp.is_file() or tmp.stat().st_size == 0:
            return None
        data = json.loads(tmp.read_text(encoding="utf-8"))
        return data.get("team")
    except Exception:
        return None
    finally:
        tmp.unlink(missing_ok=True)


def resign_s2arm_game_programs(
    target: dict[str, Any],
    cert_rec: dict[str, str],
    *,
    s2arm_library_root: Path = Path("/Volumes/2tb（游戏）/S2Arm/library"),
    force_games: bool = False,
    cert_rotated: bool = False,
    game_ids: Optional[list[str]] = None,
) -> list[dict[str, Any]]:
    """Sign cached S2Arm game program dylibs with the target free team via presign_bb_runner.sh,
    inject them into S2Arm's Mac-side signed cache + devices/<udid>.json, and push to iPhone."""
    tid = target["id"]
    team = target["team_id"]
    udid = target["udid"]
    bid = target["bundle_id"]
    sha1 = cert_rec["sha1"]
    presign_id = cert_rec["presign_cn"]

    dev_json_path = s2arm_library_root / "devices" / f"{udid}.json"
    dev_rec = load_json(dev_json_path, default=None)
    if not isinstance(dev_rec, dict):
        log(f"[{tid}] S2Arm device record missing ({dev_json_path}); skipping game dylib resign")
        return []

    programs_cache = s2arm_library_root / "tool-cache" / "cache" / "programs"
    games_map = dev_rec.setdefault("games", {})
    candidates = [g.upper() for g in (game_ids or sorted(games_map.keys()))]
    cert_tag = _cert_der_sha256_16(sha1)
    results: list[dict[str, Any]] = []
    dev_changed = False

    for gid in candidates:
        entry = games_map.get(gid) or {}
        prog = entry.get("program") or {}
        pkg_dir = programs_cache / gid / "package"
        dylib_name = f"S2AImages-{gid}.dylib"
        src_dylib = pkg_dir / dylib_name
        meta_path = pkg_dir / "meta.json"
        if not src_dylib.is_file() or not meta_path.is_file():
            continue

        cur_team_on_rec = prog.get("team")
        need_sign = force_games or cert_rotated or (cur_team_on_rec != team)
        if not need_sign:
            dev_team = _device_s2arm_catalogue_team(udid, bid, gid)
            if dev_team is not None and dev_team != team:
                need_sign = True
        if not need_sign:
            continue

        meta = load_json(meta_path, default={}) or {}
        pkg_key = (pkg_dir / ".key").read_text(encoding="utf-8").strip() if (pkg_dir / ".key").is_file() else ""
        signed_parent = programs_cache / gid / "signed"
        signed_dir = signed_parent / team
        signed_parent.mkdir(parents=True, exist_ok=True)
        stage_dir = Path(tempfile.mkdtemp(prefix=f".signed-{gid}-", dir=str(signed_parent)))
        try:
            shutil.copytree(pkg_dir / "Games", stage_dir / "Games", symlinks=True) if (pkg_dir / "Games").is_dir() else None
            dst_dylib = stage_dir / dylib_name
            shutil.copy2(src_dylib, dst_dylib)
            env = _env_with_xcodegen()
            env["IDENTITY"] = presign_id
            env["TEAM"] = team
            env["APPID"] = f"{team}.{bid}"
            log(f"[{tid}] signing game dylib {gid}/{dylib_name} with {team} ({presign_id})")
            subprocess.run(["bash", str(HERE / "presign_bb_runner.sh"), str(dst_dylib)], check=True, env=env, timeout=180)
            subprocess.run(["codesign", "--verify", "-vv", str(dst_dylib)], check=True, timeout=60)
            new_sha = _sha256_file(dst_dylib)
            mac_cat, dev_cat, vdir = _build_s2arm_program_catalogues(gid, meta, stage_dir, new_sha, team)
            (stage_dir / "catalogue.json").write_text(json.dumps(mac_cat, ensure_ascii=False, indent=1), encoding="utf-8")
            (stage_dir / ".key").write_text(f"{pkg_key}\t{team}\t{bid}\tselfsign:{cert_tag}", encoding="utf-8")
            if signed_dir.exists():
                shutil.rmtree(signed_dir)
            stage_dir.replace(signed_dir)
        except Exception:
            shutil.rmtree(stage_dir, ignore_errors=True)
            raise

        # Push signed dylib, Games/, and catalogue.json to iPhone Air (never use --remove-existing-content!)
        remote_prog_base = f"Library/Application Support/S2Arm/games/{gid}/program"
        subprocess.run(
            [
                "xcrun", "devicectl", "device", "copy", "to",
                "--device", udid, "--timeout", "180",
                "--domain-type", "appDataContainer", "--domain-identifier", bid,
                "--source", str(signed_dir / dylib_name),
                "--destination", f"{remote_prog_base}/{vdir}/{dylib_name}",
            ],
            check=True,
            timeout=210,
        )
        if (signed_dir / "Games").is_dir():
            subprocess.run(
                [
                    "xcrun", "devicectl", "device", "copy", "to",
                    "--device", udid, "--timeout", "120",
                    "--domain-type", "appDataContainer", "--domain-identifier", bid,
                    "--source", str(signed_dir / "Games"),
                    "--destination", f"{remote_prog_base}/{vdir}/Games",
                ],
                check=True,
                timeout=150,
            )
        with tempfile.NamedTemporaryFile(mode="w", suffix=".json", delete=False, encoding="utf-8") as tf:
            json.dump(dev_cat, tf, ensure_ascii=False, indent=1)
            tmp_cat = Path(tf.name)
        try:
            subprocess.run(
                [
                    "xcrun", "devicectl", "device", "copy", "to",
                    "--device", udid, "--timeout", "60",
                    "--domain-type", "appDataContainer", "--domain-identifier", bid,
                    "--source", str(tmp_cat),
                    "--destination", f"{remote_prog_base}/catalogue.json",
                ],
                check=True,
                timeout=90,
            )
        finally:
            tmp_cat.unlink(missing_ok=True)

        old_dir = prog.get("dir")
        prog["sha"] = new_sha
        prog["team"] = team
        prog["dir"] = vdir
        entry["program"] = prog
        games_map[gid] = entry
        dev_changed = True
        results.append({"game_id": gid, "team": team, "sha256": new_sha, "dir": vdir, "old_dir": old_dir, "signed_dir": str(signed_dir)})
        log(f"[{tid}] SIGNED_GAME_OK {gid} team={team} dir={vdir} sha256={new_sha[:16]}")

    if dev_changed:
        save_json(dev_json_path, dev_rec)
    return results


def resolve_installed_machbox_target(
    target: dict[str, Any],
    installed_apps: list[dict[str, Any]],
    config: dict[str, Any],
) -> dict[str, Any]:
    """Adapt an iOS machbox target to the actually installed MachBox bundle ID (and matching team)
    when all 3 free sideload slots are occupied, preventing a 4th-app 0xe8008021 collision."""
    if target.get("app_type") != "machbox" or target.get("platform", "ios") != "ios":
        return dict(target)
    installed_bids = [
        str(a.get("bundleIdentifier") or "")
        for a in (installed_apps or [])
        if a.get("bundleIdentifier")
    ]
    want_bid = str(target.get("bundle_id") or "")
    if want_bid in installed_bids or len(installed_bids) < 3:
        return dict(target)

    # Prefer exact base or team-suffixed MachBox bundle already present on the device.
    existing = next(
        (b for b in installed_bids if b == "com.kurosaki.macprobe" or b.startswith("com.kurosaki.macprobe.")),
        None,
    )
    if not existing:
        return dict(target)

    out = dict(target)
    out["bundle_id"] = existing
    out["helper_bundle_id"] = f"{existing}.jithelper"
    teams = config.get("teams") or {}
    if existing == "com.kurosaki.macprobe":
        for tkey, tinfo in teams.items():
            if tkey == "kurosaki" or tinfo.get("team_id") == "KJQFM9Q4R2":
                out["team_key"] = tkey
                out["team_id"] = tinfo["team_id"]
                break
    else:
        suffix = existing.split("com.kurosaki.macprobe.", 1)[1].upper()
        for tkey, tinfo in teams.items():
            if str(tinfo.get("team_id") or "").upper() == suffix:
                out["team_key"] = tkey
                out["team_id"] = tinfo["team_id"]
                break
    return out


def _is_valid_app_bundle(path: Path, exec_name: str) -> bool:
    return path.is_dir() and (path / "Info.plist").is_file() and (path / exec_name).is_file()


def renew_target(
    target: dict[str, Any],
    cert_rec: dict[str, str],
    need_dylib_resign: bool,
    dry_run: bool = False,
    config: Optional[dict[str, Any]] = None,
    allow_cached_profile_on_reauth: bool = False,
) -> dict[str, Any]:
    tid = target["id"]
    team = target["team_id"]
    udid = target["udid"]
    bid = target["bundle_id"]
    sha1 = cert_rec["sha1"]
    app_type = target["app_type"]

    if dry_run:
        return {"ok": True, "dry_run": True, "target": tid, "team": team, "cert_sha1": sha1, "need_dylib_resign": need_dylib_resign}

    if app_type == "machbox" and target.get("platform", "ios") == "ios":
        installed_apps = list_installed_user_apps(udid)
        adapted = resolve_installed_machbox_target(target, installed_apps, config or {})
        if adapted.get("bundle_id") != bid:
            log(f"[{tid}] slot-guard: adapting {bid} ({team}) -> installed {adapted['bundle_id']} ({adapted['team_id']}) to preserve 3/3 slots")
            target = adapted
            team = target["team_id"]
            bid = target["bundle_id"]
            if config is not None:
                ids = discover_signing_identities()
                alt_cert = resolve_cert_for_team(team, ids)
                if alt_cert:
                    cert_rec = alt_cert
                    sha1 = cert_rec["sha1"]
        installed_bids = [a.get("bundleIdentifier") or "" for a in installed_apps if a.get("bundleIdentifier")]
        if bid not in installed_bids and len(installed_bids) >= 3:
            raise RuntimeError(
                f"[{tid}] All {len(installed_bids)} free sideload slots occupied ({installed_bids}); "
                f"refusing to build/install {bid} or remove any unrelated app"
            )

    prof, main_reauth_fallback = _refresh_profile_or_cached(
        tid=tid,
        target=target,
        team=team,
        udid=udid,
        bid=bid,
        platform=target.get("platform", "ios"),
        entitlements=list(target.get("entitlements") or []),
        no_iml=(target.get("platform") == "tvos") or not bool(target.get("entitlements")),
        cert_sha1=sha1,
        allow_cached_profile_on_reauth=allow_cached_profile_on_reauth,
    )
    reauth_fallback_used = main_reauth_fallback
    prof_info = inspect_profile(prof)
    if prof_info.get("ok") and float(prof_info.get("hours_remaining", 0.0)) < 120.0:
        log(
            f"[{tid}] WARN: refreshed profile has only {prof_info.get('hours_remaining', 0.0):.1f}h "
            f"remaining (exp={prof_info.get('expiration', '')})"
        )

    if app_type == "machbox":
        helper_bid = target["helper_bundle_id"]
        helper_prof, helper_reauth_fallback = _refresh_profile_or_cached(
            tid=tid,
            target=target,
            team=team,
            udid=udid,
            bid=helper_bid,
            platform="ios",
            entitlements=[],
            no_iml=bool(target.get("helper_no_iml", True)),
            cert_sha1=sha1,
            allow_cached_profile_on_reauth=allow_cached_profile_on_reauth,
        )
        reauth_fallback_used = reauth_fallback_used or helper_reauth_fallback
        out_app = Path(f"/tmp/MacContainer_autoresign_{tid}.app")
        if out_app.exists():
            shutil.rmtree(out_app)
        build_cmd = [
            sys.executable, str(HERE / "build_container.py"),
            *(["--iphone"] if target.get("iphone_flag") else []),
            "--profile", str(prof),
            "--jit-helper-profile", str(helper_prof),
            "--madeira-prebuilt", str(REPO_ROOT / "build" / "madeira-prebuilt"),
            "--identity", sha1,
            "--team", team,
            str(out_app),
            bid,
        ]
        subprocess.run(build_cmd, check=True, env=_env_with_xcodegen(), timeout=300)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(out_app)], check=True, timeout=60)
        subprocess.run(
            ["xcrun", "devicectl", "device", "install", "app", "--device", udid, "--timeout", "120", str(out_app)],
            check=True,
            timeout=150,
        )
        if need_dylib_resign and target.get("runner_dylibs"):
            env = _env_with_xcodegen()
            env["IDENTITY"] = cert_rec["presign_cn"]
            env["TEAM"] = team
            env["APPID"] = f"{team}.{bid}"
            stage_dir = Path(f"/tmp/machbox_autoresign_runners_{tid}")
            stage_dir.mkdir(parents=True, exist_ok=True)
            for src_s in target["runner_dylibs"]:
                src = Path(src_s)
                dst = stage_dir / ("librecomp.dylib" if "recomp" in src.name else src.name)
                shutil.copy2(src, dst)
                subprocess.run(["bash", str(HERE / "presign_bb_runner.sh"), str(dst)], check=True, env=env, timeout=120)
                subprocess.run(
                    [
                        "xcrun", "devicectl", "device", "copy", "to",
                        "--device", udid, "--timeout", "180",
                        "--domain-type", "appDataContainer", "--domain-identifier", bid,
                        "--source", str(dst),
                        "--destination", f"Documents/Runners/Bloodborne/{dst.name}.machbox-new",
                    ],
                    check=True,
                    timeout=210,
                )
        else:
            log(f"[{tid}] routine weekly renewal: cert SHA-1 unchanged -> skipped 300MB runner dylib re-upload")

    elif app_type == "freedom_player":
        fp_root = Path(target["repo_path"])
        persistent_cache = Path.home() / ".local" / "share" / "machbox" / "cache" / "TVPlayer.app"
        tmp_app = Path("/tmp/FreedomPlayer-release/Build/Products/Release-appletvos/TVPlayer.app")
        cached_app: Optional[Path] = None
        if _is_valid_app_bundle(persistent_cache, "TVPlayer"):
            cached_app = persistent_cache
        elif _is_valid_app_bundle(tmp_app, "TVPlayer"):
            cached_app = tmp_app
        if cached_app is not None:
            log(f"[{tid}] fast re-sign cached {cached_app} with fresh tvOS profile")
            _resign_app_bundle_in_place(cached_app, prof, sha1)
            subprocess.run(
                ["xcrun", "devicectl", "device", "install", "app", "--device", udid, "--timeout", "120", str(cached_app)],
                check=True,
                timeout=150,
            )
        else:
            log(f"[{tid}] building Freedom Player via scripts/install-tvos.sh")
            env = _env_with_xcodegen()
            env["FP_TEAM_ID"] = team
            env["FP_BUNDLE_ID"] = bid
            env["FP_DEVICE_UDID"] = udid
            env["FP_DERIVED_DATA"] = "/tmp/FreedomPlayer-release"
            subprocess.run(["bash", str(fp_root / "scripts" / "install-tvos.sh")], check=True, env=env, timeout=600)
            if _is_valid_app_bundle(tmp_app, "TVPlayer"):
                persistent_cache.parent.mkdir(parents=True, exist_ok=True)
                stage_cache = Path(tempfile.mkdtemp(prefix=".TVPlayer.stage.", dir=str(persistent_cache.parent)))
                stage_app = stage_cache / persistent_cache.name
                old_cache = persistent_cache.with_name(f".TVPlayer.old.{os.getpid()}")
                try:
                    shutil.copytree(tmp_app, stage_app, symlinks=True)
                    if persistent_cache.exists():
                        if old_cache.exists():
                            shutil.rmtree(old_cache)
                        persistent_cache.replace(old_cache)
                    stage_app.replace(persistent_cache)
                    if old_cache.exists():
                        shutil.rmtree(old_cache, ignore_errors=True)
                finally:
                    if stage_cache.exists():
                        shutil.rmtree(stage_cache, ignore_errors=True)
                log(f"[{tid}] cached freshly built TVPlayer.app -> {persistent_cache}")

    elif app_type == "s2arm":
        ipa_cfg = Path(target.get("ipa_path", ""))
        app_cfg = Path(target.get("app_path", ""))
        app_src, ipa = _resolve_latest_s2arm_source(app_cfg, ipa_cfg)
        with tempfile.TemporaryDirectory(prefix="s2arm_resign_") as td:
            work_app: Optional[Path] = None
            if app_src and app_src.is_dir():
                log(f"[{tid}] using newest S2Arm.app source: {app_src}")
                work_app = Path(td) / app_src.name
                shutil.copytree(app_src, work_app, symlinks=True)
            elif ipa and ipa.is_file():
                log(f"[{tid}] using newest S2Arm.ipa source: {ipa}")
                with zipfile.ZipFile(ipa, "r") as zf:
                    zf.extractall(td)
                apps = list((Path(td) / "Payload").glob("*.app"))
                if apps:
                    work_app = apps[0]
            if not work_app:
                raise RuntimeError(f"S2Arm app/ipa not found ({app_cfg}, {ipa_cfg})")
            info_plist = work_app / "Info.plist"
            subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string", bid, str(info_plist)], check=True)
            _resign_app_bundle_in_place(
                work_app,
                prof,
                sha1,
                strip_plugins=True,
                bundle_id=bid,
                team_id=team,
            )
            # Only swap out an older S2Arm sibling AFTER new S2Arm.app passed codesign --verify --deep --strict.
            backup_docs = prepare_free_device_slot_for_install(
                udid,
                bid,
                family_prefix="io.s2arm.games.",
                backup_root=Path("/Volumes/2tb（游戏）/kurosaki/tmp_v070/s2arm_save_backup"),
            )
            subprocess.run(
                ["xcrun", "devicectl", "device", "install", "app", "--device", udid, "--timeout", "120", str(work_app)],
                check=True,
                timeout=150,
            )
            if backup_docs and backup_docs.is_dir():
                log(f"[{tid}] Restoring backed-up Documents/ into {bid}")
                for child in sorted(backup_docs.iterdir()):
                    subprocess.run(
                        [
                            "xcrun", "devicectl", "device", "copy", "to",
                            "--device", udid, "--timeout", "60",
                            "--domain-type", "appDataContainer", "--domain-identifier", bid,
                            "--source", str(child),
                            "--destination", f"Documents/{child.name}",
                        ],
                        check=False,
                        timeout=90,
                    )
            try:
                resign_s2arm_game_programs(target, cert_rec)
            except Exception as exc:
                log(f"[{tid}] WARN: resign_s2arm_game_programs failed: {exc}")
    else:
        raise ValueError(f"unsupported app_type: {app_type}")

    return {
        "ok": True,
        "target": tid,
        "team": team,
        "cert_sha1": sha1,
        "profile_path": str(prof),
        "expiration": prof_info.get("expiration", ""),
        "hours_remaining": prof_info.get("hours_remaining", 0.0),
        "need_dylib_resign": need_dylib_resign,
        "reauth_fallback_used": reauth_fallback_used,
        "renewed_at": datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec="seconds"),
    }


def build_launchd_plist(config_path: Path = DEFAULT_CONFIG, interval_sec: int = 1800) -> dict[str, Any]:
    import getpass
    home_dir = str(Path.home())
    user_name = os.environ.get("USER") or getpass.getuser()
    return {
        "Label": AGENT_LABEL,
        "ProgramArguments": [
            sys.executable,
            str(HERE / "machbox_auto_resign.py"),
            "--config",
            str(config_path),
            "--run-now",
        ],
        "RunAtLoad": True,
        "StartInterval": int(interval_sec),
        "StandardOutPath": str(DEFAULT_LOG),
        "StandardErrorPath": str(DEFAULT_LOG),
        "EnvironmentVariables": {
            "HOME": home_dir,
            "USER": user_name,
            "LOGNAME": user_name,
            "DEVELOPER_DIR": DEFAULT_DEVELOPER_DIR,
            "PATH": f"{XCODEGEN_BIN}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        },
    }


def install_launchd_agent(config_path: Path, interval_sec: int = 1800) -> None:
    AGENT_PLIST.parent.mkdir(parents=True, exist_ok=True)
    DEFAULT_LOG.parent.mkdir(parents=True, exist_ok=True)
    pl = build_launchd_plist(config_path=config_path, interval_sec=interval_sec)
    AGENT_PLIST.write_bytes(plistlib.dumps(pl))
    domain = f"gui/{os.getuid()}"
    subprocess.run(["launchctl", "bootout", f"{domain}/{AGENT_LABEL}"], capture_output=True)
    r = subprocess.run(["launchctl", "bootstrap", domain, str(AGENT_PLIST)], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"launchctl bootstrap failed: {r.stderr.strip()}")
    log(f"Installed & started launchd agent {AGENT_LABEL} ({AGENT_PLIST}, interval={interval_sec}s)")


def uninstall_launchd_agent() -> None:
    domain = f"gui/{os.getuid()}"
    subprocess.run(["launchctl", "bootout", f"{domain}/{AGENT_LABEL}"], capture_output=True)
    AGENT_PLIST.unlink(missing_ok=True)
    log(f"Uninstalled launchd agent {AGENT_LABEL}")


def resolve_cert_for_team(team_id: str, identities: dict[str, Any]) -> Optional[dict[str, str]]:
    recs = (identities.get("by_team") or {}).get(team_id) or []
    return recs[0] if recs else None


def show_status(config: dict[str, Any], state: dict[str, Any]) -> None:
    lan_cfg = config.get("home_lan") or {}
    lan = detect_home_lan(lan_cfg.get("gateway_ip", ""), lan_cfg.get("gateway_mac", ""))
    ids = discover_signing_identities()
    devs = list_online_devices(timeout=15)
    policy = config.get("renewal_policy") or {}
    threshold = float(policy.get("threshold_hours", 84.0))
    defer_min = float(policy.get("active_defer_min_hours", 12.0))

    print(f"Home LAN: ok={lan['ok']} reason={lan['reason']} gateways={lan['gateways']}")
    print("Signing Teams:")
    reauth_map = state.get("reauth_needed") or {}
    for tkey, tinfo in (config.get("teams") or {}).items():
        tid = tinfo["team_id"]
        cert = resolve_cert_for_team(tid, ids)
        reauth_tag = f" XCODE_ACCOUNT_REAUTH_NEEDED ({tid})" if tid in reauth_map else ""
        print(
            f"  {tkey:10s} team={tid} defaults={tinfo.get('default_for_devices')} "
            f"cert={cert['sha1'] if cert else 'MISSING (auto-issued on first build)'}{reauth_tag}"
        )
    print(f"Targets (threshold={threshold}h, active_defer_min={defer_min}h):")
    for tgt in config.get("targets") or []:
        tid = tgt["id"]
        udid = tgt["udid"]
        dev = devs.get(udid)
        reachable = bool(dev and dev.get("reachable"))
        transport = dev.get("transport_type", "-") if dev else "offline"
        cert = resolve_cert_for_team(tgt["team_id"], ids)
        prev = (state.get("targets") or {}).get(tid) or {}
        prev_prof = Path(prev["profile_path"]) if prev.get("profile_path") else None
        p_path = prev_prof if (prev_prof and prev_prof.is_file()) else find_cached_profile(tgt, cert["sha1"] if cert else None)
        p_info = inspect_profile(p_path) if p_path else None
        ev = evaluate_target_action(
            tgt, p_info, cert["sha1"] if cert else None, prev, False, False, threshold, defer_min
        )
        hrs_str = f"{p_info['hours_remaining']:.1f}h" if p_info and p_info.get("ok") else "none"
        print(
            f"  {tid:18s} team={tgt['team_id']} bundle={tgt['bundle_id']:36s} "
            f"online={str(reachable):5s} ({transport:12s}) rem={hrs_str:>7s} next={ev['action']} ({ev['reason']})"
        )


def run_now(
    config: dict[str, Any],
    state: dict[str, Any],
    only_target: Optional[str | list[str]] = None,
    force: bool = False,
    dry_run: bool = False,
    allow_cached_profile_on_reauth: bool = False,
    state_path: Path = DEFAULT_STATE,
) -> int:
    known_targets = [t["id"] for t in (config.get("targets") or []) if t.get("id")]
    selected_targets = parse_target_args(only_target, known_targets)
    selected_set = set(selected_targets) if selected_targets is not None else None

    lan_cfg = config.get("home_lan") or {}
    lan = detect_home_lan(lan_cfg.get("gateway_ip", ""), lan_cfg.get("gateway_mac", ""))
    if not lan["ok"] and not force:
        log(f"Skipping auto-resign: not on home LAN ({lan['reason']}, gateways={lan['gateways']})")
        return 0

    ids = discover_signing_identities()
    devs = list_online_devices(timeout=15)
    policy = config.get("renewal_policy") or {}
    threshold = float(policy.get("threshold_hours", 84.0))
    defer_min = float(policy.get("active_defer_min_hours", 12.0))
    state.setdefault("targets", {})
    rc = 0

    for tgt in config.get("targets") or []:
        tid = tgt["id"]
        if selected_set is not None and tid not in selected_set:
            continue
        udid = tgt["udid"]
        dev = devs.get(udid)
        if not dev or not dev.get("reachable"):
            log(f"[{tid}] offline (udid={udid}); skipping")
            continue
        cert = resolve_cert_for_team(tgt["team_id"], ids)
        prev = state["targets"].get(tid) or {}
        prev_prof = Path(prev["profile_path"]) if prev.get("profile_path") else None
        p_path = prev_prof if (prev_prof and prev_prof.is_file()) else find_cached_profile(tgt, cert["sha1"] if cert else None)
        p_info = inspect_profile(p_path) if p_path else None
        running = is_target_process_running(udid, tgt.get("process_match", ""))
        ev = evaluate_target_action(
            tgt, p_info, cert["sha1"] if cert else None, prev, running, force, threshold, defer_min
        )
        log(f"[{tid}] action={ev['action']} reason={ev['reason']} running={running} need_dylib_resign={ev['need_dylib_resign']}")
        if ev["action"] != "renew":
            continue
        try:
            res = renew_target(
                tgt,
                cert,
                ev["need_dylib_resign"],
                dry_run=dry_run,
                config=config,
                allow_cached_profile_on_reauth=allow_cached_profile_on_reauth,
            )
            log(f"[{tid}] RENEW_OK {json.dumps(res, ensure_ascii=False)}")
            if not dry_run:
                state["targets"][tid] = {
                    "last_cert_sha1": res["cert_sha1"],
                    "profile_path": res["profile_path"],
                    "expiration": res["expiration"],
                    "renewed_at": res["renewed_at"],
                }
                if res.get("reauth_fallback_used"):
                    reauth_map = state.setdefault("reauth_needed", {})
                    prev_r = reauth_map.get(tgt["team_id"]) or {}
                    reauth_map[tgt["team_id"]] = {
                        "detected_at": datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec="seconds"),
                        "last_notified_ts": prev_r.get("last_notified_ts", 0.0),
                        "reason": f"fallback to cached profile for {tid}",
                    }
                    maybe_notify_reauth_needed(tgt["team_id"], state)
                elif isinstance(state.get("reauth_needed"), dict):
                    state["reauth_needed"].pop(tgt["team_id"], None)
                save_json(state_path, state)
        except XcodeReauthRequiredError as exc:
            log(f"[{tid}] XCODE_ACCOUNT_REAUTH_NEEDED ({exc.team_id}): {exc}")
            if not dry_run:
                reauth_map = state.setdefault("reauth_needed", {})
                prev_r = reauth_map.get(exc.team_id) or {}
                reauth_map[exc.team_id] = {
                    "detected_at": datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec="seconds"),
                    "last_notified_ts": prev_r.get("last_notified_ts", 0.0),
                    "reason": str(exc)[:300],
                }
                maybe_notify_reauth_needed(exc.team_id, state)
                save_json(state_path, state)
            rc = 1
        except Exception as exc:
            log(f"[{tid}] RENEW_ERROR: {exc}")
            rc = 1
    return rc


def main(argv: Optional[list[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="MachBox dual-account weekly LAN wireless auto-resign daemon")
    ap.add_argument("--config", type=Path, default=DEFAULT_CONFIG)
    ap.add_argument("--state", type=Path, default=DEFAULT_STATE)
    ap.add_argument("--install-agent", action="store_true")
    ap.add_argument("--uninstall-agent", action="store_true")
    ap.add_argument("--status", action="store_true")
    ap.add_argument("--run-now", action="store_true")
    ap.add_argument(
        "--target",
        action="append",
        nargs="+",
        default=None,
        help="Target id(s); supports repeated flags, space-separated, and comma-separated forms",
    )
    ap.add_argument(
        "--allow-cached-profile-on-reauth",
        action="store_true",
        default=False,
        help="On Xcode reauth failure, fall back to a cached profile only if >1.0h remaining",
    )
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)

    config = load_json(args.config)
    if not isinstance(config, dict):
        print(f"ERROR: invalid config {args.config}", file=sys.stderr)
        return 2
    known_targets = [t["id"] for t in (config.get("targets") or []) if t.get("id")]
    try:
        parsed_targets = parse_target_args(args.target, known_targets)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    state = load_json(args.state, default={"targets": {}})

    if args.uninstall_agent:
        uninstall_launchd_agent()
        return 0
    if args.install_agent:
        interval = int((config.get("renewal_policy") or {}).get("poll_interval_sec", 1800))
        install_launchd_agent(args.config.resolve(), interval_sec=interval)
        return 0
    if args.status:
        show_status(config, state)
        return 0
    if args.run_now or args.dry_run:
        return run_now(
            config,
            state,
            only_target=parsed_targets,
            force=args.force,
            dry_run=args.dry_run,
            allow_cached_profile_on_reauth=args.allow_cached_profile_on_reauth,
            state_path=args.state,
        )

    show_status(config, state)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

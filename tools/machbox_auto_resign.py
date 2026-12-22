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


def log(msg: str, log_path: Optional[Path] = DEFAULT_LOG) -> None:
    ts = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    line = f"[{ts}] {msg}"
    print(line, flush=True)
    if log_path is not None:
        try:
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


def is_target_process_running(udid: str, process_match: str, timeout: int = 15) -> bool:
    if not process_match:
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
            "need_dylib_resign": bool(target.get("runner_dylibs")) and (prev_sha1 != "" and prev_sha1 != cert_sha1),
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


def find_cached_profile(target: dict[str, Any]) -> Optional[Path]:
    udid = target["udid"]
    team = target["team_id"]
    bid = target["bundle_id"]
    candidates = [
        PROFILE_CACHE_DIR / "profiles" / f"{team}_{udid}_{bid}.mobileprovision",
        Path(f"/tmp/machbox_ipad_profiles/profiles/{bid}.mobileprovision"),
        Path(f"/tmp/machbox_iphone_profiles_{team}/profiles/{team}_{udid}_{bid}.mobileprovision"),
    ]
    for c in candidates:
        if c.is_file():
            return c
    return None


def _env_with_xcodegen() -> dict[str, str]:
    env = os.environ.copy()
    env["PATH"] = f"{XCODEGEN_BIN}:{env.get('PATH', '')}"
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
        raise RuntimeError(f"make_profile.sh failed for {bid}: {r.stdout}\n{r.stderr}")
    out = PROFILE_CACHE_DIR / "profiles" / f"{team}_{udid}_{bid}.mobileprovision"
    if not out.is_file():
        raise RuntimeError(f"expected profile not produced: {out}")
    return out


def _resign_app_bundle_in_place(app_path: Path, profile_path: Path, cert_sha1: str) -> None:
    """Embed fresh .mobileprovision and re-sign nested frameworks/dylibs + outer .app."""
    shutil.copy2(profile_path, app_path / "embedded.mobileprovision")
    raw = subprocess.check_output(["security", "cms", "-D", "-i", str(profile_path)], timeout=10)
    pl = plistlib.loads(raw)
    ent_xml = plistlib.dumps(pl.get("Entitlements") or {})
    with tempfile.NamedTemporaryFile(suffix=".plist", delete=False) as tf:
        tf.write(ent_xml)
        ent_path = Path(tf.name)
    try:
        # Sign nested dylibs & frameworks first
        for sub in ("Frameworks", "PlugIns"):
            subdir = app_path / sub
            if not subdir.is_dir():
                continue
            for item in sorted(subdir.iterdir()):
                if item.suffix in (".dylib", ".framework"):
                    subprocess.run(
                        ["codesign", "--force", "--sign", cert_sha1, "--timestamp=none", str(item)],
                        check=True,
                        timeout=60,
                    )
        subprocess.run(
            [
                "codesign", "--force", "--sign", cert_sha1, "--timestamp=none",
                "--entitlements", str(ent_path), str(app_path),
            ],
            check=True,
            timeout=60,
        )
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app_path)], check=True, timeout=60)
    finally:
        ent_path.unlink(missing_ok=True)


def renew_target(
    target: dict[str, Any],
    cert_rec: dict[str, str],
    need_dylib_resign: bool,
    dry_run: bool = False,
) -> dict[str, Any]:
    tid = target["id"]
    team = target["team_id"]
    udid = target["udid"]
    bid = target["bundle_id"]
    sha1 = cert_rec["sha1"]
    app_type = target["app_type"]

    if dry_run:
        return {"ok": True, "dry_run": True, "target": tid, "team": team, "cert_sha1": sha1, "need_dylib_resign": need_dylib_resign}

    prof = _refresh_profile(
        team=team,
        udid=udid,
        bid=bid,
        platform=target.get("platform", "ios"),
        entitlements=list(target.get("entitlements") or []),
        no_iml=(target.get("platform") == "tvos") or not bool(target.get("entitlements")),
    )
    prof_info = inspect_profile(prof)

    if app_type == "machbox":
        helper_bid = target["helper_bundle_id"]
        helper_prof = _refresh_profile(
            team=team,
            udid=udid,
            bid=helper_bid,
            platform="ios",
            entitlements=[],
            no_iml=bool(target.get("helper_no_iml", True)),
        )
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
        cached_app = Path("/tmp/FreedomPlayer-release/Build/Products/Release-appletvos/TVPlayer.app")
        if cached_app.is_dir():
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

    elif app_type == "s2arm":
        ipa = Path(target.get("ipa_path", ""))
        app_src = Path(target.get("app_path", ""))
        with tempfile.TemporaryDirectory(prefix="s2arm_resign_") as td:
            work_app: Optional[Path] = None
            if app_src.is_dir():
                work_app = Path(td) / app_src.name
                shutil.copytree(app_src, work_app, symlinks=True)
            elif ipa.is_file():
                with zipfile.ZipFile(ipa, "r") as zf:
                    zf.extractall(td)
                apps = list((Path(td) / "Payload").glob("*.app"))
                if apps:
                    work_app = apps[0]
            if not work_app:
                raise RuntimeError(f"S2Arm app/ipa not found ({app_src}, {ipa})")
            info_plist = work_app / "Info.plist"
            subprocess.run(["plutil", "-replace", "CFBundleIdentifier", "-string", bid, str(info_plist)], check=True)
            _resign_app_bundle_in_place(work_app, prof, sha1)
            subprocess.run(
                ["xcrun", "devicectl", "device", "install", "app", "--device", udid, "--timeout", "120", str(work_app)],
                check=True,
                timeout=150,
            )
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
        "renewed_at": datetime.datetime.now(datetime.timezone.utc).astimezone().isoformat(timespec="seconds"),
    }


def build_launchd_plist(config_path: Path = DEFAULT_CONFIG, interval_sec: int = 1800) -> dict[str, Any]:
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
    for tkey, tinfo in (config.get("teams") or {}).items():
        tid = tinfo["team_id"]
        cert = resolve_cert_for_team(tid, ids)
        print(
            f"  {tkey:10s} team={tid} defaults={tinfo.get('default_for_devices')} "
            f"cert={cert['sha1'] if cert else 'MISSING (auto-issued on first build)'}"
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
        p_path = Path(prev["profile_path"]) if prev.get("profile_path") else find_cached_profile(tgt)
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
    only_target: Optional[str] = None,
    force: bool = False,
    dry_run: bool = False,
) -> int:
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
        if only_target and tid != only_target:
            continue
        udid = tgt["udid"]
        dev = devs.get(udid)
        if not dev or not dev.get("reachable"):
            log(f"[{tid}] offline (udid={udid}); skipping")
            continue
        cert = resolve_cert_for_team(tgt["team_id"], ids)
        prev = state["targets"].get(tid) or {}
        p_path = Path(prev["profile_path"]) if prev.get("profile_path") else find_cached_profile(tgt)
        p_info = inspect_profile(p_path) if p_path else None
        running = is_target_process_running(udid, tgt.get("process_match", ""))
        ev = evaluate_target_action(
            tgt, p_info, cert["sha1"] if cert else None, prev, running, force, threshold, defer_min
        )
        log(f"[{tid}] action={ev['action']} reason={ev['reason']} running={running} need_dylib_resign={ev['need_dylib_resign']}")
        if ev["action"] != "renew":
            continue
        try:
            res = renew_target(tgt, cert, ev["need_dylib_resign"], dry_run=dry_run)
            log(f"[{tid}] RENEW_OK {json.dumps(res, ensure_ascii=False)}")
            if not dry_run:
                state["targets"][tid] = {
                    "last_cert_sha1": res["cert_sha1"],
                    "profile_path": res["profile_path"],
                    "expiration": res["expiration"],
                    "renewed_at": res["renewed_at"],
                }
                save_json(DEFAULT_STATE, state)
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
    ap.add_argument("--target", type=str, default=None)
    ap.add_argument("--force", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args(argv)

    config = load_json(args.config)
    if not isinstance(config, dict):
        print(f"ERROR: invalid config {args.config}", file=sys.stderr)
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
        return run_now(config, state, only_target=args.target, force=args.force, dry_run=args.dry_run)

    show_status(config, state)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

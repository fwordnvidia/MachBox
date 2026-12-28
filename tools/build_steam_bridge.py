#!/usr/bin/env python3
"""Build the Win64 offline steamclient bridge artifacts (CP3).

Outputs into <out_dir> (default build/steam_bridge):
  steamclient64.dll        offline Steamworks client (CreateInterface + vtables)
  steam_api64.dll          same-process identity proxy (forwards every stock export
                           to steam_api64_orig.dll and writes the live PID registry)
  machbox_steam_boot.exe   surviving-parent launcher (optional/diagnostic only;
                           iOS Madeira now uses same-process injection)
  test_steamapi_harness.exe Win64 load/ABI/RemoteStorage self-test
  manifest.json            SHA-256 + export inventory

Requires Homebrew's mingw-w64 (x86_64-w64-mingw32-gcc/g++). The checked-in
steam_vtables.h was generated from Steamworks SDK 1.53a headers
(Steamworks.NET 20.1.0 CodeGen tree); pass --sdk-dir to regenerate it.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SRC = ROOT / "tools" / "steam_bridge"

PROXY_SMOKE_EXPORTS = {
    "SteamAPI_Init",
    "SteamAPI_RunCallbacks",
    "SteamAPI_Shutdown",
    "SteamAPI_GetHSteamPipe",
    "SteamAPI_ISteamUser_GetSteamID",
    "SteamAPI_ISteamApps_GetCurrentGameLanguage",
    "SteamAPI_ISteamRemoteStorage_FileWrite",
}

EXPECTED_DLL_EXPORTS = {
    "CreateInterface",
    "SteamInternal_CreateInterface",
    "Steam_BConnected",
    "Steam_GetHSteamPipe",
    "Steam_ConnectToGlobalUser",
    "Steam_BGetCallback",
    "Steam_FreeLastCallback",
    "Steam_GetAPICallResult",
    "Steam_ReleaseThreadLocalMemory",
    "SteamAPI_ManualDispatch_Init",
    "SteamAPI_ManualDispatch_RunFrame",
    "SteamAPI_ManualDispatch_GetNextCallback",
    "SteamAPI_ManualDispatch_FreeLastCallback",
    "SteamAPI_ManualDispatch_GetAPICallResult",
    "mb_user_GetSteamID",
    "mb_user_GetHSteamUser",
    "mb_user_BLoggedOn",
    "mb_user_GetAuthSessionTicket",
    "mb_user_GetAuthTicketForWebApi",
    "mb_apps_GetCurrentGameLanguage",
    "mb_apps_GetAvailableGameLanguages",
    "mb_rs_FileWrite",
    "mb_rs_FileRead",
    "mb_rs_FileWriteAsync",
    "mb_rs_FileReadAsync",
    "mb_rs_FileReadAsyncComplete",
    "mb_ugc_GetNumSubscribedItems",
    "mb_ugc_GetSubscribedItems",
    "mb_ugc_GetItemState",
    "mb_ugc_GetItemInstallInfo",
    "mb_ugc_GetItemDownloadInfo",
    "mb_rs_FileExists",
    "mb_rs_GetFileSize",
    "mb_rs_FileDelete",
    "mb_utils_GetAppID",
}


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def find_tool(env_name: str, names: list[str], fallbacks: list[str]) -> str:
    env = __import__("os").environ.get(env_name)
    if env and Path(env).exists():
        return env
    for n in names:
        p = shutil.which(n)
        if p:
            return p
    for p in fallbacks:
        if Path(p).exists():
            return p
    raise SystemExit(f"missing required tool {names[0]} (set {env_name} or brew install mingw-w64)")


def pe_info(path: Path) -> dict:
    data = path.read_bytes()
    if data[:2] != b"MZ":
        raise SystemExit(f"{path}: not MZ")
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise SystemExit(f"{path}: missing PE signature")
    machine = struct.unpack_from("<H", data, pe + 4)[0]
    opt_magic = struct.unpack_from("<H", data, pe + 24)[0]
    return {"machine": hex(machine), "pe32_plus": opt_magic == 0x20B}


def list_exports(objdump: str | None, path: Path) -> list[str]:
    if not objdump:
        return []
    out = subprocess.run([objdump, "-p", str(path)], capture_output=True, text=True).stdout
    names: list[str] = []
    in_table = False
    for line in out.splitlines():
        if line.startswith("Export Table:"):
            in_table = True
            continue
        if in_table:
            if not line.strip():
                break
            m = re.match(r"^\s*\d+\s+(?:0x[0-9a-fA-F]+\s+)?(\S+)", line)
            if m:
                names.append(m.group(1))
    return names


def run(cmd: list[str]) -> None:
    print("+", " ".join(cmd))
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.stderr.write(r.stdout)
        sys.stderr.write(r.stderr)
        raise SystemExit(f"command failed ({r.returncode}): {cmd[0]}")
    if r.stderr.strip():
        for line in r.stderr.strip().splitlines()[-8:]:
            print("  " + line)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", default=str(ROOT / "build" / "steam_bridge"))
    ap.add_argument("--sdk-dir", default=None, help="Steamworks SDK header dir to regenerate vtables")
    args = ap.parse_args()

    gcc = find_tool("MINGW_GCC", ["x86_64-w64-mingw32-gcc"],
                    ["/opt/homebrew/bin/x86_64-w64-mingw32-gcc", "/usr/local/bin/x86_64-w64-mingw32-gcc"])
    gxx = find_tool("MINGW_GXX", ["x86_64-w64-mingw32-g++"],
                    [str(Path(gcc).with_name("x86_64-w64-mingw32-g++"))])
    objdump = None
    for cand in ["/opt/homebrew/opt/llvm/bin/llvm-objdump", "/opt/homebrew/bin/llvm-objdump"]:
        if Path(cand).exists():
            objdump = cand
            break
    if objdump is None:
        objdump = shutil.which("llvm-objdump")
    if objdump is None and sys.platform == "darwin":
        r = subprocess.run(["xcrun", "--find", "llvm-objdump"], capture_output=True, text=True)
        if r.returncode == 0:
            cand = r.stdout.strip()
            if cand and Path(cand).exists():
                objdump = cand
    if objdump is None:
        objdump = shutil.which("x86_64-w64-mingw32-objdump")

    if args.sdk_dir:
        run([sys.executable, str(SRC / "gen_vtables.py"), args.sdk_dir, str(SRC / "steam_vtables.h")])

    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    dll = out_dir / "steamclient64.dll"
    proxy = out_dir / "steam_api64.dll"
    boot = out_dir / "machbox_steam_boot.exe"
    harness = out_dir / "test_steamapi_harness.exe"

    run([gcc, "-shared", "-O2", "-Wall", "-Wextra", "-Wno-unused-parameter",
         "-o", str(dll), str(SRC / "steamclient64.c"), "-ladvapi32"])
    run([gcc, "-shared", "-O2", "-Wall", "-Wextra", "-Wno-unused-parameter",
         "-o", str(proxy), str(SRC / "steam_api64_proxy.c"),
         str(SRC / "steam_api64_proxy.def"), "-ladvapi32"])
    run([gcc, "-O2", "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-format",
         "-municode", "-mwindows", "-o", str(boot), str(SRC / "machbox_steam_boot.c"),
         "-ladvapi32", "-lshell32"])
    run([gxx, "-O2", "-Wall", "-Wextra", "-Wno-unused-parameter", "-Wno-write-strings",
         "-Wno-cast-function-type", "-static-libgcc", "-static-libstdc++",
         "-o", str(harness), str(SRC / "test_steamapi_harness.cpp")])

    for p in (dll, proxy, boot, harness):
        info = pe_info(p)
        if info["machine"] != "0x8664" or not info["pe32_plus"]:
            raise SystemExit(f"{p.name}: not a PE32+ x86-64 image ({info})")

    exports = sorted(list_exports(objdump, dll)) if objdump else []
    if exports:
        missing = sorted(EXPECTED_DLL_EXPORTS - set(exports))
        if missing:
            raise SystemExit(f"steamclient64.dll missing exports: {missing}")
    proxy_exports = sorted(list_exports(objdump, proxy)) if objdump else []
    if proxy_exports:
        missing = sorted(PROXY_SMOKE_EXPORTS - set(proxy_exports))
        if missing:
            raise SystemExit(f"steam_api64.dll proxy missing exports: {missing}")
    boot_exports = sorted(list_exports(objdump, boot)) if objdump else []

    proxy_def = (SRC / "steam_api64_proxy.def").read_text(encoding="utf-8")
    def_names = {ln.split("=", 1)[0].strip() for ln in proxy_def.splitlines()
                 if "=" in ln and not ln.lstrip().startswith(";")}
    if proxy_exports:
        missing = sorted(def_names - set(proxy_exports))
        if missing:
            raise SystemExit(f"steam_api64.dll proxy lost forwarded exports: {missing[:8]}")
    if b"MACHBOX_STEAM_API_PROXY" not in proxy.read_bytes():
        raise SystemExit("steam_api64.dll proxy missing MACHBOX_STEAM_API_PROXY marker")

    strings = dll.read_bytes()
    for needle in (b"schinese", b"schinese,tchinese,english,japanese"):
        if needle not in strings:
            raise SystemExit(f"steamclient64.dll missing string {needle!r}")

    gcc_ver = subprocess.run([gcc, "--version"], capture_output=True, text=True).stdout.splitlines()[0]
    manifest = {
        "toolchain": gcc_ver,
        "source": {
            "steamclient64.c": sha256_of(SRC / "steamclient64.c"),
            "steam_api64_proxy.c": sha256_of(SRC / "steam_api64_proxy.c"),
            "steam_api64_proxy.def": sha256_of(SRC / "steam_api64_proxy.def"),
            "machbox_steam_boot.c": sha256_of(SRC / "machbox_steam_boot.c"),
            "steam_vtables.h": sha256_of(SRC / "steam_vtables.h"),
            "steam_ugc_remote_core.h": sha256_of(SRC / "steam_ugc_remote_core.h"),
            "test_steamapi_harness.cpp": sha256_of(SRC / "test_steamapi_harness.cpp"),
        },
        "artifacts": {
            dll.name: {"sha256": sha256_of(dll), "bytes": dll.stat().st_size},
            proxy.name: {"sha256": sha256_of(proxy), "bytes": proxy.stat().st_size},
            boot.name: {"sha256": sha256_of(boot), "bytes": boot.stat().st_size},
            harness.name: {"sha256": sha256_of(harness), "bytes": harness.stat().st_size},
        },
        "dll_exports": exports,
        "proxy_export_count": len(proxy_exports),
        "boot_exports": boot_exports,
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"built {dll} ({dll.stat().st_size} B)")
    print(f"built {proxy} ({proxy.stat().st_size} B, {len(proxy_exports)} forwarded exports)")
    print(f"built {boot} ({boot.stat().st_size} B)")
    print(f"built {harness} ({harness.stat().st_size} B)")
    print(f"dll exports: {len(exports)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

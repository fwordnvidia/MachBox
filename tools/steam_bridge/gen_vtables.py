#!/usr/bin/env python3
"""Generate safe C vtable headers for the offline steamclient64.dll bridge.

Reads Steamworks SDK 1.53a interface headers (from the Steamworks.NET 20.1.0
CodeGen tree) and emits `steam_vtables.h`: one default stub per virtual method
(typed by return ABI: scalar, const char*, pointer, struct-via-hidden-pointer)
plus `IDX_<Interface>_<Method>` macros for hand-written overrides.

Usage: gen_vtables.py <path-to-sdk-headers-dir> <out-file>
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

INTERFACES = [
    "ISteamClient", "ISteamUser", "ISteamApps", "ISteamRemoteStorage",
    "ISteamUserStats", "ISteamUtils", "ISteamFriends", "ISteamInput",
    "ISteamController", "ISteamScreenshots", "ISteamNetworking", "ISteamHTTP",
    "ISteamUGC", "ISteamMusic", "ISteamMusicRemote", "ISteamHTMLSurface",
    "ISteamInventory", "ISteamVideo", "ISteamParentalSettings", "ISteamParties",
    "ISteamRemotePlay", "ISteamAppList", "ISteamGameServer", "ISteamGameServerStats",
    "ISteamMatchmaking", "ISteamMatchmakingServers", "ISteamNetworkingMessages",
    "ISteamNetworkingSockets", "ISteamNetworkingUtils", "ISteamGameCoordinator",
]

SCALARS = {
    "void", "bool", "char", "int", "unsigned", "long", "short", "float", "double",
    "int8", "int16", "int32", "int64", "uint8", "uint16", "uint32", "uint64",
    "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t",
    "uint64_t", "size_t", "DWORD", "BOOL", "HWND", "HINSTANCE", "LPCSTR",
    "HSteamUser", "HSteamPipe", "AppId_t", "DepotId_t", "AccountID_t",
    "HAuthTicket", "SteamAPICall_t", "SteamLeaderboard_t", "SteamLeaderboardEntries_t",
    "SteamInventoryResult_t", "SteamItemInstanceID_t", "SteamItemDef_t",
    "SteamItemInstanceID_t", "InputHandle_t", "InputActionSetHandle_t",
    "InputDigitalActionHandle_t", "InputAnalogActionHandle_t", "ControllerHandle_t",
    "ControllerActionSetHandle_t", "ControllerDigitalActionHandle_t",
    "ControllerAnalogActionHandle_t", "PartyBeaconID_t", "HSteamNetConnection",
    "HSteamListenSocket", "HSteamNetPollGroup", "SteamNetworkingPOPID",
    "SteamNetworkingMicroseconds", "RemotePlaySessionID_t", "ScreenshotHandle",
    "UGCQueryHandle_t", "UGCUpdateHandle_t", "PublishedFileId_t",
    "InputDigitalActionData_t", "ControllerDigitalActionData_t",
}


def strip_comments(s: str) -> str:
    s = re.sub(r"/\*.*?\*/", " ", s, flags=re.S)
    s = re.sub(r"//[^\n]*", " ", s)
    return s


def parse_class(src: str, cls: str):
    m = re.search(r"class\s+" + cls + r"\b[^;{]*\{", src)
    if not m:
        return []
    i = m.end()
    depth = 1
    j = i
    while j < len(src) and depth:
        if src[j] == "{":
            depth += 1
        elif src[j] == "}":
            depth -= 1
        j += 1
    body = src[i:j - 1]
    methods = []
    for stmt in body.split(";"):
        stmt = " ".join(stmt.split())
        if "virtual" not in stmt:
            continue
        v = stmt[stmt.index("virtual") + len("virtual"):].strip()
        # find first '(' that belongs to the method name; method name is identifier before it
        p = v.find("(")
        if p < 0:
            continue
        head = v[:p].strip()
        mm = re.search(r"([~A-Za-z_][A-Za-z0-9_]*)\s*$", head)
        if not mm:
            continue
        name = mm.group(1)
        ret = head[:mm.start()].strip()
        # strip calling-convention / qualifiers
        ret = ret.replace("virtual", "").strip()
        methods.append((name, ret))
    return methods


def kind_of(ret: str) -> str:
    r = ret.strip()
    if "*" in r:
        return "constchar" if r.startswith("const char") else "ptr"
    base = re.sub(r"\b(const|struct|class|enum)\b", "", r).strip()
    if base in SCALARS:
        return "scalar"
    if base.startswith("E") and base[1:2].isupper():
        return "scalar"
    if base in ("uint8", "int8"):
        return "scalar"
    return "struct"


def main() -> int:
    src_dir = Path(sys.argv[1])
    out = Path(sys.argv[2])
    tables = []
    macros = []
    for cls in INTERFACES:
        methods = []
        for hdr in sorted(src_dir.glob("isteam*.h")):
            src = strip_comments(hdr.read_text(encoding="utf-8", errors="replace"))
            if re.search(r"class\s+" + cls + r"\b", src):
                got = parse_class(src, cls)
                if got:
                    methods = got
                    break
        if not methods:
            print(f"WARN: {cls}: no methods found", file=sys.stderr)
            continue
        lines = [f"/* {cls}: {len(methods)} virtual methods */"]
        seen = {}
        for idx, (name, ret) in enumerate(methods):
            kind = kind_of(ret)
            base_slug = re.sub(r"[^A-Za-z0-9_]", "_", name)
            seen[base_slug] = seen.get(base_slug, 0) + 1
            slug = base_slug if seen[base_slug] == 1 else f"{base_slug}_{idx}"
            macros.append(f"#define IDX_{cls}_{slug} {idx}")
            if kind == "constchar":
                body = 'return (uintptr_t)"";'
            elif kind == "struct":
                body = "return a1;"
            else:
                body = "return 0;"
            lines.append(
                f"static uintptr_t vtstub_{cls}_{slug}(void *a0, uintptr_t a1, uintptr_t a2, "
                f"uintptr_t a3, uintptr_t a4, uintptr_t a5) {{ (void)a0;(void)a1;(void)a2;(void)a3;(void)a4;(void)a5; {body} }}"
            )
        arr_names = []
        seen2 = {}
        for name, _ in methods:
            b = re.sub(r"[^A-Za-z0-9_]", "_", name)
            seen2[b] = seen2.get(b, 0) + 1
            arr_names.append(f"vtstub_{cls}_{b}" if seen2[b] == 1 else None)
        # rebuild with indices for duplicates
        arr_names = []
        seen2 = {}
        for idx, (name, _) in enumerate(methods):
            b = re.sub(r"[^A-Za-z0-9_]", "_", name)
            seen2[b] = seen2.get(b, 0) + 1
            arr_names.append(f"vtstub_{cls}_{b}" if seen2[b] == 1 else f"vtstub_{cls}_{b}_{idx}")
        arr = ", ".join(arr_names)
        pad = ", ".join(["vtstub_generic"] * (128 - len(methods)))
        lines.append(f"static void *Vtbl_{cls}[128] = {{ {arr}, {pad} }};")
        lines.append(f"static const unsigned VtblCount_{cls} = {len(methods)}u;")
        tables.append("\n".join(lines))
    text = "/* AUTO-GENERATED by tools/steam_bridge/gen_vtables.py — do not edit. */\n"
    text += "#pragma once\n#include <stdint.h>\n#include <string.h>\n\n"
    text += "static uintptr_t vtstub_generic(void *a0, uintptr_t a1, uintptr_t a2, uintptr_t a3, uintptr_t a4, uintptr_t a5) { (void)a0;(void)a1;(void)a2;(void)a3;(void)a4;(void)a5; return 0; }\n\n"
    text += "\n".join(macros) + "\n\n" + "\n\n".join(tables) + "\n"
    out.write_text(text, encoding="utf-8")
    print(f"wrote {out}: {len(tables)} interfaces")
    # Print key indices for the hand-written overrides.
    for cls in ("ISteamClient", "ISteamUser", "ISteamApps", "ISteamRemoteStorage", "ISteamUserStats", "ISteamUtils", "ISteamFriends"):
        print(cls, [m[0] for m in parse_class(strip_comments(
            next(h for h in sorted(src_dir.glob("isteam*.h"))
                 if re.search(r"class\s+" + cls + r"\b", h.read_text(encoding='utf-8', errors='replace'))).read_text(encoding='utf-8', errors='replace')), cls)][:20])
    return 0


if __name__ == "__main__":
    sys.exit(main())

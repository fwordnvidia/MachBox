#!/usr/bin/env python3
"""Scan an owned Steam library JSON and classify compatibility tiers for MachBox.

Tiers:
  - L1: Native zero-JIT ARM64 runners (Godot GDScript, Love2D, Web / RPG Maker MV/MZ / NW.js)
  - L2: Zero-JIT MonoVM INTERP_ONLY runner (FNA / MonoGame / XNA pure-IL)
  - L3: x86 Madeira (Wine + FEX) fallback (native C++/UE/RE/Unity/Godot .NET/etc.)
  - Unknown/Other: VR-only, desktop utilities/tools, or unverified indie titles

NOTE: When scanning only the Steam library metadata JSON (without local Windows game
directories), every classification is explicitly labeled as either `curated_known_engine`
or `heuristic_metadata`, never claiming on-disk directory inspection.
"""
import argparse
import collections
import json
import os
import sys

DEFAULT_LIBRARY_JSON = "/tmp/steam_owned_library_76561199786386235.json"

# Curated known-engine signatures keyed by Steam app_id.
# Tuple: (tier, engine, runner, notes)
CURATED_BY_APP_ID = {
    # L1: Love2D
    2379780: ("L1", "love2d", "love2d", "Known Love2D title; uses luasteam.dll + steam_api64.dll (shimmed by libMachBoxSteamShim)"),

    # L1: Godot (GDScript)
    1637320: ("L1", "godot3", "godot3", "Known Godot 3.x (GDPC v1) title; verify GDNative/GDScript on-device"),
    2835570: ("L1", "godot4", "godot4", "Known Godot 4.x GDScript title; candidate for libMachBoxGodotRunner"),

    # L1: Web / HTML5 / NW.js
    1267910: ("L1", "nwjs_webgl", "web_rpgm", "Known web/HTML5 title (Electron/NW.js shell); verify no custom .node addon"),

    # L2: FNA / MonoGame / XNA
    413150: ("L2", "fna_interp", "fna_interp", "Known MonoGame/.NET title; uses Galaxy64/Steamworks.NET (shimmed)"),
    105600: ("L2", "fna_interp", "fna_interp", "Known XNA/FNA/MonoGame title; uses CSteamworks/Steamworks.NET (shimmed)"),

    # L3: Godot .NET/C# (currently requires x86 fallback unless NativeAOT/CoreCLR added)
    2868840: ("L3", "godot4_hybrid", "x86_madeira", "Known Godot 4.x .NET/C# title; blocked by GodotSharp/.runtimeconfig.json"),

    # L3: Known Unity / Custom C++ / Java / Haxe / AAA x86 titles
    311690: ("L3", "unity_mono", "x86_madeira", "Known Unity title"),
    346010: ("L3", "unity_mono", "x86_madeira", "Known Unity title"),
    632470: ("L3", "unity_mono", "x86_madeira", "Known Unity title"),
    753640: ("L3", "unity_mono", "x86_madeira", "Known Unity title"),
    794260: ("L3", "unity_mono", "x86_madeira", "Known Unity title"),
    965580: ("L3", "unity_mono", "x86_madeira", "Known Unity title"),
    1366540: ("L3", "unity_mono", "x86_madeira", "Known Unity title"),
    2273430: ("L3", "unity_mono", "x86_madeira", "Known Unity title"),
    881100: ("L3", "x86_native", "x86_madeira", "Custom C++ engine (Falling Everything)"),
    588650: ("L3", "x86_native", "x86_madeira", "Haxe/Heaps/HashLink native runtime"),
    646570: ("L3", "x86_native", "x86_madeira", "Java/LibGDX desktop bundle"),
    1145350: ("L3", "x86_native", "x86_madeira", "Supergiant custom C++ engine"),
    953490: ("L3", "x86_native", "x86_madeira", "Custom C++ engine"),
    1687950: ("L3", "x86_native", "x86_madeira", "Sega/Atlus GFD DX11 x64"),
    2679460: ("L3", "x86_native", "x86_madeira", "Sega/Atlus GFD DX11 x64"),
    1245620: ("L3", "x86_native", "x86_madeira", "FromSoftware proprietary DX12 x64"),
    1888160: ("L3", "x86_native", "x86_madeira", "FromSoftware proprietary DX12 x64"),
    570940: ("L3", "x86_native", "x86_madeira", "FromSoftware proprietary DX11 x64"),
    335300: ("L3", "x86_native", "x86_madeira", "FromSoftware proprietary DX11 x64"),
    1091500: ("L3", "x86_native", "x86_madeira", "REDengine 4 DX12 x64"),
    292030: ("L3", "x86_native", "x86_madeira", "REDengine 3 DX11/DX12 x64"),
    1086940: ("L3", "x86_native", "x86_madeira", "Divinity 4.0 DX11/Vulkan x64"),
    1446780: ("L3", "x86_native", "x86_madeira", "RE Engine DX12 x64"),
    2246340: ("L3", "x86_native", "x86_madeira", "RE Engine DX12 x64"),
    582010: ("L3", "x86_native", "x86_madeira", "MT Framework DX11/DX12 x64"),
    2358720: ("L3", "x86_native", "x86_madeira", "Unreal Engine 5 x64"),
    1623730: ("L3", "x86_native", "x86_madeira", "Unreal Engine 5 x64"),
    1174180: ("L3", "x86_native", "x86_madeira", "RAGE DX12/Vulkan x64"),
    271590: ("L3", "x86_native", "x86_madeira", "RAGE DX11 x64"),
    3240220: ("L3", "x86_native", "x86_madeira", "RAGE DX12 x64"),
    1551360: ("L3", "x86_native", "x86_madeira", "ForzaTech DX12 x64"),
    2215430: ("L3", "x86_native", "x86_madeira", "Sucker Punch DX12 x64"),
    2561580: ("L3", "x86_native", "x86_madeira", "Decima DX12 x64"),
    1888930: ("L3", "x86_native", "x86_madeira", "Naughty Dog DX12 x64"),
    489830: ("L3", "x86_native", "x86_madeira", "Creation Engine DX11 x64"),
    1158310: ("L3", "x86_native", "x86_madeira", "Clausewitz/Jomini DX11 x64"),
    394360: ("L3", "x86_native", "x86_madeira", "Clausewitz DX9/DX11 x64"),
    281990: ("L3", "x86_native", "x86_madeira", "Clausewitz DX9/DX11 x64"),
    379430: ("L3", "x86_native", "x86_madeira", "CryEngine x64"),
    1771300: ("L3", "x86_native", "x86_madeira", "CryEngine x64"),
    480490: ("L3", "x86_native", "x86_madeira", "CryEngine x64"),
    870780: ("L3", "x86_native", "x86_madeira", "Northlight DX11/DX12 x64"),
    1252330: ("L3", "x86_native", "x86_madeira", "Void Engine DX12 x64"),
    403640: ("L3", "x86_native", "x86_madeira", "Void Engine DX11 x64"),
    614570: ("L3", "x86_native", "x86_madeira", "Void Engine DX11 x64"),
    337000: ("L3", "x86_native", "x86_madeira", "Dawn Engine DX11/DX12 x64"),
    239140: ("L3", "x86_native", "x86_madeira", "Chrome Engine 6 x64"),
    289650: ("L3", "x86_native", "x86_madeira", "AnvilNext 2.0 DX11 x64"),
    1172470: ("L3", "x86_native", "x86_madeira", "Source (modified) x64 + anti-cheat caveat"),
    924970: ("L3", "x86_native", "x86_madeira", "Unreal Engine 4 x64 + anti-cheat caveat"),
    976310: ("L3", "x86_native", "x86_madeira", "Unreal Engine 3 (custom) x64"),
    895870: ("L3", "x86_native", "x86_madeira", "Unreal Engine 4 x64"),
    1172380: ("L3", "x86_native", "x86_madeira", "Unreal Engine 4 x64"),
    1774580: ("L3", "x86_native", "x86_madeira", "Unreal Engine 4 x64"),
    1227690: ("L3", "x86_native", "x86_madeira", "Unreal Engine 4 x64"),
    1286680: ("L3", "x86_native", "x86_madeira", "Unreal Engine 4 x64"),
    1466060: ("L3", "x86_native", "x86_madeira", "Unity x64"),
    2193540: ("L3", "x86_native", "x86_madeira", "Unreal Engine 5 x64"),
    513710: ("L3", "x86_native", "x86_madeira", "Unreal Engine 4 x64 + anti-cheat caveat"),
    392160: ("L3", "x86_native", "x86_madeira", "Egosoft Vulkan x64"),
    2290180: ("L3", "x86_native", "x86_madeira", "Anvil/Ubisoft x64 + anti-cheat caveat"),
    50130: ("L3", "x86_native", "x86_madeira", "Illusion Engine DX9 x86"),
    1030830: ("L3", "x86_native", "x86_madeira", "Illusion Engine DX11 x64"),
    360430: ("L3", "x86_native", "x86_madeira", "Illusion Engine DX11 x64"),
    1030840: ("L3", "x86_native", "x86_madeira", "Illusion Engine DX11 x64"),
    638230: ("L3", "x86_native", "x86_madeira", "PhyreEngine DX11 x64"),
    966330: ("L3", "x86_native", "x86_madeira", "PhyreEngine DX11 x64"),
    2923300: ("L3", "x86_native", "x86_madeira", "Unity/native clicker x64"),

    # Non-game tools / utilities
    365670: ("Unknown/Other", "tool_utility", "none", "Desktop 3D application (Blender)"),
    431960: ("Unknown/Other", "tool_utility", "none", "Windows desktop wallpaper utility"),
    993090: ("Unknown/Other", "tool_utility", "none", "Windows frame-generation utility"),
    1812620: ("Unknown/Other", "tool_utility", "none", "Windows DualSense utility"),
    314650: ("Unknown/Other", "tool_utility", "none", "Desktop space simulator (OpenGL x64)"),
}

VR_ONLY_NAMES = (
    "half-life: alyx",
    "blade & sorcery",
    "gun club vr",
    "skyrim vr",
    "vrchat",
    "mini motor racing x",
    "prey: typhon hunter",
    "resist",
    "rush",
)


def load_library(path):
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, list):
        return data
    if isinstance(data, dict):
        if "response" in data and isinstance(data["response"], dict) and "games" in data["response"]:
            return data["response"]["games"]
        if "games" in data and isinstance(data["games"], list):
            return data["games"]
    raise ValueError(f"Unsupported Steam library JSON schema in {path}")


def classify_game(entry):
    app_id = int(entry.get("app_id") or entry.get("appid") or 0)
    name = str(entry.get("name") or f"App {app_id}").strip()
    is_vr = bool(entry.get("is_vr"))
    name_low = name.lower()

    if app_id in CURATED_BY_APP_ID:
        tier, engine, runner, notes = CURATED_BY_APP_ID[app_id]
        return {
            "app_id": app_id,
            "name": name,
            "tier": tier,
            "engine": engine,
            "runner": runner,
            "source": "curated_known_engine",
            "notes": notes,
        }

    if is_vr or "[vr]" in name_low or any(name_low == v or v in name_low for v in VR_ONLY_NAMES):
        return {
            "app_id": app_id,
            "name": name,
            "tier": "Unknown/Other",
            "engine": "vr_title",
            "runner": "none",
            "source": "heuristic_metadata",
            "notes": "VR title / metadata flag; out of scope for handheld iOS runner",
        }

    if "rpg maker" in name_low:
        return {
            "app_id": app_id,
            "name": name,
            "tier": "L1",
            "engine": "rpgmaker_mv_mz",
            "runner": "web_rpgm",
            "source": "heuristic_metadata",
            "notes": "Name matches RPG Maker heuristic; verify www/index.html or js/rmmz_core.js on disk",
        }

    return {
        "app_id": app_id,
        "name": name,
        "tier": "Unknown/Other",
        "engine": "uninspected",
        "runner": "x86_madeira",
        "source": "heuristic_metadata",
        "notes": "No curated engine signature; requires local directory inspection via machbox_inspect_game_engine_json",
    }


def render_markdown(results, library_json):
    counts = collections.Counter(r["tier"] for r in results)
    sources = collections.Counter(r["source"] for r in results)
    lines = [
        "# Owned Steam Library Compatibility Scan (MachBox v0.8.1 Track A)",
        "",
        f"- Source JSON: `{library_json}`",
        f"- Total entries: **{len(results)}**",
        f"- Classification basis: `{dict(sources)}` (offline metadata scan — **no** Windows game directories were inspected on disk)",
        "",
        "## Tier Summary",
        "",
        "| Tier | Count | Notes |",
        "|------|------:|-------|",
        f"| **L1** (Godot / Love2D / Web RPGM) | {counts.get('L1', 0)} | Zero-JIT native ARM64 runners |",
        f"| **L2** (FNA / MonoGame / XNA) | {counts.get('L2', 0)} | Zero-JIT MonoVM INTERP_ONLY |",
        f"| **L3** (x86 Madeira fallback) | {counts.get('L3', 0)} | Wine + FEX x86/x86_64 |",
        f"| **Unknown/Other** (VR/Tools/Uninspected) | {counts.get('Unknown/Other', 0)} | Needs directory inspection or out of scope |",
        "",
        "## L1 & L2 Candidates",
        "",
        "| AppID | Name | Tier | Engine | Runner | Source | Notes |",
        "|------:|------|------|--------|--------|--------|-------|",
    ]
    for r in sorted((x for x in results if x["tier"] in ("L1", "L2")), key=lambda x: (x["tier"], x["name"].lower())):
        lines.append(
            f"| {r['app_id']} | {r['name']} | {r['tier']} | `{r['engine']}` | `{r['runner']}` | `{r['source']}` | {r['notes']} |"
        )
    lines += [
        "",
        "## Full Catalog",
        "",
        "| AppID | Name | Tier | Engine | Runner | Source |",
        "|------:|------|------|--------|--------|--------|",
    ]
    for r in sorted(results, key=lambda x: (x["tier"], x["name"].lower())):
        lines.append(
            f"| {r['app_id']} | {r['name']} | {r['tier']} | `{r['engine']}` | `{r['runner']}` | `{r['source']}` |"
        )
    return "\n".join(lines) + "\n"


def main():
    ap = argparse.ArgumentParser(description="Classify owned Steam library JSON into MachBox compatibility tiers.")
    ap.add_argument("--library-json", default=DEFAULT_LIBRARY_JSON)
    ap.add_argument("--out-json", default="")
    ap.add_argument("--out-md", default="")
    args = ap.parse_args()

    games = load_library(args.library_json)
    results = [classify_game(g) for g in games]
    counts = collections.Counter(r["tier"] for r in results)

    summary = {
        "library_json": args.library_json,
        "total": len(results),
        "tier_counts": dict(counts),
        "inspection_mode": "offline_metadata_only",
        "games": results,
    }

    if args.out_json:
        os.makedirs(os.path.dirname(os.path.abspath(args.out_json)), exist_ok=True)
        with open(args.out_json, "w", encoding="utf-8") as f:
            json.dump(summary, f, ensure_ascii=False, indent=2)
    if args.out_md:
        os.makedirs(os.path.dirname(os.path.abspath(args.out_md)), exist_ok=True)
        with open(args.out_md, "w", encoding="utf-8") as f:
            f.write(render_markdown(results, args.library_json))

    print(f"Scanned {len(results)} owned titles (offline metadata only — no game dirs inspected):")
    for tier in ("L1", "L2", "L3", "Unknown/Other"):
        print(f"  {tier:14s}: {counts.get(tier, 0)}")
    print("L1/L2 candidates:")
    for r in sorted((x for x in results if x["tier"] in ("L1", "L2")), key=lambda x: (x["tier"], x["name"].lower())):
        print(f"  [{r['tier']}] {r['app_id']:>7}  {r['name']:20s}  engine={r['engine']:<12s} ({r['source']})")
    return 0


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Build and sign the unified MacContainer.app shell with universal base shims."""
import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
SHIM_DIR = os.path.join(ROOT, "shim")
CONTAINER_DIR = os.path.join(ROOT, "container")
sys.path.insert(0, HERE)
import gap  # noqa: E402

SDK = gap.SDK


def run(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"FAILED: {' '.join(cmd[:8])}...\n{r.stderr[-3000:]}")
    return r.stdout


def overrides(name):
    d = os.path.join(SHIM_DIR, "overrides")
    return sorted(os.path.join(d, f) for f in os.listdir(d)
                  if f == f"{name}.m" or (f.startswith(f"{name}_") and f.endswith(".m")))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out_app")
    ap.add_argument("bundle_id")
    ap.add_argument("--profile", required=True)
    ap.add_argument("--identity", default=os.environ.get("IDENTITY"), required="IDENTITY" not in os.environ)
    ap.add_argument("--team", default=os.environ.get("TEAM"), required="TEAM" not in os.environ)
    ap.add_argument("--no-increased-memory-limit", action="store_true")
    ap.add_argument("--overflow-margin-mb", type=int, default=512)
    a = ap.parse_args()

    out = os.path.abspath(a.out_app)
    tmp = os.path.dirname(out)
    fw_dir = os.path.join(out, "Frameworks")
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(fw_dir, exist_ok=True)
    os.makedirs(tmp, exist_ok=True)

    empty_c = os.path.join(tmp, "mc_empty.c")
    open(empty_c, "w").write("\n")

    common_flags = [
        "xcrun", "-sdk", "iphoneos", "clang", "-fobjc-arc", "-target", "arm64-apple-ios17.0",
        "-dynamiclib", "-Wno-incompatible-library-redeclaration",
        "-framework", "Foundation", "-framework", "UIKit", "-framework", "QuartzCore",
        "-framework", "CoreGraphics", "-framework", "Metal", "-framework", "MetalFX", "-framework", "GameController",
    ]

    specs = [
        ("AppKit", overrides("AppKit"), []),
        ("Cocoa", [empty_c], ["-Wl,-reexport_library," + os.path.join(fw_dir, "libShim_AppKit.dylib")]),
        ("libSystem", overrides("libSystem"), ["-Wl,-reexport_library," + SDK + "/usr/lib/libSystem.B.tbd"]),
        ("CoreGraphics", overrides("CoreGraphics"), ["-F" + SDK + "/System/Library/Frameworks", "-Wl,-reexport_framework,CoreGraphics"]),
        ("CoreVideo", overrides("CoreVideo"), ["-F" + SDK + "/System/Library/Frameworks", "-Wl,-reexport_framework,CoreVideo", "-framework", "CoreVideo"]),
        ("CoreAudio", overrides("CoreAudio"), ["-F" + SDK + "/System/Library/Frameworks", "-Wl,-reexport_framework,CoreAudio", "-framework", "AVFoundation"]),
        ("AudioUnit", overrides("AudioUnit"), ["-F" + SDK + "/System/Library/Frameworks", "-Wl,-reexport_framework,AudioToolbox", "-framework", "AudioToolbox", "-framework", "AVFoundation"]),
        ("IOKit", overrides("IOKit"), ["-F" + SDK + "/System/Library/Frameworks", "-Wl,-reexport_framework,IOKit"]),
        ("Security", overrides("Security"), ["-F" + SDK + "/System/Library/Frameworks", "-Wl,-reexport_framework,Security"]),
        ("Metal", overrides("Metal"), ["-F" + SDK + "/System/Library/Frameworks", "-Wl,-reexport_framework,Metal"]),
        ("Carbon", overrides("Carbon"), []),
        ("libcurl", overrides("libcurl"), []),
        ("libswiftCore", overrides("libswiftCore"), ["-Wl,-reexport_library," + SDK + "/usr/lib/swift/libswiftCore.tbd"]),
    ]

    exported = {}
    for name, srcs, extra in specs:
        dylib = os.path.join(fw_dir, f"libShim_{name}.dylib")
        cmd = [*common_flags, "-install_name", f"@rpath/libShim_{name}.dylib", *extra, *srcs, "-o", dylib]
        run(*cmd)
        syms = sorted(set(run("nm", "-gUj", dylib).split()))
        exported[name] = syms
        print(f"base shim {name}: {len(syms)} exports")

    json.dump({"shims": exported}, open(os.path.join(out, "base_shims.json"), "w"), indent=2)

    cxx_alloc_o = os.path.join(tmp, "mc_cxx_alloc.o")
    run(
        "xcrun", "-sdk", "iphoneos", "clang++", "-std=c++17", "-fobjc-arc", "-target", "arm64-apple-ios17.0",
        "-Wall", "-Werror", "-c",
        os.path.join(CONTAINER_DIR, "cxx_alloc.mm"),
        "-o", cxx_alloc_o,
    )

    exe_path = os.path.join(out, "MacContainer")
    run(
        "xcrun", "-sdk", "iphoneos", "clang", "-fobjc-arc", "-target", "arm64-apple-ios17.0",
        "-Wall", "-Werror",
        "-I", CONTAINER_DIR,
        os.path.join(CONTAINER_DIR, "main.m"),
        os.path.join(CONTAINER_DIR, "cloud_saves.m"),
        os.path.join(CONTAINER_DIR, "lan_import.m"),
        os.path.join(CONTAINER_DIR, "gamepad_nav.m"),
        os.path.join(CONTAINER_DIR, "game_artwork.m"),
        os.path.join(CONTAINER_DIR, "ui_components.m"),
        os.path.join(CONTAINER_DIR, "selfsign.c"),
        cxx_alloc_o,
        "-Wl,-export_dynamic",
        "-Wl,-rpath,@executable_path/Frameworks",
        os.path.join(fw_dir, "libShim_AppKit.dylib"),
        os.path.join(fw_dir, "libShim_libSystem.dylib"),
        "-lc++",
        "-lz",
        "-framework", "Foundation", "-framework", "UIKit", "-framework", "CoreGraphics", "-framework", "Security",
        "-framework", "UniformTypeIdentifiers", "-framework", "QuartzCore",
        "-framework", "Metal", "-framework", "MetalFX", "-framework", "GameController",
        "-o", exe_path,
    )

    plist = plistlib.load(open(os.path.join(SHIM_DIR, "Info-ios.plist"), "rb"))
    plist["UIRequiresFullScreen"] = False
    plist["UIApplicationSceneManifest"]["UIApplicationSupportsMultipleScenes"] = True
    plist["UIApplicationSceneManifest"]["UISceneConfigurations"]["UIWindowSceneSessionRoleApplication"][0]["UISceneDelegateClassName"] = "MCSceneDelegate"
    plist["UIApplicationSceneManifest"]["UISceneConfigurations"]["UIWindowSceneSessionRoleExternalDisplayNonInteractive"] = [{
        "UISceneConfigurationName": "ExternalMirror",
        "UISceneDelegateClassName": "MCExternalMirrorSceneDelegate",
    }]
    plist.update(
        CFBundleExecutable="MacContainer",
        CFBundleDisplayName="MacContainer",
        CFBundleName="MacContainer",
        CFBundleIdentifier=a.bundle_id,
        CFBundleShortVersionString="1.0",
        CFBundleVersion="1",
        UIFileSharingEnabled=True,
        LSSupportsOpeningDocumentsInPlace=True,
        NSLocalNetworkUsageDescription="Receive packed game bundles, signing certificates, and presets over your local network from the Companion app.",
        GCSupportsGameMode=True,
        GCSupportedGameControllers=[{"ProfileName": "ExtendedGamepad"}],
        GCSupportsControllerUserInteraction=True,
        SHIMBackgroundGate=True,
        SHIMMemoryOverflow=True,
        SHIMOverflowMarginMB=a.overflow_margin_mb,
        SHIMInputOverlay=True,
        MetalHudEnabled=True,
        SHIMStats=True,
        SHIMPSOCache=True,
        SHIMControllerReplay=True,
    )
    plistlib.dump(plist, open(os.path.join(out, "Info.plist"), "wb"))

    shutil.copy(a.profile, os.path.join(out, "embedded.mobileprovision"))
    prof_res = subprocess.run(["security", "cms", "-D", "-i", a.profile], capture_output=True)
    prof_ents = plistlib.loads(prof_res.stdout).get("Entitlements", {}) if prof_res.returncode == 0 else {}

    ent_path = os.path.join(tmp, "mc_entitlements.plist")
    ents = plistlib.loads(
        open(os.path.join(SHIM_DIR, "entitlements.plist")).read()
        .replace("TEAM", a.team).replace("BID", a.bundle_id).encode()
    )
    iml_key = "com.apple.developer.kernel.increased-memory-limit"
    if not a.no_increased_memory_limit:
        if iml_key in prof_ents:
            ents[iml_key] = True
            print(f"auto-enabled {iml_key}")
        else:
            print(f"WARNING: profile lacks {iml_key}; signing without it")
    plistlib.dump(ents, open(ent_path, "wb"))

    for f in sorted(os.listdir(fw_dir)):
        run("codesign", "-f", "-s", a.identity, os.path.join(fw_dir, f))
    run("codesign", "-f", "-s", a.identity, "--entitlements", ent_path, out)
    print(f"built and signed {out}")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Build and sign the unified MacContainer.app shell with universal base shims."""
import argparse
import glob
import json
import os
import plistlib
import shutil
import subprocess
import sys
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
SHIM_DIR = os.path.join(ROOT, "shim")
CONTAINER_DIR = os.path.join(ROOT, "container")
sys.path.insert(0, HERE)
import gap  # noqa: E402
import macho  # noqa: E402
import build_madeira_engine  # noqa: E402

os.environ.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")
SDK = gap.get_sdk_path()


def run(*cmd, cwd=None, env=None):
    merged_env = (env if env is not None else os.environ).copy()
    merged_env.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")
    r = subprocess.run(cmd, capture_output=True, text=True, cwd=cwd, env=merged_env)
    if r.returncode:
        sys.exit(f"FAILED: {' '.join(cmd[:8])}...\n{r.stderr[-3000:]}")
    return r.stdout


def ensure_machbox_core_lib(simulator: bool) -> str:
    """Build (or reuse) the Rust machbox-core static library for iOS device/simulator."""
    rust_target = "aarch64-apple-ios-sim" if simulator else "aarch64-apple-ios"
    env = os.environ.copy()
    env.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")
    run(
        "cargo",
        "build",
        "-p",
        "machbox-core",
        "--target",
        rust_target,
        "--release",
        cwd=ROOT,
        env=env,
    )
    lib_path = os.path.join(ROOT, "target", rust_target, "release", "libmachbox_core.a")
    if not os.path.isfile(lib_path):
        sys.exit(f"FAILED: expected static library at {lib_path}")
    return lib_path


def overrides(name):
    d = os.path.join(SHIM_DIR, "overrides")
    return sorted(os.path.join(d, f) for f in os.listdir(d)
                  if f == f"{name}.m" or (f.startswith(f"{name}_") and f.endswith(".m")))


def package_ipa(app_dir, ipa_path):
    """Package a .app bundle into Payload/<AppName>.app inside an .ipa ZIP archive."""
    app_dir = os.path.abspath(app_dir)
    ipa_path = os.path.abspath(ipa_path)
    app_name = os.path.basename(app_dir.rstrip(os.sep))
    os.makedirs(os.path.dirname(ipa_path), exist_ok=True)
    with zipfile.ZipFile(ipa_path, "w", compression=zipfile.ZIP_DEFLATED, allowZip64=True) as zf:
        for root, dirs, files in os.walk(app_dir):
            dirs.sort()
            files.sort()
            for fn in files:
                if fn == ".DS_Store" or fn.startswith("._"):
                    continue
                full = os.path.join(root, fn)
                if os.path.islink(full):
                    continue
                rel = os.path.relpath(full, app_dir).replace(os.sep, "/")
                arc = f"Payload/{app_name}/{rel}"
                zinfo = zipfile.ZipInfo(arc)
                zinfo.compress_type = zipfile.ZIP_DEFLATED
                st = os.stat(full)
                zinfo.external_attr = (st.st_mode & 0xFFFF) << 16
                with open(full, "rb") as f:
                    zf.writestr(zinfo, f.read())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out_app")
    ap.add_argument("bundle_id")
    ap.add_argument("--profile", default=None, help="Path to .mobileprovision (required unless --unsigned)")
    ap.add_argument("--identity", default=os.environ.get("IDENTITY"))
    ap.add_argument("--team", default=os.environ.get("TEAM", ""))
    ap.add_argument("--unsigned", action="store_true", help="Build ad-hoc/unsigned bundle for CI & AltStore/SideStore")
    ap.add_argument("--simulator", action="store_true", help="Build for arm64 iOS Simulator (ad-hoc, no MetalFX)")
    ap.add_argument("--iphone", action="store_true", help="Configure Info.plist for iPhone full-screen landscape mode")
    ap.add_argument("--ipa", default=None, help="Also package Payload/MacContainer.app into an .ipa archive")
    ap.add_argument("--version", default=None, help="CFBundleShortVersionString (defaults to repo VERSION)")
    ap.add_argument("--channel", choices=["stable", "beta"], default=None, help="Release channel (stable or beta)")
    ap.add_argument("--no-increased-memory-limit", action="store_true")
    ap.add_argument("--overflow-margin-mb", type=int, default=512)
    ap.add_argument("--madeira-prebuilt", default=None, help="Optional directory containing prebuilt libMadeiraEngine.dylib + Wine/FEX payload")
    a = ap.parse_args()

    if not a.version:
        ver_file = os.path.join(ROOT, "VERSION")
        a.version = open(ver_file, encoding="utf-8").read().strip() if os.path.isfile(ver_file) else "0.2.2"
    a.version = a.version.lstrip("vV")
    if not a.channel:
        a.channel = "beta" if "-" in a.version else "stable"

    if not a.unsigned and not a.simulator and (not a.profile or not a.identity or not a.team):
        sys.exit("Pass --profile, --identity (or env IDENTITY), and --team (or env TEAM), or pass --unsigned / --simulator")

    sdk_name = "iphonesimulator" if a.simulator else "iphoneos"
    target_triple = "arm64-apple-ios17.0-simulator" if a.simulator else "arm64-apple-ios17.0"
    if a.simulator:
        sdk = run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-path").strip()
        if not sdk or not os.path.isdir(sdk):
            sys.exit("iPhoneSimulator SDK not found via xcrun")
    else:
        sdk = SDK or gap.get_sdk_path(required=True)

    out = os.path.abspath(a.out_app)
    tmp = os.path.dirname(out)
    fw_dir = os.path.join(out, "Frameworks")
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(fw_dir, exist_ok=True)
    os.makedirs(tmp, exist_ok=True)

    empty_c = os.path.join(tmp, "mc_empty.c")
    open(empty_c, "w").write("\n")

    common_flags = [
        "xcrun", "-sdk", sdk_name, "clang", "-fobjc-arc", "-target", target_triple,
        "-dynamiclib", "-Wno-incompatible-library-redeclaration",
        "-O2",
        "-framework", "Foundation", "-framework", "UIKit", "-framework", "QuartzCore",
        "-framework", "CoreGraphics", "-framework", "Metal",
        *([] if a.simulator else ["-framework", "MetalFX"]),
        "-framework", "GameController",
    ]

    specs = [
        ("AppKit", [
            *overrides("AppKit"),
            *sorted(glob.glob(os.path.join(SHIM_DIR, "ns2ble", "*.m"))),
            *sorted(glob.glob(os.path.join(SHIM_DIR, "ns2ble", "*.c"))),
        ], [
            "-I", os.path.join(SHIM_DIR, "overrides"),
            "-I", os.path.join(SHIM_DIR, "ns2ble"),
            "-I", os.path.join(CONTAINER_DIR, "include"),
            "-DGLES_SILENCE_DEPRECATION=1",
            "-framework", "CoreHaptics",
            "-framework", "CoreBluetooth",
            "-framework", "OpenGLES",
        ]),
        ("Cocoa", [empty_c], ["-Wl,-reexport_library," + os.path.join(fw_dir, "libShim_AppKit.dylib")]),
        ("OpenGL", overrides("OpenGL"), ["-DGLES_SILENCE_DEPRECATION=1", "-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,OpenGLES", "-framework", "OpenGLES"]),
        ("libSystem", overrides("libSystem"), ["-Wl,-reexport_library," + sdk + "/usr/lib/libSystem.B.tbd"]),
        ("CoreGraphics", overrides("CoreGraphics"), ["-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,CoreGraphics"]),
        ("CoreVideo", overrides("CoreVideo"), ["-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,CoreVideo", "-framework", "CoreVideo"]),
        ("CoreAudio", overrides("CoreAudio"), ["-Wall", "-Werror", "-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,CoreAudio", "-framework", "AVFoundation"]),
        ("AudioUnit", overrides("AudioUnit"), ["-Wall", "-Werror", "-I", os.path.join(SHIM_DIR, "overrides"), "-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,AudioToolbox", "-framework", "AudioToolbox", "-framework", "AVFoundation"]),
        ("IOKit", overrides("IOKit"), ["-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,IOKit"]),
        ("Security", overrides("Security"), ["-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,Security"]),
        ("Metal", overrides("Metal"), ["-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,Metal"]),
        ("Carbon", overrides("Carbon"), []),
        ("CoreServices", overrides("CoreServices"), ["-Wall", "-Werror", "-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,CoreServices"]),
        ("SystemConfiguration", overrides("SystemConfiguration"), ["-Wall", "-Werror", "-F" + sdk + "/System/Library/Frameworks", "-Wl,-reexport_framework,SystemConfiguration"]),
        ("libcurl", overrides("libcurl"), []),
        ("libswiftCore", overrides("libswiftCore"), ["-Wl,-reexport_library," + sdk + "/usr/lib/swift/libswiftCore.tbd"]),
    ]

    exported = {}
    for name, srcs, extra in specs:
        dylib = os.path.join(fw_dir, f"libShim_{name}.dylib")
        cmd = [*common_flags, "-install_name", f"@rpath/libShim_{name}.dylib", *extra, *srcs, "-o", dylib]
        run(*cmd)
        syms = sorted(macho.get_exported_symbols(dylib))
        exported[name] = syms
        print(f"base shim {name}: {len(syms)} exports")

    json.dump({"shims": exported}, open(os.path.join(out, "base_shims.json"), "w"), indent=2)

    # Pre-bundle native ARM64 engine hosts & offline Steam stub into MacContainer.app/Frameworks/
    run(
        "xcrun", "-sdk", sdk_name, "clang", "-fobjc-arc", "-target", target_triple,
        "-dynamiclib", "-O2", "-Wall", "-Werror",
        "-install_name", "@rpath/libMachBoxShim.dylib",
        "-Wl,-reexport_library," + os.path.join(fw_dir, "libShim_AppKit.dylib"),
        "-Wl,-reexport_library," + os.path.join(fw_dir, "libShim_AudioUnit.dylib"),
        "-Wl,-reexport_library," + os.path.join(fw_dir, "libShim_libSystem.dylib"),
        empty_c,
        "-o", os.path.join(fw_dir, "libMachBoxShim.dylib"),
    )
    run(
        "xcrun", "-sdk", sdk_name, "clang", "-fobjc-arc", "-target", target_triple,
        "-dynamiclib", "-O2", "-Wall", "-Werror",
        "-install_name", "@rpath/libRpgMakerHost.dylib",
        "-framework", "Foundation", "-framework", "UIKit", "-framework", "WebKit",
        os.path.join(HERE, "rpgmaker_host.m"),
        "-o", os.path.join(fw_dir, "libRpgMakerHost.dylib"),
    )
    run(
        "xcrun", "-sdk", sdk_name, "clang", "-fobjc-arc", "-target", target_triple,
        "-dynamiclib", "-O2", "-Wall", "-Werror",
        "-install_name", "@rpath/libFNAHost.dylib",
        "-framework", "Foundation",
        os.path.join(HERE, "fna_host.m"),
        "-o", os.path.join(fw_dir, "libFNAHost.dylib"),
    )
    run(
        "xcrun", "-sdk", sdk_name, "clang", "-target", target_triple,
        "-dynamiclib", "-O2", "-Wall", "-Werror",
        "-install_name", "@rpath/libsteam_api.dylib",
        os.path.join(HERE, "steam_api_stub.c"),
        "-o", os.path.join(fw_dir, "libsteam_api.dylib"),
    )
    opt_fna_dir = os.path.join(HERE, "runners", "fna_ios")
    if os.path.isdir(opt_fna_dir):
        for fn in sorted(os.listdir(opt_fna_dir)):
            if fn.endswith(".dylib"):
                shutil.copy2(os.path.join(opt_fna_dir, fn), os.path.join(fw_dir, fn))

    licenses_dir = os.path.join(out, "LICENSES")
    os.makedirs(licenses_dir, exist_ok=True)
    for lic_src in (
        os.path.join(ROOT, "LICENSE"),
        os.path.join(ROOT, "LICENSE-GPL-3.0.txt"),
        os.path.join(ROOT, "LICENSE-MACHBOX-EXCEPTIONS.md"),
        os.path.join(ROOT, "LICENSE-THIRD-PARTY.md"),
        os.path.join(ROOT, "upstream", "madeira", "LICENSE-EXCEPTION.md"),
        os.path.join(ROOT, "upstream", "madeira", "THIRD-PARTY-NOTICES.md"),
    ):
        if os.path.isfile(lic_src):
            shutil.copy2(lic_src, os.path.join(licenses_dir, os.path.basename(lic_src)))

    madeira_info = build_madeira_engine.build_madeira_engine(
        out_dylib=os.path.join(fw_dir, "libMadeiraEngine.dylib"),
        sdk_name=sdk_name,
        target_triple=target_triple,
        prebuilt_dir=a.madeira_prebuilt,
        mode_file_out=os.path.join(licenses_dir, "madeira_mode.txt"),
    )
    print(f"madeira engine ({madeira_info['mode']}): {madeira_info['output']}")

    cxx_alloc_o = os.path.join(tmp, "mc_cxx_alloc.o")
    run(
        "xcrun", "-sdk", sdk_name, "clang++", "-std=c++17", "-fobjc-arc", "-target", target_triple,
        "-O2", "-Wall", "-Werror", "-c",
        os.path.join(CONTAINER_DIR, "cxx_alloc.mm"),
        "-o", cxx_alloc_o,
    )

    machbox_core_lib = ensure_machbox_core_lib(a.simulator)

    exe_path = os.path.join(out, "MacContainer")
    run(
        "xcrun", "-sdk", sdk_name, "clang", "-fobjc-arc", "-target", target_triple,
        "-O2", "-Wall", "-Werror",
        "-I", CONTAINER_DIR,
        "-I", os.path.join(CONTAINER_DIR, "include"),
        os.path.join(CONTAINER_DIR, "main.m"),
        os.path.join(CONTAINER_DIR, "cloud_saves.m"),
        os.path.join(CONTAINER_DIR, "lan_import.m"),
        os.path.join(CONTAINER_DIR, "gamepad_nav.m"),
        os.path.join(CONTAINER_DIR, "game_artwork.m"),
        os.path.join(CONTAINER_DIR, "ui_components.m"),
        os.path.join(CONTAINER_DIR, "keychain_vault.m"),
        os.path.join(CONTAINER_DIR, "ondevice_packager.m"),
        os.path.join(CONTAINER_DIR, "steam_store_ui.m"),
        os.path.join(CONTAINER_DIR, "shim_loader.m"),
        os.path.join(CONTAINER_DIR, "preflight_guard.m"),
        os.path.join(CONTAINER_DIR, "aot_optimizer.m"),
        os.path.join(CONTAINER_DIR, "thermal_guard.m"),
        os.path.join(CONTAINER_DIR, "unified_hud.m"),
        os.path.join(CONTAINER_DIR, "thermal_guard_core.c"),
        os.path.join(CONTAINER_DIR, "boot_dispatcher.c"),
        os.path.join(CONTAINER_DIR, "crash_blackbox.c"),
        os.path.join(CONTAINER_DIR, "jit_probe.c"),
        os.path.join(CONTAINER_DIR, "selfsign.c"),
        cxx_alloc_o,
        machbox_core_lib,
        "-Wl,-export_dynamic",
        "-Wl,-rpath,@executable_path/Frameworks",
        "-lc++",
        "-lz",
        "-lSystem",
        "-lresolv",
        "-framework", "Foundation", "-framework", "UIKit", "-framework", "CoreGraphics", "-framework", "Security",
        "-framework", "UniformTypeIdentifiers", "-framework", "QuartzCore",
        "-framework", "AVFoundation", "-framework", "CoreImage",
        "-framework", "Metal", *([] if a.simulator else ["-framework", "MetalFX"]), "-framework", "GameController",
        "-o", exe_path,
    )

    plist = plistlib.load(open(os.path.join(SHIM_DIR, "Info-ios.plist"), "rb"))
    if a.iphone:
        plist["UIRequiresFullScreen"] = True
        plist["UISupportedInterfaceOrientations"] = [
            "UIInterfaceOrientationLandscapeLeft",
            "UIInterfaceOrientationLandscapeRight",
        ]
        plist.pop("UISupportedInterfaceOrientations~ipad", None)
    else:
        plist["UIRequiresFullScreen"] = False
    plist["UIApplicationSceneManifest"]["UIApplicationSupportsMultipleScenes"] = True
    plist["UIApplicationSceneManifest"]["UISceneConfigurations"]["UIWindowSceneSessionRoleApplication"][0]["UISceneDelegateClassName"] = "MCSceneDelegate"
    plist["UIApplicationSceneManifest"]["UISceneConfigurations"]["UIWindowSceneSessionRoleExternalDisplayNonInteractive"] = [{
        "UISceneConfigurationName": "ExternalMirror",
        "UISceneDelegateClassName": "MCExternalMirrorSceneDelegate",
    }]
    icons_src = os.path.join(ROOT, "assets", "ios_icons")
    if os.path.isdir(icons_src):
        for fn in sorted(os.listdir(icons_src)):
            if fn.endswith(".png"):
                shutil.copy2(os.path.join(icons_src, fn), os.path.join(out, fn))
        icon_files = ["AppIcon60x60", "AppIcon76x76", "AppIcon83.5x83.5"]
        plist["CFBundleIcons"] = {"CFBundlePrimaryIcon": {"CFBundleIconFiles": icon_files}}
        plist["CFBundleIcons~ipad"] = {"CFBundlePrimaryIcon": {"CFBundleIconFiles": icon_files}}

    plist.update(
        CFBundleExecutable="MacContainer",
        CFBundleDisplayName="MachBox",
        CFBundleName="MachBox",
        CFBundleIdentifier=a.bundle_id,
        CFBundleShortVersionString=a.version,
        CFBundleVersion="22",
        CFBundleURLTypes=[{
            "CFBundleTypeRole": "Editor",
            "CFBundleURLName": a.bundle_id,
            "CFBundleURLSchemes": ["machbox"],
        }],
        MCReleaseChannel=a.channel,
        MCUpdateRepo="fwordnvidia/MachBox",
        UIFileSharingEnabled=True,
        LSSupportsOpeningDocumentsInPlace=True,
        NSLocalNetworkUsageDescription="Receive packed game bundles, signing certificates, and presets over your local network from the Companion app.",
        NSBluetoothAlwaysUsageDescription="连接 Nintendo Switch 2 Joy-Con 2 与 Pro 2 蓝牙手柄（支持单只横握、双只自动拼对、HD 震动与贴桌光学鼠标）。",
        UIBackgroundModes=["bluetooth-central", "audio"],
        LSSupportsGameMode=True,
        CADisableMinimumFrameDurationOnPhone=True,
        GCSupportsGameMode=True,
        GCSupportedGameControllers=[{"ProfileName": "ExtendedGamepad"}],
        GCSupportsControllerUserInteraction=False,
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

    if a.simulator:
        for f in sorted(os.listdir(fw_dir)):
            run("codesign", "-f", "-s", "-", os.path.join(fw_dir, f))
        run("codesign", "-f", "-s", "-", out)
        print(f"built simulator (ad-hoc) {out}")
    elif a.unsigned:
        ent_path = os.path.join(tmp, "mc_entitlements.plist")
        ents = plistlib.loads(
            open(os.path.join(SHIM_DIR, "entitlements.plist")).read()
            .replace("TEAM", "UNSIGNED").replace("BID", a.bundle_id).encode()
        )
        if not a.no_increased_memory_limit:
            ents["com.apple.developer.kernel.increased-memory-limit"] = True
        plistlib.dump(ents, open(ent_path, "wb"))
        for f in sorted(os.listdir(fw_dir)):
            run("codesign", "-f", "-s", "-", os.path.join(fw_dir, f))
        run("codesign", "-f", "-s", "-", "--entitlements", ent_path, out)
        print(f"built unsigned (ad-hoc) {out}")
    else:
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

    if a.ipa:
        package_ipa(out, a.ipa)
        print(f"packaged IPA {a.ipa}")


if __name__ == "__main__":
    main()

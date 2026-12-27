#!/usr/bin/env python3
"""Build and sign the unified MacContainer.app shell with universal base shims."""
import argparse
from datetime import datetime, timezone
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


def ensure_machbox_core_lib(simulator: bool, qa_build: bool = False) -> str:
    """Build (or reuse) the Rust machbox-core static library for iOS device/simulator."""
    rust_target = "aarch64-apple-ios-sim" if simulator else "aarch64-apple-ios"
    env = os.environ.copy()
    env.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")
    cmd = [
        "cargo",
        "build",
        "-p",
        "machbox-core",
        "--target",
        rust_target,
        "--release",
    ]
    if qa_build:
        cmd.extend(["--features", "qa"])
    run(*cmd, cwd=ROOT, env=env)
    lib_path = os.path.join(ROOT, "target", rust_target, "release", "libmachbox_core.a")
    if not os.path.isfile(lib_path):
        sys.exit(f"FAILED: expected static library at {lib_path}")
    return lib_path


def ensure_wg_local_lib(simulator: bool) -> str:
    """Build the minimal zero-tokio Rust WireGuard loopback reflector static library for MachBoxJITHelper.appex only."""
    rust_target = "aarch64-apple-ios-sim" if simulator else "aarch64-apple-ios"
    env = os.environ.copy()
    env.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")
    cmd = [
        "cargo",
        "build",
        "-p",
        "machbox-wg-relay",
        "--lib",
        "--no-default-features",
        "--target",
        rust_target,
        "--release",
    ]
    run(*cmd, cwd=ROOT, env=env)
    lib_path = os.path.join(ROOT, "target", rust_target, "release", "libmachbox_wg_relay.a")
    if not os.path.isfile(lib_path):
        sys.exit(f"FAILED: expected static library at {lib_path}")
    return lib_path


def ensure_rppairing_lib():
    """Return path to libmadeira_rppairing.a, building it if needed."""
    lib_path = os.path.join(ROOT, "upstream", "madeira", "app", "Madeira", "libmadeira_rppairing.a")
    if os.path.isfile(lib_path):
        return lib_path
    build_sh = os.path.join(ROOT, "upstream", "madeira", "build", "rppairing-ios", "build.sh")
    if os.path.isfile(build_sh):
        env = os.environ.copy()
        env.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")
        run("bash", build_sh, env=env)
        if os.path.isfile(lib_path):
            return lib_path
    return None


def _parse_mobileprovision(path):
    r = subprocess.run(["security", "cms", "-D", "-i", path], capture_output=True)
    if r.returncode != 0 or not r.stdout:
        return None
    try:
        return plistlib.loads(r.stdout)
    except Exception:
        return None


def find_jit_helper_profile(team, bundle_id, explicit_path):
    """Find a valid provisioning profile for <bundle_id>.jithelper (or team wildcard)."""
    target_helper_bid = f"{bundle_id}.jithelper"
    if explicit_path:
        if not os.path.isfile(explicit_path):
            sys.exit(f"FAILED: --jit-helper-profile not found: {explicit_path}")
        prof = _parse_mobileprovision(explicit_path)
        app_id = (prof or {}).get("Entitlements", {}).get("application-identifier", "")
        if app_id.startswith(f"{team}.") and not app_id.endswith(".*"):
            return explicit_path, app_id[len(team) + 1 :]
        return explicit_path, target_helper_bid

    prof_dirs = [
        os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles"),
        os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles"),
    ]
    exact_match = None
    wildcard_match = None
    now_utc = datetime.now(timezone.utc)
    for d in prof_dirs:
        if not os.path.isdir(d):
            continue
        for fn in sorted(os.listdir(d)):
            if not fn.endswith(".mobileprovision"):
                continue
            p = os.path.join(d, fn)
            prof = _parse_mobileprovision(p)
            if not prof:
                continue
            exp = prof.get("ExpirationDate")
            if isinstance(exp, datetime):
                exp_utc = exp if exp.tzinfo else exp.replace(tzinfo=timezone.utc)
                if exp_utc <= now_utc:
                    continue
            app_id = prof.get("Entitlements", {}).get("application-identifier", "")
            if app_id == f"{team}.{target_helper_bid}":
                exact_match = (p, target_helper_bid)
                break
            if app_id == f"{team}.*" and not wildcard_match:
                wildcard_match = (p, target_helper_bid)
        if exact_match:
            break
    return exact_match or wildcard_match or (None, None)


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


def build_unsigned_entitlements(bundle_id: str, include_iml: bool = True) -> dict:
    """Build ad-hoc/unsigned entitlements preserving increased-memory-limit and excluding EVA."""
    with open(os.path.join(SHIM_DIR, "entitlements.plist"), encoding="utf-8") as f:
        ent_raw = f.read()
    ents = plistlib.loads(
        ent_raw.replace("TEAM", "UNSIGNED").replace("BID", bundle_id).encode()
    )
    ents.pop("com.apple.developer.kernel.extended-virtual-addressing", None)
    if include_iml:
        ents["com.apple.developer.kernel.increased-memory-limit"] = True
    return ents


def _collect_nested_dylibs(out_app: str) -> list:
    dylibs = []
    for sub in ("d3d12", "gl", "vulkan", "x86_64-opengl"):
        base = os.path.join(out_app, sub)
        if not os.path.isdir(base):
            continue
        for root_dir, _, files in os.walk(base):
            for fn in sorted(files):
                if fn.endswith(".dylib"):
                    dylibs.append(os.path.join(root_dir, fn))
    return dylibs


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
    ap.add_argument("--madeira-prebuilt", default=os.environ.get("MADEIRA_PREBUILT_DIR"), help="Optional directory containing prebuilt libMadeiraEngine.dylib + Wine/FEX payload")
    ap.add_argument("--allow-lightweight-madeira", action="store_true", help="Explicitly allow building a signed device bundle with the lightweight Madeira stub")
    ap.add_argument("--jit-helper-profile", default=None, help="Optional .mobileprovision for PlugIns/MachBoxJITHelper.appex")
    ap.add_argument("--qa-build", action="store_true", help="Compile isolated #if MACHBOX_QA_BUILD harness for automated QA only (stripped in release builds)")
    a = ap.parse_args()

    if not a.version:
        ver_file = os.path.join(ROOT, "VERSION")
        if os.path.isfile(ver_file):
            with open(ver_file, encoding="utf-8") as f:
                a.version = f.read().strip()
        else:
            a.version = "0.2.2"
    a.version = a.version.lstrip("vV")
    if not a.channel:
        a.channel = "beta" if "-" in a.version else "stable"

    if not a.unsigned and not a.simulator and (not a.profile or not a.identity or not a.team):
        sys.exit("Pass --profile, --identity (or env IDENTITY), and --team (or env TEAM), or pass --unsigned / --simulator")

    if not a.unsigned and not a.simulator and not a.madeira_prebuilt:
        default_prebuilt = os.path.join(ROOT, "build", "madeira-prebuilt")
        if os.path.isfile(os.path.join(default_prebuilt, "libMadeiraEngine.dylib")):
            a.madeira_prebuilt = default_prebuilt
            print(f"auto-detected prebuilt Madeira bundle -> {a.madeira_prebuilt}")
        elif not a.allow_lightweight_madeira:
            sys.exit(
                "FAILED: signed physical-device builds require a prebuilt Madeira runtime "
                "(--madeira-prebuilt build/madeira-prebuilt). Run `python3 tools/build_madeira_prebuilt.py` first "
                "or pass --allow-lightweight-madeira if a stub-only diagnostic build is truly intended."
            )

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
    with open(empty_c, "w", encoding="utf-8") as f:
        f.write("\n")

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
            "-framework", "AVFoundation",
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

    with open(os.path.join(out, "base_shims.json"), "w", encoding="utf-8") as f:
        json.dump({"shims": exported}, f, indent=2)
    sdk_idx_src = os.path.join(HERE, "ios_sdk_index.txt.xz")
    if os.path.isfile(sdk_idx_src):
        shutil.copy2(sdk_idx_src, os.path.join(out, "ios_sdk_index.txt.xz"))

    # Pre-bundle native ARM64 engine hosts & offline Steam stub into MacContainer.app/Frameworks/
    run(
        "xcrun", "-sdk", sdk_name, "clang", "-fobjc-arc", "-target", target_triple,
        "-dynamiclib", "-O2", "-Wall", "-Werror",
        "-install_name", "@rpath/libMachBoxNS2.dylib",
        "-I", CONTAINER_DIR,
        "-I", os.path.join(CONTAINER_DIR, "include"),
        "-I", os.path.join(SHIM_DIR, "ns2ble"),
        "-framework", "Foundation", "-framework", "CoreBluetooth",
        os.path.join(CONTAINER_DIR, "ns2_x86_bridge.m"),
        *sorted(glob.glob(os.path.join(SHIM_DIR, "ns2ble", "*.m"))),
        *sorted(glob.glob(os.path.join(SHIM_DIR, "ns2ble", "*.c"))),
        "-o", os.path.join(fw_dir, "libMachBoxNS2.dylib"),
    )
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

    # CP3: bundle the Win64 offline Steamworks bridge so BOOT_MODE_X86 can
    # atomically install the same-process steam_api64 identity proxy and its
    # offline steamclient64.dll into the prefix (machbox_steam_boot.exe remains
    # as a diagnostic fallback artifact only).
    bridge_root = os.path.join(ROOT, "build", "steam_bridge")
    bridge_files = ("steamclient64.dll", "steam_api64.dll", "machbox_steam_boot.exe")
    bridge_missing = [f for f in bridge_files if not os.path.isfile(os.path.join(bridge_root, f))]
    if bridge_missing:
        have_mingw = (
            shutil.which("x86_64-w64-mingw32-gcc")
            or os.path.isfile("/opt/homebrew/bin/x86_64-w64-mingw32-gcc")
            or os.environ.get("MINGW_GCC")
        )
        if have_mingw:
            run(sys.executable, os.path.join(HERE, "build_steam_bridge.py"), "--out-dir", bridge_root)
            bridge_missing = [f for f in bridge_files if not os.path.isfile(os.path.join(bridge_root, f))]
        if bridge_missing:
            print(f"WARN: Win64 Steam bridge not bundled (missing {bridge_missing}; brew install mingw-w64)")
    if not bridge_missing:
        bridge_dst = os.path.join(out, "steam_bridge")
        os.makedirs(bridge_dst, exist_ok=True)
        for f in bridge_files:
            shutil.copy2(os.path.join(bridge_root, f), os.path.join(bridge_dst, f))
        print(f"bundled Win64 Steam bridge -> {bridge_dst}")

    licenses_dir = os.path.join(out, "LICENSES")
    os.makedirs(licenses_dir, exist_ok=True)
    for lic_src in (
        os.path.join(ROOT, "LICENSE"),
        os.path.join(ROOT, "LICENSE-GPL-3.0.txt"),
        os.path.join(ROOT, "LICENSE-MACHBOX-EXCEPTIONS.md"),
        os.path.join(ROOT, "LICENSE-THIRD-PARTY.md"),
        os.path.join(ROOT, "upstream", "madeira", "LICENSE-EXCEPTION.md"),
        os.path.join(ROOT, "upstream", "madeira", "THIRD-PARTY-NOTICES.md"),
        os.path.join(ROOT, "upstream", "madeira", "app", "Madeira", "legal", "LICENSES-rppairing-crates.txt"),
    ):
        if os.path.isfile(lic_src):
            shutil.copy2(lic_src, os.path.join(licenses_dir, os.path.basename(lic_src)))

    madeira_jit_js = os.path.join(ROOT, "upstream", "madeira", "app", "Madeira", "madeira-jit.js")
    if os.path.isfile(madeira_jit_js):
        shutil.copy2(madeira_jit_js, os.path.join(out, "madeira-jit.js"))

    x86_profiles_json = os.path.join(ROOT, "resources", "x86_compat_profiles.json")
    if os.path.isfile(x86_profiles_json):
        shutil.copy2(x86_profiles_json, os.path.join(out, "x86_compat_profiles.json"))
        print(f"bundled x86_compat_profiles.json -> {out}")

    madeira_info = build_madeira_engine.build_madeira_engine(
        out_dylib=os.path.join(fw_dir, "libMadeiraEngine.dylib"),
        sdk_name=sdk_name,
        target_triple=target_triple,
        prebuilt_dir=a.madeira_prebuilt,
        mode_file_out=os.path.join(licenses_dir, "madeira_mode.txt"),
    )
    print(f"madeira engine ({madeira_info['mode']}): {madeira_info['output']}")

    # Embed StikJIT.framework (on device / unsigned IPA) and compile PlugIns/MachBoxJITHelper.appex
    stikjit_xcfw_ios = os.path.join(
        ROOT, "upstream", "madeira", "app", "Frameworks", "StikJIT.xcframework", "ios-arm64"
    )
    stikjit_src_fw = os.path.join(stikjit_xcfw_ios, "StikJIT.framework")
    if not a.simulator and os.path.isdir(stikjit_src_fw):
        stikjit_dst_fw = os.path.join(fw_dir, "StikJIT.framework")
        shutil.rmtree(stikjit_dst_fw, ignore_errors=True)
        os.makedirs(stikjit_dst_fw, exist_ok=True)
        for asset in ("StikJIT", "universal.js", "legacy.js"):
            src_asset = os.path.join(stikjit_src_fw, asset)
            if os.path.isfile(src_asset):
                shutil.copy2(src_asset, os.path.join(stikjit_dst_fw, asset))
        stik_plist = {
            "CFBundleExecutable": "StikJIT",
            "CFBundleIdentifier": f"{a.bundle_id}.StikJIT",
            "CFBundleName": "StikJIT",
            "CFBundlePackageType": "FMWK",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "MinimumOSVersion": "17.4",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
        }
        with open(os.path.join(stikjit_dst_fw, "Info.plist"), "wb") as f:
            plistlib.dump(stik_plist, f)
        print(f"embedded framework StikJIT.framework -> {stikjit_dst_fw}")

    helper_src = os.path.join(CONTAINER_DIR, "jit_helper", "MachBoxJITHelper.swift")
    helper_profile = None
    helper_bid = f"{a.bundle_id}.jithelper"
    embed_helper = False
    if os.path.isfile(helper_src):
        if a.simulator or a.unsigned:
            embed_helper = True
        else:
            helper_profile, matched_bid = find_jit_helper_profile(a.team, a.bundle_id, a.jit_helper_profile)
            if helper_profile and matched_bid:
                helper_bid = matched_bid
                embed_helper = True
            else:
                print(
                    f"WARNING: no provisioning profile found for {a.bundle_id}.jithelper; "
                    "skipping PlugIns/MachBoxJITHelper.appex (built-in StikJIT extension disabled in this signed build)"
                )

    appex_dir = None
    if embed_helper:
        appex_dir = os.path.join(out, "PlugIns", "MachBoxJITHelper.appex")
        os.makedirs(appex_dir, exist_ok=True)
        wg_local_lib = ensure_wg_local_lib(a.simulator)
        wg_bridging = os.path.join(CONTAINER_DIR, "jit_helper", "MachBoxJITHelper-Bridging-Header.h")
        wg_include = os.path.join(ROOT, "crates", "machbox-wg-relay", "include")
        swift_target = "arm64-apple-ios17.4-simulator" if a.simulator else "arm64-apple-ios17.4"
        swift_cmd = [
            "xcrun", "-sdk", sdk_name, "swiftc",
            "-O", "-target", swift_target,
            "-application-extension",
            "-import-objc-header", wg_bridging,
            "-I", wg_include,
            "-framework", "Foundation",
            "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain",
            "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../../Frameworks",
        ]
        if not a.simulator and os.path.isdir(stikjit_src_fw):
            swift_cmd.extend(["-F", stikjit_xcfw_ios, "-framework", "StikJIT"])
        swift_cmd.extend([helper_src, wg_local_lib, "-o", os.path.join(appex_dir, "MachBoxJITHelper")])
        run(*swift_cmd)
        helper_plist = {
            "CFBundleExecutable": "MachBoxJITHelper",
            "CFBundleIdentifier": helper_bid,
            "CFBundleName": "MachBoxJITHelper",
            "CFBundleDisplayName": "MachBoxJITHelper",
            "CFBundlePackageType": "XPC!",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleShortVersionString": a.version,
            "CFBundleVersion": "22",
            "MinimumOSVersion": "17.4",
            "CFBundleSupportedPlatforms": ["iPhoneSimulator" if a.simulator else "iPhoneOS"],
            "NSExtension": {
                "NSExtensionPointIdentifier": "com.apple.ar.viewer",
                "NSExtensionPrincipalClass": "MachBoxJITHelperHandler",
            },
            "XPCService": {
                "_MultipleInstances": True,
            },
        }
        with open(os.path.join(appex_dir, "Info.plist"), "wb") as f:
            plistlib.dump(helper_plist, f)
        print(f"built built-in JIT helper extension ({helper_bid}) -> {appex_dir}")

    cxx_alloc_o = os.path.join(tmp, "mc_cxx_alloc.o")
    run(
        "xcrun", "-sdk", sdk_name, "clang++", "-std=c++17", "-fobjc-arc", "-target", target_triple,
        "-O2", "-Wall", "-Werror", "-c",
        os.path.join(CONTAINER_DIR, "cxx_alloc.mm"),
        "-o", cxx_alloc_o,
    )

    machbox_core_lib = ensure_machbox_core_lib(a.simulator, qa_build=a.qa_build)
    rppairing_lib = None if a.simulator else ensure_rppairing_lib()
    rppairing_inc = os.path.join(ROOT, "upstream", "madeira", "app", "Madeira")
    has_rppairing = bool(rppairing_lib and os.path.isfile(os.path.join(rppairing_inc, "MadeiraRPPairing.h")))
    rppairing_dylib = None
    if has_rppairing:
        rp_exports_path = os.path.join(tmp, "mc_rppairing_exports.txt")
        with open(rp_exports_path, "w", encoding="utf-8") as ef:
            ef.write("\n".join([
                "_madeira_rppairing_new",
                "_madeira_rppairing_port",
                "_madeira_rppairing_service_name",
                "_madeira_rppairing_txt_count",
                "_madeira_rppairing_txt_key",
                "_madeira_rppairing_txt_value",
                "_madeira_rppairing_accept",
                "_madeira_rppairing_cancel",
                "_madeira_rppairing_free",
                "_madeira_rppairing_bytes_free",
                "_madeira_rppairing_string_free",
                "",
            ]))
        rppairing_dylib = os.path.join(fw_dir, "libMadeiraRPPairing.dylib")
        run(
            "xcrun", "-sdk", sdk_name, "clang", "-target", target_triple,
            "-dynamiclib", "-dead_strip",
            "-install_name", "@rpath/libMadeiraRPPairing.dylib",
            f"-Wl,-exported_symbols_list,{rp_exports_path}",
            rppairing_lib,
            "-framework", "Foundation",
            "-framework", "Security",
            "-framework", "CoreFoundation",
            "-framework", "SystemConfiguration",
            "-lresolv",
            "-o", rppairing_dylib,
        )
        run("strip", "-x", rppairing_dylib)
        print(f"built rppairing framework dylib -> {rppairing_dylib}")

    exe_path = os.path.join(out, "MacContainer")
    link_cmd = [
        "xcrun", "-sdk", sdk_name, "clang", "-fobjc-arc", "-target", target_triple,
        "-O2", "-Wall", "-Werror",
        f"-DMACHBOX_HAS_RPPAIRING={1 if has_rppairing else 0}",
        "-I", CONTAINER_DIR,
        "-I", os.path.join(CONTAINER_DIR, "include"),
        *(["-I", rppairing_inc] if has_rppairing else []),
        os.path.join(CONTAINER_DIR, "main.m"),
        os.path.join(CONTAINER_DIR, "cloud_saves.m"),
        os.path.join(CONTAINER_DIR, "lan_import.m"),
        os.path.join(CONTAINER_DIR, "gamepad_nav.m"),
        os.path.join(CONTAINER_DIR, "gamepad_bus.m"),
        os.path.join(CONTAINER_DIR, "game_artwork.m"),
        os.path.join(CONTAINER_DIR, "ui_components.m"),
        os.path.join(CONTAINER_DIR, "keychain_vault.m"),
        os.path.join(CONTAINER_DIR, "ondevice_packager.m"),
        os.path.join(CONTAINER_DIR, "steam_store_ui.m"),
        os.path.join(CONTAINER_DIR, "steam_cloud_manager.m"),
        os.path.join(CONTAINER_DIR, "steam_cloud_manifest_ui.m"),
        os.path.join(CONTAINER_DIR, "steam_workshop_ui.m"),
        os.path.join(CONTAINER_DIR, "steam_online_host.m"),
        os.path.join(CONTAINER_DIR, "storage_manager.m"),
        os.path.join(CONTAINER_DIR, "shim_loader.m"),
        os.path.join(CONTAINER_DIR, "builtin_jit.m"),
        os.path.join(CONTAINER_DIR, "p2p_jit.m"),
        os.path.join(CONTAINER_DIR, "preflight_guard.m"),
        os.path.join(CONTAINER_DIR, "aot_optimizer.m"),
        os.path.join(CONTAINER_DIR, "thermal_guard.m"),
        os.path.join(CONTAINER_DIR, "unified_hud.m"),
        os.path.join(CONTAINER_DIR, "bb_hud_overlay.m"),
        os.path.join(CONTAINER_DIR, "controller_haptics.m"),
        os.path.join(CONTAINER_DIR, "bb_haptics.m"),
        os.path.join(CONTAINER_DIR, "builtin_soft_kbd.m"),
        os.path.join(CONTAINER_DIR, "runtime_doctor.m"),
        os.path.join(CONTAINER_DIR, "usermode_auditor.m"),
        os.path.join(CONTAINER_DIR, "touch_mouse_controller.m"),
        os.path.join(CONTAINER_DIR, "moonlight_absolute_touch_handler.m"),
        os.path.join(CONTAINER_DIR, "moonlight_relative_touch_handler.m"),
        os.path.join(CONTAINER_DIR, "touch_mouse_core.c"),
        os.path.join(CONTAINER_DIR, "builtin_soft_kbd_core.c"),
        os.path.join(CONTAINER_DIR, "diag_ring.c"),
        os.path.join(CONTAINER_DIR, "thermal_guard_core.c"),
        os.path.join(CONTAINER_DIR, "boot_dispatcher.c"),
        os.path.join(CONTAINER_DIR, "bb_fingerprint.c"),
        os.path.join(CONTAINER_DIR, "crash_blackbox.c"),
        os.path.join(CONTAINER_DIR, "jit_probe.c"),
        os.path.join(CONTAINER_DIR, "selfsign.c"),
        os.path.join(CONTAINER_DIR, "ffi_plugin_exports.m"),
        *([f"-DMACHBOX_QA_BUILD=1", os.path.join(CONTAINER_DIR, "qa_harness.m")] if a.qa_build else []),
        cxx_alloc_o,
        machbox_core_lib,
        "-Wl,-u,_machbox_steam_request_encrypted_app_ticket_json",
        "-Wl,-u,_machbox_denuvo_vault_backup_json",
        "-Wl,-u,_machbox_denuvo_vault_restore_json",
        "-Wl,-u,_machbox_denuvo_derive_hwfp_json",
        "-Wl,-u,_machbox_steam_cloud_sync_execute_json",
        "-Wl,-u,_machbox_steam_cloud_inspect_json",
        "-Wl,-u,_machbox_inspect_game_engine_json",
        "-Wl,-u,_machbox_steam_friends_list_json",
        "-Wl,-u,_machbox_x86_resolve_compat_profile_json",
        "-Wl,-u,_machbox_shader_bundle_pack_dir_json",
        "-Wl,-u,_machbox_shader_bundle_verify_file_json",
        "-Wl,-u,_machbox_shader_bundle_unpack_dir_json",
        "-Wl,-u,_machbox_free_string",
        "-Wl,-export_dynamic",
        "-Wl,-rpath,@executable_path/Frameworks",
        "-lc++",
        "-lz",
        "-lSystem",
        "-lresolv",
        "-framework", "Foundation", "-framework", "UIKit", "-framework", "CoreGraphics", "-framework", "CoreText", "-framework", "Security", "-framework", "CFNetwork",
        "-framework", "UniformTypeIdentifiers", "-framework", "QuartzCore",
        "-framework", "AVFoundation", "-framework", "CoreImage",
        "-framework", "UserNotifications", "-framework", "BackgroundTasks", "-framework", "Network",
        "-framework", "Metal", *([] if a.simulator else ["-framework", "MetalFX"]), "-framework", "GameController", "-framework", "CoreHaptics",
        "-o", exe_path,
    ]
    run(*link_cmd)

    with open(os.path.join(SHIM_DIR, "Info-ios.plist"), "rb") as f:
        plist = plistlib.load(f)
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
        LSApplicationQueriesSchemes=[
            "stikdebug",
            "stikjit",
            "wireguard",
            "sing-box",
            "singbox",
            "localdevvpn",
            "sidestore",
            "altstore",
        ],
        MCReleaseChannel=a.channel,
        MCUpdateRepo="fwordnvidia/MachBox",
        UIFileSharingEnabled=True,
        LSSupportsOpeningDocumentsInPlace=True,
        NSBonjourServices=["_remotepairing-pairable-host._tcp", "_machbox-jit-peer._tcp"],
        BGTaskSchedulerPermittedIdentifiers=[f"{a.bundle_id}.pairing.*"],
        NSLocalNetworkUsageDescription="用于从 Companion 桌面伴侣接收游戏包与签名证书、iOS 27 本机免电脑 JIT 配对，以及双机局域网互助开启 JIT。",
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
    with open(os.path.join(out, "Info.plist"), "wb") as f:
        plistlib.dump(plist, f)

    if a.simulator:
        for f in sorted(os.listdir(fw_dir)):
            run("codesign", "-f", "-s", "-", os.path.join(fw_dir, f))
        for d in _collect_nested_dylibs(out):
            run("codesign", "-f", "-s", "-", d)
        if appex_dir:
            run("codesign", "-f", "-s", "-", appex_dir)
        run("codesign", "-f", "-s", "-", out)
        print(f"built simulator (ad-hoc) {out}")
    elif a.unsigned:
        ent_path = os.path.join(tmp, "mc_entitlements.plist")
        ents = build_unsigned_entitlements(a.bundle_id, include_iml=not a.no_increased_memory_limit)
        with open(ent_path, "wb") as f:
            plistlib.dump(ents, f)
        for f in sorted(os.listdir(fw_dir)):
            run("codesign", "-f", "-s", "-", os.path.join(fw_dir, f))
        for d in _collect_nested_dylibs(out):
            run("codesign", "-f", "-s", "-", d)
        if appex_dir:
            helper_ent_path = os.path.join(tmp, "mc_helper_entitlements.plist")
            helper_ents = {
                "application-identifier": f"UNSIGNED.{helper_bid}",
                "get-task-allow": True,
            }
            with open(helper_ent_path, "wb") as f:
                plistlib.dump(helper_ents, f)
            run("codesign", "-f", "-s", "-", "--entitlements", helper_ent_path, appex_dir)
        run("codesign", "-f", "-s", "-", "--entitlements", ent_path, out)
        print(f"built unsigned (ad-hoc) {out}")
    else:
        shutil.copy(a.profile, os.path.join(out, "embedded.mobileprovision"))
        prof_res = subprocess.run(["security", "cms", "-D", "-i", a.profile], capture_output=True)
        prof_ents = plistlib.loads(prof_res.stdout).get("Entitlements", {}) if prof_res.returncode == 0 else {}

        ent_path = os.path.join(tmp, "mc_entitlements.plist")
        with open(os.path.join(SHIM_DIR, "entitlements.plist"), encoding="utf-8") as f:
            ent_raw = f.read()
        ents = plistlib.loads(
            ent_raw.replace("TEAM", a.team).replace("BID", a.bundle_id).encode()
        )
        iml_key = "com.apple.developer.kernel.increased-memory-limit"
        if not a.no_increased_memory_limit:
            if iml_key in prof_ents:
                ents[iml_key] = True
                print(f"auto-enabled {iml_key}")
            else:
                print(f"WARNING: profile lacks {iml_key}; signing without it")
        with open(ent_path, "wb") as f:
            plistlib.dump(ents, f)

        for f in sorted(os.listdir(fw_dir)):
            run("codesign", "-f", "-s", a.identity, os.path.join(fw_dir, f))
        for d in _collect_nested_dylibs(out):
            run("codesign", "-f", "-s", a.identity, d)
        if appex_dir and helper_profile:
            shutil.copy(helper_profile, os.path.join(appex_dir, "embedded.mobileprovision"))
            helper_ent_path = os.path.join(tmp, "mc_helper_entitlements.plist")
            helper_ents = {
                "application-identifier": f"{a.team}.{helper_bid}",
                "com.apple.developer.team-identifier": a.team,
                "get-task-allow": True,
                "keychain-access-groups": [f"{a.team}.*"],
            }
            with open(helper_ent_path, "wb") as f:
                plistlib.dump(helper_ents, f)
            run("codesign", "-f", "-s", a.identity, "--entitlements", helper_ent_path, appex_dir)
        run("codesign", "-f", "-s", a.identity, "--entitlements", ent_path, out)
        print(f"built and signed {out}")

    if a.ipa:
        package_ipa(out, a.ipa)
        print(f"packaged IPA {a.ipa}")


if __name__ == "__main__":
    main()

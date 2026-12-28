#!/usr/bin/env python3
"""Idempotent builder & signer for MachBox L1/L2 standalone zero-JIT iOS ARM64 runners.

Builds & signs:
  - libMachBoxLoveRunner.dylib + libSDL3.dylib  (Love2D 12, pure-interpreter LuaJIT)
  - libMachBoxGodotRunner.dylib                 (Godot 4.6.3-stable, Metal renderer)
  - libMachBoxFnaRunner.dylib                   (FNA/MonoGame INTERP_ONLY)
  - libMachBoxSteamShim.dylib                   (Zero-JIT Steamworks C ABI + luasteam shim)
  - libMachBoxWebRunner.dylib                   (Zero-JIT WKWebView RPG Maker MV/MZ + NW.js runner)

Outputs signed runner bundles into:
  build/runners_ios_ipad/   (Team KJQFM9Q4R2 / 49A7D5F5...)
  build/runners_ios_iphone/ (Team HKB7798C37 / A44C1AD6...)
"""
import argparse
import os
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC_DIR = os.path.join(ROOT, "tools", "runners_src")
INC_DIR = os.path.join(ROOT, "container", "include")

DEFAULT_LOVE_BUILD = "/tmp/love_ios_build/Release-iphoneos"
DEFAULT_LOVE_SRC = "/tmp/ref_love2d/src"
DEFAULT_GODOT_DIR = os.path.expanduser(
    "~/.maccontainer/runners/godot_ios_prebuilt/4.6.3-stable"
)
DEFAULT_GODOT_CUSTOM_DIR = os.path.expanduser(
    "~/.maccontainer/runners/godot_ios_prebuilt/4.6.3-custom-pck"
)

IPAD_IDENTITY = "49A7D5F547D113152D5C446A8E921B79EFC66B75"
IPHONE_IDENTITY = "A44C1AD69700F29D211DAD4831C5D2F4410575CA"
IOS_MIN_VER = "16.0"


def run(cmd, *, cwd=None, check=True):
    print("+", " ".join(cmd), flush=True)
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if check and r.returncode != 0:
        sys.stderr.write(r.stdout[-3000:] + "\n" + r.stderr[-4000:] + "\n")
        raise RuntimeError(f"Command failed (rc={r.returncode}): {cmd[0]}")
    return r


def sdk_path(name="iphoneos"):
    return run(["xcrun", "--sdk", name, "--show-sdk-path"]).stdout.strip()


def verify_dylib(path, expected_team=None):
    info = run(["lipo", "-info", path]).stdout.strip()
    assert "arm64" in info, f"{path}: expected arm64, got {info}"
    vtool = run(["vtool", "-show-build", path]).stdout
    assert ("platform IOS" in vtool or "IOS" in vtool or "LC_VERSION_MIN_IPHONEOS" in vtool), (
        f"{path}: not iOS platform\n{vtool}"
    )
    otool_id = run(["otool", "-D", path]).stdout
    otool_l = run(["otool", "-L", path]).stdout
    otool_deps = "\n".join(otool_l.splitlines()[1:])
    for bad in ("/Users/", "/Volumes/", "/opt/homebrew/", "@rpath/SDL3.framework"):
        assert bad not in otool_deps, f"{path}: forbidden dep {bad}\n{otool_deps}"
    if expected_team:
        cs = run(["codesign", "--verify", "--strict", "--verbose=2", path])
        dv = run(["codesign", "-dv", path]).stderr
        assert f"TeamIdentifier={expected_team}" in dv, f"{path}: wrong team\n{dv}"
        ents = run(["codesign", "-d", "--entitlements", "-", path], check=False).stdout
        assert "get-task-allow" not in ents and "dynamic-codesigning" not in ents, (
            f"{path}: unexpected restricted entitlements"
        )
    print(f"  [VERIFIED] {os.path.basename(path)} ({os.path.getsize(path)/1048576:.2f} MiB) -> {otool_id.splitlines()[-1].strip()}")


def codesign_copy(src_dylib, dst_dylib, identity, expected_team=None, app_id=None):
    os.makedirs(os.path.dirname(dst_dylib), exist_ok=True)
    tmp = dst_dylib + ".tmp"
    shutil.copy2(src_dylib, tmp)
    os.chmod(tmp, 0o755)
    os.replace(tmp, dst_dylib)
    presign_sh = os.path.join(ROOT, "tools", "presign_bb_runner.sh")
    if expected_team and os.path.isfile(presign_sh):
        eff_app_id = app_id or (
            f"{expected_team}.com.kurosaki.macprobe.hkb7798c37"
            if expected_team == "HKB7798C37"
            else f"{expected_team}.com.kurosaki.macprobe"
        )
        env = os.environ.copy()
        env["IDENTITY"] = "TW2J9U83P5" if expected_team == "HKB7798C37" else "CS3NWAM8AX"
        env["TEAM"] = expected_team
        env["APPID"] = eff_app_id
        print(f"+ presign_bb_runner.sh {dst_dylib} (TEAM={expected_team} APPID={eff_app_id})", flush=True)
        r = subprocess.run(["bash", presign_sh, dst_dylib], env=env, capture_output=True, text=True)
        if r.returncode != 0:
            sys.stderr.write(r.stdout + "\n" + r.stderr + "\n")
            raise RuntimeError(f"presign_bb_runner.sh failed for {dst_dylib}")
    else:
        run(["codesign", "--force", "--sign", identity, "--timestamp=none", dst_dylib])
    verify_dylib(dst_dylib, expected_team=expected_team)


def build_love_runner(raw_out_dir, love_build, love_src, sdk):
    os.makedirs(raw_out_dir, exist_ok=True)
    sdl_src = os.path.join(love_build, "SDL3.framework", "SDL3")
    sdl_out = os.path.join(raw_out_dir, "libSDL3.dylib")
    love_out = os.path.join(raw_out_dir, "libMachBoxLoveRunner.dylib")
    for req in (
        sdl_src,
        os.path.join(love_build, "liblove.a"),
        os.path.join(love_build, "libluajit_device.a"),
    ):
        if not os.path.isfile(req):
            raise FileNotFoundError(f"Missing Love2D prebuilt artifact: {req}")

    # Copy SDL3 dynamic library with @loader_path install name so dlopen finds it right beside the runner.
    shutil.copy2(sdl_src, sdl_out)
    os.chmod(sdl_out, 0o755)
    run(["install_name_tool", "-id", "@loader_path/libSDL3.dylib", sdl_out])

    static_libs = [
        "liblove.a",
        "libluajit_device.a",
        "libfreetype_device.a",
        "libharfbuzz_device.a",
        "libmodplug.a",
        "libogg.a",
        "libtheoradec.a",
        "libvorbis.a",
    ]
    lib_flags = []
    for name in static_libs:
        p = os.path.join(love_build, name)
        if os.path.isfile(p):
            lib_flags.append(p)

    src = os.path.join(SRC_DIR, "love_runner_ios.mm")
    cmd = [
        "xcrun", "--sdk", "iphoneos", "clang++",
        "-arch", "arm64",
        f"-mios-version-min={IOS_MIN_VER}",
        "-isysroot", sdk,
        "-dynamiclib",
        "-std=c++17",
        "-O2",
        "-fobjc-arc",
        "-DLOVE_IOS=1",
        "-I", INC_DIR,
        "-I", love_src,
        "-I", os.path.join(love_build, "include"),
        "-F", love_build,
        "-install_name", "@rpath/libMachBoxLoveRunner.dylib",
        "-Wl,-headerpad_max_install_names",
        "-Wl,-u,_machbox_love_runner_launch",
        "-Wl,-ObjC",
        src,
        *lib_flags,
        "-framework", "SDL3",
        "-framework", "AVFoundation",
        "-framework", "AudioToolbox",
        "-framework", "CoreAudio",
        "-framework", "CoreBluetooth",
        "-framework", "CoreGraphics",
        "-framework", "CoreHaptics",
        "-framework", "CoreMedia",
        "-framework", "CoreMotion",
        "-framework", "CoreText",
        "-framework", "CoreVideo",
        "-framework", "Foundation",
        "-framework", "GameController",
        "-framework", "IOKit",
        "-framework", "Metal",
        "-framework", "MetalKit",
        "-framework", "OpenAL",
        "-framework", "OpenGLES",
        "-framework", "QuartzCore",
        "-framework", "Security",
        "-framework", "CoreFoundation",
        "-framework", "UIKit",
        "-framework", "UniformTypeIdentifiers",
        "-lz",
        "-lbz2",
        "-liconv",
        "-lc++",
        "-o", love_out,
    ]
    run(cmd)
    # Rewrite @rpath/SDL3.framework/SDL3 -> @loader_path/libSDL3.dylib
    otool_l = run(["otool", "-L", love_out]).stdout
    for line in otool_l.splitlines()[1:]:
        dep = line.strip().split(" ", 1)[0]
        if "SDL3.framework/SDL3" in dep:
            run(["install_name_tool", "-change", dep, "@loader_path/libSDL3.dylib", love_out])
    # Re-ensure install name
    run(["install_name_tool", "-id", "@rpath/libMachBoxLoveRunner.dylib", love_out])
    return [sdl_out, love_out]


def _static_lib_allows_path_overrides(lib_a):
    needle = b"without support for path overrides"
    chunk_size = 8 * 1024 * 1024
    overlap = len(needle)
    prev = b""
    with open(lib_a, "rb") as f:
        while True:
            buf = f.read(chunk_size)
            if not buf:
                break
            if needle in (prev + buf):
                return False
            prev = buf[-overlap:]
    return True


def build_godot_runner(raw_out_dir, godot_dir, sdk):
    os.makedirs(raw_out_dir, exist_ok=True)
    # Prefer custom-built Godot static lib compiled with disable_path_overrides=no so --main-pack works.
    candidates = [
        os.path.join(DEFAULT_GODOT_CUSTOM_DIR, "libgodot.ios.template_release.arm64.a"),
        os.path.join(DEFAULT_GODOT_CUSTOM_DIR, "libgodot.ios.template_debug.arm64.a"),
        os.path.join(
            godot_dir, "libgodot.ios.template_release.arm64.a",
        ),
        os.path.join(
            godot_dir, "libgodot.ios.template_debug.arm64.a",
        ),
        os.path.join(
            godot_dir, "device_debug", "godot-4.6.3-stable", "bin",
            "libgodot.ios.template_debug.arm64.a",
        ),
        os.path.join(
            godot_dir, "device", "godot-4.6.3-stable", "bin",
            "libgodot.ios.template_release.arm64.a",
        ),
    ]
    lib_a = next((p for p in candidates if os.path.isfile(p)), None)
    if not lib_a:
        raise FileNotFoundError(f"Missing Godot iOS static lib; checked: {candidates}")
    if not _static_lib_allows_path_overrides(lib_a):
        raise RuntimeError(
            f"Godot static lib {lib_a} was compiled with disable_path_overrides=yes "
            f"(contains 'without support for path overrides'); refusing to link."
        )
    print(f"  Using Godot static lib (path overrides ENABLED): {lib_a}", flush=True)

    godot_out = os.path.join(raw_out_dir, "libMachBoxGodotRunner.dylib")
    src = os.path.join(SRC_DIR, "godot_runner_ios.mm")
    vk_stubs = os.path.join(SRC_DIR, "godot_vk_stubs.c")
    vk_stubs_o = os.path.join(raw_out_dir, "godot_vk_stubs.o")
    run([
        "xcrun", "--sdk", "iphoneos", "clang",
        "-arch", "arm64", f"-mios-version-min={IOS_MIN_VER}", "-isysroot", sdk,
        "-O2", "-c", vk_stubs, "-o", vk_stubs_o,
    ])
    dev_dir = run(["xcode-select", "-p"]).stdout.strip()
    swift_toolchain_lib = os.path.join(
        dev_dir, "Toolchains", "XcodeDefault.xctoolchain", "usr", "lib", "swift", "iphoneos"
    )
    swift_sdk_lib = os.path.join(sdk, "usr", "lib", "swift")

    # CRITICAL: do NOT use -force_load or -all_load (avoids pulling in SwiftUI _main!).
    cmd = [
        "xcrun", "--sdk", "iphoneos", "clang++",
        "-arch", "arm64",
        f"-mios-version-min={IOS_MIN_VER}",
        "-isysroot", sdk,
        "-dynamiclib",
        "-std=c++17",
        "-O2",
        "-fobjc-arc",
        "-Wl,-ObjC",
        "-I", INC_DIR,
        "-L", swift_toolchain_lib,
        "-L", swift_sdk_lib,
        "-install_name", "@rpath/libMachBoxGodotRunner.dylib",
        "-Wl,-headerpad_max_install_names",
        "-Wl,-u,_machbox_godot_runner_launch",
        "-Wl,-u,__Z19apple_embedded_mainiPPc",
        "-Wl,-u,__Z21apple_embedded_finishv",
        "-Wl,-u,_OBJC_CLASS_$_GDTViewController",
        "-Wl,-u,_OBJC_CLASS_$_GDTAppDelegateService",
        "-Wl,-u,_gargc",
        "-Wl,-u,_gargv",
        src,
        vk_stubs_o,
        lib_a,
        "-lswiftCompatibility56",
        "-lswiftCompatibilityConcurrency",
        "-framework", "Accelerate",
        "-framework", "AudioToolbox",
        "-framework", "AVFoundation",
        "-framework", "CoreAudio",
        "-framework", "CoreBluetooth",
        "-framework", "CoreGraphics",
        "-framework", "CoreHaptics",
        "-framework", "CoreMedia",
        "-framework", "CoreMotion",
        "-framework", "CoreText",
        "-framework", "CoreVideo",
        "-framework", "Foundation",
        "-framework", "GameController",
        "-framework", "IOSurface",
        "-framework", "Metal",
        "-framework", "MetalFX",
        "-framework", "OpenGLES",
        "-framework", "QuartzCore",
        "-framework", "Security",
        "-framework", "StoreKit",
        "-framework", "SystemConfiguration",
        "-framework", "UIKit",
        "-framework", "UniformTypeIdentifiers",
        "-framework", "WebKit",
        "-lz",
        "-liconv",
        "-lc++",
        "-o", godot_out,
    ]
    run(cmd)
    run(["install_name_tool", "-id", "@rpath/libMachBoxGodotRunner.dylib", godot_out])
    return [godot_out]


def find_mono_bcl_dir():
    for rel in (
        "~/.maccontainer/runners/fna/FNAHost.app/Contents/Resources/ios_runtime/mono_bcl",
        "~/.maccontainer/runners/fna/FNAHost.app/Contents/Resources/mono_bcl",
    ):
        cand = os.path.expanduser(rel)
        if os.path.isdir(cand) and any(fn.endswith(".dll") for fn in os.listdir(cand)):
            return cand
    return None


def sync_mono_bcl(src_bcl, dst_runner_dir):
    dst_bcl = os.path.join(dst_runner_dir, "mono_bcl")
    os.makedirs(dst_bcl, exist_ok=True)
    count = 0
    for fn in sorted(os.listdir(src_bcl)):
        if fn.endswith(".dll"):
            shutil.copy2(os.path.join(src_bcl, fn), os.path.join(dst_bcl, fn))
            count += 1
    print(f"  [OK] synced mono_bcl ({count} .dll assemblies) -> {dst_bcl}")
    return count


def build_fna_runner(raw_out_dir, sdk, love_build=DEFAULT_LOVE_BUILD):
    os.makedirs(raw_out_dir, exist_ok=True)
    sdl_out = os.path.join(raw_out_dir, "libSDL3.dylib")
    faudio_out = os.path.join(raw_out_dir, "libFAudio.dylib")
    fna3d_out = os.path.join(raw_out_dir, "libFNA3D.dylib")
    sdl_src = os.path.join(love_build, "SDL3.framework", "SDL3")
    if not os.path.isfile(sdl_src) and os.path.isfile(sdl_out):
        sdl_src = sdl_out
    faudio_src = "/tmp/fna_ios_faudio_r1/libFAudio.0.26.12.dylib"
    fna3d_src = "/tmp/fna_ios_fna3d_r1/libFNA3D.0.26.12.dylib"
    mono_dev = os.path.expanduser(
        "~/.maccontainer/runners/fna/FNAHost.app/Contents/Resources/ios_runtime/device"
    )
    if not os.path.isfile(faudio_src) and os.path.isfile(faudio_out):
        faudio_src = faudio_out
    if not os.path.isfile(fna3d_src) and os.path.isfile(fna3d_out):
        fna3d_src = fna3d_out
    if not (os.path.isfile(sdl_src) and os.path.isfile(faudio_src) and os.path.isfile(fna3d_src) and os.path.isdir(mono_dev)):
        raise FileNotFoundError(
            "Missing iOS arm64 SDL3/FAudio/FNA3D/Mono artifacts; run cmake iOS builds for FAudio/FNA3D first."
        )
    fna_runner_out = os.path.join(raw_out_dir, "libMachBoxFnaRunner.dylib")
    if os.path.abspath(sdl_src) != os.path.abspath(sdl_out):
        shutil.copy2(sdl_src, sdl_out)
    if os.path.abspath(faudio_src) != os.path.abspath(faudio_out):
        shutil.copy2(faudio_src, faudio_out)
    if os.path.abspath(fna3d_src) != os.path.abspath(fna3d_out):
        shutil.copy2(fna3d_src, fna3d_out)
    os.chmod(sdl_out, 0o755)
    os.chmod(faudio_out, 0o755)
    os.chmod(fna3d_out, 0o755)
    run(["install_name_tool", "-id", "@loader_path/libSDL3.dylib", sdl_out])
    run(["install_name_tool", "-id", "@loader_path/libFAudio.dylib", faudio_out])
    run(["install_name_tool", "-id", "@loader_path/libFNA3D.dylib", fna3d_out])

    src = os.path.join(SRC_DIR, "fna_runner_ios.mm")
    run([
        "xcrun", "--sdk", "iphoneos", "clang++",
        "-arch", "arm64",
        f"-mios-version-min={IOS_MIN_VER}",
        "-isysroot", sdk,
        "-dynamiclib",
        "-std=c++17",
        "-O2",
        "-fobjc-arc",
        "-I", INC_DIR,
        "-install_name", "@rpath/libMachBoxFnaRunner.dylib",
        "-Wl,-headerpad_max_install_names",
        "-Wl,-u,_machbox_fna_runner_launch",
        src,
        "-framework", "Foundation",
        "-framework", "UIKit",
        "-lc++",
        "-o", fna_runner_out,
    ])
    run(["install_name_tool", "-id", "@rpath/libMachBoxFnaRunner.dylib", fna_runner_out])
    outs = [sdl_out, faudio_out, fna3d_out, fna_runner_out]
    for fn in sorted(os.listdir(mono_dev)):
        if fn.endswith(".dylib"):
            src_m = os.path.join(mono_dev, fn)
            dst_m = os.path.join(raw_out_dir, fn)
            shutil.copy2(src_m, dst_m)
            os.chmod(dst_m, 0o755)
            outs.append(dst_m)
    mono_bcl = find_mono_bcl_dir()
    if not mono_bcl:
        raise FileNotFoundError(
            "Missing Mono BCL directory under ~/.maccontainer/runners/fna/FNAHost.app/Contents/Resources/"
        )
    sync_mono_bcl(mono_bcl, raw_out_dir)
    return outs


def build_steam_shim(raw_out_dir, sdk):
    os.makedirs(raw_out_dir, exist_ok=True)
    src = os.path.join(SRC_DIR, "steam_api_ios_shim.c")
    out = os.path.join(raw_out_dir, "libMachBoxSteamShim.dylib")
    run([
        "xcrun", "--sdk", "iphoneos", "clang",
        "-arch", "arm64",
        f"-mios-version-min={IOS_MIN_VER}",
        "-isysroot", sdk,
        "-dynamiclib",
        "-std=c11",
        "-O2",
        "-Wall",
        "-Wextra",
        "-install_name", "@rpath/libMachBoxSteamShim.dylib",
        "-Wl,-headerpad_max_install_names",
        "-Wl,-u,_SteamAPI_Init",
        "-Wl,-u,_SteamAPI_InitFlat",
        "-Wl,-u,_luaopen_luasteam",
        src,
        "-o", out,
    ])
    run(["install_name_tool", "-id", "@rpath/libMachBoxSteamShim.dylib", out])
    return [out]


def build_web_runner(raw_out_dir, sdk):
    os.makedirs(raw_out_dir, exist_ok=True)
    src = os.path.join(SRC_DIR, "web_runner_ios.mm")
    out = os.path.join(raw_out_dir, "libMachBoxWebRunner.dylib")
    run([
        "xcrun", "--sdk", "iphoneos", "clang++",
        "-arch", "arm64",
        f"-mios-version-min={IOS_MIN_VER}",
        "-isysroot", sdk,
        "-dynamiclib",
        "-std=c++17",
        "-O2",
        "-fobjc-arc",
        "-I", INC_DIR,
        "-install_name", "@rpath/libMachBoxWebRunner.dylib",
        "-Wl,-headerpad_max_install_names",
        "-Wl,-u,_machbox_web_runner_launch",
        src,
        "-framework", "WebKit",
        "-framework", "UIKit",
        "-framework", "Foundation",
        "-framework", "GameController",
        "-framework", "CoreGraphics",
        "-framework", "QuartzCore",
        "-o", out,
    ])
    run(["install_name_tool", "-id", "@rpath/libMachBoxWebRunner.dylib", out])
    return [out]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--engines", default="love,godot,fna,steam_shim,web",
                    help="Comma-separated: love,godot,fna,steam_shim,web")
    ap.add_argument("--only", default="",
                    help="Alias for --engines (comma-separated subset)")
    ap.add_argument("--love-build", default=DEFAULT_LOVE_BUILD)
    ap.add_argument("--love-src", default=DEFAULT_LOVE_SRC)
    ap.add_argument("--godot-dir", default=DEFAULT_GODOT_DIR)
    ap.add_argument("--ipad-identity", default=IPAD_IDENTITY)
    ap.add_argument("--iphone-identity", default=IPHONE_IDENTITY)
    ap.add_argument("--skip-iphone-sign", action="store_true")
    args = ap.parse_args()

    eng_spec = args.only if args.only else args.engines
    engines = [e.strip().lower() for e in eng_spec.split(",") if e.strip()]
    sdk = sdk_path("iphoneos")
    raw_dir = os.path.join(ROOT, "build", "runners_ios_raw")
    ipad_dir = os.path.join(ROOT, "build", "runners_ios_ipad")
    iphone_dir = os.path.join(ROOT, "build", "runners_ios_iphone")

    built = []
    steam_shim_outs = []
    web_outs = []
    if "love" in engines:
        print("=== Building Love2D 12 iOS ARM64 Runner ===")
        built.extend(build_love_runner(raw_dir, args.love_build, args.love_src, sdk))
    if "godot" in engines:
        print("=== Building Godot 4.6.3 iOS ARM64 Runner ===")
        built.extend(build_godot_runner(raw_dir, args.godot_dir, sdk))
    if "fna" in engines:
        print("=== Building FNA 26.12 + MonoVM 8.0.34 INTERP_ONLY iOS ARM64 Runner ===")
        built.extend(build_fna_runner(raw_dir, sdk, args.love_build))
    if "steam_shim" in engines:
        print("=== Building Steamworks C ABI + luasteam Shim (iOS ARM64) ===")
        steam_shim_outs = build_steam_shim(raw_dir, sdk)
        built.extend(steam_shim_outs)
    if "web" in engines:
        print("=== Building WKWebView Web / RPG Maker Runner (iOS ARM64) ===")
        web_outs = build_web_runner(raw_dir, sdk)
        built.extend(web_outs)

    def sign_team(team_dir, identity, expected_team):
        for src in built:
            dst = os.path.join(team_dir, os.path.basename(src))
            codesign_copy(src, dst, identity, expected_team=expected_team)
        for src in steam_shim_outs:
            dst_sub = os.path.join(team_dir, "SteamShim", os.path.basename(src))
            codesign_copy(src, dst_sub, identity, expected_team=expected_team)
        for src in web_outs:
            dst_sub = os.path.join(team_dir, "Web", os.path.basename(src))
            codesign_copy(src, dst_sub, identity, expected_team=expected_team)
        if "fna" in engines:
            mono_bcl = find_mono_bcl_dir()
            if mono_bcl:
                sync_mono_bcl(mono_bcl, team_dir)

    print("=== Signing for iPad Pro M2 (KJQFM9Q4R2) ===")
    sign_team(ipad_dir, args.ipad_identity, "KJQFM9Q4R2")

    if not args.skip_iphone_sign:
        print("=== Signing for iPhone Air (HKB7798C37) ===")
        sign_team(iphone_dir, args.iphone_identity, "HKB7798C37")

    print("=== Done ===")


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Compile & link Madeira's iOS C/ObjC/C++ runtime + static archives into libMadeiraEngine.dylib."""
from __future__ import annotations

import argparse
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
CONTAINER_DIR = os.path.join(ROOT, "container")


def run(cmd, env=None):
    merged = (env if env is not None else os.environ).copy()
    merged.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "18.0")
    r = subprocess.run(cmd, capture_output=True, text=True, env=merged)
    if r.returncode != 0:
        sys.exit(f"FAILED: {' '.join(cmd)}\n--- stdout ---\n{r.stdout[-1500:]}\n--- stderr ---\n{r.stderr[-3000:]}")
    return r.stdout


def ensure_denuvo_antidebug_patch(work: str) -> None:
    """Idempotently ensure patches/madeira_denuvo_ntdll_antidebug.patch is applied in `work`."""
    patch_path = os.path.join(ROOT, "patches", "madeira_denuvo_ntdll_antidebug.patch")
    if not os.path.isfile(patch_path):
        sys.exit(f"ERROR: missing Denuvo anti-debug patch: {patch_path}")
    rev_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-R", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if rev_check.returncode == 0:
        print("denuvo anti-debug patch already applied.")
    else:
        fwd_check = subprocess.run(
            ["patch", "--dry-run", "--batch", "-p1", "-d", work, "-i", patch_path],
            capture_output=True,
            text=True,
        )
        if fwd_check.returncode != 0:
            sys.exit(
                f"ERROR: {patch_path} neither cleanly applied nor applicable to {work}.\n"
                f"--- rev stderr ---\n{rev_check.stderr}\n--- fwd stderr ---\n{fwd_check.stderr}"
            )
        apply_res = subprocess.run(
            ["patch", "--batch", "-p1", "-d", work, "-i", patch_path],
            capture_output=True,
            text=True,
        )
        if apply_res.returncode != 0:
            sys.exit(f"ERROR applying {patch_path}:\n{apply_res.stdout}\n{apply_res.stderr}")
        print(f"applied {os.path.relpath(patch_path, ROOT)} to {work}")

    ntdll_lib = os.path.join(work, "app", "Madeira", "libntdll_unix.a")
    ntdll_srcs = [
        os.path.join(work, "build", "ntdll-unix", "process_ios.c"),
        os.path.join(work, "build", "ntdll-unix", "thread_ios.c"),
        os.path.join(work, "build", "ntdll-unix", "signal_arm64_ios.c"),
        os.path.join(work, "wine", "dlls", "ntdll", "unix", "file.c"),
    ]
    if os.path.isfile(ntdll_lib) and any(
        os.path.isfile(s) and os.path.getmtime(s) > os.path.getmtime(ntdll_lib)
        for s in ntdll_srcs
    ):
        build_sh = os.path.join(work, "build", "ntdll-unix", "build.sh")
        if os.path.isfile(build_sh):
            print("rebuilding libntdll_unix.a (sources newer than archive)...")
            run(["bash", build_sh])
        else:
            sys.exit(f"ERROR: libntdll_unix.a stale and {build_sh} missing")


def ensure_x86_perf_tuning_patch(work: str) -> None:
    """Idempotently ensure patches/madeira_x86_perf_tuning.patch is applied in `work`."""
    patch_path = os.path.join(ROOT, "patches", "madeira_x86_perf_tuning.patch")
    if not os.path.isfile(patch_path):
        sys.exit(f"ERROR: missing x86 perf tuning patch: {patch_path}")
    rev_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-R", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if rev_check.returncode == 0:
        print("x86 perf tuning patch already applied.")
        return
    fwd_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if fwd_check.returncode != 0:
        sys.exit(
            f"ERROR: {patch_path} neither cleanly applied nor applicable to {work}.\n"
            f"--- rev stderr ---\n{rev_check.stderr}\n--- fwd stderr ---\n{fwd_check.stderr}"
        )
    apply_res = subprocess.run(
        ["patch", "--batch", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if apply_res.returncode != 0:
        sys.exit(f"ERROR applying {patch_path}:\n{apply_res.stdout}\n{apply_res.stderr}")
    print(f"applied {os.path.relpath(patch_path, ROOT)} to {work}")


def ensure_dxmt_async_readback_patch(work: str) -> None:
    """Idempotently ensure patches/madeira_dxmt_async_readback.patch is applied in `work`."""
    patch_path = os.path.join(ROOT, "patches", "madeira_dxmt_async_readback.patch")
    if not os.path.isfile(patch_path):
        sys.exit(f"ERROR: missing DXMT async readback patch: {patch_path}")
    rev_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-R", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if rev_check.returncode == 0:
        print("dxmt async readback patch already applied.")
        return
    fwd_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if fwd_check.returncode != 0:
        sys.exit(
            f"ERROR: {patch_path} neither cleanly applied nor applicable to {work}.\n"
            f"--- rev stderr ---\n{rev_check.stderr}\n--- fwd stderr ---\n{fwd_check.stderr}"
        )
    apply_res = subprocess.run(
        ["patch", "--batch", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if apply_res.returncode != 0:
        sys.exit(f"ERROR applying {patch_path}:\n{apply_res.stdout}\n{apply_res.stderr}")
    print(f"applied {os.path.relpath(patch_path, ROOT)} to {work}")


def ensure_x86_fi_async_pacer_patch(work: str) -> None:
    """Idempotently ensure patches/madeira_x86_fi_async_pacer.patch is applied in `work`."""
    patch_path = os.path.join(ROOT, "patches", "madeira_x86_fi_async_pacer.patch")
    if not os.path.isfile(patch_path):
        sys.exit(f"ERROR: missing x86 FI async pacer patch: {patch_path}")
    rev_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-R", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if rev_check.returncode == 0:
        print("x86 FI async pacer patch already applied.")
        return
    fwd_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if fwd_check.returncode != 0:
        sys.exit(
            f"ERROR: {patch_path} neither cleanly applied nor applicable to {work}.\n"
            f"--- rev stderr ---\n{rev_check.stderr}\n--- fwd stderr ---\n{fwd_check.stderr}"
        )
    apply_res = subprocess.run(
        ["patch", "--batch", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if apply_res.returncode != 0:
        sys.exit(f"ERROR applying {patch_path}:\n{apply_res.stdout}\n{apply_res.stderr}")
    print(f"applied {os.path.relpath(patch_path, ROOT)} to {work}")


def ensure_dxmt_pso_archive_patch(work: str) -> None:
    """Idempotently ensure patches/madeira_dxmt_pso_archive.patch is applied in `work`."""
    patch_path = os.path.join(ROOT, "patches", "madeira_dxmt_pso_archive.patch")
    if not os.path.isfile(patch_path):
        sys.exit(f"ERROR: missing DXMT PSO archive patch: {patch_path}")
    rev_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-R", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if rev_check.returncode == 0:
        print("dxmt pso archive patch already applied.")
    else:
        fwd_check = subprocess.run(
            ["patch", "--dry-run", "--batch", "-p1", "-d", work, "-i", patch_path],
            capture_output=True,
            text=True,
        )
        if fwd_check.returncode != 0:
            sys.exit(
                f"ERROR: {patch_path} neither cleanly applied nor applicable to {work}.\n"
                f"--- rev stderr ---\n{rev_check.stderr}\n--- fwd stderr ---\n{fwd_check.stderr}"
            )
        apply_res = subprocess.run(
            ["patch", "--batch", "-p1", "-d", work, "-i", patch_path],
            capture_output=True,
            text=True,
        )
        if apply_res.returncode != 0:
            sys.exit(f"ERROR applying {patch_path}:\n{apply_res.stdout}\n{apply_res.stderr}")
        print(f"applied {os.path.relpath(patch_path, ROOT)} to {work}")

    dxmt_lib = os.path.join(work, "app", "Madeira", "libdxmt_combined.a")
    winemetal_src = os.path.join(work, "dxmt", "src", "winemetal", "unix", "winemetal_unix.c")
    if (
        os.path.isfile(dxmt_lib)
        and os.path.isfile(winemetal_src)
        and os.path.getmtime(winemetal_src) > os.path.getmtime(dxmt_lib)
    ):
        build_sh = os.path.join(work, "build", "dxmt-ios", "build.sh")
        if os.path.isfile(build_sh):
            print("rebuilding libdxmt_combined.a (winemetal_unix.c newer than archive)...")
            run(["bash", build_sh])
        else:
            sys.exit(f"ERROR: libdxmt_combined.a stale and {build_sh} missing")


def ensure_cjk_diag_and_unicode_input_patch(work: str) -> None:
    """Idempotently ensure patches/madeira_cjk_diag_and_unicode_input.patch is applied in `work`."""
    patch_path = os.path.join(ROOT, "patches", "madeira_cjk_diag_and_unicode_input.patch")
    if not os.path.isfile(patch_path):
        sys.exit(f"ERROR: missing CJK diag & unicode input patch: {patch_path}")
    rev_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-R", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if rev_check.returncode == 0:
        print("cjk diag & unicode input patch already applied.")
    else:
        fwd_check = subprocess.run(
            ["patch", "--dry-run", "--batch", "-p1", "-d", work, "-i", patch_path],
            capture_output=True,
            text=True,
        )
        if fwd_check.returncode != 0:
            sys.exit(
                f"ERROR: {patch_path} neither cleanly applied nor applicable to {work}.\n"
                f"--- rev stderr ---\n{rev_check.stderr}\n--- fwd stderr ---\n{fwd_check.stderr}"
            )
        apply_res = subprocess.run(
            ["patch", "--batch", "-p1", "-d", work, "-i", patch_path],
            capture_output=True,
            text=True,
        )
        if apply_res.returncode != 0:
            sys.exit(f"ERROR applying {patch_path}:\n{apply_res.stdout}\n{apply_res.stderr}")
        print(f"applied {os.path.relpath(patch_path, ROOT)} to {work}")

    win32u_lib = os.path.join(work, "app", "Madeira", "libwin32u_unix.a")
    win32u_srcs = [
        os.path.join(work, "build", "win32u-unix", "driver_ios.c"),
        os.path.join(work, "wine", "dlls", "win32u", "freetype.c"),
        os.path.join(work, "build", "win32u-unix", "build.sh"),
        os.path.join(work, "build", "freetype-ios", "build", "libfreetype.a"),
    ]
    stale_src = None
    if os.path.isfile(win32u_lib):
        lib_mtime = os.path.getmtime(win32u_lib)
        for src in win32u_srcs:
            if os.path.isfile(src) and os.path.getmtime(src) > lib_mtime:
                stale_src = os.path.basename(src)
                break
    if stale_src is not None:
        build_sh = os.path.join(work, "build", "win32u-unix", "build.sh")
        if os.path.isfile(build_sh):
            print(f"rebuilding libwin32u_unix.a ({stale_src} newer than archive)...")
            run(["bash", build_sh])
        else:
            sys.exit(f"ERROR: libwin32u_unix.a stale and {build_sh} missing")


def ensure_mmdevapi_idempotent_name_patch(work: str) -> None:
    """Idempotently ensure patches/madeira_mmdevapi_idempotent_name.patch is applied in `work`."""
    patch_path = os.path.join(ROOT, "patches", "madeira_mmdevapi_idempotent_name.patch")
    if not os.path.isfile(patch_path):
        sys.exit(f"ERROR: missing mmdevapi idempotent name patch: {patch_path}")
    rev_check = subprocess.run(
        ["patch", "--dry-run", "--batch", "-R", "-p1", "-d", work, "-i", patch_path],
        capture_output=True,
        text=True,
    )
    if rev_check.returncode == 0:
        print("mmdevapi idempotent name patch already applied.")
    else:
        fwd_check = subprocess.run(
            ["patch", "--dry-run", "--batch", "-p1", "-d", work, "-i", patch_path],
            capture_output=True,
            text=True,
        )
        if fwd_check.returncode != 0:
            sys.exit(
                f"ERROR: {patch_path} neither cleanly applied nor applicable to {work}.\n"
                f"--- rev stderr ---\n{rev_check.stderr}\n--- fwd stderr ---\n{fwd_check.stderr}"
            )
        apply_res = subprocess.run(
            ["patch", "--batch", "-p1", "-d", work, "-i", patch_path],
            capture_output=True,
            text=True,
        )
        if apply_res.returncode != 0:
            sys.exit(f"ERROR applying {patch_path}:\n{apply_res.stdout}\n{apply_res.stderr}")
        print(f"applied {os.path.relpath(patch_path, ROOT)} to {work}")

    mmdevapi_src = os.path.join(work, "wine", "dlls", "mmdevapi", "devenum.c")
    mmdevapi_dll = os.path.join(work, "app", "Madeira", "arm64ec-windows", "mmdevapi.dll")
    if (
        os.path.isfile(mmdevapi_src)
        and os.path.isfile(mmdevapi_dll)
        and os.path.getmtime(mmdevapi_src) > os.path.getmtime(mmdevapi_dll)
    ):
        build_sh = os.path.join(work, "build", "wine-pe", "build-modules.sh")
        if os.path.isfile(build_sh):
            print("rebuilding mmdevapi.dll (devenum.c newer than DLL)...")
            run(["bash", build_sh, "mmdevapi"])
        else:
            sys.exit(f"ERROR: mmdevapi.dll stale and {build_sh} missing")


def main():
    ap = argparse.ArgumentParser(description="Build prebuilt libMadeiraEngine.dylib from build/madeira-work")
    ap.add_argument(
        "--work-dir",
        default=os.path.join(ROOT, "build", "madeira-work"),
        help="Isolated Madeira work tree containing compiled .a libraries",
    )
    ap.add_argument(
        "--out-dir",
        default=os.path.join(ROOT, "build", "madeira-prebuilt"),
        help="Output directory where libMadeiraEngine.dylib will be written",
    )
    ap.add_argument("--sdk", default="iphoneos")
    ap.add_argument("--target", default="arm64-apple-ios18.0")
    a = ap.parse_args()

    work = os.path.abspath(a.work_dir)
    out_dir = os.path.abspath(a.out_dir)
    os.makedirs(out_dir, exist_ok=True)
    ensure_denuvo_antidebug_patch(work)
    ensure_x86_perf_tuning_patch(work)
    ensure_dxmt_async_readback_patch(work)
    ensure_x86_fi_async_pacer_patch(work)
    ensure_dxmt_pso_archive_patch(work)
    ensure_cjk_diag_and_unicode_input_patch(work)
    ensure_mmdevapi_idempotent_name_patch(work)
    obj_dir = os.path.join(work, "obj_madeira_engine")
    os.makedirs(obj_dir, exist_ok=True)

    app_madeira = os.path.join(work, "app", "Madeira")
    fex_root = os.path.join(work, "FEX")
    fex_build = os.path.join(fex_root, "build-ios")

    required_archives = [
        os.path.join(fex_build, "FEXCore", "Source", "libFEXCore.a"),
        os.path.join(fex_build, "FEXCore", "Source", "libFEXCore_Base.a"),
        os.path.join(fex_build, "External", "fmt", "libfmt.a"),
        os.path.join(fex_build, "External", "cephes", "libcephes_128bit.a"),
        os.path.join(fex_build, "External", "xxhash", "cmake_unofficial", "libxxhash.a"),
        os.path.join(fex_build, "External", "SoftFloat-3e", "libsoftfloat_3e.a"),
        os.path.join(fex_build, "FEXCore", "Source", "libJemallocLibs.a"),
        os.path.join(app_madeira, "libwineserver.a"),
        os.path.join(app_madeira, "libntdll_unix.a"),
        os.path.join(app_madeira, "libwin32u_unix.a"),
        os.path.join(app_madeira, "libdxmt_combined.a"),
        os.path.join(app_madeira, "libgnutls.a"),
        os.path.join(app_madeira, "libhogweed.a"),
        os.path.join(app_build := app_madeira, "libnettle.a"),
        os.path.join(app_build, "libgmp.a"),
        os.path.join(app_build, "libavformat.a"),
        os.path.join(app_build, "libavcodec.a"),
        os.path.join(app_build, "libswresample.a"),
        os.path.join(app_build, "libavutil.a"),
    ]
    missing = [p for p in required_archives if not os.path.isfile(p)]
    if missing:
        sys.exit("ERROR: missing compiled Madeira static archives:\n  " + "\n  ".join(missing))

    sdk_path = run(["xcrun", "--sdk", a.sdk, "--show-sdk-path"]).strip()
    common_inc = [
        "-isysroot", sdk_path,
        "-target", a.target,
        "-O2",
        "-fPIC",
        "-I", os.path.join(CONTAINER_DIR, "include"),
        "-I", app_madeira,
        "-I", os.path.join(app_madeira, "Winios"),
        "-I", os.path.join(fex_root, "FEXCore", "include"),
        "-I", os.path.join(fex_root, "FEXHeaderUtils"),
        "-I", os.path.join(fex_root, "CodeEmitter"),
        "-I", os.path.join(fex_root, "External", "fmt", "include"),
        "-I", os.path.join(fex_root, "External", "range-v3", "include"),
        "-I", os.path.join(fex_root, "External", "unordered_dense", "include"),
        "-I", fex_build,
        "-I", os.path.join(fex_build, "include"),
        "-I", os.path.join(fex_build, "FEXCore", "Source"),
        "-I", fex_root,
    ]

    sources = [
        (os.path.join(CONTAINER_DIR, "madeira_full_plugin.mm"), "objc++"),
        (os.path.join(app_madeira, "JITAllocator.c"), "c"),
        (os.path.join(app_madeira, "FEXBridge.mm"), "objc++"),
        (os.path.join(app_madeira, "WineServerBridge.m"), "objc"),
        (os.path.join(app_madeira, "WineProcessBridge.m"), "objc"),
        (os.path.join(app_madeira, "wine_stubs.c"), "c"),
        (os.path.join(app_madeira, "PrefixExtractor.c"), "c"),
        (os.path.join(app_madeira, "IOSDisplayShim.m"), "objc"),
        (os.path.join(app_madeira, "Winios", "Winios.m"), "objc"),
        (os.path.join(app_madeira, "Winios", "WiniosGL.m"), "objc"),
        (os.path.join(app_madeira, "Winios", "MetalBackgroundGate.m"), "objc"),
        (os.path.join(app_madeira, "Winios", "BackgroundCPUCap.c"), "c"),
        (os.path.join(app_madeira, "Winios", "WiniosGamepad.c"), "c"),
        (os.path.join(app_madeira, "Winios", "WiniosCursor.c"), "c"),
        (os.path.join(app_madeira, "PadOutput.m"), "objc"),
        (os.path.join(app_madeira, "PhonePointer.m"), "objc"),
        (os.path.join(app_madeira, "DonorPool.m"), "objc"),
    ]

    objs = []
    for src, lang in sources:
        if not os.path.isfile(src):
            sys.exit(f"ERROR: missing source file: {src}")
        base = os.path.basename(src).replace(".", "_")
        obj = os.path.join(obj_dir, f"{base}.o")
        compiler = "clang++" if lang == "objc++" else "clang"
        cmd = ["xcrun", "-sdk", a.sdk, compiler, *common_inc]
        if lang == "objc++":
            cmd += ["-x", "objective-c++", "-std=gnu++20", "-fobjc-arc", "-fblocks"]
        elif lang == "objc":
            cmd += ["-x", "objective-c", "-fobjc-arc", "-fblocks"]
        else:
            cmd += ["-x", "c", "-std=gnu11"]
        cmd += ["-c", src, "-o", obj]
        print(f"compiling {os.path.relpath(src, ROOT)}...")
        run(cmd)
        objs.append(obj)

    out_dylib = os.path.join(out_dir, "libMadeiraEngine.dylib")
    frameworks = [
        "Foundation",
        "UIKit",
        "CoreGraphics",
        "CoreText",
        "ImageIO",
        "Metal",
        "QuartzCore",
        "MetalFX",
        "OpenGLES",
        "IOSurface",
        "IOKit",
        "VideoToolbox",
        "CoreMedia",
        "CoreVideo",
        "AudioToolbox",
        "CoreFoundation",
        "GameController",
        "CoreHaptics",
        "AVFoundation",
        "Security",
    ]
    fw_flags = []
    for fw in frameworks:
        fw_flags.extend(["-framework", fw])

    link_cmd = [
        "xcrun", "-sdk", a.sdk, "clang++",
        "-isysroot", sdk_path,
        "-target", a.target,
        "-dynamiclib",
        "-fobjc-arc",
        "-dead_strip",
        "-install_name", "@rpath/libMadeiraEngine.dylib",
        *objs,
        *required_archives,
        *fw_flags,
        "-lc++",
        "-lz",
        "-lsqlite3",
        "-llzma",
        "-weak-lhvf",
        "-o", out_dylib,
    ]
    print(f"linking {out_dylib}...")
    run(link_cmd)

    exports = run(["xcrun", "dyld_info", "-exports", out_dylib])
    for sym in (
        "_machbox_madeira_abi_version",
        "_machbox_madeira_is_full_runtime",
        "_machbox_madeira_reserve_early_va",
        "_machbox_madeira_adopt_early_va",
        "_machbox_madeira_launch_game",
        "_machbox_madeira_set_metal_layer",
        "_machbox_madeira_set_screen_size",
        "_machbox_madeira_touch_event",
        "_machbox_madeira_is_running",
        "_machbox_madeira_frame_count",
        "_machbox_madeira_get_live_perf",
        "_machbox_madeira_set_gamepad_state",
        "_machbox_madeira_set_gamepad_enabled",
        "_machbox_madeira_set_rumble_enabled",
        "_machbox_madeira_set_rumble_callback",
        "_machbox_madeira_bind_gamepad_slot",
        "_machbox_madeira_inject_unicode_text",
        "_macdrv_functions",
    ):
        if sym not in exports:
            sys.exit(f"ERROR: expected symbol {sym} missing from {out_dylib}")

    undef = run(["xcrun", "nm", "-u", out_dylib])
    bad_undef = [
        ln.strip()
        for ln in undef.splitlines()
        if re.search(r"_(winios|madeira|wine|fex|machbox)_", ln)
    ]
    if bad_undef:
        sys.exit(f"ERROR: unresolved internal symbols in {out_dylib}:\n  " + "\n  ".join(bad_undef[:20]))

    bundle_res = os.path.join(out_dir, "bundle_resources")
    required_res = (
        "prefix-template.tar.gz",
        "arm64ec-windows",
        "i386-windows",
        "d3d12",
        "nls",
        "cacert.pem",
    )
    if not os.path.isdir(bundle_res):
        os.makedirs(bundle_res, exist_ok=True)
    for item in required_res:
        dst_item = os.path.join(bundle_res, item)
        if not os.path.exists(dst_item):
            cand = os.path.join(app_madeira, item)
            if os.path.isdir(cand):
                subprocess.run(["ditto", cand, dst_item], check=True)
            elif os.path.isfile(cand):
                shutil.copy2(cand, dst_item)
        if not os.path.exists(dst_item):
            sys.exit(
                f"ERROR: Madeira prebuilt directory '{bundle_res}' missing required runtime payload '{item}'. "
                f"Ensure upstream/madeira/app/Madeira runtime resources are staged."
            )
    # Refresh freshly rebuilt DXMT & Wine ARM64EC PE DLLs even if bundle_resources already exists.
    for dll in ("d3d11.dll", "dxgi.dll", "d3d10core.dll", "winemetal.dll", "mmdevapi.dll"):
        src_dll = os.path.join(app_madeira, "arm64ec-windows", dll)
        dst_dll = os.path.join(bundle_res, "arm64ec-windows", dll)
        if os.path.isfile(src_dll) and os.path.isdir(os.path.dirname(dst_dll)):
            if not os.path.isfile(dst_dll) or os.path.getmtime(src_dll) > os.path.getmtime(dst_dll) or os.path.getsize(src_dll) != os.path.getsize(dst_dll):
                shutil.copy2(src_dll, dst_dll)
                print(f"synced updated {dll} -> {dst_dll}")

    print(f"built and verified prebuilt Madeira engine -> {out_dylib}")


if __name__ == "__main__":
    main()

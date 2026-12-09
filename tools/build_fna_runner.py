#!/usr/bin/env python3
"""Reproducible builder for MachBox's ARM64 zero-JIT FNAHost.app runner template.

Assembles FNAHost.app containing:
- FNAHost (native arm64 Mach-O host from tools/fna_host.m)
- Microsoft MonoVM .NET 8 runtime (Microsoft.NETCore.App.Runtime.Mono.osx-arm64 8.0.34)
- Native ARM64 libSDL2-2.0.0.dylib & libopenal.1.dylib (thinned from love2d's real SDL2/OpenAL-Soft,
  avoiding Homebrew's sdl2-compat -> SDL3 dependency chain)
- Native ARM64 libFNA3D.0.dylib & libFAudio.0.dylib compiled from FNA-XNA 26.12 tags (-DBUILD_SDL3=OFF)
- Offline ARM64 libsteam_api.dylib C stub (from tools/steam_api_stub.c)
"""
import argparse
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import macho  # noqa: E402

DEFAULT_RUNNERS_ROOT = os.path.expanduser("~/.maccontainer/runners")
MONO_RUNTIME_VERSION = "8.0.34"
MONO_NUPKG_URL = (
    f"https://api.nuget.org/v3-flatcontainer/"
    f"microsoft.netcore.app.runtime.mono.osx-arm64/{MONO_RUNTIME_VERSION}/"
    f"microsoft.netcore.app.runtime.mono.osx-arm64.{MONO_RUNTIME_VERSION}.nupkg"
)
MONO_IOS_SIM_NUPKG_URL = (
    f"https://api.nuget.org/v3-flatcontainer/"
    f"microsoft.netcore.app.runtime.mono.iossimulator-arm64/{MONO_RUNTIME_VERSION}/"
    f"microsoft.netcore.app.runtime.mono.iossimulator-arm64.{MONO_RUNTIME_VERSION}.nupkg"
)
MONO_IOS_DEV_NUPKG_URL = (
    f"https://api.nuget.org/v3-flatcontainer/"
    f"microsoft.netcore.app.runtime.mono.ios-arm64/{MONO_RUNTIME_VERSION}/"
    f"microsoft.netcore.app.runtime.mono.ios-arm64.{MONO_RUNTIME_VERSION}.nupkg"
)
MONO_AOT_CROSS_SIM_URL = (
    f"https://api.nuget.org/v3-flatcontainer/"
    f"microsoft.netcore.app.runtime.aot.osx-arm64.cross.iossimulator-arm64/{MONO_RUNTIME_VERSION}/"
    f"microsoft.netcore.app.runtime.aot.osx-arm64.cross.iossimulator-arm64.{MONO_RUNTIME_VERSION}.nupkg"
)
MONO_AOT_CROSS_DEV_URL = (
    f"https://api.nuget.org/v3-flatcontainer/"
    f"microsoft.netcore.app.runtime.aot.osx-arm64.cross.ios-arm64/{MONO_RUNTIME_VERSION}/"
    f"microsoft.netcore.app.runtime.aot.osx-arm64.cross.ios-arm64.{MONO_RUNTIME_VERSION}.nupkg"
)
FNA_TAG = "26.12"
FNA3D_REPO = "https://github.com/FNA-XNA/FNA3D.git"
FAUDIO_REPO = "https://github.com/FNA-XNA/FAudio.git"
SDL2_HEADERS_URL = "https://github.com/libsdl-org/SDL/archive/refs/tags/release-2.30.11.tar.gz"

MONO_NATIVE_DYLIBS = (
    "libcoreclr.dylib",
    "libSystem.Native.dylib",
    "libSystem.Globalization.Native.dylib",
    "libSystem.IO.Compression.Native.dylib",
    "libSystem.Net.Security.Native.dylib",
    "libSystem.Security.Cryptography.Native.Apple.dylib",
)


class FnaBuilderError(RuntimeError):
    """Raised when FNAHost.app construction fails."""


def _run(cmd, *, cwd=None, err_prefix="Command failed"):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if r.returncode != 0:
        raise FnaBuilderError(f"{err_prefix}: {' '.join(cmd)}\n{r.stderr[-2500:]}\n{r.stdout[-1000:]}")
    return r.stdout


def _download_file(url, dst_path, *, verify_zip=False):
    os.makedirs(os.path.dirname(dst_path), exist_ok=True)
    tmp_path = dst_path + ".part"
    if os.path.isfile(dst_path):
        if not verify_zip:
            return dst_path
        try:
            with zipfile.ZipFile(dst_path, "r") as zf:
                if zf.testzip() is None:
                    return dst_path
        except Exception:
            pass
        try:
            os.remove(dst_path)
        except OSError:
            pass

    if shutil.which("curl"):
        r = subprocess.run(
            ["curl", "-fsSL", "--retry", "3", "--connect-timeout", "15", "-o", tmp_path, url],
            capture_output=True, text=True,
        )
        if r.returncode == 0 and os.path.isfile(tmp_path):
            os.replace(tmp_path, dst_path)
            if verify_zip:
                with zipfile.ZipFile(dst_path, "r") as zf:
                    bad = zf.testzip()
                    if bad:
                        os.remove(dst_path)
                        raise FnaBuilderError(f"Corrupted ZIP member {bad} downloaded from {url}")
            return dst_path

    # Python fallback with chunked read & retry
    last_err = None
    for _attempt in range(3):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "machbox-fna-builder/1.0"})
            with urllib.request.urlopen(req, timeout=60) as resp, open(tmp_path, "wb") as out:
                while True:
                    chunk = resp.read(256 * 1024)
                    if not chunk:
                        break
                    out.write(chunk)
            if verify_zip:
                with zipfile.ZipFile(tmp_path, "r") as zf:
                    if zf.testzip() is not None:
                        raise FnaBuilderError("ZIP integrity verification failed")
            os.replace(tmp_path, dst_path)
            return dst_path
        except Exception as exc:
            last_err = exc
    raise FnaBuilderError(f"Failed to download {url}: {last_err}")


def _ensure_host_binary(dst_bin, runner_dir=None):
    src_m = os.path.join(HERE, "fna_host.m")
    prebuilt = os.path.join(HERE, "runners", "FNAHost")
    if runner_dir:
        cand = os.path.join(os.path.abspath(runner_dir), "FNAHost")
        if os.path.isfile(cand) and "arm64" in macho.macho_archs(cand):
            shutil.copy2(cand, dst_bin)
            os.chmod(dst_bin, 0o755)
            return

    need_compile = not os.path.isfile(prebuilt)
    if not need_compile and os.path.isfile(src_m) and os.path.getmtime(src_m) > os.path.getmtime(prebuilt):
        need_compile = True

    if need_compile or ("arm64" not in macho.macho_archs(prebuilt)):
        if shutil.which("xcrun") and os.path.isfile(src_m):
            os.makedirs(os.path.dirname(prebuilt), exist_ok=True)
            _run([
                "xcrun", "-sdk", "macosx", "clang",
                "-arch", "arm64", "-target", "arm64-apple-macos11.0",
                "-fobjc-arc", "-O2", "-Wall", "-Werror",
                "-framework", "Foundation",
                "-Wl,-headerpad_max_install_names",
                "-Wl,-rpath,@executable_path/../Frameworks",
                src_m, "-o", prebuilt,
            ], err_prefix="Failed compiling fna_host.m")
        elif not os.path.isfile(prebuilt):
            raise FnaBuilderError("Missing tools/runners/FNAHost and xcrun unavailable to compile tools/fna_host.m")

    shutil.copy2(prebuilt, dst_bin)
    os.chmod(dst_bin, 0o755)


def _ensure_steam_stub(dst_dylib, runner_dir=None):
    src_c = os.path.join(HERE, "steam_api_stub.c")
    prebuilt = os.path.join(HERE, "runners", "libsteam_api.dylib")
    if runner_dir:
        cand = os.path.join(os.path.abspath(runner_dir), "libsteam_api.dylib")
        if os.path.isfile(cand) and "arm64" in macho.macho_archs(cand):
            shutil.copy2(cand, dst_dylib)
            return

    need_compile = not os.path.isfile(prebuilt)
    if not need_compile and os.path.isfile(src_c) and os.path.getmtime(src_c) > os.path.getmtime(prebuilt):
        need_compile = True

    if need_compile or ("arm64" not in macho.macho_archs(prebuilt)):
        if shutil.which("xcrun") and os.path.isfile(src_c):
            os.makedirs(os.path.dirname(prebuilt), exist_ok=True)
            _run([
                "xcrun", "-sdk", "macosx", "clang",
                "-arch", "arm64", "-target", "arm64-apple-macos11.0",
                "-dynamiclib", "-install_name", "@rpath/libsteam_api.dylib",
                "-Wl,-headerpad_max_install_names",
                "-O2", "-Wall", "-Werror",
                src_c, "-o", prebuilt,
            ], err_prefix="Failed compiling steam_api_stub.c")
        elif not os.path.isfile(prebuilt):
            raise FnaBuilderError("Missing tools/runners/libsteam_api.dylib and xcrun unavailable")

    shutil.copy2(prebuilt, dst_dylib)


def _extract_mono_runtime(cache_dir, fw_dir, bcl_dir):
    nupkg_path = os.path.join(cache_dir, f"mono-osx-arm64-{MONO_RUNTIME_VERSION}.nupkg")
    _download_file(MONO_NUPKG_URL, nupkg_path, verify_zip=True)
    os.makedirs(fw_dir, exist_ok=True)
    os.makedirs(bcl_dir, exist_ok=True)

    native_prefix = "runtimes/osx-arm64/native/"
    bcl_prefix = "runtimes/osx-arm64/lib/net8.0/"
    wanted_native = set(MONO_NATIVE_DYLIBS)
    with zipfile.ZipFile(nupkg_path, "r") as zf:
        for name in zf.namelist():
            if name.startswith(native_prefix):
                bn = name[len(native_prefix):]
                if bn in wanted_native:
                    dst = os.path.join(fw_dir, bn)
                    with zf.open(name) as src, open(dst, "wb") as out:
                        shutil.copyfileobj(src, out)
                    os.chmod(dst, 0o755)
                elif bn == "System.Private.CoreLib.dll":
                    dst = os.path.join(bcl_dir, bn)
                    with zf.open(name) as src, open(dst, "wb") as out:
                        shutil.copyfileobj(src, out)
            elif name.startswith(bcl_prefix) and name.lower().endswith(".dll"):
                bn = os.path.basename(name)
                if bn:
                    dst = os.path.join(bcl_dir, bn)
                    with zf.open(name) as src, open(dst, "wb") as out:
                        shutil.copyfileobj(src, out)

    if shutil.which("install_name_tool"):
        for bn in MONO_NATIVE_DYLIBS:
            p = os.path.join(fw_dir, bn)
            if os.path.isfile(p):
                _run(["install_name_tool", "-id", f"@rpath/{bn}", p], err_prefix="install_name_tool failed")


def _extract_sdl2_and_openal(fw_dir):
    import engine_repack as er  # lazy import to avoid circular dependency

    love_app = er.resolve_love2d_runner(allow_download=True)
    sdl2_fat = os.path.join(love_app, "Contents", "Frameworks", "SDL2.framework", "Versions", "A", "SDL2")
    oal_fat = os.path.join(love_app, "Contents", "Frameworks", "OpenAL-Soft.framework", "Versions", "A", "OpenAL-Soft")
    if not os.path.isfile(sdl2_fat):
        raise FnaBuilderError(f"Missing real ARM64 SDL2 binary in {love_app}")

    dst_sdl = os.path.join(fw_dir, "libSDL2-2.0.0.dylib")
    archs = macho.macho_archs(sdl2_fat)
    if "arm64" not in archs:
        raise FnaBuilderError(f"SDL2 binary lacks arm64 slice: {sdl2_fat}")
    if len(archs) > 1 and shutil.which("lipo"):
        _run(["lipo", "-thin", "arm64", sdl2_fat, "-output", dst_sdl], err_prefix="lipo SDL2 failed")
    else:
        shutil.copy2(sdl2_fat, dst_sdl)
    os.chmod(dst_sdl, 0o755)
    if shutil.which("install_name_tool"):
        _run(["install_name_tool", "-id", "@rpath/libSDL2-2.0.0.dylib", dst_sdl], err_prefix="install_name_tool SDL2")

    if os.path.isfile(oal_fat) and "arm64" in macho.macho_archs(oal_fat):
        dst_oal = os.path.join(fw_dir, "libopenal.1.dylib")
        oarchs = macho.macho_archs(oal_fat)
        if len(oarchs) > 1 and shutil.which("lipo"):
            _run(["lipo", "-thin", "arm64", oal_fat, "-output", dst_oal], err_prefix="lipo OpenAL failed")
        else:
            shutil.copy2(oal_fat, dst_oal)
        os.chmod(dst_oal, 0o755)
        if shutil.which("install_name_tool"):
            _run(["install_name_tool", "-id", "@rpath/libopenal.1.dylib", dst_oal], err_prefix="install_name_tool OpenAL")


def _resolve_sdl2_headers(cache_dir):
    for cand in ("/opt/homebrew/opt/sdl2/include/SDL2", "/usr/local/opt/sdl2/include/SDL2"):
        if os.path.isfile(os.path.join(cand, "SDL.h")):
            return cand
    inc_dir = os.path.join(cache_dir, "sdl2_headers", "SDL2")
    if os.path.isfile(os.path.join(inc_dir, "SDL.h")):
        return inc_dir
    tgz = os.path.join(cache_dir, "SDL-2.30.11.tar.gz")
    _download_file(SDL2_HEADERS_URL, tgz)
    extract_tmp = os.path.join(cache_dir, "_sdl2_hdr_tmp")
    shutil.rmtree(extract_tmp, ignore_errors=True)
    os.makedirs(extract_tmp, exist_ok=True)
    _run(["tar", "-xzf", tgz, "-C", extract_tmp], err_prefix="tar SDL2 headers failed")
    for root, _dirs, files in os.walk(extract_tmp):
        if "SDL.h" in files:
            os.makedirs(os.path.dirname(inc_dir), exist_ok=True)
            shutil.copytree(root, inc_dir, dirs_exist_ok=True)
            break
    shutil.rmtree(extract_tmp, ignore_errors=True)
    if not os.path.isfile(os.path.join(inc_dir, "SDL.h")):
        raise FnaBuilderError("Failed to locate SDL2 C headers")
    return inc_dir


def _rewrite_sdl2_dep(dylib_path, new_id):
    if not shutil.which("install_name_tool"):
        return
    _run(["install_name_tool", "-id", new_id, dylib_path], err_prefix=f"install_name_tool -id {dylib_path}")
    out = _run(["otool", "-L", dylib_path], err_prefix="otool -L failed")
    for line in out.splitlines()[1:]:
        dep = line.strip().split(" ", 1)[0]
        if not dep or dep == new_id:
            continue
        low = dep.lower()
        if "sdl2" in low and dep != "@rpath/libSDL2-2.0.0.dylib":
            _run(
                ["install_name_tool", "-change", dep, "@rpath/libSDL2-2.0.0.dylib", dylib_path],
                err_prefix=f"install_name_tool -change {dep}",
            )


def _find_built_dylib(build_dir, prefix):
    cands = []
    for root, _dirs, files in os.walk(build_dir):
        for fn in files:
            if fn.startswith(prefix) and fn.endswith(".dylib") and not os.path.islink(os.path.join(root, fn)):
                cands.append(os.path.join(root, fn))
    if not cands:
        raise FnaBuilderError(f"Built {prefix}*.dylib not found under {build_dir}")
    # Prefer longest versioned filename or 0-prefixed soname
    cands.sort(key=lambda p: (-len(os.path.basename(p)), p))
    return cands[0]


def _build_fna_native_lib(name, repo_url, tag, out_name, sdl2_inc, sdl2_lib, native_cache, src_cache, fw_dir):
    cached = os.path.join(native_cache, out_name)
    if os.path.isfile(cached) and "arm64" in macho.macho_archs(cached):
        dst = os.path.join(fw_dir, out_name)
        shutil.copy2(cached, dst)
        os.chmod(dst, 0o755)
        return dst

    if not shutil.which("cmake") or not shutil.which("git"):
        raise FnaBuilderError(f"cmake and git are required to build {name} {tag}")

    repo_dir = os.path.join(src_cache, f"{name}-{tag}")
    if not os.path.isdir(repo_dir):
        _run(
            ["git", "clone", "--depth", "1", "--recursive", "--branch", tag, repo_url, repo_dir],
            err_prefix=f"git clone {name}",
        )
    build_dir = os.path.join(src_cache, f"build-{name}-{tag}")
    shutil.rmtree(build_dir, ignore_errors=True)
    os.makedirs(build_dir, exist_ok=True)

    gen = ["-G", "Ninja"] if shutil.which("ninja") else []
    extra = ["-DBUILD_UTILS=OFF", "-DBUILD_TESTS=OFF"] if name == "FAudio" else ["-DTRACING_SUPPORT=OFF"]
    cmake_cmd = [
        "cmake", *gen, "-S", repo_dir, "-B", build_dir,
        "-DCMAKE_BUILD_TYPE=Release",
        "-DBUILD_SHARED_LIBS=ON",
        "-DBUILD_SDL3=OFF",
        "-DCMAKE_OSX_ARCHITECTURES=arm64",
        "-DCMAKE_OSX_DEPLOYMENT_TARGET=11.0",
        "-DCMAKE_INSTALL_NAME_DIR=@rpath",
        "-DCMAKE_SHARED_LINKER_FLAGS=-Wl,-headerpad_max_install_names",
        f"-DSDL2_INCLUDE_DIRS={sdl2_inc}",
        f"-DSDL2_LIBRARIES={sdl2_lib}",
        *extra,
    ]
    _run(cmake_cmd, err_prefix=f"cmake configure {name}")
    _run(["cmake", "--build", build_dir, "--config", "Release", "-j", "8"], err_prefix=f"cmake build {name}")

    built = _find_built_dylib(build_dir, f"lib{name}")
    os.makedirs(native_cache, exist_ok=True)
    shutil.copy2(built, cached)
    os.chmod(cached, 0o755)
    _rewrite_sdl2_dep(cached, f"@rpath/{out_name}")

    # Sanity check: ensure zero Homebrew / SDL3 dependencies leaked into built binary
    deps = _run(["otool", "-L", cached], err_prefix=f"otool {out_name}")
    for line in deps.splitlines()[1:]:
        dep = line.strip().split(" ", 1)[0]
        if "/opt/homebrew" in dep or "/usr/local/" in dep or "SDL3" in dep:
            raise FnaBuilderError(f"Disallowed dependency leaked into {out_name}: {dep}")

    dst = os.path.join(fw_dir, out_name)
    shutil.copy2(cached, dst)
    os.chmod(dst, 0o755)
    return dst


def _stage_ios_runtime_target(
    cache_dir, bcl_dir, native_cache, out_dir, *,
    target_key, runtime_url, runtime_rid, aot_url, sdk_name, target_triple
):
    """Extract native Mono iOS/Simulator dylibs and build matching Corlib AOT trampoline dylib."""
    os.makedirs(out_dir, exist_ok=True)
    rt_nupkg = os.path.join(cache_dir, f"mono-{runtime_rid}-{MONO_RUNTIME_VERSION}.nupkg")
    _download_file(runtime_url, rt_nupkg, verify_zip=True)

    prefix = f"runtimes/{runtime_rid}/native/"
    ilgen_static_member = f"{prefix}libmono-component-marshal-ilgen-static.a"
    with zipfile.ZipFile(rt_nupkg, "r") as zf:
        names = set(zf.namelist())
        for name in names:
            if not name.startswith(prefix) or not name.endswith(".dylib"):
                continue
            bn = os.path.basename(name)
            if not bn:
                continue
            dst = os.path.join(out_dir, bn)
            with zf.open(name) as src, open(dst, "wb") as out:
                shutil.copyfileobj(src, out)
            os.chmod(dst, 0o755)

        target_cache = os.path.join(native_cache, target_key)
        os.makedirs(target_cache, exist_ok=True)
        ilgen_name = "libmono-component-marshal-ilgen.dylib"
        dst_ilgen = os.path.join(out_dir, ilgen_name)
        monosgen_name = "libmonosgen-2.0.dylib"
        dst_monosgen = os.path.join(out_dir, monosgen_name)
        cached_monosgen = os.path.join(target_cache, monosgen_name)
        monosgen_static = f"{prefix}libmonosgen-2.0.a"
        if not os.path.isfile(dst_ilgen) and ilgen_static_member in names and monosgen_static in names:
            if not (os.path.isfile(cached_monosgen) and "arm64" in macho.macho_archs(cached_monosgen)):
                if not shutil.which("xcrun"):
                    raise FnaBuilderError(f"xcrun/clang required to link {target_key} {monosgen_name}")
                force_libs = [
                    "libmonosgen-2.0.a",
                    "libmono-component-marshal-ilgen-static.a",
                    "libmono-component-debugger-stub-static.a",
                    "libmono-component-diagnostics_tracing-stub-static.a",
                    "libmono-component-hot_reload-stub-static.a",
                ]
                extra_libs = [
                    "libSystem.Globalization.Native.a",
                    "libicui18n.a",
                    "libicuuc.a",
                    "libicudata.a",
                ]
                with tempfile.TemporaryDirectory(prefix=f"mc_mono_{target_key}_") as td:
                    force_paths = [zf.extract(f"{prefix}{lib}", td) for lib in force_libs if f"{prefix}{lib}" in names]
                    extra_paths = [zf.extract(f"{prefix}{lib}", td) for lib in extra_libs if f"{prefix}{lib}" in names]
                    _run([
                        "xcrun", "-sdk", sdk_name, "clang",
                        "-arch", "arm64", "-target", target_triple,
                        "-dynamiclib", "-install_name", f"@rpath/{monosgen_name}",
                        "-Wl,-rpath,@loader_path", "-Wl,-headerpad_max_install_names",
                        *[f"-Wl,-force_load,{p}" for p in force_paths],
                        *extra_paths,
                        "-framework", "CoreFoundation", "-framework", "Foundation",
                        "-lz", "-lc++", "-lobjc",
                        "-o", cached_monosgen,
                    ], err_prefix=f"clang failed linking {target_key} {monosgen_name} with marshal-ilgen")
            shutil.copy2(cached_monosgen, dst_monosgen)
            os.chmod(dst_monosgen, 0o755)

    # Best-effort: add @loader_path rpath on component & MonoVM dylibs so runtime dlopen resolves siblings
    if shutil.which("install_name_tool") and shutil.which("otool"):
        for fn in os.listdir(out_dir):
            if not fn.endswith(".dylib"):
                continue
            if fn != "libmonosgen-2.0.dylib" and not fn.startswith("libmono-component-"):
                continue
            p = os.path.join(out_dir, fn)
            info = subprocess.run(["otool", "-l", p], capture_output=True, text=True, encoding="utf-8", errors="replace")
            if "@loader_path" not in info.stdout:
                subprocess.run(["install_name_tool", "-add_rpath", "@loader_path", p], capture_output=True)

    corlib_dll = os.path.join(bcl_dir, "System.Private.CoreLib.dll")
    aot_name = "libSystem.Private.CoreLib.aot.dylib"
    cached_aot = os.path.join(target_cache, aot_name)
    dst_aot = os.path.join(out_dir, aot_name)

    need_build = not (os.path.isfile(cached_aot) and "arm64" in macho.macho_archs(cached_aot))
    if not need_build and os.path.isfile(corlib_dll) and os.path.getmtime(corlib_dll) > os.path.getmtime(cached_aot):
        need_build = True

    if need_build:
        if not shutil.which("xcrun"):
            raise FnaBuilderError(f"xcrun/clang required to assemble {target_key} {aot_name}")
        cross_bin = os.path.join(cache_dir, f"mono-aot-cross-{target_key}")
        if not (os.path.isfile(cross_bin) and "arm64" in macho.macho_archs(cross_bin)):
            aot_nupkg = os.path.join(cache_dir, f"mono-aot-cross-{target_key}-{MONO_RUNTIME_VERSION}.nupkg")
            _download_file(aot_url, aot_nupkg, verify_zip=True)
            with zipfile.ZipFile(aot_nupkg, "r") as zf:
                with zf.open("tools/mono-aot-cross") as src, open(cross_bin, "wb") as out:
                    shutil.copyfileobj(src, out)
            os.chmod(cross_bin, 0o755)

        asm_s = os.path.join(cache_dir, f"corlib_static_aot_{target_key}.s")
        env = os.environ.copy()
        env["MONO_PATH"] = bcl_dir
        r = subprocess.run([
            cross_bin,
            "--aot=interp,static,asmonly,"
            "nimt-trampolines=2048,ntrampolines=2048,"
            "nrgctx-trampolines=2048,nrgctx-fetch-trampolines=2048,"
            "ngsharedvt-trampolines=2048,nftnptr-arg-trampolines=2048,"
            f"outfile={asm_s}",
            corlib_dll,
        ], env=env, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if r.returncode != 0 or not os.path.isfile(asm_s):
            raise FnaBuilderError(f"mono-aot-cross ({target_key}) failed:\n{r.stderr[-1500:]}\n{r.stdout[-1000:]}")

        _run([
            "xcrun", "-sdk", sdk_name, "clang",
            "-arch", "arm64", "-target", target_triple,
            "-dynamiclib", "-install_name", f"@rpath/{aot_name}",
            "-Wl,-headerpad_max_install_names",
            asm_s, "-o", cached_aot,
        ], err_prefix=f"clang failed assembling {target_key} corlib AOT dylib")
        try:
            os.remove(asm_s)
        except OSError:
            pass

    shutil.copy2(cached_aot, dst_aot)
    os.chmod(dst_aot, 0o755)


def _stage_ios_bcl(cache_dir, ios_bcl_dir):
    """Extract iOS BCL assemblies + iOS System.Private.CoreLib.dll from mono-ios-arm64 nupkg."""
    ios_nupkg = os.path.join(cache_dir, f"mono-ios-arm64-{MONO_RUNTIME_VERSION}.nupkg")
    _download_file(MONO_IOS_DEV_NUPKG_URL, ios_nupkg, verify_zip=True)
    os.makedirs(ios_bcl_dir, exist_ok=True)
    bcl_prefix = "runtimes/ios-arm64/lib/net8.0/"
    corlib_member = "runtimes/ios-arm64/native/System.Private.CoreLib.dll"
    with zipfile.ZipFile(ios_nupkg, "r") as zf:
        for name in zf.namelist():
            if name.startswith(bcl_prefix) and name.endswith(".dll"):
                bn = os.path.basename(name)
            elif name == corlib_member:
                bn = "System.Private.CoreLib.dll"
            else:
                continue
            if not bn:
                continue
            dst = os.path.join(ios_bcl_dir, bn)
            with zf.open(name) as src, open(dst, "wb") as out:
                shutil.copyfileobj(src, out)


def _find_method_il_offset(data, method_name):
    """Locate a MethodDef body file offset in a managed PE assembly via ECMA-335 metadata."""
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    num_sec = struct.unpack_from("<H", data, pe_off + 6)[0]
    opt_sz = struct.unpack_from("<H", data, pe_off + 20)[0]
    opt_off = pe_off + 24
    magic = struct.unpack_from("<H", data, opt_off)[0]
    dd_off = opt_off + (112 if magic == 0x20B else 96)
    clr_rva, _ = struct.unpack_from("<II", data, dd_off + 14 * 8)

    secs = []
    sec_off = opt_off + opt_sz
    for i in range(num_sec):
        _, vsz, va, rsz, rptr = struct.unpack_from("<8sIIII", data, sec_off + i * 40)
        secs.append((va, vsz, rptr, rsz))

    def rva2off(rva):
        for va, vsz, rptr, rsz in secs:
            if va <= rva < va + max(vsz, rsz):
                return rptr + (rva - va)
        raise FnaBuilderError(f"RVA {hex(rva)} outside PE sections")

    clr_off = rva2off(clr_rva)
    meta_rva, _ = struct.unpack_from("<II", data, clr_off + 8)
    meta_off = rva2off(meta_rva)
    ver_len = struct.unpack_from("<I", data, meta_off + 12)[0]
    pos = meta_off + 16 + ver_len + 2
    nstreams = struct.unpack_from("<H", data, pos)[0]
    pos += 2
    streams = {}
    for _ in range(nstreams):
        soff, ssz = struct.unpack_from("<II", data, pos)
        pos += 8
        end = data.index(b"\x00", pos)
        streams[data[pos:end].decode("ascii", errors="replace")] = (meta_off + soff, ssz)
        pos = (end + 4) & ~3

    str_off, _ = streams["#Strings"]

    def get_str(idx):
        end = data.index(b"\x00", str_off + idx)
        return data[str_off + idx : end].decode("utf-8", errors="replace")

    t_off, _ = streams["#~"]
    heap_sizes = data[t_off + 6]
    valid_mask = struct.unpack_from("<Q", data, t_off + 8)[0]
    str_sz = 4 if (heap_sizes & 1) else 2
    guid_sz = 4 if (heap_sizes & 2) else 2
    blob_sz = 4 if (heap_sizes & 4) else 2

    pos = t_off + 24
    counts = {}
    for tid in range(64):
        if valid_mask & (1 << tid):
            counts[tid] = struct.unpack_from("<I", data, pos)[0]
            pos += 4

    def tidx_sz(tid):
        return 4 if counts.get(tid, 0) >= 65536 else 2

    def coded_sz(tids, bits):
        m = max(counts.get(t, 0) for t in tids)
        return 4 if m >= (1 << (16 - bits)) else 2

    row_sizes = {
        0: 2 + str_sz + guid_sz * 3,
        1: coded_sz([0, 0x1A, 0x23, 1], 2) + str_sz * 2,
        2: 4 + str_sz * 2 + coded_sz([2, 1, 0x1B], 2) + tidx_sz(4) + tidx_sz(6),
        4: 2 + str_sz + blob_sz,
        6: 4 + 2 + 2 + str_sz + blob_sz + tidx_sz(8),
    }
    for tid in range(6):
        if tid in counts:
            pos += counts[tid] * row_sizes[tid]

    m_off = pos
    m_rsz = row_sizes[6]
    for i in range(counts.get(6, 0)):
        r = m_off + i * m_rsz
        rva = struct.unpack_from("<I", data, r)[0]
        name_idx = struct.unpack_from("<I" if str_sz == 4 else "<H", data, r + 8)[0]
        if rva and get_str(name_idx) == method_name:
            return rva2off(rva)
    return None


def _patch_ios_process_dll(dll_path):
    """Patch get_PlatformDoesNotSupportProcessStartAndKill() to return false so Process.Kill reaches SystemNative_Kill."""
    with open(dll_path, "rb") as f:
        buf = bytearray(f.read())
    fo = _find_method_il_offset(buf, "get_PlatformDoesNotSupportProcessStartAndKill")
    if fo is None:
        raise FnaBuilderError(f"MethodDef get_PlatformDoesNotSupportProcessStartAndKill not found in {dll_path}")
    hdr = buf[fo]
    if (hdr & 0x3) != 0x2:
        raise FnaBuilderError(f"Expected tiny IL method header at {hex(fo)} in {dll_path}, got {hex(hdr)}")
    orig_len = hdr >> 2
    if orig_len < 2:
        raise FnaBuilderError(f"IL method body too short ({orig_len} bytes) at {hex(fo)} in {dll_path}")
    buf[fo] = 0x0A      # tiny header, IL length = 2
    buf[fo + 1] = 0x16  # ldc.i4.0
    buf[fo + 2] = 0x2A  # ret
    if orig_len > 2:
        buf[fo + 3 : fo + 1 + orig_len] = bytes(orig_len - 2)
    with open(dll_path, "wb") as f:
        f.write(buf)
    return fo


def _stage_ios_mono_runtimes(cache_dir, bcl_dir, native_cache, res_dir):
    ios_rt_dir = os.path.join(res_dir, "ios_runtime")
    ios_bcl_dir = os.path.join(ios_rt_dir, "mono_bcl")
    _stage_ios_bcl(cache_dir, ios_bcl_dir)
    proc_src = os.path.join(bcl_dir, "System.Diagnostics.Process.dll")
    if os.path.isfile(proc_src):
        ios_proc_dst = os.path.join(ios_bcl_dir, "System.Diagnostics.Process.dll")
        shutil.copy2(proc_src, ios_proc_dst)
        _patch_ios_process_dll(ios_proc_dst)
    _stage_ios_runtime_target(
        cache_dir, ios_bcl_dir, native_cache, os.path.join(ios_rt_dir, "simulator"),
        target_key="iossimulator",
        runtime_url=MONO_IOS_SIM_NUPKG_URL,
        runtime_rid="iossimulator-arm64",
        aot_url=MONO_AOT_CROSS_SIM_URL,
        sdk_name="iphonesimulator",
        target_triple="arm64-apple-ios14.0-simulator",
    )
    _stage_ios_runtime_target(
        cache_dir, ios_bcl_dir, native_cache, os.path.join(ios_rt_dir, "device"),
        target_key="ios",
        runtime_url=MONO_IOS_DEV_NUPKG_URL,
        runtime_rid="ios-arm64",
        aot_url=MONO_AOT_CROSS_DEV_URL,
        sdk_name="iphoneos",
        target_triple="arm64-apple-ios14.0",
    )


def build_fna_runner(out_app=None, *, runner_dir=None, cache_root=None):
    """Assemble and return path to clean ARM64 zero-JIT FNAHost.app runner template."""
    runners_root = os.path.abspath(cache_root or os.path.join(DEFAULT_RUNNERS_ROOT, "fna"))
    out_app = os.path.abspath(out_app or os.path.join(runners_root, "FNAHost.app"))
    cache_dir = os.path.join(runners_root, "cache")
    src_cache = os.path.join(cache_dir, "src")
    native_cache = os.path.join(cache_dir, "native_arm64")
    os.makedirs(cache_dir, exist_ok=True)

    tmp_app = out_app + ".building"
    shutil.rmtree(tmp_app, ignore_errors=True)
    macos_dir = os.path.join(tmp_app, "Contents", "MacOS")
    fw_dir = os.path.join(tmp_app, "Contents", "Frameworks")
    res_dir = os.path.join(tmp_app, "Contents", "Resources")
    bcl_dir = os.path.join(res_dir, "mono_bcl")
    game_dir = os.path.join(res_dir, "game")
    for d in (macos_dir, fw_dir, bcl_dir, game_dir):
        os.makedirs(d, exist_ok=True)

    _ensure_host_binary(os.path.join(macos_dir, "FNAHost"), runner_dir=runner_dir)
    _ensure_steam_stub(os.path.join(fw_dir, "libsteam_api.dylib"), runner_dir=runner_dir)
    _extract_mono_runtime(cache_dir, fw_dir, bcl_dir)
    _stage_ios_mono_runtimes(cache_dir, bcl_dir, native_cache, res_dir)
    _extract_sdl2_and_openal(fw_dir)

    sdl2_lib = os.path.join(fw_dir, "libSDL2-2.0.0.dylib")
    sdl2_inc = _resolve_sdl2_headers(cache_dir)
    _build_fna_native_lib("FNA3D", FNA3D_REPO, FNA_TAG, "libFNA3D.0.dylib", sdl2_inc, sdl2_lib, native_cache, src_cache, fw_dir)
    _build_fna_native_lib("FAudio", FAUDIO_REPO, FNA_TAG, "libFAudio.0.dylib", sdl2_inc, sdl2_lib, native_cache, src_cache, fw_dir)

    # POSIX convenience symlinks for unversioned lookup names
    if os.name != "nt":
        for target, aliases in (
            ("libSDL2-2.0.0.dylib", ("libSDL2.dylib",)),
            ("libFNA3D.0.dylib", ("libFNA3D.dylib",)),
            ("libFAudio.0.dylib", ("libFAudio.dylib",)),
            ("libsteam_api.dylib", ("libsteam_api64.dylib",)),
            ("libopenal.1.dylib", ("libopenal.dylib",)),
        ):
            if os.path.isfile(os.path.join(fw_dir, target)):
                for alias in aliases:
                    ap = os.path.join(fw_dir, alias)
                    if not os.path.exists(ap):
                        os.symlink(target, ap)

    info = {
        "CFBundleExecutable": "FNAHost",
        "CFBundleName": "FNAHost",
        "CFBundleDisplayName": "FNAHost",
        "CFBundleIdentifier": "com.machbox.fnahost",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "1.0",
        "CFBundleVersion": "1",
        "NSHighResolutionCapable": True,
    }
    with open(os.path.join(tmp_app, "Contents", "Info.plist"), "wb") as f:
        plistlib.dump(info, f)

    if shutil.which("codesign"):
        for fn in sorted(os.listdir(fw_dir)):
            fp = os.path.join(fw_dir, fn)
            if os.path.isfile(fp) and not os.path.islink(fp) and fn.endswith(".dylib"):
                _run(["codesign", "-f", "-s", "-", fp], err_prefix=f"codesign {fn}")
        _run(["codesign", "-f", "-s", "-", os.path.join(macos_dir, "FNAHost")], err_prefix="codesign FNAHost")
        _run(["codesign", "-f", "-s", "-", tmp_app], err_prefix="codesign app")

    shutil.rmtree(out_app, ignore_errors=True)
    os.makedirs(os.path.dirname(out_app), exist_ok=True)
    os.replace(tmp_app, out_app)
    return out_app


def main():
    ap = argparse.ArgumentParser(description="Build ARM64 zero-JIT FNAHost.app runner template")
    ap.add_argument("--out", default=None, help="Output .app path (default: ~/.maccontainer/runners/fna/FNAHost.app)")
    ap.add_argument("--runner-dir", default=None, help="Optional directory containing prebuilt FNAHost / libsteam_api.dylib")
    args = ap.parse_args()
    app = build_fna_runner(args.out, runner_dir=args.runner_dir)
    print(f"Built {app}")


if __name__ == "__main__":
    main()

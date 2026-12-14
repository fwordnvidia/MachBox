#!/usr/bin/env python3
"""[FROZEN IN v0.4.0] Pack a macOS arm64 .app into a portable MacContainer game package (zero-Xcode pure Python).

NOTE: Starting in MachBox v0.4.0, `crates/machbox-core` (`crates/machbox-core/src/repack.rs`)
is the single production source of truth for both desktop and iOS. This Python script is frozen
for CI smoke checks and historical regression tests only; new rules must go into `crates/machbox-core`.
"""
import argparse
import concurrent.futures
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zipfile
from collections import defaultdict
from types import SimpleNamespace

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
SHIM_DIR = os.path.join(ROOT, "shim")
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import gap  # noqa: E402
from macho import (  # noqa: E402
    PLATFORM_IOS,
    PLATFORM_IOSSIMULATOR,
    align_string_pool,
    convert_execute_to_dylib,
    fix_zerofill_offsets,
    get_dependents,
    get_exported_symbols,
    get_install_name,
    get_rpaths,
    is_macho_binary,
    macho_archs,
    patch_metallib_header,
    rewrite_load_commands,
    set_build_version_ios,
    thin_to_arm64,
)
import scan_reservations  # noqa: E402
import stub_emitter  # noqa: E402

MACHO_MAGICS = {b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca"}
DATA_NAME = re.compile(
    r"^_("
    r"k[A-Z_]|"
    r"NS\w*(Notification|ColorSpace|PasteboardType\w*|PboardType|Key|RunLoopMode|VersionNumber|DeviceSize|ErrorDomain)$|"
    r"NS\w*Hint\w*|NSFontWeight|NSApp$|"
    r"AVCaptureSessionPreset\w*|"
    r"MTL\w*(Key|ErrorDomain)|"
    r"\$s.*Mn$"
    r")"
)
STRING_CONSTANT = re.compile(
    r"Notification|Key|Property|Type|Name|ColorSpace|Pasteboard|RunLoopMode|Hint|"
    r"kSecOID|kCFNetwork|kCGDisplay|kTIS|Preset|ErrorDomain"
)
REEXPORT_INSTEAD = {
    "Cocoa": "@rpath/libShim_AppKit.dylib",
    "libGL": "@rpath/libShim_OpenGL.dylib",
}
# macOS AudioToolbox re-exports AudioUnit.framework; Mac binaries (e.g. OpenAL-Soft in LÖVE) bind
# AudioComponentFindNext/AudioUnit* to the AudioToolbox ordinal, which would bypass libShim_AudioUnit's
# 'def '/'ahal' -> RemoteIO mapping. Route such load commands through the shim (which re-exports AudioToolbox).
SHIM_LIB_ALIASES = {
    "AudioToolbox": "AudioUnit",
}
ALREADY_COMPRESSED_EXTS = {
    ".png", ".jpg", ".jpeg", ".webp", ".gif",
    ".mp4", ".mov", ".m4v", ".webm",
    ".ogg", ".mp3", ".aac", ".m4a", ".flac", ".bank",
    ".zip", ".7z", ".gz", ".bz2", ".xz",
    ".assets", ".resource", ".pak", ".ress",
}


def run(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace")
    if r.returncode:
        raise RuntimeError(f"FAILED: {' '.join(cmd[:8])}...\n{r.stderr[-3000:]}")
    return r.stdout


def is_macho(path):
    return is_macho_binary(path)


def lib_name(path):
    return os.path.basename(path).split(".")[0]


def ios_path(mac_path, names=None):
    if names is not None and mac_path in names:
        return mac_path
    return re.sub(r"([\w.-]+)\.framework/Versions/[^/]+/\1$", r"\1.framework/\1", mac_path)


def flatten_framework(fw):
    versions_dir = os.path.join(fw, "Versions")
    if not os.path.isdir(versions_dir):
        return
    cur = os.path.join(versions_dir, "Current")
    real = None
    if os.path.islink(cur) or os.path.isdir(cur):
        cand = os.path.realpath(cur)
        if os.path.isdir(cand):
            real = cand
    elif os.path.isfile(cur) and os.path.getsize(cur) < 64:
        try:
            target = open(cur, "r", encoding="utf-8", errors="ignore").read().strip()
            cand = os.path.join(versions_dir, target)
            if target and os.path.isdir(cand):
                real = cand
        except OSError:
            pass
    if real is None:
        for entry in sorted(os.listdir(versions_dir)):
            if entry == "Current":
                continue
            cand = os.path.join(versions_dir, entry)
            if os.path.isdir(cand):
                real = cand
                break
    if not real or not os.path.isdir(real):
        return

    for n in os.listdir(fw):
        p = os.path.join(fw, n)
        if os.path.islink(p):
            os.remove(p)
        elif os.path.isfile(p) and os.path.getsize(p) < 256 and not is_macho(p):
            try:
                with open(p, "rb") as f:
                    raw = f.read()
                if raw.startswith((b"Versions/", b"Resources/", b"Headers/")) or b"Versions/" in raw:
                    os.remove(p)
            except OSError:
                pass

    for n in os.listdir(real):
        dst = os.path.join(fw, n)
        if os.path.exists(dst) or os.path.islink(dst):
            if os.path.isdir(dst) and not os.path.islink(dst):
                shutil.rmtree(dst, ignore_errors=True)
            else:
                os.remove(dst)
        shutil.move(os.path.join(real, n), dst)
    shutil.rmtree(versions_dir, ignore_errors=True)
    plist = os.path.join(fw, "Resources", "Info.plist")
    if os.path.exists(plist):
        shutil.move(plist, os.path.join(fw, "Info.plist"))
    shutil.rmtree(os.path.join(fw, "_CodeSignature"), ignore_errors=True)


def dependents(binary):
    deps = get_dependents(binary)
    return [p for p in deps if p.startswith(("/System/", "/usr/lib/", "@"))]


def linkable_owner(idx, sym):
    cands = [
        n for n in idx.names
        if (".framework/" in n and "/PrivateFrameworks/" not in n and "/SubFrameworks/" not in n)
        or re.fullmatch(r"/usr/lib/(?:swift/)?[^/]+\.dylib", n)
    ]
    hits = [n for n in cands if sym in idx.owners and idx.owners[sym] & idx.tree(n)]
    return min(hits, key=len) if hits else None


def classify_pure_python(symbols_by_lib):
    """Classify missing symbols into func/data without Xcode/macinfo.m."""
    kinds = {}
    for lib, syms in symbols_by_lib.items():
        for sym in sorted(syms):
            if sym.startswith("_OBJC_CLASS_$_") or sym.startswith("_OBJC_METACLASS_$_"):
                kinds[(lib, sym)] = "class NSObject"
            elif DATA_NAME.search(sym):
                kinds[(lib, sym)] = "data"
            else:
                kinds[(lib, sym)] = "func"
    return kinds


def classify(symbols_by_lib, work_dir, use_xcode=False):
    if not use_xcode:
        return classify_pure_python(symbols_by_lib)
    tool = os.path.join(work_dir, "macinfo")
    if not os.path.exists(tool):
        run(
            "xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-framework", "Foundation",
            os.path.join(HERE, "macinfo.m"), "-o", tool,
        )
    lines = [f"{lib} {sym}" for lib, syms in symbols_by_lib.items() for sym in sorted(syms)]
    out = subprocess.run([tool], input="\n".join(lines) + "\n", capture_output=True, text=True).stdout
    kinds, result = {}, out.splitlines()
    i = 0
    for lib, syms in symbols_by_lib.items():
        for sym in sorted(syms):
            kind = result[i].split(" ", 1)[1] if i < len(result) else "func"
            i += 1
            if not kind.startswith("class"):
                kind = "data" if DATA_NAME.search(sym) else "func"
            kinds[(lib, sym)] = kind
    return kinds


def gen_stub_source(name, items, kinds):
    out = [
        "#import <Foundation/Foundation.h>",
        "#import <objc/runtime.h>",
        "static id ShimStubIMP(id self, SEL _cmd, ...) { return nil; }",
        "static id ShimStubInit(id self, SEL _cmd, ...) { return self; }",
        "static BOOL ShimStubResolve(Class c, SEL s, BOOL meta) {",
        '    if (s == @selector(encodeWithOSLogCoder:options:maxLength:) || s == @selector(_dynamicContextEvaluation:patternString:)) return NO;',
        '    NSLog(@"SHIM MISSING %c[%@ %@]", meta ? \'+\' : \'-\', NSStringFromClass(c), NSStringFromSelector(s));',
        '    BOOL init = !meta && [NSStringFromSelector(s) hasPrefix:@"init"];',
        '    class_addMethod(meta ? object_getClass(c) : c, s, (IMP)(init ? ShimStubInit : ShimStubIMP), "@@:"); return YES; }',
    ]
    classes = {}
    for i, sym in enumerate(sorted(items)):
        kind = kinds.get(sym, "func")
        if sym.startswith("_OBJC_METACLASS_$_") or sym.startswith("_OBJC_EHTYPE_$_"):
            continue
        if sym.startswith("_OBJC_CLASS_$_"):
            cls = sym[len("_OBJC_CLASS_$_"):]
            classes[cls] = kind.split()[1] if kind.startswith("class ") else "NSObject"
            continue
        if kind == "data" and STRING_CONSTANT.search(sym):
            out.append(f'__attribute__((visibility("default"))) NSString *gshim_d{i} __asm__("{sym}") = @"{sym[1:]}";')
        elif kind == "data":
            out.append(f'__attribute__((visibility("default"))) char gshim_d{i}[64] __asm__("{sym}") = {{0}};')
        else:
            out.append(f'__attribute__((visibility("default"))) void *gshim_f{i}(void) __asm__("{sym}");')
            out.append(f'void *gshim_f{i}(void) {{ static int n; if (!n++) NSLog(@"SHIM STUB {name} {sym[1:]}"); return 0; }}')

    done = {"NSObject", "NSProxy"}

    def emit(cls):
        if cls in done:
            return
        sup = classes[cls]
        if sup in classes:
            emit(sup)
        elif sup not in done:
            sup = "NSObject"
        done.add(cls)
        out.append(f'__attribute__((visibility("default"))) @interface {cls} : {sup} @end')
        out.append(
            f'@implementation {cls}\n+ (BOOL)resolveInstanceMethod:(SEL)s {{ return [super resolveInstanceMethod:s] || ShimStubResolve(self, s, NO); }}'
            f'\n+ (BOOL)resolveClassMethod:(SEL)s {{ return [super resolveClassMethod:s] || ShimStubResolve(self, s, YES); }}\n@end'
        )

    for cls in list(classes):
        emit(cls)
    return "\n".join(out) + "\n"


def load_base_shims(container_fw_dir):
    exports = {}
    paths = {}
    json_path = None
    if container_fw_dir and os.path.isfile(container_fw_dir) and container_fw_dir.endswith(".json"):
        json_path = container_fw_dir
        container_fw_dir = os.path.join(os.path.dirname(json_path), "Frameworks")
    elif container_fw_dir:
        cand_json = os.path.join(os.path.dirname(os.path.abspath(container_fw_dir)), "base_shims.json")
        if os.path.isfile(cand_json):
            json_path = cand_json

    if json_path:
        with open(json_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        for name, syms in data.get("shims", {}).items():
            exports[name] = set(syms)
            dylib_p = os.path.join(container_fw_dir, f"libShim_{name}.dylib")
            if os.path.isfile(dylib_p):
                paths[name] = dylib_p
        return exports, paths

    if not container_fw_dir or not os.path.isdir(container_fw_dir):
        return exports, paths
    for fn in sorted(os.listdir(container_fw_dir)):
        if not (fn.startswith("libShim_") and fn.endswith(".dylib")):
            continue
        name = fn[len("libShim_"):-len(".dylib")]
        p = os.path.join(container_fw_dir, fn)
        exports[name] = set(get_exported_symbols(p))
        paths[name] = p
    return exports, paths


def rel_loader(from_file, target_dir):
    rel = os.path.relpath(target_dir, os.path.dirname(from_file)).replace(os.sep, "/")
    return "@loader_path" if rel == "." else f"@loader_path/{rel}"


def create_game_zip(game_dir, zip_path, progress_cb=None):
    """Archive a packed game directory into a ZIP64-capable archive."""
    game_dir = os.path.abspath(game_dir)
    os.makedirs(os.path.dirname(os.path.abspath(zip_path)), exist_ok=True)
    all_files = []
    for root, dirs, files in os.walk(game_dir):
        dirs.sort()
        files.sort()
        for fn in files:
            if fn == ".DS_Store" or fn.startswith("._"):
                continue
            full = os.path.join(root, fn)
            if os.path.islink(full) and not os.path.isfile(full):
                continue
            all_files.append(full)

    total = max(1, len(all_files))
    with zipfile.ZipFile(zip_path, "w", allowZip64=True) as zf:
        for i, full in enumerate(all_files, 1):
            rel = os.path.relpath(full, game_dir).replace(os.sep, "/")
            ext = os.path.splitext(full)[1].lower()
            comp = zipfile.ZIP_STORED if ext in ALREADY_COMPRESSED_EXTS else zipfile.ZIP_DEFLATED
            zf.write(full, arcname=rel, compress_type=comp)
            if progress_cb and (i % 50 == 0 or i == len(all_files)):
                progress_cb("zip", f"Zipping {i}/{total}: {rel}", i / total)
    return zip_path


def _resolve_shims_source(container, shims_json):
    if shims_json:
        return os.path.abspath(shims_json), None
    if container:
        cabs = os.path.abspath(container)
        fw = os.path.join(cabs, "Frameworks")
        bj = os.path.join(cabs, "base_shims.json")
        if os.path.isfile(bj) or os.path.isdir(fw):
            return fw, fw
    fallback = os.path.join(HERE, "base_shims.json")
    if os.path.isfile(fallback):
        return fallback, None
    return None, None


def _sim_metal_tools():
    """Locate (air-opt, air-as, metallib) from the iphonesimulator Metal toolchain."""
    r = subprocess.run(["xcrun", "-sdk", "iphonesimulator", "--find", "metal"], capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.strip():
        return None
    mtdir = os.path.dirname(r.stdout.strip())
    tools = tuple(os.path.join(mtdir, name) for name in ("air-opt", "air-as", "metallib"))
    return tools if all(os.path.isfile(t) for t in tools) else None


def retarget_mtlb_for_simulator(path, tools):
    """Re-target a Mac MTLB library's LLVM AIR bitcode to iOS 17.0 Simulator.

    Returns True if rewritten, False if skipped (non-MTLB, already simulator, or unsupported pre-AIR-2.0 IR).
    """
    try:
        with open(path, "rb") as f:
            head = f.read(4)
            if head != b"MTLB":
                return False
            data = head + f.read()
    except OSError:
        return False

    air_opt, air_as, metallib_bin = tools
    wrappers = []
    pos = 0
    while True:
        idx = data.find(b"\xde\xc0\x17\x0b", pos)
        if idx < 0 or idx + 20 > len(data):
            break
        _ver, offset, size, _cpu, _m2 = struct.unpack_from("<IIIII", data, idx + 4)
        total = offset + size
        if offset < 20 or idx + total > len(data):
            break
        wrappers.append(data[idx:idx + total])
        pos = idx + total
    if not wrappers:
        return False

    triple_re = re.compile(r'target triple = "([^"]+?)-apple-macosx[0-9.]+"')
    with tempfile.TemporaryDirectory() as td:
        sim_airs = []
        changed = False
        for i, wrap in enumerate(wrappers):
            bc_in = os.path.join(td, f"m{i}.air")
            ll_path = os.path.join(td, f"m{i}.ll")
            air_out = os.path.join(td, f"m{i}_sim.air")
            with open(bc_in, "wb") as f:
                f.write(wrap)
            if subprocess.run([air_opt, "-S", bc_in, "-o", ll_path], capture_output=True).returncode != 0:
                return False
            with open(ll_path, "r", encoding="utf-8", errors="replace") as f:
                ll = f.read()
            ll_new, n = triple_re.subn(r'target triple = "\1-apple-ios17.0.0-simulator"', ll)
            if n:
                changed = True
            with open(ll_path, "w", encoding="utf-8") as f:
                f.write(ll_new)
            if subprocess.run([air_as, ll_path, "-o", air_out], capture_output=True).returncode != 0:
                return False
            sim_airs.append(air_out)
        if not changed:
            return False
        out_lib = os.path.join(td, "out.metallib")
        if subprocess.run([metallib_bin, *sim_airs, "-o", out_lib], capture_output=True).returncode != 0:
            return False
        with open(out_lib, "rb") as f:
            new_bytes = f.read()
    tmp_dest = path + ".simtmp"
    with open(tmp_dest, "wb") as f:
        f.write(new_bytes)
    os.replace(tmp_dest, path)
    return True


def pack_game_api(
    mac_app,
    out_game_dir,
    *,
    container=None,
    shims_json=None,
    sdk_index=None,
    game_id=None,
    identity=None,
    team="",
    p12=None,
    p12_pass="",
    unsigned=False,
    simulator=False,
    push=False,
    container_bid=None,
    exclude=(),
    redirect=(),
    redirect_app_parent=None,
    allow_network=False,
    cold_boot=False,
    bounded_reservations=False,
    reservation_divisor=4,
    no_xcode=False,
    use_xcode_stubs=False,
    zip_out=None,
    artwork=None,
    steam_app_id=None,
    hardware_profile=None,
    repack_engine="auto",
    runner_dir=None,
    progress_cb=None,
):
    """Pack a macOS arm64 .app (or L1 cross-platform game folder/.exe/.love/.pck) into a MacContainer package."""
    def emit(stage, msg, frac=None):
        print(msg)
        if progress_cb:
            progress_cb(stage, msg, frac)

    if simulator:
        unsigned = True
    if not unsigned and not identity and not p12:
        raise ValueError("Pass --identity (or env IDENTITY), --p12, or --unsigned")

    mac_app = os.path.abspath(mac_app)
    orig_source_dir = os.path.dirname(mac_app) if (mac_app.lower().endswith(".app") or os.path.isfile(mac_app)) else mac_app
    out = os.path.abspath(out_game_dir)

    # Optional Phase 1 L1 zero-JIT engine repack (Love2D / Godot / RPG Maker MV-MZ / Ren'Py)
    repack_tmp = None
    repack_meta = None
    repack_mode = (repack_engine or "auto").lower().strip()
    if repack_mode != "none":
        import engine_inspector as _ei
        import engine_repack as _er

        needs_repack = False
        has_mac_info = os.path.isdir(mac_app) and os.path.isfile(os.path.join(mac_app, "Contents", "Info.plist"))
        if repack_mode in ("love2d", "godot", "rpgmaker", "renpy", "fna"):
            needs_repack = True
        elif not has_mac_info:
            needs_repack = True
        else:
            # Even for an existing .app, repack if it's Intel-only L1 OR ANY Love2D .app
            # (so arm64 Love2D bundles like Balatro.app get love.framework Zero-JIT jit.off()
            # patching and offline luasteam/https shims stripped/injected).
            insp = _ei.inspect_installed_game(mac_app, app_path=mac_app)
            if insp.get("repack_supported") and insp.get("repack_engine") and (
                "arm64" not in (insp.get("archs") or [])
                or insp.get("repack_engine") == "love2d"
                or insp.get("requires_luasteam")
            ):
                needs_repack = True

        if needs_repack:
            repack_tmp = tempfile.mkdtemp(prefix="machbox_repack_")
            repacked_app = os.path.join(repack_tmp, "Repacked.app")
            emit("repack", f"Running zero-JIT engine repack ({repack_mode}) on {os.path.basename(mac_app)}...", 0.02)
            try:
                repack_meta = _er.repack_game(
                    mac_app,
                    repacked_app,
                    engine=repack_mode,
                    runner_dir=runner_dir,
                )
                mac_app = repacked_app
                emit(
                    "repack",
                    f"Repacked {repack_meta['engine']} -> {repack_meta['game_name']} "
                    f"(shims={repack_meta.get('injected_shims') or []})",
                    0.04,
                )
            except Exception:
                shutil.rmtree(repack_tmp, ignore_errors=True)
                raise

    try:
        return _pack_game_prepared(
            mac_app,
            out,
            emit=emit,
            container=container,
            shims_json=shims_json,
            sdk_index=sdk_index,
            game_id=game_id,
            identity=identity,
            team=team,
            p12=p12,
            p12_pass=p12_pass,
            unsigned=unsigned,
            simulator=simulator,
            push=push,
            container_bid=container_bid,
            exclude=exclude,
            redirect=redirect,
            redirect_app_parent=redirect_app_parent,
            allow_network=allow_network,
            cold_boot=cold_boot,
            bounded_reservations=bounded_reservations,
            reservation_divisor=reservation_divisor,
            no_xcode=no_xcode,
            use_xcode_stubs=use_xcode_stubs,
            zip_out=zip_out,
            artwork=artwork,
            steam_app_id=steam_app_id,
            hardware_profile=hardware_profile,
            repack_meta=repack_meta,
            progress_cb=progress_cb,
            orig_source_dir=orig_source_dir,
        )
    finally:
        if repack_tmp:
            shutil.rmtree(repack_tmp, ignore_errors=True)


def _discover_local_steam_app_id(source_dir):
    if not source_dir or not os.path.isdir(source_dir):
        return ""
    sd_p = os.path.join(source_dir, "steam_data.json")
    if os.path.isfile(sd_p):
        try:
            with open(sd_p, "r", encoding="utf-8", errors="ignore") as f:
                aid = str((json.load(f) or {}).get("app_id") or "").strip()
            if aid.isdigit():
                return aid
        except Exception:
            pass
    txt_p = os.path.join(source_dir, "steam_appid.txt")
    if os.path.isfile(txt_p):
        try:
            with open(txt_p, "r", encoding="utf-8", errors="ignore") as f:
                aid = f.read().strip()
            if aid.isdigit():
                return aid
        except Exception:
            pass
    parent = os.path.dirname(source_dir)
    steamapps = os.path.dirname(parent) if os.path.basename(parent).lower() == "common" else ""
    install_folder = os.path.basename(source_dir)
    if steamapps and os.path.isdir(steamapps) and install_folder:
        for fn in sorted(os.listdir(steamapps)):
            if not (fn.startswith("appmanifest_") and fn.endswith(".acf")):
                continue
            try:
                with open(os.path.join(steamapps, fn), "r", encoding="utf-8", errors="ignore") as f:
                    raw = f.read(16384)
                m_dir = re.search(r'"installdir"\s+"([^"]+)"', raw)
                m_id = re.search(r'"appid"\s+"(\d+)"', raw)
                if m_dir and m_id and m_dir.group(1) == install_folder:
                    return m_id.group(1)
            except OSError:
                continue
    return ""


def _pack_game_prepared(
    mac_app,
    out,
    *,
    emit,
    container,
    shims_json,
    sdk_index,
    game_id,
    identity,
    team,
    p12,
    p12_pass,
    unsigned,
    simulator,
    push,
    container_bid,
    exclude,
    redirect,
    redirect_app_parent,
    allow_network,
    cold_boot,
    bounded_reservations,
    reservation_divisor,
    no_xcode,
    use_xcode_stubs,
    zip_out,
    artwork,
    steam_app_id,
    hardware_profile,
    repack_meta,
    progress_cb=None,
    orig_source_dir="",
):
    shims_src, container_fw = _resolve_shims_source(container, shims_json)
    base_exports, base_paths = load_base_shims(shims_src)
    if not base_exports:
        raise RuntimeError(f"No base shims found (checked container={container}, shims_json={shims_json})")

    if simulator and use_xcode_stubs and not no_xcode:
        r_sim_sdk = subprocess.run(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], capture_output=True, text=True)
        sdk = r_sim_sdk.stdout.strip() if r_sim_sdk.returncode == 0 else None
    else:
        sdk = None if (no_xcode or not use_xcode_stubs) else gap.get_sdk_path()
    want_xcode_stubs = bool(use_xcode_stubs and not no_xcode and sdk)

    src_contents = os.path.join(mac_app, "Contents")
    info_plist_p = os.path.join(src_contents, "Info.plist")
    if not os.path.isfile(info_plist_p):
        raise FileNotFoundError(f"Missing Info.plist in {src_contents}")
    with open(info_plist_p, "rb") as f:
        mac_plist = plistlib.load(f)
    exe = mac_plist["CFBundleExecutable"]
    display_name = mac_plist.get("CFBundleDisplayName") or mac_plist.get("CFBundleName") or exe
    generic_runner_exes = {"love", "rpgmakerhost", "fnahost", "godot", "macos", "renpy", "nwjs", "electron", "game"}
    if not game_id:
        raw_id_src = (
            (repack_meta or {}).get("game_name")
            or (display_name if exe.lower() in generic_runner_exes else exe)
        )
        slug = re.sub(r"[^a-zA-Z0-9._-]+", "_", str(raw_id_src or "")).strip("_").lower()
        game_id = slug or re.sub(r"[^a-zA-Z0-9._-]+", "_", exe).strip("_").lower()

    # 1. Copy Contents -> <out>/Mac/Contents
    emit("copy", f"Copying {os.path.basename(mac_app)}...", 0.05)
    shutil.rmtree(out, ignore_errors=True)
    mac_root = os.path.join(out, "Mac")
    contents = os.path.join(mac_root, "Contents")
    skip = {os.path.normpath(os.path.join(src_contents, e)) for e in exclude}
    use_symlinks = sys.platform != "win32"
    shutil.copytree(
        src_contents,
        contents,
        symlinks=use_symlinks,
        ignore=lambda d, names: [
            n for n in names
            if os.path.join(d, n) in skip
            or n.endswith(".dSYM")
            or n.startswith("._")
            or n == "_CodeSignature"
        ],
    )
    for d, dirs, _ in os.walk(contents):
        for f in dirs:
            if f.endswith(".framework"):
                flatten_framework(os.path.join(d, f))
    shutil.rmtree(os.path.join(contents, "_CodeSignature"), ignore_errors=True)

    # Swap in target-native iOS/Simulator MonoVM + precompiled Corlib AOT trampolines if bundled
    native_ios_dylibs = set()
    ios_rt_root = os.path.join(contents, "Resources", "ios_runtime")
    if os.path.isdir(ios_rt_root):
        sub = "simulator" if simulator else "device"
        rt_src = os.path.join(ios_rt_root, sub)
        if os.path.isdir(rt_src):
            fw_dst = os.path.join(contents, "Frameworks")
            os.makedirs(fw_dst, exist_ok=True)
            mac_coreclr = os.path.join(fw_dst, "libcoreclr.dylib")
            if os.path.exists(mac_coreclr):
                os.remove(mac_coreclr)
            for fn in sorted(os.listdir(rt_src)):
                if fn.endswith(".dylib"):
                    sp = os.path.join(rt_src, fn)
                    dp = os.path.join(fw_dst, fn)
                    shutil.copy2(sp, dp)
                    os.chmod(dp, 0o755)
                    native_ios_dylibs.add(dp)
            emit("macho", f"activated native {sub} MonoVM runtime ({len(native_ios_dylibs)} dylibs)")
        ios_bcl_src = os.path.join(ios_rt_root, "mono_bcl")
        if os.path.isdir(ios_bcl_src):
            bcl_dst = os.path.join(contents, "Resources", "mono_bcl")
            if os.path.isdir(bcl_dst):
                shutil.rmtree(bcl_dst)
            shutil.move(ios_bcl_src, bcl_dst)
        shutil.rmtree(ios_rt_root, ignore_errors=True)

    # Copy sibling Steam metadata (e.g. Godot/ModLoader steam_data.json, steam_appid.txt) & auto-detect AppID
    if orig_source_dir and os.path.isdir(orig_source_dir):
        for sib_fn in ("steam_data.json", "steam_appid.txt"):
            sib_p = os.path.join(orig_source_dir, sib_fn)
            if os.path.isfile(sib_p):
                shutil.copy2(sib_p, os.path.join(mac_root, sib_fn))
        if not steam_app_id:
            steam_app_id = _discover_local_steam_app_id(orig_source_dir) or None

    if simulator:
        mt_tools = _sim_metal_tools()
        if mt_tools:
            mtlb_files = []
            for d, _, fs in os.walk(mac_root):
                for f in fs:
                    p = os.path.join(d, f)
                    if os.path.islink(p):
                        continue
                    try:
                        with open(p, "rb") as fp:
                            if fp.read(4) == b"MTLB":
                                mtlb_files.append(p)
                    except OSError:
                        pass
            ok_mtlb = 0
            skip_mtlb = 0
            if mtlb_files:
                with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
                    for ok in ex.map(lambda p: retarget_mtlb_for_simulator(p, mt_tools), mtlb_files):
                        if ok:
                            ok_mtlb += 1
                        else:
                            skip_mtlb += 1
                emit("metallib", f"retargeted {ok_mtlb} Mac MTLB shader(s) for iOS Simulator ({skip_mtlb} skipped)", 0.25)
    else:
        patched_metallibs = 0
        for d, _, fs in os.walk(mac_root):
            for f in fs:
                if f.endswith(".metallib") and patch_metallib_header(os.path.join(d, f)):
                    patched_metallibs += 1
        if patched_metallibs:
            emit("metallib", f"patched {patched_metallibs} Mac .metallib header(s) for iOS", 0.25)

    macos_dir = os.path.join(contents, "MacOS")
    orig_exe = os.path.join(macos_dir, exe)
    main_dylib = os.path.join(macos_dir, f"{exe}.dylib")
    os.rename(orig_exe, main_dylib)

    machos = [os.path.join(d, f) for d, _, fs in os.walk(mac_root) for f in fs if is_macho(os.path.join(d, f))]
    emit("macho", f"packed {len(machos)} guest Mach-O files", 0.30)

    # 2. Pure-Python thin to arm64, retag iOS, align string pool, fix zerofill
    for m in list(machos):
        if m in native_ios_dylibs:
            continue
        archs = macho_archs(m)
        if "arm64" not in archs:
            if m == main_dylib:
                raise RuntimeError(f"no arm64 slice: {m} (archs={archs})")
            os.remove(m)
            machos.remove(m)
            emit("macho", f"removed non-arm64 helper: {os.path.relpath(m, out)}")
            continue
        thin_to_arm64(m)
        set_build_version_ios(
            m,
            minos=(17, 0, 0),
            sdk=(18, 0, 0),
            platform=(PLATFORM_IOSSIMULATOR if simulator else PLATFORM_IOS),
        )
        align_string_pool(m)
        n_zf = fix_zerofill_offsets(m)
        if n_zf:
            emit("macho", f"repaired {n_zf} zero-fill section offset(s) in {os.path.basename(m)}")

    # 3. Convert main MH_EXECUTE -> MH_DYLIB
    entry_offset = convert_execute_to_dylib(main_dylib, f"@loader_path/{os.path.basename(main_dylib)}")
    emit("macho", f"converted {exe} -> {os.path.basename(main_dylib)} (entry_offset={hex(entry_offset)})", 0.45)

    # 3b. Pure-Python VM reservation scanner
    reservation_sites = []
    for m in machos:
        if m == main_dylib or os.path.getsize(m) >= (4 << 20):
            try:
                reservation_sites.extend(scan_reservations.scan_binary(m, divisor=reservation_divisor))
            except Exception as exc:
                emit("macho", f"note: reservation scan skipped for {os.path.basename(m)}: {exc}")
    if reservation_sites:
        emit("macho", f"detected {len(reservation_sites)} VM reservation site(s)")

    # 4. Gap analysis against iOS SDK (or offline index) + MacContainer base shims
    emit("shims", "Analyzing iOS symbol gaps & emitting game shims...", 0.55)
    idx = gap.IOSIndex(index_path=sdk_index, prefer_offline=bool(no_xcode or sdk_index or not want_xcode_stubs))
    ios_names = idx.names
    missing = defaultdict(set)
    foreign = defaultdict(set)

    def target_of(p):
        t = REEXPORT_INSTEAD.get(lib_name(p)) or ios_path(p, ios_names)
        return t if t in ios_names or t.startswith("@rpath/") else None

    guest_machos = [m for m in machos if m not in native_ios_dylibs]
    deps = {m: dependents(m) for m in guest_machos}
    by_name = {}
    for m in guest_machos:
        for dep in deps[m]:
            if dep.startswith("/"):
                by_name[lib_name(dep)] = dep
        for lib, sym, weak in gap.imports(m):
            if lib.startswith("<") or lib not in by_name:
                continue
            p = by_name[lib]
            name = lib_name(p)
            alias_name = SHIM_LIB_ALIASES.get(name)
            if sym in base_exports.get(name, ()) or (alias_name and sym in base_exports.get(alias_name, ())):
                continue
            t = target_of(p)
            if t and not t.startswith("@rpath/") and idx.provides(t, sym):
                continue
            home = linkable_owner(idx, sym)
            if home:
                foreign[p].add(home)
            else:
                missing[p].add(sym)

    system_libs = {d for ds in deps.values() for d in ds if d.startswith("/")}
    work_dir = os.path.join(os.path.dirname(out), ".pack_tmp")
    os.makedirs(work_dir, exist_ok=True)
    shims_dir = os.path.join(out, "Shims")
    os.makedirs(shims_dir, exist_ok=True)

    needs_game_shim = {
        p for p in system_libs
        if missing[p] or foreign[p] or (not target_of(p) and lib_name(p) not in base_exports)
        or (lib_name(p) in REEXPORT_INSTEAD and lib_name(p) not in base_exports)
    }
    kinds = classify({p: missing[p] for p in needs_game_shim if missing[p]}, work_dir, use_xcode=want_xcode_stubs)

    built_game_shims = []
    for p in sorted(needs_game_shim):
        name = lib_name(p)
        out_shim = os.path.join(shims_dir, f"libGameShim_{name}.dylib")
        if want_xcode_stubs:
            src = os.path.join(work_dir, f"GameShim_{game_id}_{name}.m")
            with open(src, "w", encoding="utf-8") as sf:
                sf.write(gen_stub_source(name, missing[p], {s: kinds[(p, s)] for s in missing[p]}))
            cmd = [
                "xcrun", "-sdk", ("iphonesimulator" if simulator else "iphoneos"), "clang", "-fobjc-arc",
                "-target", ("arm64-apple-ios17.0-simulator" if simulator else "arm64-apple-ios17.0"),
                "-dynamiclib", "-install_name", f"@rpath/libGameShim_{name}.dylib",
                "-Wno-incompatible-library-redeclaration",
                "-framework", "Foundation", "-framework", "UIKit",
            ]
            if name in base_paths:
                cmd += ["-Wl,-reexport_library," + base_paths[name]]
            elif SHIM_LIB_ALIASES.get(name) in base_paths:
                cmd += ["-Wl,-reexport_library," + base_paths[SHIM_LIB_ALIASES[name]]]
            else:
                t = target_of(p)
                if t and t.startswith("@rpath/") and container_fw:
                    base_target = os.path.join(container_fw, os.path.basename(t))
                    if os.path.exists(base_target):
                        cmd += ["-Wl,-reexport_library," + base_target]
                elif t and ".framework/" in t:
                    cmd += ["-F" + sdk + os.path.dirname(t.split(".framework/")[0]), "-Wl,-reexport_framework," + lib_name(t)]
                elif t:
                    cmd += ["-Wl,-reexport_library," + sdk + re.sub(r"\.dylib$", ".tbd", t)]
            for f in sorted(foreign[p]):
                if ".framework/" in f:
                    cmd += ["-F" + sdk + os.path.dirname(f.split(".framework/")[0]), "-Wl,-reexport_framework," + lib_name(f)]
                else:
                    cmd += ["-Wl,-reexport_library," + sdk + re.sub(r"\.dylib$", ".tbd", f)]
            run(*cmd, src, "-o", out_shim)
            rewrite_load_commands(
                out_shim,
                add_rpaths=["@executable_path/Frameworks", "@loader_path"],
                strip_codesign=True,
            )
        else:
            reexports = []
            if name in base_exports:
                reexports.append(f"@executable_path/Frameworks/libShim_{name}.dylib")
            elif SHIM_LIB_ALIASES.get(name) in base_exports:
                reexports.append(f"@executable_path/Frameworks/libShim_{SHIM_LIB_ALIASES[name]}.dylib")
            else:
                t = target_of(p)
                if t and t.startswith("@rpath/"):
                    reexports.append("@executable_path/Frameworks/" + os.path.basename(t))
                elif t:
                    reexports.append(t)
            for f in sorted(foreign[p]):
                if f not in reexports:
                    reexports.append(f)

            funcs, data_syms, str_syms, objc_cls = [], [], [], set()
            for sym in sorted(missing[p]):
                if sym.startswith("_OBJC_EHTYPE_$_"):
                    continue
                if sym.startswith("_OBJC_CLASS_$_"):
                    objc_cls.add(sym[len("_OBJC_CLASS_$_"):])
                elif sym.startswith("_OBJC_METACLASS_$_"):
                    objc_cls.add(sym[len("_OBJC_METACLASS_$_"):])
                elif kinds.get((p, sym), "func") == "data":
                    if STRING_CONSTANT.search(sym):
                        str_syms.append(sym)
                    else:
                        data_syms.append(sym)
                else:
                    funcs.append(sym)

            stub_emitter.emit_stub_dylib(
                out_shim,
                install_name=f"@rpath/libGameShim_{name}.dylib",
                reexports=reexports,
                functions=funcs,
                data_symbols=data_syms,
                string_constants=str_syms,
                objc_classes=sorted(objc_cls),
                rpaths=("@executable_path/Frameworks", "@loader_path"),
                platform=("iossimulator" if simulator else "ios"),
                objc_super_lib="@executable_path/Frameworks/libShim_AppKit.dylib",
                objc_super_class="MCStubObject",
            )
        built_game_shims.append(out_shim)
        emit("shims", f"game shim {name}: {len(missing[p])} stubs, foreign={len(foreign[p])}")

    # 5. Pure-Python rewrite of load commands and rpaths on guest Mach-Os
    emit("rewrite", "Rewriting Mach-O load commands & rpaths...", 0.72)
    guest_fw_dir = os.path.join(contents, "Frameworks")
    for m in guest_machos:
        change_deps = {}
        loader_to_contents = rel_loader(m, contents)
        loader_to_macos = rel_loader(m, macos_dir)
        for dep in deps[m]:
            if dep in needs_game_shim:
                change_deps[dep] = f"@rpath/libGameShim_{lib_name(dep)}.dylib"
            elif dep.startswith("/") and lib_name(dep) in base_exports:
                change_deps[dep] = f"@executable_path/Frameworks/libShim_{lib_name(dep)}.dylib"
            elif dep.startswith("/System/") and SHIM_LIB_ALIASES.get(lib_name(dep)) in base_exports:
                change_deps[dep] = f"@executable_path/Frameworks/libShim_{SHIM_LIB_ALIASES[lib_name(dep)]}.dylib"
            elif dep.startswith("/System/") and ios_path(dep, ios_names) != dep:
                change_deps[dep] = ios_path(dep, ios_names)
            elif not dep.startswith("/") and ios_path(dep) != dep:
                change_deps[dep] = ios_path(dep)
            elif dep.startswith("@executable_path/../"):
                change_deps[dep] = dep.replace("@executable_path/../", f"{loader_to_contents}/")
            elif dep.startswith("@executable_path/"):
                change_deps[dep] = dep.replace("@executable_path/", f"{loader_to_macos}/")

        change_rpaths = {}
        for rp in get_rpaths(m):
            if rp == "@executable_path":
                new = loader_to_macos
            else:
                new = rp.replace("@executable_path/../", f"{loader_to_contents}/")
                if new.startswith("@executable_path/"):
                    new = new.replace("@executable_path/", f"{loader_to_macos}/")
            if new != rp:
                change_rpaths[rp] = new

        own_id = get_install_name(m)
        new_id = ios_path(own_id) if (own_id and not own_id.startswith("/") and ios_path(own_id) != own_id) else None
        effective_deps = [change_deps.get(dep, dep) for dep in deps[m]]
        uses_rpath = any(dep.startswith("@rpath/") for dep in effective_deps)
        wanted_rpaths = []
        if uses_rpath or needs_game_shim:
            wanted_rpaths.append("@executable_path/Frameworks")
        if needs_game_shim:
            wanted_rpaths.append(rel_loader(m, shims_dir))
        if uses_rpath and os.path.isdir(guest_fw_dir):
            wanted_rpaths.append(rel_loader(m, guest_fw_dir))
        if uses_rpath:
            wanted_rpaths.append("@loader_path")

        rewrite_load_commands(
            m,
            change_deps=change_deps,
            change_rpaths=change_rpaths,
            add_rpaths=wanted_rpaths,
            new_id=new_id,
            strip_codesign=True,
        )

    # 6. Sign Mach-Os unless --unsigned (or ad-hoc sign for --simulator)
    signed_team = ""
    if simulator:
        for m in machos + built_game_shims:
            run("codesign", "-f", "-s", "-", m)
    elif not unsigned:
        t_default = os.environ.get("T") or os.path.join(tempfile.gettempdir(), "macos-on-ios")
        bid = container_bid or f"{os.environ.get('BUNDLE_PREFIX', 'com.example')}.maccontainer"
        eff_team = team
        prof_path = os.path.join(os.path.abspath(container), "embedded.mobileprovision") if container else ""
        if not eff_team and prof_path and os.path.exists(prof_path):
            cms = subprocess.run(["security", "cms", "-D", "-i", prof_path], capture_output=True)
            if cms.returncode == 0:
                prof = plistlib.loads(cms.stdout)
                tids = prof.get("TeamIdentifier") or []
                if tids:
                    eff_team = tids[0]
        if not eff_team:
            raise ValueError("Pass --team (or env TEAM) or provide a container with embedded.mobileprovision")

        bin_dir = os.path.join(t_default, "bin")
        os.makedirs(bin_dir, exist_ok=True)
        signer_bin = os.path.join(bin_dir, "mc_sign_mac")
        selfsign_c = os.path.join(ROOT, "container", "selfsign.c")
        selfsign_h = os.path.join(ROOT, "container", "selfsign.h")
        wwdr_h = os.path.join(ROOT, "container", "wwdr_certs.h")
        mac_sign_c = os.path.join(HERE, "mc_sign_mac.c")
        need_build = not os.path.exists(signer_bin) or any(
            os.path.exists(src) and os.path.getmtime(src) > os.path.getmtime(signer_bin)
            for src in (selfsign_c, selfsign_h, wwdr_h, mac_sign_c)
        )
        if need_build:
            run(
                "xcrun", "-sdk", "macosx", "clang", "-arch", "arm64", "-Wall", "-Werror",
                "-I", os.path.join(ROOT, "container"),
                "-framework", "Security", "-framework", "CoreFoundation",
                selfsign_c, mac_sign_c, "-o", signer_bin,
            )
            if identity:
                run("codesign", "-f", "-s", identity, signer_bin)

        appid = f"{eff_team}.{bid}"
        for m in machos + built_game_shims:
            if p12:
                run(signer_bin, "--p12", os.path.abspath(p12), p12_pass, m, eff_team, appid)
            else:
                run(signer_bin, m, identity, eff_team, appid)

        cs_info = subprocess.run(["codesign", "-dvvv", main_dylib], capture_output=True, text=True, encoding="utf-8", errors="replace")
        cs_text = cs_info.stdout + cs_info.stderr
        cs_ent = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", main_dylib],
                                capture_output=True, text=True, encoding="utf-8", errors="replace").stdout
        cs_verify = subprocess.run(["codesign", "-vvvv", "--strict", main_dylib], capture_output=True, text=True, encoding="utf-8", errors="replace")
        if (cs_verify.returncode != 0
                or f"Identifier={bid}" not in cs_text
                or f"TeamIdentifier={eff_team}" not in cs_text
                or appid not in cs_ent
                or eff_team not in cs_ent):
            raise RuntimeError(
                f"Main dylib signature verification failed for {main_dylib}:\n"
                f"{cs_verify.stdout}{cs_verify.stderr}\n{cs_text}\n{cs_ent}"
            )
        if not p12 and "Apple Worldwide Developer Relations Certification Authority" not in cs_text:
            raise RuntimeError(f"Missing WWDR chain in {main_dylib}:\n{cs_text}")
        signed_team = eff_team

    # Optional cover, hero backdrop & title logo copy into game package root
    if artwork and os.path.isfile(artwork):
        ext = os.path.splitext(artwork)[1].lower()
        if ext in (".jpg", ".jpeg", ".png"):
            dst_ext = ".jpg" if ext in (".jpg", ".jpeg") else ".png"
            shutil.copy2(artwork, os.path.join(out, f"cover{dst_ext}"))
        art_dir = os.path.dirname(os.path.abspath(artwork))
        art_abs = os.path.abspath(artwork)
        for cand_hero in ("hero.jpg", "hero.png", "library_hero.jpg", "library_hero.png"):
            hp = os.path.join(art_dir, cand_hero)
            if os.path.isfile(hp) and os.path.abspath(hp) != art_abs:
                hext = ".jpg" if cand_hero.endswith(".jpg") else ".png"
                shutil.copy2(hp, os.path.join(out, f"hero{hext}"))
                break
        for cand_logo in ("logo_schinese.png", "logo_zh.png", "logo.png"):
            lp = os.path.join(art_dir, cand_logo)
            if os.path.isfile(lp) and os.path.abspath(lp) != art_abs:
                shutil.copy2(lp, os.path.join(out, "logo.png"))
                break

    # 7. Write game_manifest.json
    redirects = dict(r.split("=", 1) for r in redirect)
    app_base = os.path.basename(mac_app.rstrip("/\\"))
    if app_base and app_base != "Mac":
        redirects.setdefault(f"/{app_base}/Contents", f"Documents/Games/{game_id}/Mac/Contents")
    manifest = {
        "id": game_id,
        "name": display_name,
        "bundle_id": mac_plist.get("CFBundleIdentifier", ""),
        "exe_name": exe,
        "dylib_rel": f"Mac/Contents/MacOS/{exe}.dylib",
        "mac_root_rel": "Mac",
        "entry_offset": entry_offset,
        "block_network": not allow_network,
        "cold_boot": cold_boot,
        "bounded_reservations": bool(bounded_reservations or reservation_sites),
        "reservation_sites": reservation_sites,
        "redirects": redirects,
        "app_parent_redirect": redirect_app_parent or "",
        "signed_team": signed_team,
    }
    if steam_app_id:
        manifest["steam_app_id"] = str(steam_app_id)
        for appid_dir in (mac_root, os.path.join(contents, "MacOS")):
            os.makedirs(appid_dir, exist_ok=True)
            appid_file = os.path.join(appid_dir, "steam_appid.txt")
            if not os.path.exists(appid_file):
                with open(appid_file, "w", encoding="utf-8") as sf:
                    sf.write(f"{steam_app_id}\n")
    if isinstance(hardware_profile, dict) and hardware_profile:
        manifest["hardware_profile"] = hardware_profile
    if isinstance(repack_meta, dict) and repack_meta:
        manifest["repack"] = {
            "engine": repack_meta.get("engine", ""),
            "engine_version": repack_meta.get("engine_version", ""),
            "injected_shims": repack_meta.get("injected_shims", []),
        }
    with open(os.path.join(out, "game_manifest.json"), "w", encoding="utf-8") as mf:
        json.dump(manifest, mf, indent=2, ensure_ascii=False)
    emit("manifest", f"wrote {out}/game_manifest.json (team={signed_team or 'unsigned'})", 0.85)

    # Optional ZIP64 package output
    zip_path = None
    if zip_out:
        zip_path = os.path.abspath(zip_out)
        create_game_zip(out, zip_path, progress_cb=progress_cb)
        emit("zip", f"wrote {zip_path}", 0.95)

    # 8. Optional push to iPad container over USB (devicectl)
    if push:
        udid = os.environ.get("UDID")
        if not udid:
            raise ValueError("UDID env var required for --push")
        bid = container_bid or f"{os.environ.get('BUNDLE_PREFIX', 'com.example')}.maccontainer"
        dest = f"Documents/Games/{game_id}"
        run(
            "xcrun", "devicectl", "device", "copy", "to",
            "--device", udid,
            "--domain-type", "appDataContainer",
            "--domain-identifier", bid,
            "--source", out,
            "--destination", dest,
        )
        emit("push", f"pushed {out} -> {bid}:{dest}", 1.0)

    shutil.rmtree(work_dir, ignore_errors=True)
    return {
        "out_dir": out,
        "zip_path": zip_path,
        "manifest": manifest,
        "macho_count": len(machos),
        "shim_count": len(built_game_shims),
        "reservation_sites": len(reservation_sites),
    }


def main(argv=None):
    t_default = os.environ.get("T") or os.path.join(tempfile.gettempdir(), "macos-on-ios")
    default_bid = f"{os.environ.get('BUNDLE_PREFIX', 'com.example')}.maccontainer"
    default_container = os.path.join(t_default, default_bid, "MacContainer.app")

    ap = argparse.ArgumentParser(description="Pack a macOS arm64 .app into a MacContainer game package")
    ap.add_argument("mac_app")
    ap.add_argument("out_game_dir")
    ap.add_argument("--container", default=default_container, help="Path to built MacContainer.app")
    ap.add_argument("--shims-json", default=None, help="Path to base_shims.json (auto-discovers tools/base_shims.json)")
    ap.add_argument("--sdk-index", default=None, help="Path to offline ios_sdk_index.txt.xz")
    ap.add_argument("--id", dest="game_id", help="Game ID under Documents/Games/ (default: sanitized exe name)")
    ap.add_argument("--identity", default=os.environ.get("IDENTITY"))
    ap.add_argument("--team", default=os.environ.get("TEAM", ""))
    ap.add_argument("--p12", default=os.environ.get("P12_PATH"), help="PKCS#12 (.p12) file for prompt-free Mac signing")
    ap.add_argument("--p12-pass", default=os.environ.get("P12_PASS", ""), help="Password for --p12")
    ap.add_argument("--unsigned", action="store_true", help="Leave Mach-Os unsigned for on-device .p12 signing")
    ap.add_argument("--simulator", action="store_true", help="Retag Mach-Os & stubs for arm64 iOS Simulator and ad-hoc sign")
    ap.add_argument("--no-xcode", action="store_true", help="Force pure-Python zero-Xcode mode (auto-enabled without Xcode)")
    ap.add_argument("--use-xcode-stubs", action="store_true", help="Compile ObjC stub dylibs with clang instead of pure Python")
    ap.add_argument("--push", action="store_true", help="Push packed game to UDID MacContainer Documents/Games/<id>")
    ap.add_argument("--container-bid", default=default_bid)
    ap.add_argument("--exclude", action="append", default=[])
    ap.add_argument("--redirect", action="append", default=[])
    ap.add_argument("--redirect-app-parent")
    ap.add_argument("--allow-network", action="store_true")
    ap.add_argument("--cold-boot", action="store_true")
    ap.add_argument("--bounded-reservations", action="store_true")
    ap.add_argument("--reservation-divisor", type=int, default=4)
    ap.add_argument("--zip", dest="zip_out", default=None, help="Also create a ZIP64 archive at this path")
    ap.add_argument("--artwork", default=None, help="Optional cover image to copy as cover.jpg/.png")
    ap.add_argument("--steam-app-id", default=None, help="Optional Steam AppID metadata to record in game_manifest.json")
    ap.add_argument("--hardware-profile-json", default=None, help="Optional JSON string for hardware_profile in game_manifest.json")
    ap.add_argument("--repack-engine", default="auto", choices=["auto", "none", "love2d", "godot", "rpgmaker", "renpy", "fna"],
                    help="L1/L2 zero-JIT engine repack mode (default: auto)")
    ap.add_argument("--runner-dir", default=None, help="Optional custom directory with arm64 engine runner templates")
    a = ap.parse_args(argv)

    hw_prof = None
    if a.hardware_profile_json:
        try:
            hw_prof = json.loads(a.hardware_profile_json)
        except ValueError as exc:
            sys.exit(f"Invalid --hardware-profile-json: {exc}")

    try:
        pack_game_api(
            a.mac_app,
            a.out_game_dir,
            container=a.container,
            shims_json=a.shims_json,
            sdk_index=a.sdk_index,
            game_id=a.game_id,
            identity=a.identity,
            team=a.team,
            p12=a.p12,
            p12_pass=a.p12_pass,
            unsigned=a.unsigned,
            simulator=a.simulator,
            push=a.push,
            container_bid=a.container_bid,
            exclude=a.exclude,
            redirect=a.redirect,
            redirect_app_parent=a.redirect_app_parent,
            allow_network=a.allow_network,
            cold_boot=a.cold_boot,
            bounded_reservations=a.bounded_reservations,
            reservation_divisor=a.reservation_divisor,
            no_xcode=a.no_xcode,
            use_xcode_stubs=a.use_xcode_stubs,
            zip_out=a.zip_out,
            artwork=a.artwork,
            steam_app_id=a.steam_app_id,
            hardware_profile=hw_prof,
            repack_engine=a.repack_engine,
            runner_dir=a.runner_dir,
        )
    except (RuntimeError, ValueError, FileNotFoundError) as exc:
        sys.exit(str(exc))


if __name__ == "__main__":
    main()

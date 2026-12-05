#!/usr/bin/env python3
"""Pack a macOS arm64 .app into a portable MacContainer game package (and optionally push via USB)."""
import argparse
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
SHIM_DIR = os.path.join(ROOT, "shim")
sys.path.insert(0, HERE)
import gap  # noqa: E402
from macho import align_string_pool, convert_execute_to_dylib, fix_zerofill_offsets, patch_metallib_header  # noqa: E402
import scan_reservations  # noqa: E402

SDK = gap.SDK
MACHO_MAGICS = {b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
DATA_NAME = re.compile(r"^_(k[A-Z_]|NS\w*(Notification|ColorSpace|PasteboardType\w*|PboardType|Key|RunLoopMode|VersionNumber)$|NS\w*Hint\w*|NSFontWeight|NSApp$)")
STRING_CONSTANT = re.compile(r"Notification|Key|Property|Type|Name|ColorSpace|Pasteboard|RunLoopMode|Hint|kSecOID|kCFNetwork|kCGDisplay|kTIS")
REEXPORT_INSTEAD = {
    "Cocoa": "@rpath/libShim_AppKit.dylib",
}


def run(*cmd):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"FAILED: {' '.join(cmd[:8])}...\n{r.stderr[-3000:]}")
    return r.stdout


def is_macho(path):
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    if ".dSYM/" in path or os.path.basename(path).startswith("._"):
        return False
    try:
        with open(path, "rb") as f:
            hdr = f.read(32)
        if len(hdr) < 16 or hdr[:4] not in MACHO_MAGICS:
            return False
        if hdr[:4] == b"\xcf\xfa\xed\xfe":
            filetype = struct.unpack_from("<I", hdr, 12)[0]
            return filetype in (2, 6, 8)  # MH_EXECUTE, MH_DYLIB, MH_BUNDLE
        if hdr[:4] in (b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"):
            r = subprocess.run(["otool", "-hv", path], capture_output=True, text=True)
            return any(t in r.stdout for t in ("EXECUTE", "DYLIB", "BUNDLE"))
        return False
    except OSError:
        return False


def lib_name(path):
    return os.path.basename(path).split(".")[0]


def ios_path(mac_path, names=None):
    if names is not None and mac_path in names:
        return mac_path
    return re.sub(r"(\w+)\.framework/Versions/\w+/\1$", r"\1.framework/\1", mac_path)


def flatten_framework(fw):
    cur = os.path.join(fw, "Versions", "Current")
    if not os.path.isdir(cur):
        return
    real = os.path.realpath(cur)
    for n in os.listdir(fw):
        if os.path.islink(os.path.join(fw, n)):
            os.remove(os.path.join(fw, n))
    for n in os.listdir(real):
        shutil.move(os.path.join(real, n), os.path.join(fw, n))
    shutil.rmtree(os.path.join(fw, "Versions"))
    plist = os.path.join(fw, "Resources", "Info.plist")
    if os.path.exists(plist):
        shutil.move(plist, os.path.join(fw, "Info.plist"))
    shutil.rmtree(os.path.join(fw, "_CodeSignature"), ignore_errors=True)


def dependents(binary):
    out = subprocess.run(["xcrun", "dyld_info", "-arch", "arm64", "-dependents", binary],
                         capture_output=True, text=True).stdout
    paths = re.findall(r"^[ \t]+(?:\S+[ \t]+)?([/@]\S+)$", out, re.M)
    return [p for p in paths if p.startswith(("/System/", "/usr/lib/", "@"))]


def linkable_owner(idx, sym):
    cands = [n for n in idx.names if (".framework/" in n and "/PrivateFrameworks/" not in n and "/SubFrameworks/" not in n)
             or re.fullmatch(r"/usr/lib/[^/]+\.dylib", n)]
    hits = [n for n in cands if sym in idx.owners and idx.owners[sym] & idx.tree(n)]
    return min(hits, key=len) if hits else None


def classify(symbols_by_lib, work_dir):
    tool = os.path.join(work_dir, "macinfo")
    if not os.path.exists(tool):
        run("xcrun", "-sdk", "macosx", "clang", "-fobjc-arc", "-framework", "Foundation",
            os.path.join(HERE, "macinfo.m"), "-o", tool)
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
        out.append(f'@implementation {cls}\n+ (BOOL)resolveInstanceMethod:(SEL)s {{ return [super resolveInstanceMethod:s] || ShimStubResolve(self, s, NO); }}'
                   f'\n+ (BOOL)resolveClassMethod:(SEL)s {{ return [super resolveClassMethod:s] || ShimStubResolve(self, s, YES); }}\n@end')

    for cls in list(classes):
        emit(cls)
    return "\n".join(out) + "\n"


def load_base_shims(container_fw_dir):
    exports = {}
    paths = {}
    json_path = None
    if os.path.isfile(container_fw_dir) and container_fw_dir.endswith(".json"):
        json_path = container_fw_dir
        container_fw_dir = os.path.join(os.path.dirname(json_path), "Frameworks")
    else:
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

    if not os.path.isdir(container_fw_dir):
        return exports, paths
    for fn in sorted(os.listdir(container_fw_dir)):
        if not (fn.startswith("libShim_") and fn.endswith(".dylib")):
            continue
        name = fn[len("libShim_"):-len(".dylib")]
        p = os.path.join(container_fw_dir, fn)
        exports[name] = set(run("nm", "-gUj", p).split())
        paths[name] = p
    return exports, paths


def rel_loader(from_file, target_dir):
    rel = os.path.relpath(target_dir, os.path.dirname(from_file))
    return "@loader_path" if rel == "." else f"@loader_path/{rel}"


def main():
    t_default = os.environ.get("T") or "/tmp/macos-on-ios"
    default_bid = f"{os.environ.get('BUNDLE_PREFIX', 'com.example')}.maccontainer"
    default_container = os.path.join(t_default, default_bid, "MacContainer.app")

    ap = argparse.ArgumentParser()
    ap.add_argument("mac_app")
    ap.add_argument("out_game_dir")
    ap.add_argument("--container", default=default_container, help="Path to built MacContainer.app")
    ap.add_argument("--id", dest="game_id", help="Game ID under Documents/Games/ (default: sanitized exe name)")
    ap.add_argument("--identity", default=os.environ.get("IDENTITY"))
    ap.add_argument("--team", default=os.environ.get("TEAM", ""))
    ap.add_argument("--p12", default=os.environ.get("P12_PATH"), help="PKCS#12 (.p12) file for prompt-free Mac signing")
    ap.add_argument("--p12-pass", default=os.environ.get("P12_PASS", ""), help="Password for --p12")
    ap.add_argument("--unsigned", action="store_true", help="Leave Mach-Os unsigned for on-device .p12 signing")
    ap.add_argument("--push", action="store_true", help="Push packed game to UDID MacContainer Documents/Games/<id>")
    ap.add_argument("--container-bid", default=default_bid)
    ap.add_argument("--exclude", action="append", default=[])
    ap.add_argument("--redirect", action="append", default=[])
    ap.add_argument("--redirect-app-parent")
    ap.add_argument("--allow-network", action="store_true")
    ap.add_argument("--cold-boot", action="store_true")
    ap.add_argument("--bounded-reservations", action="store_true")
    ap.add_argument("--reservation-divisor", type=int, default=4)
    a = ap.parse_args()

    if not a.unsigned and not a.identity and not a.p12:
        sys.exit("Pass --identity (or env IDENTITY), --p12, or --unsigned")

    mac_app = os.path.abspath(a.mac_app)
    out = os.path.abspath(a.out_game_dir)
    container_fw = os.path.join(os.path.abspath(a.container), "Frameworks")
    base_exports, base_paths = load_base_shims(container_fw)
    if not base_exports:
        sys.exit(f"No libShim_*.dylib found in container Frameworks: {container_fw}")

    src_contents = os.path.join(mac_app, "Contents")
    mac_plist = plistlib.load(open(os.path.join(src_contents, "Info.plist"), "rb"))
    exe = mac_plist["CFBundleExecutable"]
    display_name = mac_plist.get("CFBundleDisplayName") or mac_plist.get("CFBundleName") or exe
    game_id = a.game_id or re.sub(r"[^a-zA-Z0-9._-]+", "_", exe).strip("_").lower()

    # 1. Copy Contents -> <out>/Mac/Contents
    shutil.rmtree(out, ignore_errors=True)
    mac_root = os.path.join(out, "Mac")
    contents = os.path.join(mac_root, "Contents")
    skip = {os.path.normpath(os.path.join(src_contents, e)) for e in a.exclude}
    shutil.copytree(
        src_contents,
        contents,
        symlinks=True,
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

    patched_metallibs = 0
    for d, _, fs in os.walk(mac_root):
        for f in fs:
            if f.endswith(".metallib") and patch_metallib_header(os.path.join(d, f)):
                patched_metallibs += 1
    if patched_metallibs:
        print(f"patched {patched_metallibs} Mac .metallib header(s) for iOS")

    macos_dir = os.path.join(contents, "MacOS")
    orig_exe = os.path.join(macos_dir, exe)
    main_dylib = os.path.join(macos_dir, f"{exe}.dylib")
    os.rename(orig_exe, main_dylib)

    machos = [os.path.join(d, f) for d, _, fs in os.walk(mac_root) for f in fs if is_macho(os.path.join(d, f))]
    print(f"packed {len(machos)} guest Mach-O files")

    # 2. Thin to arm64, retag iOS, align string pool
    for m in list(machos):
        archs = run("lipo", "-archs", m).split()
        if "arm64" not in archs:
            if m == main_dylib:
                sys.exit(f"no arm64 slice: {m}")
            os.remove(m)
            machos.remove(m)
            print(f"removed x86_64-only helper: {os.path.relpath(m, out)}")
            continue
        if len(archs) > 1:
            run("lipo", "-thin", "arm64", m, "-output", m)
        run("vtool", "-set-build-version", "ios", "17.0", "27.1", "-replace", "-output", m, m)
        align_string_pool(m)
        n_zf = fix_zerofill_offsets(m)
        if n_zf:
            print(f"repaired {n_zf} zero-fill section offset(s) in {os.path.basename(m)}")

    # 3. Convert main MH_EXECUTE -> MH_DYLIB
    entry_offset = convert_execute_to_dylib(main_dylib, f"@loader_path/{os.path.basename(main_dylib)}")
    print(f"converted {exe} -> {os.path.basename(main_dylib)} (entry_offset={hex(entry_offset)})")

    # 3b. Scan large guest binaries for oversized VM reservation helpers
    reservation_sites = []
    for m in machos:
        if m == main_dylib or os.path.getsize(m) >= (4 << 20):
            try:
                reservation_sites.extend(
                    scan_reservations.scan_binary(m, divisor=a.reservation_divisor)
                )
            except Exception as exc:
                print(f"note: reservation scan skipped for {os.path.basename(m)}: {exc}")
    if reservation_sites:
        print(f"detected {len(reservation_sites)} VM reservation site(s)")

    # 4. Gap analysis against iOS SDK + MacContainer base shims
    idx = gap.IOSIndex()
    ios_names = idx.names
    missing = defaultdict(set)
    foreign = defaultdict(set)

    def target_of(p):
        t = REEXPORT_INSTEAD.get(lib_name(p)) or ios_path(p, ios_names)
        return t if t in ios_names or t.startswith("@rpath/") else None

    deps = {m: dependents(m) for m in machos}
    by_name = {}
    for m in machos:
        for dep in deps[m]:
            if dep.startswith("/"):
                by_name[lib_name(dep)] = dep
        for lib, sym, weak in gap.imports(m):
            if lib.startswith("<") or lib not in by_name:
                continue
            p = by_name[lib]
            name = lib_name(p)
            if sym in base_exports.get(name, ()):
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
    kinds = classify({p: missing[p] for p in needs_game_shim if missing[p]}, work_dir)

    built_game_shims = []
    for p in sorted(needs_game_shim):
        name = lib_name(p)
        out_shim = os.path.join(shims_dir, f"libGameShim_{name}.dylib")
        src = os.path.join(work_dir, f"GameShim_{game_id}_{name}.m")
        open(src, "w").write(gen_stub_source(name, missing[p], {s: kinds[(p, s)] for s in missing[p]}))
        cmd = [
            "xcrun", "-sdk", "iphoneos", "clang", "-fobjc-arc", "-target", "arm64-apple-ios17.0",
            "-dynamiclib", "-install_name", f"@rpath/libGameShim_{name}.dylib",
            "-Wno-incompatible-library-redeclaration",
            "-framework", "Foundation", "-framework", "UIKit",
        ]
        if name in base_paths:
            cmd += ["-Wl,-reexport_library," + base_paths[name]]
        else:
            t = target_of(p)
            if t and t.startswith("@rpath/"):
                base_target = os.path.join(container_fw, os.path.basename(t))
                if os.path.exists(base_target):
                    cmd += ["-Wl,-reexport_library," + base_target]
            elif t and ".framework/" in t:
                cmd += ["-F" + SDK + os.path.dirname(t.split(".framework/")[0]), "-Wl,-reexport_framework," + lib_name(t)]
            elif t:
                cmd += ["-Wl,-reexport_library," + SDK + re.sub(r"\.dylib$", ".tbd", t)]
        for f in sorted(foreign[p]):
            if ".framework/" in f:
                cmd += ["-F" + SDK + os.path.dirname(f.split(".framework/")[0]), "-Wl,-reexport_framework," + lib_name(f)]
            else:
                cmd += ["-Wl,-reexport_library," + SDK + re.sub(r"\.dylib$", ".tbd", f)]
        run(*cmd, src, "-o", out_shim)
        for rp in ("@executable_path/Frameworks", "@loader_path"):
            subprocess.run(["install_name_tool", "-add_rpath", rp, out_shim], capture_output=True)
        built_game_shims.append(out_shim)
        print(f"game shim {name}: {len(missing[p])} stubs, foreign={len(foreign[p])}")

    # 5. Rewrite load commands and rpaths on guest Mach-Os
    guest_fw_dir = os.path.join(contents, "Frameworks")
    for m in machos:
        changes = []
        loader_to_contents = rel_loader(m, contents)
        loader_to_macos = rel_loader(m, macos_dir)
        for dep in deps[m]:
            if dep in needs_game_shim:
                changes += ["-change", dep, f"@rpath/libGameShim_{lib_name(dep)}.dylib"]
            elif dep.startswith("/") and lib_name(dep) in base_exports:
                changes += ["-change", dep, f"@executable_path/Frameworks/libShim_{lib_name(dep)}.dylib"]
            elif dep.startswith("/System/") and ios_path(dep, ios_names) != dep:
                changes += ["-change", dep, ios_path(dep, ios_names)]
            elif not dep.startswith("/") and ios_path(dep) != dep:
                changes += ["-change", dep, ios_path(dep)]
            elif dep.startswith("@executable_path/../"):
                changes += ["-change", dep, dep.replace("@executable_path/../", f"{loader_to_contents}/")]
            elif dep.startswith("@executable_path/"):
                changes += ["-change", dep, dep.replace("@executable_path/", f"{loader_to_macos}/")]

        rpaths = re.findall(r"cmd LC_RPATH\n\s+cmdsize \d+\n\s+path (.+?) \(offset \d+\)", run("otool", "-l", m))
        for rp in rpaths:
            if rp == "@executable_path":
                new = loader_to_macos
            else:
                new = rp.replace("@executable_path/../", f"{loader_to_contents}/")
                if new.startswith("@executable_path/"):
                    new = new.replace("@executable_path/", f"{loader_to_macos}/")
            if new != rp:
                changes += ["-rpath", rp, new]

        own = run("otool", "-D", m).splitlines()[1:]
        if own and not own[0].startswith("/") and ios_path(own[0]) != own[0]:
            changes += ["-id", ios_path(own[0])]
        if changes:
            run("install_name_tool", *changes, m)
        for rp in ("@executable_path/Frameworks", rel_loader(m, shims_dir), rel_loader(m, guest_fw_dir)):
            subprocess.run(["install_name_tool", "-add_rpath", rp, m], capture_output=True)

    # 6. Sign Mach-Os unless --unsigned
    signed_team = ""
    if not a.unsigned:
        team = a.team
        prof_path = os.path.join(os.path.abspath(a.container), "embedded.mobileprovision")
        if not team and os.path.exists(prof_path):
            cms = subprocess.run(["security", "cms", "-D", "-i", prof_path], capture_output=True)
            if cms.returncode == 0:
                prof = plistlib.loads(cms.stdout)
                tids = prof.get("TeamIdentifier") or []
                if tids:
                    team = tids[0]
        if not team:
            sys.exit("Pass --team (or env TEAM) or provide a container with embedded.mobileprovision")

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
            run("xcrun", "-sdk", "macosx", "clang", "-arch", "arm64", "-Wall", "-Werror",
                "-I", os.path.join(ROOT, "container"),
                "-framework", "Security", "-framework", "CoreFoundation",
                selfsign_c, mac_sign_c, "-o", signer_bin)
            if a.identity:
                run("codesign", "-f", "-s", a.identity, signer_bin)

        appid = f"{team}.{a.container_bid}"
        for m in machos + built_game_shims:
            if a.p12:
                run(signer_bin, "--p12", os.path.abspath(a.p12), a.p12_pass, m, team, appid)
            else:
                run(signer_bin, m, a.identity, team, appid)

        cs_info = subprocess.run(["codesign", "-dvvv", main_dylib], capture_output=True, text=True)
        cs_text = cs_info.stdout + cs_info.stderr
        cs_ent = subprocess.run(["codesign", "-d", "--entitlements", "-", "--xml", main_dylib],
                                capture_output=True, text=True).stdout
        cs_verify = subprocess.run(["codesign", "-vvvv", "--strict", main_dylib], capture_output=True, text=True)
        if (cs_verify.returncode != 0
                or f"Identifier={a.container_bid}" not in cs_text
                or f"TeamIdentifier={team}" not in cs_text
                or appid not in cs_ent
                or team not in cs_ent):
            sys.exit(f"Main dylib signature verification failed for {main_dylib}:\n"
                     f"{cs_verify.stdout}{cs_verify.stderr}\n{cs_text}\n{cs_ent}")
        if not a.p12 and "Apple Worldwide Developer Relations Certification Authority" not in cs_text:
            sys.exit(f"Missing WWDR chain in {main_dylib}:\n{cs_text}")
        signed_team = team

    # 7. Write game_manifest.json
    redirects = dict(r.split("=", 1) for r in a.redirect)
    app_base = os.path.basename(mac_app.rstrip("/"))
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
        "block_network": not a.allow_network,
        "cold_boot": a.cold_boot,
        "bounded_reservations": bool(a.bounded_reservations or reservation_sites),
        "reservation_sites": reservation_sites,
        "redirects": redirects,
        "app_parent_redirect": a.redirect_app_parent or "",
        "signed_team": signed_team,
    }
    json.dump(manifest, open(os.path.join(out, "game_manifest.json"), "w"), indent=2, ensure_ascii=False)
    print(f"wrote {out}/game_manifest.json (team={signed_team or 'unsigned'})")

    # 8. Optional push to iPad container
    if a.push:
        udid = os.environ.get("UDID")
        if not udid:
            sys.exit("UDID env var required for --push")
        dest = f"Documents/Games/{game_id}"
        run("xcrun", "devicectl", "device", "copy", "to",
            "--device", udid,
            "--domain-type", "appDataContainer",
            "--domain-identifier", a.container_bid,
            "--source", out,
            "--destination", dest)
        print(f"pushed {out} -> {a.container_bid}:{dest}")


if __name__ == "__main__":
    main()

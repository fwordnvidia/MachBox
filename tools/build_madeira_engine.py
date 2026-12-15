#!/usr/bin/env python3
"""Build libMadeiraEngine.dylib for iOS (or host test) in either prebuilt or lightweight diagnostic mode."""
from __future__ import annotations
import argparse
import os
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
CONTAINER_DIR = os.path.join(ROOT, "container")

os.environ.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")


def run(*cmd, env=None):
    merged = (env if env is not None else os.environ).copy()
    merged.setdefault("IPHONEOS_DEPLOYMENT_TARGET", "17.0")
    r = subprocess.run(cmd, capture_output=True, text=True, env=merged)
    if r.returncode != 0:
        sys.exit(f"FAILED: {' '.join(cmd)}\n{r.stderr[-3000:]}")
    return r.stdout


def build_madeira_engine(
    out_dylib: str,
    sdk_name: str = "iphoneos",
    target_triple: str = "arm64-apple-ios17.0",
    prebuilt_dir: str | None = None,
    codesign_identity: str | None = None,
    mode_file_out: str | None = None,
) -> dict:
    """Produce MacContainer.app/Frameworks/libMadeiraEngine.dylib.

    If `prebuilt_dir` contains a prebuilt `libMadeiraEngine.dylib` (from
    upstream/madeira/build/*/build.sh), copy it (and any companion Wine/FEX/DXMT
    libraries/resources) directly into the Frameworks folder. Otherwise, compile
    container/madeira_stub_plugin.c cleanly as the lightweight diagnostic plugin.
    """
    out_dylib = os.path.abspath(out_dylib)
    fw_dir = os.path.dirname(out_dylib)
    os.makedirs(fw_dir, exist_ok=True)

    upstream_dir = os.path.join(ROOT, "upstream", "madeira")
    has_upstream = os.path.isfile(os.path.join(upstream_dir, "LICENSE-EXCEPTION.md"))

    if prebuilt_dir:
        prebuilt_dir = os.path.abspath(prebuilt_dir)
        candidate = os.path.join(prebuilt_dir, "libMadeiraEngine.dylib")
        if not os.path.isfile(candidate):
            sys.exit(f"FAILED: --madeira-prebuilt '{prebuilt_dir}' missing libMadeiraEngine.dylib")
        exports = run("xcrun", "dyld_info", "-exports", candidate)
        if "_machbox_madeira_is_full_runtime" not in exports or os.path.getsize(candidate) < 1024 * 1024:
            sys.exit(f"FAILED: '{candidate}' does not look like a full prebuilt libMadeiraEngine.dylib")
        bundle_res = os.path.join(prebuilt_dir, "bundle_resources")
        required_res = ("prefix-template.tar.gz", "arm64ec-windows", "i386-windows", "d3d12")
        missing_res = [r for r in required_res if not os.path.exists(os.path.join(bundle_res, r))]
        if missing_res:
            sys.exit(
                f"FAILED: --madeira-prebuilt '{prebuilt_dir}/bundle_resources' missing required Wine/FEX payload: "
                + ", ".join(missing_res)
            )
        shutil.copy2(candidate, out_dylib)
        for fn in sorted(os.listdir(prebuilt_dir)):
            src = os.path.join(prebuilt_dir, fn)
            if fn == "libMadeiraEngine.dylib":
                continue
            dst = os.path.join(fw_dir, fn)
            if os.path.isfile(src) and fn.endswith(".dylib"):
                shutil.copy2(src, dst)
        if os.path.isdir(bundle_res):
            app_root = os.path.dirname(fw_dir)
            for item in sorted(os.listdir(bundle_res)):
                src_item = os.path.join(bundle_res, item)
                dst_item = os.path.join(app_root, "LICENSES" if item == "licenses" else item)
                if os.path.isdir(src_item):
                    subprocess.run(["ditto", src_item, dst_item], check=True)
                elif os.path.isfile(src_item):
                    shutil.copy2(src_item, dst_item)
        mode = "prebuilt"
    else:
        src = os.path.join(CONTAINER_DIR, "madeira_stub_plugin.c")
        inc = os.path.join(CONTAINER_DIR, "include")
        cmd = [
            "xcrun",
            *(["-sdk", sdk_name] if sdk_name != "host" else []),
            "clang",
            "-target",
            target_triple,
            "-dynamiclib",
            "-O2",
            "-Wall",
            "-Werror",
            "-I",
            inc,
            "-install_name",
            "@rpath/libMadeiraEngine.dylib",
            src,
            "-o",
            out_dylib,
        ]
        run(*cmd)
        mode = "lightweight_diagnostic"

    if codesign_identity:
        run("codesign", "-f", "-s", codesign_identity, out_dylib)

    if mode_file_out:
        os.makedirs(os.path.dirname(os.path.abspath(mode_file_out)), exist_ok=True)
        with open(mode_file_out, "w", encoding="utf-8") as mf:
            mf.write(mode + "\n")

    return {
        "mode": mode,
        "output": out_dylib,
        "upstream_present": has_upstream,
    }


def main():
    ap = argparse.ArgumentParser(description="Build or stage libMadeiraEngine.dylib")
    ap.add_argument("--out", required=True, help="Output dylib path (e.g. .../Frameworks/libMadeiraEngine.dylib)")
    ap.add_argument("--sdk", default="iphoneos", help="Xcode SDK name (iphoneos, iphonesimulator, host)")
    ap.add_argument("--target", default="arm64-apple-ios17.0", help="Clang target triple")
    ap.add_argument("--madeira-prebuilt", default=None, help="Optional directory containing prebuilt libMadeiraEngine.dylib")
    ap.add_argument("--codesign", default=None, help="Optional codesign identity (e.g. '-')")
    a = ap.parse_args()
    info = build_madeira_engine(
        out_dylib=a.out,
        sdk_name=a.sdk,
        target_triple=a.target,
        prebuilt_dir=a.madeira_prebuilt,
        codesign_identity=a.codesign,
    )
    print(f"libMadeiraEngine ({info['mode']}): {info['output']}")


if __name__ == "__main__":
    main()

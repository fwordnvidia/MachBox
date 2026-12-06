#!/usr/bin/env python3
"""Export the local Xcode iPhoneOS SDK .tbd symbol index to tools/ios_sdk_index.txt.xz."""
import argparse
import lzma
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import gap  # noqa: E402


def build_offline_index(out_path):
    sdk = gap.get_sdk_path(required=True)
    # Build directly from live .tbd files rather than an existing offline index.
    old_offline = gap.DEFAULT_OFFLINE_INDEX
    try:
        gap.DEFAULT_OFFLINE_INDEX = "__FORCE_LIVE_SDK__"
        idx = gap.IOSIndex(prefer_offline=False)
    finally:
        gap.DEFAULT_OFFLINE_INDEX = old_offline

    out_path = os.path.abspath(out_path)
    os.makedirs(os.path.dirname(out_path), exist_ok=True)
    with lzma.open(out_path, "wt", encoding="utf-8", preset=6) as f:
        for name in sorted(idx.names):
            reex = idx.reexports.get(name, [])
            if reex:
                f.write(f"L\t{name}\t" + "\t".join(reex) + "\n")
            else:
                f.write(f"L\t{name}\n")
            for sym in sorted(idx.direct.get(name, ())):
                f.write(sym + "\n")
    return len(idx.names), len(idx.owners), sdk


def main():
    ap = argparse.ArgumentParser(description="Build compressed offline iOS SDK symbol index")
    ap.add_argument("-o", "--output", default=os.path.join(HERE, "ios_sdk_index.txt.xz"))
    a = ap.parse_args()
    n_libs, n_syms, sdk = build_offline_index(a.output)
    sz_kb = os.path.getsize(a.output) / 1024.0
    print(f"Wrote {a.output} ({sz_kb:.1f} KB): {n_libs} libraries, {n_syms} symbols from {sdk}")


if __name__ == "__main__":
    main()

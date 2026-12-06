#!/usr/bin/env python3
"""List a macOS Mach-O's imported symbols that the iOS SDK doesn't export.

usage: gap.py <mach-o> [more mach-os...]
Prints, per macOS library, the imported symbols missing from every iOS SDK .tbd,
plus libraries that have no iOS counterpart at all. Weak imports are marked (weak).
Uses pure-Python Mach-O parsing and falls back to tools/ios_sdk_index.txt.xz when
Xcode / iOS SDK is not installed (e.g. Windows, Linux, or zero-Xcode macOS).
"""
import lzma
import os
import re
import subprocess
import sys
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import macho  # noqa: E402

DEFAULT_OFFLINE_INDEX = os.path.join(HERE, "ios_sdk_index.txt.xz")
SECTIONS = {
    "symbols": "",
    "weak-symbols": "",
    "thread-local-symbols": "",
    "objc-classes": "_OBJC_CLASS_$_",
    "objc-eh-types": "_OBJC_EHTYPE_$_",
    "objc-ivars": "_OBJC_IVAR_$_",
}

_SDK_CACHE = False


def get_sdk_path(required=False):
    """Lazily resolve the iPhoneOS SDK path via xcrun; return None if unavailable."""
    global _SDK_CACHE
    if _SDK_CACHE is False:
        try:
            r = subprocess.run(
                ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"],
                capture_output=True,
                text=True,
                timeout=10,
            )
            p = r.stdout.strip() if r.returncode == 0 else ""
            _SDK_CACHE = p if (p and os.path.isdir(p)) else None
        except (OSError, subprocess.SubprocessError):
            _SDK_CACHE = None
    if required and not _SDK_CACHE:
        raise RuntimeError("iPhoneOS SDK not found via xcrun (install Xcode or use offline SDK index)")
    return _SDK_CACHE


SDK = get_sdk_path()


def list_items(text, i):
    """Items of a YAML flow list starting at text[i] (just past '['); quotes may hold ']' or ','."""
    items, cur, quote = [], [], False
    while i < len(text):
        c = text[i]
        if c == "'":
            quote = not quote
        elif not quote and c in ",]":
            if "".join(cur).strip():
                items.append("".join(cur).strip())
            cur = []
            if c == "]":
                break
        else:
            cur.append(c)
        i += 1
    return items


class IOSIndex:
    """Exports of every iOS SDK library, per install name, following re-exports."""

    def __init__(self, index_path=None, prefer_offline=False):
        self.direct = defaultdict(set)      # install name -> symbols it defines
        self.reexports = defaultdict(list)  # install name -> re-exported install names
        self.owners = defaultdict(set)      # symbol -> install names defining it
        self.source = None

        sdk = None if prefer_offline or index_path else get_sdk_path()
        if index_path or prefer_offline or not sdk:
            idx_file = index_path or DEFAULT_OFFLINE_INDEX
            if not os.path.isfile(idx_file):
                raise FileNotFoundError(
                    f"Offline iOS SDK index not found at {idx_file} and no local Xcode iOS SDK is available"
                )
            self._load_offline(idx_file)
            self.source = idx_file
        else:
            for root in ("System/Library/Frameworks", "System/Library/SubFrameworks", "usr/lib"):
                for d, _, files in os.walk(os.path.join(sdk, root), followlinks=True):
                    for f in files:
                        if f.endswith(".tbd"):
                            for doc in re.split(r"^--- ", open(os.path.join(d, f), errors="ignore").read(), flags=re.M):
                                self._add(doc)
            self.source = sdk

        self.names = set(self.direct) | set(self.reexports)
        self._tree = {}

    def _load_offline(self, idx_file):
        cur_name = None
        cur_set = None
        owners = self.owners
        direct = self.direct
        reexports = self.reexports
        with lzma.open(idx_file, "rt", encoding="utf-8") as f:
            for line in f:
                line = line.rstrip("\n")
                if not line:
                    continue
                if line.startswith("L\t"):
                    parts = line.split("\t")
                    cur_name = parts[1]
                    cur_set = direct[cur_name]
                    if len(parts) > 2:
                        reexports[cur_name].extend(parts[2:])
                elif cur_name is not None:
                    cur_set.add(line)
                    owners[line].add(cur_name)

    def _add(self, doc):
        m = re.search(r"install-name:\s*'?([^'\n]+)'?", doc)
        if not m:
            return
        name = m.group(1).strip()
        self.direct[name]
        rx = re.search(r"reexported-libraries:(.*?)(?:^\S|\Z)", doc, re.S | re.M)
        if rx:
            for lm in re.finditer(r"libraries:\s*\[", rx.group(1)):
                self.reexports[name] += list_items(rx.group(1), lm.end())
        for m in re.finditer(r"\b([a-z-]+):\s*\[", doc):
            prefix = SECTIONS.get(m.group(1))
            if prefix is None:
                continue
            for item in list_items(doc, m.end()):
                for sym in [prefix + item] + (["_OBJC_METACLASS_$_" + item] if m.group(1) == "objc-classes" else []):
                    self.direct[name].add(sym)
                    self.owners[sym].add(name)

    def tree(self, name):
        """name plus everything it re-exports, transitively."""
        if name not in self._tree:
            self._tree[name] = {name}
            for r in self.reexports.get(name, []):
                self._tree[name] |= self.tree(r)
        return self._tree[name]

    def provides(self, name, sym):
        return any(sym in self.direct.get(n, ()) for n in self.tree(name))


def ios_exports(index_path=None, prefer_offline=False):
    """All symbols exported by any iOS SDK library, and the set of install names."""
    idx = IOSIndex(index_path=index_path, prefer_offline=prefer_offline)
    return set(idx.owners), idx.names


def imports(binary):
    """(library basename, symbol, weak) for every import in the arm64 slice (pure Python)."""
    return macho.get_imports(binary)


def main():
    idx = IOSIndex()
    syms, names = set(idx.owners), idx.names
    for binary in sys.argv[1:]:
        missing = defaultdict(list)
        for lib, sym, weak in imports(binary):
            if sym not in syms and not lib.startswith("<"):  # <weak-def-coalesce> = own C++ weak defs
                missing[lib].append(sym + (" (weak)" if weak else ""))
        deps = macho.get_dependents(binary)
        print(f"== {binary}")
        for dep in deps:
            if dep.startswith("/"):
                ios_path = re.sub(r"(\w+)\.framework/Versions/\w+/\1$", r"\1.framework/\1", dep)
                if ios_path not in names:
                    print(f"  no iOS library: {dep}")
        total = sum(len(v) for v in missing.values())
        print(f"  {total} imported symbols missing on iOS")
        for lib, items in sorted(missing.items(), key=lambda kv: -len(kv[1])):
            print(f"  [{lib}] {len(items)}")
            for s in sorted(items):
                print(f"      {s}")


if __name__ == "__main__":
    main()

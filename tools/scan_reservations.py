#!/usr/bin/env python3
"""Static ARM64 Mach-O scanner for large virtual-memory reservation helpers.

Finds functions calling mmap (via __TEXT,__stubs or direct local symbols) that:
1. Save a callee-saved register x19..x28 in their prologue,
2. Pass x<R> as mmap's length argument (x1 = x<R>),
3. Check mmap's return against MAP_FAILED (-1),
4. Compute end = base + x<R> (or store bounds) and restore x<R> before ret.

Outputs JSON site descriptors consumed by MacContainer / libSystem_Reservations.m.
"""
import argparse
import json
import os
import re
import struct
import subprocess
import sys


def _sbits(val, bits):
    sign = 1 << (bits - 1)
    return (val - (1 << bits)) if (val & sign) else val


def parse_macho_text(path):
    """Return (text_vmaddr, text_sec_addr, text_bytes) for an arm64 Mach-O (thin or fat)."""
    with open(path, "rb") as f:
        data = f.read()
    if len(data) < 32:
        raise ValueError(f"Truncated Mach-O: {path}")
    slice_off = 0
    if data[:4] == b"\xca\xfe\xba\xbe":  # fat binary (big-endian header)
        nfat = struct.unpack_from(">I", data, 4)[0]
        for i in range(nfat):
            cputype, _, off, sz, _ = struct.unpack_from(">IIIII", data, 8 + i * 20)
            if cputype == 0x0100000C:
                slice_off = off
                break
        else:
            raise ValueError(f"No arm64 slice in fat Mach-O: {path}")
    if data[slice_off:slice_off + 4] != b"\xcf\xfa\xed\xfe":
        raise ValueError(f"Expected 64-bit Mach-O arm64 slice: {path}")
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, _ = struct.unpack_from("<8I", data, slice_off)
    if cputype != 0x0100000C:
        raise ValueError(f"Expected arm64 Mach-O (cputype={hex(cputype)}): {path}")

    text_vmaddr = None
    text_sec_addr = None
    text_sec_off = None
    text_sec_size = 0

    off = slice_off + 32
    end = slice_off + 32 + sizeofcmds
    for _ in range(ncmds):
        if off + 8 > end:
            break
        cmd, cmdsize = struct.unpack_from("<II", data, off)
        if cmd == 0x19 and cmdsize >= 72:  # LC_SEGMENT_64
            segname = data[off + 8:off + 24].split(b"\0", 1)[0].decode("ascii", "ignore")
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<4Q", data, off + 24)
            nsects = struct.unpack_from("<I", data, off + 64)[0]
            if segname == "__TEXT":
                text_vmaddr = vmaddr
            sec_off = off + 72
            for _ in range(nsects):
                if sec_off + 80 > off + cmdsize:
                    break
                sectname = data[sec_off:sec_off + 16].split(b"\0", 1)[0].decode("ascii", "ignore")
                ssegname = data[sec_off + 16:sec_off + 32].split(b"\0", 1)[0].decode("ascii", "ignore")
                saddr, ssize, soff = struct.unpack_from("<QQI", data, sec_off + 32)
                if ssegname == "__TEXT" and sectname == "__text":
                    text_sec_addr = saddr
                    text_sec_off = slice_off + soff
                    text_sec_size = ssize
                sec_off += 80
        off += cmdsize

    if text_vmaddr is None or text_sec_addr is None:
        raise ValueError(f"Missing __TEXT,__text in {path}")
    return text_vmaddr, text_sec_addr, data[text_sec_off:text_sec_off + text_sec_size]


def find_mmap_targets(path, mmap_syms=None):
    """Discover VM addresses of mmap stubs/functions in a thin arm64 Mach-O."""
    wanted = set(mmap_syms or {"_mmap"})
    targets = set()

    # 1. Indirect stubs (__TEXT,__stubs / __TEXT,__auth_stubs)
    r = subprocess.run(["xcrun", "otool", "-Iv", "-arch", "arm64", path],
                       capture_output=True, text=True)
    in_text_stubs = False
    for line in r.stdout.splitlines():
        if line.startswith("Indirect symbols for "):
            in_text_stubs = "(__TEXT," in line and "stub" in line
            continue
        if in_text_stubs:
            m = re.match(r"^\s*0x([0-9a-fA-F]+)\s+\d+\s+(\S+)\s*$", line)
            if m and m.group(2) in wanted:
                targets.add(int(m.group(1), 16))

    # 2. Direct symbol table entries (useful for unit tests & internal wrappers)
    r2 = subprocess.run(["xcrun", "nm", "-arch", "arm64", "-n", path], capture_output=True, text=True)
    for line in r2.stdout.splitlines():
        m = re.match(r"^([0-9a-fA-F]+)\s+[tT]\s+(\S+)\s*$", line)
        if m and m.group(2) in wanted:
            targets.add(int(m.group(1), 16))

    return targets


def _is_ret(w):
    return w == 0xD65F03C0 or (w & 0xFFFFFC1F) == 0xD65F0000


def _mov_x1_src(w):
    # mov x1, x<R> (orr x1, xzr, x<R>)
    if (w & 0xFFE0FFFF) == 0xAA0003E1:
        return (w >> 16) & 0x1F
    # add x1, x<R>, #0
    if (w & 0xFFFFFC1F) == 0x91000001:
        return (w >> 5) & 0x1F
    # orr x1, x<R>, xzr
    if (w & 0xFFFFFC1F) == 0xAA1F0001:
        return (w >> 5) & 0x1F
    return -1


def _writes_reg(w, reg):
    # Exclude instructions that never write a GPR (branches/stores)
    if (w & 0x9C000000) == 0x14000000:  # b / bl
        return False
    if (w & 0xFF000010) == 0x54000000:  # b.cond
        return False
    if (w & 0x7E000000) == 0x34000000:  # cbz / cbnz
        return False
    if (w & 0x3B000000) == 0x39000000 and ((w >> 22) & 1) == 0:  # str/strb/strh
        return False
    if (w & 0x3E400000) == 0x28000000:  # stp
        return False
    # Most GPR-writing encodings place Rd at bits 4:0
    if (w & 0x1F) == reg:
        return True
    return False


def _saves_callee_reg(w, reg):
    rn = (w >> 5) & 0x1F
    if rn != 31 and rn != 29:
        return False
    op = w & 0xFFC00000
    # 64-bit STP signed offset / pre-index / post-index
    if op in (0xA9000000, 0xA9800000, 0xA8800000):
        rt1 = w & 0x1F
        rt2 = (w >> 10) & 0x1F
        return rt1 == reg or rt2 == reg
    # 64-bit STR unsigned offset / pre-index / post-index
    if op == 0xF9000000 or (w & 0xFFE00400) == 0xF8000400:
        return (w & 0x1F) == reg
    return False


def _restores_callee_reg(w, reg):
    rn = (w >> 5) & 0x1F
    if rn != 31 and rn != 29:
        return False
    op = w & 0xFFC00000
    # 64-bit LDP signed offset / pre-index / post-index
    if op in (0xA9400000, 0xA9C00000, 0xA8C00000):
        rt1 = w & 0x1F
        rt2 = (w >> 10) & 0x1F
        return rt1 == reg or rt2 == reg
    # 64-bit LDR unsigned offset / pre-index / post-index
    if op == 0xF9400000 or (w & 0xFFE00400) == 0xF8400400:
        return (w & 0x1F) == reg
    return False


def _add_x0_reg_dest(w, reg):
    # 64-bit unshifted ADD Xd, Xn, Xm
    if (w & 0xFFE0FC00) != 0x8B000000:
        return -1
    rd = w & 0x1F
    rn = (w >> 5) & 0x1F
    rm = (w >> 16) & 0x1F
    if (rn == 0 and rm == reg) or (rn == reg and rm == 0):
        return rd
    return -1


def _stores_reg_pair_or_single(w, r_a, r_b):
    rn = (w >> 5) & 0x1F
    if rn == 31:  # ignore stack spills
        return False
    op = w & 0xFFC00000
    if op in (0xA9000000, 0xA9800000, 0xA8800000):
        rt1 = w & 0x1F
        rt2 = (w >> 10) & 0x1F
        return (rt1 == r_a and rt2 == r_b) or (rt1 == r_b and rt2 == r_a)
    if op == 0xF9000000 or (w & 0xFFE00400) == 0xF8000400:
        rt = w & 0x1F
        return rt == r_b
    return False


def match_reserve_helper(insns, bl_idx, min_size_gib=8, divisor=4, image_name=None,
                         text_vmaddr=0, text_sec_addr=0):
    """Analyze backward/forward windows around a BL mmap at bl_idx. Returns dict or None."""
    n = len(insns)
    if bl_idx <= 0 or bl_idx + 2 >= n:
        return None

    # Backward window: locate mov x1, x<R> (19..28) and prologue save of x<R>.
    reg = -1
    prologue_ok = False
    x1_clobbered = False
    for k in range(bl_idx - 1, max(-1, bl_idx - 64), -1):
        w = insns[k]
        if w == 0 or _is_ret(w):
            break
        if reg < 0:
            if (w & 0xFC000000) == 0x94000000:  # previous call clobbered x1
                break
            src = _mov_x1_src(w)
            if 19 <= src <= 28 and not x1_clobbered:
                reg = src
                continue
            if _writes_reg(w, 1):
                x1_clobbered = True
                break
        else:
            if _saves_callee_reg(w, reg):
                prologue_ok = True
                break

    if reg < 19 or not prologue_ok:
        return None

    # Forward window from bl_idx + 1 (the return PC).
    has_map_failed_check = False
    end_reg = -1
    kind = None
    stored_out = False
    epilogue_ok = False
    ret_ok = False

    cur = bl_idx + 1
    steps = 0
    limit = min(n, bl_idx + 32)
    while cur < limit and steps < 28:
        w = insns[cur]
        steps += 1
        if w == 0:
            break
        # Check for MAP_FAILED (-1) compare
        if w == 0xB100041F or (w & 0xFFFFFFE0) == 0xB1000400:  # cmn x0, #1 / adds xd, x0, #1
            has_map_failed_check = True
            cur += 1
            continue
        # Conditional branch after compare
        if (w & 0xFF000010) == 0x54000000:
            cond = w & 0xF
            rel = _sbits((w >> 5) & 0x7FFFF, 19)
            if cond == 1 and rel > 0 and cur + rel < limit:  # b.ne success_label
                has_map_failed_check = True
                cur = cur + rel
                continue
            if cond == 0:  # b.eq fail_label (fallthrough is success)
                has_map_failed_check = True
            cur += 1
            continue

        # Compute end = base + x<R>
        dest = _add_x0_reg_dest(w, reg)
        if dest >= 0:
            end_reg = dest
            if dest == 1:
                kind = "span_x1_add"
            cur += 1
            continue

        # Or store to out pointer
        if end_reg >= 0 and _stores_reg_pair_or_single(w, 0, end_reg):
            stored_out = True
            if not kind:
                kind = "out_ptr_store"
            cur += 1
            continue

        if _restores_callee_reg(w, reg):
            epilogue_ok = True
            cur += 1
            continue

        if _is_ret(w):
            ret_ok = True
            break

        cur += 1

    if not (has_map_failed_check and epilogue_ok and ret_ok):
        return None
    if kind is None and end_reg >= 0 and stored_out:
        kind = "out_ptr_store"
    if kind is None:
        return None

    ret_vmoff = (text_sec_addr + (bl_idx + 1) * 4) - text_vmaddr
    res = {
        "return_offset": ret_vmoff,
        "len_reg": reg,
        "kind": kind,
        "min_size_gib": min_size_gib,
        "divisor": divisor,
    }
    if image_name:
        res["image"] = image_name
    return res


def scan_binary(path, mmap_syms=None, min_size_gib=8, divisor=4):
    """Scan a thin arm64 Mach-O binary and return matching reservation site dicts."""
    targets = find_mmap_targets(path, mmap_syms=mmap_syms)
    if not targets:
        return []
    text_vmaddr, text_sec_addr, text_bytes = parse_macho_text(path)
    n = len(text_bytes) // 4
    insns = struct.unpack_from(f"<{n}I", text_bytes, 0)
    image_name = os.path.basename(path)

    sites = []
    for i, w in enumerate(insns):
        if (w & 0xFC000000) != 0x94000000:  # BL imm26
            continue
        imm = _sbits(w & 0x03FFFFFF, 26)
        pc = text_sec_addr + i * 4
        if (pc + imm * 4) not in targets:
            continue
        site = match_reserve_helper(
            insns, i, min_size_gib=min_size_gib, divisor=divisor,
            image_name=image_name, text_vmaddr=text_vmaddr, text_sec_addr=text_sec_addr,
        )
        if site:
            sites.append(site)
    return sites


def main():
    ap = argparse.ArgumentParser(description="Scan thin arm64 Mach-O for bounded VM reservation helpers")
    ap.add_argument("binary", help="Path to thin arm64 Mach-O")
    ap.add_argument("--mmap-sym", action="append", default=[], help="Mmap symbol name (default: _mmap)")
    ap.add_argument("--min-size-gib", type=int, default=8)
    ap.add_argument("--divisor", type=int, default=4)
    ap.add_argument("--json", action="store_true", help="Output pure JSON array")
    a = ap.parse_args()

    syms = set(a.mmap_sym) if a.mmap_sym else {"_mmap"}
    sites = scan_binary(a.binary, mmap_syms=syms, min_size_gib=a.min_size_gib, divisor=a.divisor)
    if a.json:
        print(json.dumps(sites, indent=2))
    else:
        print(f"{os.path.basename(a.binary)}: {len(sites)} reservation site(s)")
        for s in sites:
            print(" ", json.dumps(s))


if __name__ == "__main__":
    sys.exit(main())

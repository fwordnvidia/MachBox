"""[FROZEN IN v0.4.0] Pure-Python Mach-O parser, rewriter, thin/retag/inspect helpers, and metallib repair.

NOTE: Starting in MachBox v0.4.0, `crates/machbox-core` (`crates/machbox-core/src/macho.rs`)
is the single production source of truth for both desktop and iOS. This Python module is frozen
for historical regression tests and offline tooling only; new features and rules must go into
`crates/machbox-core`.
"""
import os
import struct
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
FAT_MAGIC_64 = 0xCAFEBABF
FAT_CIGAM_64 = 0xBFBAFECA

CPU_TYPE_X86_64 = 0x01000007
CPU_TYPE_ARM64 = 0x0100000C
CPU_TYPE_ARM64_32 = 0x0200000C
CPU_TYPE_ARM = 12
CPU_TYPE_I386 = 7

PLATFORM_IOS = 2
PLATFORM_IOSSIMULATOR = 7

LC_SYMTAB = 0x2
LC_DYSYMTAB = 0xB
LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_SEGMENT_64 = 0x19
LC_RPATH = 0x8000001C
LC_CODE_SIGNATURE = 0x1D
LC_REEXPORT_DYLIB = 0x8000001F
LC_LAZY_LOAD_DYLIB = 0x20
LC_DYLD_INFO = 0x22
LC_DYLD_INFO_ONLY = 0x80000022
LC_LOAD_UPWARD_DYLIB = 0x80000023
LC_VERSION_MIN_MACOSX = 0x24
LC_MAIN = 0x80000028
LC_DATA_IN_CODE = 0x29
LC_SOURCE_VERSION = 0x2A
LC_BUILD_VERSION = 0x32
LC_DYLD_EXPORTS_TRIE = 0x80000033
LC_DYLD_CHAINED_FIXUPS = 0x80000034

DYLIB_DEP_CMDS = (
    LC_LOAD_DYLIB,
    LC_LOAD_WEAK_DYLIB,
    LC_REEXPORT_DYLIB,
    LC_LAZY_LOAD_DYLIB,
    LC_LOAD_UPWARD_DYLIB,
)


def _cpu_name(cputype, cpusubtype):
    base = {
        CPU_TYPE_ARM64: "arm64e" if (cpusubtype & 0xFF) == 2 else "arm64",
        CPU_TYPE_X86_64: "x86_64",
        CPU_TYPE_ARM64_32: "arm64_32",
        CPU_TYPE_ARM: "arm",
        CPU_TYPE_I386: "i386",
    }.get(cputype)
    return base or f"0x{cputype:x}"


def _read_fat_entries(data):
    """Return [(cputype, cpusubtype, offset, size), ...] from a FAT header."""
    if len(data) < 8:
        return []
    magic = struct.unpack_from(">I", data, 0)[0]
    if magic == 0xCAFEBABE:
        nfat = struct.unpack_from(">I", data, 4)[0]
        if nfat > 32 or 8 + nfat * 20 > len(data):
            return []
        return [
            (ct, cs, off, sz)
            for ct, cs, off, sz, _ in (
                struct.unpack_from(">IIIII", data, 8 + i * 20) for i in range(nfat)
            )
        ]
    if magic == 0xCAFEBABF:
        nfat = struct.unpack_from(">I", data, 4)[0]
        if nfat > 32 or 8 + nfat * 32 > len(data):
            return []
        return [
            (ct, cs, off, sz)
            for ct, cs, off, sz, _, _ in (
                struct.unpack_from(">IIQQII", data, 8 + i * 32) for i in range(nfat)
            )
        ]
    return []


def _slice_bounds(data, arch="arm64"):
    """Return (slice_offset, slice_size) for thin or fat Mach-O selecting arm64 when present."""
    if len(data) < 32:
        raise ValueError("truncated Mach-O binary")
    magic_le = struct.unpack_from("<I", data, 0)[0]
    if magic_le == MH_MAGIC_64:
        return 0, len(data)
    magic_be = struct.unpack_from(">I", data, 0)[0]
    if magic_be in (0xCAFEBABE, 0xCAFEBABF):
        entries = _read_fat_entries(data)
        target_ct = CPU_TYPE_ARM64 if arch.startswith("arm64") else CPU_TYPE_X86_64
        cands = [e for e in entries if e[0] == target_ct]
        if not cands:
            raise ValueError(f"no {arch} slice in fat binary")
        # Prefer standard arm64 over arm64e unless requested.
        chosen = next((e for e in cands if (e[1] & 0xFF) != 2), cands[0])
        _, _, off, sz = chosen
        if off + sz > len(data) or sz < 32:
            raise ValueError("truncated fat slice")
        return off, sz
    raise ValueError("not a supported Mach-O binary")


def _parse_load_commands(data, base=0, length=None):
    """Return (header_tuple, min_data_off, commands_list).

    commands_list contains dicts with: cmd, size, offset (file offset), bytes.
    """
    if length is None:
        length = len(data) - base
    if length < 32 or struct.unpack_from("<I", data, base)[0] != MH_MAGIC_64:
        raise ValueError("expected a thin little-endian Mach-O 64 binary")
    hdr = struct.unpack_from("<8I", data, base)
    ncmds, sizeofcmds = hdr[4], hdr[5]
    cmd_end = base + 32 + sizeofcmds
    if cmd_end > base + length:
        raise ValueError("truncated Mach-O load commands")

    cmds = []
    min_data_off = length
    pos = base + 32
    for _ in range(ncmds):
        if pos + 8 > cmd_end:
            raise ValueError("truncated Mach-O load command")
        cmd, size = struct.unpack_from("<II", data, pos)
        if size < 8 or pos + size > cmd_end:
            raise ValueError("invalid Mach-O load command size")
        raw = bytes(data[pos:pos + size])
        cmds.append({"cmd": cmd, "size": size, "offset": pos, "bytes": raw})
        if cmd == LC_SEGMENT_64 and size >= 72:
            segname = raw[8:24].split(b"\0", 1)[0]
            fileoff, filesize = struct.unpack_from("<QQ", raw, 40)
            nsects = struct.unpack_from("<I", raw, 64)[0]
            if segname != b"__PAGEZERO":
                if fileoff > 0 and filesize > 0:
                    min_data_off = min(min_data_off, fileoff)
                sec_off = 72
                for _ in range(nsects):
                    if sec_off + 80 > size:
                        break
                    soff = struct.unpack_from("<I", raw, sec_off + 48)[0]
                    if soff > 0:
                        min_data_off = min(min_data_off, soff)
                    sec_off += 80
        pos += size
    return hdr, min_data_off, cmds


def _cstr(buf, off=0):
    if off < 0 or off >= len(buf):
        return ""
    end = buf.find(b"\0", off)
    if end < 0:
        end = len(buf)
    return buf[off:end].decode("utf-8", "replace")


def _uleb128(data, pos, end):
    val = 0
    shift = 0
    while pos < end:
        b = data[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return val, pos
        shift += 7
    raise ValueError("truncated uleb128")


def _sleb128(data, pos, end):
    val = 0
    shift = 0
    b = 0
    while pos < end:
        b = data[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        shift += 7
        if (b & 0x80) == 0:
            break
    if b & 0x40:
        val -= 1 << shift
    return val, pos


def _lib_short_name(dep_path):
    return os.path.basename(dep_path).split(".")[0]


def _special_or_dep_name(ordinal, dep_names):
    if ordinal == 0:
        return "<self>"
    if ordinal == -1:
        return "<main-executable>"
    if ordinal == -2:
        return "<flat-namespace>"
    if ordinal == -3:
        return "<weak-def-coalesce>"
    if 1 <= ordinal <= len(dep_names):
        return dep_names[ordinal - 1]
    return f"<ordinal:{ordinal}>"


def macho_archs(path):
    """Return list of CPU architecture names in a thin or fat Mach-O file."""
    path = os.fspath(path)
    try:
        with open(path, "rb") as f:
            hdr = f.read(640)
    except OSError:
        return []
    if len(hdr) < 16:
        return []
    magic_le = struct.unpack_from("<I", hdr, 0)[0]
    if magic_le in (MH_MAGIC_64, 0xFEEDFACE):
        cputype, cpusubtype = struct.unpack_from("<II", hdr, 4)
        return [_cpu_name(cputype, cpusubtype)]
    magic_be = struct.unpack_from(">I", hdr, 0)[0]
    if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
        entries = _read_fat_entries(hdr)
        archs = []
        for ct, cs, _, _ in entries:
            name = _cpu_name(ct, cs)
            if name not in archs:
                archs.append(name)
        return archs
    return []


def is_macho_binary(path):
    """Return True if path is a regular Mach-O executable, dylib, or bundle (thin or fat)."""
    path = os.fspath(path)
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    if ".dSYM/" in path or os.path.basename(path).startswith("._"):
        return False
    try:
        with open(path, "rb") as f:
            hdr = f.read(640)
            if len(hdr) < 16:
                return False
            magic_le = struct.unpack_from("<I", hdr, 0)[0]
            if magic_le == MH_MAGIC_64:
                filetype = struct.unpack_from("<I", hdr, 12)[0]
                return filetype in (2, 6, 8)
            magic_be = struct.unpack_from(">I", hdr, 0)[0]
            if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
                for _, _, off, sz in _read_fat_entries(hdr):
                    if sz < 16:
                        continue
                    f.seek(off)
                    sh = f.read(16)
                    if len(sh) < 16:
                        continue
                    sm = struct.unpack_from("<I", sh, 0)[0]
                    if sm in (MH_MAGIC_64, 0xFEEDFACE):
                        ft = struct.unpack_from("<I", sh, 12)[0]
                        if ft in (2, 6, 8):
                            return True
        return False
    except OSError:
        return False


def thin_to_arm64(path):
    """Extract the arm64 slice in-place from a FAT Mach-O. Returns True if modified."""
    p = Path(path)
    data = p.read_bytes()
    if len(data) < 32:
        raise ValueError(f"truncated Mach-O: {path}")
    magic_le = struct.unpack_from("<I", data, 0)[0]
    if magic_le == MH_MAGIC_64:
        cputype = struct.unpack_from("<I", data, 4)[0]
        if cputype != CPU_TYPE_ARM64:
            raise ValueError(f"expected arm64 Mach-O, got cputype={hex(cputype)}: {path}")
        return False
    off, sz = _slice_bounds(data, arch="arm64")
    p.write_bytes(data[off:off + sz])
    return True


def _pack_version(ver):
    if isinstance(ver, int):
        return ver
    if isinstance(ver, str):
        parts = [int(x) for x in ver.split(".")]
    else:
        parts = list(ver)
    while len(parts) < 3:
        parts.append(0)
    return ((parts[0] & 0xFFFF) << 16) | ((parts[1] & 0xFF) << 8) | (parts[2] & 0xFF)


def set_build_version_ios(path, minos=(17, 0, 0), sdk=(18, 0, 0), platform=PLATFORM_IOS):
    """Set Mach-O LC_BUILD_VERSION to iOS or iOSSimulator in place (or upgrade LC_VERSION_MIN_MACOSX)."""
    p = Path(path)
    data = bytearray(p.read_bytes())
    hdr, min_data_off, cmds = _parse_load_commands(data)
    minos_v = _pack_version(minos)
    sdk_v = _pack_version(sdk)

    new_cmds = []
    replaced = False
    for c in cmds:
        cb = bytearray(c["bytes"])
        if c["cmd"] == LC_BUILD_VERSION and c["size"] >= 24:
            struct.pack_into("<III", cb, 8, platform, minos_v, sdk_v)
            replaced = True
            new_cmds.append(bytes(cb))
        elif c["cmd"] == LC_VERSION_MIN_MACOSX and not replaced:
            new_cmds.append(struct.pack("<6I", LC_BUILD_VERSION, 24, platform, minos_v, sdk_v, 0))
            replaced = True
        else:
            new_cmds.append(bytes(cb))

    if not replaced:
        new_cmds.append(struct.pack("<6I", LC_BUILD_VERSION, 24, platform, minos_v, sdk_v, 0))

    blob = b"".join(new_cmds)
    new_end = 32 + len(blob)
    if new_end > min_data_off:
        raise ValueError(f"insufficient header padding for LC_BUILD_VERSION in {p.name}: need {new_end}, data at {min_data_off}")

    old_end = 32 + hdr[5]
    struct.pack_into("<II", data, 16, len(new_cmds), len(blob))
    clear_end = max(old_end, new_end)
    data[32:clear_end] = blob.ljust(clear_end - 32, b"\0")
    p.write_bytes(data)
    return True


def get_dependents(path):
    """Return dependent dylib install-name paths from a thin or fat arm64 Mach-O."""
    data = Path(path).read_bytes()
    base, sz = _slice_bounds(data, arch="arm64")
    _, _, cmds = _parse_load_commands(data, base=base, length=sz)
    deps = []
    for c in cmds:
        if c["cmd"] in DYLIB_DEP_CMDS and c["size"] >= 24:
            name_off = struct.unpack_from("<I", c["bytes"], 8)[0]
            s = _cstr(c["bytes"], name_off)
            if s:
                deps.append(s)
    return deps


def get_rpaths(path):
    """Return LC_RPATH strings from a thin or fat arm64 Mach-O."""
    data = Path(path).read_bytes()
    base, sz = _slice_bounds(data, arch="arm64")
    _, _, cmds = _parse_load_commands(data, base=base, length=sz)
    rpaths = []
    for c in cmds:
        if c["cmd"] == LC_RPATH and c["size"] >= 12:
            poff = struct.unpack_from("<I", c["bytes"], 8)[0]
            s = _cstr(c["bytes"], poff)
            if s:
                rpaths.append(s)
    return rpaths


def get_install_name(path):
    """Return LC_ID_DYLIB string (or None) from a thin or fat arm64 Mach-O."""
    data = Path(path).read_bytes()
    base, sz = _slice_bounds(data, arch="arm64")
    _, _, cmds = _parse_load_commands(data, base=base, length=sz)
    for c in cmds:
        if c["cmd"] == LC_ID_DYLIB and c["size"] >= 24:
            name_off = struct.unpack_from("<I", c["bytes"], 8)[0]
            return _cstr(c["bytes"], name_off)
    return None


def _pack_dylib_cmd(cmd, path_str, timestamp=2, cur_ver=0x10000, compat_ver=0x10000):
    raw = path_str.encode("utf-8") + b"\0"
    size = (24 + len(raw) + 7) // 8 * 8
    return struct.pack("<6I", cmd, size, 24, timestamp, cur_ver, compat_ver) + raw.ljust(size - 24, b"\0")


def _pack_rpath_cmd(path_str):
    raw = path_str.encode("utf-8") + b"\0"
    size = (12 + len(raw) + 7) // 8 * 8
    return struct.pack("<3I", LC_RPATH, size, 12) + raw.ljust(size - 12, b"\0")


def rewrite_load_commands(path, change_deps=None, change_rpaths=None, add_rpaths=None, new_id=None, strip_codesign=True):
    """Rewrite dylib dependents, rpaths, install name, and optionally strip LC_CODE_SIGNATURE."""
    change_deps = change_deps or {}
    change_rpaths = change_rpaths or {}
    add_rpaths = list(add_rpaths or [])

    p = Path(path)
    data = bytearray(p.read_bytes())
    hdr, min_data_off, cmds = _parse_load_commands(data)

    new_cmds = []
    seen_rpaths = set()
    sig_dataoff = None
    linkedit_idx = None
    linkedit_fileoff = 0
    changed = False

    for c in cmds:
        cmd = c["cmd"]
        cb = c["bytes"]
        if strip_codesign and cmd == LC_CODE_SIGNATURE and len(cb) >= 16:
            sig_dataoff = struct.unpack_from("<I", cb, 8)[0]
            changed = True
            continue
        if cmd in DYLIB_DEP_CMDS and len(cb) >= 24:
            name_off, ts, cv, cmpv = struct.unpack_from("<4I", cb, 8)
            old_dep = _cstr(cb, name_off)
            if old_dep in change_deps and change_deps[old_dep] != old_dep:
                new_cmds.append(_pack_dylib_cmd(cmd, change_deps[old_dep], ts, cv, cmpv))
                changed = True
            else:
                new_cmds.append(cb)
        elif cmd == LC_ID_DYLIB and len(cb) >= 24:
            name_off, ts, cv, cmpv = struct.unpack_from("<4I", cb, 8)
            old_id = _cstr(cb, name_off)
            if new_id and new_id != old_id:
                new_cmds.append(_pack_dylib_cmd(LC_ID_DYLIB, new_id, ts, cv, cmpv))
                changed = True
            else:
                new_cmds.append(cb)
        elif cmd == LC_RPATH and len(cb) >= 12:
            poff = struct.unpack_from("<I", cb, 8)[0]
            old_rp = _cstr(cb, poff)
            target_rp = change_rpaths.get(old_rp, old_rp)
            if target_rp != old_rp:
                changed = True
            if target_rp not in seen_rpaths:
                seen_rpaths.add(target_rp)
                new_cmds.append(_pack_rpath_cmd(target_rp) if target_rp != old_rp else cb)
            else:
                changed = True
        else:
            if cmd == LC_SEGMENT_64 and len(cb) >= 72 and cb[8:24].rstrip(b"\0") == b"__LINKEDIT":
                linkedit_idx = len(new_cmds)
                linkedit_fileoff = struct.unpack_from("<Q", cb, 40)[0]
            new_cmds.append(cb)

    for rp in add_rpaths:
        if rp not in seen_rpaths:
            seen_rpaths.add(rp)
            new_cmds.append(_pack_rpath_cmd(rp))
            changed = True

    if new_id and not any(struct.unpack_from("<I", x, 0)[0] == LC_ID_DYLIB for x in new_cmds) and hdr[3] == 6:
        new_cmds.append(_pack_dylib_cmd(LC_ID_DYLIB, new_id))
        changed = True

    if not changed:
        return False

    if sig_dataoff is not None and linkedit_idx is not None and linkedit_fileoff <= sig_dataoff <= len(data):
        del data[sig_dataoff:]
        new_le_filesz = sig_dataoff - linkedit_fileoff
        new_le_vmsz = max(0x4000, ((new_le_filesz + 0x3FFF) // 0x4000) * 0x4000)
        le_cmd = bytearray(new_cmds[linkedit_idx])
        struct.pack_into("<QQQ", le_cmd, 32, new_le_vmsz, linkedit_fileoff, new_le_filesz)
        new_cmds[linkedit_idx] = bytes(le_cmd)

    blob = b"".join(new_cmds)
    reserve = 16 if strip_codesign else 0
    if 32 + len(blob) + reserve > min_data_off:
        for drop_cmd in (LC_SOURCE_VERSION, LC_DATA_IN_CODE):
            if 32 + len(blob) + reserve <= min_data_off:
                break
            filtered = [x for x in new_cmds if struct.unpack_from("<I", x, 0)[0] != drop_cmd]
            if len(filtered) != len(new_cmds):
                new_cmds = filtered
                blob = b"".join(new_cmds)
    new_end = 32 + len(blob)
    if new_end > min_data_off:
        raise ValueError(f"insufficient header padding in {p.name}: need {new_end}, data at {min_data_off}")

    old_end = 32 + hdr[5]
    struct.pack_into("<II", data, 16, len(new_cmds), len(blob))
    clear_end = max(old_end, new_end)
    data[32:clear_end] = blob.ljust(clear_end - 32, b"\0")
    p.write_bytes(data)
    return True


def _parse_bind_opcodes(data, start, size, dep_names, is_lazy=False, force_weak=False):
    """Walk dyld_info bind/weak_bind/lazy_bind opcodes and return list of (lib, sym, weak)."""
    if not size:
        return []
    pos = start
    end = min(len(data), start + size)
    lib_ordinal = 0
    sym = ""
    sym_flags = 0
    threaded_ordinals = []
    use_threaded = False
    out = []

    while pos < end:
        op = data[pos]
        pos += 1
        kind = op & 0xF0
        imm = op & 0x0F
        if kind == 0x00:  # BIND_OPCODE_DONE
            if not is_lazy:
                break
        elif kind == 0x10:  # SET_DYLIB_ORDINAL_IMM
            lib_ordinal = imm
        elif kind == 0x20:  # SET_DYLIB_ORDINAL_ULEB
            lib_ordinal, pos = _uleb128(data, pos, end)
        elif kind == 0x30:  # SET_DYLIB_SPECIAL_IMM
            lib_ordinal = (imm - 16) if imm else 0
        elif kind == 0x40:  # SET_SYMBOL_TRAILING_FLAGS_IMM
            sym_flags = imm
            z = data.find(b"\0", pos, end)
            if z < 0:
                z = end
            sym = data[pos:z].decode("utf-8", "replace")
            pos = min(z + 1, end)
        elif kind == 0x50:  # SET_TYPE_IMM
            pass
        elif kind == 0x60:  # SET_ADDEND_SLEB
            _, pos = _sleb128(data, pos, end)
        elif kind == 0x70:  # SET_SEGMENT_AND_OFFSET_ULEB
            _, pos = _uleb128(data, pos, end)
        elif kind == 0x80:  # ADD_ADDR_ULEB
            _, pos = _uleb128(data, pos, end)
        elif kind == 0x90:  # DO_BIND
            weak = force_weak or bool(sym_flags & 0x1)
            lib = "<weak-def-coalesce>" if force_weak else _special_or_dep_name(lib_ordinal, dep_names)
            rec = (lib, sym, weak)
            if use_threaded:
                threaded_ordinals.append(rec)
            else:
                out.append(rec)
        elif kind == 0xA0:  # DO_BIND_ADD_ADDR_ULEB
            weak = force_weak or bool(sym_flags & 0x1)
            lib = "<weak-def-coalesce>" if force_weak else _special_or_dep_name(lib_ordinal, dep_names)
            out.append((lib, sym, weak))
            _, pos = _uleb128(data, pos, end)
        elif kind == 0xB0:  # DO_BIND_ADD_ADDR_IMM_SCALED
            weak = force_weak or bool(sym_flags & 0x1)
            lib = "<weak-def-coalesce>" if force_weak else _special_or_dep_name(lib_ordinal, dep_names)
            out.append((lib, sym, weak))
        elif kind == 0xC0:  # DO_BIND_ULEB_TIMES_SKIPPING_ULEB
            weak = force_weak or bool(sym_flags & 0x1)
            lib = "<weak-def-coalesce>" if force_weak else _special_or_dep_name(lib_ordinal, dep_names)
            out.append((lib, sym, weak))
            _, pos = _uleb128(data, pos, end)
            _, pos = _uleb128(data, pos, end)
        elif kind == 0xD0:  # BIND_OPCODE_THREADED
            if imm == 0:
                _, pos = _uleb128(data, pos, end)
                use_threaded = True
            elif imm == 1:
                out.extend(threaded_ordinals)
    if threaded_ordinals and len(out) == 0:
        out.extend(threaded_ordinals)
    return out


def _s8(v):
    v &= 0xFF
    return v - 256 if v >= 128 else v


def _s16(v):
    v &= 0xFFFF
    return v - 65536 if v >= 32768 else v


def get_imports(path):
    """Return deduplicated [(lib_short_name, symbol, is_weak), ...] for arm64 Mach-O slice."""
    data = Path(path).read_bytes()
    base, sz = _slice_bounds(data, arch="arm64")
    _, _, cmds = _parse_load_commands(data, base=base, length=sz)

    dep_names = []
    chained_fixups = None
    dyld_info = None
    symtab_cmd = None
    for c in cmds:
        cmd, cb = c["cmd"], c["bytes"]
        if cmd in DYLIB_DEP_CMDS and len(cb) >= 24:
            dep_names.append(_lib_short_name(_cstr(cb, struct.unpack_from("<I", cb, 8)[0])))
        elif cmd == LC_DYLD_CHAINED_FIXUPS and len(cb) >= 16:
            chained_fixups = struct.unpack_from("<II", cb, 8)
        elif cmd in (LC_DYLD_INFO, LC_DYLD_INFO_ONLY) and len(cb) >= 48:
            dyld_info = struct.unpack_from("<10I", cb, 8)
        elif cmd == LC_SYMTAB and len(cb) >= 24:
            symtab_cmd = struct.unpack_from("<4I", cb, 8)

    results = []
    seen = set()

    def add(lib, sym, weak):
        if not sym:
            return
        key = (lib, sym)
        if key not in seen:
            seen.add(key)
            results.append((lib, sym, weak))

    if chained_fixups and chained_fixups[1] >= 28:
        cf_off, cf_sz = chained_fixups
        abs_off = base + cf_off
        if abs_off + 28 <= len(data):
            _, _, imports_off, syms_off, imports_count, imports_fmt, syms_fmt = struct.unpack_from(
                "<7I", data, abs_off
            )
            if syms_fmt == 0:
                sym_pool_base = abs_off + syms_off
                imp_base = abs_off + imports_off
                for i in range(imports_count):
                    if imports_fmt == 1:
                        w = struct.unpack_from("<I", data, imp_base + i * 4)[0]
                        lib_ord = _s8(w & 0xFF)
                        weak = bool((w >> 8) & 1)
                        noff = (w >> 9) & 0x7FFFFF
                    elif imports_fmt == 2:
                        w, _ = struct.unpack_from("<Ii", data, imp_base + i * 8)
                        lib_ord = _s8(w & 0xFF)
                        weak = bool((w >> 8) & 1)
                        noff = (w >> 9) & 0x7FFFFF
                    elif imports_fmt == 3:
                        w, _ = struct.unpack_from("<Qq", data, imp_base + i * 16)
                        lib_ord = _s16(w & 0xFFFF)
                        weak = bool((w >> 16) & 1)
                        noff = (w >> 32) & 0xFFFFFFFF
                    else:
                        break
                    s = _cstr(data, sym_pool_base + noff)
                    add(_special_or_dep_name(lib_ord, dep_names), s, weak)

    if dyld_info is not None:
        _, _, bind_off, bind_sz, weak_off, weak_sz, lazy_off, lazy_sz, _, _ = dyld_info
        for lib, sym, weak in _parse_bind_opcodes(data, base + bind_off, bind_sz, dep_names, False, False):
            add(lib, sym, weak)
        for lib, sym, weak in _parse_bind_opcodes(data, base + lazy_off, lazy_sz, dep_names, True, False):
            add(lib, sym, weak)
        for lib, sym, weak in _parse_bind_opcodes(data, base + weak_off, weak_sz, dep_names, False, True):
            add(lib, sym, weak)

    # Also consult LC_SYMTAB N_UNDF | N_EXT when chained fixups aren't present,
    # catching two-level references referenced via __got/vtable or weak refs.
    if not chained_fixups and symtab_cmd is not None:
        symoff, nsyms, stroff, strsize = symtab_cmd
        abs_sym = base + symoff
        abs_str = base + stroff
        pool = data[abs_str:abs_str + strsize]
        for i in range(nsyms):
            ep = abs_sym + i * 16
            if ep + 16 > len(data):
                break
            strx, n_type, _, n_desc, _ = struct.unpack_from("<IBBHQ", data, ep)
            if (n_type & 0xE0) == 0 and (n_type & 0x0E) == 0 and (n_type & 0x01):
                raw_ord = (n_desc >> 8) & 0xFF
                if raw_ord == 0xFE:
                    lib = "<flat-namespace>"
                elif raw_ord == 0xFF:
                    lib = "<self>"
                else:
                    lib = _special_or_dep_name(raw_ord, dep_names)
                weak = bool(n_desc & 0x0040)
                add(lib, _cstr(pool, strx), weak)

    return results


def _walk_export_trie(data, start, size):
    """Collect exported symbol strings from a Mach-O export trie."""
    if not size:
        return set()
    end = min(len(data), start + size)
    exports = set()
    stack = [(start, "")]
    visited = set()

    while stack:
        node_off, prefix = stack.pop()
        if node_off >= end or node_off in visited:
            continue
        visited.add(node_off)
        term_size, pos = _uleb128(data, node_off, end)
        if term_size != 0:
            flags, tpos = _uleb128(data, pos, min(end, pos + term_size))
            if flags & 0x08:  # EXPORT_SYMBOL_FLAGS_REEXPORT
                _, tpos = _uleb128(data, tpos, end)
            if prefix:
                exports.add(prefix)
            pos += term_size
        if pos >= end:
            continue
        child_count = data[pos]
        pos += 1
        for _ in range(child_count):
            z = data.find(b"\0", pos, end)
            if z < 0:
                break
            edge = data[pos:z].decode("utf-8", "replace")
            pos = z + 1
            child_rel, pos = _uleb128(data, pos, end)
            stack.append((start + child_rel, prefix + edge))
    return exports


def get_exported_symbols(path):
    """Return set of exported symbol names (via LC_SYMTAB external defs + export trie)."""
    data = Path(path).read_bytes()
    base, sz = _slice_bounds(data, arch="arm64")
    _, _, cmds = _parse_load_commands(data, base=base, length=sz)

    exports = set()
    symtab_cmd = None
    export_loc = None
    for c in cmds:
        cmd, cb = c["cmd"], c["bytes"]
        if cmd == LC_SYMTAB and len(cb) >= 24:
            symtab_cmd = struct.unpack_from("<4I", cb, 8)
        elif cmd == LC_DYLD_EXPORTS_TRIE and len(cb) >= 16:
            export_loc = struct.unpack_from("<II", cb, 8)
        elif cmd in (LC_DYLD_INFO, LC_DYLD_INFO_ONLY) and len(cb) >= 48:
            di = struct.unpack_from("<10I", cb, 8)
            if di[9]:
                export_loc = (di[8], di[9])

    if symtab_cmd is not None:
        symoff, nsyms, stroff, strsize = symtab_cmd
        abs_sym = base + symoff
        abs_str = base + stroff
        pool = data[abs_str:abs_str + strsize]
        for i in range(nsyms):
            ep = abs_sym + i * 16
            if ep + 16 > len(data):
                break
            strx, n_type, _, n_desc, _ = struct.unpack_from("<IBBHQ", data, ep)
            if (n_type & 0xE0) != 0:  # skip N_STAB debug entries
                continue
            if (n_type & 0x01) and (n_type & 0x0E) != 0 and not (n_desc & 0x0010):
                # N_EXT defined external and not N_PEXT (private external)
                s = _cstr(pool, strx)
                if s:
                    exports.add(s)

    if export_loc is not None and export_loc[1] > 0:
        exports |= _walk_export_trie(data, base + export_loc[0], export_loc[1])

    return exports


def get_indirect_stubs(path):
    """Return {vmaddr: sym_name} for __TEXT,__stubs / __TEXT,__auth_stubs (arm64)."""
    data = Path(path).read_bytes()
    base, sz = _slice_bounds(data, arch="arm64")
    _, _, cmds = _parse_load_commands(data, base=base, length=sz)

    symtab_cmd = None
    dysymtab_cmd = None
    stub_sections = []
    for c in cmds:
        cmd, cb = c["cmd"], c["bytes"]
        if cmd == LC_SYMTAB and len(cb) >= 24:
            symtab_cmd = struct.unpack_from("<4I", cb, 8)
        elif cmd == LC_DYSYMTAB and len(cb) >= 80:
            # indirectsymoff is at offset 56, nindirectsyms at 60
            dysymtab_cmd = struct.unpack_from("<II", cb, 56)
        elif cmd == LC_SEGMENT_64 and len(cb) >= 72:
            segname = cb[8:24].split(b"\0", 1)[0]
            if segname != b"__TEXT":
                continue
            nsects = struct.unpack_from("<I", cb, 64)[0]
            soff = 72
            for _ in range(nsects):
                if soff + 80 > len(cb):
                    break
                sectname = cb[soff:soff + 16].split(b"\0", 1)[0].decode("ascii", "ignore")
                sec_addr, sec_size = struct.unpack_from("<QQ", cb, soff + 32)
                flags, res1, res2 = struct.unpack_from("<III", cb, soff + 64)
                if (flags & 0xFF) == 0x8:  # S_SYMBOL_STUBS
                    stub_sections.append((sectname, sec_addr, sec_size, res1, res2))
                soff += 80

    if not symtab_cmd or not dysymtab_cmd or not stub_sections:
        return {}

    symoff, nsyms, stroff, strsize = symtab_cmd
    indirectsymoff, nindirectsyms = dysymtab_cmd
    abs_sym = base + symoff
    abs_ind = base + indirectsymoff
    pool = data[base + stroff:base + stroff + strsize]

    out = {}
    for sectname, sec_addr, sec_size, res1, res2 in stub_sections:
        stride = res2 or 12
        if stride <= 0 or sec_size <= 0:
            continue
        count = sec_size // stride
        for i in range(count):
            ind_idx = res1 + i
            if ind_idx >= nindirectsyms:
                break
            sym_idx = struct.unpack_from("<I", data, abs_ind + ind_idx * 4)[0]
            if sym_idx >= nsyms:  # e.g. INDIRECT_SYMBOL_LOCAL / ABS
                continue
            strx = struct.unpack_from("<I", data, abs_sym + sym_idx * 16)[0]
            name = _cstr(pool, strx)
            if name:
                out[sec_addr + i * stride] = name
    return out


def get_defined_text_symbols(path):
    """Return {sym_name: vmaddr} for defined symbols in __TEXT (matching nm -n [tT])."""
    data = Path(path).read_bytes()
    base, sz = _slice_bounds(data, arch="arm64")
    _, _, cmds = _parse_load_commands(data, base=base, length=sz)

    symtab_cmd = None
    text_sect_indices = set()
    sec_index = 0
    for c in cmds:
        cmd, cb = c["cmd"], c["bytes"]
        if cmd == LC_SYMTAB and len(cb) >= 24:
            symtab_cmd = struct.unpack_from("<4I", cb, 8)
        elif cmd == LC_SEGMENT_64 and len(cb) >= 72:
            segname = cb[8:24].split(b"\0", 1)[0]
            nsects = struct.unpack_from("<I", cb, 64)[0]
            for _ in range(nsects):
                sec_index += 1
                if segname == b"__TEXT":
                    text_sect_indices.add(sec_index)

    if not symtab_cmd:
        return {}
    symoff, nsyms, stroff, strsize = symtab_cmd
    abs_sym = base + symoff
    pool = data[base + stroff:base + stroff + strsize]

    out = {}
    for i in range(nsyms):
        ep = abs_sym + i * 16
        if ep + 16 > len(data):
            break
        strx, n_type, n_sect, _, n_value = struct.unpack_from("<IBBHQ", data, ep)
        if (n_type & 0xE0) == 0 and (n_type & 0x0E) == 0x0E and n_sect in text_sect_indices:
            name = _cstr(pool, strx)
            if name:
                out[name] = n_value
    return out


def align_string_pool(path):
    """Align LC_SYMTAB strings using trailing padding before the code signature.

    Return whether the file changed. Refuse layouts requiring other data to move.
    The caller must sign the modified binary again.
    """
    path = Path(path)
    data = bytearray(path.read_bytes())
    if len(data) < 32 or data[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("expected a thin little-endian Mach-O 64 binary")
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    end = 32 + sizeofcmds
    if end > len(data):
        raise ValueError("truncated Mach-O load commands")
    symtab = signature = linkedit = None
    offset = 32
    for _ in range(ncmds):
        if offset + 8 > end:
            raise ValueError("truncated Mach-O load command")
        cmd, size = struct.unpack_from("<II", data, offset)
        minimum = {2: 24, 0x1D: 16, 0x19: 72}.get(cmd, 8)
        if size < minimum or offset + size > end:
            raise ValueError("invalid Mach-O load command size")
        if cmd == 2:  # LC_SYMTAB
            symtab = offset
        elif cmd == 0x1D:  # LC_CODE_SIGNATURE
            signature = struct.unpack_from("<I", data, offset + 8)[0]
        elif cmd == 0x19 and data[offset + 8:offset + 24].rstrip(b"\0") == b"__LINKEDIT":
            linkedit = struct.unpack_from("<QQ", data, offset + 40)
        offset += size
    if symtab is None:
        return False
    stroff, strsize = struct.unpack_from("<II", data, symtab + 16)
    padding = -stroff % 8
    if not strsize or not padding:
        return False
    pool_end = stroff + strsize
    boundary = signature if signature is not None else len(data)
    # Only consume the alignment padding at the end of LINKEDIT's string pool.
    if (linkedit is None or stroff < max(end, linkedit[0])
            or boundary > min(len(data), sum(linkedit))
            or boundary != (pool_end + 7) // 8 * 8
            or pool_end + padding > boundary
            or any(data[pool_end:boundary])):
        raise ValueError(f"cannot align string pool using trailing padding: {path.name}")
    data[stroff + padding:pool_end + padding] = data[stroff:pool_end]
    data[stroff:stroff + padding] = bytes(padding)
    struct.pack_into("<I", data, symtab + 16, stroff + padding)
    path.write_bytes(data)
    return True


def convert_execute_to_dylib(path, install_name):
    """Convert a thin little-endian arm64 MH_EXECUTE Mach-O to MH_DYLIB for dlopen().

    Rewrites __PAGEZERO to (0xFFFFC000, 0x4000), drops LC_MAIN (returning its entryoff),
    and appends LC_ID_DYLIB with install_name. Caller must re-sign the binary.
    """
    path = Path(path)
    data = bytearray(path.read_bytes())
    if len(data) < 32 or data[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("expected a thin little-endian Mach-O 64 binary")
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = struct.unpack_from("<8I", data, 0)
    if filetype != 2:
        raise ValueError(f"expected MH_EXECUTE (2), got filetype {filetype}")
    old_end = 32 + sizeofcmds
    if old_end > len(data):
        raise ValueError("truncated Mach-O load commands")

    new_cmds = []
    entryoff = None
    min_data_off = len(data)
    offset = 32
    for _ in range(ncmds):
        if offset + 8 > old_end:
            raise ValueError("truncated Mach-O load command")
        cmd, size = struct.unpack_from("<II", data, offset)
        if size < 8 or offset + size > old_end:
            raise ValueError("invalid Mach-O load command size")
        cmd_bytes = bytearray(data[offset:offset + size])
        offset += size

        if cmd == 0x19:  # LC_SEGMENT_64
            if size < 72:
                raise ValueError("truncated LC_SEGMENT_64")
            segname = bytes(cmd_bytes[8:24]).rstrip(b"\0")
            fileoff, filesize = struct.unpack_from("<QQ", cmd_bytes, 40)
            nsects = struct.unpack_from("<I", cmd_bytes, 64)[0]
            if segname == b"__PAGEZERO":
                struct.pack_into("<QQ", cmd_bytes, 24, 0xFFFFC000, 0x4000)
            else:
                if fileoff > 0 and filesize > 0:
                    min_data_off = min(min_data_off, fileoff)
                for s in range(nsects):
                    soff_pos = 72 + s * 80 + 48
                    if soff_pos + 4 <= len(cmd_bytes):
                        soff = struct.unpack_from("<I", cmd_bytes, soff_pos)[0]
                        if soff > 0:
                            min_data_off = min(min_data_off, soff)
        elif cmd == 0x80000028:  # LC_MAIN
            if size < 16:
                raise ValueError("truncated LC_MAIN")
            entryoff = struct.unpack_from("<Q", cmd_bytes, 8)[0]
            continue
        elif cmd == 0x0D:  # LC_ID_DYLIB
            continue

        new_cmds.append(bytes(cmd_bytes))

    if entryoff is None:
        raise ValueError("MH_EXECUTE binary has no LC_MAIN")

    raw_name = install_name.encode("utf-8") + b"\0"
    id_size = (24 + len(raw_name) + 7) // 8 * 8
    id_cmd = struct.pack("<6I", 0x0D, id_size, 24, 2, 0x10000, 0x10000) + raw_name.ljust(id_size - 24, b"\0")
    new_cmds.append(id_cmd)

    new_blob = b"".join(new_cmds)
    new_end = 32 + len(new_blob)
    if new_end > min_data_off:
        raise ValueError(f"insufficient header padding for LC_ID_DYLIB: need {new_end}, data starts at {min_data_off}")

    new_flags = flags & ~0x200000  # clear MH_PIE
    struct.pack_into("<8I", data, 0, magic, cputype, cpusubtype, 6, len(new_cmds), len(new_blob), new_flags, reserved)
    clear_end = max(old_end, new_end)
    data[32:clear_end] = new_blob.ljust(clear_end - 32, b"\0")
    path.write_bytes(data)
    return entryoff


def patch_metallib_header(path):
    """Clear the macOS platform bit (byte 5 bit 0x80) in an MTLB header so iOS loads it."""
    path = Path(path)
    data = bytearray(path.read_bytes())
    if len(data) < 16 or data[:4] != b"MTLB" or (data[5] & 0x80) == 0:
        return False
    data[5] &= 0x7F
    path.write_bytes(data)
    return True


def fix_zerofill_offsets(path):
    """Ensure zero-fill sections (S_ZEROFILL / S_GB_ZEROFILL / S_THREAD_LOCAL_ZEROFILL) have file offset 0 for iOS dyld."""
    path = Path(path)
    data = bytearray(path.read_bytes())
    if len(data) < 32 or data[:4] != b"\xcf\xfa\xed\xfe":
        return 0
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
    end = 32 + sizeofcmds
    if end > len(data):
        raise ValueError("truncated Mach-O load commands")
    repaired = 0
    offset = 32
    for _ in range(ncmds):
        if offset + 8 > end:
            raise ValueError("truncated Mach-O load command")
        cmd, size = struct.unpack_from("<II", data, offset)
        if size < 8 or offset + size > end:
            raise ValueError("invalid Mach-O load command size")
        if cmd == 0x19 and size >= 72:  # LC_SEGMENT_64
            nsects = struct.unpack_from("<I", data, offset + 64)[0]
            soff = offset + 72
            for _ in range(nsects):
                if soff + 80 > offset + size:
                    break
                foff = struct.unpack_from("<I", data, soff + 48)[0]
                flags = struct.unpack_from("<I", data, soff + 64)[0]
                if (flags & 0xFF) in (0x1, 0xC, 0x12) and foff != 0:
                    struct.pack_into("<I", data, soff + 48, 0)
                    repaired += 1
                soff += 80
        offset += size
    if repaired:
        path.write_bytes(data)
    return repaired

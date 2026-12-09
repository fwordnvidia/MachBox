"""Pure-Python ARM64 MH_DYLIB stub generator (zero Xcode / clang required)."""
import os
import struct
import uuid
from pathlib import Path

MH_MAGIC_64 = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C
MH_DYLIB = 0x6
MH_DYLDLINK = 0x4
MH_TWOLEVEL = 0x80
MH_NOUNDEFS = 0x1
MH_NO_REEXPORTED_DYLIBS = 0x100000

PAGE_SIZE = 0x4000  # 16 KiB arm64 iOS/macOS page size

LC_SYMTAB = 0x2
LC_DYSYMTAB = 0xB
LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_SEGMENT_64 = 0x19
LC_UUID = 0x1B
LC_RPATH = 0x8000001C
LC_REEXPORT_DYLIB = 0x8000001F
LC_DYLD_INFO_ONLY = 0x80000022
LC_BUILD_VERSION = 0x32


def _align(v, a):
    return (v + a - 1) // a * a


def _uleb128(v):
    out = bytearray()
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def _sleb128(v):
    out = bytearray()
    more = True
    while more:
        b = v & 0x7F
        v >>= 7
        if (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0):
            more = False
        else:
            b |= 0x80
        out.append(b)
    return bytes(out)


def _pack_ver(v):
    if isinstance(v, int):
        return v
    parts = [int(x) for x in v.split(".")] if isinstance(v, str) else list(v)
    while len(parts) < 3:
        parts.append(0)
    return ((parts[0] & 0xFFFF) << 16) | ((parts[1] & 0xFF) << 8) | (parts[2] & 0xFF)


def _pack_segment_cmd(segname, vmaddr, vmsize, fileoff, filesize, maxprot, initprot, flags, sections):
    cmdsize = 72 + len(sections) * 80
    hdr = struct.pack(
        "<II16sQQQQIIII",
        LC_SEGMENT_64,
        cmdsize,
        segname.encode("ascii")[:16].ljust(16, b"\0"),
        vmaddr,
        vmsize,
        fileoff,
        filesize,
        maxprot,
        initprot,
        len(sections),
        flags,
    )
    sec_blobs = [
        struct.pack(
            "<16s16sQQIIIIIIII",
            s["sectname"].encode("ascii")[:16].ljust(16, b"\0"),
            segname.encode("ascii")[:16].ljust(16, b"\0"),
            s["addr"],
            s["size"],
            s["offset"],
            s["align"],
            0,
            0,
            s["flags"],
            0,
            0,
            0,
        )
        for s in sections
    ]
    return hdr + b"".join(sec_blobs)


def _pack_dylib_cmd(cmd, name, timestamp=2, cur_ver=0x10000, compat_ver=0x10000):
    raw = name.encode("utf-8") + b"\0"
    size = _align(24 + len(raw), 8)
    return struct.pack("<6I", cmd, size, 24, timestamp, cur_ver, compat_ver) + raw.ljust(size - 24, b"\0")


def _pack_rpath_cmd(path_str):
    raw = path_str.encode("utf-8") + b"\0"
    size = _align(12 + len(raw), 8)
    return struct.pack("<3I", LC_RPATH, size, 12) + raw.ljust(size - 12, b"\0")


def _encode_rebase_opcodes(seg_idx, vmaddrs, seg_vmaddr):
    """Encode LC_DYLD_INFO_ONLY rebase opcodes (BIND/REBASE pointer type = 1)."""
    if not vmaddrs:
        return b""
    out = bytearray()
    out.append(0x11)  # REBASE_OPCODE_SET_TYPE_IMM (1 = REBASE_TYPE_POINTER)
    for addr in sorted(set(vmaddrs)):
        off = addr - seg_vmaddr
        out.append(0x20 | (seg_idx & 0x0F))  # REBASE_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB
        out.extend(_uleb128(off))
        out.append(0x51)  # REBASE_OPCODE_DO_REBASE_IMM_TIMES (1)
    out.append(0x00)  # REBASE_OPCODE_DONE
    while len(out) % 8:
        out.append(0x00)
    return bytes(out)


def _encode_bind_opcodes(seg_idx, bindings, seg_vmaddr):
    """Encode LC_DYLD_INFO_ONLY bind opcodes for [(vmaddr, lib_ordinal, sym_name), ...]."""
    if not bindings:
        return b""
    out = bytearray()
    out.append(0x51)  # BIND_OPCODE_SET_TYPE_IMM (1 = BIND_TYPE_POINTER)
    last_ord = None
    last_sym = None
    for addr, lib_ord, sym_name in sorted(bindings, key=lambda x: (x[1], x[2], x[0])):
        if lib_ord != last_ord:
            if 0 <= lib_ord <= 15:
                out.append(0x10 | lib_ord)
            else:
                out.append(0x20)
                out.extend(_uleb128(lib_ord))
            last_ord = lib_ord
        if sym_name != last_sym:
            out.append(0x40)  # BIND_OPCODE_SET_SYMBOL_TRAILING_FLAGS_IMM (0)
            out.extend(sym_name.encode("utf-8") + b"\0")
            last_sym = sym_name
        out.append(0x70 | (seg_idx & 0x0F))  # BIND_OPCODE_SET_SEGMENT_AND_OFFSET_ULEB
        out.extend(_uleb128(addr - seg_vmaddr))
        out.append(0x90)  # BIND_OPCODE_DO_BIND
    out.append(0x00)  # BIND_OPCODE_DONE
    while len(out) % 8:
        out.append(0x00)
    return bytes(out)


class _TrieNode:
    __slots__ = ("value", "children", "offset")

    def __init__(self):
        self.value = None
        self.children = {}  # edge_str -> _TrieNode
        self.offset = 0


def _encode_export_trie(exports):
    """Build Mach-O export trie bytes from {sym_name: vmaddr}."""
    if not exports:
        return b"\x00" * 8

    root = _TrieNode()
    for sym, addr in sorted(exports.items()):
        cur = root
        # Compress edge-by-edge per character then compact chains below.
        for ch in sym:
            if ch not in cur.children:
                cur.children[ch] = _TrieNode()
            cur = cur.children[ch]
        cur.value = addr

    # Compress single-child chains that have no terminal value.
    def compact(node):
        new_children = {}
        for edge, child in sorted(node.children.items()):
            while child.value is None and len(child.children) == 1:
                next_edge, grandchild = next(iter(child.children.items()))
                edge += next_edge
                child = grandchild
            compact(child)
            new_children[edge] = child
        node.children = new_children

    compact(root)

    # Flatten nodes in BFS order (root first at offset 0).
    nodes = []
    q = [root]
    while q:
        n = q.pop(0)
        nodes.append(n)
        for _, child in sorted(n.children.items()):
            q.append(child)

    def serialize_node(n):
        term = b""
        if n.value is not None:
            # flags=0 (normal regular symbol), address=vmaddr
            payload = _uleb128(0) + _uleb128(n.value)
            term = _uleb128(len(payload)) + payload
        else:
            term = b"\x00"
        edges = bytearray()
        edges.append(len(n.children))
        for edge_str, child in sorted(n.children.items()):
            edges.extend(edge_str.encode("utf-8") + b"\0")
            edges.extend(_uleb128(child.offset))
        return term + bytes(edges)

    # Fixed-point iteration until all node offsets stabilize.
    for _ in range(16):
        cur_off = 0
        changed = False
        for n in nodes:
            if n.offset != cur_off:
                n.offset = cur_off
                changed = True
            cur_off += len(serialize_node(n))
        if not changed:
            break

    blob = bytearray()
    for n in nodes:
        blob.extend(serialize_node(n))
    while len(blob) % 8:
        blob.append(0)
    return bytes(blob)


def emit_stub_dylib(
    out_path,
    install_name,
    reexports=(),
    functions=(),
    data_symbols=(),
    string_constants=(),
    objc_classes=(),
    rpaths=("@executable_path/Frameworks", "@loader_path"),
    platform="ios",
    objc_super_lib="@executable_path/Frameworks/libShim_AppKit.dylib",
    objc_super_class="MCStubObject",
):
    """Generate a valid arm64 MH_DYLIB Mach-O stub library without Xcode/clang."""
    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)

    funcs = sorted({s for s in functions if s})
    data_syms = sorted({s for s in data_symbols if s})
    str_syms = sorted({s for s in string_constants if s})
    classes = sorted({
        (c[len("_OBJC_CLASS_$_"):] if c.startswith("_OBJC_CLASS_$_") else c)
        for c in objc_classes
        if c and not c.startswith("_OBJC_METACLASS_$_") and not c.startswith("_OBJC_EHTYPE_$_")
    })

    has_strings = bool(str_syms)
    has_objc = bool(classes)
    has_data = bool(data_syms or has_strings or has_objc)

    # 1. Build ordered list of dependent libraries (1-based dyld ordinals).
    dep_cmds = []  # [(cmd_type, path_str)]
    seen_dep_paths = set()

    def add_dep(cmd_type, path_str):
        if not path_str or path_str in seen_dep_paths:
            return seen_dep_paths_idx(path_str)
        seen_dep_paths.add(path_str)
        dep_cmds.append((cmd_type, path_str))
        return len(dep_cmds)

    def seen_dep_paths_idx(path_str):
        for i, (_, p) in enumerate(dep_cmds, 1):
            if p == path_str:
                return i
        return None

    for rx in reexports:
        add_dep(LC_REEXPORT_DYLIB, rx)

    add_dep(LC_LOAD_DYLIB, "/usr/lib/libSystem.B.dylib")
    libobjc_ord = None
    cf_ord = None
    super_ord = None
    if has_strings:
        cf_ord = add_dep(LC_LOAD_DYLIB, "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    if has_objc:
        libobjc_ord = add_dep(LC_LOAD_DYLIB, "/usr/lib/libobjc.A.dylib")
        # If super_lib is already reexported, reuse that ordinal; otherwise load it.
        super_ord = add_dep(LC_LOAD_DYLIB, objc_super_lib)

    # 2. Build raw section payloads (relative offsets inside __TEXT and __DATA).
    # __TEXT,__text: 8 bytes per stub function (`mov x0, #0; ret` = D2800000 D65F03C0)
    # Emit at least 4 bytes if completely empty only if needed; 0 bytes is valid too.
    text_bytes = (b"\x00\x00\x80\xd2\xc0\x03\x5f\xd6") * len(funcs)

    cstring_blob = bytearray()
    str_text_offs = []
    for sym in str_syms:
        val = sym[1:] if sym.startswith("_") else sym
        off = len(cstring_blob)
        raw = val.encode("utf-8") + b"\0"
        cstring_blob.extend(raw)
        str_text_offs.append((off, len(raw) - 1))

    objc_names_blob = bytearray()
    objc_name_offs = []
    for cls in classes:
        off = len(objc_names_blob)
        objc_names_blob.extend(cls.encode("utf-8") + b"\0")
        objc_name_offs.append(off)

    # Compute header size to place __TEXT payloads safely after load commands + padding for LC_CODE_SIGNATURE.
    n_text_sects = 1 + (1 if cstring_blob else 0) + (1 if objc_names_blob else 0)
    n_data_sects = 0
    if has_data:
        if has_strings:
            n_data_sects += 1  # __cfstring
        if has_objc:
            n_data_sects += 4  # __objc_classlist, __objc_imageinfo, __objc_const, __objc_data
        if data_syms or has_strings:
            n_data_sects += 1  # __data

    load_cmd_bytes_est = (
        (72 + n_text_sects * 80)
        + ((72 + n_data_sects * 80) if has_data else 0)
        + 72  # __LINKEDIT
        + len(_pack_dylib_cmd(LC_ID_DYLIB, install_name))
        + 48  # LC_DYLD_INFO_ONLY
        + 24  # LC_SYMTAB
        + 80  # LC_DYSYMTAB
        + 24  # LC_UUID
        + 24  # LC_BUILD_VERSION
        + sum(len(_pack_dylib_cmd(ct, dp)) for ct, dp in dep_cmds)
        + sum(len(_pack_rpath_cmd(rp)) for rp in rpaths)
    )
    # Leave >= 256 bytes zero padding after load commands so LC_CODE_SIGNATURE / rpaths fit cleanly.
    text_cursor = _align(32 + load_cmd_bytes_est + 256, 16)

    text_sections = []
    text_off = text_cursor
    text_sections.append({
        "sectname": "__text",
        "addr": text_off,
        "size": len(text_bytes),
        "offset": text_off,
        "align": 2,
        "flags": 0x80000400,
    })
    text_cursor += len(text_bytes)

    cstring_off = text_cursor
    if cstring_blob:
        text_sections.append({
            "sectname": "__cstring",
            "addr": cstring_off,
            "size": len(cstring_blob),
            "offset": cstring_off,
            "align": 0,
            "flags": 0x00000002,
        })
        text_cursor += len(cstring_blob)

    objc_name_sec_off = text_cursor
    if objc_names_blob:
        text_sections.append({
            "sectname": "__objc_classname",
            "addr": objc_name_sec_off,
            "size": len(objc_names_blob),
            "offset": objc_name_sec_off,
            "align": 0,
            "flags": 0x00000002,
        })
        text_cursor += len(objc_names_blob)

    text_seg_size = max(PAGE_SIZE, _align(text_cursor, PAGE_SIZE))

    # 3. Layout __DATA if needed.
    data_vmaddr = text_seg_size
    data_fileoff = text_seg_size
    data_sections = []
    data_buf = bytearray()
    rebase_addrs = []
    bind_entries = []  # [(vmaddr, lib_ord, sym)]
    exports = {}
    undef_syms = set()

    for idx, fn in enumerate(funcs):
        exports[fn] = text_off + idx * 8

    if has_data:
        def append_sec(sectname, raw, align_pow, flags):
            nonlocal data_buf
            off_in_seg = _align(len(data_buf), 1 << align_pow)
            if off_in_seg > len(data_buf):
                data_buf.extend(bytes(off_in_seg - len(data_buf)))
            vm = data_vmaddr + off_in_seg
            foff = data_fileoff + off_in_seg
            data_buf.extend(raw)
            data_sections.append({
                "sectname": sectname,
                "addr": vm,
                "size": len(raw),
                "offset": foff,
                "align": align_pow,
                "flags": flags,
            })
            return vm

        cfstring_vms = []
        if has_strings:
            cf_raw = bytearray()
            for i, (t_off, slen) in enumerate(str_text_offs):
                entry_off = len(cf_raw)
                # isa=0 (bound), flags=0x07c8, cstr_ptr, length
                cf_raw.extend(struct.pack("<QQQQ", 0, 0x07C8, cstring_off + t_off, slen))
                cfstring_vms.append(entry_off)
            cf_base = append_sec("__cfstring", bytes(cf_raw), 3, 0x0)
            undef_syms.add("___CFConstantStringClassReference")
            for i, eoff in enumerate(cfstring_vms):
                vm = cf_base + eoff
                cfstring_vms[i] = vm
                bind_entries.append((vm, cf_ord, "___CFConstantStringClassReference"))
                rebase_addrs.append(vm + 16)

        if data_syms or has_strings:
            d_raw = bytearray()
            data_exports_rel = []
            for sym in str_syms:
                rel = len(d_raw)
                d_raw.extend(bytes(8))
                data_exports_rel.append((sym, rel, True))
            for sym in data_syms:
                rel = len(d_raw)
                d_raw.extend(bytes(64))
                data_exports_rel.append((sym, rel, False))
            d_base = append_sec("__data", bytes(d_raw), 3, 0x0)
            str_ptr_i = 0
            for sym, rel, is_str in data_exports_rel:
                vm = d_base + rel
                exports[sym] = vm
                if is_str:
                    cf_vm = cfstring_vms[str_ptr_i]
                    str_ptr_i += 1
                    struct.pack_into("<Q", data_buf, (d_base - data_vmaddr) + rel, cf_vm)
                    rebase_addrs.append(vm)

        if has_objc:
            meta_ro_vms = []
            cls_ro_vms = []
            ro_raw = bytearray()
            for i in range(len(classes)):
                name_vm = objc_name_sec_off + objc_name_offs[i]
                # METACLASS_RO (72 bytes)
                mro_rel = len(ro_raw)
                ro_raw.extend(struct.pack("<4I7Q", 0x01, 40, 40, 0, 0, name_vm, 0, 0, 0, 0, 0))
                meta_ro_vms.append(mro_rel)
                # CLASS_RO (72 bytes)
                cro_rel = len(ro_raw)
                ro_raw.extend(struct.pack("<4I7Q", 0x00, 8, 8, 0, 0, name_vm, 0, 0, 0, 0, 0))
                cls_ro_vms.append(cro_rel)
            ro_base = append_sec("__objc_const", bytes(ro_raw), 3, 0x0)
            for i in range(len(classes)):
                meta_ro_vms[i] += ro_base
                cls_ro_vms[i] += ro_base
                rebase_addrs.append(meta_ro_vms[i] + 24)
                rebase_addrs.append(cls_ro_vms[i] + 24)

            # __objc_data: 2 * objc_class (40 bytes each) per stub class
            objc_raw = bytearray()
            meta_rel_list = []
            cls_rel_list = []
            for i in range(len(classes)):
                m_rel = len(objc_raw)
                objc_raw.extend(struct.pack("<5Q", 0, 0, 0, 0, meta_ro_vms[i]))
                meta_rel_list.append(m_rel)
                c_rel = len(objc_raw)
                objc_raw.extend(struct.pack("<5Q", 0, 0, 0, 0, cls_ro_vms[i]))
                cls_rel_list.append(c_rel)
            od_base = append_sec("__objc_data", bytes(objc_raw), 3, 0x0)

            sup_cls_sym = f"_OBJC_CLASS_$_{objc_super_class}"
            sup_meta_sym = f"_OBJC_METACLASS_$_{objc_super_class}"
            undef_syms.update([
                "_OBJC_METACLASS_$_NSObject",
                "__objc_empty_cache",
                sup_cls_sym,
                sup_meta_sym,
            ])

            cls_vms = []
            for i, cls in enumerate(classes):
                m_vm = od_base + meta_rel_list[i]
                c_vm = od_base + cls_rel_list[i]
                cls_vms.append(c_vm)
                # Fix metaclass isa/cache/superclass + class->metaclass pointer
                struct.pack_into("<Q", data_buf, (c_vm - data_vmaddr) + 0, m_vm)
                bind_entries.append((m_vm + 0, libobjc_ord, "_OBJC_METACLASS_$_NSObject"))
                bind_entries.append((m_vm + 8, super_ord, sup_meta_sym))
                bind_entries.append((m_vm + 16, libobjc_ord, "__objc_empty_cache"))
                rebase_addrs.append(m_vm + 32)

                rebase_addrs.append(c_vm + 0)
                bind_entries.append((c_vm + 8, super_ord, sup_cls_sym))
                bind_entries.append((c_vm + 16, libobjc_ord, "__objc_empty_cache"))
                rebase_addrs.append(c_vm + 32)

                exports[f"_OBJC_CLASS_$_{cls}"] = c_vm
                exports[f"_OBJC_METACLASS_$_{cls}"] = m_vm

            # __objc_classlist
            clist_raw = b"".join(struct.pack("<Q", vm) for vm in cls_vms)
            clist_base = append_sec("__objc_classlist", clist_raw, 3, 0x10000000)
            for i in range(len(cls_vms)):
                rebase_addrs.append(clist_base + i * 8)

            # __objc_imageinfo (version=0, flags=0x40)
            append_sec("__objc_imageinfo", struct.pack("<II", 0, 0x40), 2, 0x0)

        data_seg_size = _align(len(data_buf), PAGE_SIZE)
    else:
        data_seg_size = 0

    # 4. Build __LINKEDIT (dyld_info + symtab + string pool)
    linkedit_vmaddr = text_seg_size + data_seg_size
    linkedit_fileoff = linkedit_vmaddr

    data_seg_idx = 1 if has_data else 0
    rebase_blob = _encode_rebase_opcodes(data_seg_idx, rebase_addrs, data_vmaddr)
    bind_blob = _encode_bind_opcodes(data_seg_idx, bind_entries, data_vmaddr)
    export_blob = _encode_export_trie(exports)

    # Symtab entries: external defined (sorted), then undefined
    str_pool = bytearray(b"\x00")
    symtab_entries = bytearray()

    # Map symbol -> (n_sect (1-based across all sections), n_value)
    # Section numbering across __TEXT + __DATA:
    sec_num_by_name = {}
    s_idx = 1
    for s in text_sections:
        sec_num_by_name[("__TEXT", s["sectname"])] = s_idx
        s_idx += 1
    for s in data_sections:
        sec_num_by_name[("__DATA", s["sectname"])] = s_idx
        s_idx += 1

    def sym_sect_for_addr(addr):
        for seg, secs in (("__TEXT", text_sections), ("__DATA", data_sections)):
            for s in secs:
                if s["addr"] <= addr < s["addr"] + s["size"]:
                    return sec_num_by_name[(seg, s["sectname"])]
        return 1

    ext_names = sorted(exports)
    undef_names = sorted(undef_syms)

    # Map undef sym -> 1-based ordinal
    undef_ord = {}
    if has_strings:
        undef_ord["___CFConstantStringClassReference"] = cf_ord
    if has_objc:
        undef_ord["_OBJC_METACLASS_$_NSObject"] = libobjc_ord
        undef_ord["__objc_empty_cache"] = libobjc_ord
        undef_ord[f"_OBJC_CLASS_$_{objc_super_class}"] = super_ord
        undef_ord[f"_OBJC_METACLASS_$_{objc_super_class}"] = super_ord

    for sym in ext_names:
        noff = len(str_pool)
        str_pool.extend(sym.encode("utf-8") + b"\0")
        addr = exports[sym]
        n_sect = sym_sect_for_addr(addr)
        symtab_entries.extend(struct.pack("<IBBHQ", noff, 0x0F, n_sect, 0, addr))

    for sym in undef_names:
        noff = len(str_pool)
        str_pool.extend(sym.encode("utf-8") + b"\0")
        ord_val = undef_ord.get(sym, 0) & 0xFF
        symtab_entries.extend(struct.pack("<IBBHQ", noff, 0x01, 0, ord_val << 8, 0))

    while len(str_pool) % 8:
        str_pool.append(0)

    le_buf = bytearray()
    rebase_off = linkedit_fileoff + len(le_buf) if rebase_blob else 0
    le_buf.extend(rebase_blob)
    bind_off = linkedit_fileoff + len(le_buf) if bind_blob else 0
    le_buf.extend(bind_blob)
    export_off = linkedit_fileoff + len(le_buf) if export_blob else 0
    le_buf.extend(export_blob)

    while len(le_buf) % 8:
        le_buf.append(0)
    symoff = linkedit_fileoff + len(le_buf)
    le_buf.extend(symtab_entries)
    stroff = linkedit_fileoff + len(le_buf)
    le_buf.extend(str_pool)

    linkedit_filesize = len(le_buf)
    linkedit_vmsize = max(PAGE_SIZE, _align(linkedit_filesize, PAGE_SIZE))

    # 5. Assemble Load Commands
    if platform == "iossimulator":
        plat_id = 7
        minos_v = _pack_ver((17, 0, 0))
        sdk_v = _pack_ver((18, 0, 0))
    elif platform == "ios":
        plat_id = 2
        minos_v = _pack_ver((17, 0, 0))
        sdk_v = _pack_ver((18, 0, 0))
    else:
        plat_id = 1
        minos_v = _pack_ver((13, 0, 0))
        sdk_v = _pack_ver((15, 0, 0))

    lc_list = [
        _pack_segment_cmd("__TEXT", 0, text_seg_size, 0, text_seg_size, 5, 5, 0, text_sections),
    ]
    if has_data:
        lc_list.append(
            _pack_segment_cmd("__DATA", data_vmaddr, data_seg_size, data_fileoff, data_seg_size, 3, 3, 0, data_sections)
        )
    lc_list.append(
        _pack_segment_cmd("__LINKEDIT", linkedit_vmaddr, linkedit_vmsize, linkedit_fileoff, linkedit_filesize, 1, 1, 0, [])
    )
    lc_list.append(_pack_dylib_cmd(LC_ID_DYLIB, install_name))
    lc_list.append(
        struct.pack(
            "<12I",
            LC_DYLD_INFO_ONLY,
            48,
            rebase_off,
            len(rebase_blob),
            bind_off,
            len(bind_blob),
            0,
            0,
            0,
            0,
            export_off,
            len(export_blob),
        )
    )
    total_syms = len(ext_names) + len(undef_names)
    lc_list.append(struct.pack("<6I", LC_SYMTAB, 24, symoff, total_syms, stroff, len(str_pool)))
    lc_list.append(
        struct.pack(
            "<20I",
            LC_DYSYMTAB,
            80,
            0,
            0,
            0,
            len(ext_names),
            len(ext_names),
            len(undef_names),
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
        )
    )
    lc_list.append(struct.pack("<II", LC_UUID, 24) + uuid.uuid4().bytes)
    lc_list.append(struct.pack("<6I", LC_BUILD_VERSION, 24, plat_id, minos_v, sdk_v, 0))
    for ct, dp in dep_cmds:
        lc_list.append(_pack_dylib_cmd(ct, dp))
    for rp in rpaths:
        lc_list.append(_pack_rpath_cmd(rp))

    lc_blob = b"".join(lc_list)
    if 32 + len(lc_blob) > text_off:
        raise RuntimeError(f"load commands overflowed header padding: {32 + len(lc_blob)} > {text_off}")

    flags = MH_NOUNDEFS | MH_DYLDLINK | MH_TWOLEVEL
    if not reexports:
        flags |= MH_NO_REEXPORTED_DYLIBS

    mh = struct.pack(
        "<8I",
        MH_MAGIC_64,
        CPU_TYPE_ARM64,
        0,
        MH_DYLIB,
        len(lc_list),
        len(lc_blob),
        flags,
        0,
    )

    out_buf = bytearray(text_seg_size + data_seg_size + linkedit_filesize)
    out_buf[0:32] = mh
    out_buf[32:32 + len(lc_blob)] = lc_blob
    if text_bytes:
        out_buf[text_off:text_off + len(text_bytes)] = text_bytes
    if cstring_blob:
        out_buf[cstring_off:cstring_off + len(cstring_blob)] = cstring_blob
    if objc_names_blob:
        out_buf[objc_name_sec_off:objc_name_sec_off + len(objc_names_blob)] = objc_names_blob
    if has_data and data_buf:
        out_buf[data_fileoff:data_fileoff + len(data_buf)] = data_buf
    out_buf[linkedit_fileoff:linkedit_fileoff + linkedit_filesize] = le_buf

    out_path.write_bytes(bytes(out_buf))
    return out_path

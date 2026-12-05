"""Small layout repairs for thin arm64 binaries, before signing."""
import struct
from pathlib import Path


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
        minimum = {2: 24, 0x1d: 16, 0x19: 72}.get(cmd, 8)
        if size < minimum or offset + size > end:
            raise ValueError("invalid Mach-O load command size")
        if cmd == 2:  # LC_SYMTAB
            symtab = offset
        elif cmd == 0x1d:  # LC_CODE_SIGNATURE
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
        elif cmd == 0x0d:  # LC_ID_DYLIB
            continue

        new_cmds.append(bytes(cmd_bytes))

    if entryoff is None:
        raise ValueError("MH_EXECUTE binary has no LC_MAIN")

    raw_name = install_name.encode("utf-8") + b"\0"
    id_size = (24 + len(raw_name) + 7) // 8 * 8
    id_cmd = struct.pack("<6I", 0x0d, id_size, 24, 2, 0x10000, 0x10000) + raw_name.ljust(id_size - 24, b"\0")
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

#![allow(dead_code)]
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

pub const MH_MAGIC_64: u32 = 0xFEEDFACF;
pub const MH_MAGIC_32: u32 = 0xFEEDFACE;
pub const FAT_MAGIC: u32 = 0xCAFEBABE;
pub const FAT_CIGAM: u32 = 0xBEBAFECA;
pub const FAT_MAGIC_64: u32 = 0xCAFEBABF;
pub const FAT_CIGAM_64: u32 = 0xBFBAFECA;

pub const CPU_TYPE_X86_64: u32 = 0x01000007;
pub const CPU_TYPE_ARM64: u32 = 0x0100000C;
pub const CPU_TYPE_ARM64_32: u32 = 0x0200000C;
pub const CPU_TYPE_ARM: u32 = 12;
pub const CPU_TYPE_I386: u32 = 7;

pub const PLATFORM_IOS: u32 = 2;
pub const PLATFORM_IOSSIMULATOR: u32 = 7;

pub const LC_SYMTAB: u32 = 0x2;
pub const LC_DYSYMTAB: u32 = 0xB;
pub const LC_LOAD_DYLIB: u32 = 0xC;
pub const LC_ID_DYLIB: u32 = 0xD;
pub const LC_LOAD_WEAK_DYLIB: u32 = 0x80000018;
pub const LC_SEGMENT_64: u32 = 0x19;
pub const LC_UUID: u32 = 0x1B;
pub const LC_RPATH: u32 = 0x8000001C;
pub const LC_CODE_SIGNATURE: u32 = 0x1D;
pub const LC_REEXPORT_DYLIB: u32 = 0x8000001F;
pub const LC_LAZY_LOAD_DYLIB: u32 = 0x20;
pub const LC_DYLD_INFO: u32 = 0x22;
pub const LC_DYLD_INFO_ONLY: u32 = 0x80000022;
pub const LC_LOAD_UPWARD_DYLIB: u32 = 0x80000023;
pub const LC_VERSION_MIN_MACOSX: u32 = 0x24;
pub const LC_MAIN: u32 = 0x80000028;
pub const LC_DATA_IN_CODE: u32 = 0x29;
pub const LC_SOURCE_VERSION: u32 = 0x2A;
pub const LC_BUILD_VERSION: u32 = 0x32;
pub const LC_DYLD_EXPORTS_TRIE: u32 = 0x80000033;
pub const LC_DYLD_CHAINED_FIXUPS: u32 = 0x80000034;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImportedSymbol {
    pub lib: String,
    pub sym: String,
    pub weak: bool,
}

#[inline]
fn is_dep_cmd(cmd: u32) -> bool {
    matches!(
        cmd,
        LC_LOAD_DYLIB
            | LC_LOAD_WEAK_DYLIB
            | LC_REEXPORT_DYLIB
            | LC_LAZY_LOAD_DYLIB
            | LC_LOAD_UPWARD_DYLIB
    )
}

#[inline]
fn u32_le(data: &[u8], off: usize) -> Result<u32, String> {
    let b: [u8; 4] = data
        .get(off..off + 4)
        .ok_or_else(|| "truncated u32".to_string())?
        .try_into()
        .unwrap();
    Ok(u32::from_le_bytes(b))
}

#[inline]
fn u32_be(data: &[u8], off: usize) -> Result<u32, String> {
    let b: [u8; 4] = data
        .get(off..off + 4)
        .ok_or_else(|| "truncated u32".to_string())?
        .try_into()
        .unwrap();
    Ok(u32::from_be_bytes(b))
}

#[inline]
fn u64_le(data: &[u8], off: usize) -> Result<u64, String> {
    let b: [u8; 8] = data
        .get(off..off + 8)
        .ok_or_else(|| "truncated u64".to_string())?
        .try_into()
        .unwrap();
    Ok(u64::from_le_bytes(b))
}

#[inline]
fn u64_be(data: &[u8], off: usize) -> Result<u64, String> {
    let b: [u8; 8] = data
        .get(off..off + 8)
        .ok_or_else(|| "truncated u64".to_string())?
        .try_into()
        .unwrap();
    Ok(u64::from_be_bytes(b))
}

#[inline]
fn put_u32_le(data: &mut [u8], off: usize, v: u32) {
    data[off..off + 4].copy_from_slice(&v.to_le_bytes());
}

#[inline]
fn put_u64_le(data: &mut [u8], off: usize, v: u64) {
    data[off..off + 8].copy_from_slice(&v.to_le_bytes());
}

fn cstr(buf: &[u8], off: usize) -> String {
    if off >= buf.len() {
        return String::new();
    }
    let slice = &buf[off..];
    let end = slice.iter().position(|&b| b == 0).unwrap_or(slice.len());
    String::from_utf8_lossy(&slice[..end]).into_owned()
}

fn read_uleb128(data: &[u8], mut pos: usize, end: usize) -> Result<(u64, usize), String> {
    let mut val = 0u64;
    let mut shift = 0u32;
    let limit = end.min(data.len());
    while pos < limit {
        let b = data[pos];
        pos += 1;
        val |= ((b & 0x7F) as u64) << shift;
        if (b & 0x80) == 0 {
            return Ok((val, pos));
        }
        shift = shift.saturating_add(7);
        if shift >= 64 {
            return Err("uleb128 overflow".to_string());
        }
    }
    Err("truncated uleb128".to_string())
}

fn read_sleb128(data: &[u8], mut pos: usize, end: usize) -> Result<(i64, usize), String> {
    let mut val = 0i64;
    let mut shift = 0u32;
    let mut b = 0u8;
    let limit = end.min(data.len());
    while pos < limit {
        b = data[pos];
        pos += 1;
        val |= ((b & 0x7F) as i64) << shift;
        shift = shift.saturating_add(7);
        if (b & 0x80) == 0 || shift >= 63 {
            break;
        }
    }
    if (b & 0x40) != 0 && shift < 64 {
        val -= 1i64 << shift;
    }
    Ok((val, pos))
}

fn cpu_name(cputype: u32, cpusubtype: u32) -> String {
    match cputype {
        CPU_TYPE_ARM64 => {
            if (cpusubtype & 0xFF) == 2 {
                "arm64e".to_string()
            } else {
                "arm64".to_string()
            }
        }
        CPU_TYPE_X86_64 => "x86_64".to_string(),
        CPU_TYPE_ARM64_32 => "arm64_32".to_string(),
        CPU_TYPE_ARM => "arm".to_string(),
        CPU_TYPE_I386 => "i386".to_string(),
        _ => format!("0x{cputype:x}"),
    }
}

pub fn read_fat_entries(data: &[u8]) -> Vec<(u32, u32, usize, usize)> {
    if data.len() < 8 {
        return Vec::new();
    }
    let Ok(magic) = u32_be(data, 0) else {
        return Vec::new();
    };
    if magic == FAT_MAGIC {
        let nfat = u32_be(data, 4).unwrap_or(0) as usize;
        if nfat > 32 || 8 + nfat * 20 > data.len() {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(nfat);
        for i in 0..nfat {
            let p = 8 + i * 20;
            let ct = u32_be(data, p).unwrap_or(0);
            let cs = u32_be(data, p + 4).unwrap_or(0);
            let off = u32_be(data, p + 8).unwrap_or(0) as usize;
            let sz = u32_be(data, p + 12).unwrap_or(0) as usize;
            out.push((ct, cs, off, sz));
        }
        return out;
    }
    if magic == FAT_MAGIC_64 {
        let nfat = u32_be(data, 4).unwrap_or(0) as usize;
        if nfat > 32 || 8 + nfat * 32 > data.len() {
            return Vec::new();
        }
        let mut out = Vec::with_capacity(nfat);
        for i in 0..nfat {
            let p = 8 + i * 32;
            let ct = u32_be(data, p).unwrap_or(0);
            let cs = u32_be(data, p + 4).unwrap_or(0);
            let off = u64_be(data, p + 8).unwrap_or(0) as usize;
            let sz = u64_be(data, p + 16).unwrap_or(0) as usize;
            out.push((ct, cs, off, sz));
        }
        return out;
    }
    Vec::new()
}

pub fn slice_bounds(data: &[u8], arch: &str) -> Result<(usize, usize), String> {
    if data.len() < 32 {
        return Err("truncated Mach-O binary".to_string());
    }
    let magic_le = u32_le(data, 0)?;
    if magic_le == MH_MAGIC_64 {
        return Ok((0, data.len()));
    }
    let magic_be = u32_be(data, 0)?;
    if magic_be == FAT_MAGIC || magic_be == FAT_MAGIC_64 {
        let entries = read_fat_entries(data);
        let target_ct = if arch.starts_with("arm64") {
            CPU_TYPE_ARM64
        } else {
            CPU_TYPE_X86_64
        };
        let cands: Vec<_> = entries.into_iter().filter(|e| e.0 == target_ct).collect();
        if cands.is_empty() {
            return Err(format!("no {arch} slice in fat binary"));
        }
        let chosen = cands
            .iter()
            .copied()
            .find(|e| (e.1 & 0xFF) != 2)
            .unwrap_or(cands[0]);
        let (_, _, off, sz) = chosen;
        if off.checked_add(sz).map(|e| e > data.len()).unwrap_or(true) || sz < 32 {
            return Err("truncated fat slice".to_string());
        }
        return Ok((off, sz));
    }
    Err("not a supported Mach-O binary".to_string())
}

#[derive(Clone, Debug)]
struct MachHeader {
    magic: u32,
    cputype: u32,
    cpusubtype: u32,
    filetype: u32,
    ncmds: u32,
    sizeofcmds: u32,
    flags: u32,
    reserved: u32,
}

#[derive(Clone, Debug)]
struct LoadCommand {
    cmd: u32,
    size: usize,
    bytes: Vec<u8>,
}

fn parse_load_commands(data: &[u8], base: usize, length: usize) -> Result<(MachHeader, usize, Vec<LoadCommand>), String> {
    if length < 32 || base + length > data.len() || u32_le(data, base)? != MH_MAGIC_64 {
        return Err("expected a thin little-endian Mach-O 64 binary".to_string());
    }
    let hdr = MachHeader {
        magic: u32_le(data, base)?,
        cputype: u32_le(data, base + 4)?,
        cpusubtype: u32_le(data, base + 8)?,
        filetype: u32_le(data, base + 12)?,
        ncmds: u32_le(data, base + 16)?,
        sizeofcmds: u32_le(data, base + 20)?,
        flags: u32_le(data, base + 24)?,
        reserved: u32_le(data, base + 28)?,
    };
    let cmd_end = base + 32 + hdr.sizeofcmds as usize;
    if cmd_end > base + length {
        return Err("truncated Mach-O load commands".to_string());
    }
    let mut cmds = Vec::with_capacity(hdr.ncmds as usize);
    let mut min_data_off = length;
    let mut pos = base + 32;
    for _ in 0..hdr.ncmds {
        if pos + 8 > cmd_end {
            return Err("truncated Mach-O load command".to_string());
        }
        let cmd = u32_le(data, pos)?;
        let size = u32_le(data, pos + 4)? as usize;
        if size < 8 || pos + size > cmd_end {
            return Err("invalid Mach-O load command size".to_string());
        }
        let raw = data[pos..pos + size].to_vec();
        if cmd == LC_SEGMENT_64 && size >= 72 {
            let segname = raw[8..24].split(|&b| b == 0).next().unwrap_or(&[]);
            let fileoff = u64_le(&raw, 40)? as usize;
            let filesize = u64_le(&raw, 48)? as usize;
            let nsects = u32_le(&raw, 64)? as usize;
            if segname != b"__PAGEZERO" {
                if fileoff > 0 && filesize > 0 {
                    min_data_off = min_data_off.min(fileoff);
                }
                let mut sec_off = 72;
                for _ in 0..nsects {
                    if sec_off + 80 > size {
                        break;
                    }
                    let soff = u32_le(&raw, sec_off + 48)? as usize;
                    if soff > 0 {
                        min_data_off = min_data_off.min(soff);
                    }
                    sec_off += 80;
                }
            }
        }
        cmds.push(LoadCommand { cmd, size, bytes: raw });
        pos += size;
    }
    Ok((hdr, min_data_off, cmds))
}

fn lib_short_name(dep_path: &str) -> String {
    let base = Path::new(dep_path)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(dep_path);
    base.split('.').next().unwrap_or(base).to_string()
}

fn special_or_dep_name(ordinal: i32, dep_names: &[String]) -> String {
    match ordinal {
        0 => "<self>".to_string(),
        -1 => "<main-executable>".to_string(),
        -2 => "<flat-namespace>".to_string(),
        -3 => "<weak-def-coalesce>".to_string(),
        o if o >= 1 && (o as usize) <= dep_names.len() => dep_names[(o - 1) as usize].clone(),
        o => format!("<ordinal:{o}>"),
    }
}

pub fn macho_archs(path: &Path) -> Vec<String> {
    let Ok(mut f) = File::open(path) else {
        return Vec::new();
    };
    let mut hdr = vec![0u8; 640];
    let Ok(n) = f.read(&mut hdr) else {
        return Vec::new();
    };
    hdr.truncate(n);
    if hdr.len() < 16 {
        return Vec::new();
    }
    let magic_le = u32_le(&hdr, 0).unwrap_or(0);
    if magic_le == MH_MAGIC_64 || magic_le == MH_MAGIC_32 {
        let ct = u32_le(&hdr, 4).unwrap_or(0);
        let cs = u32_le(&hdr, 8).unwrap_or(0);
        return vec![cpu_name(ct, cs)];
    }
    let magic_be = u32_be(&hdr, 0).unwrap_or(0);
    if magic_be == FAT_MAGIC || magic_be == FAT_MAGIC_64 {
        let mut archs = Vec::new();
        for (ct, cs, _, _) in read_fat_entries(&hdr) {
            let nm = cpu_name(ct, cs);
            if !archs.contains(&nm) {
                archs.push(nm);
            }
        }
        return archs;
    }
    Vec::new()
}

pub fn is_macho_binary(path: &Path) -> bool {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return false;
    };
    if meta.file_type().is_symlink() || !meta.is_file() {
        return false;
    }
    let pstr = path.to_string_lossy();
    if pstr.contains(".dSYM/") || pstr.contains(".dSYM\\") {
        return false;
    }
    if path
        .file_name()
        .and_then(|s| s.to_str())
        .map(|s| s.starts_with("._"))
        .unwrap_or(false)
    {
        return false;
    }
    let Ok(mut f) = File::open(path) else {
        return false;
    };
    let mut hdr = vec![0u8; 640];
    let Ok(n) = f.read(&mut hdr) else {
        return false;
    };
    hdr.truncate(n);
    if hdr.len() < 16 {
        return false;
    }
    let magic_le = u32_le(&hdr, 0).unwrap_or(0);
    if magic_le == MH_MAGIC_64 {
        let filetype = u32_le(&hdr, 12).unwrap_or(0);
        return matches!(filetype, 2 | 6 | 8);
    }
    let magic_be = u32_be(&hdr, 0).unwrap_or(0);
    if magic_be == FAT_MAGIC || magic_be == FAT_MAGIC_64 {
        for (_, _, off, sz) in read_fat_entries(&hdr) {
            if sz < 16 {
                continue;
            }
            if f.seek(SeekFrom::Start(off as u64)).is_err() {
                continue;
            }
            let mut sh = [0u8; 16];
            if f.read_exact(&mut sh).is_err() {
                continue;
            }
            let sm = u32_le(&sh, 0).unwrap_or(0);
            if sm == MH_MAGIC_64 || sm == MH_MAGIC_32 {
                let ft = u32_le(&sh, 12).unwrap_or(0);
                if matches!(ft, 2 | 6 | 8) {
                    return true;
                }
            }
        }
    }
    false
}

pub fn thin_to_arm64(path: &Path) -> Result<bool, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    if data.len() < 32 {
        return Err(format!("truncated Mach-O: {}", path.display()));
    }
    if u32_le(&data, 0)? == MH_MAGIC_64 {
        let ct = u32_le(&data, 4)?;
        if ct != CPU_TYPE_ARM64 {
            return Err(format!("expected arm64 Mach-O, got 0x{ct:x}: {}", path.display()));
        }
        return Ok(false);
    }
    let (off, sz) = slice_bounds(&data, "arm64")?;
    fs::write(path, &data[off..off + sz]).map_err(|e| format!("write {}: {e}", path.display()))?;
    Ok(true)
}

pub fn pack_version(maj: u32, min: u32, pat: u32) -> u32 {
    ((maj & 0xFFFF) << 16) | ((min & 0xFF) << 8) | (pat & 0xFF)
}

pub fn set_build_version_ios(
    path: &Path,
    minos: (u32, u32, u32),
    sdk: (u32, u32, u32),
    platform: u32,
) -> Result<(), String> {
    let mut data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (hdr, min_data_off, cmds) = parse_load_commands(&data, 0, data.len())?;
    let minos_v = pack_version(minos.0, minos.1, minos.2);
    let sdk_v = pack_version(sdk.0, sdk.1, sdk.2);

    let mut new_cmds: Vec<Vec<u8>> = Vec::with_capacity(cmds.len() + 1);
    let mut replaced = false;
    for c in cmds {
        if c.cmd == LC_BUILD_VERSION && c.size >= 24 {
            let mut cb = c.bytes;
            put_u32_le(&mut cb, 8, platform);
            put_u32_le(&mut cb, 12, minos_v);
            put_u32_le(&mut cb, 16, sdk_v);
            replaced = true;
            new_cmds.push(cb);
        } else if c.cmd == LC_VERSION_MIN_MACOSX && !replaced {
            let mut cb = vec![0u8; 24];
            put_u32_le(&mut cb, 0, LC_BUILD_VERSION);
            put_u32_le(&mut cb, 4, 24);
            put_u32_le(&mut cb, 8, platform);
            put_u32_le(&mut cb, 12, minos_v);
            put_u32_le(&mut cb, 16, sdk_v);
            replaced = true;
            new_cmds.push(cb);
        } else {
            new_cmds.push(c.bytes);
        }
    }
    if !replaced {
        let mut cb = vec![0u8; 24];
        put_u32_le(&mut cb, 0, LC_BUILD_VERSION);
        put_u32_le(&mut cb, 4, 24);
        put_u32_le(&mut cb, 8, platform);
        put_u32_le(&mut cb, 12, minos_v);
        put_u32_le(&mut cb, 16, sdk_v);
        new_cmds.push(cb);
    }

    let blob_len: usize = new_cmds.iter().map(|c| c.len()).sum();
    let new_end = 32 + blob_len;
    if new_end > min_data_off {
        return Err(format!(
            "insufficient header padding for LC_BUILD_VERSION in {}: need {new_end}, data at {min_data_off}",
            path.display()
        ));
    }
    let old_end = 32 + hdr.sizeofcmds as usize;
    let clear_end = old_end.max(new_end);
    put_u32_le(&mut data, 16, new_cmds.len() as u32);
    put_u32_le(&mut data, 20, blob_len as u32);
    data[32..clear_end].fill(0);
    let mut cur = 32;
    for c in new_cmds {
        data[cur..cur + c.len()].copy_from_slice(&c);
        cur += c.len();
    }
    fs::write(path, &data).map_err(|e| format!("write {}: {e}", path.display()))
}

pub fn get_dependents(path: &Path) -> Result<Vec<String>, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (base, sz) = slice_bounds(&data, "arm64")?;
    let (_, _, cmds) = parse_load_commands(&data, base, sz)?;
    let mut deps = Vec::new();
    for c in cmds {
        if is_dep_cmd(c.cmd) && c.size >= 24 {
            let name_off = u32_le(&c.bytes, 8)? as usize;
            let s = cstr(&c.bytes, name_off);
            if !s.is_empty() {
                deps.push(s);
            }
        }
    }
    Ok(deps)
}

pub fn get_rpaths(path: &Path) -> Result<Vec<String>, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (base, sz) = slice_bounds(&data, "arm64")?;
    let (_, _, cmds) = parse_load_commands(&data, base, sz)?;
    let mut out = Vec::new();
    for c in cmds {
        if c.cmd == LC_RPATH && c.size >= 12 {
            let poff = u32_le(&c.bytes, 8)? as usize;
            let s = cstr(&c.bytes, poff);
            if !s.is_empty() {
                out.push(s);
            }
        }
    }
    Ok(out)
}

pub fn get_install_name(path: &Path) -> Result<Option<String>, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (base, sz) = slice_bounds(&data, "arm64")?;
    let (_, _, cmds) = parse_load_commands(&data, base, sz)?;
    for c in cmds {
        if c.cmd == LC_ID_DYLIB && c.size >= 24 {
            let name_off = u32_le(&c.bytes, 8)? as usize;
            return Ok(Some(cstr(&c.bytes, name_off)));
        }
    }
    Ok(None)
}

pub fn pack_dylib_cmd(cmd: u32, path_str: &str, ts: u32, cur_ver: u32, compat_ver: u32) -> Vec<u8> {
    let raw = path_str.as_bytes();
    let size = (24 + raw.len() + 1 + 7) / 8 * 8;
    let mut out = vec![0u8; size];
    put_u32_le(&mut out, 0, cmd);
    put_u32_le(&mut out, 4, size as u32);
    put_u32_le(&mut out, 8, 24);
    put_u32_le(&mut out, 12, ts);
    put_u32_le(&mut out, 16, cur_ver);
    put_u32_le(&mut out, 20, compat_ver);
    out[24..24 + raw.len()].copy_from_slice(raw);
    out
}

pub fn pack_rpath_cmd(path_str: &str) -> Vec<u8> {
    let raw = path_str.as_bytes();
    let size = (12 + raw.len() + 1 + 7) / 8 * 8;
    let mut out = vec![0u8; size];
    put_u32_le(&mut out, 0, LC_RPATH);
    put_u32_le(&mut out, 4, size as u32);
    put_u32_le(&mut out, 8, 12);
    out[12..12 + raw.len()].copy_from_slice(raw);
    out
}

pub fn rewrite_load_commands(
    path: &Path,
    change_deps: &HashMap<String, String>,
    change_rpaths: &HashMap<String, String>,
    add_rpaths: &[String],
    new_id: Option<&str>,
    strip_codesign: bool,
) -> Result<bool, String> {
    let mut data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (hdr, min_data_off, cmds) = parse_load_commands(&data, 0, data.len())?;

    let mut new_cmds: Vec<Vec<u8>> = Vec::with_capacity(cmds.len() + add_rpaths.len());
    let mut seen_rpaths = HashSet::new();
    let mut sig_dataoff: Option<usize> = None;
    let mut linkedit_idx: Option<usize> = None;
    let mut linkedit_fileoff: usize = 0;
    let mut changed = false;

    for c in cmds {
        if strip_codesign && c.cmd == LC_CODE_SIGNATURE && c.size >= 16 {
            sig_dataoff = Some(u32_le(&c.bytes, 8)? as usize);
            changed = true;
            continue;
        }
        if is_dep_cmd(c.cmd) && c.size >= 24 {
            let name_off = u32_le(&c.bytes, 8)? as usize;
            let ts = u32_le(&c.bytes, 12)?;
            let cv = u32_le(&c.bytes, 16)?;
            let cmpv = u32_le(&c.bytes, 20)?;
            let old_dep = cstr(&c.bytes, name_off);
            if let Some(new_dep) = change_deps.get(&old_dep) {
                if new_dep != &old_dep {
                    new_cmds.push(pack_dylib_cmd(c.cmd, new_dep, ts, cv, cmpv));
                    changed = true;
                    continue;
                }
            }
            new_cmds.push(c.bytes);
        } else if c.cmd == LC_ID_DYLIB && c.size >= 24 {
            let name_off = u32_le(&c.bytes, 8)? as usize;
            let ts = u32_le(&c.bytes, 12)?;
            let cv = u32_le(&c.bytes, 16)?;
            let cmpv = u32_le(&c.bytes, 20)?;
            let old_id = cstr(&c.bytes, name_off);
            if let Some(nid) = new_id {
                if nid != old_id {
                    new_cmds.push(pack_dylib_cmd(LC_ID_DYLIB, nid, ts, cv, cmpv));
                    changed = true;
                    continue;
                }
            }
            new_cmds.push(c.bytes);
        } else if c.cmd == LC_RPATH && c.size >= 12 {
            let poff = u32_le(&c.bytes, 8)? as usize;
            let old_rp = cstr(&c.bytes, poff);
            let target_rp = change_rpaths.get(&old_rp).cloned().unwrap_or_else(|| old_rp.clone());
            if target_rp != old_rp {
                changed = true;
            }
            if seen_rpaths.insert(target_rp.clone()) {
                if target_rp != old_rp {
                    new_cmds.push(pack_rpath_cmd(&target_rp));
                } else {
                    new_cmds.push(c.bytes);
                }
            } else {
                changed = true;
            }
        } else {
            if c.cmd == LC_SEGMENT_64 && c.size >= 72 {
                let seg = c.bytes[8..24].split(|&b| b == 0).next().unwrap_or(&[]);
                if seg == b"__LINKEDIT" {
                    linkedit_idx = Some(new_cmds.len());
                    linkedit_fileoff = u64_le(&c.bytes, 40)? as usize;
                }
            }
            new_cmds.push(c.bytes);
        }
    }

    for rp in add_rpaths {
        if seen_rpaths.insert(rp.clone()) {
            new_cmds.push(pack_rpath_cmd(rp));
            changed = true;
        }
    }

    if let Some(nid) = new_id {
        let has_id = new_cmds
            .iter()
            .any(|x| u32_le(x, 0).unwrap_or(0) == LC_ID_DYLIB);
        if !has_id && hdr.filetype == 6 {
            new_cmds.push(pack_dylib_cmd(LC_ID_DYLIB, nid, 2, 0x10000, 0x10000));
            changed = true;
        }
    }

    if !changed {
        return Ok(false);
    }

    if let (Some(sig_off), Some(le_idx)) = (sig_dataoff, linkedit_idx) {
        if linkedit_fileoff <= sig_off && sig_off <= data.len() {
            data.truncate(sig_off);
            let new_le_filesz = sig_off - linkedit_fileoff;
            let new_le_vmsz = (((new_le_filesz + 0x3FFF) / 0x4000) * 0x4000).max(0x4000);
            let le_cmd = &mut new_cmds[le_idx];
            put_u64_le(le_cmd, 32, new_le_vmsz as u64);
            put_u64_le(le_cmd, 40, linkedit_fileoff as u64);
            put_u64_le(le_cmd, 48, new_le_filesz as u64);
        }
    }

    let reserve = if strip_codesign { 16 } else { 0 };
    let mut blob_len: usize = new_cmds.iter().map(|x| x.len()).sum();
    if 32 + blob_len + reserve > min_data_off {
        for drop_cmd in [LC_SOURCE_VERSION, LC_DATA_IN_CODE] {
            if 32 + blob_len + reserve <= min_data_off {
                break;
            }
            new_cmds.retain(|x| u32_le(x, 0).unwrap_or(0) != drop_cmd);
            blob_len = new_cmds.iter().map(|x| x.len()).sum();
        }
    }

    let new_end = 32 + blob_len;
    if new_end > min_data_off {
        return Err(format!(
            "insufficient header padding in {}: need {new_end}, data at {min_data_off}",
            path.display()
        ));
    }

    let old_end = 32 + hdr.sizeofcmds as usize;
    let clear_end = old_end.max(new_end);
    put_u32_le(&mut data, 16, new_cmds.len() as u32);
    put_u32_le(&mut data, 20, blob_len as u32);
    data[32..clear_end].fill(0);
    let mut cur = 32;
    for c in new_cmds {
        data[cur..cur + c.len()].copy_from_slice(&c);
        cur += c.len();
    }
    fs::write(path, &data).map_err(|e| format!("write {}: {e}", path.display()))?;
    Ok(true)
}

fn parse_bind_opcodes(
    data: &[u8],
    start: usize,
    size: usize,
    dep_names: &[String],
    is_lazy: bool,
    force_weak: bool,
) -> Result<Vec<(String, String, bool)>, String> {
    if size == 0 || start >= data.len() {
        return Ok(Vec::new());
    }
    let mut pos = start;
    let end = data.len().min(start + size);
    let mut lib_ordinal: i32 = 0;
    let mut sym = String::new();
    let mut sym_flags: u8 = 0;
    let mut threaded = Vec::new();
    let mut use_threaded = false;
    let mut out = Vec::new();

    while pos < end {
        let op = data[pos];
        pos += 1;
        let kind = op & 0xF0;
        let imm = op & 0x0F;
        match kind {
            0x00 => {
                if !is_lazy {
                    break;
                }
            }
            0x10 => lib_ordinal = imm as i32,
            0x20 => {
                let (v, np) = read_uleb128(data, pos, end)?;
                lib_ordinal = v as i32;
                pos = np;
            }
            0x30 => {
                lib_ordinal = if imm != 0 { (imm as i32) - 16 } else { 0 };
            }
            0x40 => {
                sym_flags = imm;
                let slice = &data[pos..end];
                let rel_z = slice.iter().position(|&b| b == 0).unwrap_or(slice.len());
                sym = String::from_utf8_lossy(&slice[..rel_z]).into_owned();
                pos = end.min(pos + rel_z + 1);
            }
            0x50 => {}
            0x60 => {
                let (_, np) = read_sleb128(data, pos, end)?;
                pos = np;
            }
            0x70 | 0x80 => {
                let (_, np) = read_uleb128(data, pos, end)?;
                pos = np;
            }
            0x90 => {
                let weak = force_weak || (sym_flags & 0x1) != 0;
                let lib = if force_weak {
                    "<weak-def-coalesce>".to_string()
                } else {
                    special_or_dep_name(lib_ordinal, dep_names)
                };
                let rec = (lib, sym.clone(), weak);
                if use_threaded {
                    threaded.push(rec);
                } else {
                    out.push(rec);
                }
            }
            0xA0 => {
                let weak = force_weak || (sym_flags & 0x1) != 0;
                let lib = if force_weak {
                    "<weak-def-coalesce>".to_string()
                } else {
                    special_or_dep_name(lib_ordinal, dep_names)
                };
                out.push((lib, sym.clone(), weak));
                let (_, np) = read_uleb128(data, pos, end)?;
                pos = np;
            }
            0xB0 => {
                let weak = force_weak || (sym_flags & 0x1) != 0;
                let lib = if force_weak {
                    "<weak-def-coalesce>".to_string()
                } else {
                    special_or_dep_name(lib_ordinal, dep_names)
                };
                out.push((lib, sym.clone(), weak));
            }
            0xC0 => {
                let weak = force_weak || (sym_flags & 0x1) != 0;
                let lib = if force_weak {
                    "<weak-def-coalesce>".to_string()
                } else {
                    special_or_dep_name(lib_ordinal, dep_names)
                };
                out.push((lib, sym.clone(), weak));
                let (_, np) = read_uleb128(data, pos, end)?;
                let (_, np2) = read_uleb128(data, np, end)?;
                pos = np2;
            }
            0xD0 => {
                if imm == 0 {
                    let (_, np) = read_uleb128(data, pos, end)?;
                    pos = np;
                    use_threaded = true;
                } else if imm == 1 {
                    out.extend(threaded.iter().cloned());
                }
            }
            _ => {}
        }
    }
    if !threaded.is_empty() && out.is_empty() {
        out.extend(threaded);
    }
    Ok(out)
}

pub fn get_imports(path: &Path) -> Result<Vec<ImportedSymbol>, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (base, sz) = slice_bounds(&data, "arm64")?;
    let (_, _, cmds) = parse_load_commands(&data, base, sz)?;

    let mut dep_names = Vec::new();
    let mut chained_fixups: Option<(u32, u32)> = None;
    let mut dyld_info: Option<[u32; 10]> = None;
    let mut symtab_cmd: Option<[u32; 4]> = None;

    for c in cmds {
        if is_dep_cmd(c.cmd) && c.size >= 24 {
            let noff = u32_le(&c.bytes, 8)? as usize;
            dep_names.push(lib_short_name(&cstr(&c.bytes, noff)));
        } else if c.cmd == LC_DYLD_CHAINED_FIXUPS && c.size >= 16 {
            chained_fixups = Some((u32_le(&c.bytes, 8)?, u32_le(&c.bytes, 12)?));
        } else if (c.cmd == LC_DYLD_INFO || c.cmd == LC_DYLD_INFO_ONLY) && c.size >= 48 {
            let mut vals = [0u32; 10];
            for i in 0..10 {
                vals[i] = u32_le(&c.bytes, 8 + i * 4)?;
            }
            dyld_info = Some(vals);
        } else if c.cmd == LC_SYMTAB && c.size >= 24 {
            symtab_cmd = Some([
                u32_le(&c.bytes, 8)?,
                u32_le(&c.bytes, 12)?,
                u32_le(&c.bytes, 16)?,
                u32_le(&c.bytes, 20)?,
            ]);
        }
    }

    let mut results = Vec::new();
    let mut seen = HashSet::new();
    let mut add = |lib: String, sym: String, weak: bool| {
        if sym.is_empty() {
            return;
        }
        let key = (lib.clone(), sym.clone());
        if seen.insert(key) {
            results.push(ImportedSymbol { lib, sym, weak });
        }
    };

    if let Some((cf_off, cf_sz)) = chained_fixups {
        if cf_sz >= 28 {
            let abs_off = base + cf_off as usize;
            if abs_off + 28 <= data.len() {
                let imports_off = u32_le(&data, abs_off + 8)? as usize;
                let syms_off = u32_le(&data, abs_off + 12)? as usize;
                let imports_count = u32_le(&data, abs_off + 16)? as usize;
                let imports_fmt = u32_le(&data, abs_off + 20)?;
                let syms_fmt = u32_le(&data, abs_off + 24)?;
                if syms_fmt == 0 {
                    let sym_pool_base = abs_off + syms_off;
                    let imp_base = abs_off + imports_off;
                    for i in 0..imports_count {
                        let (lib_ord, weak, noff) = match imports_fmt {
                            1 => {
                                let w = u32_le(&data, imp_base + i * 4)?;
                                let lo = ((w & 0xFF) as u8) as i8 as i32;
                                (lo, ((w >> 8) & 1) != 0, ((w >> 9) & 0x7FFFFF) as usize)
                            }
                            2 => {
                                let w = u32_le(&data, imp_base + i * 8)?;
                                let lo = ((w & 0xFF) as u8) as i8 as i32;
                                (lo, ((w >> 8) & 1) != 0, ((w >> 9) & 0x7FFFFF) as usize)
                            }
                            3 => {
                                let w = u64_le(&data, imp_base + i * 16)?;
                                let lo = ((w & 0xFFFF) as u16) as i16 as i32;
                                (lo, ((w >> 16) & 1) != 0, ((w >> 32) & 0xFFFFFFFF) as usize)
                            }
                            _ => break,
                        };
                        let s = cstr(&data, sym_pool_base + noff);
                        add(special_or_dep_name(lib_ord, &dep_names), s, weak);
                    }
                }
            }
        }
    }

    if let Some(di) = dyld_info {
        let [_, _, bind_off, bind_sz, weak_off, weak_sz, lazy_off, lazy_sz, _, _] = di;
        for (l, s, w) in parse_bind_opcodes(&data, base + bind_off as usize, bind_sz as usize, &dep_names, false, false)? {
            add(l, s, w);
        }
        for (l, s, w) in parse_bind_opcodes(&data, base + lazy_off as usize, lazy_sz as usize, &dep_names, true, false)? {
            add(l, s, w);
        }
        for (l, s, w) in parse_bind_opcodes(&data, base + weak_off as usize, weak_sz as usize, &dep_names, false, true)? {
            add(l, s, w);
        }
    }

    if chained_fixups.is_none() {
        if let Some([symoff, nsyms, stroff, strsize]) = symtab_cmd {
            let abs_sym = base + symoff as usize;
            let abs_str = base + stroff as usize;
            let end_str = data.len().min(abs_str + strsize as usize);
            let pool = &data[abs_str.min(data.len())..end_str];
            for i in 0..nsyms as usize {
                let ep = abs_sym + i * 16;
                if ep + 16 > data.len() {
                    break;
                }
                let strx = u32_le(&data, ep)? as usize;
                let n_type = data[ep + 4];
                let n_desc = u16::from_le_bytes([data[ep + 6], data[ep + 7]]);
                if (n_type & 0xE0) == 0 && (n_type & 0x0E) == 0 && (n_type & 0x01) != 0 {
                    let raw_ord = (n_desc >> 8) & 0xFF;
                    let lib = match raw_ord {
                        0xFE => "<flat-namespace>".to_string(),
                        0xFF => "<self>".to_string(),
                        o => special_or_dep_name(o as i32, &dep_names),
                    };
                    let weak = (n_desc & 0x0040) != 0;
                    add(lib, cstr(pool, strx), weak);
                }
            }
        }
    }

    Ok(results)
}

fn walk_export_trie(data: &[u8], start: usize, size: usize) -> HashSet<String> {
    let mut exports = HashSet::new();
    if size == 0 || start >= data.len() {
        return exports;
    }
    let end = data.len().min(start + size);
    let mut stack = vec![(start, String::new())];
    let mut visited = HashSet::new();

    while let Some((node_off, prefix)) = stack.pop() {
        if node_off >= end || !visited.insert(node_off) {
            continue;
        }
        let Ok((term_size, mut pos)) = read_uleb128(data, node_off, end) else {
            continue;
        };
        if term_size != 0 {
            if !prefix.is_empty() {
                exports.insert(prefix.clone());
            }
            pos = pos.saturating_add(term_size as usize);
        }
        if pos >= end {
            continue;
        }
        let child_count = data[pos];
        pos += 1;
        for _ in 0..child_count {
            let slice = &data[pos..end];
            let Some(z) = slice.iter().position(|&b| b == 0) else {
                break;
            };
            let edge = String::from_utf8_lossy(&slice[..z]).into_owned();
            pos += z + 1;
            let Ok((child_rel, np)) = read_uleb128(data, pos, end) else {
                break;
            };
            pos = np;
            stack.push((start + child_rel as usize, format!("{prefix}{edge}")));
        }
    }
    exports
}

pub fn get_exported_symbols(path: &Path) -> Result<HashSet<String>, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (base, sz) = slice_bounds(&data, "arm64")?;
    let (_, _, cmds) = parse_load_commands(&data, base, sz)?;

    let mut exports = HashSet::new();
    let mut symtab_cmd: Option<[u32; 4]> = None;
    let mut export_loc: Option<(u32, u32)> = None;

    for c in cmds {
        if c.cmd == LC_SYMTAB && c.size >= 24 {
            symtab_cmd = Some([
                u32_le(&c.bytes, 8)?,
                u32_le(&c.bytes, 12)?,
                u32_le(&c.bytes, 16)?,
                u32_le(&c.bytes, 20)?,
            ]);
        } else if c.cmd == LC_DYLD_EXPORTS_TRIE && c.size >= 16 {
            export_loc = Some((u32_le(&c.bytes, 8)?, u32_le(&c.bytes, 12)?));
        } else if (c.cmd == LC_DYLD_INFO || c.cmd == LC_DYLD_INFO_ONLY) && c.size >= 48 {
            let e_sz = u32_le(&c.bytes, 8 + 9 * 4)?;
            if e_sz > 0 {
                let e_off = u32_le(&c.bytes, 8 + 8 * 4)?;
                export_loc = Some((e_off, e_sz));
            }
        }
    }

    if let Some([symoff, nsyms, stroff, strsize]) = symtab_cmd {
        let abs_sym = base + symoff as usize;
        let abs_str = base + stroff as usize;
        let end_str = data.len().min(abs_str + strsize as usize);
        let pool = &data[abs_str.min(data.len())..end_str];
        for i in 0..nsyms as usize {
            let ep = abs_sym + i * 16;
            if ep + 16 > data.len() {
                break;
            }
            let strx = u32_le(&data, ep)? as usize;
            let n_type = data[ep + 4];
            let n_desc = u16::from_le_bytes([data[ep + 6], data[ep + 7]]);
            if (n_type & 0xE0) == 0 && (n_type & 0x01) != 0 && (n_type & 0x0E) != 0 && (n_desc & 0x0010) == 0 {
                let s = cstr(pool, strx);
                if !s.is_empty() {
                    exports.insert(s);
                }
            }
        }
    }

    if let Some((e_off, e_sz)) = export_loc {
        if e_sz > 0 {
            exports.extend(walk_export_trie(&data, base + e_off as usize, e_sz as usize));
        }
    }
    Ok(exports)
}

pub fn get_indirect_stubs(path: &Path) -> Result<HashMap<u64, String>, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (base, sz) = slice_bounds(&data, "arm64")?;
    let (_, _, cmds) = parse_load_commands(&data, base, sz)?;

    let mut symtab_cmd: Option<[u32; 4]> = None;
    let mut dysymtab_cmd: Option<(u32, u32)> = None;
    let mut stub_sections = Vec::new();

    for c in cmds {
        if c.cmd == LC_SYMTAB && c.size >= 24 {
            symtab_cmd = Some([
                u32_le(&c.bytes, 8)?,
                u32_le(&c.bytes, 12)?,
                u32_le(&c.bytes, 16)?,
                u32_le(&c.bytes, 20)?,
            ]);
        } else if c.cmd == LC_DYSYMTAB && c.size >= 80 {
            dysymtab_cmd = Some((u32_le(&c.bytes, 56)?, u32_le(&c.bytes, 60)?));
        } else if c.cmd == LC_SEGMENT_64 && c.size >= 72 {
            let seg = c.bytes[8..24].split(|&b| b == 0).next().unwrap_or(&[]);
            if seg != b"__TEXT" {
                continue;
            }
            let nsects = u32_le(&c.bytes, 64)? as usize;
            let mut soff = 72;
            for _ in 0..nsects {
                if soff + 80 > c.size {
                    break;
                }
                let sec_addr = u64_le(&c.bytes, soff + 32)?;
                let sec_size = u64_le(&c.bytes, soff + 40)?;
                let flags = u32_le(&c.bytes, soff + 64)?;
                let res1 = u32_le(&c.bytes, soff + 68)?;
                let res2 = u32_le(&c.bytes, soff + 72)?;
                if (flags & 0xFF) == 0x8 {
                    stub_sections.push((sec_addr, sec_size, res1, res2));
                }
                soff += 80;
            }
        }
    }

    let (Some([symoff, nsyms, stroff, strsize]), Some((indirectsymoff, nindirectsyms))) =
        (symtab_cmd, dysymtab_cmd)
    else {
        return Ok(HashMap::new());
    };
    if stub_sections.is_empty() {
        return Ok(HashMap::new());
    }

    let abs_sym = base + symoff as usize;
    let abs_ind = base + indirectsymoff as usize;
    let abs_str = base + stroff as usize;
    let pool = &data[abs_str.min(data.len())..data.len().min(abs_str + strsize as usize)];

    let mut out = HashMap::new();
    for (sec_addr, sec_size, res1, res2) in stub_sections {
        let stride = if res2 == 0 { 12u64 } else { res2 as u64 };
        if sec_size == 0 {
            continue;
        }
        let count = sec_size / stride;
        for i in 0..count {
            let ind_idx = res1 as u64 + i;
            if ind_idx >= nindirectsyms as u64 {
                break;
            }
            let sym_idx = u32_le(&data, abs_ind + (ind_idx as usize) * 4)?;
            if sym_idx >= nsyms {
                continue;
            }
            let strx = u32_le(&data, abs_sym + (sym_idx as usize) * 16)? as usize;
            let name = cstr(pool, strx);
            if !name.is_empty() {
                out.insert(sec_addr + i * stride, name);
            }
        }
    }
    Ok(out)
}

pub fn get_defined_text_symbols(path: &Path) -> Result<HashMap<String, u64>, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (base, sz) = slice_bounds(&data, "arm64")?;
    let (_, _, cmds) = parse_load_commands(&data, base, sz)?;

    let mut symtab_cmd: Option<[u32; 4]> = None;
    let mut text_sect_indices = HashSet::new();
    let mut sec_index = 0usize;

    for c in cmds {
        if c.cmd == LC_SYMTAB && c.size >= 24 {
            symtab_cmd = Some([
                u32_le(&c.bytes, 8)?,
                u32_le(&c.bytes, 12)?,
                u32_le(&c.bytes, 16)?,
                u32_le(&c.bytes, 20)?,
            ]);
        } else if c.cmd == LC_SEGMENT_64 && c.size >= 72 {
            let seg = c.bytes[8..24].split(|&b| b == 0).next().unwrap_or(&[]);
            let nsects = u32_le(&c.bytes, 64)? as usize;
            for _ in 0..nsects {
                sec_index += 1;
                if seg == b"__TEXT" {
                    text_sect_indices.insert(sec_index);
                }
            }
        }
    }

    let Some([symoff, nsyms, stroff, strsize]) = symtab_cmd else {
        return Ok(HashMap::new());
    };
    let abs_sym = base + symoff as usize;
    let abs_str = base + stroff as usize;
    let pool = &data[abs_str.min(data.len())..data.len().min(abs_str + strsize as usize)];

    let mut out = HashMap::new();
    for i in 0..nsyms as usize {
        let ep = abs_sym + i * 16;
        if ep + 16 > data.len() {
            break;
        }
        let strx = u32_le(&data, ep)? as usize;
        let n_type = data[ep + 4];
        let n_sect = data[ep + 5] as usize;
        let n_value = u64_le(&data, ep + 8)?;
        if (n_type & 0xE0) == 0 && (n_type & 0x0E) == 0x0E && text_sect_indices.contains(&n_sect) {
            let name = cstr(pool, strx);
            if !name.is_empty() {
                out.insert(name, n_value);
            }
        }
    }
    Ok(out)
}

pub fn parse_macho_text(path: &Path) -> Result<(u64, u64, Vec<u8>), String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    let (base, sz) = slice_bounds(&data, "arm64")?;
    let (_, _, cmds) = parse_load_commands(&data, base, sz)?;

    let mut text_vmaddr: Option<u64> = None;
    let mut text_sec_addr: Option<u64> = None;
    let mut text_sec_off: Option<usize> = None;
    let mut text_sec_size = 0usize;

    for c in cmds {
        if c.cmd == LC_SEGMENT_64 && c.size >= 72 {
            let seg = c.bytes[8..24].split(|&b| b == 0).next().unwrap_or(&[]);
            let vmaddr = u64_le(&c.bytes, 24)?;
            let nsects = u32_le(&c.bytes, 64)? as usize;
            if seg == b"__TEXT" {
                text_vmaddr = Some(vmaddr);
            }
            let mut soff = 72;
            for _ in 0..nsects {
                if soff + 80 > c.size {
                    break;
                }
                let sectname = c.bytes[soff..soff + 16].split(|&b| b == 0).next().unwrap_or(&[]);
                let ssegname = c.bytes[soff + 16..soff + 32].split(|&b| b == 0).next().unwrap_or(&[]);
                if ssegname == b"__TEXT" && sectname == b"__text" {
                    text_sec_addr = Some(u64_le(&c.bytes, soff + 32)?);
                    text_sec_size = u64_le(&c.bytes, soff + 40)? as usize;
                    text_sec_off = Some(base + u32_le(&c.bytes, soff + 48)? as usize);
                }
                soff += 80;
            }
        }
    }

    let (Some(tvm), Some(tsa), Some(tso)) = (text_vmaddr, text_sec_addr, text_sec_off) else {
        return Err(format!("Missing __TEXT,__text in {}", path.display()));
    };
    let end = (tso + text_sec_size).min(data.len());
    Ok((tvm, tsa, data[tso..end].to_vec()))
}

pub fn align_string_pool(path: &Path) -> Result<bool, String> {
    let mut data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    if data.len() < 32 || &data[0..4] != b"\xcf\xfa\xed\xfe" {
        return Err("expected a thin little-endian Mach-O 64 binary".to_string());
    }
    let ncmds = u32_le(&data, 16)? as usize;
    let sizeofcmds = u32_le(&data, 20)? as usize;
    let end = 32 + sizeofcmds;
    if end > data.len() {
        return Err("truncated Mach-O load commands".to_string());
    }
    let mut symtab: Option<usize> = None;
    let mut signature: Option<usize> = None;
    let mut linkedit: Option<(usize, usize)> = None;
    let mut offset = 32usize;
    for _ in 0..ncmds {
        if offset + 8 > end {
            return Err("truncated Mach-O load command".to_string());
        }
        let cmd = u32_le(&data, offset)?;
        let size = u32_le(&data, offset + 4)? as usize;
        let minimum = match cmd {
            LC_SYMTAB => 24,
            LC_CODE_SIGNATURE => 16,
            LC_SEGMENT_64 => 72,
            _ => 8,
        };
        if size < minimum || offset + size > end {
            return Err("invalid Mach-O load command size".to_string());
        }
        if cmd == LC_SYMTAB {
            symtab = Some(offset);
        } else if cmd == LC_CODE_SIGNATURE {
            signature = Some(u32_le(&data, offset + 8)? as usize);
        } else if cmd == LC_SEGMENT_64 {
            let seg = data[offset + 8..offset + 24].split(|&b| b == 0).next().unwrap_or(&[]);
            if seg == b"__LINKEDIT" {
                linkedit = Some((u64_le(&data, offset + 40)? as usize, u64_le(&data, offset + 48)? as usize));
            }
        }
        offset += size;
    }
    let Some(st_off) = symtab else {
        return Ok(false);
    };
    let stroff = u32_le(&data, st_off + 16)? as usize;
    let strsize = u32_le(&data, st_off + 20)? as usize;
    let padding = (8 - (stroff % 8)) % 8;
    if strsize == 0 || padding == 0 {
        return Ok(false);
    }
    let pool_end = stroff + strsize;
    let boundary = signature.unwrap_or(data.len());
    let Some((le_off, le_sz)) = linkedit else {
        return Err(format!("cannot align string pool (no LINKEDIT): {}", path.display()));
    };
    let aligned_pool_end = ((pool_end + 7) / 8) * 8;
    if stroff < end.max(le_off)
        || boundary > data.len().min(le_off + le_sz)
        || boundary != aligned_pool_end
        || pool_end + padding > boundary
        || data[pool_end..boundary].iter().any(|&b| b != 0)
    {
        return Err(format!("cannot align string pool using trailing padding: {}", path.display()));
    }
    data.copy_within(stroff..pool_end, stroff + padding);
    data[stroff..stroff + padding].fill(0);
    put_u32_le(&mut data, st_off + 16, (stroff + padding) as u32);
    fs::write(path, &data).map_err(|e| format!("write {}: {e}", path.display()))?;
    Ok(true)
}

pub fn convert_execute_to_dylib(path: &Path, install_name: &str) -> Result<u64, String> {
    let mut data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    if data.len() < 32 || &data[0..4] != b"\xcf\xfa\xed\xfe" {
        return Err("expected a thin little-endian Mach-O 64 binary".to_string());
    }
    let magic = u32_le(&data, 0)?;
    let cputype = u32_le(&data, 4)?;
    let cpusubtype = u32_le(&data, 8)?;
    let filetype = u32_le(&data, 12)?;
    let ncmds = u32_le(&data, 16)? as usize;
    let sizeofcmds = u32_le(&data, 20)? as usize;
    let flags = u32_le(&data, 24)?;
    let reserved = u32_le(&data, 28)?;
    if filetype != 2 {
        return Err(format!("expected MH_EXECUTE (2), got filetype {filetype}"));
    }
    let old_end = 32 + sizeofcmds;
    if old_end > data.len() {
        return Err("truncated Mach-O load commands".to_string());
    }

    let mut new_cmds: Vec<Vec<u8>> = Vec::with_capacity(ncmds + 1);
    let mut entryoff: Option<u64> = None;
    let mut min_data_off = data.len();
    let mut offset = 32usize;

    for _ in 0..ncmds {
        if offset + 8 > old_end {
            return Err("truncated Mach-O load command".to_string());
        }
        let cmd = u32_le(&data, offset)?;
        let size = u32_le(&data, offset + 4)? as usize;
        if size < 8 || offset + size > old_end {
            return Err("invalid Mach-O load command size".to_string());
        }
        let mut cb = data[offset..offset + size].to_vec();
        offset += size;

        if cmd == LC_SEGMENT_64 {
            if size < 72 {
                return Err("truncated LC_SEGMENT_64".to_string());
            }
            let seg = cb[8..24].split(|&b| b == 0).next().unwrap_or(&[]);
            let fileoff = u64_le(&cb, 40)? as usize;
            let filesize = u64_le(&cb, 48)? as usize;
            let nsects = u32_le(&cb, 64)? as usize;
            if seg == b"__PAGEZERO" {
                put_u64_le(&mut cb, 24, 0xFFFFC000);
                put_u64_le(&mut cb, 32, 0x4000);
            } else {
                if fileoff > 0 && filesize > 0 {
                    min_data_off = min_data_off.min(fileoff);
                }
                for s in 0..nsects {
                    let sp = 72 + s * 80 + 48;
                    if sp + 4 <= cb.len() {
                        let soff = u32_le(&cb, sp)? as usize;
                        if soff > 0 {
                            min_data_off = min_data_off.min(soff);
                        }
                    }
                }
            }
        } else if cmd == LC_MAIN {
            if size < 16 {
                return Err("truncated LC_MAIN".to_string());
            }
            entryoff = Some(u64_le(&cb, 8)?);
            continue;
        } else if cmd == LC_ID_DYLIB {
            continue;
        }
        new_cmds.push(cb);
    }

    let entryoff = entryoff.ok_or_else(|| "MH_EXECUTE binary has no LC_MAIN".to_string())?;
    new_cmds.push(pack_dylib_cmd(LC_ID_DYLIB, install_name, 2, 0x10000, 0x10000));

    let blob_len: usize = new_cmds.iter().map(|c| c.len()).sum();
    let new_end = 32 + blob_len;
    if new_end > min_data_off {
        return Err(format!(
            "insufficient header padding for LC_ID_DYLIB: need {new_end}, data starts at {min_data_off}"
        ));
    }

    let new_flags = flags & !0x200000;
    put_u32_le(&mut data, 0, magic);
    put_u32_le(&mut data, 4, cputype);
    put_u32_le(&mut data, 8, cpusubtype);
    put_u32_le(&mut data, 12, 6);
    put_u32_le(&mut data, 16, new_cmds.len() as u32);
    put_u32_le(&mut data, 20, blob_len as u32);
    put_u32_le(&mut data, 24, new_flags);
    put_u32_le(&mut data, 28, reserved);

    let clear_end = old_end.max(new_end);
    data[32..clear_end].fill(0);
    let mut cur = 32;
    for c in new_cmds {
        data[cur..cur + c.len()].copy_from_slice(&c);
        cur += c.len();
    }
    fs::write(path, &data).map_err(|e| format!("write {}: {e}", path.display()))?;
    Ok(entryoff)
}

pub fn patch_metallib_header(path: &Path) -> Result<bool, String> {
    let mut data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    if data.len() < 16 || &data[0..4] != b"MTLB" || (data[5] & 0x80) == 0 {
        return Ok(false);
    }
    data[5] &= 0x7F;
    fs::write(path, &data).map_err(|e| format!("write {}: {e}", path.display()))?;
    Ok(true)
}

pub fn fix_zerofill_offsets(path: &Path) -> Result<usize, String> {
    let mut data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    if data.len() < 32 || &data[0..4] != b"\xcf\xfa\xed\xfe" {
        return Ok(0);
    }
    let ncmds = u32_le(&data, 16)? as usize;
    let sizeofcmds = u32_le(&data, 20)? as usize;
    let end = 32 + sizeofcmds;
    if end > data.len() {
        return Err("truncated Mach-O load commands".to_string());
    }
    let mut repaired = 0usize;
    let mut offset = 32usize;
    for _ in 0..ncmds {
        if offset + 8 > end {
            return Err("truncated Mach-O load command".to_string());
        }
        let cmd = u32_le(&data, offset)?;
        let size = u32_le(&data, offset + 4)? as usize;
        if size < 8 || offset + size > end {
            return Err("invalid Mach-O load command size".to_string());
        }
        if cmd == LC_SEGMENT_64 && size >= 72 {
            let nsects = u32_le(&data, offset + 64)? as usize;
            let mut soff = offset + 72;
            for _ in 0..nsects {
                if soff + 80 > offset + size {
                    break;
                }
                let foff = u32_le(&data, soff + 48)?;
                let flags = u32_le(&data, soff + 64)?;
                if matches!(flags & 0xFF, 0x1 | 0xC | 0x12) && foff != 0 {
                    put_u32_le(&mut data, soff + 48, 0);
                    repaired += 1;
                }
                soff += 80;
            }
        }
        offset += size;
    }
    if repaired > 0 {
        fs::write(path, &data).map_err(|e| format!("write {}: {e}", path.display()))?;
    }
    Ok(repaired)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stub_emitter;

    #[test]
    fn pack_and_inspect_stub_macho() {
        let tmp = std::env::temp_dir().join(format!("machbox_macho_test_{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&tmp).unwrap();
        let out = tmp.join("libTest.dylib");
        stub_emitter::emit_stub_dylib(
            &out,
            "@rpath/libTest.dylib",
            &["@executable_path/Frameworks/libShim_AppKit.dylib".to_string()],
            &["_foo_fn".to_string(), "_bar_fn".to_string()],
            &["_kSomeData".to_string()],
            &["_NSFooNotification".to_string()],
            &["FakeWidget".to_string()],
            &["@executable_path/Frameworks".to_string()],
            "ios",
            "@executable_path/Frameworks/libShim_AppKit.dylib",
            "MCStubObject",
        )
        .unwrap();

        assert!(is_macho_binary(&out));
        assert_eq!(macho_archs(&out), vec!["arm64"]);
        assert_eq!(get_install_name(&out).unwrap().as_deref(), Some("@rpath/libTest.dylib"));
        let deps = get_dependents(&out).unwrap();
        assert!(deps.contains(&"/usr/lib/libSystem.B.dylib".to_string()));
        assert!(deps.contains(&"@executable_path/Frameworks/libShim_AppKit.dylib".to_string()));
        let exports = get_exported_symbols(&out).unwrap();
        assert!(exports.contains("_foo_fn"));
        assert!(exports.contains("_bar_fn"));
        assert!(exports.contains("_kSomeData"));
        assert!(exports.contains("_NSFooNotification"));
        assert!(exports.contains("_OBJC_CLASS_$_FakeWidget"));
        assert!(exports.contains("_OBJC_METACLASS_$_FakeWidget"));

        let mut add_rpaths = vec!["@loader_path".to_string()];
        let changed = rewrite_load_commands(
            &out,
            &HashMap::new(),
            &HashMap::new(),
            &add_rpaths,
            None,
            true,
        )
        .unwrap();
        assert!(changed);
        add_rpaths.clear();
        assert!(get_rpaths(&out).unwrap().contains(&"@loader_path".to_string()));

        let _ = fs::remove_dir_all(&tmp);
    }
}

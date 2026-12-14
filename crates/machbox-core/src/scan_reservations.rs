//! ARM64 `__text` instruction scanner for large `mmap` reservation sites.

use std::collections::HashSet;
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::macho;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ReservationSite {
    pub return_offset: u64,
    pub len_reg: u32,
    pub kind: String,
    pub min_size_gib: u64,
    pub divisor: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
}

#[inline]
fn sbits(val: u32, bits: u32) -> i64 {
    let sign = 1u32 << (bits - 1);
    if (val & sign) != 0 {
        (val as i64) - (1i64 << bits)
    } else {
        val as i64
    }
}

#[inline]
fn is_ret(w: u32) -> bool {
    w == 0xD65F03C0 || (w & 0xFFFFFC1F) == 0xD65F0000
}

#[inline]
fn mov_x1_src(w: u32) -> Option<u32> {
    if (w & 0xFFE0FFFF) == 0xAA0003E1 {
        return Some((w >> 16) & 0x1F);
    }
    if (w & 0xFFFFFC1F) == 0x91000001 || (w & 0xFFFFFC1F) == 0xAA1F0001 {
        return Some((w >> 5) & 0x1F);
    }
    None
}

#[inline]
fn writes_reg(w: u32, reg: u32) -> bool {
    if (w & 0x9C000000) == 0x14000000 {
        return false;
    }
    if (w & 0xFF000010) == 0x54000000 {
        return false;
    }
    if (w & 0x7E000000) == 0x34000000 {
        return false;
    }
    if (w & 0x3B000000) == 0x39000000 && ((w >> 22) & 1) == 0 {
        return false;
    }
    if (w & 0x3E400000) == 0x28000000 {
        return false;
    }
    (w & 0x1F) == reg
}

#[inline]
fn saves_callee_reg(w: u32, reg: u32) -> bool {
    let rn = (w >> 5) & 0x1F;
    if rn != 31 && rn != 29 {
        return false;
    }
    let op = w & 0xFFC00000;
    if op == 0xA9000000 || op == 0xA9800000 || op == 0xA8800000 {
        let rt1 = w & 0x1F;
        let rt2 = (w >> 10) & 0x1F;
        return rt1 == reg || rt2 == reg;
    }
    if op == 0xF9000000 || (w & 0xFFE00400) == 0xF8000400 {
        return (w & 0x1F) == reg;
    }
    false
}

#[inline]
fn restores_callee_reg(w: u32, reg: u32) -> bool {
    let rn = (w >> 5) & 0x1F;
    if rn != 31 && rn != 29 {
        return false;
    }
    let op = w & 0xFFC00000;
    if op == 0xA9400000 || op == 0xA9C00000 || op == 0xA8C00000 {
        let rt1 = w & 0x1F;
        let rt2 = (w >> 10) & 0x1F;
        return rt1 == reg || rt2 == reg;
    }
    if op == 0xF9400000 || (w & 0xFFE00400) == 0xF8400400 {
        return (w & 0x1F) == reg;
    }
    false
}

#[inline]
fn add_x0_reg_dest(w: u32, reg: u32) -> Option<u32> {
    if (w & 0xFFE0FC00) != 0x8B000000 {
        return None;
    }
    let rd = w & 0x1F;
    let rn = (w >> 5) & 0x1F;
    let rm = (w >> 16) & 0x1F;
    if (rn == 0 && rm == reg) || (rn == reg && rm == 0) {
        Some(rd)
    } else {
        None
    }
}

#[inline]
fn stores_reg_pair_or_single(w: u32, r_a: u32, r_b: u32) -> bool {
    let rn = (w >> 5) & 0x1F;
    if rn == 31 {
        return false;
    }
    let op = w & 0xFFC00000;
    if op == 0xA9000000 || op == 0xA9800000 || op == 0xA8800000 {
        let rt1 = w & 0x1F;
        let rt2 = (w >> 10) & 0x1F;
        return (rt1 == r_a && rt2 == r_b) || (rt1 == r_b && rt2 == r_a);
    }
    if op == 0xF9000000 || (w & 0xFFE00400) == 0xF8000400 {
        return (w & 0x1F) == r_b;
    }
    false
}

fn match_reserve_helper(
    insns: &[u32],
    bl_idx: usize,
    min_size_gib: u64,
    divisor: u64,
    image_name: Option<&str>,
    text_vmaddr: u64,
    text_sec_addr: u64,
) -> Option<ReservationSite> {
    let n = insns.len();
    if bl_idx == 0 || bl_idx + 2 >= n {
        return None;
    }

    let mut reg: Option<u32> = None;
    let mut prologue_ok = false;
    let start_back = bl_idx.saturating_sub(64);

    for k in (start_back..bl_idx).rev() {
        let w = insns[k];
        if w == 0 || is_ret(w) {
            break;
        }
        if let Some(r) = reg {
            if saves_callee_reg(w, r) {
                prologue_ok = true;
                break;
            }
        } else {
            if (w & 0xFC000000) == 0x94000000 {
                break;
            }
            if let Some(src) = mov_x1_src(w) {
                if (19..=28).contains(&src) {
                    reg = Some(src);
                    continue;
                }
            }
            if writes_reg(w, 1) {
                break;
            }
        }
    }

    let reg = reg?;
    if reg < 19 || !prologue_ok {
        return None;
    }

    let mut has_map_failed_check = false;
    let mut end_reg: Option<u32> = None;
    let mut kind: Option<&'static str> = None;
    let mut stored_out = false;
    let mut epilogue_ok = false;
    let mut ret_ok = false;

    let mut cur = bl_idx + 1;
    let mut steps = 0usize;
    let limit = n.min(bl_idx + 32);
    while cur < limit && steps < 28 {
        let w = insns[cur];
        steps += 1;
        if w == 0 {
            break;
        }
        if w == 0xB100041F || (w & 0xFFFFFFE0) == 0xB1000400 {
            has_map_failed_check = true;
            cur += 1;
            continue;
        }
        if (w & 0xFF000010) == 0x54000000 {
            let cond = w & 0xF;
            let rel = sbits((w >> 5) & 0x7FFFF, 19);
            if cond == 1 && rel > 0 {
                let target = (cur as i64) + rel;
                if target >= 0 && (target as usize) < limit {
                    has_map_failed_check = true;
                    cur = target as usize;
                    continue;
                }
            }
            if cond == 0 {
                has_map_failed_check = true;
            }
            cur += 1;
            continue;
        }
        if let Some(dest) = add_x0_reg_dest(w, reg) {
            end_reg = Some(dest);
            if dest == 1 {
                kind = Some("span_x1_add");
            }
            cur += 1;
            continue;
        }
        if let Some(er) = end_reg {
            if stores_reg_pair_or_single(w, 0, er) {
                stored_out = true;
                if kind.is_none() {
                    kind = Some("out_ptr_store");
                }
                cur += 1;
                continue;
            }
        }
        if restores_callee_reg(w, reg) {
            epilogue_ok = true;
            cur += 1;
            continue;
        }
        if is_ret(w) {
            ret_ok = true;
            break;
        }
        cur += 1;
    }

    if !(has_map_failed_check && epilogue_ok && ret_ok) {
        return None;
    }
    if kind.is_none() && end_reg.is_some() && stored_out {
        kind = Some("out_ptr_store");
    }
    let kind = kind?;
    let ret_vmoff = (text_sec_addr + ((bl_idx + 1) as u64) * 4) - text_vmaddr;
    Some(ReservationSite {
        return_offset: ret_vmoff,
        len_reg: reg,
        kind: kind.to_string(),
        min_size_gib,
        divisor,
        image: image_name.map(|s| s.to_string()),
    })
}

pub fn scan_macho_reservations(
    path: &Path,
    min_size_gib: u64,
    divisor: u64,
) -> Result<Vec<ReservationSite>, String> {
    let mut targets = HashSet::new();
    for (addr, sym) in macho::get_indirect_stubs(path)? {
        if sym == "_mmap" {
            targets.insert(addr);
        }
    }
    for (sym, addr) in macho::get_defined_text_symbols(path)? {
        if sym == "_mmap" {
            targets.insert(addr);
        }
    }
    if targets.is_empty() {
        return Ok(Vec::new());
    }
    let (text_vmaddr, text_sec_addr, text_bytes) = macho::parse_macho_text(path)?;
    let n = text_bytes.len() / 4;
    let mut insns = Vec::with_capacity(n);
    for chunk in text_bytes.chunks_exact(4) {
        insns.push(u32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
    }
    let image_name = path.file_name().and_then(|s| s.to_str());
    let mut sites = Vec::new();
    for (i, &w) in insns.iter().enumerate() {
        if (w & 0xFC000000) != 0x94000000 {
            continue;
        }
        let imm = sbits(w & 0x03FFFFFF, 26);
        let pc = (text_sec_addr + (i as u64) * 4) as i64;
        let target = pc + imm * 4;
        if target >= 0 && targets.contains(&(target as u64)) {
            if let Some(site) = match_reserve_helper(
                &insns,
                i,
                min_size_gib,
                divisor,
                image_name,
                text_vmaddr,
                text_sec_addr,
            ) {
                sites.push(site);
            }
        }
    }
    Ok(sites)
}

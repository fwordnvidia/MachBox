use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use walkdir::WalkDir;

use crate::macho;

pub const BADGE_GREEN: &str = "green_no_jit";
pub const BADGE_YELLOW: &str = "yellow_jit";
pub const BADGE_RED: &str = "red_geek";
pub const BADGE_GRAY: &str = "gray_unsupported";

pub fn tier_to_badge(tier: &str) -> &'static str {
    match tier {
        "L0" | "L1" | "L2" => BADGE_GREEN,
        "L3" => BADGE_YELLOW,
        "L4" => BADGE_RED,
        _ => BADGE_GRAY,
    }
}

pub fn norm_slug(name: &str) -> String {
    name.chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_lowercase())
        .collect()
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct InspectResult {
    pub tier: String,
    pub badge: String,
    pub engine: String,
    pub engine_version: String,
    pub gfx_api: String,
    pub repack_supported: bool,
    pub repack_engine: String,
    pub needs_jit: bool,
    pub confidence: String,
    pub blocking_plugins: Vec<String>,
    pub anti_cheat: String,
    pub reason_zh: String,
    pub reason_en: String,
    pub love_src: String,
    pub requires_luasteam: bool,
    pub godot_src: String,
    pub archs: Vec<String>,
}

impl InspectResult {
    fn make(tier: &str, engine: &str, gfx_api: &str, confidence: &str, reason_zh: &str, reason_en: &str) -> Self {
        Self {
            tier: tier.to_string(),
            badge: tier_to_badge(tier).to_string(),
            engine: engine.to_string(),
            engine_version: String::new(),
            gfx_api: gfx_api.to_string(),
            repack_supported: false,
            repack_engine: String::new(),
            needs_jit: matches!(tier, "L3" | "L4" | "L5"),
            confidence: confidence.to_string(),
            blocking_plugins: Vec::new(),
            anti_cheat: String::new(),
            reason_zh: reason_zh.to_string(),
            reason_en: reason_en.to_string(),
            love_src: String::new(),
            requires_luasteam: false,
            godot_src: String::new(),
            archs: Vec::new(),
        }
    }
}

#[derive(Clone, Debug)]
pub struct CompatIndex {
    pub raw: Value,
    pub official_godot_minors: HashSet<String>,
    pub known_replaceable: Vec<String>,
}

impl Default for CompatIndex {
    fn default() -> Self {
        let defaults: HashSet<String> = ["3.5", "3.6", "4.0", "4.1", "4.2", "4.3", "4.4", "4.5"]
            .into_iter()
            .map(String::from)
            .collect();
        Self {
            raw: serde_json::json!({
                "schema_version": 1,
                "known_replaceable_native_libs": [],
                "anticheat_markers": {},
                "apps": {},
                "title_slugs": {},
            }),
            official_godot_minors: defaults,
            known_replaceable: Vec::new(),
        }
    }
}

impl CompatIndex {
    pub fn load_xz(path: Option<&Path>) -> Self {
        let Some(p) = path.filter(|p| p.is_file()) else {
            return Self::default();
        };
        let Ok(f) = File::open(p) else {
            return Self::default();
        };
        let mut reader = BufReader::new(f);
        let mut out = Vec::new();
        if lzma_rs::xz_decompress(&mut reader, &mut out).is_err() {
            return Self::default();
        }
        let Ok(raw) = serde_json::from_slice::<Value>(&out) else {
            return Self::default();
        };
        let mut official = HashSet::new();
        if let Some(arr) = raw.get("official_godot_minors").and_then(|v| v.as_array()) {
            for item in arr {
                if let Some(s) = item.as_str() {
                    official.insert(s.to_string());
                }
            }
        }
        if official.is_empty() {
            for s in ["3.5", "3.6", "4.0", "4.1", "4.2", "4.3", "4.4", "4.5"] {
                official.insert(s.to_string());
            }
        }
        let mut replaceable = Vec::new();
        if let Some(arr) = raw.get("known_replaceable_native_libs").and_then(|v| v.as_array()) {
            for item in arr {
                if let Some(s) = item.as_str() {
                    replaceable.push(s.to_lowercase());
                }
            }
        }
        Self {
            raw,
            official_godot_minors: official,
            known_replaceable: replaceable,
        }
    }

    pub fn lookup(&self, app_id: &str, name: &str) -> Option<&Value> {
        let apps = self.raw.get("apps")?.as_object()?;
        let aid = app_id.trim();
        if !aid.is_empty() {
            if let Some(v) = apps.get(aid) {
                return Some(v);
            }
        }
        let slug = norm_slug(name);
        if !slug.is_empty() {
            if let Some(mapped) = self
                .raw
                .get("title_slugs")
                .and_then(|v| v.as_object())
                .and_then(|m| m.get(&slug))
                .and_then(|v| v.as_str())
            {
                return apps.get(mapped);
            }
        }
        None
    }

    pub fn supports_macos_fetch(&self, app_id: &str, name: &str) -> bool {
        if let Some(entry) = self.lookup(app_id, name) {
            if let Some(mac) = entry.get("macos_supported").and_then(|v| v.as_bool()) {
                return mac;
            }
            if let Some(oslist) = entry.get("oslist").and_then(|v| v.as_str()) {
                return oslist.to_lowercase().contains("macos");
            }
        }
        false
    }
}

#[derive(Clone, Debug, Default)]
pub struct PeInfo {
    pub is_pe: bool,
    pub arch: String,
    pub is_dotnet: bool,
    pub is_il_only: bool,
    pub drm_markers: Vec<String>,
    pub max_exec_entropy: f64,
    pub gfx_apis: Vec<String>,
    pub has_embedded_zip: bool,
    pub has_embedded_gdpc: bool,
}

fn shannon_entropy(blob: &[u8]) -> f64 {
    if blob.is_empty() {
        return 0.0;
    }
    let mut counts = [0u64; 256];
    for &b in blob {
        counts[b as usize] += 1;
    }
    let total = blob.len() as f64;
    let mut ent = 0.0;
    for &c in &counts {
        if c > 0 {
            let p = (c as f64) / total;
            ent -= p * p.log2();
        }
    }
    ent
}

pub fn inspect_pe_binary(path: &Path) -> PeInfo {
    let mut res = PeInfo {
        arch: "unknown".to_string(),
        ..Default::default()
    };
    let Ok(meta) = fs::metadata(path) else {
        return res;
    };
    let fsize = meta.len() as usize;
    let Ok(mut f) = File::open(path) else {
        return res;
    };
    let mut head = vec![0u8; fsize.min(65536)];
    if f.read_exact(&mut head).is_err() || head.len() < 0x40 || &head[0..2] != b"MZ" {
        return res;
    }
    let pe_off = u32::from_le_bytes(head[0x3C..0x40].try_into().unwrap()) as usize;
    if pe_off + 24 > head.len() || &head[pe_off..pe_off + 4] != b"PE\x00\x00" {
        return res;
    }
    res.is_pe = true;
    let machine = u16::from_le_bytes(head[pe_off + 4..pe_off + 6].try_into().unwrap());
    let nsec = u16::from_le_bytes(head[pe_off + 6..pe_off + 8].try_into().unwrap()) as usize;
    let opt_sz = u16::from_le_bytes(head[pe_off + 20..pe_off + 22].try_into().unwrap()) as usize;
    res.arch = match machine {
        0x8664 => "x86_64".to_string(),
        0x014C => "i386".to_string(),
        0xAA64 => "arm64".to_string(),
        m => format!("0x{m:x}"),
    };

    let opt_off = pe_off + 24;
    if opt_off + opt_sz > head.len() {
        let need = fsize.min((opt_off + opt_sz + nsec * 40 + 4096).max(65536));
        head.resize(need, 0);
        if f.seek(SeekFrom::Start(0)).is_ok() {
            let _ = f.read_exact(&mut head);
        }
    }
    let opt_magic = if opt_sz >= 2 && opt_off + 2 <= head.len() {
        u16::from_le_bytes([head[opt_off], head[opt_off + 1]])
    } else {
        0
    };
    let is_pe32_plus = opt_magic == 0x20B;
    let dd_off = opt_off + if is_pe32_plus { 112 } else { 96 };
    let num_rva = if dd_off >= 4 && dd_off <= head.len() {
        u32::from_le_bytes(head[dd_off - 4..dd_off].try_into().unwrap()) as usize
    } else {
        0
    };
    let get_dd = |idx: usize| -> (u32, u32) {
        let p = dd_off + idx * 8;
        if idx < num_rva && p + 8 <= head.len() {
            (
                u32::from_le_bytes(head[p..p + 4].try_into().unwrap()),
                u32::from_le_bytes(head[p + 4..p + 8].try_into().unwrap()),
            )
        } else {
            (0, 0)
        }
    };
    let (imp_rva, imp_sz) = get_dd(1);
    let (clr_rva, clr_sz) = get_dd(14);

    let sec_off = opt_off + opt_sz;
    let mut sections: Vec<(u32, u32, u32, u32, u32)> = Vec::new();
    for i in 0..nsec.min(96) {
        let so = sec_off + i * 40;
        if so + 40 > head.len() {
            break;
        }
        let sname_bytes = head[so..so + 8].split(|&b| b == 0).next().unwrap_or(&[]);
        let sname = String::from_utf8_lossy(sname_bytes).into_owned();
        let vsz = u32::from_le_bytes(head[so + 8..so + 12].try_into().unwrap());
        let vrva = u32::from_le_bytes(head[so + 12..so + 16].try_into().unwrap());
        let rsz = u32::from_le_bytes(head[so + 16..so + 20].try_into().unwrap());
        let roff = u32::from_le_bytes(head[so + 20..so + 24].try_into().unwrap());
        let schars = u32::from_le_bytes(head[so + 36..so + 40].try_into().unwrap());
        sections.push((vrva, vsz, roff, rsz, schars));
        let low = sname.to_lowercase();
        for m in [".denuvo", ".vmp0", ".vmp1", ".themida", ".bind", ".upx0", ".enigma"] {
            if low.starts_with(m) {
                res.drm_markers.push(sname.clone());
            }
        }
    }

    let rva_to_off = |rva: u32| -> Option<usize> {
        for &(vrva, vsz, roff, rsz, _) in &sections {
            let span = vsz.max(rsz);
            if rva >= vrva && rva < vrva.saturating_add(span) {
                return Some((roff + (rva - vrva)) as usize);
            }
        }
        None
    };

    for &(_, _, roff, rsz, schars) in &sections {
        if (schars & 0x20000000) != 0 && rsz > 0 && (roff as usize) < fsize {
            let take = (rsz as usize).min(262144).min(fsize - roff as usize);
            if f.seek(SeekFrom::Start(roff as u64)).is_ok() {
                let mut sample = vec![0u8; take];
                if f.read_exact(&mut sample).is_ok() {
                    let ent = (shannon_entropy(&sample) * 1000.0).round() / 1000.0;
                    if ent > res.max_exec_entropy {
                        res.max_exec_entropy = ent;
                    }
                }
            }
        }
    }

    if clr_rva != 0 && clr_sz >= 16 {
        if let Some(clr_off) = rva_to_off(clr_rva) {
            if clr_off + 20 <= fsize && f.seek(SeekFrom::Start(clr_off as u64)).is_ok() {
                let mut hdr = [0u8; 20];
                if f.read_exact(&mut hdr).is_ok() {
                    let flags = u32::from_le_bytes(hdr[16..20].try_into().unwrap());
                    res.is_dotnet = true;
                    res.is_il_only = (flags & 0x00000001) != 0;
                }
            }
        }
    }

    if imp_rva != 0 && imp_sz >= 20 {
        if let Some(imp_off) = rva_to_off(imp_rva) {
            if imp_off < fsize && f.seek(SeekFrom::Start(imp_off as u64)).is_ok() {
                let take = (imp_sz as usize + 20).min(65536).min(fsize - imp_off);
                let mut blob = vec![0u8; take];
                if f.read_exact(&mut blob).is_ok() {
                    let mut gfx = HashSet::new();
                    for chunk in blob.chunks_exact(20) {
                        let orig_ft = u32::from_le_bytes(chunk[0..4].try_into().unwrap());
                        let name_rva = u32::from_le_bytes(chunk[12..16].try_into().unwrap());
                        if orig_ft == 0 && name_rva == 0 {
                            break;
                        }
                        if let Some(noff) = rva_to_off(name_rva) {
                            if noff < fsize && f.seek(SeekFrom::Start(noff as u64)).is_ok() {
                                let mut raw_n = vec![0u8; 128.min(fsize - noff)];
                                if f.read_exact(&mut raw_n).is_ok() {
                                    let end = raw_n.iter().position(|&b| b == 0).unwrap_or(raw_n.len());
                                    let dll = String::from_utf8_lossy(&raw_n[..end]).trim().to_lowercase();
                                    if dll.starts_with("d3d12") {
                                        gfx.insert("d3d12".to_string());
                                    } else if dll.starts_with("d3d11") {
                                        gfx.insert("d3d11".to_string());
                                    } else if dll.starts_with("vulkan") {
                                        gfx.insert("vulkan".to_string());
                                    } else if dll.starts_with("opengl32") {
                                        gfx.insert("opengl".to_string());
                                    }
                                }
                            }
                        }
                    }
                    res.gfx_apis = gfx.into_iter().collect();
                    res.gfx_apis.sort();
                }
            }
        }
    }

    let tail_sz = fsize.min(65536);
    if tail_sz >= 12 && f.seek(SeekFrom::Start((fsize - tail_sz) as u64)).is_ok() {
        let mut tail = vec![0u8; tail_sz];
        if f.read_exact(&mut tail).is_ok() {
            if &tail[tail.len() - 4..] == b"GDPC" {
                res.has_embedded_gdpc = true;
            }
            if tail.windows(4).any(|w| w == b"PK\x05\x06") {
                res.has_embedded_zip = true;
            }
        }
    }
    res
}

#[derive(Clone, Debug, Default)]
pub struct GodotPckInfo {
    pub is_godot_pck: bool,
    pub embedded: bool,
    pub pck_offset: u64,
    pub pck_size: u64,
    pub major: u32,
    pub minor: u32,
    pub patch: u32,
    pub godot_version: String,
    pub is_official_minor: bool,
}

pub fn inspect_godot_pck(path: &Path, official_minors: Option<&HashSet<String>>) -> GodotPckInfo {
    let mut res = GodotPckInfo::default();
    let Ok(meta) = fs::metadata(path) else {
        return res;
    };
    let fsize = meta.len();
    let Ok(mut f) = File::open(path) else {
        return res;
    };
    let mut hdr = [0u8; 20];
    if f.read_exact(&mut hdr).is_ok() && &hdr[0..4] == b"GDPC" {
        let maj = u32::from_le_bytes(hdr[8..12].try_into().unwrap());
        let minv = u32::from_le_bytes(hdr[12..16].try_into().unwrap());
        let pat = u32::from_le_bytes(hdr[16..20].try_into().unwrap());
        res.is_godot_pck = true;
        res.pck_size = fsize;
        res.major = maj;
        res.minor = minv;
        res.patch = pat;
        res.godot_version = format!("{maj}.{minv}.{pat}");
    } else if fsize >= 32 && f.seek(SeekFrom::Start(fsize - 12)).is_ok() {
        let mut trailer = [0u8; 12];
        if f.read_exact(&mut trailer).is_ok() && &trailer[8..12] == b"GDPC" {
            let pck_sz = u64::from_le_bytes(trailer[0..8].try_into().unwrap());
            if let Some(pck_off) = fsize.checked_sub(12 + pck_sz) {
                if pck_off < fsize - 20 && f.seek(SeekFrom::Start(pck_off)).is_ok() {
                    let mut ehdr = [0u8; 20];
                    if f.read_exact(&mut ehdr).is_ok() && &ehdr[0..4] == b"GDPC" {
                        let maj = u32::from_le_bytes(ehdr[8..12].try_into().unwrap());
                        let minv = u32::from_le_bytes(ehdr[12..16].try_into().unwrap());
                        let pat = u32::from_le_bytes(ehdr[16..20].try_into().unwrap());
                        res.is_godot_pck = true;
                        res.embedded = true;
                        res.pck_offset = pck_off;
                        res.pck_size = pck_sz;
                        res.major = maj;
                        res.minor = minv;
                        res.patch = pat;
                        res.godot_version = format!("{maj}.{minv}.{pat}");
                    }
                }
            }
        }
    }
    if res.is_godot_pck {
        let mm = format!("{}.{}", res.major, res.minor);
        res.is_official_minor = official_minors
            .map(|s| s.contains(&mm))
            .unwrap_or_else(|| matches!(mm.as_str(), "3.5" | "3.6" | "4.0" | "4.1" | "4.2" | "4.3" | "4.4" | "4.5"));
    }
    res
}

#[derive(Clone, Debug, Default)]
pub struct LoveArchiveInfo {
    pub is_love: bool,
    pub requires_luasteam: bool,
    pub requires_https: bool,
}

pub fn find_zip_offset_in_file(path: &Path) -> Option<u64> {
    let meta = fs::metadata(path).ok()?;
    let fsize = meta.len() as usize;
    if fsize < 22 {
        return None;
    }
    let mut f = File::open(path).ok()?;
    let mut head = [0u8; 4];
    f.read_exact(&mut head).ok()?;
    if &head == b"PK\x03\x04" {
        return Some(0);
    }
    let tail_sz = fsize.min(65557);
    f.seek(SeekFrom::Start((fsize - tail_sz) as u64)).ok()?;
    let mut tail = vec![0u8; tail_sz];
    f.read_exact(&mut tail).ok()?;
    let eocd = tail.windows(4).rposition(|w| w == b"PK\x05\x06")?;
    if eocd + 22 > tail.len() {
        return None;
    }
    let cd_size = u32::from_le_bytes(tail[eocd + 12..eocd + 16].try_into().unwrap()) as usize;
    let cd_off = u32::from_le_bytes(tail[eocd + 16..eocd + 20].try_into().unwrap()) as usize;
    let eocd_abs = (fsize - tail_sz) + eocd;
    let base = eocd_abs.checked_sub(cd_off + cd_size)?;
    if base >= fsize {
        return None;
    }
    f.seek(SeekFrom::Start(base as u64)).ok()?;
    f.read_exact(&mut head).ok()?;
    if &head == b"PK\x03\x04" {
        Some(base as u64)
    } else {
        None
    }
}

pub fn inspect_love_archive(path: &Path) -> LoveArchiveInfo {
    let mut res = LoveArchiveInfo::default();
    let Some(off) = find_zip_offset_in_file(path) else {
        return res;
    };
    let Ok(raw) = fs::read(path) else {
        return res;
    };
    let cursor = std::io::Cursor::new(&raw[off as usize..]);
    let Ok(mut zf) = zip::ZipArchive::new(cursor) else {
        return res;
    };
    let mut lua_names = Vec::new();
    let mut has_main = false;
    let mut has_conf = false;
    for i in 0..zf.len() {
        if let Ok(entry) = zf.by_index(i) {
            let name = entry.name().to_string();
            let low = name.trim_start_matches("./").to_lowercase();
            if low == "main.lua" {
                has_main = true;
            }
            if low == "conf.lua" {
                has_conf = true;
            }
            if low.ends_with(".lua") && entry.size() <= 2 * 1024 * 1024 {
                lua_names.push(name);
            }
        }
    }
    if !(has_main || has_conf) {
        return res;
    }
    res.is_love = true;
    let luasteam_re = regex::Regex::new(r#"require\s*\(?\s*['"]luasteam['"]"#).unwrap();
    let https_re = regex::Regex::new(r#"require\s*\(?\s*['"]https['"]"#).unwrap();
    for name in lua_names.into_iter().take(250) {
        if let Ok(mut entry) = zf.by_name(&name) {
            let mut txt = String::new();
            if entry.read_to_string(&mut txt).is_ok() {
                if luasteam_re.is_match(&txt) {
                    res.requires_luasteam = true;
                }
                if https_re.is_match(&txt) {
                    res.requires_https = true;
                }
            }
        }
    }
    res
}

pub fn inspect_gamemaker_data(path: &Path) -> (bool, bool) {
    let Ok(meta) = fs::metadata(path) else {
        return (false, false);
    };
    let fsize = meta.len();
    let Ok(mut f) = File::open(path) else {
        return (false, false);
    };
    let mut hdr = [0u8; 8];
    if f.read_exact(&mut hdr).is_err() || &hdr[0..4] != b"FORM" {
        return (false, false);
    }
    let total_sz = u32::from_le_bytes(hdr[4..8].try_into().unwrap()) as u64;
    let end_pos = fsize.min(8 + total_sz);
    let mut pos = 8u64;
    let mut seen_gen8 = false;
    let mut has_code = false;
    while pos + 8 <= end_pos {
        if f.seek(SeekFrom::Start(pos)).is_err() {
            break;
        }
        let mut ch = [0u8; 8];
        if f.read_exact(&mut ch).is_err() {
            break;
        }
        let csz = u32::from_le_bytes(ch[4..8].try_into().unwrap()) as u64;
        if &ch[0..4] == b"GEN8" {
            seen_gen8 = true;
        } else if (&ch[0..4] == b"CODE" || &ch[0..4] == b"BCOD") && csz > 8 {
            let mut cnt = [0u8; 4];
            if f.read_exact(&mut cnt).is_ok() && u32::from_le_bytes(cnt) > 0 {
                has_code = true;
            }
        }
        pos = pos.saturating_add(8 + csz);
    }
    (seen_gen8, has_code)
}

#[derive(Clone, Debug, Default)]
pub struct MachoGfxInfo {
    pub archs: Vec<String>,
    pub gfx_api: String,
}

pub fn inspect_macho_graphics(app_path: &Path) -> MachoGfxInfo {
    let mut res = MachoGfxInfo {
        archs: Vec::new(),
        gfx_api: "unknown".to_string(),
    };
    let info_p = app_path.join("Contents").join("Info.plist");
    let Ok(val) = plist::Value::from_file(&info_p) else {
        return res;
    };
    let Some(dict) = val.as_dictionary() else {
        return res;
    };
    let exe = dict
        .get("CFBundleExecutable")
        .and_then(|v| v.as_string())
        .unwrap_or("");
    if exe.is_empty() {
        return res;
    }
    let exe_p = app_path.join("Contents").join("MacOS").join(exe);
    if !exe_p.is_file() {
        return res;
    }
    res.archs = macho::macho_archs(&exe_p);

    let mut scan_bins = vec![exe_p.clone()];
    for sub in ["Frameworks", "MacOS"] {
        let sdir = app_path.join("Contents").join(sub);
        if !sdir.is_dir() {
            continue;
        }
        for entry in WalkDir::new(&sdir).max_depth(3).into_iter().flatten() {
            if scan_bins.len() >= 24 {
                break;
            }
            let fp = entry.path();
            if fp != exe_p && macho::is_macho_binary(fp) {
                scan_bins.push(fp.to_path_buf());
            }
        }
    }

    let mut deps = HashSet::new();
    let mut non_sdl_deps = HashSet::new();
    let mut has_moltenvk = false;
    for b in &scan_bins {
        let bstr = b.to_string_lossy().to_lowercase();
        let bn = b
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        if bn.contains("moltenvk") {
            has_moltenvk = true;
        }
        let is_sdl = matches!(bn.as_str(), "sdl2" | "libsdl2.dylib" | "libsdl2-2.0.0.dylib" | "sdl3" | "libsdl3.dylib")
            || bstr.contains("/sdl2.framework/")
            || bstr.contains("/sdl3.framework/");
        if let Ok(list) = macho::get_dependents(b) {
            for d in list {
                if !is_sdl {
                    non_sdl_deps.insert(d.clone());
                }
                deps.insert(d);
            }
        }
    }
    let joined: String = deps.iter().map(|s| s.to_lowercase()).collect::<Vec<_>>().join("\n");
    let joined_primary = if non_sdl_deps.is_empty() {
        joined.clone()
    } else {
        non_sdl_deps
            .iter()
            .map(|s| s.to_lowercase())
            .collect::<Vec<_>>()
            .join("\n")
    };
    let has_metal = joined_primary.contains("/metal.framework/")
        || joined_primary.contains("/metalkit.framework/")
        || joined_primary.contains("/metalfx.framework/");
    if joined.contains("moltenvk") {
        has_moltenvk = true;
    }
    let has_opengl = joined_primary.contains("/opengl.framework/") || joined.contains("/opengl.framework/");
    let has_webkit = joined_primary.contains("/webkit.framework/");

    if has_metal || has_moltenvk {
        res.gfx_api = if has_moltenvk && !has_metal {
            "moltenvk".to_string()
        } else {
            "metal".to_string()
        };
    } else if has_webkit {
        res.gfx_api = "webview".to_string();
    } else if has_opengl {
        res.gfx_api = "opengl".to_string();
    }
    res
}

pub fn find_app_bundles(root_dir: &Path, max_depth: usize) -> Vec<PathBuf> {
    if !root_dir.is_dir() {
        return Vec::new();
    }
    let is_self_app = root_dir
        .file_name()
        .and_then(|s| s.to_str())
        .map(|s| s.ends_with(".app"))
        .unwrap_or(false)
        && root_dir.join("Contents").is_dir();
    if is_self_app {
        return vec![root_dir.to_path_buf()];
    }

    let mut out = Vec::new();
    let mut it = WalkDir::new(root_dir).max_depth(max_depth).into_iter();
    while let Some(Ok(ent)) = it.next() {
        if ent.depth() > 0 && ent.file_type().is_dir() {
            let name = ent.file_name().to_string_lossy();
            if name.ends_with(".app") {
                if ent.path().join("Contents").is_dir() {
                    out.push(ent.path().to_path_buf());
                }
                it.skip_current_dir();
            }
        }
    }
    out.sort();
    out
}

pub fn select_primary_app<'a>(app_paths: &'a [PathBuf], game_name: &str) -> Option<&'a PathBuf> {
    if app_paths.is_empty() {
        return None;
    }
    let ng = norm_slug(game_name);
    let penalties = [
        "utility", "crash", "helper", "updater", "launcher", "benchmark", "mod", "editor",
        "uninstall", "redist", "bootstrap", "reporter", "setup",
    ];
    app_paths.iter().max_by_key(|ap| {
        let stem = ap
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        let ns = norm_slug(stem);
        let mut s: i32 = 0;
        if !ng.is_empty() && ns == ng {
            s += 100;
        } else if !ng.is_empty() && (ns.contains(&ng) || ng.contains(&ns)) {
            s += 40;
        }
        let low = stem.to_lowercase();
        for w in penalties {
            if low.contains(w) {
                s -= 80;
            }
        }
        let depth = ap.components().count() as i32;
        s -= depth * 2;
        if let Ok(val) = plist::Value::from_file(ap.join("Contents").join("Info.plist")) {
            if let Some(exe) = val
                .as_dictionary()
                .and_then(|d| d.get("CFBundleExecutable"))
                .and_then(|v| v.as_string())
            {
                let exe_p = ap.join("Contents").join("MacOS").join(exe);
                if exe_p.is_file() {
                    s += 25;
                    if macho::macho_archs(&exe_p).iter().any(|a| a == "arm64") {
                        s += 15;
                    }
                }
            }
        }
        (s, -(ap.to_string_lossy().len() as i32))
    })
}

pub fn inspect_app_bundle(app_path: Option<&Path>) -> (String, String, String, Vec<String>, String) {
    let Some(ap) = app_path.filter(|p| p.is_dir()) else {
        return (String::new(), String::new(), String::new(), Vec::new(), "no_macos_app".to_string());
    };
    let Ok(val) = plist::Value::from_file(ap.join("Contents").join("Info.plist")) else {
        return (String::new(), String::new(), String::new(), Vec::new(), "no_macos_app".to_string());
    };
    let Some(dict) = val.as_dictionary() else {
        return (String::new(), String::new(), String::new(), Vec::new(), "no_macos_app".to_string());
    };
    let exe = dict.get("CFBundleExecutable").and_then(|v| v.as_string()).unwrap_or("").to_string();
    let bid = dict.get("CFBundleIdentifier").and_then(|v| v.as_string()).unwrap_or("").to_string();
    let ver = dict
        .get("CFBundleShortVersionString")
        .or_else(|| dict.get("CFBundleVersion"))
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();
    let exe_p = ap.join("Contents").join("MacOS").join(&exe);
    if exe.is_empty() || !exe_p.is_file() {
        return (exe, bid, ver, Vec::new(), "no_macos_app".to_string());
    }
    let archs = macho::macho_archs(&exe_p);
    let compat = if archs.iter().any(|a| a == "arm64") {
        if archs == vec!["arm64".to_string()] {
            "native"
        } else {
            "universal"
        }
    } else if archs.iter().any(|a| a == "x86_64" || a == "i386") {
        "intel_only"
    } else {
        "unknown"
    };
    (exe, bid, ver, archs, compat.to_string())
}

fn find_unknown_native_plugins(native_files: &[String], index: &CompatIndex) -> Vec<String> {
    let mut known: HashSet<String> = [
        "steam_api", "steam_api64", "libsteam_api", "csteamworks", "galaxy", "galaxy64",
        "galaxycsharpglue", "discord_game_sdk", "eossdk", "eossdk-win64-shipping",
        "eossdk-mac-shipping", "sdl2", "libsdl2", "libsdl2-2.0.0", "sdl3", "openal32",
        "soft_oal", "fmod", "fmodstudio", "fmod64", "fmodl", "fmodstudiol", "wwise",
        "ak", "aksoundengine", "bink2w64", "libx264", "avcodec", "avformat", "avutil",
        "swscale", "swresample", "sqlite3", "libsqlite3", "curl", "libcurl", "zlib1",
        "libz", "luasteam", "https", "fna3d", "faudio", "theorafile", "libpng16",
    ]
    .into_iter()
    .map(String::from)
    .collect();
    for item in &index.known_replaceable {
        known.insert(item.clone());
    }
    let mut unknown = Vec::new();
    for p in native_files {
        let base = Path::new(p)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        let trimmed = base.strip_prefix("lib").unwrap_or(&base);
        if !(known.contains(&base) || known.contains(trimmed)) {
            unknown.push(p.clone());
        }
    }
    unknown
}

fn detect_anticheat(rel_paths: &[String], index: &CompatIndex) -> String {
    let mut markers: Vec<(String, Vec<String>)> = vec![
        ("eac".to_string(), vec!["easyanticheat".to_string(), "easyanticheat_x64".to_string(), "easyanticheat_eos".to_string()]),
        ("battleye".to_string(), vec!["battleye".to_string(), "beclient".to_string(), "beservice".to_string()]),
        ("vanguard".to_string(), vec!["vgk.sys".to_string(), "vgc.exe".to_string()]),
    ];
    if let Some(obj) = index.raw.get("anticheat_markers").and_then(|v| v.as_object()) {
        for (ac, arr) in obj {
            if let Some(items) = arr.as_array() {
                let toks: Vec<String> = items.iter().filter_map(|v| v.as_str().map(|s| s.to_lowercase())).collect();
                if !toks.is_empty() {
                    markers.push((ac.clone(), toks));
                }
            }
        }
    }
    for p in rel_paths {
        let low = p.replace('\\', "/").to_lowercase();
        for (ac, toks) in &markers {
            if toks.iter().any(|t| low.contains(t)) {
                return ac.clone();
            }
        }
    }
    String::new()
}

pub fn inspect_installed_game(
    input_dir: &Path,
    explicit_app: Option<&Path>,
    index: &CompatIndex,
) -> InspectResult {
    let mut single_file: Option<PathBuf> = None;
    let mut install_dir = input_dir.to_path_buf();
    let mut app_path = explicit_app.map(Path::to_path_buf);

    if input_dir.is_file() {
        single_file = Some(input_dir.to_path_buf());
        install_dir = input_dir.parent().unwrap_or(input_dir).to_path_buf();
    } else if input_dir
        .file_name()
        .and_then(|s| s.to_str())
        .map(|s| s.ends_with(".app"))
        .unwrap_or(false)
        && input_dir.is_dir()
    {
        if app_path.is_none() {
            app_path = Some(input_dir.to_path_buf());
        }
    }

    if app_path.is_none() && install_dir.is_dir() {
        let apps = find_app_bundles(&install_dir, 2);
        if let Some(best) = select_primary_app(&apps, "") {
            app_path = Some(best.clone());
        }
    }

    let mut rel_paths = Vec::new();
    if install_dir.is_dir() {
        let mut count = 0usize;
        for entry in WalkDir::new(&install_dir).max_depth(6).into_iter().flatten() {
            if entry.file_type().is_file() {
                if let Ok(rel) = entry.path().strip_prefix(&install_dir) {
                    rel_paths.push(rel.to_string_lossy().replace('\\', "/"));
                    count += 1;
                    if count >= 4000 {
                        break;
                    }
                }
            }
        }
    }
    if let Some(ref sf) = single_file {
        if let Ok(rel) = sf.strip_prefix(&install_dir) {
            let s = rel.to_string_lossy().replace('\\', "/");
            if !rel_paths.contains(&s) {
                rel_paths.insert(0, s);
            }
        }
    }

    let ac = detect_anticheat(&rel_paths, index);
    if !ac.is_empty() {
        let mut r = InspectResult::make(
            "L5",
            "native_cpp",
            "d3d11",
            "inspected",
            &format!("检测到内核反作弊 ({})，不支持端侧直跑，建议局域网串流", ac.to_uppercase()),
            &format!("Detected kernel anti-cheat ({}); LAN streaming recommended", ac.to_uppercase()),
        );
        r.anti_cheat = ac;
        return r;
    }

    let low_map: HashMap<String, String> = rel_paths
        .iter()
        .map(|p| (p.to_lowercase(), p.clone()))
        .collect();

    let mac_gfx = app_path
        .as_deref()
        .filter(|p| p.is_dir())
        .map(inspect_macho_graphics);
    let mac_has_arm64 = mac_gfx
        .as_ref()
        .map(|g| g.archs.iter().any(|a| a == "arm64"))
        .unwrap_or(false);

    let is_helper = |p: &str| {
        let low = Path::new(p)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        [
            "workshoputility", "crashhandler", "unins", "redist", "dowser",
            "launcher", "mod-uploader", "mts-launcher",
        ]
        .iter()
        .any(|w| low.contains(w))
    };

    let mut love_files: Vec<String> = rel_paths.iter().filter(|p| p.to_lowercase().ends_with(".love")).cloned().collect();
    let mut pck_files: Vec<String> = rel_paths.iter().filter(|p| p.to_lowercase().ends_with(".pck")).cloned().collect();
    let mut exe_files: Vec<String> = rel_paths.iter().filter(|p| p.to_lowercase().ends_with(".exe")).cloned().collect();
    let gm_files: Vec<String> = rel_paths
        .iter()
        .filter(|p| {
            let bn = Path::new(p).file_name().and_then(|s| s.to_str()).unwrap_or("").to_lowercase();
            matches!(bn.as_str(), "data.win" | "game.ios" | "game.unx")
        })
        .cloned()
        .collect();
    let jar_files: Vec<String> = rel_paths.iter().filter(|p| p.to_lowercase().ends_with(".jar")).cloned().collect();

    if let Some(ref sf) = single_file {
        let bn = sf.strip_prefix(&install_dir).unwrap_or(sf).to_string_lossy().replace('\\', "/");
        let low = bn.to_lowercase();
        if low.ends_with(".love") && !love_files.contains(&bn) {
            love_files.insert(0, bn);
        } else if low.ends_with(".pck") && !pck_files.contains(&bn) {
            pck_files.insert(0, bn);
        } else if low.ends_with(".exe") && !exe_files.contains(&bn) {
            exe_files.insert(0, bn);
        }
    }

    let primary_pcks: Vec<String> = {
        let f: Vec<String> = pck_files.iter().filter(|p| !is_helper(p)).cloned().collect();
        if f.is_empty() { pck_files } else { f }
    };
    let primary_exes: Vec<String> = {
        let f: Vec<String> = exe_files.iter().filter(|p| !is_helper(p)).cloned().collect();
        if f.is_empty() { exe_files } else { f }
    };

    let mut love_info: Option<LoveArchiveInfo> = None;
    let mut love_src = String::new();
    for lf in &love_files {
        let li = inspect_love_archive(&install_dir.join(lf));
        if li.is_love {
            love_info = Some(li);
            love_src = lf.clone();
            break;
        }
    }
    if love_info.is_none() {
        for ef in primary_exes.iter().take(5) {
            let li = inspect_love_archive(&install_dir.join(ef));
            if li.is_love {
                love_info = Some(li);
                love_src = ef.clone();
                break;
            }
        }
    }

    let mut godot_info: Option<GodotPckInfo> = None;
    let mut godot_src = String::new();
    for pf in primary_pcks.iter().take(4) {
        let gi = inspect_godot_pck(&install_dir.join(pf), Some(&index.official_godot_minors));
        if gi.is_godot_pck {
            godot_info = Some(gi);
            godot_src = pf.clone();
            break;
        }
    }
    if godot_info.is_none() {
        for ef in primary_exes.iter().take(4) {
            let gi = inspect_godot_pck(&install_dir.join(ef), Some(&index.official_godot_minors));
            if gi.is_godot_pck {
                godot_info = Some(gi);
                godot_src = ef.clone();
                break;
            }
        }
    }

    let mut x86_native_files = Vec::new();
    for p in &rel_paths {
        let low = p.to_lowercase();
        let fp = install_dir.join(p);
        if low.ends_with(".dll") {
            let pe = inspect_pe_binary(&fp);
            if pe.is_pe && !pe.is_dotnet {
                x86_native_files.push(p.clone());
            }
        } else if low.ends_with(".dylib") || low.ends_with(".so") {
            if macho::is_macho_binary(&fp) && !macho::macho_archs(&fp).iter().any(|a| a == "arm64") {
                x86_native_files.push(p.clone());
            }
        } else if let Some(bidx) = low.find(".bundle/contents/macos/") {
            if macho::is_macho_binary(&fp) && !macho::macho_archs(&fp).iter().any(|a| a == "arm64") {
                x86_native_files.push(p[..bidx + ".bundle".len()].to_string());
            }
        }
    }
    let unknown_x86 = find_unknown_native_plugins(&x86_native_files, index);

    // Step 3A: macOS ARM64 .app already present
    if mac_has_arm64 {
        let mg = mac_gfx.unwrap();
        if let Some(mut li) = love_info {
            let has_luasteam_file = rel_paths.iter().any(|p| {
                let bn = Path::new(p).file_name().and_then(|s| s.to_str()).unwrap_or("").to_lowercase();
                matches!(bn.as_str(), "luasteam.so" | "luasteam.dylib" | "luasteam.dll")
            });
            if has_luasteam_file {
                li.requires_luasteam = true;
            }
            let tier = if li.requires_luasteam { "L1" } else { "L0" };
            let mut r = InspectResult::make(
                tier,
                "love2d",
                &mg.gfx_api,
                "inspected",
                if li.requires_luasteam {
                    "ARM64 Love2D (OpenGL→GLES3 桥接 + 自动注入离线 luasteam 垫片，免 JIT 畅玩)"
                } else {
                    "ARM64 Love2D (OpenGL→GLES3 桥接，免 JIT 畅玩)"
                },
                if li.requires_luasteam {
                    "ARM64 Love2D (OpenGL->GLES3 bridge + offline luasteam shim, zero-JIT)"
                } else {
                    "ARM64 Love2D (OpenGL->GLES3 bridge, zero-JIT)"
                },
            );
            r.repack_supported = true;
            r.repack_engine = "love2d".to_string();
            r.love_src = love_src;
            r.requires_luasteam = li.requires_luasteam;
            r.archs = mg.archs;
            return r;
        }

        let (mut engine, mut eng_ver) = ("native_arm64".to_string(), String::new());
        if let Some(gi) = godot_info {
            let has_dotnet = rel_paths.iter().any(|p| p.to_lowercase().contains("data_") && p.to_lowercase().ends_with(".dll"));
            engine = if has_dotnet {
                format!("godot{}_dotnet", gi.major)
            } else {
                format!("godot{}", gi.major)
            };
            eng_ver = gi.godot_version;
        } else if rel_paths.iter().any(|p| p.to_lowercase().contains("gameassembly.dylib") || p.to_lowercase().contains("il2cpp_data/")) {
            engine = "unity_il2cpp".to_string();
        } else if rel_paths.iter().any(|p| p.to_lowercase().contains("managed/assembly-csharp.dll")) {
            engine = "unity_mono".to_string();
        }
        let ver_suffix = if eng_ver.is_empty() { String::new() } else { format!(" {eng_ver}") };
        let (rz, re) = if mg.gfx_api == "opengl" {
            (
                format!("原生 ARM64 ({engine}{ver_suffix})，使用 OpenGL 需走 OpenGLES3 桥接渲染"),
                format!("Native ARM64 ({engine}{ver_suffix}) using OpenGLES3 shim bridge"),
            )
        } else {
            (
                format!("原生 ARM64 {} ({engine}{ver_suffix})，免 JIT 直装直跑", mg.gfx_api.to_uppercase()),
                format!("Native ARM64 {} ({engine}{ver_suffix}); zero-JIT native run", mg.gfx_api.to_uppercase()),
            )
        };
        let mut r = InspectResult::make("L0", &engine, &mg.gfx_api, "inspected", &rz, &re);
        r.engine_version = eng_ver;
        r.archs = mg.archs;
        return r;
    }

    // Step 3B: Cross-platform L1/L2 script engines (Windows / Intel Mac)
    if let Some(li) = love_info {
        if !unknown_x86.is_empty() {
            let mut r = InspectResult::make(
                "L3",
                "love2d",
                "opengl",
                "inspected",
                "Love2D 含闭源原生 x86 插件，自动降级为 L3",
                "Love2D with proprietary x86 native plugin(s); routed to L3",
            );
            r.blocking_plugins = unknown_x86.into_iter().take(8).collect();
            r.love_src = love_src;
            return r;
        }
        let mut r = InspectResult::make(
            "L1",
            "love2d",
            "opengl",
            "inspected",
            "检测到 Love2D 跨平台脚本包（免 JIT 一键换壳至 ARM64 底座，可直接推送手机）",
            "Love2D payload detected; supports 1-click zero-JIT ARM64 repack",
        );
        r.repack_supported = true;
        r.repack_engine = "love2d".to_string();
        r.love_src = love_src;
        r.requires_luasteam = li.requires_luasteam;
        return r;
    }

    let is_mv = low_map.keys().any(|p| p.ends_with("www/js/rpg_core.js") || p.ends_with("js/rpg_core.js"));
    let is_mz = low_map.keys().any(|p| p.ends_with("js/rmmz_core.js"));
    if is_mv || is_mz {
        let eng = if is_mz { "rpgmaker_mz" } else { "rpgmaker_mv" };
        let mut r = InspectResult::make(
            "L1",
            eng,
            "webview",
            "inspected",
            &format!("RPG Maker {} HTML5 游戏，支持 L1 一键替换原生 WKWebView 免 JIT 运行", if is_mz { "MZ" } else { "MV" }),
            &format!("RPG Maker {} HTML5 game; supports L1 native WKWebView repack", if is_mz { "MZ" } else { "MV" }),
        );
        r.repack_supported = true;
        r.repack_engine = "rpgmaker".to_string();
        return r;
    }

    if let Some(gi) = godot_info {
        let has_dotnet = low_map.keys().any(|p| (p.contains("data_") && p.ends_with(".dll")) || p.ends_with("godotsharp.dll"));
        let has_gdext = low_map.keys().any(|p| p.ends_with(".gdextension") || p.ends_with(".gdnlib"));
        let gfx = if gi.major >= 4 { "metal" } else { "opengl" };
        if has_dotnet || has_gdext || !unknown_x86.is_empty() {
            let mut r = InspectResult::make(
                "L3",
                &format!("godot{}_hybrid", gi.major),
                gfx,
                "inspected",
                &format!("Godot {} 含 C#/.NET 或原生 GDExtension 插件，归入 L3", gi.godot_version),
                &format!("Godot {} uses C#/.NET or GDExtension; routed to L3", gi.godot_version),
            );
            r.engine_version = gi.godot_version;
            r.blocking_plugins = unknown_x86.into_iter().take(8).collect();
            r.godot_src = godot_src;
            return r;
        }
        if !gi.is_official_minor {
            let mut r = InspectResult::make(
                "L3",
                &format!("godot{}_custom", gi.major),
                gfx,
                "inspected",
                &format!("Godot 定制分支版本 ({})，归入 L3", gi.godot_version),
                &format!("Custom Godot version ({}); routed to L3", gi.godot_version),
            );
            r.engine_version = gi.godot_version;
            r.godot_src = godot_src;
            return r;
        }
        let mut r = InspectResult::make(
            "L1",
            &format!("godot{}", gi.major),
            gfx,
            "inspected",
            &format!("纯 GDScript Godot {} (.pck)，支持 L1 免 JIT 一键换壳", gi.godot_version),
            &format!("Pure GDScript Godot {} (.pck); supports L1 zero-JIT repack", gi.godot_version),
        );
        r.engine_version = gi.godot_version;
        r.repack_supported = true;
        r.repack_engine = "godot".to_string();
        r.godot_src = godot_src;
        return r;
    }

    if !jar_files.is_empty()
        && low_map.keys().any(|p| p.contains("jre/") || matches!(Path::new(p).file_name().and_then(|s| s.to_str()), Some("java" | "javaw.exe" | "java.exe")))
    {
        return InspectResult::make("L3", "jvm", "opengl", "inspected", "Java/JVM 游戏需 JIT 运行环境", "Java/JVM game requires JIT runtime");
    }

    if let Some(gm) = gm_files.first() {
        let (is_gm, has_code) = inspect_gamemaker_data(&install_dir.join(gm));
        if is_gm {
            if has_code && unknown_x86.is_empty() {
                return InspectResult::make(
                    "L2",
                    "gamemaker_vm",
                    "d3d11",
                    "inspected",
                    "GameMaker VM 字节码游戏（L2 候选）",
                    "GameMaker VM bytecode game (L2 candidate)",
                );
            }
            let mut r = InspectResult::make(
                "L3",
                if !has_code { "gamemaker_yyc" } else { "gamemaker_vm" },
                "d3d11",
                "inspected",
                "GameMaker YYC 原生编译或含未知插件，归入 L3",
                "GameMaker YYC native or unknown plugins; routed to L3",
            );
            r.blocking_plugins = unknown_x86.into_iter().take(8).collect();
            return r;
        }
    }

    let mut primary_pe: Option<PeInfo> = None;
    for ef in primary_exes.iter().take(4) {
        let pi = inspect_pe_binary(&install_dir.join(ef));
        if pi.is_pe {
            primary_pe = Some(pi);
            break;
        }
    }
    if !primary_pe.as_ref().map(|p| p.is_dotnet).unwrap_or(false) {
        for (lp, _) in &low_map {
            if let Some(stem) = lp.strip_suffix(".runtimeconfig.json") {
                if let Some(orig) = low_map.get(&format!("{stem}.dll")) {
                    let pi = inspect_pe_binary(&install_dir.join(orig));
                    if pi.is_pe && pi.is_dotnet {
                        primary_pe = Some(pi);
                        break;
                    }
                }
            }
        }
    }

    if let Some(ref pe) = primary_pe {
        if pe.drm_markers.iter().any(|m| m.to_lowercase().contains("denuvo")) {
            let mut r = InspectResult::make(
                "L5",
                "native_cpp",
                pe.gfx_apis.first().map(|s| s.as_str()).unwrap_or("d3d12"),
                "inspected",
                "检测到 Denuvo 加密，建议局域网串流",
                "Denuvo DRM detected; use LAN streaming",
            );
            r.anti_cheat = "denuvo".to_string();
            return r;
        }
    }

    let has_fna = low_map.keys().any(|p| {
        matches!(
            Path::new(p).file_name().and_then(|s| s.to_str()),
            Some("fna.dll" | "monogame.framework.dll" | "fna3d.dll")
        )
    });
    if has_fna || primary_pe.as_ref().map(|p| p.is_dotnet).unwrap_or(false) {
        if let Some(ref pe) = primary_pe {
            if pe.is_dotnet && !pe.is_il_only {
                return InspectResult::make(
                    "L3",
                    "dotnet_mixed",
                    "d3d11",
                    "inspected",
                    "检测到混合托管 C++/CLI (IL_ONLY=0)，归入 L3",
                    "Mixed-mode C++/CLI assembly; routed to L3",
                );
            }
        }
        if !unknown_x86.is_empty() {
            let mut r = InspectResult::make(
                "L3",
                if has_fna { "fna_monogame" } else { "dotnet_il" },
                "opengl",
                "inspected",
                ".NET 托管游戏含未知原生 x86 插件，归入 L3",
                ".NET managed title with unknown native x86 plugin(s); routed to L3",
            );
            r.blocking_plugins = unknown_x86.into_iter().take(8).collect();
            return r;
        }
        let mut r = InspectResult::make(
            "L2",
            if has_fna { "fna_monogame" } else { "dotnet_il" },
            "opengl",
            "inspected",
            "纯 .NET IL 托管程序集，支持 L2 Mono 解释器免 JIT 换壳",
            "Pure .NET IL assembly; supports L2 Mono interpreter zero-JIT repack",
        );
        r.repack_supported = true;
        r.repack_engine = "fna".to_string();
        return r;
    }

    if low_map.keys().any(|p| p.contains("gameassembly.dll") || p.contains("il2cpp_data/")) {
        return InspectResult::make(
            "L3",
            "unity_il2cpp",
            primary_pe.as_ref().and_then(|p| p.gfx_apis.first()).map(|s| s.as_str()).unwrap_or("d3d11"),
            "inspected",
            "当前为 Windows 版 Unity IL2CPP；如官方提供 macOS 版可一键扫码拉取直装",
            "Windows Unity IL2CPP; if macOS build exists, fetch ARM64 via QR login",
        );
    }
    if low_map.keys().any(|p| p.contains("managed/assembly-csharp.dll")) {
        return InspectResult::make(
            "L3",
            "unity_mono",
            "d3d11",
            "inspected",
            "当前为 Windows 版 Unity Mono；如官方提供 macOS 版可一键扫码拉取直装",
            "Windows Unity Mono; if macOS build exists, fetch ARM64 via QR login",
        );
    }

    if let Some(mg) = mac_gfx {
        if mg.archs.iter().any(|a| a == "x86_64" || a == "i386") {
            let mut r = InspectResult::make(
                "L4",
                "native_cpp",
                &mg.gfx_api,
                "inspected",
                "Intel x86_64 macOS 游戏（L4 实验翻译区）",
                "Intel x86_64 macOS game (L4 experimental)",
            );
            r.archs = mg.archs;
            return r;
        }
    }

    InspectResult::make(
        "L4",
        "native_cpp",
        primary_pe.as_ref().and_then(|p| p.gfx_apis.first()).map(|s| s.as_str()).unwrap_or("d3d11"),
        "inspected",
        "当前目录仅含 Windows 版文件",
        "Windows-only files on disk",
    )
}

// ---------------------------------------------------------------------------
// Valve Text VDF/ACF Parser & Store Discovery (Windows + macOS)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub enum VdfValue {
    Str(String),
    Map(HashMap<String, VdfValue>),
}

impl VdfValue {
    pub fn as_map(&self) -> Option<&HashMap<String, VdfValue>> {
        match self {
            VdfValue::Map(m) => Some(m),
            _ => None,
        }
    }
    pub fn as_str(&self) -> Option<&str> {
        match self {
            VdfValue::Str(s) => Some(s.as_str()),
            _ => None,
        }
    }
}

pub fn parse_vdf(text: &str) -> HashMap<String, VdfValue> {
    #[derive(Clone, Debug)]
    enum Tok {
        LBrace,
        RBrace,
        Str(String),
    }

    let bytes = text.strip_prefix('\u{feff}').unwrap_or(text).as_bytes();
    let mut toks = Vec::new();
    let mut i = 0usize;
    let n = bytes.len();
    while i < n {
        let c = bytes[i];
        if matches!(c, b' ' | b'\t' | b'\r' | b'\n') {
            i += 1;
        } else if c == b'/' && i + 1 < n && bytes[i + 1] == b'/' {
            while i < n && bytes[i] != b'\n' {
                i += 1;
            }
        } else if c == b'{' {
            toks.push(Tok::LBrace);
            i += 1;
        } else if c == b'}' {
            toks.push(Tok::RBrace);
            i += 1;
        } else if c == b'"' {
            i += 1;
            let mut buf = Vec::new();
            while i < n {
                let ch = bytes[i];
                if ch == b'\\' && i + 1 < n {
                    let nxt = bytes[i + 1];
                    buf.push(match nxt {
                        b'n' => b'\n',
                        b't' => b'\t',
                        b'r' => b'\r',
                        _ => nxt,
                    });
                    i += 2;
                } else if ch == b'"' {
                    i += 1;
                    break;
                } else {
                    buf.push(ch);
                    i += 1;
                }
            }
            toks.push(Tok::Str(String::from_utf8_lossy(&buf).into_owned()));
        } else {
            let j = i;
            while i < n && !matches!(bytes[i], b' ' | b'\t' | b'\r' | b'\n' | b'{' | b'}' | b'"') {
                i += 1;
            }
            toks.push(Tok::Str(String::from_utf8_lossy(&bytes[j..i]).into_owned()));
        }
    }

    fn parse_map(toks: &[Tok], pos: &mut usize) -> HashMap<String, VdfValue> {
        let mut out = HashMap::new();
        while *pos < toks.len() {
            match &toks[*pos] {
                Tok::RBrace => {
                    *pos += 1;
                    break;
                }
                Tok::Str(k) => {
                    let key = k.clone();
                    *pos += 1;
                    if *pos < toks.len() {
                        match &toks[*pos] {
                            Tok::LBrace => {
                                *pos += 1;
                                let m = parse_map(toks, pos);
                                out.insert(key, VdfValue::Map(m));
                            }
                            Tok::Str(v) => {
                                let val = v.clone();
                                *pos += 1;
                                out.insert(key, VdfValue::Str(val));
                            }
                            Tok::RBrace => {
                                out.insert(key, VdfValue::Str(String::new()));
                            }
                        }
                    }
                }
                Tok::LBrace => {
                    *pos += 1;
                }
            }
        }
        out
    }

    let mut pos = 0;
    parse_map(&toks, &mut pos)
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct DiscoveredGame {
    pub store: String,
    pub source: String,
    pub app_id: String,
    pub name: String,
    pub install_dir: String,
    pub app_path: String,
    pub target_path: String,
    pub exe_name: String,
    pub bundle_id: String,
    pub version: String,
    pub archs: Vec<String>,
    pub compatibility: String,
    pub compatible: bool,
    pub size_bytes: u64,
    pub size_human: String,
    pub cover_path: String,
    pub installed: bool,
    pub tier: String,
    pub badge: String,
    pub engine: String,
    pub engine_version: String,
    pub gfx_api: String,
    pub repack_supported: bool,
    pub repack_engine: String,
    pub mac_fetchable: bool,
    pub needs_jit: bool,
    pub confidence: String,
    pub blocking_plugins: Vec<String>,
    pub anti_cheat: String,
    pub reason_zh: String,
    pub reason_en: String,
}

pub fn format_bytes(sz: u64) -> String {
    if sz == 0 {
        return String::new();
    }
    let mut val = sz as f64;
    for unit in ["B", "KB", "MB", "GB", "TB"] {
        if val < 1024.0 || unit == "TB" {
            return if unit == "B" || unit == "KB" {
                format!("{:.0} {}", val, unit)
            } else {
                format!("{:.1} {}", val, unit)
            };
        }
        val /= 1024.0;
    }
    format!("{sz} B")
}

pub fn default_steam_candidates() -> Vec<PathBuf> {
    let mut cands = Vec::new();
    if let Some(home) = dirs::home_dir() {
        cands.push(home.join("Library/Application Support/Steam"));
        cands.push(home.join(".local/share/Steam"));
        cands.push(home.join(".steam/steam"));
    }
    for env_k in ["PROGRAMFILES(X86)", "ProgramFiles(x86)", "PROGRAMFILES", "LOCALAPPDATA"] {
        if let Ok(base) = std::env::var(env_k) {
            if !base.is_empty() {
                cands.push(PathBuf::from(base).join("Steam"));
            }
        }
    }
    #[cfg(windows)]
    {
        for key in [
            r"HKCU\Software\Valve\Steam",
            r"HKLM\SOFTWARE\WOW6432Node\Valve\Steam",
            r"HKLM\SOFTWARE\Valve\Steam",
        ] {
            let mut cmd = std::process::Command::new("reg");
            cmd.args(["query", key, "/v", "InstallPath"]);
            #[cfg(target_os = "windows")]
            {
                use std::os::windows::process::CommandExt;
                cmd.creation_flags(0x08000000);
            }
            if let Ok(out) = cmd.output() {
                if out.status.success() {
                    let s = String::from_utf8_lossy(&out.stdout);
                    for line in s.lines() {
                        if line.contains("InstallPath") {
                            if let Some(idx) = line.find("REG_SZ") {
                                let p = line[idx + 6..].trim();
                                if !p.is_empty() {
                                    cands.push(PathBuf::from(p));
                                }
                            }
                        }
                    }
                }
            }
        }
        for letter in b'C'..=b'Z' {
            let drv = format!("{}:\\", letter as char);
            let dp = PathBuf::from(&drv);
            if dp.exists() {
                cands.push(dp.join("SteamLibrary"));
                cands.push(dp.join("Steam"));
                cands.push(dp.join("Program Files (x86)").join("Steam"));
            }
        }
    }
    #[cfg(target_os = "macos")]
    if Path::new("/Volumes").is_dir() {
        if let Ok(entries) = fs::read_dir("/Volumes") {
            for ent in entries.flatten() {
                let vp = ent.path();
                cands.push(vp.join("SteamLibrary"));
                cands.push(vp.join("Steam"));
            }
        }
    }
    cands
}

fn find_steam_cover(steam_roots: &[PathBuf], app_id: &str) -> String {
    if app_id.is_empty() {
        return String::new();
    }
    let sub_names = [
        "library_600x900_2x.jpg",
        "library_600x900.jpg",
        "library_capsule.jpg",
        "header.jpg",
        "library_hero.jpg",
    ];
    let flat_names = [
        format!("{app_id}_library_600x900.jpg"),
        format!("{app_id}_header.jpg"),
        format!("{app_id}_library_hero.jpg"),
    ];
    for sr in steam_roots {
        let lc = sr.join("appcache").join("librarycache");
        if !lc.is_dir() {
            continue;
        }
        let sub = lc.join(app_id);
        if sub.is_dir() {
            for fn_name in sub_names {
                let p = sub.join(fn_name);
                if p.is_file() {
                    return p.to_string_lossy().into_owned();
                }
            }
            if let Ok(rd) = fs::read_dir(&sub) {
                for ent in rd.flatten() {
                    let p = ent.path();
                    let low = p.to_string_lossy().to_lowercase();
                    if p.is_file() && (low.ends_with(".jpg") || low.ends_with(".jpeg") || low.ends_with(".png")) {
                        return p.to_string_lossy().into_owned();
                    }
                }
            }
        }
        for fn_name in &flat_names {
            let p = lc.join(fn_name);
            if p.is_file() {
                return p.to_string_lossy().into_owned();
            }
        }
    }
    String::new()
}

fn parse_appinfo_oslist(appinfo_path: &Path) -> HashMap<String, String> {
    let mut out = HashMap::new();
    let Ok(data) = fs::read(appinfo_path) else {
        return out;
    };
    if data.len() < 16 {
        return out;
    }
    let magic = u32::from_le_bytes(data[0..4].try_into().unwrap());
    let ver = magic & 0xFF;
    let mut strings: Option<Vec<String>> = None;
    let (mut cur, limit, entry_hdr) = if ver >= 0x29 {
        let str_off = i64::from_le_bytes(data[8..16].try_into().unwrap()) as usize;
        if str_off <= 16 || str_off + 4 > data.len() {
            return out;
        }
        let str_cnt = u32::from_le_bytes(data[str_off..str_off + 4].try_into().unwrap()) as usize;
        let mut pos = str_off + 4;
        let mut pool = Vec::with_capacity(str_cnt.min(200_000));
        for _ in 0..str_cnt {
            if pos >= data.len() {
                break;
            }
            let z = data[pos..].iter().position(|&b| b == 0).unwrap_or(data.len() - pos);
            pool.push(String::from_utf8_lossy(&data[pos..pos + z]).into_owned());
            pos += z + 1;
        }
        strings = Some(pool);
        (16usize, str_off, 60usize)
    } else if ver == 0x28 {
        (8usize, data.len(), 60usize)
    } else if ver == 0x27 {
        (8usize, data.len(), 40usize)
    } else {
        return out;
    };

    fn walk_oslist(buf: &[u8], mut off: usize, strings: Option<&[String]>, found_os: &mut String, depth: u8) -> usize {
        if depth > 6 {
            return buf.len();
        }
        let n = buf.len();
        while off < n {
            let t = buf[off];
            off += 1;
            if t == 0x08 {
                break;
            }
            let key = if let Some(pool) = strings {
                if off + 4 > n {
                    break;
                }
                let kidx = u32::from_le_bytes(buf[off..off + 4].try_into().unwrap()) as usize;
                off += 4;
                pool.get(kidx).map(|s| s.as_str()).unwrap_or("")
            } else {
                let z = buf[off..].iter().position(|&b| b == 0).unwrap_or(n - off);
                let s = std::str::from_utf8(&buf[off..off + z]).unwrap_or("");
                off = n.min(off + z + 1);
                s
            };
            match t {
                0x00 => {
                    off = walk_oslist(buf, off, strings, found_os, depth + 1);
                }
                0x01 => {
                    let z = buf[off..].iter().position(|&b| b == 0).unwrap_or(n - off);
                    if key.eq_ignore_ascii_case("oslist") && found_os.is_empty() {
                        *found_os = String::from_utf8_lossy(&buf[off..off + z]).into_owned();
                    }
                    off = n.min(off + z + 1);
                }
                0x02 | 0x03 | 0x04 | 0x06 => {
                    off = n.min(off + 4);
                }
                0x07 | 0x0A => {
                    off = n.min(off + 8);
                }
                0x05 => {
                    let z = buf[off..].windows(2).position(|w| w == [0, 0]).unwrap_or(n - off);
                    off = n.min(off + z + 2);
                }
                _ => break,
            }
        }
        off
    }

    while cur + 8 <= limit {
        let appid = u32::from_le_bytes(data[cur..cur + 4].try_into().unwrap());
        let size = u32::from_le_bytes(data[cur + 4..cur + 8].try_into().unwrap()) as usize;
        if appid == 0 {
            break;
        }
        let body_start = cur + 8;
        let next_cur = body_start + size;
        if next_cur > limit || size < entry_hdr {
            break;
        }
        let mut os = String::new();
        walk_oslist(&data[..next_cur], body_start + entry_hdr, strings.as_deref(), &mut os, 0);
        if !os.is_empty() {
            out.insert(appid.to_string(), os.to_lowercase());
        }
        cur = next_cur;
    }
    out
}

pub fn discover_all_games(
    store_filter: &str,
    extra_dir: &str,
    index: &CompatIndex,
) -> Vec<DiscoveredGame> {
    let mut games = Vec::new();
    let sf = store_filter.trim().to_lowercase();
    let want_steam = sf.is_empty() || sf == "all" || sf == "steam";
    let want_epic = sf.is_empty() || sf == "all" || sf == "epic";

    if want_steam {
        let mut lib_roots = Vec::new();
        let mut appcache_roots = Vec::new();
        let mut seen = HashSet::new();
        let mut add_lib = |p: PathBuf| {
            let Ok(canon) = fs::canonicalize(&p) else {
                return;
            };
            if seen.insert(canon.clone()) && p.is_dir() {
                if p.join("appcache/librarycache").is_dir() {
                    appcache_roots.push(p.clone());
                }
                lib_roots.push(p);
            }
        };

        let mut seeds = Vec::new();
        if !extra_dir.trim().is_empty() {
            let ep = PathBuf::from(extra_dir.trim());
            if ep.file_name().and_then(|s| s.to_str()) == Some("steamapps") {
                if let Some(p) = ep.parent() {
                    seeds.push(p.to_path_buf());
                }
            } else if ep.join("steamapps").is_dir() {
                seeds.push(ep);
            } else if ep.join("SteamLibrary/steamapps").is_dir() {
                seeds.push(ep.join("SteamLibrary"));
            } else {
                seeds.push(ep);
            }
        }
        seeds.extend(default_steam_candidates());

        for s in seeds {
            if !s.is_dir() {
                continue;
            }
            add_lib(s.clone());
            let vdf_p = s.join("steamapps/libraryfolders.vdf");
            if let Ok(raw) = fs::read_to_string(&vdf_p) {
                let parsed = parse_vdf(&raw);
                let lf = parsed
                    .get("libraryfolders")
                    .or_else(|| parsed.get("LibraryFolders"))
                    .and_then(|v| v.as_map())
                    .unwrap_or(&parsed);
                for val in lf.values() {
                    match val {
                        VdfValue::Map(m) => {
                            if let Some(lp) = m.get("path").and_then(|v| v.as_str()) {
                                add_lib(PathBuf::from(lp));
                            }
                        }
                        VdfValue::Str(lp) => add_lib(PathBuf::from(lp)),
                    }
                }
            }
        }

        let mut oslist_map: HashMap<String, String> = HashMap::new();
        for sr in &appcache_roots {
            let ai = sr.join("appcache/appinfo.vdf");
            if ai.is_file() {
                oslist_map = parse_appinfo_oslist(&ai);
                if !oslist_map.is_empty() {
                    break;
                }
            }
        }

        let mut seen_ids = HashSet::new();
        for lib in &lib_roots {
            let steamapps = lib.join("steamapps");
            let Ok(rd) = fs::read_dir(&steamapps) else {
                continue;
            };
            let mut acfs: Vec<PathBuf> = rd
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    p.file_name()
                        .and_then(|s| s.to_str())
                        .map(|n| n.starts_with("appmanifest_") && n.ends_with(".acf"))
                        .unwrap_or(false)
                })
                .collect();
            acfs.sort();

            for acf_p in acfs {
                let Ok(raw) = fs::read_to_string(&acf_p) else {
                    continue;
                };
                let parsed = parse_vdf(&raw);
                let state = parsed
                    .get("AppState")
                    .and_then(|v| v.as_map())
                    .unwrap_or(&parsed);
                let appid = state.get("appid").and_then(|v| v.as_str()).unwrap_or("").trim();
                let installdir = state.get("installdir").and_then(|v| v.as_str()).unwrap_or("").trim();
                let name = state
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or(installdir)
                    .trim();
                if appid.is_empty() || installdir.is_empty() || appid == "228980" || !seen_ids.insert(appid.to_string()) {
                    continue;
                }
                let install_root = steamapps.join("common").join(installdir);
                if !install_root.is_dir() {
                    continue;
                }
                let apps = find_app_bundles(&install_root, 3);
                let primary_app = select_primary_app(&apps, name).cloned();
                let (exe, bid, ver, archs, compat) = inspect_app_bundle(primary_app.as_deref());
                let size_bytes = state
                    .get("SizeOnDisk")
                    .and_then(|v| v.as_str())
                    .and_then(|s| s.parse::<u64>().ok())
                    .unwrap_or(0);
                let cover = find_steam_cover(&appcache_roots, appid);

                let insp = inspect_installed_game(&install_root, primary_app.as_deref(), index);
                let mac_fetchable = !matches!(compat.as_str(), "native" | "universal")
                    && !insp.repack_supported
                    && (oslist_map.get(appid).map(|o| o.contains("macos")).unwrap_or(false)
                        || index.supports_macos_fetch(appid, name));

                let mut tier = insp.tier;
                let mut badge = insp.badge;
                let mut reason_zh = insp.reason_zh;
                let mut reason_en = insp.reason_en;
                if mac_fetchable && insp.anti_cheat.is_empty() {
                    tier = "L0".to_string();
                    badge = "mac_fetchable".to_string();
                    reason_zh = "本机目前是 Windows 版，但官方提供 macOS 版！可直接扫码拉取 macOS ARM64 版打包推送到手机".to_string();
                    reason_en = "Windows build on disk, but official macOS version exists — click to fetch ARM64 via Steam QR".to_string();
                }

                let compatible = matches!(compat.as_str(), "native" | "universal") || insp.repack_supported;
                let app_path_str = primary_app.as_ref().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
                let target_path = if !app_path_str.is_empty() {
                    app_path_str.clone()
                } else {
                    install_root.to_string_lossy().into_owned()
                };

                games.push(DiscoveredGame {
                    store: "steam".to_string(),
                    source: "steam".to_string(),
                    app_id: appid.to_string(),
                    name: name.to_string(),
                    install_dir: install_root.to_string_lossy().into_owned(),
                    app_path: app_path_str,
                    target_path,
                    exe_name: exe,
                    bundle_id: bid,
                    version: ver,
                    archs,
                    compatibility: compat,
                    compatible,
                    size_bytes,
                    size_human: format_bytes(size_bytes),
                    cover_path: cover,
                    installed: true,
                    tier,
                    badge,
                    engine: insp.engine,
                    engine_version: insp.engine_version,
                    gfx_api: insp.gfx_api,
                    repack_supported: insp.repack_supported,
                    repack_engine: insp.repack_engine,
                    mac_fetchable,
                    needs_jit: insp.needs_jit && !mac_fetchable,
                    confidence: insp.confidence,
                    blocking_plugins: insp.blocking_plugins,
                    anti_cheat: insp.anti_cheat,
                    reason_zh,
                    reason_en,
                });
            }
        }
    }

    if want_epic {
        games.extend(discover_epic_games(extra_dir, index));
    }

    games.sort_by(|a, b| {
        let score = |g: &DiscoveredGame| -> (u8, u8, String) {
            let group = if g.compatible {
                0
            } else if g.mac_fetchable {
                1
            } else {
                2
            };
            let trank = match g.tier.as_str() {
                "L0" => 0,
                "L1" => 1,
                "L2" => 2,
                "L3" => 3,
                "L4" => 4,
                _ => 5,
            };
            (group, trank, g.name.to_lowercase())
        };
        score(a).cmp(&score(b))
    });
    games
}

fn discover_epic_games(extra_dir: &str, index: &CompatIndex) -> Vec<DiscoveredGame> {
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let mut manifest_dirs = Vec::new();
    if let Some(home) = dirs::home_dir() {
        manifest_dirs.push(home.join("Library/Application Support/Epic/EpicGamesLauncher/Data/Manifests"));
    }
    manifest_dirs.push(PathBuf::from("/Users/Shared/Epic Games/EpicGamesLauncher/Data/Manifests"));
    if let Ok(pd) = std::env::var("PROGRAMDATA") {
        manifest_dirs.push(PathBuf::from(pd).join("Epic/EpicGamesLauncher/Data/Manifests"));
    }
    if !extra_dir.trim().is_empty() {
        let ep = PathBuf::from(extra_dir.trim());
        manifest_dirs.push(ep.join("Manifests"));
        manifest_dirs.push(ep);
    }

    for md in manifest_dirs {
        let Ok(rd) = fs::read_dir(&md) else {
            continue;
        };
        for ent in rd.flatten() {
            let p = ent.path();
            if !p.to_string_lossy().ends_with(".item") {
                continue;
            }
            let Ok(raw) = fs::read_to_string(&p) else {
                continue;
            };
            let Ok(v) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            let loc = v.get("InstallLocation").and_then(|x| x.as_str()).unwrap_or("");
            if loc.is_empty() || !Path::new(loc).is_dir() {
                continue;
            }
            let Ok(canon) = fs::canonicalize(loc) else {
                continue;
            };
            if !seen.insert(canon) {
                continue;
            }
            let name = v
                .get("DisplayName")
                .or_else(|| v.get("AppName"))
                .and_then(|x| x.as_str())
                .unwrap_or("Epic Game")
                .to_string();
            let app_id = v
                .get("CatalogItemId")
                .or_else(|| v.get("AppName"))
                .and_then(|x| x.as_str())
                .unwrap_or(&name)
                .to_string();
            let sz = v.get("InstallSize").and_then(|x| x.as_u64()).unwrap_or(0);
            let apps = find_app_bundles(Path::new(loc), 3);
            let primary_app = select_primary_app(&apps, &name).cloned();
            let (exe, bid, ver, archs, compat) = inspect_app_bundle(primary_app.as_deref());
            let insp = inspect_installed_game(Path::new(loc), primary_app.as_deref(), index);
            let compatible = matches!(compat.as_str(), "native" | "universal") || insp.repack_supported;
            let app_path_str = primary_app.as_ref().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default();
            let target_path = if !app_path_str.is_empty() {
                app_path_str.clone()
            } else {
                loc.to_string()
            };
            out.push(DiscoveredGame {
                store: "epic".to_string(),
                source: "epic_launcher".to_string(),
                app_id,
                name,
                install_dir: loc.to_string(),
                app_path: app_path_str,
                target_path,
                exe_name: exe,
                bundle_id: bid,
                version: ver,
                archs,
                compatibility: compat,
                compatible,
                size_bytes: sz,
                size_human: format_bytes(sz),
                cover_path: String::new(),
                installed: true,
                tier: insp.tier,
                badge: insp.badge,
                engine: insp.engine,
                engine_version: insp.engine_version,
                gfx_api: insp.gfx_api,
                repack_supported: insp.repack_supported,
                repack_engine: insp.repack_engine,
                mac_fetchable: false,
                needs_jit: insp.needs_jit,
                confidence: insp.confidence,
                blocking_plugins: insp.blocking_plugins,
                anti_cheat: insp.anti_cheat,
                reason_zh: insp.reason_zh,
                reason_en: insp.reason_en,
            });
        }
    }
    out
}

pub fn read_local_image_data_url(path: &str) -> Result<String, String> {
    let p = Path::new(path);
    if !p.is_file() {
        return Err("Image not found".to_string());
    }
    let meta = fs::metadata(p).map_err(|e| e.to_string())?;
    if meta.len() > 8 * 1024 * 1024 {
        return Err("Image too large".to_string());
    }
    let data = fs::read(p).map_err(|e| e.to_string())?;
    let low = path.to_lowercase();
    let mime = if low.ends_with(".png") {
        "image/png"
    } else if low.ends_with(".webp") {
        "image/webp"
    } else {
        "image/jpeg"
    };
    let b64 = base64::engine::general_purpose::STANDARD.encode(data);
    Ok(format!("data:{mime};base64,{b64}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vdf_parser_handles_nested_and_escaped() {
        let raw = "\"AppState\"\n{\n\t\"appid\"\t\t\"2379780\"\n\t\"name\"\t\t\"Balatro\"\n\t\"installdir\"\t\t\"Balatro\"\n}\n";
        let map = parse_vdf(raw);
        let st = map.get("AppState").and_then(|v| v.as_map()).unwrap();
        assert_eq!(st.get("appid").and_then(|v| v.as_str()), Some("2379780"));
        assert_eq!(st.get("name").and_then(|v| v.as_str()), Some("Balatro"));
    }

    #[test]
    fn godot_pck_and_pe_detection() {
        let tmp = std::env::temp_dir().join(format!("mb_ei_{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&tmp).unwrap();
        let pck = tmp.join("game.pck");
        let mut blob = Vec::new();
        blob.extend_from_slice(b"GDPC");
        blob.extend_from_slice(&2u32.to_le_bytes());
        blob.extend_from_slice(&4u32.to_le_bytes());
        blob.extend_from_slice(&3u32.to_le_bytes());
        blob.extend_from_slice(&0u32.to_le_bytes());
        fs::write(&pck, &blob).unwrap();
        let gi = inspect_godot_pck(&pck, None);
        assert!(gi.is_godot_pck);
        assert_eq!(gi.godot_version, "4.3.0");
        assert!(gi.is_official_minor);
        let _ = fs::remove_dir_all(&tmp);
    }
}

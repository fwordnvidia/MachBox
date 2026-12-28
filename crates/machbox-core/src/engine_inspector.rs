//! Pure-Rust on-device L1/L2 Windows game engine fingerprinter for MachBox.
//!
//! Identifies pure-data Godot (3.x/4.x `.pck` or PE-embedded `GDPC`),
//! Love2D (`.love` or PE-appended ZIP containing `main.lua`/`conf.lua`),
//! and pure-IL FNA / MonoGame / XNA titles whose unmanaged `.dll`s are all
//! covered by MachBox's replaceable ARM64 runtime allowlist.
//!
//! Zero external processes; safe to call directly on iOS via C FFI
//! `machbox_inspect_game_engine_json`.

use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use serde::{Deserialize, Serialize};
use walkdir::WalkDir;

use crate::inspector::{find_zip_offset_in_file, inspect_love_archive, inspect_pe_binary};

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct EngineInspectReport {
    pub ok: bool,
    pub tier: String,
    pub engine: String,
    pub engine_version: String,
    pub runner: String,
    pub on_device_arm_ready: bool,
    pub requires_x86_fallback: bool,
    pub entry_payload: String,
    pub embedded_pck: bool,
    pub pck_offset: u64,
    pub pack_format_version: u32,
    pub embedded_love_zip: bool,
    pub love_zip_offset: u64,
    pub is_il_only: bool,
    pub requires_luasteam: bool,
    pub blocking_dlls: Vec<String>,
    pub replaceable_dlls: Vec<String>,
    pub summary_zh: String,
    pub summary_en: String,
    pub error: Option<String>,
}

/// Strictly replaceable unmanaged DLL stem allowlist for L2 FNA/MonoGame/XNA.
fn fna_replaceable_dll_stems() -> HashSet<&'static str> {
    [
        "sdl2",
        "libsdl2",
        "libsdl2-2.0.0",
        "sdl3",
        "fna3d",
        "faudio",
        "libtheorafile",
        "theorafile",
        "mojoshader",
        "steam_api",
        "steam_api64",
        "libsteam_api",
        "csteamworks",
        "steamworks.net",
        "luasteam",
        "galaxy",
        "galaxy64",
        "galaxycsharpglue",
        "soft_oal",
        "openal32",
        "msvcp120",
        "msvcr120",
        "msvcp140",
        "vcruntime140",
        "vcruntime140_1",
        "ucrtbase",
    ]
    .into_iter()
    .collect()
}

/// Standard Love2D runtime DLL stems allowed alongside a pure Lua `.love`/fused `.exe`.
fn love_replaceable_dll_stems() -> HashSet<&'static str> {
    [
        "love",
        "lua51",
        "sdl2",
        "sdl3",
        "openal32",
        "soft_oal",
        "mpg123",
        "steam_api",
        "steam_api64",
        "libsteam_api",
        "csteamworks",
        "steamworks.net",
        "luasteam",
        "galaxy",
        "galaxy64",
        "galaxycsharpglue",
        "https",
        "msvcp120",
        "msvcr120",
        "msvcp140",
        "vcruntime140",
        "vcruntime140_1",
        "ucrtbase",
        "libgcc_s_seh-1",
        "libstdc++-6",
        "libwinpthread-1",
    ]
    .into_iter()
    .collect()
}

fn godot_replaceable_dll_stems() -> HashSet<&'static str> {
    [
        "steam_api",
        "steam_api64",
        "libsteam_api",
        "csteamworks",
        "steamworks.net",
        "luasteam",
        "galaxy",
        "galaxy64",
        "galaxycsharpglue",
        "msvcp140",
        "vcruntime140",
        "vcruntime140_1",
        "ucrtbase",
    ]
    .into_iter()
    .collect()
}

fn dll_stem_lower(rel_path: &str) -> String {
    let base = Path::new(rel_path)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    base.strip_prefix("lib").unwrap_or(&base).to_string()
}

fn raw_stem_lower(rel_path: &str) -> String {
    Path::new(rel_path)
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase()
}

fn is_system_msvc_or_api_dll(raw_stem: &str) -> bool {
    raw_stem.starts_with("api-ms-win-") || raw_stem.starts_with("ext-ms-win-")
}

#[derive(Default)]
struct DetailedGodotPck {
    found: bool,
    embedded: bool,
    offset: u64,
    pack_format_version: u32,
    major: u32,
    minor: u32,
    patch: u32,
}

fn read_godot_pck_detailed(path: &Path) -> DetailedGodotPck {
    let mut out = DetailedGodotPck::default();
    let Ok(meta) = fs::metadata(path) else { return out; };
    let fsize = meta.len();
    let Ok(mut f) = File::open(path) else { return out; };

    let mut hdr = [0u8; 20];
    if f.read_exact(&mut hdr).is_ok() && &hdr[0..4] == b"GDPC" {
        out.found = true;
        out.pack_format_version = u32::from_le_bytes(hdr[4..8].try_into().unwrap());
        out.major = u32::from_le_bytes(hdr[8..12].try_into().unwrap());
        out.minor = u32::from_le_bytes(hdr[12..16].try_into().unwrap());
        out.patch = u32::from_le_bytes(hdr[16..20].try_into().unwrap());
        return out;
    }

    if fsize >= 32 && f.seek(SeekFrom::Start(fsize - 12)).is_ok() {
        let mut trailer = [0u8; 12];
        if f.read_exact(&mut trailer).is_ok() && &trailer[8..12] == b"GDPC" {
            let pck_sz = u64::from_le_bytes(trailer[0..8].try_into().unwrap());
            if let Some(off) = fsize.checked_sub(12 + pck_sz) {
                if off < fsize - 20 && f.seek(SeekFrom::Start(off)).is_ok() {
                    let mut ehdr = [0u8; 20];
                    if f.read_exact(&mut ehdr).is_ok() && &ehdr[0..4] == b"GDPC" {
                        out.found = true;
                        out.embedded = true;
                        out.offset = off;
                        out.pack_format_version = u32::from_le_bytes(ehdr[4..8].try_into().unwrap());
                        out.major = u32::from_le_bytes(ehdr[8..12].try_into().unwrap());
                        out.minor = u32::from_le_bytes(ehdr[12..16].try_into().unwrap());
                        out.patch = u32::from_le_bytes(ehdr[16..20].try_into().unwrap());
                    }
                }
            }
        }
    }
    out
}

fn is_helper_exe(rel: &str) -> bool {
    let low = rel.to_ascii_lowercase();
    ["crash", "unins", "redist", "setup", "vc_redist", "dxsetup", "launcher"]
        .iter()
        .any(|tok| low.contains(tok))
}

fn classify_unmanaged_dlls(
    root: &Path,
    dll_rels: &[String],
    allow: &HashSet<&'static str>,
) -> (Vec<String>, Vec<String>) {
    let mut blocking = Vec::new();
    let mut replaceable = Vec::new();
    for rel in dll_rels {
        let raw_s = raw_stem_lower(rel);
        let trim_s = dll_stem_lower(rel);
        if is_system_msvc_or_api_dll(&raw_s) {
            continue;
        }
        let full = root.join(rel);
        let pe = inspect_pe_binary(&full);
        // Managed .NET DLLs are interpreted by Mono, not native x86 blocking plugins.
        if pe.is_pe && pe.is_dotnet {
            continue;
        }
        if allow.contains(raw_s.as_str()) || allow.contains(trim_s.as_str()) {
            replaceable.push(rel.clone());
        } else {
            blocking.push(rel.clone());
        }
    }
    blocking.sort();
    replaceable.sort();
    (blocking, replaceable)
}

/// Inspects a Windows game directory and returns whether MachBox can swap in an
/// on-device zero-JIT ARM64 L1/L2 runner (`godot4`, `godot3`, `love2d`, `fna_interp`).
pub fn inspect_game_engine(game_dir: &Path) -> EngineInspectReport {
    if !game_dir.exists() {
        return EngineInspectReport {
            ok: false,
            error: Some(format!("game directory not found: {}", game_dir.display())),
            ..Default::default()
        };
    }

    let mut rel_files: Vec<String> = Vec::new();
    let base_root = if game_dir.is_file() {
        game_dir.parent().unwrap_or_else(|| Path::new("."))
    } else {
        game_dir
    };

    if game_dir.is_file() {
        if let Some(name) = game_dir.file_name().and_then(|s| s.to_str()) {
            rel_files.push(name.to_string());
        }
    } else {
        for ent in WalkDir::new(game_dir)
            .max_depth(5)
            .into_iter()
            .flatten()
        {
            if !ent.file_type().is_file() {
                continue;
            }
            if let Ok(rel) = ent.path().strip_prefix(game_dir) {
                let s = rel.to_string_lossy().replace('\\', "/");
                if !s.starts_with('.') {
                    rel_files.push(s);
                }
            }
            if rel_files.len() >= 8000 {
                break;
            }
        }
    }
    rel_files.sort();

    let mut pck_files = Vec::new();
    let mut love_files = Vec::new();
    let mut exe_files = Vec::new();
    let mut dll_files = Vec::new();
    let mut has_gdext = false;
    let mut has_godot_sharp = false;
    let mut has_runtimeconfig = false;
    let mut has_fna_marker = false;
    let mut has_unity_marker = false;
    let mut has_love_dll = false;
    let mut node_addons: Vec<String> = Vec::new();
    let mut www_index_html: Option<String> = None;
    let mut root_index_html: Option<String> = None;
    let mut has_root_package_json = false;
    let mut has_nw_dll = false;
    let mut has_root_game_exe = false;
    let mut has_rpgm_marker = false;
    let mut has_rpgm_mv_marker = false;
    let mut has_rpgm_mz_marker = false;

    for rel in &rel_files {
        let low = rel.to_ascii_lowercase();
        let bn = Path::new(&low)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        if low.ends_with(".pck") {
            pck_files.push(rel.clone());
        } else if low.ends_with(".love") {
            love_files.push(rel.clone());
        } else if low.ends_with(".exe") {
            exe_files.push(rel.clone());
            if low == "game.exe" {
                has_root_game_exe = true;
            }
        } else if low.ends_with(".dll") {
            dll_files.push(rel.clone());
        } else if low.ends_with(".node") {
            node_addons.push(rel.clone());
        }
        if low.ends_with(".gdextension") || low.ends_with(".gdnlib") {
            has_gdext = true;
        }
        if bn == "godotsharp.dll" || (low.contains("data_") && low.ends_with(".dll")) {
            has_godot_sharp = true;
        }
        if low.ends_with(".runtimeconfig.json") {
            has_runtimeconfig = true;
        }
        if matches!(bn, "fna.dll" | "monogame.framework.dll" | "fna3d.dll")
            || bn.starts_with("microsoft.xna.framework")
        {
            has_fna_marker = true;
        }
        if matches!(bn, "unityplayer.dll" | "gameassembly.dll") || low.contains("il2cpp_data/") {
            has_unity_marker = true;
        }
        if matches!(bn, "love.dll" | "lua51.dll") {
            has_love_dll = true;
        }
        if low == "www/index.html" && www_index_html.is_none() {
            www_index_html = Some(rel.clone());
        }
        if low == "index.html" && root_index_html.is_none() {
            root_index_html = Some(rel.clone());
        }
        if low == "package.json" {
            has_root_package_json = true;
        }
        if bn == "nw.dll" {
            has_nw_dll = true;
        }
        if bn == "rpg_core.js" || low == "www/data/system.json" {
            has_rpgm_marker = true;
            has_rpgm_mv_marker = true;
        }
        if bn == "rmmz_core.js" || low == "data/system.json" {
            has_rpgm_marker = true;
            has_rpgm_mz_marker = true;
        }
    }

    let primary_exes: Vec<String> = {
        let filtered: Vec<String> = exe_files
            .iter()
            .filter(|p| !is_helper_exe(p))
            .cloned()
            .collect();
        if filtered.is_empty() { exe_files } else { filtered }
    };

    // 1. L1-Godot (standalone .pck or PE-embedded trailing GDPC)
    let mut godot_hit: Option<(String, DetailedGodotPck)> = None;
    for pck in pck_files.iter().take(6) {
        let info = read_godot_pck_detailed(&base_root.join(pck));
        if info.found {
            godot_hit = Some((pck.clone(), info));
            break;
        }
    }
    if godot_hit.is_none() {
        for exe in primary_exes.iter().take(6) {
            let info = read_godot_pck_detailed(&base_root.join(exe));
            if info.found {
                godot_hit = Some((exe.clone(), info));
                break;
            }
        }
    }
    if let Some((payload, info)) = godot_hit {
        let ver = format!("{}.{}.{}", info.major, info.minor, info.patch);
        let is_godot3_v1 = info.pack_format_version == 1 || info.major < 4;
        let gdpc_tag = if is_godot3_v1 {
            "GDPC v1".to_string()
        } else {
            format!("GDPC v{}", info.pack_format_version)
        };
        let is_godot_dotnet = has_godot_sharp || has_runtimeconfig;
        let runner = if info.major >= 4 { "godot4" } else { "godot3" };
        let (mut blocking, replaceable) =
            classify_unmanaged_dlls(base_root, &dll_files, &godot_replaceable_dll_stems());
        if has_gdext {
            blocking.push("*.gdextension/*.gdnlib".to_string());
        }
        if has_godot_sharp {
            blocking.push("GodotSharp.dll (C#/.NET)".to_string());
        }
        if has_runtimeconfig && !has_godot_sharp {
            blocking.push(".runtimeconfig.json (.NET/C#)".to_string());
        }
        let clean = blocking.is_empty();
        let (summary_zh, summary_en) = if clean {
            (
                format!("Godot {ver} ({gdpc_tag}) 纯 GDScript 资源包，可免 JIT 原生 ARM64 换壳"),
                format!("Godot {ver} ({gdpc_tag}) pure GDScript payload; zero-JIT ARM64 runner ready"),
            )
        } else if is_godot_dotnet {
            (
                format!(
                    "Godot {ver} ({gdpc_tag}) 为 .NET/C# 工程（{}），需回退 x86 兼容模式",
                    blocking.join(", ")
                ),
                format!(
                    "Godot {ver} ({gdpc_tag}) uses .NET/C# ({}); falling back to x86",
                    blocking.join(", ")
                ),
            )
        } else {
            (
                format!(
                    "Godot {ver} ({gdpc_tag}) 含原生扩展/托管依赖（{}），需回退 x86 兼容模式",
                    blocking.join(", ")
                ),
                format!(
                    "Godot {ver} ({gdpc_tag}) has native/managed blockers ({}); falling back to x86",
                    blocking.join(", ")
                ),
            )
        };
        return EngineInspectReport {
            ok: true,
            tier: if clean { "L1" } else { "L3" }.to_string(),
            engine: if clean {
                runner.to_string()
            } else {
                format!("{runner}_hybrid")
            },
            engine_version: ver,
            runner: if clean { runner } else { "x86_madeira" }.to_string(),
            on_device_arm_ready: clean,
            requires_x86_fallback: !clean,
            entry_payload: payload,
            embedded_pck: info.embedded,
            pck_offset: info.offset,
            pack_format_version: info.pack_format_version,
            blocking_dlls: blocking,
            replaceable_dlls: replaceable,
            summary_zh,
            summary_en,
            ..Default::default()
        };
    }

    // 2. L1-Love2D (standalone .love or PE-appended ZIP containing main.lua/conf.lua)
    let mut love_hit: Option<(String, u64, bool, bool)> = None;
    for lf in love_files.iter().take(6) {
        let fp = base_root.join(lf);
        let li = inspect_love_archive(&fp);
        if li.is_love {
            let off = find_zip_offset_in_file(&fp).unwrap_or(0);
            love_hit = Some((lf.clone(), off, false, li.requires_luasteam));
            break;
        }
    }
    if love_hit.is_none() {
        for exe in primary_exes.iter().take(6) {
            let fp = base_root.join(exe);
            let li = inspect_love_archive(&fp);
            if li.is_love {
                let off = find_zip_offset_in_file(&fp).unwrap_or(0);
                love_hit = Some((exe.clone(), off, off > 0 || has_love_dll, li.requires_luasteam));
                break;
            }
        }
    }
    if let Some((payload, zip_off, embedded_zip, req_luasteam)) = love_hit {
        let (blocking, replaceable) =
            classify_unmanaged_dlls(base_root, &dll_files, &love_replaceable_dll_stems());
        let clean = blocking.is_empty();
        return EngineInspectReport {
            ok: true,
            tier: if clean { "L1" } else { "L3" }.to_string(),
            engine: "love2d".to_string(),
            engine_version: "11/12".to_string(),
            runner: if clean { "love2d" } else { "x86_madeira" }.to_string(),
            on_device_arm_ready: clean,
            requires_x86_fallback: !clean,
            entry_payload: payload,
            embedded_love_zip: embedded_zip,
            love_zip_offset: zip_off,
            requires_luasteam: req_luasteam,
            blocking_dlls: blocking.clone(),
            replaceable_dlls: replaceable,
            summary_zh: if clean {
                "Love2D 纯 Lua 游戏包，可免 JIT 原生 ARM64 换壳".to_string()
            } else {
                format!(
                    "Love2D 含未知原生插件（{}），需回退 x86 兼容模式",
                    blocking.join(", ")
                )
            },
            summary_en: if clean {
                "Love2D payload; zero-JIT ARM64 runner ready".to_string()
            } else {
                format!(
                    "Love2D blocked by native DLL(s) ({}); falling back to x86",
                    blocking.join(", ")
                )
            },
            ..Default::default()
        };
    }

    // 3. L2-FNA / MonoGame / XNA (pure CIL managed PE + strict replaceable DLL allowlist)
    if has_fna_marker && !has_unity_marker {
        let mut chosen_exe = String::new();
        let mut is_dotnet = false;
        let mut is_il_only = false;
        for exe in primary_exes.iter().take(6) {
            let pe = inspect_pe_binary(&base_root.join(exe));
            if pe.is_pe && pe.is_dotnet {
                chosen_exe = exe.clone();
                is_dotnet = true;
                is_il_only = pe.is_il_only;
                break;
            }
        }
        if chosen_exe.is_empty() {
            for rel in &rel_files {
                if let Some(stem) = rel.strip_suffix(".runtimeconfig.json") {
                    let cand = format!("{stem}.dll");
                    if base_root.join(&cand).is_file() {
                        let pe = inspect_pe_binary(&base_root.join(&cand));
                        if pe.is_pe && pe.is_dotnet {
                            chosen_exe = cand;
                            is_dotnet = true;
                            is_il_only = pe.is_il_only;
                            break;
                        }
                    }
                }
            }
        }
        let (mut blocking, replaceable) =
            classify_unmanaged_dlls(base_root, &dll_files, &fna_replaceable_dll_stems());
        if !is_dotnet || !is_il_only {
            blocking.insert(0, "mixed-mode C++/CLI or non-CIL entrypoint".to_string());
        }
        let clean = is_dotnet && is_il_only && blocking.is_empty();
        return EngineInspectReport {
            ok: true,
            tier: if clean { "L2" } else { "L3" }.to_string(),
            engine: "fna_interp".to_string(),
            engine_version: "mono-interp".to_string(),
            runner: if clean { "fna_interp" } else { "x86_madeira" }.to_string(),
            on_device_arm_ready: clean,
            requires_x86_fallback: !clean,
            entry_payload: chosen_exe,
            is_il_only,
            blocking_dlls: blocking.clone(),
            replaceable_dlls: replaceable,
            summary_zh: if clean {
                "FNA/MonoGame 纯 IL 托管程序集，可免 JIT Mono 解释器换壳".to_string()
            } else {
                format!(
                    "FNA/MonoGame 含不可原位接管依赖（{}），需回退 x86 兼容模式",
                    blocking.join(", ")
                )
            },
            summary_en: if clean {
                "Pure-IL FNA/MonoGame assembly; zero-JIT Mono interp runner ready".to_string()
            } else {
                format!(
                    "FNA/MonoGame blocked ({}); falling back to x86",
                    blocking.join(", ")
                )
            },
            ..Default::default()
        };
    }

    // 4. L1-RPG Maker MV/MZ / NW.js WebGL (WKWebView zero-JIT runner)
    let web_entry = www_index_html.clone().or_else(|| {
        if let Some(ref root_idx) = root_index_html {
            if has_root_package_json && (has_nw_dll || has_root_game_exe || has_rpgm_marker) {
                return Some(root_idx.clone());
            }
        }
        None
    });
    if let Some(entry_html) = web_entry {
        if !has_unity_marker {
            let is_rpgm = has_rpgm_marker;
            let eng = if is_rpgm {
                "rpgmaker_mv_mz"
            } else {
                "nwjs_webgl"
            };
            let ver = if has_rpgm_mz_marker {
                "MZ"
            } else if has_rpgm_mv_marker {
                "MV"
            } else {
                "nwjs"
            };
            node_addons.sort();
            let clean = node_addons.is_empty();
            return EngineInspectReport {
                ok: true,
                tier: if clean { "L1" } else { "L3" }.to_string(),
                engine: eng.to_string(),
                engine_version: ver.to_string(),
                runner: if clean { "web_rpgm" } else { "x86_madeira" }.to_string(),
                on_device_arm_ready: clean,
                requires_x86_fallback: !clean,
                entry_payload: entry_html,
                blocking_dlls: node_addons.clone(),
                summary_zh: if clean {
                    if is_rpgm {
                        format!("RPG Maker {ver} 纯 Web 资源包，可免 JIT WKWebView 换壳")
                    } else {
                        "NW.js/WebGL 纯前端游戏包，可免 JIT WKWebView 换壳".to_string()
                    }
                } else {
                    format!(
                        "{eng} 含自定义原生 .node 扩展（{}），需回退 x86 兼容模式",
                        node_addons.join(", ")
                    )
                },
                summary_en: if clean {
                    if is_rpgm {
                        format!("RPG Maker {ver} web payload; zero-JIT WKWebView runner ready")
                    } else {
                        "NW.js/WebGL web payload; zero-JIT WKWebView runner ready".to_string()
                    }
                } else {
                    format!(
                        "{eng} blocked by native .node addon(s) ({}); falling back to x86",
                        node_addons.join(", ")
                    )
                },
                ..Default::default()
            };
        }
    }

    // 5. Unity or generic Windows x86/x86_64 fallback
    let engine = if has_unity_marker {
        if rel_files.iter().any(|p| p.to_ascii_lowercase().contains("gameassembly.dll")) {
            "unity_il2cpp"
        } else {
            "unity_mono"
        }
    } else {
        "x86_native"
    };
    let mut blocking = Vec::new();
    for rel in &dll_files {
        let bn = Path::new(rel)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        if matches!(bn.as_str(), "unityplayer.dll" | "gameassembly.dll") {
            blocking.push(rel.clone());
        }
    }
    EngineInspectReport {
        ok: true,
        tier: "L4".to_string(),
        engine: engine.to_string(),
        engine_version: String::new(),
        runner: "x86_madeira".to_string(),
        on_device_arm_ready: false,
        requires_x86_fallback: true,
        entry_payload: primary_exes.first().cloned().unwrap_or_default(),
        blocking_dlls: blocking,
        summary_zh: format!("Windows 原生程序（{engine}），需走 x86 Wine+FEX 兼容模式"),
        summary_en: format!("Windows native binary ({engine}); routed to x86 Madeira"),
        ..Default::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn minimal_pe_bytes(dotnet_il_only: bool) -> Vec<u8> {
        // Minimal valid PE32+ (64-bit) stub with optional COR20 CLI header (IL_ONLY=1).
        let mut buf = vec![0u8; 0x600];
        buf[0..2].copy_from_slice(b"MZ");
        buf[0x3C..0x40].copy_from_slice(&0x80u32.to_le_bytes());
        buf[0x80..0x84].copy_from_slice(b"PE\0\0");
        buf[0x84..0x86].copy_from_slice(&0x8664u16.to_le_bytes()); // x86_64
        buf[0x86..0x88].copy_from_slice(&1u16.to_le_bytes()); // 1 section
        buf[0x94..0x96].copy_from_slice(&0xF0u16.to_le_bytes()); // optional header size
        buf[0x96..0x98].copy_from_slice(&0x0022u16.to_le_bytes());
        // Optional Header PE32+ magic
        buf[0x98..0x9A].copy_from_slice(&0x20Bu16.to_le_bytes());
        // NumberOfRvaAndSizes = 16
        buf[0x104..0x108].copy_from_slice(&16u32.to_le_bytes());
        // Section header at 0x80 + 24 + 0xF0 = 0x188
        buf[0x188..0x190].copy_from_slice(b".text\0\0\0");
        buf[0x190..0x194].copy_from_slice(&0x400u32.to_le_bytes()); // VirtualSize
        buf[0x194..0x198].copy_from_slice(&0x1000u32.to_le_bytes()); // VirtualAddress
        buf[0x198..0x19C].copy_from_slice(&0x400u32.to_le_bytes()); // SizeOfRawData
        buf[0x19C..0x1A0].copy_from_slice(&0x200u32.to_le_bytes()); // PointerToRawData
        if dotnet_il_only {
            // DataDirectory[14] (COM descriptor) at 0x98 + 112 + 14*8 = 0x178
            buf[0x178..0x17C].copy_from_slice(&0x1000u32.to_le_bytes()); // RVA -> file off 0x200
            buf[0x17C..0x180].copy_from_slice(&0x48u32.to_le_bytes()); // Size
            // COR20 header at 0x200: cb=0x48, flags=1 (COMIMAGE_FLAGS_ILONLY)
            buf[0x200..0x204].copy_from_slice(&0x48u32.to_le_bytes());
            buf[0x210..0x214].copy_from_slice(&1u32.to_le_bytes());
        }
        buf
    }

    fn make_godot_pck_bytes(fmt: u32, maj: u32, minv: u32, pat: u32) -> Vec<u8> {
        let mut pck = Vec::new();
        pck.extend_from_slice(b"GDPC");
        pck.extend_from_slice(&fmt.to_le_bytes());
        pck.extend_from_slice(&maj.to_le_bytes());
        pck.extend_from_slice(&minv.to_le_bytes());
        pck.extend_from_slice(&pat.to_le_bytes());
        pck.extend_from_slice(&[0u8; 64]);
        pck
    }

    fn make_love_zip_bytes() -> Vec<u8> {
        let mut zbuf = Vec::new();
        {
            let mut zw = zip::ZipWriter::new(std::io::Cursor::new(&mut zbuf));
            zw.start_file("main.lua", zip::write::SimpleFileOptions::default()).unwrap();
            zw.write_all(b"function love.draw() end\n").unwrap();
            zw.finish().unwrap();
        }
        zbuf
    }

    #[test]
    fn test_godot4_embedded_pck_and_gdext_veto() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_godot_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let mut exe = minimal_pe_bytes(false);
        let pck = make_godot_pck_bytes(2, 4, 6, 3);
        let expected_off = exe.len() as u64;
        exe.extend_from_slice(&pck);
        exe.extend_from_slice(&(pck.len() as u64).to_le_bytes());
        exe.extend_from_slice(b"GDPC");
        fs::write(tmp.join("Game.exe"), &exe).unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && r.on_device_arm_ready && !r.requires_x86_fallback);
        assert_eq!(r.tier, "L1");
        assert_eq!(r.runner, "godot4");
        assert_eq!(r.engine_version, "4.6.3");
        assert!(r.embedded_pck);
        assert_eq!(r.pck_offset, expected_off);
        assert_eq!(r.pack_format_version, 2);

        fs::write(tmp.join("native.gdextension"), "[configuration]\n").unwrap();
        let r2 = inspect_game_engine(&tmp);
        assert!(!r2.on_device_arm_ready && r2.requires_x86_fallback);
        assert_eq!(r2.runner, "x86_madeira");
        assert!(r2.blocking_dlls.iter().any(|b| b.contains("gdextension")));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_love2d_fused_pe_zip_and_unknown_dll_veto() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_love_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let mut exe = minimal_pe_bytes(false);
        let off = exe.len() as u64;
        exe.extend_from_slice(&make_love_zip_bytes());
        fs::write(tmp.join("Demo.exe"), &exe).unwrap();
        fs::write(tmp.join("love.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("lua51.dll"), minimal_pe_bytes(false)).unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && r.on_device_arm_ready && !r.requires_x86_fallback);
        assert_eq!(r.tier, "L1");
        assert_eq!(r.runner, "love2d");
        assert!(r.embedded_love_zip);
        assert_eq!(r.love_zip_offset, off);

        fs::write(tmp.join("custom_closed_x64.dll"), minimal_pe_bytes(false)).unwrap();
        let r2 = inspect_game_engine(&tmp);
        assert!(!r2.on_device_arm_ready && r2.requires_x86_fallback);
        assert!(r2.blocking_dlls.iter().any(|d| d.contains("custom_closed_x64.dll")));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_fna_cil_whitelist_and_unity_fallback() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_fna_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        fs::write(tmp.join("Game.exe"), minimal_pe_bytes(true)).unwrap();
        fs::write(tmp.join("FNA.dll"), minimal_pe_bytes(true)).unwrap();
        fs::write(tmp.join("SDL2.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("FNA3D.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("FAudio.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("steam_api64.dll"), minimal_pe_bytes(false)).unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && r.on_device_arm_ready && r.is_il_only);
        assert_eq!(r.tier, "L2");
        assert_eq!(r.runner, "fna_interp");
        assert!(r.blocking_dlls.is_empty());

        fs::write(tmp.join("UnityPlayer.dll"), minimal_pe_bytes(false)).unwrap();
        let r2 = inspect_game_engine(&tmp);
        assert!(!r2.on_device_arm_ready && r2.requires_x86_fallback);
        assert_eq!(r2.runner, "x86_madeira");
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_commercial_love2d_with_luasteam_and_steam_api64() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_love_steam_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        let mut exe = minimal_pe_bytes(false);
        exe.extend_from_slice(&make_love_zip_bytes());
        fs::write(tmp.join("Balatro.exe"), &exe).unwrap();
        fs::write(tmp.join("love.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("lua51.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("luasteam.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("steam_api64.dll"), minimal_pe_bytes(false)).unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && r.on_device_arm_ready && !r.requires_x86_fallback);
        assert_eq!(r.tier, "L1");
        assert_eq!(r.runner, "love2d");
        assert!(r.blocking_dlls.is_empty());
        assert!(r.replaceable_dlls.iter().any(|d| d == "luasteam.dll"));
        assert!(r.replaceable_dlls.iter().any(|d| d == "steam_api64.dll"));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_fna_with_csteamworks_steamworks_net_and_galaxy() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_fna_steam_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        fs::write(tmp.join("Celeste.exe"), minimal_pe_bytes(true)).unwrap();
        fs::write(tmp.join("FNA.dll"), minimal_pe_bytes(true)).unwrap();
        fs::write(tmp.join("CSteamworks.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("Steamworks.NET.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("Galaxy64.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("GalaxyCSharpGlue.dll"), minimal_pe_bytes(false)).unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && r.on_device_arm_ready && r.is_il_only);
        assert_eq!(r.tier, "L2");
        assert_eq!(r.runner, "fna_interp");
        assert!(r.blocking_dlls.is_empty());
        assert!(r.replaceable_dlls.iter().any(|d| d == "CSteamworks.dll"));
        assert!(r.replaceable_dlls.iter().any(|d| d == "Steamworks.NET.dll"));
        assert!(r.replaceable_dlls.iter().any(|d| d == "Galaxy64.dll"));
        assert!(r.replaceable_dlls.iter().any(|d| d == "GalaxyCSharpGlue.dll"));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_godot3_gdpc_v1_diagnostic() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_godot3_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        fs::write(tmp.join("game.pck"), make_godot_pck_bytes(1, 3, 5, 2)).unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && r.on_device_arm_ready);
        assert_eq!(r.tier, "L1");
        assert_eq!(r.runner, "godot3");
        assert_eq!(r.pack_format_version, 1);
        assert!(r.summary_en.contains("GDPC v1"));
        assert!(r.summary_zh.contains("GDPC v1"));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_godot4_dotnet_runtimeconfig_diagnostic() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_godot4_cs_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(&tmp).unwrap();
        fs::write(tmp.join("game.pck"), make_godot_pck_bytes(2, 4, 2, 1)).unwrap();
        fs::write(tmp.join("MyGame.runtimeconfig.json"), "{}").unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && !r.on_device_arm_ready && r.requires_x86_fallback);
        assert_eq!(r.tier, "L3");
        assert_eq!(r.runner, "x86_madeira");
        assert!(r.summary_en.contains(".NET/C#"));
        assert!(r.summary_zh.contains(".NET/C#"));
        assert!(r.blocking_dlls.iter().any(|b| b.contains("runtimeconfig")));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_rpgmaker_mv_detection() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_rpgm_mv_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("www/js")).unwrap();
        fs::write(tmp.join("www/index.html"), "<html></html>").unwrap();
        fs::write(tmp.join("www/js/rpg_core.js"), "// mv").unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && r.on_device_arm_ready && !r.requires_x86_fallback);
        assert_eq!(r.tier, "L1");
        assert_eq!(r.engine, "rpgmaker_mv_mz");
        assert_eq!(r.engine_version, "MV");
        assert_eq!(r.runner, "web_rpgm");
        assert_eq!(r.entry_payload, "www/index.html");
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_rpgmaker_mz_detection() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_rpgm_mz_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("js")).unwrap();
        fs::write(tmp.join("index.html"), "<html></html>").unwrap();
        fs::write(tmp.join("package.json"), "{}").unwrap();
        fs::write(tmp.join("js/rmmz_core.js"), "// mz").unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && r.on_device_arm_ready && !r.requires_x86_fallback);
        assert_eq!(r.tier, "L1");
        assert_eq!(r.engine, "rpgmaker_mv_mz");
        assert_eq!(r.engine_version, "MZ");
        assert_eq!(r.runner, "web_rpgm");
        assert_eq!(r.entry_payload, "index.html");
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_nwjs_with_blocking_node_addon() {
        let tmp = std::env::temp_dir().join(format!("mb_eng_nwjs_node_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("lib")).unwrap();
        fs::write(tmp.join("index.html"), "<html></html>").unwrap();
        fs::write(tmp.join("package.json"), "{}").unwrap();
        fs::write(tmp.join("nw.dll"), minimal_pe_bytes(false)).unwrap();
        fs::write(tmp.join("lib/greenworks-win64.node"), b"stub").unwrap();

        let r = inspect_game_engine(&tmp);
        assert!(r.ok && !r.on_device_arm_ready && r.requires_x86_fallback);
        assert_eq!(r.tier, "L3");
        assert_eq!(r.engine, "nwjs_webgl");
        assert_eq!(r.runner, "x86_madeira");
        assert!(r.blocking_dlls.iter().any(|b| b.ends_with(".node")));
        let _ = fs::remove_dir_all(&tmp);
    }
}

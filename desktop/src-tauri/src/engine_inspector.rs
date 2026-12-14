//! Desktop-side store discovery (Steam/Epic local registry & covers) delegating core
//! L0-L5 inspection and VDF parsing to `machbox_core`.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub use machbox_core::inspector::*;
pub use machbox_core::vdf::*;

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
                    if p.is_file()
                        && (low.ends_with(".jpg") || low.ends_with(".jpeg") || low.ends_with(".png"))
                    {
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
                if appid.is_empty()
                    || installdir.is_empty()
                    || appid == "228980"
                    || !seen_ids.insert(appid.to_string())
                {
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

                let compatible =
                    matches!(compat.as_str(), "native" | "universal") || insp.repack_supported;
                let app_path_str = primary_app
                    .as_ref()
                    .map(|p| p.to_string_lossy().into_owned())
                    .unwrap_or_default();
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
            let compatible =
                matches!(compat.as_str(), "native" | "universal") || insp.repack_supported;
            let app_path_str = primary_app
                .as_ref()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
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

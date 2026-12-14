//! Pure offline L1/L2 engine repacker and Zero-Xcode Mach-O app packer.
//!
//! All Mach-O binary mutations write to a fresh temporary path first and
//! atomically `rename` onto the copied bundle target, upholding the iOS XNU
//! new-inode safety contract.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs::{self, File};
use std::io::{Cursor, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use regex::Regex;
use serde::{Deserialize, Serialize};
use uuid::Uuid;
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

use crate::archive;
use crate::gap::{self, IosSdkIndex};
use crate::inspector as ei;
use crate::macho;
use crate::scan_reservations::{self, ReservationSite};
use crate::stub;

pub const LOVE2D_OFFICIAL_URL: &str =
    "https://github.com/love2d/love/releases/download/11.5/love-11.5-macos.zip";

const LUASTEAM_OFFLINE_LUA: &str = r#"-- Auto-injected by MachBox L1 Love2D Repacker (offline Steam shim)
local luasteam = {}
local function make_noop_table(name)
  local t = {}
  setmetatable(t, {
    __call = function(...) return nil end,
    __index = function(self, key)
      local fn = function(...)
        if key == "init" or key == "storeStats" or key == "requestCurrentStats"
           or key == "setAchievement" or key == "clearAchievement"
           or key == "setStatInt" or key == "setStatFloat" then return true end
        if key == "getAchievement" then return true, false end
        if key == "getStatInt" or key == "getStatFloat" then return true, 0 end
        if key == "getPersonaName" then return "Player" end
        if key == "getCurrentGameLanguage" then return "english" end
        if key == "getSteamID" then
          return setmetatable({ id = "76561197960287930" }, {
            __tostring = function() return "76561197960287930" end
          })
        end
        if key == "parseUint64" then return "76561197960287930" end
        if key == "loggedOn" or key == "isSubscribedApp" or key == "isDlcInstalled" then return true end
        if key == "isOverlayEnabled" or key == "isSteamInBigPictureMode" or key == "isSteamRunningOnSteamDeck" then return false end
        return nil
      end
      rawset(self, key, fn)
      return fn
    end
  })
  return t
end
function luasteam.init() return true end
function luasteam.shutdown() end
function luasteam.runCallbacks() end
for _, nm in ipairs({"user","userStats","friends","apps","utils","core","extra","input","ugc","remoteStorage"}) do
  luasteam[nm] = make_noop_table(nm)
end
setmetatable(luasteam, {
  __index = function(self, k)
    if k == "is" or k == "is_a" or k == "super" or k == "class" then return nil end
    local sub = make_noop_table(k)
    rawset(self, k, sub)
    return sub
  end
})
return luasteam
"#;

const HTTPS_OFFLINE_LUA: &str = r#"-- Auto-injected by MachBox L1 Love2D Repacker (offline https shim)
local https = {}
function https.request(url, options)
  return 0, "", {}
end
return https
"#;

const GODOT_STEAM_OFFLINE_GD: &str = r#"# Auto-injected by MachBox L1 Godot Repacker (offline GodotSteam autoload stub)
extends Node
const _OFFLINE_STEAM_ID := 76561197960287930
func steamInit(_retrieve_stats: bool = true) -> Dictionary:
	return {"status": 1, "verbal": "Steamworks active (MachBox offline stub)."}
func steamInitEx(_retrieve_stats: bool = true, _app_id: int = 0) -> Dictionary:
	return {"status": 0, "verbal": "Steamworks active (MachBox offline stub)."}
func isSteamRunning() -> bool:
	return true
func run_callbacks() -> void:
	pass
func getSteamID() -> int:
	return _OFFLINE_STEAM_ID
func getPersonaName() -> String:
	return "Player"
func getCurrentGameLanguage() -> String:
	return "english"
func isSubscribed() -> bool:
	return true
func isSubscribedApp(_app_id: int = 0) -> bool:
	return true
func isDlcInstalled(_dlc_id: int = 0) -> bool:
	return true
"#;

#[derive(Clone, Debug, Default)]
pub struct LocalRunnerPaths {
    pub love_app: Option<PathBuf>,
    pub godot_app: Option<PathBuf>,
    pub rpgmaker_host: Option<PathBuf>,
    pub fna_host_app: Option<PathBuf>,
    pub renpy_app: Option<PathBuf>,
    pub gamemaker_runner: Option<PathBuf>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RepackResult {
    pub engine: String,
    pub engine_version: String,
    pub game_name: String,
    pub out_app: PathBuf,
    pub injected_shims: Vec<String>,
    pub manifest_path: PathBuf,
}

#[derive(Clone, Debug)]
pub struct MachoPackConfig {
    pub mac_app: PathBuf,
    pub orig_source: PathBuf,
    pub out_game_dir: PathBuf,
    pub zip_out: Option<PathBuf>,
    pub artwork: Option<PathBuf>,
    pub steam_app_id: String,
    pub allow_network: bool,
    pub cold_boot: bool,
    pub bounded_reservations: bool,
    pub hardware_profile: Option<serde_json::Value>,
    pub repack_meta: Option<(String, String, Vec<String>, String)>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct PackResult {
    pub out_dir: String,
    pub zip_path: String,
    pub manifest: serde_json::Value,
    pub shims_count: usize,
    pub reservation_sites_count: usize,
}

pub fn safe_bundle_name(name: &str) -> String {
    let cleaned: String = name
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, ' ' | '_' | '.' | '-'))
        .collect();
    let trimmed = cleaned.trim_matches(|c| c == ' ' || c == '.').to_string();
    if trimmed.is_empty() {
        "RepackedGame".to_string()
    } else {
        trimmed
    }
}

pub fn safe_bundle_id(name: &str) -> String {
    let mut slug = String::new();
    let mut last_dash = false;
    for ch in name.chars() {
        if ch.is_ascii_alphanumeric() {
            slug.push(ch.to_ascii_lowercase());
            last_dash = false;
        } else if !last_dash && !slug.is_empty() {
            slug.push('-');
            last_dash = true;
        }
    }
    let trimmed = slug.trim_matches('-');
    let take = if trimmed.is_empty() {
        "game"
    } else {
        &trimmed[..trimmed.len().min(40)]
    };
    format!("com.machbox.repack.{take}")
}

pub fn copy_dir_deref(src: &Path, dst: &Path, skip_names: &[&str]) -> Result<(), String> {
    fs::create_dir_all(dst).map_err(|e| format!("create dir {}: {e}", dst.display()))?;
    for entry in fs::read_dir(src).map_err(|e| format!("read dir {}: {e}", src.display()))? {
        let entry = entry.map_err(|e| e.to_string())?;
        let fname = entry.file_name().to_string_lossy().into_owned();
        if fname.starts_with("._") || skip_names.iter().any(|s| s.eq_ignore_ascii_case(&fname)) {
            continue;
        }
        let sp = entry.path();
        let dp = dst.join(&fname);
        let meta = fs::metadata(&sp);
        match meta {
            Ok(m) if m.is_dir() => copy_dir_deref(&sp, &dp, skip_names)?,
            Ok(_) => {
                fs::copy(&sp, &dp)
                    .map_err(|e| format!("copy {} -> {}: {e}", sp.display(), dp.display()))?;
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    if let Ok(m2) = fs::metadata(&sp) {
                        let _ = fs::set_permissions(&dp, fs::Permissions::from_mode(m2.permissions().mode()));
                    }
                }
            }
            Err(_) => {}
        }
    }
    Ok(())
}

pub fn flatten_framework(fw: &Path) -> Result<(), String> {
    let versions_dir = fw.join("Versions");
    if !versions_dir.is_dir() {
        return Ok(());
    }
    let cur = versions_dir.join("Current");
    let mut real: Option<PathBuf> = None;
    if let Ok(canon) = fs::canonicalize(&cur) {
        if canon.is_dir() {
            real = Some(canon);
        }
    } else if cur.is_file() && fs::metadata(&cur).map(|m| m.len() < 64).unwrap_or(false) {
        if let Ok(target) = fs::read_to_string(&cur) {
            let cand = versions_dir.join(target.trim());
            if cand.is_dir() {
                real = Some(cand);
            }
        }
    }
    if real.is_none() {
        if let Ok(rd) = fs::read_dir(&versions_dir) {
            let mut entries: Vec<_> = rd.flatten().map(|e| e.path()).collect();
            entries.sort();
            for p in entries {
                if p.file_name().and_then(|s| s.to_str()) != Some("Current") && p.is_dir() {
                    real = Some(p);
                    break;
                }
            }
        }
    }
    let Some(real_dir) = real.filter(|p| p.is_dir()) else {
        return Ok(());
    };

    if let Ok(rd) = fs::read_dir(fw) {
        for ent in rd.flatten() {
            let p = ent.path();
            if p.file_name().and_then(|s| s.to_str()) == Some("Versions") {
                continue;
            }
            let is_sym = fs::symlink_metadata(&p)
                .map(|m| m.file_type().is_symlink())
                .unwrap_or(false);
            if is_sym {
                let _ = fs::remove_file(&p).or_else(|_| fs::remove_dir_all(&p));
            } else if p.is_file()
                && fs::metadata(&p).map(|m| m.len() < 256).unwrap_or(false)
                && !macho::is_macho_binary(&p)
            {
                if let Ok(raw) = fs::read(&p) {
                    let s = String::from_utf8_lossy(&raw);
                    if s.contains("Versions/")
                        || s.starts_with("Resources/")
                        || s.starts_with("Headers/")
                    {
                        let _ = fs::remove_file(&p);
                    }
                }
            }
        }
    }

    copy_dir_deref(&real_dir, fw, &[])?;
    let _ = fs::remove_dir_all(&versions_dir);
    let res_plist = fw.join("Resources").join("Info.plist");
    let top_plist = fw.join("Info.plist");
    if res_plist.is_file() && !top_plist.exists() {
        let _ = fs::copy(&res_plist, &top_plist);
    }
    let _ = fs::remove_dir_all(fw.join("_CodeSignature"));
    Ok(())
}

pub fn repair_framework_symlinks_in_app(app_path: &Path) {
    let fws: Vec<PathBuf> = WalkDir::new(app_path)
        .into_iter()
        .flatten()
        .filter(|e| e.file_type().is_dir() && e.file_name().to_string_lossy().ends_with(".framework"))
        .map(|e| e.path().to_path_buf())
        .collect();
    for fw in fws {
        let _ = flatten_framework(&fw);
    }
}

pub fn extract_zip_preserving_frameworks(zip_path: &Path, dest: &Path) -> Result<(), String> {
    let f = File::open(zip_path).map_err(|e| format!("open zip {}: {e}", zip_path.display()))?;
    let mut zf = ZipArchive::new(f).map_err(|e| format!("bad zip {}: {e}", zip_path.display()))?;
    let mut symlinks: Vec<(PathBuf, String)> = Vec::new();
    for i in 0..zf.len() {
        let mut ent = zf.by_index(i).map_err(|e| e.to_string())?;
        let raw_name = ent.name_raw();
        let utf8_flag = std::str::from_utf8(raw_name).is_ok()
            && ent.name() == std::str::from_utf8(raw_name).unwrap_or("");
        let decoded = archive::decode_zip_entry_name_utf8_nfc(raw_name, utf8_flag);
        if decoded.trim_matches(['/', '\\']).is_empty() {
            continue;
        }
        let Ok(rel) = archive::sanitize_archive_rel_path(&decoded) else {
            continue;
        };
        let mode = ent.unix_mode().unwrap_or(0);
        if (mode & 0o170000) == 0o120000 {
            let mut target = String::new();
            let _ = ent.read_to_string(&mut target);
            symlinks.push((rel, target.trim().to_string()));
            continue;
        }
        let out_p = dest.join(&rel);
        if ent.is_dir() || decoded.ends_with('/') {
            fs::create_dir_all(&out_p).map_err(|e| e.to_string())?;
            continue;
        }
        if let Some(par) = out_p.parent() {
            fs::create_dir_all(par).map_err(|e| e.to_string())?;
        }
        let mut out_f = File::create(&out_p).map_err(|e| e.to_string())?;
        std::io::copy(&mut ent, &mut out_f).map_err(|e| e.to_string())?;
        #[cfg(unix)]
        if (mode & 0o777) != 0 {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&out_p, fs::Permissions::from_mode(mode & 0o777));
        }
    }
    repair_framework_symlinks_in_app(dest);
    for (rel, target) in symlinks {
        let link_p = dest.join(&rel);
        if link_p.exists() {
            continue;
        }
        if let Some(par) = link_p.parent() {
            let resolved = par.join(target.replace('/', std::path::MAIN_SEPARATOR_STR));
            if resolved.is_file() {
                let _ = fs::copy(&resolved, &link_p);
            } else if resolved.is_dir() {
                let _ = copy_dir_deref(&resolved, &link_p, &[]);
            }
        }
    }
    Ok(())
}

pub fn is_valid_arm64_love_app(app: &Path) -> bool {
    let info_p = app.join("Contents/Info.plist");
    if !info_p.is_file() {
        return false;
    }
    let Ok(val) = plist::Value::from_file(&info_p) else {
        return false;
    };
    let Some(exe) = val
        .as_dictionary()
        .and_then(|d| d.get("CFBundleExecutable"))
        .and_then(|v| v.as_string())
    else {
        return false;
    };
    let exe_p = app.join("Contents/MacOS").join(exe);
    exe_p.is_file()
        && macho::macho_archs(&exe_p).iter().any(|a| a == "arm64")
        && app.join("Contents/Frameworks/love.framework").is_dir()
}

pub fn godot_tag_for_version(ver: &str) -> String {
    let nums: Vec<u32> = ver.split('.').filter_map(|p| p.parse::<u32>().ok()).collect();
    let maj = nums.first().copied().unwrap_or(4);
    let min = nums.get(1).copied().unwrap_or(0);
    match (maj, min) {
        (3, 5) => "3.5.3-stable".into(),
        (3, 6) => "3.6-stable".into(),
        (4, 0) => "4.0.4-stable".into(),
        (4, 1) => "4.1.4-stable".into(),
        (4, 2) => "4.2.2-stable".into(),
        (4, 3) => "4.3-stable".into(),
        (4, 4) => "4.4.1-stable".into(),
        (4, 5) => "4.5.1-stable".into(),
        _ if nums.len() >= 3 => format!("{maj}.{min}.{}-stable", nums[2]),
        _ => "4.3-stable".into(),
    }
}

fn write_game_manifest(
    out_dir: &Path,
    game_name: &str,
    engine: &str,
    engine_version: &str,
    tier: &str,
    execution_mode: ei::ExecutionMode,
    injected_shims: &[String],
    extra: serde_json::Value,
) -> Result<PathBuf, String> {
    let id_slug: String = game_name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect::<String>()
        .trim_matches('_')
        .to_string();
    let game_id = if id_slug.is_empty() {
        "repacked_game".to_string()
    } else {
        id_slug
    };
    let mut manifest = serde_json::json!({
        "id": game_id,
        "name": game_name,
        "tier": tier,
        "execution_mode": execution_mode,
        "repack": {
            "engine": engine,
            "engine_version": engine_version,
            "injected_shims": injected_shims,
        },
    });
    if let (Some(dst_obj), Some(src_obj)) = (manifest.as_object_mut(), extra.as_object()) {
        for (k, v) in src_obj {
            dst_obj.insert(k.clone(), v.clone());
        }
    }
    let mp = out_dir.join("game_manifest.json");
    fs::write(&mp, serde_json::to_string_pretty(&manifest).unwrap_or_default())
        .map_err(|e| format!("write manifest {}: {e}", mp.display()))?;
    Ok(mp)
}

pub fn repack_love2d_offline(
    source_path: &Path,
    out_app: &Path,
    love_runner_app: &Path,
) -> Result<RepackResult, String> {
    let mut cands = Vec::new();
    if source_path.is_file() {
        cands.push(source_path.to_path_buf());
    } else {
        for e in WalkDir::new(source_path).into_iter().flatten() {
            if e.file_type().is_file() {
                let low = e.file_name().to_string_lossy().to_lowercase();
                if low.ends_with(".love") || low.ends_with(".exe") {
                    cands.push(e.path().to_path_buf());
                }
            }
        }
        cands.sort_by_key(|p| !p.to_string_lossy().to_lowercase().ends_with(".love"));
    }
    let mut love_src: Option<PathBuf> = None;
    for c in cands {
        if ei::inspect_love_archive(&c).is_love {
            love_src = Some(c);
            break;
        }
    }
    let love_src =
        love_src.ok_or_else(|| format!("未在 {} 中找到有效的 Love2D 游戏包", source_path.display()))?;
    let zip_off = ei::find_zip_offset_in_file(&love_src)
        .ok_or_else(|| format!("无法定位 Love2D ZIP 数据区: {}", love_src.display()))?;

    let runner_app = if is_valid_arm64_love_app(source_path) {
        source_path
    } else {
        love_runner_app
    };
    if !is_valid_arm64_love_app(runner_app) {
        return Err(format!("无效的 LÖVE ARM64 宿主模板: {}", runner_app.display()));
    }
    let raw_stem = source_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("LoveGame");
    let game_name = safe_bundle_name(raw_stem);

    let _ = fs::remove_dir_all(out_app);
    copy_dir_deref(runner_app, out_app, &["_CodeSignature"])?;
    repair_framework_symlinks_in_app(out_app);
    for sub in ["MacOS", "Frameworks", "Resources"] {
        let sd = out_app.join("Contents").join(sub);
        if let Ok(rd) = fs::read_dir(&sd) {
            for ent in rd.flatten() {
                let fn_low = ent.file_name().to_string_lossy().to_lowercase();
                if matches!(
                    fn_low.as_str(),
                    "luasteam.so" | "luasteam.dylib" | "https.so" | "libsteam_api.dylib"
                ) || fn_low.ends_with(".love")
                {
                    let _ = fs::remove_file(ent.path());
                }
            }
        }
    }

    let res_dir = out_app.join("Contents/Resources");
    fs::create_dir_all(&res_dir).map_err(|e| e.to_string())?;
    let dst_love = res_dir.join(format!("{game_name}.love"));

    let raw_all = fs::read(&love_src).map_err(|e| e.to_string())?;
    let raw_zip = &raw_all[zip_off as usize..];
    let mut zin = ZipArchive::new(Cursor::new(raw_zip)).map_err(|e| e.to_string())?;
    let mut has_luasteam = false;
    let mut has_https = false;
    for i in 0..zin.len() {
        if let Ok(e) = zin.by_index(i) {
            let low = e.name().to_lowercase();
            if low == "luasteam.lua" {
                has_luasteam = true;
            }
            if low == "https.lua" {
                has_https = true;
            }
        }
    }
    let mut injected = Vec::new();
    if has_luasteam && has_https {
        fs::write(&dst_love, raw_zip).map_err(|e| e.to_string())?;
    } else {
        let out_f = File::create(&dst_love).map_err(|e| e.to_string())?;
        let mut zout = ZipWriter::new(out_f);
        for i in 0..zin.len() {
            let mut ent = zin.by_index(i).map_err(|e| e.to_string())?;
            if ent.is_dir() {
                continue;
            }
            let name = ent.name().to_string();
            let mut buf = Vec::new();
            ent.read_to_end(&mut buf).map_err(|e| e.to_string())?;
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            zout.start_file(&name, opts).map_err(|e| e.to_string())?;
            zout.write_all(&buf).map_err(|e| e.to_string())?;
        }
        let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
        if !has_luasteam {
            zout.start_file("luasteam.lua", opts).map_err(|e| e.to_string())?;
            zout.write_all(LUASTEAM_OFFLINE_LUA.as_bytes())
                .map_err(|e| e.to_string())?;
            injected.push("luasteam.lua".to_string());
        }
        if !has_https {
            zout.start_file("https.lua", opts).map_err(|e| e.to_string())?;
            zout.write_all(HTTPS_OFFLINE_LUA.as_bytes())
                .map_err(|e| e.to_string())?;
            injected.push("https.lua".to_string());
        }
        zout.finish().map_err(|e| e.to_string())?;
    }

    // Disable JIT warmup loops inside love.framework/love before jit.off()
    let love_fw = out_app.join("Contents/Frameworks/love.framework");
    if love_fw.is_dir() {
        let needle = b"for i=1, 100 do end";
        let repl = b"jit.off()          ";
        for ent in WalkDir::new(&love_fw).into_iter().flatten() {
            if ent.file_type().is_file() && ent.file_name().to_string_lossy() == "love" {
                if let Ok(raw) = fs::read(ent.path()) {
                    if let Some(pos) = raw.windows(needle.len()).position(|w| w == needle) {
                        let mut patched = raw;
                        let mut start = pos;
                        while let Some(p) = patched[start..].windows(needle.len()).position(|w| w == needle) {
                            let abs = start + p;
                            patched[abs..abs + repl.len()].copy_from_slice(repl);
                            start = abs + repl.len();
                        }
                        let _ = fs::write(ent.path(), patched);
                    }
                }
            }
        }
    }

    let info_p = out_app.join("Contents/Info.plist");
    let mut info = plist::Value::from_file(&info_p).map_err(|e| e.to_string())?;
    if let Some(dict) = info.as_dictionary_mut() {
        dict.insert("CFBundleName".to_string(), plist::Value::String(game_name.clone()));
        dict.insert(
            "CFBundleDisplayName".to_string(),
            plist::Value::String(game_name.clone()),
        );
        dict.insert(
            "CFBundleIdentifier".to_string(),
            plist::Value::String(safe_bundle_id(&game_name)),
        );
        dict.remove("UTExportedTypeDeclarations");
    }
    info.to_file_xml(&info_p).map_err(|e| e.to_string())?;

    let mp = write_game_manifest(
        out_app,
        &game_name,
        "love2d",
        "11.5",
        "L1",
        ei::ExecutionMode::ArmRepack,
        &injected,
        serde_json::json!({}),
    )?;

    Ok(RepackResult {
        engine: "love2d".to_string(),
        engine_version: "11.5".to_string(),
        game_name,
        out_app: out_app.to_path_buf(),
        injected_shims: injected,
        manifest_path: mp,
    })
}

pub fn repack_rpgmaker_offline(
    source_path: &Path,
    out_app: &Path,
    rpgmaker_host_bin: Option<&Path>,
) -> Result<RepackResult, String> {
    let mv_www = source_path.join("www");
    let (www_src, variant) =
        if mv_www.join("index.html").is_file() && mv_www.join("js/rpg_core.js").is_file() {
            (mv_www, "rpgmaker_mv")
        } else if mv_www.join("package.json").is_file() && mv_www.join("index.html").is_file() {
            (mv_www, "rpgmaker_mv")
        } else if source_path.join("index.html").is_file() && source_path.join("js/rpg_core.js").is_file() {
            (source_path.to_path_buf(), "rpgmaker_mv")
        } else if source_path.join("index.html").is_file() && source_path.join("js/rmmz_core.js").is_file() {
            (source_path.to_path_buf(), "rpgmaker_mz")
        } else {
            return Err(
                "未找到 RPG Maker MV/MZ 的网页资源目录 (index.html + rpg_core.js/rmmz_core.js)"
                    .to_string(),
            );
        };

    let raw_stem = source_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("RpgMakerGame");
    let game_name = safe_bundle_name(raw_stem);
    let _ = fs::remove_dir_all(out_app);

    let res_www = if let Some(host_bin) = rpgmaker_host_bin.filter(|p| p.is_file()) {
        let macos_dir = out_app.join("Contents/MacOS");
        fs::create_dir_all(&macos_dir).map_err(|e| e.to_string())?;
        let dst_exe = macos_dir.join("RpgMakerHost");
        fs::copy(host_bin, &dst_exe).map_err(|e| e.to_string())?;
        let mut dict = plist::Dictionary::new();
        dict.insert("CFBundleExecutable".into(), "RpgMakerHost".into());
        dict.insert("CFBundleName".into(), game_name.clone().into());
        dict.insert("CFBundleDisplayName".into(), game_name.clone().into());
        dict.insert("CFBundleIdentifier".into(), safe_bundle_id(&game_name).into());
        dict.insert("CFBundlePackageType".into(), "APPL".into());
        dict.insert("CFBundleShortVersionString".into(), "1.0".into());
        dict.insert("CFBundleVersion".into(), "1".into());
        plist::Value::Dictionary(dict)
            .to_file_xml(out_app.join("Contents/Info.plist"))
            .map_err(|e| e.to_string())?;
        out_app.join("Contents/Resources/www")
    } else {
        fs::create_dir_all(out_app).map_err(|e| e.to_string())?;
        out_app.join("www")
    };

    // Copy web payload skipping x86/NW.js native binaries
    for entry in WalkDir::new(&www_src).into_iter().flatten() {
        if !entry.file_type().is_file() {
            continue;
        }
        let Ok(rel) = entry.path().strip_prefix(&www_src) else {
            continue;
        };
        let rel_low = rel.to_string_lossy().to_lowercase();
        if rel_low.contains("locales/")
            || rel_low.contains("swiftshader/")
            || rel_low.contains("_codesignature")
            || rel_low.contains("nwjs/")
        {
            continue;
        }
        if [".exe", ".dll", ".pak", ".bin", ".so", ".dylib"]
            .iter()
            .any(|ext| rel_low.ends_with(ext))
        {
            continue;
        }
        let dst = res_www.join(rel);
        if let Some(par) = dst.parent() {
            let _ = fs::create_dir_all(par);
        }
        fs::copy(entry.path(), &dst).map_err(|e| e.to_string())?;
    }

    let mp = write_game_manifest(
        out_app,
        &game_name,
        variant,
        "",
        "L1",
        ei::ExecutionMode::ArmRepack,
        &[],
        serde_json::json!({ "www_rel": "www" }),
    )?;

    Ok(RepackResult {
        engine: variant.to_string(),
        engine_version: String::new(),
        game_name,
        out_app: out_app.to_path_buf(),
        injected_shims: Vec::new(),
        manifest_path: mp,
    })
}

pub fn find_godot_pck_source(
    source_path: &Path,
    index: &ei::CompatIndex,
) -> Result<(PathBuf, ei::GodotPckInfo), String> {
    let mut cands = Vec::new();
    if source_path.is_file() {
        cands.push(source_path.to_path_buf());
    } else {
        for e in WalkDir::new(source_path).into_iter().flatten() {
            if e.file_type().is_file() {
                let low = e.file_name().to_string_lossy().to_lowercase();
                if low.ends_with(".pck") || low.ends_with(".exe") {
                    cands.push(e.path().to_path_buf());
                }
            }
        }
        cands.sort_by_key(|p| !p.to_string_lossy().to_lowercase().ends_with(".pck"));
    }
    for c in cands {
        let gi = ei::inspect_godot_pck(&c, Some(&index.official_godot_minors));
        if gi.is_godot_pck {
            return Ok((c, gi));
        }
    }
    Err("未找到有效的 Godot .pck 资源包".to_string())
}

pub fn repack_godot_offline(
    source_path: &Path,
    out_app: &Path,
    godot_runner_app: &Path,
    index: &ei::CompatIndex,
) -> Result<RepackResult, String> {
    let (pck_src, gi) = find_godot_pck_source(source_path, index)?;
    if !godot_runner_app.join("Contents/Info.plist").is_file() {
        return Err(format!(
            "无效的 Godot 运行模板: {}",
            godot_runner_app.display()
        ));
    }

    let raw_stem = source_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("GodotGame");
    let game_name = safe_bundle_name(raw_stem);
    let _ = fs::remove_dir_all(out_app);
    copy_dir_deref(godot_runner_app, out_app, &["_CodeSignature"])?;
    repair_framework_symlinks_in_app(out_app);

    let info_p = out_app.join("Contents/Info.plist");
    let mut info = plist::Value::from_file(&info_p).map_err(|e| e.to_string())?;
    let exe = info
        .as_dictionary()
        .and_then(|d| d.get("CFBundleExecutable"))
        .and_then(|v| v.as_string())
        .unwrap_or("Godot")
        .to_string();
    let res_dir = out_app.join("Contents/Resources");
    fs::create_dir_all(&res_dir).map_err(|e| e.to_string())?;
    let dst_pck = res_dir.join(format!("{exe}.pck"));

    if gi.embedded {
        let mut f = File::open(&pck_src).map_err(|e| e.to_string())?;
        f.seek(SeekFrom::Start(gi.pck_offset))
            .map_err(|e| e.to_string())?;
        let mut out_f = File::create(&dst_pck).map_err(|e| e.to_string())?;
        let mut rem = gi.pck_size;
        let mut buf = vec![0u8; 1 << 20];
        while rem > 0 {
            let take = rem.min(buf.len() as u64) as usize;
            let n = f.read(&mut buf[..take]).map_err(|e| e.to_string())?;
            if n == 0 {
                break;
            }
            out_f.write_all(&buf[..n]).map_err(|e| e.to_string())?;
            rem -= n as u64;
        }
        // Rebase GDPC v2 file_base offset
        if gi.pck_offset > 0 {
            if let Ok(mut raw) = fs::read(&dst_pck) {
                if raw.len() >= 32 && &raw[0..4] == b"GDPC" {
                    let ver = u32::from_le_bytes(raw[4..8].try_into().unwrap());
                    let flags = u32::from_le_bytes(raw[20..24].try_into().unwrap());
                    let fbase = u64::from_le_bytes(raw[24..32].try_into().unwrap());
                    if ver >= 2 && (flags & 0x2) == 0 && fbase >= gi.pck_offset {
                        raw[24..32].copy_from_slice(&(fbase - gi.pck_offset).to_le_bytes());
                        let _ = fs::write(&dst_pck, raw);
                    }
                }
            }
        }
    } else {
        fs::copy(&pck_src, &dst_pck).map_err(|e| e.to_string())?;
    }

    let mut injected = Vec::new();
    let macos_dir = out_app.join("Contents/MacOS");
    let override_p = macos_dir.join("override.cfg");
    if gi.major == 3 {
        let _ = fs::write(&override_p, "[rendering]\nquality/filters/msaa=0\n");
    } else if gi.major >= 4 {
        let pck_bytes = fs::read(&dst_pck).unwrap_or_default();
        let needs_steam = pck_bytes.windows(10).any(|w| w == b"GodotSteam")
            && !pck_bytes.windows(15).any(|w| w == b"autoload/Steam\0");
        if needs_steam {
            let _ = fs::write(out_app.join("_machbox_steam_stub.gd"), GODOT_STEAM_OFFLINE_GD);
            let _ = fs::write(
                macos_dir.join("_machbox_steam_stub.gd"),
                GODOT_STEAM_OFFLINE_GD,
            );
            let _ = fs::write(
                &override_p,
                "[autoload]\nSteam=\"*res://_machbox_steam_stub.gd\"\n",
            );
            injected.push("_machbox_steam_stub.gd".to_string());
        }
    }

    if let Some(dict) = info.as_dictionary_mut() {
        dict.insert("CFBundleName".into(), game_name.clone().into());
        dict.insert("CFBundleDisplayName".into(), game_name.clone().into());
        dict.insert("CFBundleIdentifier".into(), safe_bundle_id(&game_name).into());
    }
    info.to_file_xml(&info_p).map_err(|e| e.to_string())?;

    let engine = format!("godot{}", gi.major);
    let mp = write_game_manifest(
        out_app,
        &game_name,
        &engine,
        &gi.godot_version,
        "L1",
        ei::ExecutionMode::ArmRepack,
        &injected,
        serde_json::json!({}),
    )?;

    Ok(RepackResult {
        engine,
        engine_version: gi.godot_version,
        game_name,
        out_app: out_app.to_path_buf(),
        injected_shims: injected,
        manifest_path: mp,
    })
}

pub fn repack_renpy_offline(
    source_path: &Path,
    out_dir: &Path,
    renpy_runner_app: Option<&Path>,
) -> Result<RepackResult, String> {
    let raw_stem = source_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("RenpyGame");
    let game_name = safe_bundle_name(raw_stem);
    let _ = fs::remove_dir_all(out_dir);

    let dst_game = if let Some(runner) = renpy_runner_app.filter(|p| p.is_dir()) {
        copy_dir_deref(runner, out_dir, &["_CodeSignature"])?;
        repair_framework_symlinks_in_app(out_dir);
        out_dir.join("Contents/Resources/autorun/game")
    } else {
        fs::create_dir_all(out_dir).map_err(|e| e.to_string())?;
        out_dir.join("game")
    };
    fs::create_dir_all(&dst_game).map_err(|e| e.to_string())?;

    let src_game = if source_path.join("game").is_dir() {
        source_path.join("game")
    } else {
        source_path.to_path_buf()
    };
    let mut copied_payload = 0usize;
    for ent in WalkDir::new(&src_game).into_iter().flatten() {
        if !ent.file_type().is_file() {
            continue;
        }
        let Ok(rel) = ent.path().strip_prefix(&src_game) else {
            continue;
        };
        let low = ent.file_name().to_string_lossy().to_lowercase();
        if [".exe", ".dll", ".so", ".dylib"].iter().any(|ext| low.ends_with(ext)) {
            continue;
        }
        let dp = dst_game.join(rel);
        if let Some(par) = dp.parent() {
            let _ = fs::create_dir_all(par);
        }
        fs::copy(ent.path(), &dp).map_err(|e| e.to_string())?;
        if low.ends_with(".rpa") || low.ends_with(".rpyb") || low.ends_with(".rpyc") || low.ends_with(".rpy") {
            copied_payload += 1;
        }
    }
    if copied_payload == 0 {
        return Err("未在目录中找到 Ren'Py (.rpa/.rpyb/.rpy/.rpyc) 游戏资源".to_string());
    }

    let mp = write_game_manifest(
        out_dir,
        &game_name,
        "renpy",
        "",
        "L1",
        ei::ExecutionMode::ArmRepack,
        &[],
        serde_json::json!({ "game_rel": "game" }),
    )?;
    Ok(RepackResult {
        engine: "renpy".to_string(),
        engine_version: String::new(),
        game_name,
        out_app: out_dir.to_path_buf(),
        injected_shims: Vec::new(),
        manifest_path: mp,
    })
}

pub fn repack_fna_offline(
    source_path: &Path,
    out_dir: &Path,
    fna_runner_app: Option<&Path>,
) -> Result<RepackResult, String> {
    let game_root = if source_path.is_file() {
        source_path.parent().unwrap_or(source_path).to_path_buf()
    } else {
        source_path.to_path_buf()
    };

    let mut files: Vec<String> = fs::read_dir(&game_root)
        .map_err(|e| e.to_string())?
        .flatten()
        .filter(|e| e.path().is_file())
        .map(|e| e.file_name().to_string_lossy().into_owned())
        .collect();
    files.sort();

    let mut entry_rel = None;
    for fn_name in &files {
        if let Some(stem) = fn_name.strip_suffix(".runtimeconfig.json") {
            let cand = format!("{stem}.dll");
            if let Some(actual) = files.iter().find(|f| f.eq_ignore_ascii_case(&cand)) {
                entry_rel = Some(actual.clone());
                break;
            }
        }
    }
    if entry_rel.is_none() {
        for fn_name in &files {
            let low = fn_name.to_lowercase();
            if low.ends_with(".exe") && !low.contains("crash") && !low.contains("unins") {
                let pe = ei::inspect_pe_binary(&game_root.join(fn_name));
                if pe.is_pe && pe.is_dotnet && pe.is_il_only {
                    entry_rel = Some(fn_name.clone());
                    break;
                }
            }
        }
    }
    let entry_rel = entry_rel.ok_or_else(|| "未找到纯 .NET IL 入口程序集 (.exe/.dll)".to_string())?;

    let raw_stem = source_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("FNAGame");
    let game_name = safe_bundle_name(raw_stem);
    let _ = fs::remove_dir_all(out_dir);

    let (res_dir, dst_game) = if let Some(runner_app) = fna_runner_app {
        let runner_exe = runner_app.join("Contents/MacOS/FNAHost");
        if !runner_app.is_dir() || !runner_exe.is_file() {
            return Err("FNA/MonoGame L2 换壳需要有效的 FNAHost.app 底座".to_string());
        }
        copy_dir_deref(runner_app, out_dir, &["_CodeSignature"])?;
        repair_framework_symlinks_in_app(out_dir);
        let rd = out_dir.join("Contents/Resources");
        (rd.clone(), rd.join("game"))
    } else {
        fs::create_dir_all(out_dir).map_err(|e| e.to_string())?;
        (out_dir.to_path_buf(), out_dir.join("game"))
    };
    fs::create_dir_all(&dst_game).map_err(|e| e.to_string())?;

    let mut fmod_dependency = false;
    let skip_dirs: HashSet<&str> = [
        "_codesignature",
        "__pycache__",
        ".git",
        "x64",
        "x86",
        "lib64",
        "lib",
        "win-x64",
        "win-x86",
        "win-arm64",
        "linux-x64",
        "linux-arm64",
        "osx-x64",
        "osx",
    ]
    .into_iter()
    .collect();
    for ent in WalkDir::new(&game_root).into_iter().flatten() {
        let Ok(rel) = ent.path().strip_prefix(&game_root) else {
            continue;
        };
        if rel
            .components()
            .any(|c| skip_dirs.contains(c.as_os_str().to_string_lossy().to_lowercase().as_str()))
        {
            continue;
        }
        if ent.file_type().is_file() {
            let low = ent.file_name().to_string_lossy().to_lowercase();
            if low.starts_with("fmod") && low.ends_with(".dll") {
                fmod_dependency = true;
            }
            if low.ends_with(".so") || low.ends_with(".pdb") || low.ends_with(".xml") {
                continue;
            }
            if low.ends_with(".dll") || low.ends_with(".exe") {
                let pe = ei::inspect_pe_binary(ent.path());
                if pe.is_pe && !pe.is_dotnet {
                    continue;
                }
            }
            let dp = dst_game.join(rel);
            if let Some(par) = dp.parent() {
                let _ = fs::create_dir_all(par);
            }
            let _ = fs::copy(ent.path(), &dp);
        }
    }

    let fna_manifest = serde_json::json!({
        "schema_version": 1,
        "engine": "fna",
        "entry_assembly": entry_rel,
        "has_steamworks": true,
        "fmod_dependency": fmod_dependency,
        "env": {
            "FNA3D_FORCE_DRIVER": "OpenGL",
            "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT": "1"
        }
    });
    fs::write(
        res_dir.join("fna_manifest.json"),
        serde_json::to_string_pretty(&fna_manifest).unwrap_or_default(),
    )
    .map_err(|e| e.to_string())?;

    let info_p = out_dir.join("Contents/Info.plist");
    if info_p.is_file() {
        let mut info = plist::Value::from_file(&info_p).map_err(|e| e.to_string())?;
        if let Some(dict) = info.as_dictionary_mut() {
            dict.insert("CFBundleName".into(), game_name.clone().into());
            dict.insert("CFBundleDisplayName".into(), game_name.clone().into());
            dict.insert("CFBundleIdentifier".into(), safe_bundle_id(&game_name).into());
        }
        info.to_file_xml(&info_p).map_err(|e| e.to_string())?;
    }

    let mp = write_game_manifest(
        out_dir,
        &game_name,
        "fna",
        "",
        "L2",
        ei::ExecutionMode::ArmRepack,
        &[],
        serde_json::json!({
            "entry_assembly": entry_rel,
            "fmod_dependency": fmod_dependency,
        }),
    )?;

    Ok(RepackResult {
        engine: "fna".to_string(),
        engine_version: String::new(),
        game_name,
        out_app: out_dir.to_path_buf(),
        injected_shims: Vec::new(),
        manifest_path: mp,
    })
}

pub fn repack_gamemaker_vm_offline(
    source_path: &Path,
    out_dir: &Path,
    gm_runner: Option<&Path>,
) -> Result<RepackResult, String> {
    let mut gm_data_rel: Option<PathBuf> = None;
    for ent in WalkDir::new(source_path).max_depth(3).into_iter().flatten() {
        if ent.file_type().is_file() {
            let low = ent.file_name().to_string_lossy().to_lowercase();
            if matches!(low.as_str(), "data.win" | "game.ios" | "game.unx") {
                let (is_gm, has_code) = ei::inspect_gamemaker_data(ent.path());
                if is_gm && has_code {
                    if let Ok(rel) = ent.path().strip_prefix(source_path) {
                        gm_data_rel = Some(rel.to_path_buf());
                        break;
                    }
                }
            }
        }
    }
    let gm_rel = gm_data_rel
        .ok_or_else(|| "未找到含 VM 字节码的 GameMaker data.win/game.ios/game.unx".to_string())?;

    let raw_stem = source_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("GameMakerGame");
    let game_name = safe_bundle_name(raw_stem);
    let _ = fs::remove_dir_all(out_dir);

    let dst_assets = if let Some(runner) = gm_runner.filter(|p| p.is_dir()) {
        copy_dir_deref(runner, out_dir, &["_CodeSignature"])?;
        repair_framework_symlinks_in_app(out_dir);
        out_dir.join("Contents/Resources")
    } else {
        fs::create_dir_all(out_dir).map_err(|e| e.to_string())?;
        out_dir.to_path_buf()
    };

    for ent in WalkDir::new(source_path).into_iter().flatten() {
        if !ent.file_type().is_file() {
            continue;
        }
        let Ok(rel) = ent.path().strip_prefix(source_path) else {
            continue;
        };
        let low = ent.file_name().to_string_lossy().to_lowercase();
        if low.ends_with(".exe") || low.ends_with(".dll") || low.ends_with(".pdb") {
            continue;
        }
        let dp = dst_assets.join(rel);
        if let Some(par) = dp.parent() {
            let _ = fs::create_dir_all(par);
        }
        fs::copy(ent.path(), &dp).map_err(|e| e.to_string())?;
    }

    let mp = write_game_manifest(
        out_dir,
        &game_name,
        "gamemaker_vm",
        "",
        "L2",
        ei::ExecutionMode::ArmRepack,
        &[],
        serde_json::json!({
            "data_rel": gm_rel.to_string_lossy().replace('\\', "/"),
        }),
    )?;

    Ok(RepackResult {
        engine: "gamemaker_vm".to_string(),
        engine_version: String::new(),
        game_name,
        out_app: out_dir.to_path_buf(),
        injected_shims: Vec::new(),
        manifest_path: mp,
    })
}

pub fn repack_game_local(
    source_path: &Path,
    out_dir: &Path,
    engine: &str,
    runners: &LocalRunnerPaths,
    index: &ei::CompatIndex,
) -> Result<RepackResult, String> {
    let mut chosen = engine.trim().to_lowercase();
    if chosen.is_empty() || chosen == "auto" {
        let insp = ei::inspect_installed_game(source_path, None, index);
        if insp.repack_supported && !insp.repack_engine.is_empty() {
            chosen = insp.repack_engine;
        } else {
            return Err(format!("该游戏暂不支持零 JIT 自动换壳（{}）", insp.reason_zh));
        }
    }
    match chosen.as_str() {
        "love2d" => {
            let runner = if is_valid_arm64_love_app(source_path) {
                source_path
            } else {
                runners
                    .love_app
                    .as_deref()
                    .ok_or_else(|| "缺少本地 love.app 运行底座".to_string())?
            };
            repack_love2d_offline(source_path, out_dir, runner)
        }
        "rpgmaker" => repack_rpgmaker_offline(source_path, out_dir, runners.rpgmaker_host.as_deref()),
        "godot" => {
            let runner = runners
                .godot_app
                .as_deref()
                .ok_or_else(|| "缺少本地 Godot.app 运行模板".to_string())?;
            repack_godot_offline(source_path, out_dir, runner, index)
        }
        "renpy" => repack_renpy_offline(source_path, out_dir, runners.renpy_app.as_deref()),
        "fna" => repack_fna_offline(source_path, out_dir, runners.fna_host_app.as_deref()),
        "gamemaker_vm" => {
            repack_gamemaker_vm_offline(source_path, out_dir, runners.gamemaker_runner.as_deref())
        }
        other => Err(format!("不支持的换壳引擎: {other}")),
    }
}

pub(crate) fn lib_name(path: &str) -> String {
    let base = Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(path);
    base.split('.').next().unwrap_or(base).to_string()
}

pub(crate) fn ios_path(mac_path: &str, ios_names: &HashSet<String>) -> String {
    if ios_names.contains(mac_path) {
        return mac_path.to_string();
    }
    let fw_re = Regex::new(r"([\w.-]+)\.framework/Versions/[^/]+/([\w.-]+)$").unwrap();
    if let Some(caps) = fw_re.captures(mac_path) {
        if caps.get(1).map(|m| m.as_str()) == caps.get(2).map(|m| m.as_str()) {
            let nm = &caps[1];
            return fw_re
                .replace(mac_path, format!("{nm}.framework/{nm}"))
                .into_owned();
        }
    }
    mac_path.to_string()
}

pub(crate) fn rel_loader(from_file: &Path, target_dir: &Path) -> String {
    let from_dir = from_file.parent().unwrap_or(from_file);
    let f_comps: Vec<_> = from_dir.components().collect();
    let t_comps: Vec<_> = target_dir.components().collect();
    let mut common = 0usize;
    while common < f_comps.len() && common < t_comps.len() && f_comps[common] == t_comps[common] {
        common += 1;
    }
    let mut parts = Vec::new();
    for _ in common..f_comps.len() {
        parts.push("..".to_string());
    }
    for c in &t_comps[common..] {
        parts.push(c.as_os_str().to_string_lossy().into_owned());
    }
    if parts.is_empty() {
        "@loader_path".to_string()
    } else {
        format!("@loader_path/{}", parts.join("/"))
    }
}

pub(crate) fn discover_local_steam_app_id(source_dir: &Path) -> String {
    if !source_dir.is_dir() {
        return String::new();
    }
    let sd_p = source_dir.join("steam_data.json");
    if sd_p.is_file() {
        if let Ok(raw) = fs::read_to_string(&sd_p) {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
                let aid = v.get("app_id").and_then(|x| {
                    x.as_str()
                        .map(String::from)
                        .or_else(|| x.as_u64().map(|n| n.to_string()))
                });
                if let Some(s) = aid {
                    let st = s.trim();
                    if !st.is_empty() && st.chars().all(|c| c.is_ascii_digit()) {
                        return st.to_string();
                    }
                }
            }
        }
    }
    let txt_p = source_dir.join("steam_appid.txt");
    if txt_p.is_file() {
        if let Ok(raw) = fs::read_to_string(&txt_p) {
            let st = raw.trim();
            if !st.is_empty() && st.chars().all(|c| c.is_ascii_digit()) {
                return st.to_string();
            }
        }
    }
    if let Some(parent) = source_dir.parent() {
        if parent
            .file_name()
            .and_then(|s| s.to_str())
            .map(|s| s.eq_ignore_ascii_case("common"))
            .unwrap_or(false)
        {
            if let Some(steamapps) = parent.parent() {
                let folder_name = source_dir.file_name().and_then(|s| s.to_str()).unwrap_or("");
                if let Ok(rd) = fs::read_dir(steamapps) {
                    for ent in rd.flatten() {
                        let p = ent.path();
                        let fn_name = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
                        if fn_name.starts_with("appmanifest_") && fn_name.ends_with(".acf") {
                            if let Ok(raw) = fs::read_to_string(&p) {
                                let vdf = crate::vdf::parse_vdf(&raw);
                                let st = vdf.get("AppState").and_then(|v| v.as_map()).unwrap_or(&vdf);
                                let idir = st.get("installdir").and_then(|v| v.as_str()).unwrap_or("");
                                let aid = st.get("appid").and_then(|v| v.as_str()).unwrap_or("");
                                if idir == folder_name && !aid.is_empty() {
                                    return aid.to_string();
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    String::new()
}

pub(crate) fn mutate_via_new_inode<T>(
    target: &Path,
    op: impl FnOnce(&Path, &Path) -> Result<T, macho::MachoError>,
) -> Result<T, String> {
    let parent = target.parent().unwrap_or_else(|| Path::new("."));
    let fname = target
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("bin");
    let tmp = parent.join(format!(".{fname}.mb_{}.tmp", Uuid::new_v4()));
    let res = op(target, &tmp);
    match res {
        Ok(val) => {
            fs::rename(&tmp, target).map_err(|e| {
                let _ = fs::remove_file(&tmp);
                format!("atomic rename {} -> {}: {e}", tmp.display(), target.display())
            })?;
            Ok(val)
        }
        Err(e) => {
            let _ = fs::remove_file(&tmp);
            Err(e.to_string())
        }
    }
}

pub fn pack_macho_app(
    cfg: &MachoPackConfig,
    base_shims_json: &Path,
    ios_sdk_index_xz: &Path,
    progress_cb: &dyn Fn(&str, &str, f32),
) -> Result<PackResult, String> {
    let base_exports = gap::load_base_shims_json(base_shims_json)?;
    let mut idx = IosSdkIndex::load_xz(ios_sdk_index_xz)?;

    let src_contents = cfg.mac_app.join("Contents");
    let info_p = src_contents.join("Info.plist");
    if !info_p.is_file() {
        return Err(format!("找不到有效 macOS .app 描述文件: {}", info_p.display()));
    }
    let plist_val =
        plist::Value::from_file(&info_p).map_err(|e| format!("读取 Info.plist 失败: {e}"))?;
    let dict = plist_val
        .as_dictionary()
        .ok_or_else(|| "Info.plist 格式错误".to_string())?;
    let exe = dict
        .get("CFBundleExecutable")
        .and_then(|v| v.as_string())
        .ok_or_else(|| "Info.plist 缺少 CFBundleExecutable".to_string())?
        .to_string();
    let bundle_id = dict
        .get("CFBundleIdentifier")
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();
    let display_name = dict
        .get("CFBundleDisplayName")
        .or_else(|| dict.get("CFBundleName"))
        .and_then(|v| v.as_string())
        .unwrap_or(&exe)
        .to_string();

    let generic_runners = [
        "love",
        "rpgmakerhost",
        "fnahost",
        "godot",
        "macos",
        "renpy",
        "nwjs",
        "electron",
        "game",
    ];
    let id_src = cfg
        .repack_meta
        .as_ref()
        .map(|m| m.3.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            if generic_runners.contains(&exe.to_lowercase().as_str()) {
                display_name.as_str()
            } else {
                exe.as_str()
            }
        });
    let mut game_id: String = id_src
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') {
                c.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect();
    game_id = game_id.trim_matches('_').to_string();
    if game_id.is_empty() {
        game_id = exe.to_lowercase();
    }

    let out = &cfg.out_game_dir;
    let _ = fs::remove_dir_all(out);
    let mac_root = out.join("Mac");
    let contents = mac_root.join("Contents");
    progress_cb("copy", &format!("正在复制并整理游戏包 {}...", display_name), 0.15);
    copy_dir_deref(&src_contents, &contents, &["_CodeSignature"])?;
    repair_framework_symlinks_in_app(&mac_root);
    let _ = fs::remove_dir_all(contents.join("_CodeSignature"));

    let mut steam_app_id = cfg.steam_app_id.trim().to_string();
    if cfg.orig_source.is_dir() {
        for sib in ["steam_data.json", "steam_appid.txt"] {
            let sp = cfg.orig_source.join(sib);
            if sp.is_file() {
                let _ = fs::copy(&sp, mac_root.join(sib));
            }
        }
        if steam_app_id.is_empty() {
            steam_app_id = discover_local_steam_app_id(&cfg.orig_source);
        }
    }

    let mut patched_mtlb = 0usize;
    for ent in WalkDir::new(&mac_root).into_iter().flatten() {
        if ent.file_type().is_file()
            && ent
                .file_name()
                .to_string_lossy()
                .to_lowercase()
                .ends_with(".metallib")
        {
            if let Ok(true) = mutate_via_new_inode(ent.path(), macho::patch_metallib_header) {
                patched_mtlb += 1;
            }
        }
    }
    if patched_mtlb > 0 {
        progress_cb(
            "metallib",
            &format!("已修复 {patched_mtlb} 个 Metal 着色器库头信息"),
            0.25,
        );
    }

    let macos_dir = contents.join("MacOS");
    let orig_exe = macos_dir.join(&exe);
    let main_dylib = macos_dir.join(format!("{exe}.dylib"));
    if !orig_exe.is_file() {
        return Err(format!("找不到主程序二进制: {}", orig_exe.display()));
    }
    fs::rename(&orig_exe, &main_dylib).map_err(|e| format!("重命名主程序失败: {e}"))?;

    let all_machos: Vec<PathBuf> = WalkDir::new(&mac_root)
        .into_iter()
        .flatten()
        .filter(|e| macho::is_macho_binary(e.path()))
        .map(|e| e.path().to_path_buf())
        .collect();
    progress_cb(
        "macho",
        &format!("正在处理 {} 个 Mach-O 二进制切片...", all_machos.len()),
        0.35,
    );

    let mut machos = Vec::new();
    for m in all_machos {
        let archs = macho::macho_archs(&m);
        if !archs.iter().any(|a| a == "arm64") {
            if m == main_dylib {
                return Err(format!(
                    "该游戏缺少 Apple Silicon arm64 原生切片 (archs={archs:?})"
                ));
            }
            let _ = fs::remove_file(&m);
            continue;
        }
        mutate_via_new_inode(&m, |s, d| {
            macho::retarget_macho_to_new_file(s, d, (17, 0, 0), (18, 0, 0), macho::PLATFORM_IOS)
        })?;
        machos.push(m);
    }

    let dylib_id = format!(
        "@loader_path/{}",
        main_dylib.file_name().unwrap().to_string_lossy()
    );
    let entry_offset =
        mutate_via_new_inode(&main_dylib, |s, d| macho::convert_execute_to_dylib(s, d, &dylib_id))?;
    progress_cb(
        "macho",
        &format!("已将主程序转换为 iOS dylib (entry_offset=0x{entry_offset:x})"),
        0.48,
    );

    let mut reservation_sites: Vec<ReservationSite> = Vec::new();
    for m in &machos {
        let sz = fs::metadata(m).map(|md| md.len()).unwrap_or(0);
        if *m == main_dylib || sz >= (4 << 20) {
            if let Ok(sites) = scan_reservations::scan_macho_reservations(m, 8, 4) {
                reservation_sites.extend(sites);
            }
        }
    }

    progress_cb("shims", "正在分析 iOS 系统库符号差异并生成轻量垫片...", 0.58);
    let data_name_re = Regex::new(
        r"^_(k[A-Z_]|NS\w*(Notification|ColorSpace|PasteboardType\w*|PboardType|Key|RunLoopMode|VersionNumber|DeviceSize|ErrorDomain)$|NS\w*Hint\w*|NSFontWeight|NSApp$|AVCaptureSessionPreset\w*|MTL\w*(Key|ErrorDomain)|\$s.*Mn$)",
    )
    .unwrap();
    let str_const_re = Regex::new(
        r"Notification|Key|Property|Type|Name|ColorSpace|Pasteboard|RunLoopMode|Hint|kSecOID|kCFNetwork|kCGDisplay|kTIS|Preset|ErrorDomain",
    )
    .unwrap();

    let mut reexport_instead = HashMap::new();
    reexport_instead.insert("Cocoa", "@rpath/libShim_AppKit.dylib");
    reexport_instead.insert("libGL", "@rpath/libShim_OpenGL.dylib");
    let mut shim_aliases = HashMap::new();
    shim_aliases.insert("AudioToolbox", "AudioUnit");

    let ios_names = idx.names.clone();
    let target_of = |p: &str| -> Option<String> {
        let ln = lib_name(p);
        let t = reexport_instead
            .get(ln.as_str())
            .map(|s| s.to_string())
            .unwrap_or_else(|| ios_path(p, &ios_names));
        if ios_names.contains(&t) || t.starts_with("@rpath/") {
            Some(t)
        } else {
            None
        }
    };

    let mut deps_by_macho: HashMap<PathBuf, Vec<String>> = HashMap::new();
    let mut by_name: HashMap<String, String> = HashMap::new();
    let mut missing: HashMap<String, BTreeSet<String>> = HashMap::new();
    let mut foreign: HashMap<String, BTreeSet<String>> = HashMap::new();

    for m in &machos {
        let dlist: Vec<String> = macho::get_dependents(m)
            .unwrap_or_default()
            .into_iter()
            .filter(|p| p.starts_with("/System/") || p.starts_with("/usr/lib/") || p.starts_with('@'))
            .collect();
        for dep in &dlist {
            if dep.starts_with('/') {
                by_name.insert(lib_name(dep), dep.clone());
            }
        }
        deps_by_macho.insert(m.clone(), dlist);

        for imp in macho::get_imports(m).unwrap_or_default() {
            if imp.lib.starts_with('<') {
                continue;
            }
            let Some(p) = by_name.get(&imp.lib).cloned() else {
                continue;
            };
            let name = lib_name(&p);
            let alias = shim_aliases.get(name.as_str()).copied();
            if base_exports
                .get(&name)
                .map(|s| s.contains(&imp.sym))
                .unwrap_or(false)
                || alias
                    .and_then(|a| base_exports.get(a))
                    .map(|s| s.contains(&imp.sym))
                    .unwrap_or(false)
            {
                continue;
            }
            if let Some(t) = target_of(&p) {
                if !t.starts_with("@rpath/") && idx.provides(&t, &imp.sym) {
                    continue;
                }
            }
            if let Some(owner) = idx.linkable_owner(&imp.sym) {
                foreign.entry(p).or_default().insert(owner);
            } else {
                missing.entry(p).or_default().insert(imp.sym);
            }
        }
    }

    let system_libs: BTreeSet<String> = deps_by_macho
        .values()
        .flatten()
        .filter(|d| d.starts_with('/'))
        .cloned()
        .collect();
    let shims_dir = out.join("Shims");
    fs::create_dir_all(&shims_dir).map_err(|e| e.to_string())?;

    let needs_game_shim: BTreeSet<String> = system_libs
        .iter()
        .filter(|p| {
            let ln = lib_name(p);
            missing.get(*p).map(|s| !s.is_empty()).unwrap_or(false)
                || foreign.get(*p).map(|s| !s.is_empty()).unwrap_or(false)
                || (target_of(p).is_none() && !base_exports.contains_key(&ln))
                || (reexport_instead.contains_key(ln.as_str()) && !base_exports.contains_key(&ln))
        })
        .cloned()
        .collect();

    for p in &needs_game_shim {
        let name = lib_name(p);
        let out_shim = shims_dir.join(format!("libGameShim_{name}.dylib"));
        let mut reexports = Vec::new();
        if base_exports.contains_key(&name) {
            reexports.push(format!("@executable_path/Frameworks/libShim_{name}.dylib"));
        } else if let Some(al) = shim_aliases.get(name.as_str()) {
            if base_exports.contains_key(*al) {
                reexports.push(format!("@executable_path/Frameworks/libShim_{al}.dylib"));
            }
        } else if let Some(t) = target_of(p) {
            if let Some(bn) = t.strip_prefix("@rpath/") {
                reexports.push(format!("@executable_path/Frameworks/{bn}"));
            } else {
                reexports.push(t);
            }
        }
        if let Some(fset) = foreign.get(p) {
            for f in fset {
                if !reexports.contains(f) {
                    reexports.push(f.clone());
                }
            }
        }

        let mut funcs = Vec::new();
        let mut data_syms = Vec::new();
        let mut str_syms = Vec::new();
        let mut objc_cls = BTreeSet::new();
        if let Some(syms) = missing.get(p) {
            for sym in syms {
                if sym.starts_with("_OBJC_EHTYPE_$_") {
                    continue;
                }
                if let Some(cls) = sym.strip_prefix("_OBJC_CLASS_$_") {
                    objc_cls.insert(cls.to_string());
                } else if let Some(cls) = sym.strip_prefix("_OBJC_METACLASS_$_") {
                    objc_cls.insert(cls.to_string());
                } else if data_name_re.is_match(sym) {
                    if str_const_re.is_match(sym) {
                        str_syms.push(sym.clone());
                    } else {
                        data_syms.push(sym.clone());
                    }
                } else {
                    funcs.push(sym.clone());
                }
            }
        }
        let objc_list: Vec<String> = objc_cls.into_iter().collect();
        stub::emit_stub_dylib(
            &out_shim,
            &format!("@rpath/libGameShim_{name}.dylib"),
            &reexports,
            &funcs,
            &data_syms,
            &str_syms,
            &objc_list,
            &[
                "@executable_path/Frameworks".to_string(),
                "@loader_path".to_string(),
            ],
            "ios",
            "@executable_path/Frameworks/libShim_AppKit.dylib",
            "MCStubObject",
        )
        .map_err(|e| e.to_string())?;
    }

    progress_cb("rewrite", "正在重写动态库依赖与 @loader_path / @rpath...", 0.72);
    let guest_fw_dir = contents.join("Frameworks");
    for m in &machos {
        let mut change_deps: HashMap<String, String> = HashMap::new();
        let l_to_contents = rel_loader(m, &contents);
        let l_to_macos = rel_loader(m, &macos_dir);
        let dlist = deps_by_macho.get(m).cloned().unwrap_or_default();

        for dep in &dlist {
            let dn = lib_name(dep);
            if needs_game_shim.contains(dep) {
                change_deps.insert(dep.clone(), format!("@rpath/libGameShim_{dn}.dylib"));
            } else if dep.starts_with('/') && base_exports.contains_key(&dn) {
                change_deps.insert(
                    dep.clone(),
                    format!("@executable_path/Frameworks/libShim_{dn}.dylib"),
                );
            } else if dep.starts_with("/System/") {
                if let Some(al) = shim_aliases.get(dn.as_str()) {
                    if base_exports.contains_key(*al) {
                        change_deps.insert(
                            dep.clone(),
                            format!("@executable_path/Frameworks/libShim_{al}.dylib"),
                        );
                        continue;
                    }
                }
                let ip = ios_path(dep, &ios_names);
                if ip != *dep {
                    change_deps.insert(dep.clone(), ip);
                }
            } else if !dep.starts_with('/') {
                let ip = ios_path(dep, &ios_names);
                if ip != *dep {
                    change_deps.insert(dep.clone(), ip);
                } else if let Some(rest) = dep.strip_prefix("@executable_path/../") {
                    change_deps.insert(dep.clone(), format!("{l_to_contents}/{rest}"));
                } else if let Some(rest) = dep.strip_prefix("@executable_path/") {
                    change_deps.insert(dep.clone(), format!("{l_to_macos}/{rest}"));
                }
            }
        }

        let mut change_rpaths = HashMap::new();
        for rp in macho::get_rpaths(m).unwrap_or_default() {
            let new_rp = if rp == "@executable_path" {
                l_to_macos.clone()
            } else if let Some(rest) = rp.strip_prefix("@executable_path/../") {
                format!("{l_to_contents}/{rest}")
            } else if let Some(rest) = rp.strip_prefix("@executable_path/") {
                format!("{l_to_macos}/{rest}")
            } else {
                rp.clone()
            };
            if new_rp != rp {
                change_rpaths.insert(rp, new_rp);
            }
        }

        let own_id = macho::get_install_name(m).ok().flatten();
        let new_id_owned = own_id.and_then(|oid| {
            if !oid.starts_with('/') {
                let ip = ios_path(&oid, &ios_names);
                if ip != oid {
                    return Some(ip);
                }
            }
            None
        });
        let uses_rpath = dlist
            .iter()
            .any(|d| change_deps.get(d).unwrap_or(d).starts_with("@rpath/"));
        let mut wanted_rpaths = Vec::new();
        if uses_rpath || !needs_game_shim.is_empty() {
            wanted_rpaths.push("@executable_path/Frameworks".to_string());
        }
        if !needs_game_shim.is_empty() {
            wanted_rpaths.push(rel_loader(m, &shims_dir));
        }
        if uses_rpath && guest_fw_dir.is_dir() {
            wanted_rpaths.push(rel_loader(m, &guest_fw_dir));
        }
        if uses_rpath {
            wanted_rpaths.push("@loader_path".to_string());
        }

        mutate_via_new_inode(m, |s, d| {
            macho::rewrite_load_commands(
                s,
                d,
                &change_deps,
                &change_rpaths,
                &wanted_rpaths,
                new_id_owned.as_deref(),
                true,
            )
        })?;
    }

    if let Some(ref art) = cfg.artwork {
        if art.is_file() {
            let ext = art
                .extension()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_lowercase();
            if ext == "jpg" || ext == "jpeg" || ext == "png" {
                let dst_ext = if ext == "png" { "png" } else { "jpg" };
                let _ = fs::copy(art, out.join(format!("cover.{dst_ext}")));
            }
        }
    }

    let app_base = cfg.mac_app.file_name().and_then(|s| s.to_str()).unwrap_or("");
    let mut redirects = BTreeMap::new();
    if !app_base.is_empty() && app_base != "Mac" {
        redirects.insert(
            format!("/{app_base}/Contents"),
            format!("Documents/Games/{game_id}/Mac/Contents"),
        );
    }

    let mut manifest = serde_json::json!({
        "id": game_id,
        "name": display_name,
        "bundle_id": bundle_id,
        "exe_name": exe,
        "dylib_rel": format!("Mac/Contents/MacOS/{exe}.dylib"),
        "mac_root_rel": "Mac",
        "entry_offset": entry_offset,
        "block_network": !cfg.allow_network,
        "cold_boot": cfg.cold_boot,
        "bounded_reservations": cfg.bounded_reservations || !reservation_sites.is_empty(),
        "reservation_sites": reservation_sites,
        "redirects": redirects,
        "app_parent_redirect": "",
        "signed_team": "",
    });
    if !steam_app_id.is_empty() {
        manifest["steam_app_id"] = serde_json::Value::String(steam_app_id.clone());
        for d in [&mac_root, &macos_dir] {
            let _ = fs::create_dir_all(d);
            let p = d.join("steam_appid.txt");
            if !p.exists() {
                let _ = fs::write(p, format!("{steam_app_id}\n"));
            }
        }
    }
    if let Some(ref hp) = cfg.hardware_profile {
        if !hp.is_null() {
            manifest["hardware_profile"] = hp.clone();
        }
    }
    if let Some((eng, ver, shims, _)) = &cfg.repack_meta {
        manifest["repack"] = serde_json::json!({
            "engine": eng,
            "engine_version": ver,
            "injected_shims": shims,
        });
    }
    fs::write(
        out.join("game_manifest.json"),
        serde_json::to_string_pretty(&manifest).unwrap_or_default(),
    )
    .map_err(|e| e.to_string())?;
    progress_cb("manifest", "已生成 game_manifest.json", 0.84);

    let mut zip_str = String::new();
    if let Some(ref zp) = cfg.zip_out {
        archive::create_game_zip(out, zp, progress_cb)?;
        zip_str = zp.to_string_lossy().into_owned();
    }

    Ok(PackResult {
        out_dir: out.to_string_lossy().into_owned(),
        zip_path: zip_str,
        manifest,
        shims_count: needs_game_shim.len(),
        reservation_sites_count: reservation_sites.len(),
    })
}

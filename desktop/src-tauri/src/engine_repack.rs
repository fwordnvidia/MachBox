use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Cursor, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

use crate::engine_inspector as ei;
use crate::macho;
use crate::paths::{machbox_runners_dir, ResourceLocator};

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

#[derive(Clone, Debug)]
pub struct RepackResult {
    pub engine: String,
    pub engine_version: String,
    pub game_name: String,
    pub out_app: PathBuf,
    pub injected_shims: Vec<String>,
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
                fs::copy(&sp, &dp).map_err(|e| format!("copy {} -> {}: {e}", sp.display(), dp.display()))?;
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
            let is_sym = fs::symlink_metadata(&p).map(|m| m.file_type().is_symlink()).unwrap_or(false);
            if is_sym {
                let _ = fs::remove_file(&p).or_else(|_| fs::remove_dir_all(&p));
            } else if p.is_file()
                && fs::metadata(&p).map(|m| m.len() < 256).unwrap_or(false)
                && !macho::is_macho_binary(&p)
            {
                if let Ok(raw) = fs::read(&p) {
                    let s = String::from_utf8_lossy(&raw);
                    if s.contains("Versions/") || s.starts_with("Resources/") || s.starts_with("Headers/") {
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

fn extract_zip_preserving_frameworks(zip_path: &Path, dest: &Path) -> Result<(), String> {
    let f = File::open(zip_path).map_err(|e| format!("open zip {}: {e}", zip_path.display()))?;
    let mut zf = ZipArchive::new(f).map_err(|e| format!("bad zip {}: {e}", zip_path.display()))?;
    let mut symlinks: Vec<(String, String)> = Vec::new();
    for i in 0..zf.len() {
        let mut ent = zf.by_index(i).map_err(|e| e.to_string())?;
        let Some(rel) = ent.enclosed_name().map(|p| p.to_path_buf()) else {
            continue;
        };
        let mode = ent.unix_mode().unwrap_or(0);
        if (mode & 0o170000) == 0o120000 {
            let mut target = String::new();
            let _ = ent.read_to_string(&mut target);
            symlinks.push((rel.to_string_lossy().into_owned(), target.trim().to_string()));
            continue;
        }
        let out_p = dest.join(&rel);
        if ent.is_dir() {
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

fn is_valid_arm64_love_app(app: &Path) -> bool {
    let info_p = app.join("Contents/Info.plist");
    if !info_p.is_file() {
        return false;
    }
    let Ok(val) = plist::Value::from_file(&info_p) else {
        return false;
    };
    let Some(exe) = val.as_dictionary().and_then(|d| d.get("CFBundleExecutable")).and_then(|v| v.as_string()) else {
        return false;
    };
    let exe_p = app.join("Contents/MacOS").join(exe);
    exe_p.is_file()
        && macho::macho_archs(&exe_p).iter().any(|a| a == "arm64")
        && app.join("Contents/Frameworks/love.framework").is_dir()
}

fn resolve_love2d_runner(progress_cb: &dyn Fn(&str, &str, f32)) -> Result<PathBuf, String> {
    let cache_app = machbox_runners_dir().join("love2d").join("love.app");
    if is_valid_arm64_love_app(&cache_app) {
        return Ok(cache_app);
    }
    let sys_love = Path::new("/Applications/love.app");
    if is_valid_arm64_love_app(sys_love) {
        return Ok(sys_love.to_path_buf());
    }
    progress_cb("repack", "正在自动下载官方 LÖVE 11.5 ARM64 运行底座...", 0.12);
    let tmp = std::env::temp_dir().join(format!("machbox_love_dl_{}", uuid::Uuid::new_v4()));
    fs::create_dir_all(&tmp).map_err(|e| e.to_string())?;
    let zip_p = tmp.join("love-11.5-macos.zip");
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(180))
        .user_agent("MachBox-Desktop/0.3")
        .build()
        .map_err(|e| e.to_string())?;
    let mut resp = client
        .get(LOVE2D_OFFICIAL_URL)
        .send()
        .map_err(|e| format!("下载 LÖVE 底座失败: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("下载 LÖVE 底座失败 (HTTP {})", resp.status()));
    }
    {
        let mut f = File::create(&zip_p).map_err(|e| e.to_string())?;
        std::io::copy(&mut resp, &mut f).map_err(|e| e.to_string())?;
    }
    extract_zip_preserving_frameworks(&zip_p, &tmp)?;
    let found = WalkDir::new(&tmp)
        .into_iter()
        .flatten()
        .find(|e| e.file_type().is_dir() && e.file_name().to_string_lossy().eq_ignore_ascii_case("love.app"))
        .map(|e| e.path().to_path_buf());
    let Some(cand) = found.filter(|p| is_valid_arm64_love_app(p)) else {
        let _ = fs::remove_dir_all(&tmp);
        return Err("未在官方压缩包中找到 arm64 love.app".to_string());
    };
    let _ = fs::remove_dir_all(&cache_app);
    copy_dir_deref(&cand, &cache_app, &["_CodeSignature"])?;
    let _ = fs::remove_dir_all(&tmp);
    Ok(cache_app)
}

fn repack_love2d(
    source_path: &Path,
    out_app: &Path,
    index: &ei::CompatIndex,
    progress_cb: &dyn Fn(&str, &str, f32),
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
    let love_src = love_src.ok_or_else(|| format!("未在 {} 中找到有效的 Love2D 游戏包", source_path.display()))?;
    let zip_off = ei::find_zip_offset_in_file(&love_src)
        .ok_or_else(|| format!("无法定位 Love2D ZIP 数据区: {}", love_src.display()))?;

    let runner_app = if is_valid_arm64_love_app(source_path) {
        source_path.to_path_buf()
    } else {
        resolve_love2d_runner(progress_cb)?
    };
    let raw_stem = source_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("LoveGame");
    let game_name = safe_bundle_name(raw_stem);

    let _ = fs::remove_dir_all(out_app);
    copy_dir_deref(&runner_app, out_app, &["_CodeSignature"])?;
    repair_framework_symlinks_in_app(out_app);
    for sub in ["MacOS", "Frameworks", "Resources"] {
        let sd = out_app.join("Contents").join(sub);
        if let Ok(rd) = fs::read_dir(&sd) {
            for ent in rd.flatten() {
                let fn_low = ent.file_name().to_string_lossy().to_lowercase();
                if matches!(fn_low.as_str(), "luasteam.so" | "luasteam.dylib" | "https.so" | "libsteam_api.dylib")
                    || fn_low.ends_with(".love")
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
            zout.write_all(LUASTEAM_OFFLINE_LUA.as_bytes()).map_err(|e| e.to_string())?;
            injected.push("luasteam.lua".to_string());
        }
        if !has_https {
            zout.start_file("https.lua", opts).map_err(|e| e.to_string())?;
            zout.write_all(HTTPS_OFFLINE_LUA.as_bytes()).map_err(|e| e.to_string())?;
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
        dict.insert("CFBundleDisplayName".to_string(), plist::Value::String(game_name.clone()));
        dict.insert("CFBundleIdentifier".to_string(), plist::Value::String(safe_bundle_id(&game_name)));
        dict.remove("UTExportedTypeDeclarations");
    }
    info.to_file_xml(&info_p).map_err(|e| e.to_string())?;

    let _ = index;
    Ok(RepackResult {
        engine: "love2d".to_string(),
        engine_version: "11.5".to_string(),
        game_name,
        out_app: out_app.to_path_buf(),
        injected_shims: injected,
    })
}

fn repack_rpgmaker(
    source_path: &Path,
    out_app: &Path,
    locator: &ResourceLocator,
) -> Result<RepackResult, String> {
    let mv_www = source_path.join("www");
    let (www_src, variant) = if mv_www.join("index.html").is_file() && mv_www.join("js/rpg_core.js").is_file() {
        (mv_www, "rpgmaker_mv")
    } else if source_path.join("index.html").is_file() && source_path.join("js/rpg_core.js").is_file() {
        (source_path.to_path_buf(), "rpgmaker_mv")
    } else if source_path.join("index.html").is_file() && source_path.join("js/rmmz_core.js").is_file() {
        (source_path.to_path_buf(), "rpgmaker_mz")
    } else {
        return Err("未找到 RPG Maker MV/MZ 的网页资源目录 (index.html + rpg_core.js/rmmz_core.js)".to_string());
    };

    let host_bin = locator
        .rpgmaker_host()
        .filter(|p| p.is_file())
        .ok_or_else(|| "安装包缺少预编译 RpgMakerHost 运行器".to_string())?;

    let raw_stem = source_path.file_stem().and_then(|s| s.to_str()).unwrap_or("RpgMakerGame");
    let game_name = safe_bundle_name(raw_stem);
    let _ = fs::remove_dir_all(out_app);
    let macos_dir = out_app.join("Contents/MacOS");
    let res_www = out_app.join("Contents/Resources/www");
    fs::create_dir_all(&macos_dir).map_err(|e| e.to_string())?;
    let dst_exe = macos_dir.join("RpgMakerHost");
    fs::copy(&host_bin, &dst_exe).map_err(|e| e.to_string())?;

    // Copy web payload skipping x86/NW.js native binaries
    for entry in WalkDir::new(&www_src).into_iter().flatten() {
        if !entry.file_type().is_file() {
            continue;
        }
        let Ok(rel) = entry.path().strip_prefix(&www_src) else {
            continue;
        };
        let rel_low = rel.to_string_lossy().to_lowercase();
        if rel_low.contains("locales/") || rel_low.contains("swiftshader/") || rel_low.contains("_codesignature") || rel_low.contains("nwjs/") {
            continue;
        }
        if [".exe", ".dll", ".pak", ".bin", ".so", ".dylib"].iter().any(|ext| rel_low.ends_with(ext)) {
            continue;
        }
        let dst = res_www.join(rel);
        if let Some(par) = dst.parent() {
            let _ = fs::create_dir_all(par);
        }
        fs::copy(entry.path(), &dst).map_err(|e| e.to_string())?;
    }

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

    Ok(RepackResult {
        engine: variant.to_string(),
        engine_version: String::new(),
        game_name,
        out_app: out_app.to_path_buf(),
        injected_shims: Vec::new(),
    })
}

fn godot_tag_for_version(ver: &str) -> String {
    let nums: Vec<u32> = ver
        .split('.')
        .filter_map(|p| p.parse::<u32>().ok())
        .collect();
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

fn resolve_godot_runner(ver: &str, progress_cb: &dyn Fn(&str, &str, f32)) -> Result<PathBuf, String> {
    let parts: Vec<&str> = ver.split('.').collect();
    let minor = if parts.len() >= 2 {
        format!("{}.{}", parts[0], parts[1])
    } else {
        ver.to_string()
    };
    for key in [ver, minor.as_str(), ""] {
        let cand = if key.is_empty() {
            machbox_runners_dir().join("godot").join("Godot.app")
        } else {
            machbox_runners_dir().join("godot").join(key).join("Godot.app")
        };
        let exe_p = cand.join("Contents/MacOS/Godot");
        if cand.join("Contents/Info.plist").is_file()
            && exe_p.is_file()
            && macho::macho_archs(&exe_p).iter().any(|a| a == "arm64")
        {
            return Ok(cand);
        }
    }

    let tag = godot_tag_for_version(ver);
    let url = format!(
        "https://github.com/godotengine/godot/releases/download/{tag}/Godot_v{tag}_export_templates.tpz"
    );
    progress_cb("repack", &format!("正在下载官方 Godot {tag} ARM64 运行模板..."), 0.12);
    let cache_app = machbox_runners_dir().join("godot").join(&minor).join("Godot.app");
    let tmp = std::env::temp_dir().join(format!("machbox_godot_{}", uuid::Uuid::new_v4()));
    fs::create_dir_all(&tmp).map_err(|e| e.to_string())?;
    let tpz_p = tmp.join("tpl.tpz");
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(300))
        .user_agent("MachBox-Desktop/0.3")
        .build()
        .map_err(|e| e.to_string())?;
    let mut resp = client
        .get(&url)
        .send()
        .map_err(|e| format!("下载 Godot 模板失败: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("下载 Godot {tag} 模板失败 (HTTP {})", resp.status()));
    }
    {
        let mut f = File::create(&tpz_p).map_err(|e| e.to_string())?;
        std::io::copy(&mut resp, &mut f).map_err(|e| e.to_string())?;
    }
    let tpz_f = File::open(&tpz_p).map_err(|e| e.to_string())?;
    let mut zf = ZipArchive::new(tpz_f).map_err(|e| e.to_string())?;
    let inner_zip = tmp.join("macos.zip");
    let chosen = ["templates/macos.zip", "templates/osx.zip"]
        .into_iter()
        .find(|n| zf.by_name(n).is_ok())
        .ok_or_else(|| "模板压缩包中缺少 macos.zip".to_string())?;
    {
        let mut src = zf.by_name(chosen).map_err(|e| e.to_string())?;
        let mut dst = File::create(&inner_zip).map_err(|e| e.to_string())?;
        std::io::copy(&mut src, &mut dst).map_err(|e| e.to_string())?;
    }
    let ext_dir = tmp.join("ext");
    extract_zip_preserving_frameworks(&inner_zip, &ext_dir)?;
    let src_app = WalkDir::new(&ext_dir)
        .into_iter()
        .flatten()
        .find(|e| e.file_type().is_dir() && e.file_name().to_string_lossy().ends_with(".app"))
        .map(|e| e.path().to_path_buf())
        .ok_or_else(|| "未找到 macOS .app 模板".to_string())?;

    let macos_dir = src_app.join("Contents/MacOS");
    let mut rel_bin = None;
    for pref in ["godot_macos_release.universal", "godot_osx_release.64", "Godot"] {
        let p = macos_dir.join(pref);
        if p.is_file() {
            rel_bin = Some(p);
            break;
        }
    }
    let chosen_bin = rel_bin.ok_or_else(|| "模板中缺少 Godot 可执行文件".to_string())?;
    let target_exe = macos_dir.join("Godot");
    if chosen_bin != target_exe {
        fs::rename(&chosen_bin, &target_exe).map_err(|e| e.to_string())?;
    }
    if let Ok(rd) = fs::read_dir(&macos_dir) {
        for ent in rd.flatten() {
            if ent.path() != target_exe && ent.path().is_file() {
                let _ = fs::remove_file(ent.path());
            }
        }
    }

    let info_p = src_app.join("Contents/Info.plist");
    if let Ok(raw) = fs::read_to_string(&info_p) {
        let ver_s = tag.split('-').next().unwrap_or("4.0.0");
        let replaced = raw
            .replace("$usage_descriptions", "")
            .replace("$highres", "\t<true/>")
            .replace("$binary", "Godot")
            .replace("$name", "Godot")
            .replace("$bundle_identifier", "org.godotengine.template")
            .replace("$identifier", "org.godotengine.template")
            .replace("$short_version", ver_s)
            .replace("$version", ver_s)
            .replace("$signature", "????")
            .replace("$app_category", "games")
            .replace("$min_version", "11.0")
            .replace("$copyright", "")
            .replace("$info", "Godot Engine");
        let _ = fs::write(&info_p, replaced);
    }

    let _ = fs::remove_dir_all(&cache_app);
    copy_dir_deref(&src_app, &cache_app, &["_CodeSignature"])?;
    let _ = fs::remove_dir_all(&tmp);
    Ok(cache_app)
}

fn repack_godot(
    source_path: &Path,
    out_app: &Path,
    index: &ei::CompatIndex,
    progress_cb: &dyn Fn(&str, &str, f32),
) -> Result<RepackResult, String> {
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
    let mut pck_src = None;
    let mut g_info = None;
    for c in cands {
        let gi = ei::inspect_godot_pck(&c, Some(&index.official_godot_minors));
        if gi.is_godot_pck {
            pck_src = Some(c);
            g_info = Some(gi);
            break;
        }
    }
    let (pck_src, gi) = match (pck_src, g_info) {
        (Some(p), Some(g)) => (p, g),
        _ => return Err("未找到有效的 Godot .pck 资源包".to_string()),
    };

    let runner_app = resolve_godot_runner(&gi.godot_version, progress_cb)?;
    let raw_stem = source_path.file_stem().and_then(|s| s.to_str()).unwrap_or("GodotGame");
    let game_name = safe_bundle_name(raw_stem);
    let _ = fs::remove_dir_all(out_app);
    copy_dir_deref(&runner_app, out_app, &["_CodeSignature"])?;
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
        f.seek(SeekFrom::Start(gi.pck_offset)).map_err(|e| e.to_string())?;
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
            let _ = fs::write(macos_dir.join("_machbox_steam_stub.gd"), GODOT_STEAM_OFFLINE_GD);
            let _ = fs::write(&override_p, "[autoload]\nSteam=\"*res://_machbox_steam_stub.gd\"\n");
            injected.push("_machbox_steam_stub.gd".to_string());
        }
    }

    if let Some(dict) = info.as_dictionary_mut() {
        dict.insert("CFBundleName".into(), game_name.clone().into());
        dict.insert("CFBundleDisplayName".into(), game_name.clone().into());
        dict.insert("CFBundleIdentifier".into(), safe_bundle_id(&game_name).into());
    }
    info.to_file_xml(&info_p).map_err(|e| e.to_string())?;

    Ok(RepackResult {
        engine: format!("godot{}", gi.major),
        engine_version: gi.godot_version,
        game_name,
        out_app: out_app.to_path_buf(),
        injected_shims: injected,
    })
}

fn repack_fna(source_path: &Path, out_app: &Path) -> Result<RepackResult, String> {
    let runner_app = machbox_runners_dir().join("fna").join("FNAHost.app");
    let runner_exe = runner_app.join("Contents/MacOS/FNAHost");
    if !runner_app.is_dir() || !runner_exe.is_file() {
        return Err("FNA/MonoGame L2 换壳需要已预构建的 FNAHost.app 底座（~/.maccontainer/runners/fna/FNAHost.app），请在 Mac 构建一次或导入 macOS 原生版。".to_string());
    }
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

    let raw_stem = source_path.file_stem().and_then(|s| s.to_str()).unwrap_or("FNAGame");
    let game_name = safe_bundle_name(raw_stem);
    let _ = fs::remove_dir_all(out_app);
    copy_dir_deref(&runner_app, out_app, &["_CodeSignature"])?;
    repair_framework_symlinks_in_app(out_app);

    let res_dir = out_app.join("Contents/Resources");
    let dst_game = res_dir.join("game");
    let skip_dirs: HashSet<&str> = [
        "_CodeSignature", "__pycache__", ".git", "x64", "x86", "lib64", "lib",
        "win-x64", "win-x86", "win-arm64", "linux-x64", "linux-arm64", "osx-x64", "osx",
    ]
    .into_iter()
    .collect();
    for ent in WalkDir::new(&game_root).into_iter().flatten() {
        let Ok(rel) = ent.path().strip_prefix(&game_root) else {
            continue;
        };
        if rel.components().any(|c| skip_dirs.contains(c.as_os_str().to_string_lossy().to_lowercase().as_str())) {
            continue;
        }
        if ent.file_type().is_file() {
            let low = ent.file_name().to_string_lossy().to_lowercase();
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

    let manifest = serde_json::json!({
        "schema_version": 1,
        "engine": "fna",
        "entry_assembly": entry_rel,
        "has_steamworks": true,
        "env": {
            "FNA3D_FORCE_DRIVER": "OpenGL",
            "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT": "1"
        }
    });
    fs::write(
        res_dir.join("fna_manifest.json"),
        serde_json::to_string_pretty(&manifest).unwrap_or_default(),
    )
    .map_err(|e| e.to_string())?;

    let info_p = out_app.join("Contents/Info.plist");
    let mut info = plist::Value::from_file(&info_p).map_err(|e| e.to_string())?;
    if let Some(dict) = info.as_dictionary_mut() {
        dict.insert("CFBundleName".into(), game_name.clone().into());
        dict.insert("CFBundleDisplayName".into(), game_name.clone().into());
        dict.insert("CFBundleIdentifier".into(), safe_bundle_id(&game_name).into());
    }
    info.to_file_xml(&info_p).map_err(|e| e.to_string())?;

    Ok(RepackResult {
        engine: "fna".to_string(),
        engine_version: String::new(),
        game_name,
        out_app: out_app.to_path_buf(),
        injected_shims: Vec::new(),
    })
}

pub fn repack_game(
    source_path: &Path,
    out_app: &Path,
    engine: &str,
    locator: &ResourceLocator,
    index: &ei::CompatIndex,
    progress_cb: &dyn Fn(&str, &str, f32),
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
        "love2d" => repack_love2d(source_path, out_app, index, progress_cb),
        "rpgmaker" => repack_rpgmaker(source_path, out_app, locator),
        "godot" => repack_godot(source_path, out_app, index, progress_cb),
        "fna" => repack_fna(source_path, out_app),
        other => Err(format!("不支持的换壳引擎: {other}")),
    }
}

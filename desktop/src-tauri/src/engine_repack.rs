//! Desktop-side runner downloader (HTTP via reqwest) + thin wrapper over `machbox_core::repack`.

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::time::Duration;

use walkdir::WalkDir;
use zip::ZipArchive;

use machbox_core::inspector as ei;
use machbox_core::macho;
pub use machbox_core::repack::{
    copy_dir_deref, extract_zip_preserving_frameworks, find_godot_pck_source,
    godot_tag_for_version, is_valid_arm64_love_app, repack_game_local, LocalRunnerPaths,
    RepackResult, LOVE2D_OFFICIAL_URL,
};

use crate::paths::{machbox_runners_dir, ResourceLocator};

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
        .find(|e| {
            e.file_type().is_dir() && e.file_name().to_string_lossy().eq_ignore_ascii_case("love.app")
        })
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
    progress_cb(
        "repack",
        &format!("正在下载官方 Godot {tag} ARM64 运行模板..."),
        0.12,
    );
    let cache_app = machbox_runners_dir()
        .join("godot")
        .join(&minor)
        .join("Godot.app");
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

    let mut runners = LocalRunnerPaths::default();
    match chosen.as_str() {
        "love2d" => {
            if !is_valid_arm64_love_app(source_path) {
                runners.love_app = Some(resolve_love2d_runner(progress_cb)?);
            }
        }
        "rpgmaker" => {
            let host_bin = locator
                .rpgmaker_host()
                .filter(|p| p.is_file())
                .ok_or_else(|| "安装包缺少预编译 RpgMakerHost 运行器".to_string())?;
            runners.rpgmaker_host = Some(host_bin);
        }
        "godot" => {
            let (_, gi) = find_godot_pck_source(source_path, index)?;
            runners.godot_app = Some(resolve_godot_runner(&gi.godot_version, progress_cb)?);
        }
        "fna" => {
            let runner_app = machbox_runners_dir().join("fna").join("FNAHost.app");
            let runner_exe = runner_app.join("Contents/MacOS/FNAHost");
            if !runner_app.is_dir() || !runner_exe.is_file() {
                return Err("FNA/MonoGame L2 换壳需要已预构建的 FNAHost.app 底座（~/.maccontainer/runners/fna/FNAHost.app），请在 Mac 构建一次或导入 macOS 原生版。".to_string());
            }
            runners.fna_host_app = Some(runner_app);
        }
        _ => {}
    }

    repack_game_local(source_path, out_app, &chosen, &runners, index)
}

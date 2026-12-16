//! On-device iOS game staging and Mach-O retargeting planner.
//!
//! Converts raw downloaded game directories (`L0` ARM64 `.app`, `L1` pure-data
//! repack, `L2` FNA/MonoGame/GameMaker VM, or `L4` Madeira Windows PE) into
//! ready-to-launch bundles in `staged_game_dir`. Any Mach-O or generated stub
//! `.dylib` that requires `.p12` signing is written ONLY to a brand-new temporary
//! file (`<final_target_path>.signing_tmp_<uuid>`) and returned in `files_to_sign`
//! so `container/selfsign.c` never mutates an existing vnode/inode in place.

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use regex::Regex;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use uuid::Uuid;
use walkdir::WalkDir;

use crate::gap::{self, IosSdkIndex};
use crate::inspector::ExecutionMode;
use crate::macho;
use crate::repack::{
    copy_dir_deref, discover_local_steam_app_id, ios_path, lib_name, mutate_via_new_inode,
    rel_loader, repair_framework_symlinks_in_app, safe_bundle_id, safe_bundle_name,
};
use crate::scan_reservations::{self, ReservationSite};
use crate::steam::planner::InstallPlan;
use crate::stub;

/// Item staged at a brand-new unsigned temporary path ready for `selfsign.c` atomic signing.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingSignItem {
    pub tmp_unsigned_path: String,
    pub final_target_path: String,
    pub is_main_executable: bool,
}

/// Complete result returned by `stage_game_for_ios` / `machbox_stage_game_for_ios_json`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageGameForIosResult {
    pub ok: bool,
    pub game_id: String,
    pub name: String,
    pub tier: String,
    pub execution_mode: ExecutionMode,
    pub engine: String,
    pub staged_game_dir: String,
    pub manifest_path: String,
    pub requires_p12_signing: bool,
    pub requires_jit: bool,
    pub bundled_runner_path: Option<String>,
    pub files_to_sign: Vec<PendingSignItem>,
    pub generated_shims: Vec<String>,
    #[serde(default)]
    pub missing_optional_natives: Vec<String>,
    pub notes: Vec<String>,
}

/// Entry inside `<game_dir>/AOTCache/aot_manifest.json` linking a managed `.dll`/`.exe`
/// SHA-256 digest to a precompiled and `.p12`-signed ARM64 `.aot.dylib`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AotCacheEntry {
    pub assembly_name: String,
    pub source_dll_rel: String,
    pub source_sha256: String,
    pub aot_dylib_rel: String,
    pub aot_symbol_name: String,
    #[serde(default)]
    pub opt_level: u32,
    #[serde(default)]
    pub signed_team: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AotCacheManifest {
    #[serde(default = "default_aot_schema_version")]
    pub schema_version: u32,
    #[serde(default)]
    pub entries: Vec<AotCacheEntry>,
}

fn default_aot_schema_version() -> u32 {
    1
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AotCacheValidation {
    pub valid_entries: Vec<AotCacheEntry>,
    pub stale_assemblies: Vec<String>,
}

/// Computes lowercase hex SHA-256 of a file without buffering the whole file in memory.
pub fn sha256_file_hex(path: &Path) -> Result<String, String> {
    let mut f = fs::File::open(path).map_err(|e| format!("open {}: {e}", path.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65536];
    loop {
        let n = f.read(&mut buf).map_err(|e| format!("read {}: {e}", path.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

/// Validates `<game_dir>/AOTCache/aot_manifest.json` against the current `.dll`/`.exe`
/// files on disk so updated games automatically invalidate stale `.aot.dylib` entries.
pub fn validate_aot_cache_manifest(game_dir: &Path) -> AotCacheValidation {
    let manifest_path = game_dir.join("AOTCache").join("aot_manifest.json");
    let raw = match fs::read_to_string(&manifest_path) {
        Ok(s) => s,
        Err(_) => {
            return AotCacheValidation {
                valid_entries: Vec::new(),
                stale_assemblies: Vec::new(),
            };
        }
    };
    let parsed: AotCacheManifest = match serde_json::from_str(&raw) {
        Ok(m) => m,
        Err(_) => {
            return AotCacheValidation {
                valid_entries: Vec::new(),
                stale_assemblies: vec!["<corrupt_manifest>".to_string()],
            };
        }
    };

    let mut valid_entries = Vec::new();
    let mut stale_assemblies = Vec::new();

    for entry in parsed.entries {
        if entry.source_dll_rel.contains("..")
            || entry.aot_dylib_rel.contains("..")
            || Path::new(&entry.source_dll_rel).is_absolute()
            || Path::new(&entry.aot_dylib_rel).is_absolute()
        {
            stale_assemblies.push(entry.assembly_name);
            continue;
        }
        let src_path = game_dir.join(&entry.source_dll_rel);
        let aot_path = game_dir.join(&entry.aot_dylib_rel);
        if !src_path.is_file() || !aot_path.is_file() {
            stale_assemblies.push(entry.assembly_name);
            continue;
        }
        match sha256_file_hex(&src_path) {
            Ok(actual) if actual.eq_ignore_ascii_case(&entry.source_sha256) => {
                valid_entries.push(entry);
            }
            _ => stale_assemblies.push(entry.assembly_name),
        }
    }

    AotCacheValidation {
        valid_entries,
        stale_assemblies,
    }
}

/// Generates a Mono `dllmap` XML file bridging Windows/FNA P/Invoke targets (`fmod`,
/// `fmodstudio`, `SDL2`) to native ARM64 iOS libraries (`@rpath/libfmod.dylib`, etc.).
pub fn generate_fna_dllmap_xml(fmod_target: &str, fmodstudio_target: &str) -> String {
    let fmod = if fmod_target.is_empty() {
        "@rpath/libfmod.dylib"
    } else {
        fmod_target
    };
    let fmodstudio = if fmodstudio_target.is_empty() {
        "@rpath/libfmodstudio.dylib"
    } else {
        fmodstudio_target
    };
    format!(
        r#"<configuration>
  <dllmap dll="fmod" target="{fmod}" />
  <dllmap dll="fmod.dll" target="{fmod}" />
  <dllmap dll="fmod64" target="{fmod}" />
  <dllmap dll="fmod64.dll" target="{fmod}" />
  <dllmap dll="fmodL" target="{fmod}" />
  <dllmap dll="fmodL.dll" target="{fmod}" />
  <dllmap dll="fmodstudio" target="{fmodstudio}" />
  <dllmap dll="fmodstudio.dll" target="{fmodstudio}" />
  <dllmap dll="fmodstudio64" target="{fmodstudio}" />
  <dllmap dll="fmodstudio64.dll" target="{fmodstudio}" />
  <dllmap dll="fmodstudioL" target="{fmodstudio}" />
  <dllmap dll="fmodstudioL.dll" target="{fmodstudio}" />
  <dllmap dll="SDL2" target="@rpath/libFNAHost.dylib" />
  <dllmap dll="SDL2.dll" target="@rpath/libFNAHost.dylib" />
  <dllmap dll="libSDL2-2.0.so.0" target="@rpath/libFNAHost.dylib" />
</configuration>
"#
    )
}

fn default_base_shim_exports() -> HashMap<String, HashSet<String>> {
    let mut map = HashMap::new();
    for name in [
        "AppKit",
        "Cocoa",
        "OpenGL",
        "libSystem",
        "CoreGraphics",
        "CoreVideo",
        "CoreAudio",
        "AudioUnit",
        "IOKit",
        "Security",
        "Metal",
        "Carbon",
        "CoreServices",
        "SystemConfiguration",
        "libcurl",
        "libswiftCore",
    ] {
        map.insert(name.to_string(), HashSet::new());
    }
    map
}

fn load_base_exports(bundled_frameworks_dir: Option<&Path>) -> HashMap<String, HashSet<String>> {
    if let Some(fw_dir) = bundled_frameworks_dir {
        let base_json = fw_dir
            .parent()
            .unwrap_or(fw_dir)
            .join("base_shims.json");
        if base_json.is_file() {
            if let Ok(parsed) = gap::load_base_shims_json(&base_json) {
                return parsed;
            }
        }
        // Derive available base shims from libShim_<Name>.dylib filenames in Frameworks/
        if let Ok(rd) = fs::read_dir(fw_dir) {
            let mut derived = HashMap::new();
            for ent in rd.flatten() {
                let name = ent.file_name().to_string_lossy().into_owned();
                if let Some(stem) = name
                    .strip_prefix("libShim_")
                    .and_then(|s| s.strip_suffix(".dylib"))
                {
                    derived.insert(stem.to_string(), HashSet::new());
                }
            }
            if !derived.is_empty() {
                return derived;
            }
        }
    }
    default_base_shim_exports()
}

fn load_sdk_index(bundled_frameworks_dir: Option<&Path>) -> IosSdkIndex {
    if let Some(fw_dir) = bundled_frameworks_dir {
        let app_root = fw_dir.parent().unwrap_or(fw_dir);
        for cand in [
            fw_dir.join("ios_sdk_index.txt.xz"),
            app_root.join("ios_sdk_index.txt.xz"),
        ] {
            if cand.is_file() {
                if let Ok(idx) = IosSdkIndex::load_xz(&cand) {
                    return idx;
                }
            }
        }
    }
    IosSdkIndex::default()
}

fn find_app_bundle(raw_download_dir: &Path) -> Option<PathBuf> {
    if raw_download_dir.join("Contents/Info.plist").is_file() {
        return Some(raw_download_dir.to_path_buf());
    }
    for ent in WalkDir::new(raw_download_dir)
        .min_depth(1)
        .max_depth(3)
        .into_iter()
        .flatten()
    {
        if ent.file_type().is_dir()
            && ent
                .file_name()
                .to_string_lossy()
                .to_ascii_lowercase()
                .ends_with(".app")
            && ent.path().join("Contents/Info.plist").is_file()
        {
            return Some(ent.path().to_path_buf());
        }
    }
    None
}

fn make_game_id(name: &str, app_id: u32) -> String {
    let clean = safe_bundle_name(name)
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '_' | '-') {
                c.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect::<String>();
    let trimmed = clean.trim_matches('_').to_string();
    if !trimmed.is_empty() {
        trimmed
    } else if app_id > 0 {
        format!("steam_{app_id}")
    } else {
        format!("game_{}", Uuid::new_v4().simple())
    }
}

fn new_signing_tmp_path(final_target: &Path) -> PathBuf {
    let fname = final_target
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("macho");
    final_target
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join(format!("{fname}.signing_tmp_{}", Uuid::new_v4().simple()))
}

fn resolve_bundled_runner(
    engine: &str,
    bundled_frameworks_dir: Option<&Path>,
) -> (Option<String>, &'static str) {
    let fw_names: &[&str] = match engine {
        "rpgmaker" => &["libRpgMakerHost.dylib"],
        "fna" | "monogame" => &["libFNAHost.dylib"],
        "godot" => &["libGodotHost.dylib", "libGodot4Host.dylib", "libGodot3Host.dylib"],
        "love2d" | "love" => &["libLoveHost.dylib"],
        "renpy" => &["libRenPyHost.dylib"],
        "gamemaker_vm" | "gamemaker" => &["libGameMakerHost.dylib"],
        _ => &[],
    };
    if let Some(fw_dir) = bundled_frameworks_dir {
        for cand in fw_names {
            if fw_dir.join(cand).is_file() {
                return (Some(format!("@executable_path/Frameworks/{cand}")), cand);
            }
        }
    }
    let default_name = fw_names.first().copied().unwrap_or("");
    if default_name.is_empty() {
        (None, "")
    } else {
        (Some(format!("@executable_path/Frameworks/{default_name}")), default_name)
    }
}

fn find_rpgmaker_www_dir(root: &Path) -> Option<PathBuf> {
    if root.join("index.html").is_file() && root.join("js").is_dir() {
        return Some(root.to_path_buf());
    }
    if root.join("www/index.html").is_file() {
        return Some(root.join("www"));
    }
    for ent in WalkDir::new(root)
        .min_depth(1)
        .max_depth(4)
        .into_iter()
        .flatten()
    {
        if ent.file_type().is_dir()
            && ent.file_name().to_string_lossy().eq_ignore_ascii_case("www")
            && ent.path().join("index.html").is_file()
        {
            return Some(ent.path().to_path_buf());
        }
    }
    None
}

fn target_ios_platform() -> u32 {
    if std::env::var("MACHBOX_TARGET_PLATFORM")
        .map(|v| v.eq_ignore_ascii_case("iossimulator"))
        .unwrap_or(false)
        || cfg!(all(target_os = "ios", target_abi = "sim"))
    {
        macho::PLATFORM_IOSSIMULATOR
    } else {
        macho::PLATFORM_IOS
    }
}

fn target_stub_platform_name() -> &'static str {
    if target_ios_platform() == macho::PLATFORM_IOSSIMULATOR {
        "iossimulator"
    } else {
        "ios"
    }
}

fn resolve_windows_launch_exe(win_root: &Path, launch_hint: Option<&str>) -> Option<String> {
    if let Some(hint) = launch_hint.map(str::trim).filter(|s| !s.is_empty()) {
        let norm_hint = hint.replace('\\', "/").trim_start_matches("./").to_string();
        let exact = win_root.join(&norm_hint);
        if exact.is_file() {
            return Some(norm_hint);
        }
        let low_hint = norm_hint.to_ascii_lowercase();
        let mut fallback_base_match: Option<String> = None;
        let hint_base = Path::new(&low_hint)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        for ent in WalkDir::new(win_root).max_depth(6).into_iter().flatten() {
            if !ent.file_type().is_file() {
                continue;
            }
            let rel = match ent.path().strip_prefix(win_root) {
                Ok(p) => p.to_string_lossy().replace('\\', "/"),
                Err(_) => continue,
            };
            let rel_low = rel.to_ascii_lowercase();
            if rel_low == low_hint {
                return Some(rel);
            }
            if fallback_base_match.is_none()
                && !hint_base.is_empty()
                && rel_low.rsplit('/').next() == Some(hint_base)
            {
                fallback_base_match = Some(rel);
            }
        }
        if fallback_base_match.is_some() {
            return fallback_base_match;
        }
    }
    find_windows_primary_exe(win_root)
}

fn find_windows_primary_exe(dir: &Path) -> Option<String> {
    let mut best: Option<(u64, String)> = None;
    for ent in WalkDir::new(dir).max_depth(4).into_iter().flatten() {
        if !ent.file_type().is_file() {
            continue;
        }
        let name = ent.file_name().to_string_lossy().to_string();
        let low = name.to_ascii_lowercase();
        if !low.ends_with(".exe")
            || low.contains("unins")
            || low.contains("crash")
            || low.contains("redist")
            || low.contains("setup")
        {
            continue;
        }
        let rel = ent
            .path()
            .strip_prefix(dir)
            .ok()
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .unwrap_or(name);
        let sz = ent.metadata().map(|m| m.len()).unwrap_or(0);
        if best.as_ref().map_or(true, |(b_sz, _)| sz > *b_sz) {
            best = Some((sz, rel));
        }
    }
    best.map(|(_, r)| r)
}

fn stage_l1_repack(
    raw_download_dir: &Path,
    staged_game_dir: &Path,
    bundled_frameworks_dir: Option<&Path>,
    plan: &InstallPlan,
) -> Result<StageGameForIosResult, String> {
    let mac_root = staged_game_dir.join("Mac");
    let contents = mac_root.join("Contents");
    let res_dir = contents.join("Resources");
    fs::create_dir_all(&res_dir).map_err(|e| format!("create_dir_all {}: {e}", res_dir.display()))?;

    let engine = plan.engine.as_str();
    if engine == "rpgmaker" {
        let src_www = find_rpgmaker_www_dir(raw_download_dir).unwrap_or_else(|| raw_download_dir.to_path_buf());
        copy_dir_deref(&src_www, &res_dir.join("www"), &[])?;
    } else {
        copy_dir_deref(raw_download_dir, &res_dir.join("game"), &[])?;
    }

    let game_id = make_game_id(&plan.app_name, plan.app_id);
    let (runner_ref, runner_lib) = resolve_bundled_runner(engine, bundled_frameworks_dir);
    let manifest_path = staged_game_dir.join("game_manifest.json");
    let exe_name = if runner_lib.is_empty() {
        engine.to_string()
    } else {
        runner_lib
            .trim_start_matches("lib")
            .trim_end_matches(".dylib")
            .to_string()
    };

    if plan.app_id > 0 {
        let _ = fs::write(mac_root.join("steam_appid.txt"), format!("{}\n", plan.app_id));
    }

    let manifest = serde_json::json!({
        "id": game_id,
        "name": plan.app_name,
        "bundle_id": format!("com.macosgametoios.game.{}", safe_bundle_id(&game_id)),
        "exe_name": exe_name,
        "dylib_rel": runner_ref.clone().unwrap_or_default(),
        "mac_root_rel": "Mac",
        "entry_offset": 0,
        "block_network": true,
        "cold_boot": false,
        "bounded_reservations": false,
        "reservation_sites": [],
        "redirects": {},
        "app_parent_redirect": "",
        "signed_team": "",
        "tier": "L1",
        "execution_mode": "arm_repack",
        "engine": plan.engine,
        "requires_p12_signing": false,
        "requires_jit": false,
        "steam_app_id": plan.app_id.to_string(),
    });
    fs::write(
        &manifest_path,
        serde_json::to_string_pretty(&manifest).unwrap_or_default(),
    )
    .map_err(|e| format!("write game_manifest.json: {e}"))?;

    Ok(StageGameForIosResult {
        ok: true,
        game_id,
        name: plan.app_name.clone(),
        tier: "L1".to_string(),
        execution_mode: ExecutionMode::ArmRepack,
        engine: plan.engine.clone(),
        staged_game_dir: staged_game_dir.to_string_lossy().into_owned(),
        manifest_path: manifest_path.to_string_lossy().into_owned(),
        requires_p12_signing: false,
        requires_jit: false,
        bundled_runner_path: runner_ref,
        files_to_sign: Vec::new(),
        generated_shims: Vec::new(),
        missing_optional_natives: Vec::new(),
        notes: vec![format!("Staged L1 {engine} package without .p12 signing or JIT.")],
    })
}

fn stage_l2_repack(
    raw_download_dir: &Path,
    staged_game_dir: &Path,
    bundled_frameworks_dir: Option<&Path>,
    plan: &InstallPlan,
) -> Result<StageGameForIosResult, String> {
    let mac_root = staged_game_dir.join("Mac");
    let contents = mac_root.join("Contents");
    let res_dir = contents.join("Resources");
    let game_dir = res_dir.join("game");
    let fw_dir = contents.join("Frameworks");
    fs::create_dir_all(&game_dir).map_err(|e| e.to_string())?;
    copy_dir_deref(raw_download_dir, &game_dir, &["_CodeSignature"])?;

    let mut files_to_sign = Vec::new();
    let mut notes = Vec::new();
    let mut missing_optional_natives = Vec::new();
    let base_exports = load_base_exports(bundled_frameworks_dir);
    let idx = load_sdk_index(bundled_frameworks_dir);

    let mut needs_fmod = plan.fmod_dependency;
    let mut needs_fmodstudio = false;
    let mut staged_fmod = false;
    let mut staged_fmodstudio = false;

    // Scan for native ARM64 Mach-O plugins (such as extracted libfmod.dylib / libfmodstudio.dylib)
    // and Windows/managed FMOD references.
    let mut native_plugins = Vec::new();
    let mut seen_plugin_names = HashSet::new();
    for ent in WalkDir::new(&game_dir).into_iter().flatten() {
        let p = ent.path();
        let fname = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        let low = fname.to_ascii_lowercase();
        if low.starts_with("fmodstudio") && (low.ends_with(".dll") || low.ends_with(".config")) {
            needs_fmodstudio = true;
            needs_fmod = true;
        } else if low.starts_with("fmod") && (low.ends_with(".dll") || low.ends_with(".config")) {
            needs_fmod = true;
        }
        if !macho::is_macho_binary(p) {
            continue;
        }
        if low.starts_with("libsteam_api")
            && bundled_frameworks_dir
                .map(|d| d.join("libsteam_api.dylib").is_file())
                .unwrap_or(false)
        {
            continue;
        }
        if macho::macho_archs(p).iter().any(|a| a.starts_with("arm64"))
            && seen_plugin_names.insert(low.clone())
        {
            native_plugins.push(p.to_path_buf());
        }
    }

    // Also inspect user-supplied sandbox `Documents/Runners/FMOD` if staging inside Documents/Games/<id>
    if needs_fmod || needs_fmodstudio {
        if let Some(sandbox_fmod_dir) = staged_game_dir
            .parent()
            .and_then(|p| p.parent())
            .map(|docs| docs.join("Runners").join("FMOD"))
        {
            if sandbox_fmod_dir.is_dir() {
                if let Ok(rd) = fs::read_dir(&sandbox_fmod_dir) {
                    for ent in rd.flatten() {
                        let p = ent.path();
                        let low = ent.file_name().to_string_lossy().to_ascii_lowercase();
                        if low.ends_with(".dylib")
                            && low.contains("fmod")
                            && macho::is_macho_binary(&p)
                            && macho::macho_archs(&p).iter().any(|a| a.starts_with("arm64"))
                            && seen_plugin_names.insert(low)
                        {
                            native_plugins.push(p);
                        }
                    }
                }
            }
        }
    }

    if !native_plugins.is_empty() {
        fs::create_dir_all(&fw_dir).map_err(|e| e.to_string())?;
        for src_plugin in native_plugins {
            let fname = src_plugin
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("plugin.dylib")
                .to_string();
            let final_target = fw_dir.join(&fname);
            let tmp_unsigned = new_signing_tmp_path(&final_target);
            let inter_tmp = fw_dir.join(format!(".retarget_{}.tmp", Uuid::new_v4().simple()));

            macho::retarget_macho_to_new_file(
                &src_plugin,
                &inter_tmp,
                (17, 0, 0),
                (18, 0, 0),
                target_ios_platform(),
            )
            .map_err(|e| format!("retarget L2 native plugin {}: {e}", src_plugin.display()))?;

            let mut change_deps = HashMap::new();
            for dep in macho::get_dependents(&inter_tmp).unwrap_or_default() {
                let dn = lib_name(&dep);
                if dep.starts_with('/') && base_exports.contains_key(&dn) {
                    change_deps.insert(
                        dep,
                        format!("@executable_path/Frameworks/libShim_{dn}.dylib"),
                    );
                } else if dep.starts_with("/System/") {
                    let ip = ios_path(&dep, &idx.names);
                    if ip != dep && idx.names.contains(&ip) {
                        change_deps.insert(dep, ip);
                    }
                }
            }
            macho::rewrite_load_commands(
                &inter_tmp,
                &tmp_unsigned,
                &change_deps,
                &HashMap::new(),
                &[
                    "@executable_path/Frameworks".to_string(),
                    "@loader_path".to_string(),
                ],
                Some(&format!("@rpath/{fname}")),
                true,
            )
            .map_err(|e| e.to_string())?;
            let _ = fs::remove_file(&inter_tmp);

            let fname_low = fname.to_ascii_lowercase();
            if fname_low.contains("fmodstudio") {
                staged_fmodstudio = true;
            } else if fname_low.contains("fmod") {
                staged_fmod = true;
            }

            files_to_sign.push(PendingSignItem {
                tmp_unsigned_path: tmp_unsigned.to_string_lossy().into_owned(),
                final_target_path: final_target.to_string_lossy().into_owned(),
                is_main_executable: false,
            });
            notes.push(format!("Prepared L2 native plugin for new-inode signing: {fname}"));
        }
    }

    if needs_fmod {
        let bundled_has_fmod = bundled_frameworks_dir
            .map(|d| d.join("libfmod.dylib").is_file())
            .unwrap_or(false);
        if !staged_fmod && !bundled_has_fmod {
            missing_optional_natives.push("libfmod.dylib".to_string());
        }
    }
    if needs_fmodstudio {
        let bundled_has_studio = bundled_frameworks_dir
            .map(|d| d.join("libfmodstudio.dylib").is_file())
            .unwrap_or(false);
        if !staged_fmodstudio && !bundled_has_studio {
            missing_optional_natives.push("libfmodstudio.dylib".to_string());
        }
    }

    let mut dllmap_rel = String::new();
    if plan.engine == "fna" || plan.engine == "monogame" {
        let fmod_target = "@rpath/libfmod.dylib";
        let fmodstudio_target = "@rpath/libfmodstudio.dylib";
        let xml = generate_fna_dllmap_xml(fmod_target, fmodstudio_target);
        let _ = fs::write(staged_game_dir.join("fna_dllmap.config"), &xml);
        let _ = fs::write(res_dir.join("fna_dllmap.config"), &xml);
        dllmap_rel = "Mac/Contents/Resources/fna_dllmap.config".to_string();
    }

    let requires_p12 = !files_to_sign.is_empty();
    let game_id = make_game_id(&plan.app_name, plan.app_id);
    let (runner_ref, runner_lib) = resolve_bundled_runner(&plan.engine, bundled_frameworks_dir);
    let exe_name = if runner_lib.is_empty() {
        "FNAHost".to_string()
    } else {
        runner_lib
            .trim_start_matches("lib")
            .trim_end_matches(".dylib")
            .to_string()
    };

    if plan.engine == "fna" || plan.engine == "monogame" {
        if let Some(entry_dll) = fs::read_dir(&game_dir).ok().and_then(|rd| {
            rd.flatten()
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .find(|n| {
                    let l = n.to_ascii_lowercase();
                    l.ends_with(".exe") || l.ends_with(".dll") && l != "fna.dll" && !l.starts_with("system.")
                })
        }) {
            let fna_man = serde_json::json!({
                "entry_assembly": entry_dll,
                "env": {
                    "FNA3D_FORCE_DRIVER": "OpenGL",
                    "DOTNET_SYSTEM_GLOBALIZATION_INVARIANT": "1"
                }
            });
            let _ = fs::write(
                res_dir.join("fna_manifest.json"),
                serde_json::to_string_pretty(&fna_man).unwrap_or_default(),
            );
        }
    }

    let manifest_path = staged_game_dir.join("game_manifest.json");
    if plan.app_id > 0 {
        let _ = fs::write(mac_root.join("steam_appid.txt"), format!("{}\n", plan.app_id));
    }

    let manifest = serde_json::json!({
        "id": game_id,
        "name": plan.app_name,
        "bundle_id": format!("com.macosgametoios.game.{}", safe_bundle_id(&game_id)),
        "exe_name": exe_name,
        "dylib_rel": runner_ref.clone().unwrap_or_default(),
        "mac_root_rel": "Mac",
        "entry_offset": 0,
        "block_network": true,
        "cold_boot": false,
        "bounded_reservations": false,
        "reservation_sites": [],
        "redirects": {},
        "app_parent_redirect": "",
        "signed_team": "",
        "tier": "L2",
        "execution_mode": "arm_repack",
        "engine": plan.engine,
        "fmod_dependency": needs_fmod || plan.fmod_dependency,
        "dllmap_rel": dllmap_rel,
        "missing_optional_natives": missing_optional_natives,
        "requires_p12_signing": requires_p12,
        "requires_jit": false,
        "steam_app_id": plan.app_id.to_string(),
    });
    fs::write(
        &manifest_path,
        serde_json::to_string_pretty(&manifest).unwrap_or_default(),
    )
    .map_err(|e| format!("write game_manifest.json: {e}"))?;

    Ok(StageGameForIosResult {
        ok: true,
        game_id,
        name: plan.app_name.clone(),
        tier: "L2".to_string(),
        execution_mode: ExecutionMode::ArmRepack,
        engine: plan.engine.clone(),
        staged_game_dir: staged_game_dir.to_string_lossy().into_owned(),
        manifest_path: manifest_path.to_string_lossy().into_owned(),
        requires_p12_signing: requires_p12,
        requires_jit: false,
        bundled_runner_path: runner_ref,
        files_to_sign,
        generated_shims: Vec::new(),
        missing_optional_natives,
        notes,
    })
}

fn stage_l0_arm_native(
    raw_download_dir: &Path,
    staged_game_dir: &Path,
    bundled_frameworks_dir: Option<&Path>,
    plan: &InstallPlan,
) -> Result<StageGameForIosResult, String> {
    let mac_app = find_app_bundle(raw_download_dir).ok_or_else(|| {
        format!(
            "cannot find macOS .app bundle with Contents/Info.plist under {}",
            raw_download_dir.display()
        )
    })?;
    let src_contents = mac_app.join("Contents");
    let info_p = src_contents.join("Info.plist");
    let plist_val =
        plist::Value::from_file(&info_p).map_err(|e| format!("read Info.plist failed: {e}"))?;
    let dict = plist_val
        .as_dictionary()
        .ok_or_else(|| "Info.plist root must be dictionary".to_string())?;
    let exe = dict
        .get("CFBundleExecutable")
        .and_then(|v| v.as_string())
        .ok_or_else(|| "Info.plist missing CFBundleExecutable".to_string())?
        .to_string();
    let bundle_id = dict
        .get("CFBundleIdentifier")
        .and_then(|v| v.as_string())
        .unwrap_or("com.macosgametoios.guest")
        .to_string();
    let display_name = dict
        .get("CFBundleDisplayName")
        .or_else(|| dict.get("CFBundleName"))
        .and_then(|v| v.as_string())
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
        .unwrap_or_else(|| plan.app_name.clone());

    let game_id = make_game_id(&display_name, plan.app_id);
    let mac_root = staged_game_dir.join("Mac");
    let contents = mac_root.join("Contents");
    let _ = fs::remove_dir_all(staged_game_dir);
    fs::create_dir_all(&contents).map_err(|e| e.to_string())?;
    copy_dir_deref(&src_contents, &contents, &["_CodeSignature"])?;
    repair_framework_symlinks_in_app(&mac_root);
    let _ = fs::remove_dir_all(contents.join("_CodeSignature"));

    // LÖVE runs 5 `for i=1, 100 do end` LuaJIT warmup loops before calling `jit.off()`,
    // which triggers SIGILL on Zero-JIT iOS when an arm64 LÖVE bundle is staged as L0.
    let love_fw_bin = contents.join("Frameworks/love.framework/love");
    if love_fw_bin.is_file() {
        let needle = b"for i=1, 100 do end";
        let repl = b"jit.off()          ";
        if let Ok(mut raw) = fs::read(&love_fw_bin) {
            let mut start = 0usize;
            let mut changed = false;
            while let Some(pos) = raw[start..].windows(needle.len()).position(|w| w == needle) {
                let abs = start + pos;
                raw[abs..abs + repl.len()].copy_from_slice(repl);
                start = abs + repl.len();
                changed = true;
            }
            if changed {
                let _ = fs::write(&love_fw_bin, &raw);
            }
        }
    }

    let mut steam_app_id = discover_local_steam_app_id(raw_download_dir);
    if steam_app_id.is_empty() && plan.app_id > 0 {
        steam_app_id = plan.app_id.to_string();
    }

    for ent in WalkDir::new(&mac_root).into_iter().flatten() {
        if ent.file_type().is_file()
            && ent
                .file_name()
                .to_string_lossy()
                .to_ascii_lowercase()
                .ends_with(".metallib")
        {
            let _ = mutate_via_new_inode(ent.path(), macho::patch_metallib_header);
        }
    }

    let macos_dir = contents.join("MacOS");
    let orig_exe = macos_dir.join(&exe);
    if !orig_exe.is_file() {
        return Err(format!("main executable missing at {}", orig_exe.display()));
    }
    let main_dylib_target = macos_dir.join(format!("{exe}.dylib"));

    let all_machos: Vec<PathBuf> = WalkDir::new(&mac_root)
        .into_iter()
        .flatten()
        .filter(|e| macho::is_macho_binary(e.path()))
        .map(|e| e.path().to_path_buf())
        .collect();

    let base_exports = load_base_exports(bundled_frameworks_dir);
    let mut idx = load_sdk_index(bundled_frameworks_dir);
    let mut machos_to_stage: Vec<(PathBuf, PathBuf, bool)> = Vec::new();
    let mut retargeted_intermediates: Vec<(PathBuf, PathBuf, bool)> = Vec::new();

    for m in all_machos {
        let archs = macho::macho_archs(&m);
        if !archs.iter().any(|a| a.starts_with("arm64")) {
            if m == orig_exe {
                return Err(format!("main executable lacks arm64 slice (archs={archs:?})"));
            }
            let _ = fs::remove_file(&m);
            continue;
        }
        let is_main = m == orig_exe;
        let final_target = if is_main {
            main_dylib_target.clone()
        } else {
            m.clone()
        };

        let inter_ios = macos_dir.join(format!(".retarget_{}.tmp", Uuid::new_v4().simple()));
        macho::retarget_macho_to_new_file(&m, &inter_ios, (17, 0, 0), (18, 0, 0), target_ios_platform())
            .map_err(|e| format!("retarget {} failed: {e}", m.display()))?;

        retargeted_intermediates.push((inter_ios, final_target.clone(), is_main));
        machos_to_stage.push((m, final_target, is_main));
    }

    let mut converted_intermediates: Vec<(PathBuf, PathBuf, bool)> = Vec::new();
    let mut entry_offset = 0u64;
    for (inter_ios, final_target, is_main) in retargeted_intermediates {
        if is_main {
            let dylib_id = format!(
                "@loader_path/{}",
                final_target.file_name().unwrap_or_default().to_string_lossy()
            );
            let conv_tmp = macos_dir.join(format!(".conv_{}.tmp", Uuid::new_v4().simple()));
            entry_offset = macho::convert_execute_to_dylib(&inter_ios, &conv_tmp, &dylib_id)
                .map_err(|e| format!("convert_execute_to_dylib failed: {e}"))?;
            let _ = fs::remove_file(&inter_ios);
            converted_intermediates.push((conv_tmp, final_target, true));
        } else {
            converted_intermediates.push((inter_ios, final_target, false));
        }
    }

    let mut reservation_sites: Vec<ReservationSite> = Vec::new();
    for (bin_path, _, is_main) in &converted_intermediates {
        let sz = fs::metadata(bin_path).map(|md| md.len()).unwrap_or(0);
        if *is_main || sz >= (4 << 20) {
            if let Ok(sites) = scan_reservations::scan_macho_reservations(bin_path, 8, 4) {
                reservation_sites.extend(sites);
            }
        }
    }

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
    let is_known_ios_syslib = |p: &str| -> bool {
        p.starts_with("/usr/lib/libSystem")
            || p.starts_with("/usr/lib/libobjc")
            || p.starts_with("/usr/lib/libc++")
            || p.starts_with("/usr/lib/libz")
            || p.starts_with("/usr/lib/libbz2")
            || p.starts_with("/usr/lib/libiconv")
            || p.starts_with("/usr/lib/libsqlite3")
            || p.starts_with("/usr/lib/libxml2")
            || p.contains("Foundation.framework")
            || p.contains("CoreFoundation.framework")
            || p.contains("QuartzCore.framework")
            || p.contains("GameController.framework")
            || p.contains("CoreHaptics.framework")
            || p.contains("AVFoundation.framework")
            || p.contains("Metal.framework")
            || p.contains("MetalKit.framework")
            || p.contains("CoreText.framework")
            || p.contains("ImageIO.framework")
            || p.contains("CoreMedia.framework")
            || p.contains("UIKit.framework")
            || p.contains("WebKit.framework")
            || p.contains("StoreKit.framework")
    };
    let target_of = |p: &str| -> Option<String> {
        let ln = lib_name(p);
        let t = reexport_instead
            .get(ln.as_str())
            .map(|s| s.to_string())
            .unwrap_or_else(|| ios_path(p, &ios_names));
        if ios_names.contains(&t)
            || t.starts_with("@rpath/")
            || (ios_names.is_empty() && is_known_ios_syslib(p))
        {
            Some(t)
        } else {
            None
        }
    };

    let mut deps_by_bin: HashMap<PathBuf, Vec<String>> = HashMap::new();
    let mut by_name: HashMap<String, String> = HashMap::new();
    let mut missing: HashMap<String, BTreeSet<String>> = HashMap::new();
    let mut foreign: HashMap<String, BTreeSet<String>> = HashMap::new();

    for (bin_path, _, _) in &converted_intermediates {
        let dlist: Vec<String> = macho::get_dependents(bin_path)
            .unwrap_or_default()
            .into_iter()
            .filter(|p| p.starts_with("/System/") || p.starts_with("/usr/lib/") || p.starts_with('@'))
            .collect();
        for dep in &dlist {
            if dep.starts_with('/') {
                by_name.insert(lib_name(dep), dep.clone());
            }
        }
        deps_by_bin.insert(bin_path.clone(), dlist);

        for imp in macho::get_imports(bin_path).unwrap_or_default() {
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
                .map(|s| s.is_empty() || s.contains(&imp.sym))
                .unwrap_or(false)
                || alias
                    .and_then(|a| base_exports.get(a))
                    .map(|s| s.is_empty() || s.contains(&imp.sym))
                    .unwrap_or(false)
            {
                continue;
            }
            if let Some(t) = target_of(&p) {
                if !t.starts_with("@rpath/") && (idx.names.is_empty() || idx.provides(&t, &imp.sym)) {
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

    let system_libs: BTreeSet<String> = deps_by_bin
        .values()
        .flatten()
        .filter(|d| d.starts_with('/'))
        .cloned()
        .collect();
    let shims_dir = staged_game_dir.join("Shims");
    fs::create_dir_all(&shims_dir).map_err(|e| e.to_string())?;

    let needs_game_shim: BTreeSet<String> = system_libs
        .iter()
        .filter(|p| {
            let ln = lib_name(p);
            let missing_syms = missing.get(*p).map(|s| !s.is_empty()).unwrap_or(false);
            let foreign_syms = foreign.get(*p).map(|s| !s.is_empty()).unwrap_or(false);
            if missing_syms || foreign_syms {
                return true;
            }
            if base_exports.contains_key(&ln) {
                return false;
            }
            if let Some(al) = shim_aliases.get(ln.as_str()) {
                if base_exports.contains_key(*al) {
                    return false;
                }
            }
            let known_always_ios = is_known_ios_syslib(p);
            !known_always_ios && target_of(p).is_none()
        })
        .cloned()
        .collect();

    let mut files_to_sign = Vec::new();
    let mut generated_shims = Vec::new();

    for p in &needs_game_shim {
        let name = lib_name(p);
        let final_shim = shims_dir.join(format!("libGameShim_{name}.dylib"));
        let tmp_shim = new_signing_tmp_path(&final_shim);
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
            &tmp_shim,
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
            target_stub_platform_name(),
            "@executable_path/Frameworks/libShim_AppKit.dylib",
            "MCStubObject",
        )
        .map_err(|e| format!("emit stub {name}: {e}"))?;

        generated_shims.push(final_shim.to_string_lossy().into_owned());
        files_to_sign.push(PendingSignItem {
            tmp_unsigned_path: tmp_shim.to_string_lossy().into_owned(),
            final_target_path: final_shim.to_string_lossy().into_owned(),
            is_main_executable: false,
        });
    }

    let guest_fw_dir = contents.join("Frameworks");
    for (bin_path, final_target, is_main) in converted_intermediates {
        let mut change_deps: HashMap<String, String> = HashMap::new();
        let l_to_contents = rel_loader(&final_target, &contents);
        let l_to_macos = rel_loader(&final_target, &macos_dir);
        let dlist = deps_by_bin.get(&bin_path).cloned().unwrap_or_default();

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
                if ip != *dep && (ios_names.is_empty() || ios_names.contains(&ip)) {
                    change_deps.insert(dep.clone(), ip);
                }
            } else if dep.starts_with('@') {
                let low_dn = dn.to_ascii_lowercase();
                if low_dn.contains("steam_api") {
                    change_deps.insert(
                        dep.clone(),
                        "@executable_path/Frameworks/libsteam_api.dylib".to_string(),
                    );
                } else {
                    let norm = dep
                        .replace("@executable_path/../", &format!("{l_to_contents}/"))
                        .replace("@executable_path/", &format!("{l_to_macos}/"));
                    let flattened = ios_path(&norm, &ios_names);
                    if flattened != *dep {
                        change_deps.insert(dep.clone(), flattened);
                    }
                }
            }
        }

        let mut change_rpaths = HashMap::new();
        for rp in macho::get_rpaths(&bin_path).unwrap_or_default() {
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

        let mut wanted_rpaths = vec![
            rel_loader(&final_target, &shims_dir),
            "@executable_path/Frameworks".to_string(),
        ];
        if guest_fw_dir.is_dir() {
            wanted_rpaths.push(rel_loader(&final_target, &guest_fw_dir));
        }
        wanted_rpaths.push("@loader_path".to_string());

        let tmp_unsigned = new_signing_tmp_path(&final_target);
        let main_id = if is_main {
            Some(format!(
                "@loader_path/{}",
                final_target.file_name().unwrap_or_default().to_string_lossy()
            ))
        } else {
            macho::get_install_name(&bin_path).ok().flatten().and_then(|oid| {
                if !oid.starts_with('/') {
                    let ip = ios_path(&oid, &ios_names);
                    if ip != oid {
                        return Some(ip);
                    }
                }
                None
            })
        };
        macho::rewrite_load_commands(
            &bin_path,
            &tmp_unsigned,
            &change_deps,
            &change_rpaths,
            &wanted_rpaths,
            main_id.as_deref(),
            true,
        )
        .map_err(|e| format!("rewrite_load_commands {}: {e}", final_target.display()))?;
        let _ = fs::remove_file(&bin_path);

        files_to_sign.push(PendingSignItem {
            tmp_unsigned_path: tmp_unsigned.to_string_lossy().into_owned(),
            final_target_path: final_target.to_string_lossy().into_owned(),
            is_main_executable: is_main,
        });
    }

    // Remove raw un-retargeted main executable in staged copy (`staged_game_dir` only) so signing
    // places `<exe>.dylib` atomically once `mc_sign_new_inode_atomic` runs.
    let _ = fs::remove_file(&orig_exe);

    let app_base = mac_app.file_name().and_then(|s| s.to_str()).unwrap_or("");
    let staged_folder_name = staged_game_dir
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(&game_id);
    let mut redirects = BTreeMap::new();
    if !app_base.is_empty() && app_base != "Mac" {
        redirects.insert(
            format!("/{app_base}/Contents"),
            format!("Documents/Games/{staged_folder_name}/Mac/Contents"),
        );
    }

    let manifest_path = staged_game_dir.join("game_manifest.json");
    if !steam_app_id.is_empty() {
        let body = format!("{steam_app_id}\n");
        let _ = fs::write(mac_root.join("steam_appid.txt"), &body);
        let _ = fs::write(contents.join("MacOS/steam_appid.txt"), &body);
    }

    let manifest = serde_json::json!({
        "id": game_id,
        "name": display_name,
        "bundle_id": bundle_id,
        "exe_name": exe,
        "dylib_rel": format!("Mac/Contents/MacOS/{exe}.dylib"),
        "mac_root_rel": "Mac",
        "entry_offset": entry_offset,
        "block_network": true,
        "cold_boot": false,
        "bounded_reservations": !reservation_sites.is_empty(),
        "reservation_sites": reservation_sites,
        "redirects": redirects,
        "app_parent_redirect": "",
        "signed_team": "",
        "tier": "L0",
        "execution_mode": "arm_native",
        "engine": plan.engine,
        "requires_p12_signing": true,
        "requires_jit": false,
        "steam_app_id": steam_app_id,
    });
    fs::write(
        &manifest_path,
        serde_json::to_string_pretty(&manifest).unwrap_or_default(),
    )
    .map_err(|e| format!("write game_manifest.json: {e}"))?;

    let _ = machos_to_stage;
    Ok(StageGameForIosResult {
        ok: true,
        game_id,
        name: display_name,
        tier: "L0".to_string(),
        execution_mode: ExecutionMode::ArmNative,
        engine: plan.engine.clone(),
        staged_game_dir: staged_game_dir.to_string_lossy().into_owned(),
        manifest_path: manifest_path.to_string_lossy().into_owned(),
        requires_p12_signing: true,
        requires_jit: false,
        bundled_runner_path: None,
        files_to_sign,
        generated_shims,
        missing_optional_natives: Vec::new(),
        notes: vec!["All modified Mach-O binaries staged to fresh .signing_tmp_* paths (new inode).".to_string()],
    })
}

fn stage_madeira_x86(
    raw_download_dir: &Path,
    staged_game_dir: &Path,
    plan: &InstallPlan,
) -> Result<StageGameForIosResult, String> {
    let win_root = staged_game_dir.join("WinGame");
    let _ = fs::remove_dir_all(staged_game_dir);
    fs::create_dir_all(&win_root).map_err(|e| e.to_string())?;
    copy_dir_deref(raw_download_dir, &win_root, &[])?;

    let exe_rel = resolve_windows_launch_exe(&win_root, plan.launch_executable.as_deref())
        .unwrap_or_else(|| "Game.exe".to_string());
    let exe_name = Path::new(&exe_rel)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("Game.exe")
        .to_string();
    let entry_exe = format!("WinGame/{exe_rel}");
    let exe_parent = win_root
        .join(&exe_rel)
        .parent()
        .map(|p| p.to_path_buf())
        .unwrap_or_else(|| win_root.clone());

    if plan.app_id > 0 {
        let appid_body = format!("{}\n", plan.app_id);
        let _ = fs::write(win_root.join("steam_appid.txt"), &appid_body);
        if exe_parent != win_root && exe_parent.is_dir() {
            let _ = fs::write(exe_parent.join("steam_appid.txt"), &appid_body);
        }
    }

    let has_steam_api_dll = WalkDir::new(&win_root)
        .max_depth(5)
        .into_iter()
        .flatten()
        .any(|e| {
            let low = e.file_name().to_string_lossy().to_ascii_lowercase();
            low == "steam_api.dll" || low == "steam_api64.dll"
        });

    let game_id = make_game_id(&plan.app_name, plan.app_id);
    let manifest_path = staged_game_dir.join("game_manifest.json");

    let manifest = serde_json::json!({
        "id": game_id,
        "name": plan.app_name,
        "bundle_id": format!("com.macosgametoios.madeira.{}", safe_bundle_id(&game_id)),
        "exe_name": exe_name,
        "entry_exe": entry_exe,
        "dylib_rel": "",
        "mac_root_rel": "WinGame",
        "win_root_rel": "WinGame",
        "entry_offset": 0,
        "block_network": false,
        "cold_boot": false,
        "bounded_reservations": false,
        "reservation_sites": [],
        "redirects": {},
        "app_parent_redirect": "",
        "signed_team": "",
        "tier": plan.tier,
        "execution_mode": "x86_madeira",
        "engine": plan.engine,
        "requires_p12_signing": false,
        "requires_jit": true,
        "steam_app_id": plan.app_id.to_string(),
        "launch_workingdir": plan.launch_workingdir.clone().unwrap_or_default(),
        "launch_arguments": plan.launch_arguments.clone().unwrap_or_default(),
        "has_steam_api_dll": has_steam_api_dll,
    });
    fs::write(
        &manifest_path,
        serde_json::to_string_pretty(&manifest).unwrap_or_default(),
    )
    .map_err(|e| format!("write game_manifest.json: {e}"))?;

    Ok(StageGameForIosResult {
        ok: true,
        game_id,
        name: plan.app_name.clone(),
        tier: plan.tier.clone(),
        execution_mode: ExecutionMode::X86Madeira,
        engine: plan.engine.clone(),
        staged_game_dir: staged_game_dir.to_string_lossy().into_owned(),
        manifest_path: manifest_path.to_string_lossy().into_owned(),
        requires_p12_signing: false,
        requires_jit: true,
        bundled_runner_path: None,
        files_to_sign: Vec::new(),
        generated_shims: Vec::new(),
        missing_optional_natives: Vec::new(),
        notes: vec!["Staged L4 x86 Madeira payload ready for dual-engine loader (Step 4).".to_string()],
    })
}

/// Stages a freshly downloaded raw directory into an iOS-ready bundle in `staged_game_dir`.
///
/// Guarantees that every Mach-O requiring `.p12` signing is emitted only to a brand-new temporary
/// file path (`*.signing_tmp_<uuid>`) and never overwrites an existing source inode in place.
pub fn stage_game_for_ios(
    raw_download_dir: &Path,
    staged_game_dir: &Path,
    bundled_frameworks_dir: Option<&Path>,
    plan: &InstallPlan,
) -> Result<StageGameForIosResult, String> {
    if !raw_download_dir.is_dir() {
        return Err(format!(
            "raw download directory does not exist: {}",
            raw_download_dir.display()
        ));
    }
    if plan.execution_mode == ExecutionMode::Blocked || plan.tier == "L5" {
        return Err(plan
            .block_reason
            .clone()
            .unwrap_or_else(|| "game blocked by L5 anti-cheat check".to_string()));
    }
    let raw_canon = fs::canonicalize(raw_download_dir).unwrap_or_else(|_| raw_download_dir.to_path_buf());
    let staged_canon = fs::canonicalize(staged_game_dir).unwrap_or_else(|_| staged_game_dir.to_path_buf());
    if raw_canon == staged_canon {
        return Err("staged_game_dir must differ from raw_download_dir".to_string());
    }

    let _ = fs::remove_dir_all(staged_game_dir);
    fs::create_dir_all(staged_game_dir).map_err(|e| e.to_string())?;

    match (&plan.execution_mode, plan.tier.as_str()) {
        (ExecutionMode::ArmNative, _) | (_, "L0") => {
            stage_l0_arm_native(raw_download_dir, staged_game_dir, bundled_frameworks_dir, plan)
        }
        (ExecutionMode::ArmRepack, "L1") => {
            stage_l1_repack(raw_download_dir, staged_game_dir, bundled_frameworks_dir, plan)
        }
        (ExecutionMode::ArmRepack, _) => {
            stage_l2_repack(raw_download_dir, staged_game_dir, bundled_frameworks_dir, plan)
        }
        (ExecutionMode::X86Madeira, _) => stage_madeira_x86(raw_download_dir, staged_game_dir, plan),
        (ExecutionMode::Blocked, _) => Err("blocked game cannot be staged".to_string()),
    }
}

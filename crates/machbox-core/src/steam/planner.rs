//! PICS pre-flight install planner & first-chunk ARM64/x86 anti-spoofing router.

use std::sync::atomic::{AtomicBool, Ordering};

use serde::{Deserialize, Serialize};

use crate::inspector::{
    ExecutionMode, BADGE_BLUE_REPACK, BADGE_GRAY_BLOCKED, BADGE_GREEN_NATIVE,
    BADGE_GREEN_REPACK, BADGE_RED_MADEIRA, BADGE_YELLOW_JIT,
};
use crate::macho;

use super::cm::{CdnServer, CdnTransport, SteamBackend};
use super::crypto::decrypt_decompress_and_verify_chunk;
use super::manifest::{DepotManifest, ManifestFile, PicsDepotInfo};
use super::SteamError;

/// Optional auxiliary file that should be extracted from a secondary depot (e.g. Mac ARM64 `libfmod.dylib`).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuxiliaryFilePlan {
    pub depot_id: u32,
    pub manifest_id: u64,
    pub filename: String,
    pub reason: String,
}

/// Companion depot (e.g. required language pack like `SC.CPK` / `EN.CPK`) installed alongside the primary depot.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CompanionDepotPlan {
    pub depot_id: u32,
    pub manifest_id: u64,
    pub language: Option<String>,
    pub estimated_download_bytes: u64,
    pub estimated_disk_bytes: u64,
}

/// Complete install routing plan produced before downloading full game payloads.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InstallPlan {
    pub app_id: u32,
    pub app_name: String,
    pub tier: String,
    pub badge: String,
    pub execution_mode: ExecutionMode,
    pub requires_p12_resign: bool,
    pub requires_jit: bool,
    pub selected_depot_id: Option<u32>,
    pub selected_manifest_id: Option<u64>,
    pub selected_os: String,
    pub estimated_download_bytes: u64,
    pub estimated_disk_bytes: u64,
    pub engine: String,
    pub fmod_dependency: bool,
    pub auxiliary_extractions: Vec<AuxiliaryFilePlan>,
    #[serde(default)]
    pub companion_depots: Vec<CompanionDepotPlan>,
    pub first_chunk_probed: bool,
    pub mac_arm64_verified: Option<bool>,
    pub block_reason: Option<String>,
    #[serde(default)]
    pub launch_executable: Option<String>,
    #[serde(default)]
    pub launch_workingdir: Option<String>,
    #[serde(default)]
    pub launch_arguments: Option<String>,
    pub notes: Vec<String>,
}

fn select_best_launch(
    app_info: &super::manifest::PicsAppInfo,
    target_os: &str,
) -> (Option<String>, Option<String>, Option<String>) {
    let want_mac = target_os.eq_ignore_ascii_case("macos") || target_os.eq_ignore_ascii_case("osx");
    let matches_os = |oslist: &[String], exact_only: bool| -> bool {
        if oslist.is_empty() {
            return !exact_only;
        }
        if want_mac {
            oslist.iter().any(|o| o == "macos" || o == "osx")
        } else {
            oslist.iter().any(|o| o == "windows" || o == "win")
        }
    };
    let is_primary_type = |lt: &str| -> bool {
        lt.is_empty() || lt == "default" || lt == "none"
    };
    let pick = app_info
        .launches
        .iter()
        .find(|l| !l.executable.is_empty() && matches_os(&l.oslist, true) && is_primary_type(&l.launch_type))
        .or_else(|| {
            app_info
                .launches
                .iter()
                .find(|l| !l.executable.is_empty() && matches_os(&l.oslist, false) && is_primary_type(&l.launch_type))
        })
        .or_else(|| {
            app_info
                .launches
                .iter()
                .find(|l| !l.executable.is_empty() && matches_os(&l.oslist, false))
        });
    match pick {
        Some(l) => (
            Some(l.executable.clone()),
            (!l.workingdir.is_empty()).then(|| l.workingdir.clone()),
            (!l.arguments.is_empty()).then(|| l.arguments.clone()),
        ),
        None => (None, None, None),
    }
}

fn is_access_denied_err(err: &SteamError) -> bool {
    let low = err.to_string().to_ascii_lowercase();
    low.contains("eresult=15") || low.contains("accessdenied")
}

const ANTI_CHEAT_PATTERNS: &[(&str, &str)] = &[
    ("easyanticheat", "EasyAntiCheat"),
    ("eac_launcher", "EasyAntiCheat"),
    ("battleye", "BattlEye"),
    ("beservice", "BattlEye"),
    ("vgk.sys", "Riot Vanguard"),
    ("vanguard", "Riot Vanguard"),
    ("ricochet", "RICOCHET"),
    ("gameguard", "nProtect GameGuard"),
    ("nprotect", "nProtect GameGuard"),
    ("xigncode", "XIGNCODE3"),
    ("mhyprot", "mhyprot"),
    ("ace-base", "AntiCheatExpert"),
    ("anticheatexpert", "AntiCheatExpert"),
];

fn detect_anti_cheat_in_manifest(manifest: &DepotManifest) -> Option<(String, String)> {
    for f in &manifest.files {
        let low = f.filename.to_ascii_lowercase();
        for (pat, label) in ANTI_CHEAT_PATTERNS {
            if low.contains(pat) {
                return Some(((*label).to_string(), f.filename.clone()));
            }
        }
    }
    None
}

fn find_mac_main_executable<'a>(
    manifest: &'a DepotManifest,
    launch_hints: &[String],
) -> Option<&'a ManifestFile> {
    // 1. Try PICS launch executable hints first (supports both exact exe paths and `.app` bundle hints)
    for hint in launch_hints {
        let low_hint = hint.trim_end_matches('/').to_ascii_lowercase();
        if let Some(f) = manifest.files.iter().find(|f| {
            !f.is_directory
                && !f.chunks.is_empty()
                && (f.filename.eq_ignore_ascii_case(hint)
                    || f.filename.to_ascii_lowercase().ends_with(&low_hint))
        }) {
            return Some(f);
        }
        if low_hint.ends_with(".app") {
            let macos_prefix = format!("{low_hint}/contents/macos/");
            if let Some(f) = manifest
                .files
                .iter()
                .filter(|f| {
                    let low = f.filename.to_ascii_lowercase();
                    !f.is_directory
                        && !f.chunks.is_empty()
                        && low.contains(&macos_prefix)
                        && !low.ends_with(".dylib")
                        && !low.ends_with(".so")
                        && !low.ends_with(".bundle")
                        && !low.ends_with(".plist")
                })
                .max_by_key(|f| f.size)
            {
                return Some(f);
            }
        }
    }

    // 2. Fallback to largest executable file inside *.app/Contents/MacOS/ that isn't a dylib/so
    manifest
        .files
        .iter()
        .filter(|f| {
            let low = f.filename.to_ascii_lowercase();
            !f.is_directory
                && !f.chunks.is_empty()
                && low.contains(".app/contents/macos/")
                && !low.ends_with(".dylib")
                && !low.ends_with(".so")
                && !low.ends_with(".bundle")
                && !low.ends_with(".plist")
        })
        .max_by_key(|f| f.size)
}

async fn fetch_and_decrypt_first_chunk(
    manifest: &DepotManifest,
    file: &ManifestFile,
    depot_key: &[u8; 32],
    servers: &[CdnServer],
    cdn: &dyn CdnTransport,
    cancel: &AtomicBool,
) -> Result<Vec<u8>, SteamError> {
    let first_chunk = file
        .chunks
        .iter()
        .find(|c| c.offset == 0)
        .or_else(|| file.chunks.first())
        .ok_or_else(|| {
            SteamError::Protocol(format!("file '{}' has 0 chunks", file.filename))
        })?;

    if servers.is_empty() {
        return Err(SteamError::Network("no CDN servers available for probe".to_string()));
    }

    let mut last_err = SteamError::Network("first-chunk probe failed".to_string());
    for srv in servers.iter().take(3) {
        if cancel.load(Ordering::SeqCst) {
            return Err(SteamError::Cancelled);
        }
        match cdn
            .fetch_chunk(srv, manifest.depot_id, &first_chunk.sha_hex, cancel)
            .await
        {
            Ok(enc) => {
                match decrypt_decompress_and_verify_chunk(
                    &enc,
                    depot_key,
                    first_chunk.cb_original,
                    first_chunk.crc_adler32,
                ) {
                    Ok(plain) => return Ok(plain),
                    Err(e) => last_err = e,
                }
            }
            Err(SteamError::Cancelled) => return Err(SteamError::Cancelled),
            Err(e) => last_err = e,
        }
    }
    Err(last_err)
}

enum RepackHit {
    L1 { engine: &'static str },
    L2 { engine: &'static str, fmod_dlls: Vec<String> },
    GameMakerNeedChunkProbe,
}

fn match_repack_markers(manifest: &DepotManifest) -> Option<RepackHit> {
    let mut has_pck = false;
    let mut has_love = false;
    let mut has_rpgmaker = false;
    let mut has_renpy = false;
    let mut fna_or_monogame = false;
    let mut has_data_win = false;
    let mut fmod_dlls = Vec::new();

    for f in &manifest.files {
        if f.is_directory {
            continue;
        }
        let low = f.filename.to_ascii_lowercase();
        let base = low.rsplit('/').next().unwrap_or(&low);

        if base.ends_with(".pck") {
            has_pck = true;
        } else if base.ends_with(".love") {
            has_love = true;
        } else if low == "www/package.json"
            || low.ends_with("/www/package.json")
            || base == "rmmz_core.js"
            || base == "rpg_core.js"
        {
            has_rpgmaker = true;
        } else if base.ends_with(".rpa") || base.ends_with(".rpyb") {
            has_renpy = true;
        }

        if base == "fna.dll" || base == "monogame.framework.dll" {
            fna_or_monogame = true;
        }
        if base == "data.win" || base == "game.ios" || base == "game.unx" {
            has_data_win = true;
        }
        if base.starts_with("fmod") && base.ends_with(".dll") {
            fmod_dlls.push(f.filename.clone());
        }
    }

    if has_pck {
        return Some(RepackHit::L1 { engine: "godot" });
    }
    if has_love {
        return Some(RepackHit::L1 { engine: "love2d" });
    }
    if has_rpgmaker {
        return Some(RepackHit::L1 { engine: "rpgmaker" });
    }
    if has_renpy {
        return Some(RepackHit::L1 { engine: "renpy" });
    }
    if fna_or_monogame {
        return Some(RepackHit::L2 {
            engine: "fna",
            fmod_dlls,
        });
    }
    if has_data_win {
        return Some(RepackHit::GameMakerNeedChunkProbe);
    }
    None
}

fn check_gamemaker_vm_bytes(bytes: &[u8]) -> bool {
    if bytes.len() < 16 || &bytes[0..4] != b"FORM" {
        return false;
    }
    // Check for GEN8 + VM bytecode chunk markers (CODE/SCPT/BCOD)
    let has_gen8 = bytes.windows(4).any(|w| w == b"GEN8");
    let has_vm_code = bytes
        .windows(4)
        .any(|w| w == b"CODE" || w == b"SCPT" || w == b"BCOD");
    let has_yyc = bytes.windows(4).any(|w| w == b"YYC\0");
    has_gen8 && has_vm_code && !has_yyc
}

fn manifest_disk_sizes(m: &DepotManifest) -> (u64, u64) {
    let orig = if m.total_original_bytes > 0 {
        m.total_original_bytes
    } else {
        m.files.iter().map(|f| f.size).sum()
    };
    let comp = if m.total_compressed_bytes > 0 {
        m.total_compressed_bytes
    } else {
        m.files
            .iter()
            .flat_map(|f| f.chunks.iter())
            .map(|c| c.cb_compressed as u64)
            .sum()
    };
    (comp, orig)
}

fn is_mac_depot(d: &PicsDepotInfo) -> bool {
    d.oslist.iter().any(|os| os == "macos" || os == "osx")
}

fn is_win_depot(d: &PicsDepotInfo) -> bool {
    d.oslist.is_empty() || d.oslist.iter().any(|os| os == "windows" || os == "win")
}

/// Evaluates candidate Steam depots and builds a deterministic `InstallPlan` using only manifest headers
/// and single-chunk (`offset == 0`) architecture probes.
pub async fn plan_install(
    app_id: u32,
    backend: &dyn SteamBackend,
    cdn: &dyn CdnTransport,
    cancel: &AtomicBool,
) -> Result<InstallPlan, SteamError> {
    if cancel.load(Ordering::SeqCst) {
        return Err(SteamError::Cancelled);
    }

    let app_info = backend.fetch_pics_appinfo(app_id).await?;
    let cdn_servers = backend.fetch_cdn_servers().await.unwrap_or_default();

    struct LoadedDepot {
        info: PicsDepotInfo,
        os_tag: &'static str,
        key: [u8; 32],
        manifest: DepotManifest,
    }

    fn collect_companion_depots(
        depots: &[LoadedDepot],
        primary_id: u32,
    ) -> (Vec<CompanionDepotPlan>, u64, u64) {
        let mut out = Vec::new();
        let mut extra_dl = 0u64;
        let mut extra_disk = 0u64;
        let mut best_lang: Option<&LoadedDepot> = None;

        for d in depots {
            if d.info.depot_id == primary_id {
                continue;
            }
            let lang = d.info.language.as_deref().unwrap_or("").trim();
            if lang.is_empty() {
                let (dl, disk) = manifest_disk_sizes(&d.manifest);
                extra_dl = extra_dl.saturating_add(dl);
                extra_disk = extra_disk.saturating_add(disk);
                out.push(CompanionDepotPlan {
                    depot_id: d.info.depot_id,
                    manifest_id: d.manifest.manifest_id,
                    language: None,
                    estimated_download_bytes: dl,
                    estimated_disk_bytes: disk,
                });
            } else if lang.eq_ignore_ascii_case("schinese") {
                best_lang = Some(d);
            } else if lang.eq_ignore_ascii_case("english") && best_lang.is_none() {
                best_lang = Some(d);
            }
        }
        if let Some(ld) = best_lang {
            let (dl, disk) = manifest_disk_sizes(&ld.manifest);
            extra_dl = extra_dl.saturating_add(dl);
            extra_disk = extra_disk.saturating_add(disk);
            out.push(CompanionDepotPlan {
                depot_id: ld.info.depot_id,
                manifest_id: ld.manifest.manifest_id,
                language: ld.info.language.clone(),
                estimated_download_bytes: dl,
                estimated_disk_bytes: disk,
            });
        }
        (out, extra_dl, extra_disk)
    }

    let mut mac_depots: Vec<LoadedDepot> = Vec::new();
    let mut win_depots: Vec<LoadedDepot> = Vec::new();
    let mut notes = Vec::new();
    let mut depot_errors = Vec::new();
    let mut tried_free_license = false;

    for d in &app_info.depots {
        if cancel.load(Ordering::SeqCst) {
            return Err(SteamError::Cancelled);
        }
        let Some(gid) = d.public_manifest_id else {
            continue;
        };
        if d.dlc_app_id.is_some() {
            continue;
        }
        if d.shared_install || d.depot_from_app == Some(228980) {
            continue;
        }
        if let Some(lang) = d.language.as_deref() {
            if !lang.is_empty()
                && !lang.eq_ignore_ascii_case("schinese")
                && !lang.eq_ignore_ascii_case("english")
            {
                continue;
            }
        }
        let target_app = d.depot_from_app.unwrap_or(app_id);
        let is_mac = is_mac_depot(d);
        let is_win = !is_mac && is_win_depot(d);
        if !is_mac && !is_win {
            continue;
        }
        let os_tag = if is_mac { "macos" } else { "windows" };

        let key = match backend.fetch_depot_key(target_app, d.depot_id).await {
            Ok(k) => k,
            Err(e) if is_access_denied_err(&e) && !tried_free_license => {
                tried_free_license = true;
                if backend.request_free_license(target_app).await.unwrap_or(false) {
                    notes.push(format!("Auto-claimed free license for AppID {target_app}"));
                    match backend.fetch_depot_key(target_app, d.depot_id).await {
                        Ok(k2) => k2,
                        Err(e2) => {
                            depot_errors.push(format!("{os_tag} depot {} key: {e2}", d.depot_id));
                            continue;
                        }
                    }
                } else {
                    depot_errors.push(format!("{os_tag} depot {} key: {e}", d.depot_id));
                    continue;
                }
            }
            Err(e) => {
                depot_errors.push(format!("{os_tag} depot {} key: {e}", d.depot_id));
                continue;
            }
        };
        let manifest = match backend
            .fetch_depot_manifest(target_app, d.depot_id, gid, Some(&key))
            .await
        {
            Ok(m) => m,
            Err(e) if is_access_denied_err(&e) && !tried_free_license => {
                tried_free_license = true;
                if backend.request_free_license(target_app).await.unwrap_or(false) {
                    notes.push(format!("Auto-claimed free license for AppID {target_app}"));
                    match backend
                        .fetch_depot_manifest(target_app, d.depot_id, gid, Some(&key))
                        .await
                    {
                        Ok(m2) => m2,
                        Err(e2) => {
                            depot_errors.push(format!("{os_tag} depot {} manifest: {e2}", d.depot_id));
                            continue;
                        }
                    }
                } else {
                    depot_errors.push(format!("{os_tag} depot {} manifest: {e}", d.depot_id));
                    continue;
                }
            }
            Err(e) => {
                depot_errors.push(format!("{os_tag} depot {} manifest: {e}", d.depot_id));
                continue;
            }
        };

        let loaded = LoadedDepot {
            info: d.clone(),
            os_tag,
            key,
            manifest,
        };
        if is_mac {
            mac_depots.push(loaded);
        } else {
            win_depots.push(loaded);
        }
    }

    if mac_depots.is_empty() && win_depots.is_empty() {
        let detail = if depot_errors.is_empty() {
            format!("no eligible Mac or Windows depots found in PICS for AppID {app_id}")
        } else {
            format!(
                "failed loading depots for AppID {app_id}: {}",
                depot_errors.join("; ")
            )
        };
        return Err(SteamError::Protocol(detail));
    }
    notes.extend(depot_errors);

    // Prefer largest primary content depot first within each OS bucket.
    mac_depots.sort_by(|a, b| {
        b.info
            .public_size_bytes
            .max(b.manifest.total_original_bytes)
            .cmp(&a.info.public_size_bytes.max(a.manifest.total_original_bytes))
    });
    win_depots.sort_by(|a, b| {
        b.info
            .public_size_bytes
            .max(b.manifest.total_original_bytes)
            .cmp(&a.info.public_size_bytes.max(a.manifest.total_original_bytes))
    });

    // 1. L5 Kernel Anti-Cheat pre-block across all candidate manifests
    for d in mac_depots.iter().chain(win_depots.iter()) {
        if let Some((ac_name, file_path)) = detect_anti_cheat_in_manifest(&d.manifest) {
            let (dl, disk) = manifest_disk_sizes(&d.manifest);
            return Ok(InstallPlan {
                app_id,
                app_name: app_info.name,
                tier: "L5".to_string(),
                badge: BADGE_GRAY_BLOCKED.to_string(),
                execution_mode: ExecutionMode::Blocked,
                requires_p12_resign: false,
                requires_jit: false,
                selected_depot_id: Some(d.info.depot_id),
                selected_manifest_id: Some(d.manifest.manifest_id),
                selected_os: "none".to_string(),
                estimated_download_bytes: dl,
                estimated_disk_bytes: disk,
                engine: "anti_cheat_blocked".to_string(),
                fmod_dependency: false,
                auxiliary_extractions: Vec::new(),
                companion_depots: Vec::new(),
                first_chunk_probed: false,
                mac_arm64_verified: None,
                block_reason: Some(format!(
                    "Detected kernel anti-cheat '{ac_name}' ({file_path}); installation blocked prior to download."
                )),
                launch_executable: None,
                launch_workingdir: None,
                launch_arguments: None,
                notes: vec![format!("Blocked at manifest inspection: {ac_name}")],
            });
        }
    }

    let (mac_launch_exe, mac_launch_wd, mac_launch_args) = select_best_launch(&app_info, "macos");
    let (win_launch_exe, win_launch_wd, win_launch_args) = select_best_launch(&app_info, "windows");

    let mut first_chunk_probed = false;
    let mut mac_arm64_verified: Option<bool> = None;

    // 2. Mac Depot first-chunk CPU_TYPE_ARM64 probe (anti-spoofing)
    let mac_hints: Vec<String> = app_info
        .launches
        .iter()
        .filter(|l| l.oslist.is_empty() || l.oslist.iter().any(|o| o == "macos" || o == "osx"))
        .map(|l| l.executable.clone())
        .collect();

    for md in &mac_depots {
        if let Some(main_exe) = find_mac_main_executable(&md.manifest, &mac_hints) {
            first_chunk_probed = true;
            let key_app = md.info.depot_from_app.unwrap_or(app_id);
            super::cm::prefetch_cdn_auth_tokens(key_app, md.manifest.depot_id, &cdn_servers, backend, cdn).await;
            let bytes = match fetch_and_decrypt_first_chunk(
                &md.manifest,
                main_exe,
                &md.key,
                &cdn_servers,
                cdn,
                cancel,
            )
            .await
            {
                Ok(b) => b,
                Err(SteamError::Cancelled) => return Err(SteamError::Cancelled),
                Err(e) => {
                    notes.push(format!("Mac depot {} first-chunk probe failed: {e}", md.info.depot_id));
                    continue;
                }
            };
            let arches = macho::inspect_macho_arches_from_bytes(&bytes);
            let has_arm64 = arches.iter().any(|a| a.starts_with("arm64"));
            if has_arm64 {
                let (dl, disk) = manifest_disk_sizes(&md.manifest);
                let (companions, extra_dl, extra_disk) =
                    collect_companion_depots(&mac_depots, md.info.depot_id);
                if !companions.is_empty() {
                    notes.push(format!(
                        "Included {} companion depot(s): {:?}",
                        companions.len(),
                        companions.iter().map(|c| (c.depot_id, c.language.as_deref().unwrap_or("shared"))).collect::<Vec<_>>()
                    ));
                }
                notes.push(format!(
                    "First-chunk probe verified ARM64 slice ({}) in {}",
                    arches.join("+"),
                    main_exe.filename
                ));
                return Ok(InstallPlan {
                    app_id,
                    app_name: app_info.name,
                    tier: "L0".to_string(),
                    badge: BADGE_GREEN_NATIVE.to_string(),
                    execution_mode: ExecutionMode::ArmNative,
                    requires_p12_resign: true,
                    requires_jit: false,
                    selected_depot_id: Some(md.info.depot_id),
                    selected_manifest_id: Some(md.manifest.manifest_id),
                    selected_os: md.os_tag.to_string(),
                    estimated_download_bytes: dl.saturating_add(extra_dl),
                    estimated_disk_bytes: disk.saturating_add(extra_disk),
                    engine: "macos_arm64_native".to_string(),
                    fmod_dependency: md.manifest.files.iter().any(|f| {
                        let b = f.filename.rsplit('/').next().unwrap_or("");
                        b.to_ascii_lowercase().starts_with("libfmod")
                    }),
                    auxiliary_extractions: Vec::new(),
                    companion_depots: companions,
                    first_chunk_probed: true,
                    mac_arm64_verified: Some(true),
                    block_reason: None,
                    launch_executable: mac_launch_exe.clone(),
                    launch_workingdir: mac_launch_wd.clone(),
                    launch_arguments: mac_launch_args.clone(),
                    notes,
                });
            } else {
                mac_arm64_verified = Some(false);
                notes.push(format!(
                    "Mac depot {} failed ARM64 probe (detected {:?}); rejecting L0 native",
                    md.info.depot_id, arches
                ));
            }
        }
    }

    // Collect auxiliary ARM64 libfmod*.dylib from Mac depots in case we pick FNA/MonoGame L2
    let mut mac_fmod_aux: Vec<AuxiliaryFilePlan> = Vec::new();
    for md in &mac_depots {
        for f in &md.manifest.files {
            let base = f.filename.rsplit('/').next().unwrap_or(&f.filename).to_ascii_lowercase();
            if base.starts_with("libfmod") && base.ends_with(".dylib") {
                mac_fmod_aux.push(AuxiliaryFilePlan {
                    depot_id: md.info.depot_id,
                    manifest_id: md.manifest.manifest_id,
                    filename: f.filename.clone(),
                    reason: "Native ARM64 FMOD runtime companion for FNA/MonoGame repack".to_string(),
                });
            }
        }
    }

    // 3. L1 / L2 zero-JIT repack scan (prefer Windows depot if present, else Mac depot)
    let mut yyc_detected = false;
    for d in win_depots.iter().chain(mac_depots.iter()) {
        let Some(hit) = match_repack_markers(&d.manifest) else {
            continue;
        };
        let (dl, disk) = manifest_disk_sizes(&d.manifest);
        match hit {
            RepackHit::L1 { engine } => {
                let bucket = if d.os_tag == "macos" { &mac_depots } else { &win_depots };
                let (companions, extra_dl, extra_disk) =
                    collect_companion_depots(bucket, d.info.depot_id);
                notes.push(format!(
                    "Matched L1 zero-JIT cross-platform data repack ({engine}) in depot {}",
                    d.info.depot_id
                ));
                return Ok(InstallPlan {
                    app_id,
                    app_name: app_info.name,
                    tier: "L1".to_string(),
                    badge: BADGE_GREEN_REPACK.to_string(),
                    execution_mode: ExecutionMode::ArmRepack,
                    requires_p12_resign: false,
                    requires_jit: false,
                    selected_depot_id: Some(d.info.depot_id),
                    selected_manifest_id: Some(d.manifest.manifest_id),
                    selected_os: d.os_tag.to_string(),
                    estimated_download_bytes: dl.saturating_add(extra_dl),
                    estimated_disk_bytes: disk.saturating_add(extra_disk),
                    engine: engine.to_string(),
                    fmod_dependency: false,
                    auxiliary_extractions: Vec::new(),
                    companion_depots: companions,
                    first_chunk_probed,
                    mac_arm64_verified,
                    block_reason: None,
                    launch_executable: if d.os_tag == "macos" { mac_launch_exe.clone() } else { win_launch_exe.clone() },
                    launch_workingdir: if d.os_tag == "macos" { mac_launch_wd.clone() } else { win_launch_wd.clone() },
                    launch_arguments: if d.os_tag == "macos" { mac_launch_args.clone() } else { win_launch_args.clone() },
                    notes,
                });
            }
            RepackHit::L2 { engine, fmod_dlls } => {
                let fmod_dep = !fmod_dlls.is_empty();
                let aux = if fmod_dep { mac_fmod_aux.clone() } else { Vec::new() };
                let bucket = if d.os_tag == "macos" { &mac_depots } else { &win_depots };
                let (companions, extra_dl, extra_disk) =
                    collect_companion_depots(bucket, d.info.depot_id);
                notes.push(format!(
                    "Matched L2 zero-JIT managed repack ({engine}, fmod_dependency={fmod_dep}) in depot {}",
                    d.info.depot_id
                ));
                return Ok(InstallPlan {
                    app_id,
                    app_name: app_info.name,
                    tier: "L2".to_string(),
                    badge: BADGE_BLUE_REPACK.to_string(),
                    execution_mode: ExecutionMode::ArmRepack,
                    requires_p12_resign: false,
                    requires_jit: false,
                    selected_depot_id: Some(d.info.depot_id),
                    selected_manifest_id: Some(d.manifest.manifest_id),
                    selected_os: d.os_tag.to_string(),
                    estimated_download_bytes: dl.saturating_add(extra_dl),
                    estimated_disk_bytes: disk.saturating_add(extra_disk),
                    engine: engine.to_string(),
                    fmod_dependency: fmod_dep,
                    auxiliary_extractions: aux,
                    companion_depots: companions,
                    first_chunk_probed,
                    mac_arm64_verified,
                    block_reason: None,
                    launch_executable: if d.os_tag == "macos" { mac_launch_exe.clone() } else { win_launch_exe.clone() },
                    launch_workingdir: if d.os_tag == "macos" { mac_launch_wd.clone() } else { win_launch_wd.clone() },
                    launch_arguments: if d.os_tag == "macos" { mac_launch_args.clone() } else { win_launch_args.clone() },
                    notes,
                });
            }
            RepackHit::GameMakerNeedChunkProbe => {
                if let Some(data_win) = d.manifest.files.iter().find(|f| {
                    let b = f.filename.rsplit('/').next().unwrap_or(&f.filename);
                    b.eq_ignore_ascii_case("data.win")
                        || b.eq_ignore_ascii_case("game.ios")
                        || b.eq_ignore_ascii_case("game.unx")
                }) {
                    first_chunk_probed = true;
                    let key_app = d.info.depot_from_app.unwrap_or(app_id);
                    super::cm::prefetch_cdn_auth_tokens(key_app, d.manifest.depot_id, &cdn_servers, backend, cdn).await;
                    let chunk_bytes = fetch_and_decrypt_first_chunk(
                        &d.manifest,
                        data_win,
                        &d.key,
                        &cdn_servers,
                        cdn,
                        cancel,
                    )
                    .await?;
                    if check_gamemaker_vm_bytes(&chunk_bytes) {
                        notes.push(format!(
                            "Verified GameMaker VM bytecode (FORM+GEN8) via first-chunk probe in depot {}",
                            d.info.depot_id
                        ));
                        return Ok(InstallPlan {
                            app_id,
                            app_name: app_info.name,
                            tier: "L2".to_string(),
                            badge: BADGE_BLUE_REPACK.to_string(),
                            execution_mode: ExecutionMode::ArmRepack,
                            requires_p12_resign: false,
                            requires_jit: false,
                            selected_depot_id: Some(d.info.depot_id),
                            selected_manifest_id: Some(d.manifest.manifest_id),
                            selected_os: d.os_tag.to_string(),
                            estimated_download_bytes: dl,
                            estimated_disk_bytes: disk,
                            engine: "gamemaker_vm".to_string(),
                            fmod_dependency: false,
                            auxiliary_extractions: Vec::new(),
                            companion_depots: Vec::new(),
                            first_chunk_probed: true,
                            mac_arm64_verified,
                            block_reason: None,
                            launch_executable: if d.os_tag == "macos" { mac_launch_exe.clone() } else { win_launch_exe.clone() },
                            launch_workingdir: if d.os_tag == "macos" { mac_launch_wd.clone() } else { win_launch_wd.clone() },
                            launch_arguments: if d.os_tag == "macos" { mac_launch_args.clone() } else { win_launch_args.clone() },
                            notes,
                        });
                    } else {
                        yyc_detected = true;
                        notes.push(format!(
                            "GameMaker depot {} appears YYC-compiled (non-VM); falling through to JIT/Madeira",
                            d.info.depot_id
                        ));
                    }
                }
            }
        }
    }

    // 4. L4 Windows x86/x86_64 Madeira fallback
    if let Some(wd) = win_depots.first() {
        let (dl, disk) = manifest_disk_sizes(&wd.manifest);
        let (companions, extra_dl, extra_disk) =
            collect_companion_depots(&win_depots, wd.info.depot_id);
        notes.push(format!(
            "Selected Windows depot {} for L4 x86 Madeira (FEX+Wine+DXMT)",
            wd.info.depot_id
        ));
        if !companions.is_empty() {
            notes.push(format!(
                "Included {} companion depot(s): {:?}",
                companions.len(),
                companions
                    .iter()
                    .map(|c| (c.depot_id, c.language.as_deref().unwrap_or("shared")))
                    .collect::<Vec<_>>()
            ));
        }
        return Ok(InstallPlan {
            app_id,
            app_name: app_info.name,
            tier: "L4".to_string(),
            badge: BADGE_RED_MADEIRA.to_string(),
            execution_mode: ExecutionMode::X86Madeira,
            requires_p12_resign: false,
            requires_jit: true,
            selected_depot_id: Some(wd.info.depot_id),
            selected_manifest_id: Some(wd.manifest.manifest_id),
            selected_os: "windows".to_string(),
            estimated_download_bytes: dl.saturating_add(extra_dl),
            estimated_disk_bytes: disk.saturating_add(extra_disk),
            engine: if yyc_detected {
                "gamemaker_yyc".to_string()
            } else {
                "windows_x86_64".to_string()
            },
            fmod_dependency: false,
            auxiliary_extractions: Vec::new(),
            companion_depots: companions,
            first_chunk_probed,
            mac_arm64_verified,
            block_reason: None,
            launch_executable: win_launch_exe,
            launch_workingdir: win_launch_wd,
            launch_arguments: win_launch_args,
            notes,
        });
    }

    // 5. L3 Intel-only Mac fallback
    if let Some(md) = mac_depots.first() {
        let (dl, disk) = manifest_disk_sizes(&md.manifest);
        let (companions, extra_dl, extra_disk) =
            collect_companion_depots(&mac_depots, md.info.depot_id);
        notes.push(format!(
            "No Windows depot found and Mac depot {} is x86_64-only; routing to L3 JIT",
            md.info.depot_id
        ));
        if !companions.is_empty() {
            notes.push(format!(
                "Included {} companion depot(s): {:?}",
                companions.len(),
                companions
                    .iter()
                    .map(|c| (c.depot_id, c.language.as_deref().unwrap_or("shared")))
                    .collect::<Vec<_>>()
            ));
        }
        return Ok(InstallPlan {
            app_id,
            app_name: app_info.name,
            tier: "L3".to_string(),
            badge: BADGE_YELLOW_JIT.to_string(),
            execution_mode: ExecutionMode::X86Madeira,
            requires_p12_resign: true,
            requires_jit: true,
            selected_depot_id: Some(md.info.depot_id),
            selected_manifest_id: Some(md.manifest.manifest_id),
            selected_os: "macos".to_string(),
            estimated_download_bytes: dl.saturating_add(extra_dl),
            estimated_disk_bytes: disk.saturating_add(extra_disk),
            engine: if yyc_detected {
                "gamemaker_yyc".to_string()
            } else {
                "macos_x86_64".to_string()
            },
            fmod_dependency: false,
            auxiliary_extractions: Vec::new(),
            companion_depots: companions,
            first_chunk_probed,
            mac_arm64_verified,
            block_reason: None,
            launch_executable: mac_launch_exe,
            launch_workingdir: mac_launch_wd,
            launch_arguments: mac_launch_args,
            notes,
        });
    }

    Err(SteamError::Protocol(format!(
        "no eligible Mac or Windows depots found in PICS for AppID {app_id}"
    )))
}

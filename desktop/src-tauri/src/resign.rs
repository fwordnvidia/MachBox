use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipWriter};

use crate::device;
use crate::paths::home_dir;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ResignConfig {
    pub enabled: bool,
    pub trigger_usb: bool,
    pub trigger_lan: bool,
    pub renew_threshold_hours: f64,
    pub backend: String,
    pub profile_path: String,
    pub p12_path: String,
    pub bundle_id: String,
    pub team_id: String,
    pub identity: String,
    pub udid: String,
    pub ipa_path: String,
    pub iphone_mode: bool,
    pub last_renew_at: u64,
    #[serde(default)]
    pub last_prompt_at: u64,
    pub last_status: String,
}

impl Default for ResignConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            trigger_usb: true,
            trigger_lan: true,
            renew_threshold_hours: 48.0,
            backend: "auto".to_string(),
            profile_path: String::new(),
            p12_path: String::new(),
            bundle_id: String::new(),
            team_id: String::new(),
            identity: String::new(),
            udid: String::new(),
            ipa_path: String::new(),
            iphone_mode: false,
            last_renew_at: 0,
            last_prompt_at: 0,
            last_status: "idle".to_string(),
        }
    }
}

pub fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn config_path() -> PathBuf {
    let dir = home_dir().join(".maccontainer");
    let _ = fs::create_dir_all(&dir);
    dir.join("resign_config.json")
}

pub fn load_resign_config() -> ResignConfig {
    let p = config_path();
    let Ok(raw) = fs::read_to_string(p) else {
        return ResignConfig::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

pub fn save_resign_config(cfg: &ResignConfig) -> Result<ResignConfig, String> {
    let p = config_path();
    let json = serde_json::to_string_pretty(cfg).map_err(|e| e.to_string())?;
    fs::write(p, json).map_err(|e| e.to_string())?;
    Ok(cfg.clone())
}

pub fn find_sideloadly() -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        for p in [
            PathBuf::from("/Applications/Sideloadly.app"),
            home_dir().join("Applications/Sideloadly.app"),
        ] {
            if p.exists() {
                return Some(p);
            }
        }
    }
    #[cfg(windows)]
    {
        for env_k in ["LOCALAPPDATA", "ProgramFiles", "ProgramFiles(x86)"] {
            if let Ok(base) = std::env::var(env_k) {
                for exe in ["Sideloadly.exe", "sideloadly.exe"] {
                    let cand = PathBuf::from(&base).join("Sideloadly").join(exe);
                    if cand.is_file() {
                        return Some(cand);
                    }
                }
            }
        }
    }
    None
}

pub fn auto_detect_local_ipa(iphone_mode: bool) -> String {
    let dl = crate::paths::machbox_updates_dir();
    if dl.is_dir() {
        if let Ok(rd) = fs::read_dir(&dl) {
            let mut cands: Vec<_> = rd
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    p.is_file()
                        && p.extension()
                            .and_then(|s| s.to_str())
                            .map(|s| s.eq_ignore_ascii_case("ipa"))
                            .unwrap_or(false)
                })
                .collect();
            cands.sort_by(|a, b| b.file_name().cmp(&a.file_name()));
            for p in &cands {
                let low = p.to_string_lossy().to_lowercase();
                if iphone_mode == low.contains("iphone") {
                    return p.to_string_lossy().into_owned();
                }
            }
            if let Some(first) = cands.first() {
                return first.to_string_lossy().into_owned();
            }
        }
    }
    String::new()
}

pub fn inspect_mobileprovision(path: &str, now_ts: Option<u64>) -> Value {
    let p = Path::new(path);
    if path.trim().is_empty() || !p.is_file() {
        return serde_json::json!({ "ok": false, "path": path, "error": "Profile file not found" });
    }
    let Ok(raw) = fs::read(p) else {
        return serde_json::json!({ "ok": false, "path": path, "error": "Failed to read profile" });
    };
    let start = raw
        .windows(5)
        .position(|w| w == b"<?xml")
        .or_else(|| raw.windows(6).position(|w| w == b"<plist"));
    let end = raw.windows(8).position(|w| w == b"</plist>");
    let (Some(s), Some(e)) = (start, end) else {
        return serde_json::json!({ "ok": false, "path": path, "error": "Invalid .mobileprovision payload" });
    };
    if e < s {
        return serde_json::json!({ "ok": false, "path": path, "error": "Malformed .mobileprovision payload" });
    }
    let xml = &raw[s..e + 8];
    let Ok(val) = plist::Value::from_reader_xml(xml) else {
        return serde_json::json!({ "ok": false, "path": path, "error": "Plist parse error" });
    };
    let Some(d) = val.as_dictionary() else {
        return serde_json::json!({ "ok": false, "path": path, "error": "Root plist is not dict" });
    };

    let to_secs = |v: Option<&plist::Value>| -> u64 {
        v.and_then(|x| x.as_date())
            .and_then(|dt| SystemTime::from(dt).duration_since(UNIX_EPOCH).ok())
            .map(|dur| dur.as_secs())
            .unwrap_or(0)
    };
    let c_ts = to_secs(d.get("CreationDate"));
    let e_ts = to_secs(d.get("ExpirationDate"));
    let now = now_ts.unwrap_or_else(now_unix_secs);

    let total_days = if c_ts > 0 && e_ts > c_ts {
        (((e_ts - c_ts) as f64 / 86400.0) * 100.0).round() / 100.0
    } else {
        0.0
    };
    let hours_rem = if e_ts > 0 {
        let diff = (e_ts as f64) - (now as f64);
        ((diff / 3600.0) * 100.0).round() / 100.0
    } else {
        0.0
    };
    let expired = e_ts > 0 && now >= e_ts;
    let is_free = total_days > 0.0 && total_days <= 14.0;

    let ents = d.get("Entitlements").and_then(|v| v.as_dictionary());
    let team_id = d
        .get("TeamIdentifier")
        .and_then(|v| v.as_array())
        .and_then(|a| a.first())
        .and_then(|v| v.as_string())
        .or_else(|| {
            ents.and_then(|ed| ed.get("com.apple.developer.team-identifier"))
                .and_then(|v| v.as_string())
        })
        .unwrap_or("")
        .to_string();
    let has_iml = ents
        .and_then(|ed| ed.get("com.apple.developer.kernel.increased-memory-limit"))
        .and_then(|v| v.as_boolean())
        .unwrap_or(false);
    let has_eva = ents
        .and_then(|ed| ed.get("com.apple.developer.kernel.extended-virtual-addressing"))
        .and_then(|v| v.as_boolean())
        .unwrap_or(false);
    let app_id = ents
        .and_then(|ed| ed.get("application-identifier"))
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();

    let free_account_iml_ready = has_iml;
    let iml_warning = if !has_iml {
        Some("当前描述文件缺少 com.apple.developer.kernel.increased-memory-limit；免费 Personal Team 账号通常不含此高内存权限，重签将安全跳过以避免安装被拒（大型游戏请使用 3 GiB PoolPiece 模式或付费证书）。")
    } else {
        None
    };

    serde_json::json!({
        "ok": true,
        "path": path,
        "name": d.get("Name").and_then(|v| v.as_string()).unwrap_or(""),
        "uuid": d.get("UUID").and_then(|v| v.as_string()).unwrap_or(""),
        "team_id": team_id,
        "team_name": d.get("TeamName").and_then(|v| v.as_string()).unwrap_or(""),
        "app_id": app_id,
        "expiration_ts": e_ts,
        "total_days": total_days,
        "hours_remaining": hours_rem,
        "expired": expired,
        "is_free_account": is_free,
        "has_iml": has_iml,
        "has_eva": has_eva,
        "free_account_iml_ready": free_account_iml_ready,
        "iml_warning": iml_warning,
        "device_count": d.get("ProvisionedDevices").and_then(|v| v.as_array()).map(|a| a.len()).unwrap_or(0),
    })
}

pub fn evaluate_resign_due(
    cfg: &ResignConfig,
    profile_info: &Value,
    usb_connected: bool,
    lan_reachable: bool,
    now_ts: Option<u64>,
) -> Value {
    if !cfg.enabled {
        return serde_json::json!({ "due": false, "urgency": "disabled", "trigger": "", "hours_remaining": null });
    }
    let now = now_ts.unwrap_or_else(now_unix_secs);
    let mut hours_rem: Option<f64> = None;
    let mut expired = false;
    if profile_info.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
        hours_rem = profile_info.get("hours_remaining").and_then(|v| v.as_f64());
        expired = profile_info.get("expired").and_then(|v| v.as_bool()).unwrap_or(false);
    } else if cfg.last_renew_at > 0 {
        let elapsed_h = (now.saturating_sub(cfg.last_renew_at)) as f64 / 3600.0;
        let rem = (((168.0 - elapsed_h) * 100.0).round()) / 100.0;
        hours_rem = Some(rem);
        expired = rem <= 0.0;
    }

    let threshold = cfg.renew_threshold_hours.max(1.0);
    let due_time = expired || hours_rem.map(|h| h <= threshold).unwrap_or(false);
    let urgency = if expired {
        "expired"
    } else if due_time {
        "soon"
    } else {
        "ok"
    };
    if !due_time {
        return serde_json::json!({ "due": false, "urgency": urgency, "trigger": "", "hours_remaining": hours_rem });
    }
    let trigger = if usb_connected && cfg.trigger_usb {
        "usb"
    } else if lan_reachable && cfg.trigger_lan {
        "lan"
    } else {
        ""
    };
    let mut due = !trigger.is_empty();
    if due && cfg.last_prompt_at > 0 && now.saturating_sub(cfg.last_prompt_at) < 4 * 3600 {
        due = false;
    }
    let health = evaluate_cert_health(cfg, profile_info, Some(now));
    serde_json::json!({
        "due": due,
        "urgency": urgency,
        "trigger": trigger,
        "hours_remaining": hours_rem,
        "health": health
    })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum CertHealthStatus {
    Healthy,
    ExpiringSoon,
    Expired,
}

/// Computes device certificate health status (`Healthy`, `ExpiringSoon`, `Expired`).
pub fn evaluate_cert_health(cfg: &ResignConfig, profile_info: &Value, now_ts: Option<u64>) -> Value {
    let now = now_ts.unwrap_or_else(now_unix_secs);
    let mut hours_rem: Option<f64> = None;
    let mut expired = false;
    if profile_info.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
        hours_rem = profile_info.get("hours_remaining").and_then(|v| v.as_f64());
        expired = profile_info.get("expired").and_then(|v| v.as_bool()).unwrap_or(false);
    } else if cfg.last_renew_at > 0 {
        let elapsed_h = (now.saturating_sub(cfg.last_renew_at)) as f64 / 3600.0;
        let rem = (((168.0 - elapsed_h) * 100.0).round()) / 100.0;
        hours_rem = Some(rem);
        expired = rem <= 0.0;
    }

    let threshold = cfg.renew_threshold_hours.max(1.0);
    let status = if expired || hours_rem.map(|h| h <= 0.0).unwrap_or(false) {
        CertHealthStatus::Expired
    } else if hours_rem.map(|h| h <= threshold).unwrap_or(true) {
        CertHealthStatus::ExpiringSoon
    } else {
        CertHealthStatus::Healthy
    };
    let status_str = match status {
        CertHealthStatus::Healthy => "Healthy",
        CertHealthStatus::ExpiringSoon => "ExpiringSoon",
        CertHealthStatus::Expired => "Expired",
    };

    serde_json::json!({
        "status": status_str,
        "hours_remaining": hours_rem,
        "threshold_hours": threshold,
        "due_auto_renew": !matches!(status, CertHealthStatus::Healthy),
    })
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct IpaInventory {
    pub app_name: String,
    pub bundle_id: String,
    pub version: String,
    pub main_executable: String,
    pub url_schemes: Vec<String>,
    pub frameworks_dylibs: Vec<String>,
    pub frameworks_bundles: Vec<String>,
    pub license_files: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct IpaResignReport {
    pub ok: bool,
    pub output_ipa: String,
    pub app_name: String,
    pub signed_inner_dylibs: Vec<String>,
    pub signed_inner_frameworks: Vec<String>,
    pub preserved_licenses: Vec<String>,
    pub preserved_url_schemes: Vec<String>,
    pub main_entitlements_preserved: Vec<String>,
}

fn find_payload_app_dir(extract_root: &Path) -> Result<PathBuf, String> {
    let payload = extract_root.join("Payload");
    if !payload.is_dir() {
        return Err("IPA 中缺少 Payload/ 目录".to_string());
    }
    for ent in fs::read_dir(&payload).map_err(|e| e.to_string())?.flatten() {
        let p = ent.path();
        if p.is_dir()
            && p.extension()
                .and_then(|s| s.to_str())
                .map(|s| s.eq_ignore_ascii_case("app"))
                .unwrap_or(false)
        {
            return Ok(p);
        }
    }
    Err("Payload/ 中未找到 .app 目录".to_string())
}

fn extract_info_metadata(plist_path: &Path) -> (String, String, String, Vec<String>) {
    let Ok(val) = plist::Value::from_file(plist_path) else {
        return (String::new(), String::new(), String::new(), Vec::new());
    };
    let Some(dict) = val.as_dictionary() else {
        return (String::new(), String::new(), String::new(), Vec::new());
    };
    let exe = dict
        .get("CFBundleExecutable")
        .and_then(|v| v.as_string())
        .unwrap_or("MacContainer")
        .to_string();
    let bid = dict
        .get("CFBundleIdentifier")
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();
    let ver = dict
        .get("CFBundleShortVersionString")
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();
    let mut schemes = Vec::new();
    if let Some(arr) = dict.get("CFBundleURLTypes").and_then(|v| v.as_array()) {
        for item in arr {
            if let Some(sc_arr) = item
                .as_dictionary()
                .and_then(|d| d.get("CFBundleURLSchemes"))
                .and_then(|v| v.as_array())
            {
                for s in sc_arr {
                    if let Some(st) = s.as_string() {
                        schemes.push(st.to_string());
                    }
                }
            }
        }
    }
    (exe, bid, ver, schemes)
}

/// Inspects an unsigned or signed `.ipa` archive to dynamically discover every `.dylib`,
/// `.framework`, `LICENSES/` entry, and `Info.plist` URL scheme requiring preservation.
pub fn inspect_ipa_resign_targets(ipa_path: &Path) -> Result<IpaInventory, String> {
    if !ipa_path.is_file() {
        return Err(format!("IPA 文件不存在: {}", ipa_path.display()));
    }
    let tmp_dir = std::env::temp_dir().join(format!("mb_ipa_inspect_{}", uuid::Uuid::new_v4()));
    let _ = fs::remove_dir_all(&tmp_dir);
    fs::create_dir_all(&tmp_dir).map_err(|e| e.to_string())?;
    let res = (|| -> Result<IpaInventory, String> {
        machbox_core::archive::extract_zip_utf8_nfc(ipa_path, &tmp_dir, None)
            .map_err(|e| e.to_string())?;
        let app_dir = find_payload_app_dir(&tmp_dir)?;
        let app_name = app_dir
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("MacContainer.app")
            .to_string();
        let (main_executable, bundle_id, version, url_schemes) =
            extract_info_metadata(&app_dir.join("Info.plist"));

        let mut frameworks_dylibs = Vec::new();
        let mut frameworks_bundles = Vec::new();
        for sub_root_name in ["Frameworks", "PlugIns"] {
            let sub_dir = app_dir.join(sub_root_name);
            if !sub_dir.is_dir() {
                continue;
            }
            for ent in WalkDir::new(&sub_dir).into_iter().flatten() {
                let p = ent.path();
                if p == sub_dir {
                    continue;
                }
                let rel = p
                    .strip_prefix(&app_dir)
                    .map(|r| r.to_string_lossy().replace('\\', "/"))
                    .unwrap_or_default();
                let fw_rel = p
                    .strip_prefix(&sub_dir)
                    .map(|r| r.to_string_lossy().replace('\\', "/"))
                    .unwrap_or_default();
                if rel.is_empty() {
                    continue;
                }
                if p.is_file() && rel.ends_with(".dylib") {
                    frameworks_dylibs.push(if sub_root_name == "Frameworks" { fw_rel } else { rel });
                } else if p.is_dir() && (rel.ends_with(".framework") || rel.ends_with(".appex")) {
                    frameworks_bundles.push(if sub_root_name == "Frameworks" { fw_rel } else { rel });
                }
            }
        }
        frameworks_dylibs.sort();
        frameworks_bundles.sort();

        let mut license_files = Vec::new();
        let lic_dir = app_dir.join("LICENSES");
        if lic_dir.is_dir() {
            for ent in WalkDir::new(&lic_dir).into_iter().flatten() {
                if ent.file_type().is_file() {
                    if let Ok(rel) = ent.path().strip_prefix(&lic_dir) {
                        license_files.push(rel.to_string_lossy().replace('\\', "/"));
                    }
                }
            }
        }
        license_files.sort();

        Ok(IpaInventory {
            app_name,
            bundle_id,
            version,
            main_executable,
            url_schemes,
            frameworks_dylibs,
            frameworks_bundles,
            license_files,
        })
    })();
    let _ = fs::remove_dir_all(&tmp_dir);
    res
}

fn build_preserved_entitlements(
    profile_path: Option<&Path>,
    out_ent_path: &Path,
) -> Vec<String> {
    let mut keys = Vec::new();
    let mut dict = plist::Dictionary::new();
    if let Some(pp) = profile_path {
        let info = inspect_mobileprovision(&pp.to_string_lossy(), None);
        if let Some(app_id) = info.get("app_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            dict.insert(
                "application-identifier".to_string(),
                plist::Value::String(app_id.to_string()),
            );
            keys.push("application-identifier".to_string());
        }
        if let Some(team_id) = info.get("team_id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            dict.insert(
                "com.apple.developer.team-identifier".to_string(),
                plist::Value::String(team_id.to_string()),
            );
            keys.push("com.apple.developer.team-identifier".to_string());
        }
        // Only emit increased-memory-limit when the provisioning profile authorizes it;
        // NEVER emit extended-virtual-addressing (free Personal Team accounts reject it).
        if info.get("has_iml").and_then(|v| v.as_bool()).unwrap_or(false) {
            dict.insert(
                "com.apple.developer.kernel.increased-memory-limit".to_string(),
                plist::Value::Boolean(true),
            );
            keys.push("com.apple.developer.kernel.increased-memory-limit".to_string());
        }
        dict.insert("get-task-allow".to_string(), plist::Value::Boolean(true));
        keys.push("get-task-allow".to_string());
    } else {
        // Ad-hoc / unsigned fallback preserves increased-memory-limit and omits extended-virtual-addressing.
        dict.insert(
            "com.apple.developer.kernel.increased-memory-limit".to_string(),
            plist::Value::Boolean(true),
        );
        dict.insert("get-task-allow".to_string(), plist::Value::Boolean(true));
        keys.push("com.apple.developer.kernel.increased-memory-limit".to_string());
        keys.push("get-task-allow".to_string());
    }
    dict.remove("com.apple.developer.kernel.extended-virtual-addressing");
    let _ = plist::Value::Dictionary(dict).to_file_xml(out_ent_path);
    keys
}

/// Deeply re-signs an `.ipa` package by signing every dynamically discovered
/// `Frameworks/*.dylib` and `*.framework` BEFORE signing the main `.app` bundle.
///
/// Inner libraries are strictly invoked with `entitlements = None` so restricted
/// app entitlements never leak onto dynamically loaded libraries.
pub fn repack_resigned_ipa<F>(
    input_ipa: &Path,
    output_ipa: &Path,
    profile_path: Option<&Path>,
    mut signer: F,
) -> Result<IpaResignReport, String>
where
    F: FnMut(&Path, bool, Option<&Path>) -> Result<(), String>,
{
    if !input_ipa.is_file() {
        return Err(format!("输入 IPA 不存在: {}", input_ipa.display()));
    }
    let tmp_dir = std::env::temp_dir().join(format!("mb_ipa_resign_{}", uuid::Uuid::new_v4()));
    let _ = fs::remove_dir_all(&tmp_dir);
    fs::create_dir_all(&tmp_dir).map_err(|e| e.to_string())?;

    let res = (|| -> Result<IpaResignReport, String> {
        machbox_core::archive::extract_zip_utf8_nfc(input_ipa, &tmp_dir, None)
            .map_err(|e| e.to_string())?;
        let app_dir = find_payload_app_dir(&tmp_dir)?;
        let app_name = app_dir
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("MacContainer.app")
            .to_string();

        if let Some(pp) = profile_path {
            if pp.is_file() {
                fs::copy(pp, app_dir.join("embedded.mobileprovision")).map_err(|e| e.to_string())?;
            }
        }

        let ent_path = tmp_dir.join("main_entitlements.plist");
        let main_entitlements_preserved = build_preserved_entitlements(profile_path, &ent_path);

        // 1. Dynamically discover & sign all nested Frameworks/*.dylib, *.framework, and PlugIns/*.appex
        //    strictly inside-out (deepest nested dylibs/frameworks -> appex plugins -> outer .app)
        //    with entitlements = None for all inner targets.
        let mut dylibs = Vec::new();
        let mut fw_bundles = Vec::new();
        let mut appex_bundles = Vec::new();
        for sub_name in ["Frameworks", "PlugIns"] {
            let sub_dir = app_dir.join(sub_name);
            if !sub_dir.is_dir() {
                continue;
            }
            for ent in WalkDir::new(&sub_dir).into_iter().flatten() {
                let p = ent.path();
                if p == sub_dir {
                    continue;
                }
                let ext = p
                    .extension()
                    .and_then(|s| s.to_str())
                    .map(|s| s.to_ascii_lowercase())
                    .unwrap_or_default();
                if p.is_file() && ext == "dylib" {
                    dylibs.push(p.to_path_buf());
                } else if p.is_dir() && ext == "framework" {
                    fw_bundles.push(p.to_path_buf());
                } else if p.is_dir() && ext == "appex" {
                    appex_bundles.push(p.to_path_buf());
                }
            }
        }
        dylibs.sort_by(|a, b| b.components().count().cmp(&a.components().count()).then_with(|| a.cmp(b)));
        fw_bundles.sort_by(|a, b| b.components().count().cmp(&a.components().count()).then_with(|| a.cmp(b)));
        appex_bundles.sort_by(|a, b| b.components().count().cmp(&a.components().count()).then_with(|| a.cmp(b)));

        let mut signed_inner_dylibs = Vec::new();
        for dl in &dylibs {
            signer(dl, false, None)?;
            if let Ok(rel) = dl.strip_prefix(&app_dir) {
                signed_inner_dylibs.push(rel.to_string_lossy().replace('\\', "/"));
            }
        }

        let mut signed_inner_frameworks = Vec::new();
        for fb in fw_bundles.iter().chain(appex_bundles.iter()) {
            signer(fb, false, None)?;
            if let Ok(rel) = fb.strip_prefix(&app_dir) {
                signed_inner_frameworks.push(rel.to_string_lossy().replace('\\', "/"));
            }
        }

        // 2. Sign outer main .app with preserved main entitlements
        signer(&app_dir, true, Some(&ent_path))?;

        let mut preserved_licenses = Vec::new();
        let lic_dir = app_dir.join("LICENSES");
        if lic_dir.is_dir() {
            for ent in WalkDir::new(&lic_dir).into_iter().flatten() {
                if ent.file_type().is_file() {
                    if let Ok(rel) = ent.path().strip_prefix(&lic_dir) {
                        preserved_licenses.push(rel.to_string_lossy().replace('\\', "/"));
                    }
                }
            }
        }
        preserved_licenses.sort();
        let (_, _, _, preserved_url_schemes) = extract_info_metadata(&app_dir.join("Info.plist"));

        // 3. Repack Payload/<App>.app atomically to output_ipa
        if let Some(par) = output_ipa.parent() {
            fs::create_dir_all(par).map_err(|e| e.to_string())?;
        }
        let tmp_ipa = output_ipa.with_extension(format!("ipa.tmp_{}", uuid::Uuid::new_v4().simple()));
        {
            let out_f = fs::File::create(&tmp_ipa).map_err(|e| e.to_string())?;
            let mut zw = ZipWriter::new(out_f);
            let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
            let payload_dir = tmp_dir.join("Payload");
            let mut entries = Vec::new();
            for ent in WalkDir::new(&payload_dir).into_iter().flatten() {
                if ent.file_type().is_file() {
                    if let Ok(rel) = ent.path().strip_prefix(&tmp_dir) {
                        entries.push((rel.to_string_lossy().replace('\\', "/"), ent.path().to_path_buf()));
                    }
                }
            }
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            for (rel, path) in entries {
                #[allow(unused_mut)]
                let mut file_opts = opts;
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    if let Ok(meta) = fs::metadata(&path) {
                        file_opts = file_opts.unix_permissions(meta.permissions().mode());
                    }
                }
                let data = fs::read(&path).map_err(|e| e.to_string())?;
                zw.start_file(rel, file_opts).map_err(|e| e.to_string())?;
                zw.write_all(&data).map_err(|e| e.to_string())?;
            }
            zw.finish().map_err(|e| e.to_string())?;
        }
        fs::rename(&tmp_ipa, output_ipa).map_err(|e| e.to_string())?;

        Ok(IpaResignReport {
            ok: true,
            output_ipa: output_ipa.to_string_lossy().into_owned(),
            app_name,
            signed_inner_dylibs,
            signed_inner_frameworks,
            preserved_licenses,
            preserved_url_schemes,
            main_entitlements_preserved,
        })
    })();
    let _ = fs::remove_dir_all(&tmp_dir);
    res
}

/// Runs real `codesign` across all inner `Frameworks/*` dylibs and outer `.app` bundle on macOS.
pub fn resign_ipa_with_codesign(
    input_ipa: &Path,
    output_ipa: &Path,
    identity: &str,
    profile_path: Option<&Path>,
) -> Result<IpaResignReport, String> {
    if identity.trim().is_empty() {
        return Err("签名证书标识 identity 不能为空".to_string());
    }
    let ident = identity.trim().to_string();
    repack_resigned_ipa(input_ipa, output_ipa, profile_path, |target, is_main, ent_opt| {
        let mut cmd = Command::new("codesign");
        cmd.arg("-f").arg("-s").arg(&ident);
        if is_main {
            if let Some(ep) = ent_opt {
                cmd.arg("--entitlements").arg(ep);
            }
        }
        cmd.arg(target);
        let out = cmd.output().map_err(|e| format!("codesign 执行失败: {e}"))?;
        if !out.status.success() {
            return Err(format!(
                "codesign 签名失败 {}: {}",
                target.display(),
                String::from_utf8_lossy(&out.stderr)
            ));
        }
        Ok(())
    })
}

pub fn launch_sideloadly(ipa_path: &str) -> Value {
    let Some(sl) = find_sideloadly() else {
        return serde_json::json!({
            "ok": false,
            "error": "未检测到 Sideloadly，点击打开官网下载安装。",
            "install_url": "https://sideloadly.io/"
        });
    };
    #[cfg(target_os = "macos")]
    let res = if !ipa_path.trim().is_empty() && Path::new(ipa_path.trim()).is_file() {
        Command::new("open").args(["-a"]).arg(&sl).arg(ipa_path.trim()).spawn()
    } else {
        Command::new("open").args(["-a"]).arg(&sl).spawn()
    };
    #[cfg(windows)]
    let res = if !ipa_path.trim().is_empty() && Path::new(ipa_path.trim()).is_file() {
        Command::new(&sl).arg(ipa_path.trim()).spawn()
    } else {
        Command::new(&sl).spawn()
    };
    #[cfg(all(not(target_os = "macos"), not(windows)))]
    let res = Command::new(&sl).spawn();

    match res {
        Ok(_) => serde_json::json!({ "ok": true, "launched": sl.to_string_lossy() }),
        Err(e) => serde_json::json!({ "ok": false, "error": format!("启动 Sideloadly 失败: {e}") }),
    }
}

pub fn run_resign_tick(ipad_addr: &str, force: bool) -> Value {
    let mut cfg = load_resign_config();
    if cfg.ipa_path.is_empty() {
        cfg.ipa_path = auto_detect_local_ipa(cfg.iphone_mode);
    }
    let usb_devs = device::discover_usb_devices();
    let lan_ok = !ipad_addr.trim().is_empty() && device::probe_device_status(ipad_addr, 1200).is_ok();
    let prof = inspect_mobileprovision(&cfg.profile_path, None);
    let eval = evaluate_resign_due(&cfg, &prof, !usb_devs.is_empty(), lan_ok, None);
    let due = eval.get("due").and_then(|v| v.as_bool()).unwrap_or(false);

    if !force && !due {
        return serde_json::json!({
            "ok": true,
            "acted": false,
            "reason": "签名仍在有效窗口内，或设备暂未触发 USB/LAN 条件。",
            "eval": eval
        });
    }

    if !cfg.p12_path.trim().is_empty() && Path::new(cfg.p12_path.trim()).is_file() && lan_ok {
        match device::push_p12(ipad_addr, Path::new(cfg.p12_path.trim()), "") {
            Ok(r) if r.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) => {
                cfg.last_renew_at = now_unix_secs();
                cfg.last_status = "ok".to_string();
                let _ = save_resign_config(&cfg);
                return serde_json::json!({ "ok": true, "acted": true, "backend": "lan_p12", "message": "已通过局域网同步最新 .p12 证书到设备 ✓" });
            }
            Err(e) => {
                cfg.last_status = e.clone();
                let _ = save_resign_config(&cfg);
                return serde_json::json!({ "ok": false, "acted": true, "backend": "lan_p12", "error": e });
            }
            _ => {}
        }
    }

    let sl = launch_sideloadly(&cfg.ipa_path);
    if sl.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
        cfg.last_prompt_at = now_unix_secs();
        cfg.last_status = "sideloadly_launched".to_string();
        let _ = save_resign_config(&cfg);
        return serde_json::json!({
            "ok": true,
            "acted": true,
            "backend": "sideloadly",
            "message": "已拉起 Sideloadly，点击 Start 即可完成 7 天免费签名续期"
        });
    }
    sl
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cms_wrapped_mobileprovision() {
        let tmp = std::env::temp_dir().join(format!("mb_prov_{}.mobileprovision", uuid::Uuid::new_v4()));
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Name</key><string>TestProfile</string>
  <key>UUID</key><string>1111-2222</string>
  <key>TeamIdentifier</key><array><string>TEAM9999</string></array>
  <key>Entitlements</key>
  <dict>
    <key>application-identifier</key><string>TEAM9999.com.test.app</string>
    <key>com.apple.developer.kernel.increased-memory-limit</key><true/>
  </dict>
</dict>
</plist>"#;
        let mut blob = b"\x30\x82\x01\x00FAKECMS".to_vec();
        blob.extend_from_slice(xml.as_bytes());
        blob.extend_from_slice(b"\x00\x00SIG");
        fs::write(&tmp, blob).unwrap();
        let info = inspect_mobileprovision(&tmp.to_string_lossy(), None);
        assert_eq!(info["ok"], true);
        assert_eq!(info["team_id"], "TEAM9999");
        assert_eq!(info["has_iml"], true);
        let _ = fs::remove_file(&tmp);
    }

    #[test]
    fn cert_health_reports_healthy_expiring_soon_and_expired() {
        let now = 1_700_000_000u64;
        let cfg = ResignConfig::default();
        let healthy_info = serde_json::json!({ "ok": true, "hours_remaining": 120.0, "expired": false });
        let soon_info = serde_json::json!({ "ok": true, "hours_remaining": 24.0, "expired": false });
        let exp_info = serde_json::json!({ "ok": true, "hours_remaining": -1.0, "expired": true });
        assert_eq!(evaluate_cert_health(&cfg, &healthy_info, Some(now))["status"], "Healthy");
        assert_eq!(evaluate_cert_health(&cfg, &soon_info, Some(now))["status"], "ExpiringSoon");
        assert_eq!(evaluate_cert_health(&cfg, &exp_info, Some(now))["status"], "Expired");
    }

    #[test]
    fn repack_resigned_ipa_signs_all_21_plus_dylibs_without_entitlements_and_preserves_licenses() {
        use std::cell::RefCell;

        let tmp = std::env::temp_dir().join(format!("mb_ipa_resign_{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&tmp).unwrap();
        let src_ipa = tmp.join("in.ipa");
        let dst_ipa = tmp.join("out.ipa");
        let prov = tmp.join("test.mobileprovision");

        // Create mobileprovision with increased-memory-limit + get-task-allow
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Entitlements</key><dict>
    <key>application-identifier</key><string>TEAM9999.com.macosgametoios.maccontainer</string>
    <key>com.apple.developer.kernel.increased-memory-limit</key><true/>
    <key>get-task-allow</key><true/>
  </dict>
</dict></plist>"#;
        let mut cms = b"\x30\x82\x01\x00CMS".to_vec();
        cms.extend_from_slice(xml.as_bytes());
        fs::write(&prov, cms).unwrap();

        {
            let f = fs::File::create(&src_ipa).unwrap();
            let mut zw = ZipWriter::new(f);
            let opts = SimpleFileOptions::default();
            zw.start_file("Payload/MacContainer.app/MacContainer", opts).unwrap();
            zw.write_all(b"MAIN_BIN").unwrap();
            zw.start_file("Payload/MacContainer.app/Info.plist", opts).unwrap();
            zw.write_all(
                br#"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>
                <key>CFBundleShortVersionString</key><string>0.4.0</string>
                <key>CFBundleURLTypes</key><array><dict><key>CFBundleURLSchemes</key><array><string>machbox</string></array></dict></array>
                </dict></plist>"#,
            )
            .unwrap();
            zw.start_file("Payload/MacContainer.app/LICENSES/LICENSE-MACHBOX-EXCEPTIONS.md", opts)
                .unwrap();
            zw.write_all(b"MachBox GPLv3 Exception").unwrap();
            for idx in 0..22 {
                zw.start_file(format!("Payload/MacContainer.app/Frameworks/libShim_{idx}.dylib"), opts)
                    .unwrap();
                zw.write_all(b"DYLIB").unwrap();
            }
            zw.start_file("Payload/MacContainer.app/PlugIns/MachBoxJITHelper.appex/MachBoxJITHelper", opts)
                .unwrap();
            zw.write_all(b"APPEX").unwrap();
            zw.start_file("Payload/MacContainer.app/PlugIns/MachBoxJITHelper.appex/Frameworks/libHelperNested.dylib", opts)
                .unwrap();
            zw.write_all(b"NESTED_DYLIB").unwrap();
            zw.finish().unwrap();
        }

        let log: RefCell<Vec<(String, bool, bool)>> = RefCell::new(Vec::new());
        let rep = repack_resigned_ipa(&src_ipa, &dst_ipa, Some(&prov), |target, is_main, ent| {
            let name = target.file_name().unwrap().to_string_lossy().into_owned();
            log.borrow_mut().push((name, is_main, ent.is_some()));
            Ok(())
        })
        .unwrap();

        assert!(rep.signed_inner_dylibs.len() >= 23);
        assert!(rep
            .signed_inner_dylibs
            .contains(&"PlugIns/MachBoxJITHelper.appex/Frameworks/libHelperNested.dylib".to_string()));
        assert!(rep
            .signed_inner_frameworks
            .contains(&"PlugIns/MachBoxJITHelper.appex".to_string()));
        assert!(rep.main_entitlements_preserved.iter().any(|k| k == "com.apple.developer.kernel.increased-memory-limit"));
        assert!(rep.preserved_licenses.contains(&"LICENSE-MACHBOX-EXCEPTIONS.md".to_string()));
        assert!(rep.preserved_url_schemes.contains(&"machbox".to_string()));

        let calls = log.borrow();
        // Nested dylib inside appex MUST be signed BEFORE the appex itself
        let nested_pos = calls.iter().position(|(n, _, _)| n == "libHelperNested.dylib").unwrap();
        let appex_pos = calls.iter().position(|(n, _, _)| n == "MachBoxJITHelper.appex").unwrap();
        assert!(nested_pos < appex_pos);
        // Inner dylibs/plugins must NEVER receive main-app entitlements, and main app is signed LAST with entitlements
        assert!(calls.iter().filter(|(_, is_main, _)| !*is_main).all(|(_, _, has_ent)| !*has_ent));
        let last = calls.last().unwrap();
        assert_eq!(last.1, true);
        assert_eq!(last.2, true);

        // Verify output IPA kept LICENSES/ and nested targets
        let inv = inspect_ipa_resign_targets(&dst_ipa).unwrap();
        assert!(inv.frameworks_dylibs.len() >= 23);
        assert!(inv.frameworks_bundles.contains(&"PlugIns/MachBoxJITHelper.appex".to_string()));
        assert!(inv.license_files.contains(&"LICENSE-MACHBOX-EXCEPTIONS.md".to_string()));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn desktop_package_versions_match_release_version() {
        let ver = fs::read_to_string("../../VERSION").unwrap();
        let ver = ver.trim();
        let pkg: Value = serde_json::from_str(&fs::read_to_string("../package.json").unwrap()).unwrap();
        let tauri_cfg: Value = serde_json::from_str(&fs::read_to_string("tauri.conf.json").unwrap()).unwrap();
        assert_eq!(ver, env!("CARGO_PKG_VERSION"));
        assert_eq!(pkg["version"], ver);
        assert_eq!(tauri_cfg["version"], ver);
    }

    #[test]
    fn inspect_real_ci_ipa_if_present_verifies_21_plus_dylibs_and_licenses() {
        let ipa = Path::new("../../build/ci/MachBox-iPad.ipa");
        if !ipa.is_file() {
            return;
        }
        let inv = inspect_ipa_resign_targets(ipa).unwrap();
        assert!(inv.frameworks_dylibs.len() >= 21, "expected >=21 dylibs, got {}", inv.frameworks_dylibs.len());
        assert!(inv.license_files.contains(&"LICENSE-MACHBOX-EXCEPTIONS.md".to_string()));
        assert!(inv.url_schemes.contains(&"machbox".to_string()));
    }

    #[test]
    fn free_personal_team_with_and_without_iml_handles_entitlements_safely() {
        let tmp = std::env::temp_dir().join(format!("mb_free_team_iml_{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&tmp).unwrap();

        // Case 1: 7-day Personal Team profile WITH increased-memory-limit (and without extended-virtual-addressing)
        let prov_with_iml = tmp.join("free_with_iml.mobileprovision");
        let xml_with = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CreationDate</key><date>2026-01-01T00:00:00Z</date>
  <key>ExpirationDate</key><date>2026-01-08T00:00:00Z</date>
  <key>TeamIdentifier</key><array><string>FREE123456</string></array>
  <key>Entitlements</key><dict>
    <key>application-identifier</key><string>FREE123456.com.user.machbox</string>
    <key>com.apple.developer.team-identifier</key><string>FREE123456</string>
    <key>com.apple.developer.kernel.increased-memory-limit</key><true/>
    <key>get-task-allow</key><true/>
  </dict>
</dict></plist>"#;
        let mut cms1 = b"\x30\x82\x01\x00CMS".to_vec();
        cms1.extend_from_slice(xml_with.as_bytes());
        fs::write(&prov_with_iml, cms1).unwrap();

        let info1 = inspect_mobileprovision(&prov_with_iml.to_string_lossy(), Some(1767312000));
        assert_eq!(info1["is_free_account"], true);
        assert_eq!(info1["has_iml"], true);
        assert_eq!(info1["free_account_iml_ready"], true);
        assert!(info1["iml_warning"].is_null());

        let ent1 = tmp.join("ent1.plist");
        let keys1 = build_preserved_entitlements(Some(&prov_with_iml), &ent1);
        assert!(keys1.contains(&"com.apple.developer.kernel.increased-memory-limit".to_string()));
        assert!(keys1.contains(&"com.apple.developer.team-identifier".to_string()));
        let parsed1 = plist::Value::from_file(&ent1).unwrap();
        let d1 = parsed1.as_dictionary().unwrap();
        assert_eq!(d1.get("com.apple.developer.kernel.increased-memory-limit").and_then(|v| v.as_boolean()), Some(true));
        assert!(d1.get("com.apple.developer.kernel.extended-virtual-addressing").is_none());

        // Case 2: 7-day Personal Team profile WITHOUT increased-memory-limit -> must NOT emit invalid IML key or EVA
        let prov_no_iml = tmp.join("free_no_iml.mobileprovision");
        let xml_no = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CreationDate</key><date>2026-01-01T00:00:00Z</date>
  <key>ExpirationDate</key><date>2026-01-08T00:00:00Z</date>
  <key>TeamIdentifier</key><array><string>FREE999999</string></array>
  <key>Entitlements</key><dict>
    <key>application-identifier</key><string>FREE999999.com.user.machbox</string>
    <key>get-task-allow</key><true/>
  </dict>
</dict></plist>"#;
        let mut cms2 = b"\x30\x82\x01\x00CMS".to_vec();
        cms2.extend_from_slice(xml_no.as_bytes());
        fs::write(&prov_no_iml, cms2).unwrap();

        let info2 = inspect_mobileprovision(&prov_no_iml.to_string_lossy(), Some(1767312000));
        assert_eq!(info2["is_free_account"], true);
        assert_eq!(info2["has_iml"], false);
        assert_eq!(info2["free_account_iml_ready"], false);
        assert!(info2["iml_warning"].as_str().map(|s| !s.is_empty()).unwrap_or(false));

        let ent2 = tmp.join("ent2.plist");
        let keys2 = build_preserved_entitlements(Some(&prov_no_iml), &ent2);
        assert!(!keys2.contains(&"com.apple.developer.kernel.increased-memory-limit".to_string()));
        let parsed2 = plist::Value::from_file(&ent2).unwrap();
        let d2 = parsed2.as_dictionary().unwrap();
        assert!(d2.get("com.apple.developer.kernel.increased-memory-limit").is_none());
        assert!(d2.get("com.apple.developer.kernel.extended-virtual-addressing").is_none());

        let _ = fs::remove_dir_all(&tmp);
    }
}

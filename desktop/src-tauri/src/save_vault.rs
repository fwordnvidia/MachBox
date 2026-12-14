//! Desktop Save Vault coordinator (config, Steam userdata scan, LAN/iCloud/WebDAV sync),
//! delegating 6-layer safety checks and snapshot storage to `machbox_core::save_vault`.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Duration;

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use machbox_core::save_vault as core_sv;
pub use machbox_core::save_vault::{
    create_wine_prefix_snapshot_in_vault, plan_bidirectional_sync, scan_dir_stats,
    scan_endpoint_state, write_dir_to_zip_bytes, SnapshotMeta, StagedSave, SyncEndpointState,
};

use crate::device;
use crate::engine_inspector as ei;
use crate::paths::home_dir;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct WebDavConfig {
    pub url: String,
    pub username: String,
    pub password: String,
    pub remote_path: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CustomSaveGame {
    pub id: String,
    pub name: String,
    pub pc_save_dir: String,
    pub ios_rel_path: String,
    pub store: String,
    pub steam_appid: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SaveVaultConfig {
    pub safety_mode: String,
    pub channel: String,
    pub icloud_dir: String,
    pub webdav: WebDavConfig,
    pub max_snapshots: usize,
    pub custom_games: HashMap<String, CustomSaveGame>,
}

impl Default for SaveVaultConfig {
    fn default() -> Self {
        let icloud_base = home_dir().join("Library/Mobile Documents/com~apple~CloudDocs");
        let (channel, icloud_dir) = if cfg!(target_os = "macos") && icloud_base.is_dir() {
            (
                "icloud".to_string(),
                icloud_base
                    .join("MachBox_Saves")
                    .to_string_lossy()
                    .into_owned(),
            )
        } else {
            ("lan".to_string(), String::new())
        };
        Self {
            safety_mode: "safe_confirm".to_string(),
            channel,
            icloud_dir,
            webdav: WebDavConfig {
                url: String::new(),
                username: String::new(),
                password: String::new(),
                remote_path: "/MachBox_Saves".to_string(),
            },
            max_snapshots: 20,
            custom_games: HashMap::new(),
        }
    }
}

fn vault_root() -> PathBuf {
    let dir = home_dir().join(".machbox").join("save_vault");
    let _ = fs::create_dir_all(&dir);
    dir
}

fn config_path() -> PathBuf {
    vault_root().join("save_vault_config.json")
}

pub fn load_config() -> SaveVaultConfig {
    let p = config_path();
    let Ok(raw) = fs::read_to_string(p) else {
        return SaveVaultConfig::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

pub fn save_config(patch: &Value) -> Result<SaveVaultConfig, String> {
    let mut cfg = load_config();
    if let Some(m) = patch.get("safety_mode").and_then(|v| v.as_str()) {
        if matches!(m, "safe_confirm" | "pc_readonly" | "auto_apply") {
            cfg.safety_mode = m.to_string();
        }
    }
    if let Some(c) = patch.get("channel").and_then(|v| v.as_str()) {
        if matches!(c, "lan" | "icloud" | "webdav") {
            cfg.channel = c.to_string();
        }
    }
    if let Some(ic) = patch.get("icloud_dir").and_then(|v| v.as_str()) {
        cfg.icloud_dir = ic.trim().to_string();
    }
    if let Some(wd) = patch.get("webdav").and_then(|v| v.as_object()) {
        if let Some(u) = wd.get("url").and_then(|v| v.as_str()) {
            cfg.webdav.url = u.trim().to_string();
        }
        if let Some(u) = wd.get("username").and_then(|v| v.as_str()) {
            cfg.webdav.username = u.trim().to_string();
        }
        if let Some(p) = wd.get("password").and_then(|v| v.as_str()) {
            cfg.webdav.password = p.to_string();
        }
        if let Some(rp) = wd.get("remote_path").and_then(|v| v.as_str()) {
            let mut r = rp.trim().to_string();
            if r.is_empty() {
                r = "/MachBox_Saves".to_string();
            }
            if !r.starts_with('/') {
                r = format!("/{r}");
            }
            cfg.webdav.remote_path = r;
        }
    }
    let json = serde_json::to_string_pretty(&cfg).map_err(|e| e.to_string())?;
    fs::write(config_path(), json).map_err(|e| e.to_string())?;
    Ok(cfg)
}

pub fn discover_save_games() -> Vec<Value> {
    let cfg = load_config();
    let vr = vault_root();
    let mut entries: Vec<Value> = Vec::new();
    let mut seen_ids = std::collections::HashSet::new();

    let mut custom_list: Vec<_> = cfg.custom_games.values().cloned().collect();
    custom_list.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    for cg in custom_list {
        let pc_dir = Path::new(&cg.pc_save_dir);
        let (fc, tb, hash) = scan_dir_stats(pc_dir);
        let meta = core_sv::load_game_meta_in_vault(&vr, &cg.id);
        seen_ids.insert(cg.id.clone());
        entries.push(serde_json::json!({
            "id": cg.id,
            "name": cg.name,
            "store": cg.store,
            "steam_appid": cg.steam_appid,
            "pc_save_dir": cg.pc_save_dir,
            "ios_rel_path": cg.ios_rel_path,
            "pc_exists": pc_dir.is_dir(),
            "pc_file_count": fc,
            "pc_total_bytes": tb,
            "pc_size_human": ei::format_bytes(tb),
            "pc_hash": hash,
            "snapshot_count": meta.snapshots.len(),
            "snapshots": meta.snapshots,
            "staged": meta.staged,
        }));
    }

    let mut steam_name_by_appid = HashMap::new();
    for g in ei::discover_all_games("steam", "", &ei::CompatIndex::default()) {
        if !g.app_id.is_empty() {
            steam_name_by_appid.insert(g.app_id, g.name);
        }
    }
    for sr in ei::default_steam_candidates() {
        let ud = sr.join("userdata");
        let Ok(uids) = fs::read_dir(&ud) else {
            continue;
        };
        for uid_ent in uids.flatten() {
            if !uid_ent.path().is_dir() {
                continue;
            }
            let Ok(apps) = fs::read_dir(uid_ent.path()) else {
                continue;
            };
            for app_ent in apps.flatten() {
                let app_dir = app_ent.path();
                if !app_dir.is_dir() {
                    continue;
                }
                let appid = app_ent.file_name().to_string_lossy().into_owned();
                if !appid.chars().all(|c| c.is_ascii_digit()) {
                    continue;
                }
                let remote_dir = app_dir.join("remote");
                if !remote_dir.is_dir() {
                    continue;
                }
                let gid = format!("steam_{appid}");
                if !seen_ids.insert(gid.clone()) {
                    continue;
                }
                let (fc, tb, hash) = scan_dir_stats(&remote_dir);
                if fc == 0 {
                    continue;
                }
                let meta = core_sv::load_game_meta_in_vault(&vr, &gid);
                let gname = steam_name_by_appid
                    .get(&appid)
                    .cloned()
                    .unwrap_or_else(|| format!("Steam App {appid}"));
                entries.push(serde_json::json!({
                    "id": gid,
                    "name": gname,
                    "store": "steam",
                    "steam_appid": appid,
                    "pc_save_dir": remote_dir.to_string_lossy(),
                    "ios_rel_path": "",
                    "pc_exists": true,
                    "pc_file_count": fc,
                    "pc_total_bytes": tb,
                    "pc_size_human": ei::format_bytes(tb),
                    "pc_hash": hash,
                    "snapshot_count": meta.snapshots.len(),
                    "snapshots": meta.snapshots,
                    "staged": meta.staged,
                }));
            }
        }
    }

    entries
}

pub fn register_custom_game(
    name: &str,
    pc_save_dir: &str,
    ios_rel_path: &str,
) -> Result<Value, String> {
    let nm = name.trim();
    let pc = pc_save_dir.trim();
    if nm.is_empty() || pc.is_empty() {
        return Err("请填写游戏名称与电脑存档文件夹路径".to_string());
    }
    let slug: String = nm
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() {
                c.to_ascii_lowercase()
            } else {
                '_'
            }
        })
        .collect();
    let gid = format!("custom_{}", slug.trim_matches('_'));
    let mut cfg = load_config();
    let entry = CustomSaveGame {
        id: gid.clone(),
        name: nm.to_string(),
        pc_save_dir: pc.to_string(),
        ios_rel_path: ios_rel_path.trim().to_string(),
        store: "custom".to_string(),
        steam_appid: String::new(),
    };
    cfg.custom_games.insert(gid.clone(), entry.clone());
    let json = serde_json::to_string_pretty(&cfg).map_err(|e| e.to_string())?;
    fs::write(config_path(), json).map_err(|e| e.to_string())?;
    Ok(serde_json::json!({ "ok": true, "game": entry }))
}

pub fn find_game_pc_dir(game_id: &str) -> Option<(String, String, String)> {
    let cfg = load_config();
    if let Some(cg) = cfg.custom_games.get(game_id) {
        return Some((cg.pc_save_dir.clone(), cg.ios_rel_path.clone(), cg.name.clone()));
    }
    if let Some(appid) = game_id.strip_prefix("steam_") {
        if !appid.is_empty() && appid.chars().all(|c| c.is_ascii_digit()) {
            for sr in ei::default_steam_candidates() {
                let ud = sr.join("userdata");
                let Ok(uids) = fs::read_dir(&ud) else {
                    continue;
                };
                for uid_ent in uids.flatten() {
                    let remote_dir = uid_ent.path().join(appid).join("remote");
                    if remote_dir.is_dir() {
                        return Some((
                            remote_dir.to_string_lossy().into_owned(),
                            String::new(),
                            format!("Steam App {appid}"),
                        ));
                    }
                }
            }
        }
    }
    None
}

pub fn create_snapshot(
    game_id: &str,
    reason: &str,
    source_device: &str,
    lock: Option<bool>,
    note: &str,
) -> Result<SnapshotMeta, String> {
    let (pc_dir_str, _, _) = find_game_pc_dir(game_id)
        .ok_or_else(|| format!("未找到游戏 {game_id} 的本地存档目录"))?;
    let max_snap = load_config().max_snapshots;
    core_sv::create_snapshot_in_vault(
        &vault_root(),
        game_id,
        Path::new(&pc_dir_str),
        reason,
        source_device,
        lock,
        note,
        max_snap,
    )
}

pub fn list_snapshots(game_id: &str) -> Vec<SnapshotMeta> {
    core_sv::list_snapshots_in_vault(&vault_root(), game_id)
}

pub fn toggle_snapshot_lock(
    game_id: &str,
    snapshot_id: &str,
    locked: bool,
) -> Result<Value, String> {
    core_sv::toggle_snapshot_lock_in_vault(&vault_root(), game_id, snapshot_id, locked)?;
    Ok(serde_json::json!({ "ok": true, "snapshot_id": snapshot_id, "locked": locked }))
}

pub fn rollback_to_snapshot(game_id: &str, snapshot_id: &str) -> Result<Value, String> {
    let (pc_dir_str, _, _) =
        find_game_pc_dir(game_id).ok_or_else(|| format!("未找到游戏 {game_id}"))?;
    let max_snap = load_config().max_snapshots;
    let res = core_sv::rollback_to_snapshot_in_vault(
        &vault_root(),
        game_id,
        snapshot_id,
        Path::new(&pc_dir_str),
        max_snap,
    )?;
    serde_json::to_value(res).map_err(|e| e.to_string())
}

pub fn stage_incoming_zip(
    game_id: &str,
    zip_bytes: Vec<u8>,
    source_device: &str,
    clean_exit: bool,
) -> Result<StagedSave, String> {
    let pc_dir = find_game_pc_dir(game_id).map(|(p, _, _)| PathBuf::from(p));
    core_sv::stage_incoming_zip_in_vault(
        &vault_root(),
        game_id,
        &zip_bytes,
        source_device,
        clean_exit,
        pc_dir.as_deref(),
    )
}

pub fn apply_staged(game_id: &str, force: bool) -> Result<Value, String> {
    let cfg = load_config();
    let (pc_dir_str, _, _) =
        find_game_pc_dir(game_id).ok_or_else(|| "找不到 PC 存档目录".to_string())?;
    let undo_id = core_sv::apply_staged_in_vault(
        &vault_root(),
        game_id,
        Path::new(&pc_dir_str),
        &cfg.safety_mode,
        cfg.max_snapshots,
        force,
    )?;
    Ok(serde_json::json!({ "ok": true, "undo_snapshot": undo_id }))
}

pub fn discard_staged(game_id: &str) -> Result<Value, String> {
    core_sv::discard_staged_in_vault(&vault_root(), game_id)?;
    Ok(serde_json::json!({ "ok": true }))
}

fn webdav_auth_header(wd: &WebDavConfig) -> String {
    let creds = format!("{}:{}", wd.username, wd.password);
    format!(
        "Basic {}",
        base64::engine::general_purpose::STANDARD.encode(creds.as_bytes())
    )
}

fn webdav_url(wd: &WebDavConfig, tail: &str) -> String {
    let base = wd.url.trim_end_matches('/');
    let rp = format!("/{}", wd.remote_path.trim_matches('/'));
    if tail.is_empty() {
        format!("{base}{rp}")
    } else {
        format!("{base}{rp}/{}", tail.trim_start_matches('/'))
    }
}

pub fn test_webdav(override_wd: Option<&WebDavConfig>) -> Value {
    let cfg = load_config();
    let wd = override_wd.unwrap_or(&cfg.webdav);
    if wd.url.trim().is_empty() {
        return serde_json::json!({ "ok": false, "error": "请先填写 WebDAV 服务器地址" });
    }
    let client = match reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(12))
        .build()
    {
        Ok(c) => c,
        Err(e) => return serde_json::json!({ "ok": false, "error": e.to_string() }),
    };
    let req_method = reqwest::Method::from_bytes(b"PROPFIND").unwrap();
    let resp = client
        .request(req_method, wd.url.trim())
        .header("Authorization", webdav_auth_header(wd))
        .header("Depth", "0")
        .send();
    match resp {
        Ok(r) if r.status().is_success() || r.status().as_u16() == 207 => {
            serde_json::json!({ "ok": true, "status": r.status().as_u16(), "message": "WebDAV 连接测试成功 ✓" })
        }
        Ok(r) => serde_json::json!({ "ok": false, "error": format!("WebDAV 响应异常 HTTP {}", r.status()) }),
        Err(e) => serde_json::json!({ "ok": false, "error": format!("连接失败: {e}") }),
    }
}

pub fn sync_push(
    game_id: &str,
    ipad_addr: &str,
    channel_override: Option<&str>,
) -> Result<Value, String> {
    let cfg = load_config();
    let ch = channel_override.unwrap_or(&cfg.channel);
    let (pc_dir_str, ios_rel, _) =
        find_game_pc_dir(game_id).ok_or_else(|| format!("未找到游戏 {game_id}"))?;
    let (zip_bytes, fc, tb) = write_dir_to_zip_bytes(Path::new(&pc_dir_str))?;
    let _ = create_snapshot(game_id, "auto_sync_push", "pc", None, "推送存档前自动保留");

    match ch {
        "lan" => {
            let res = device::push_ios_save(ipad_addr, game_id, &ios_rel, zip_bytes)?;
            Ok(
                serde_json::json!({ "ok": true, "channel": "lan", "file_count": fc, "total_bytes": tb, "device_response": res }),
            )
        }
        "icloud" => {
            if cfg.icloud_dir.trim().is_empty() {
                return Err("未配置 iCloud Drive 目录".to_string());
            }
            let dst = Path::new(&cfg.icloud_dir).join(game_id).join("latest.zip");
            if let Some(par) = dst.parent() {
                fs::create_dir_all(par).map_err(|e| e.to_string())?;
            }
            fs::write(&dst, &zip_bytes).map_err(|e| e.to_string())?;
            Ok(
                serde_json::json!({ "ok": true, "channel": "icloud", "path": dst.to_string_lossy(), "file_count": fc }),
            )
        }
        "webdav" => {
            let client = reqwest::blocking::Client::builder()
                .timeout(Duration::from_secs(30))
                .build()
                .map_err(|e| e.to_string())?;
            let mkcol = reqwest::Method::from_bytes(b"MKCOL").unwrap();
            let _ = client
                .request(mkcol.clone(), webdav_url(&cfg.webdav, ""))
                .header("Authorization", webdav_auth_header(&cfg.webdav))
                .send();
            let _ = client
                .request(mkcol, webdav_url(&cfg.webdav, game_id))
                .header("Authorization", webdav_auth_header(&cfg.webdav))
                .send();
            let put_url = webdav_url(&cfg.webdav, &format!("{game_id}/latest.zip"));
            let resp = client
                .put(&put_url)
                .header("Authorization", webdav_auth_header(&cfg.webdav))
                .body(zip_bytes)
                .send()
                .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("WebDAV 上传失败 HTTP {}", resp.status()));
            }
            Ok(
                serde_json::json!({ "ok": true, "channel": "webdav", "url": put_url, "file_count": fc }),
            )
        }
        other => Err(format!("不支持的同步通道: {other}")),
    }
}

pub fn sync_pull(
    game_id: &str,
    ipad_addr: &str,
    channel_override: Option<&str>,
) -> Result<Value, String> {
    let cfg = load_config();
    let ch = channel_override.unwrap_or(&cfg.channel);
    let (_, ios_rel, _) =
        find_game_pc_dir(game_id).ok_or_else(|| format!("未找到游戏 {game_id}"))?;

    let (zip_bytes, clean_exit, src_label) = match ch {
        "lan" => {
            let (b, clean) = device::pull_ios_save(ipad_addr, game_id, &ios_rel)?;
            (b, clean, "LAN iPhone/iPad".to_string())
        }
        "icloud" => {
            let src = Path::new(&cfg.icloud_dir).join(game_id).join("latest.zip");
            let b = fs::read(&src).map_err(|e| format!("读取 iCloud 存档失败: {e}"))?;
            (b, true, "iCloud Drive".to_string())
        }
        "webdav" => {
            let client = reqwest::blocking::Client::builder()
                .timeout(Duration::from_secs(30))
                .build()
                .map_err(|e| e.to_string())?;
            let get_url = webdav_url(&cfg.webdav, &format!("{game_id}/latest.zip"));
            let resp = client
                .get(&get_url)
                .header("Authorization", webdav_auth_header(&cfg.webdav))
                .send()
                .map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("WebDAV 拉取失败 HTTP {}", resp.status()));
            }
            let b = resp.bytes().map_err(|e| e.to_string())?.to_vec();
            (b, true, "WebDAV".to_string())
        }
        other => return Err(format!("不支持的同步通道: {other}")),
    };

    let staged = stage_incoming_zip(game_id, zip_bytes, &src_label, clean_exit)?;
    if cfg.safety_mode == "auto_apply" && staged.blockers.is_empty() {
        let applied = apply_staged(game_id, false)?;
        return Ok(serde_json::json!({ "ok": true, "auto_applied": true, "result": applied }));
    }
    Ok(serde_json::json!({ "ok": true, "auto_applied": false, "staged": staged }))
}

/// Evaluates dual-engine (ARM sandbox or x86 Wine Prefix) bidirectional Save Vault sync
/// against the local desktop cold-backup directory.
pub fn plan_dual_engine_sync(
    game_id: &str,
    device_save_dir: &str,
    device_is_wine_prefix: bool,
    device_clean_exit: bool,
    last_synced_sha256: Option<&str>,
) -> Result<Value, String> {
    let dev_state = scan_endpoint_state(
        Path::new(device_save_dir),
        device_is_wine_prefix,
        if device_is_wine_prefix { "iOS (x86 Wine Prefix)" } else { "iOS (ARM)" },
        if device_is_wine_prefix { "x86_wine" } else { "arm" },
        device_clean_exit,
    );
    let pc_state = if let Some((pc_dir_str, _, _)) = find_game_pc_dir(game_id) {
        scan_endpoint_state(Path::new(&pc_dir_str), false, "Desktop Cold Vault", "pc", true)
    } else {
        SyncEndpointState {
            label: "Desktop Cold Vault".to_string(),
            engine_kind: "pc".to_string(),
            clean_exit: true,
            ..Default::default()
        }
    };
    let plan = plan_bidirectional_sync(&dev_state, &pc_state, last_synced_sha256);
    Ok(serde_json::json!({
        "ok": true,
        "device": dev_state,
        "desktop": pc_state,
        "plan": plan,
    }))
}

pub fn backup_wine_prefix_save(game_id: &str, prefix_root: &str, note: &str) -> Result<SnapshotMeta, String> {
    let max_snap = load_config().max_snapshots;
    create_wine_prefix_snapshot_in_vault(
        &vault_root(),
        game_id,
        Path::new(prefix_root),
        "wine_prefix_cold_backup",
        "ios_x86",
        None,
        note,
        max_snap,
    )
}

#[cfg(test)]
mod tests {
    use machbox_core::save_vault::inspect_incoming_zip;
    use std::io::{Cursor, Write};

    #[test]
    fn incoming_zip_rejects_empty_and_zero_payload() {
        let rep_empty = inspect_incoming_zip(&[], true, None);
        assert!(!rep_empty.blockers.is_empty());

        let mut buf = Cursor::new(Vec::new());
        {
            let mut zf = zip::ZipWriter::new(&mut buf);
            let opts = zip::write::SimpleFileOptions::default();
            zf.start_file("save0.dat", opts).unwrap();
            zf.write_all(&[0u8; 64]).unwrap();
            zf.finish().unwrap();
        }
        let rep_zero = inspect_incoming_zip(&buf.into_inner(), true, None);
        assert_eq!(rep_zero.file_count, 1);
        assert!(!rep_zero.blockers.is_empty());
    }

    #[test]
    fn dual_engine_sync_blocks_empty_device_overwrite() {
        let tmp = std::env::temp_dir().join(format!("mb_sv_dual_{}", uuid::Uuid::new_v4()));
        let dsk = tmp.join("desktop_vault");
        let empty_dev = tmp.join("empty_wine");
        std::fs::create_dir_all(&dsk).unwrap();
        std::fs::create_dir_all(empty_dev.join("drive_c/windows/system32")).unwrap();
        std::fs::write(dsk.join("save.dat"), b"DESKTOP_SAVE_VALID").unwrap();

        let dev_ep = super::scan_endpoint_state(&empty_dev, true, "ios", "x86_wine", true);
        let dsk_ep = super::scan_endpoint_state(&dsk, false, "desktop", "pc", true);
        let plan = super::plan_bidirectional_sync(&dev_ep, &dsk_ep, None);
        assert_eq!(plan.decision, machbox_core::save_vault::SyncDecision::PushDesktopToDevice);
        assert!(!plan.blockers.is_empty());
        let _ = std::fs::remove_dir_all(&tmp);
    }
}

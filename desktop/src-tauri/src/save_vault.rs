use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

use base64::Engine as _;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

use crate::device;
use crate::engine_inspector as ei;
use crate::paths::home_dir;
use crate::resign::now_unix_secs;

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
                icloud_base.join("MachBox_Saves").to_string_lossy().into_owned(),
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

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct SnapshotMeta {
    pub id: String,
    pub created_at: u64,
    pub reason: String,
    pub source_device: String,
    pub locked: bool,
    pub note: String,
    pub file_count: usize,
    pub total_bytes: u64,
    pub sha256: String,
    pub zip_name: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct StagedSave {
    pub game_id: String,
    pub source_device: String,
    pub clean_exit: bool,
    pub received_at: u64,
    pub file_count: usize,
    pub total_bytes: u64,
    pub warnings: Vec<String>,
    pub blockers: Vec<String>,
    pub zip_path: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct GameVaultMeta {
    pub snapshots: Vec<SnapshotMeta>,
    pub staged: Option<StagedSave>,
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

fn game_vault_dir(game_id: &str) -> PathBuf {
    let safe_id: String = game_id
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.') { c } else { '_' })
        .collect();
    let d = vault_root().join("games").join(safe_id);
    let _ = fs::create_dir_all(d.join("snapshots"));
    let _ = fs::create_dir_all(d.join("staged"));
    d
}

fn load_game_meta(game_id: &str) -> GameVaultMeta {
    let p = game_vault_dir(game_id).join("meta.json");
    let Ok(raw) = fs::read_to_string(p) else {
        return GameVaultMeta::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

fn save_game_meta(game_id: &str, meta: &GameVaultMeta) -> Result<(), String> {
    let p = game_vault_dir(game_id).join("meta.json");
    let json = serde_json::to_string_pretty(meta).map_err(|e| e.to_string())?;
    fs::write(p, json).map_err(|e| e.to_string())
}

pub fn should_exclude_rel_path(rel_path: &str) -> bool {
    let norm = rel_path.replace('\\', "/").to_lowercase();
    let base = norm.rsplit('/').next().unwrap_or(&norm);
    norm.contains(".__machbox")
        || norm.contains("remotecache.vdf")
        || base == ".ds_store"
        || base == "thumbs.db"
        || base.ends_with(".tmp")
}

fn scan_dir_stats(dir: &Path) -> (usize, u64, String) {
    if !dir.is_dir() {
        return (0, 0, String::new());
    }
    let mut files = Vec::new();
    for ent in WalkDir::new(dir).into_iter().flatten() {
        if ent.file_type().is_file() {
            if let Ok(rel) = ent.path().strip_prefix(dir) {
                let rs = rel.to_string_lossy().replace('\\', "/");
                if !should_exclude_rel_path(&rs) {
                    files.push((rs, ent.path().to_path_buf()));
                }
            }
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    let mut total_bytes = 0u64;
    let mut hasher = Sha256::new();
    for (rs, fp) in &files {
        hasher.update(rs.as_bytes());
        hasher.update([0u8]);
        if let Ok(data) = fs::read(fp) {
            total_bytes += data.len() as u64;
            hasher.update(&(data.len() as u64).to_le_bytes());
            hasher.update(&data);
        }
    }
    let hash = if files.is_empty() {
        String::new()
    } else {
        hex::encode(hasher.finalize())
    };
    (files.len(), total_bytes, hash)
}

fn write_dir_to_zip_bytes(dir: &Path) -> Result<(Vec<u8>, usize, u64), String> {
    let mut buf = Cursor::new(Vec::new());
    let mut zf = ZipWriter::new(&mut buf);
    let mut files = Vec::new();
    for ent in WalkDir::new(dir).into_iter().flatten() {
        if ent.file_type().is_file() {
            if let Ok(rel) = ent.path().strip_prefix(dir) {
                let rs = rel.to_string_lossy().replace('\\', "/");
                if !should_exclude_rel_path(&rs) {
                    files.push((rs, ent.path().to_path_buf()));
                }
            }
        }
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));
    let mut total_bytes = 0u64;
    let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
    for (rs, fp) in &files {
        let data = fs::read(fp).map_err(|e| e.to_string())?;
        total_bytes += data.len() as u64;
        zf.start_file(rs, opts).map_err(|e| e.to_string())?;
        zf.write_all(&data).map_err(|e| e.to_string())?;
    }
    zf.finish().map_err(|e| e.to_string())?;
    let count = files.len();
    Ok((buf.into_inner(), count, total_bytes))
}

fn safe_extract_zip(zip_path: &Path, dest_dir: &Path) -> Result<(), String> {
    let f = File::open(zip_path).map_err(|e| format!("打开快照失败: {e}"))?;
    let mut zf = ZipArchive::new(f).map_err(|e| format!("无效的存档压缩包: {e}"))?;
    fs::create_dir_all(dest_dir).map_err(|e| e.to_string())?;
    for i in 0..zf.len() {
        let mut ent = zf.by_index(i).map_err(|e| e.to_string())?;
        let Some(rel) = ent.enclosed_name().map(|p| p.to_path_buf()) else {
            return Err("检测到越权路径，已拦截".to_string());
        };
        if ent.is_dir() {
            continue;
        }
        let out_p = dest_dir.join(&rel);
        if let Some(par) = out_p.parent() {
            fs::create_dir_all(par).map_err(|e| e.to_string())?;
        }
        let mut dst = File::create(&out_p).map_err(|e| e.to_string())?;
        std::io::copy(&mut ent, &mut dst).map_err(|e| e.to_string())?;
    }
    Ok(())
}

pub fn discover_save_games() -> Vec<Value> {
    let cfg = load_config();
    let mut entries: Vec<Value> = Vec::new();
    let mut seen_ids = std::collections::HashSet::new();

    // 1. Custom games
    let mut custom_list: Vec<_> = cfg.custom_games.values().cloned().collect();
    custom_list.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    for cg in custom_list {
        let pc_dir = Path::new(&cg.pc_save_dir);
        let (fc, tb, hash) = scan_dir_stats(pc_dir);
        let meta = load_game_meta(&cg.id);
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

    // 2. Steam userdata remote saves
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
                let meta = load_game_meta(&gid);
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

pub fn register_custom_game(name: &str, pc_save_dir: &str, ios_rel_path: &str) -> Result<Value, String> {
    let nm = name.trim();
    let pc = pc_save_dir.trim();
    if nm.is_empty() || pc.is_empty() {
        return Err("请填写游戏名称与电脑存档文件夹路径".to_string());
    }
    let slug: String = nm
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_lowercase() } else { '_' })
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

pub fn create_snapshot(game_id: &str, reason: &str, source_device: &str, lock: Option<bool>, note: &str) -> Result<SnapshotMeta, String> {
    let (pc_dir_str, _, _) = find_game_pc_dir(game_id)
        .ok_or_else(|| format!("未找到游戏 {game_id} 的本地存档目录"))?;
    let pc_dir = Path::new(&pc_dir_str);
    if !pc_dir.is_dir() {
        return Err(format!("PC 存档目录不存在: {}", pc_dir.display()));
    }
    let (zip_bytes, fc, tb) = write_dir_to_zip_bytes(pc_dir)?;
    let sha = hex::encode(Sha256::digest(&zip_bytes));
    let ts = now_unix_secs();
    let snap_id = format!("snap_{ts}_{}", &sha[..6]);
    let zip_name = format!("{snap_id}.zip");
    let snap_p = game_vault_dir(game_id).join("snapshots").join(&zip_name);
    fs::write(&snap_p, &zip_bytes).map_err(|e| e.to_string())?;

    let mut meta = load_game_meta(game_id);
    let is_first = meta.snapshots.is_empty();
    let snap = SnapshotMeta {
        id: snap_id,
        created_at: ts,
        reason: reason.to_string(),
        source_device: source_device.to_string(),
        locked: lock.unwrap_or(is_first),
        note: note.to_string(),
        file_count: fc,
        total_bytes: tb,
        sha256: sha,
        zip_name,
    };
    meta.snapshots.insert(0, snap.clone());

    let max_keep = load_config().max_snapshots.max(3);
    while meta.snapshots.len() > max_keep {
        if let Some(pos) = meta.snapshots.iter().rposition(|s| !s.locked) {
            let rem = meta.snapshots.remove(pos);
            let _ = fs::remove_file(game_vault_dir(game_id).join("snapshots").join(&rem.zip_name));
        } else {
            break;
        }
    }
    save_game_meta(game_id, &meta)?;
    Ok(snap)
}

pub fn list_snapshots(game_id: &str) -> Vec<SnapshotMeta> {
    load_game_meta(game_id).snapshots
}

pub fn toggle_snapshot_lock(game_id: &str, snapshot_id: &str, locked: bool) -> Result<Value, String> {
    let mut meta = load_game_meta(game_id);
    let mut found = false;
    for s in &mut meta.snapshots {
        if s.id == snapshot_id {
            s.locked = locked;
            found = true;
            break;
        }
    }
    if !found {
        return Err("找不到指定快照".to_string());
    }
    save_game_meta(game_id, &meta)?;
    Ok(serde_json::json!({ "ok": true, "snapshot_id": snapshot_id, "locked": locked }))
}

pub fn rollback_to_snapshot(game_id: &str, snapshot_id: &str) -> Result<Value, String> {
    let (pc_dir_str, _, _) = find_game_pc_dir(game_id)
        .ok_or_else(|| format!("未找到游戏 {game_id}"))?;
    let meta = load_game_meta(game_id);
    let snap = meta
        .snapshots
        .iter()
        .find(|s| s.id == snapshot_id)
        .cloned()
        .ok_or_else(|| "找不到目标快照".to_string())?;
    let zip_p = game_vault_dir(game_id).join("snapshots").join(&snap.zip_name);
    if !zip_p.is_file() {
        return Err("快照压缩文件缺失".to_string());
    }
    let pre = create_snapshot(game_id, "pre_rollback", "pc", Some(false), &format!("回滚前自动保护 -> {snapshot_id}"))?;
    safe_extract_zip(&zip_p, Path::new(&pc_dir_str))?;
    Ok(serde_json::json!({
        "ok": true,
        "restored_snapshot": snapshot_id,
        "undo_snapshot": pre.id
    }))
}

pub fn inspect_incoming_zip(game_id: &str, zip_bytes: &[u8], clean_exit: bool) -> (Vec<String>, Vec<String>, usize, u64) {
    let mut warnings = Vec::new();
    let mut blockers = Vec::new();
    if !clean_exit {
        blockers.push("手机端上次游戏未正常退出（可能存在写入截断或闪退残留）".to_string());
    }
    if zip_bytes.is_empty() {
        blockers.push("存档压缩包为空".to_string());
        return (warnings, blockers, 0, 0);
    }
    let Ok(mut zf) = ZipArchive::new(Cursor::new(zip_bytes)) else {
        blockers.push("存档压缩包已损坏，无法读取".to_string());
        return (warnings, blockers, 0, 0);
    };
    let mut file_count = 0usize;
    let mut total_bytes = 0u64;
    let mut empty_or_zero_files = 0usize;
    for i in 0..zf.len() {
        let Ok(mut ent) = zf.by_index(i) else {
            blockers.push("压缩包条目损坏".to_string());
            break;
        };
        if ent.enclosed_name().is_none() {
            blockers.push(format!("检测到非法越权路径: {}", ent.name()));
            continue;
        }
        if ent.is_dir() {
            continue;
        }
        let mut data = Vec::new();
        if ent.read_to_end(&mut data).is_err() {
            blockers.push(format!("读取存档文件 {} 失败", ent.name()));
            continue;
        }
        file_count += 1;
        total_bytes += data.len() as u64;
        if data.is_empty() || data.iter().all(|&b| b == 0) {
            empty_or_zero_files += 1;
        }
    }
    if file_count == 0 {
        blockers.push("压缩包内没有任何有效存档文件".to_string());
    }
    if empty_or_zero_files > 0 && empty_or_zero_files == file_count {
        blockers.push("检测到存档全为 0 字节或全空数据，已拦截覆盖保护！".to_string());
    } else if empty_or_zero_files > 0 {
        warnings.push(format!("有 {empty_or_zero_files} 个文件为空或全 0"));
    }

    if let Some((pc_dir_str, _, _)) = find_game_pc_dir(game_id) {
        let (_, pc_bytes, _) = scan_dir_stats(Path::new(&pc_dir_str));
        if pc_bytes > 4096 && total_bytes * 100 < pc_bytes * 35 {
            blockers.push(format!(
                "体积异常缩小：PC 当前 {}，手机端仅 {}，疑似损坏或新建空档",
                ei::format_bytes(pc_bytes),
                ei::format_bytes(total_bytes)
            ));
        }
    }

    (warnings, blockers, file_count, total_bytes)
}

pub fn stage_incoming_zip(game_id: &str, zip_bytes: Vec<u8>, source_device: &str, clean_exit: bool) -> Result<StagedSave, String> {
    let (warnings, blockers, fc, tb) = inspect_incoming_zip(game_id, &zip_bytes, clean_exit);
    let ts = now_unix_secs();
    let staged_zip = game_vault_dir(game_id).join("staged").join(format!("staged_{ts}.zip"));
    fs::write(&staged_zip, &zip_bytes).map_err(|e| e.to_string())?;
    let staged = StagedSave {
        game_id: game_id.to_string(),
        source_device: source_device.to_string(),
        clean_exit,
        received_at: ts,
        file_count: fc,
        total_bytes: tb,
        warnings,
        blockers,
        zip_path: staged_zip.to_string_lossy().into_owned(),
    };
    let mut meta = load_game_meta(game_id);
    meta.staged = Some(staged.clone());
    save_game_meta(game_id, &meta)?;
    Ok(staged)
}

pub fn apply_staged(game_id: &str, force: bool) -> Result<Value, String> {
    let cfg = load_config();
    if cfg.safety_mode == "pc_readonly" && !force {
        return Err("当前策略为「PC 只读保险」，禁止自动回写 PC 存档（可改策略或在页面点击强制应用）。".to_string());
    }
    let meta = load_game_meta(game_id);
    let staged = meta.staged.clone().ok_or_else(|| "当前没有待审核的手机存档".to_string())?;
    if !staged.blockers.is_empty() && !force {
        return Err(format!("6 项安全体检未通过，已拦截：{}", staged.blockers.join("；")));
    }
    let (pc_dir_str, _, _) = find_game_pc_dir(game_id).ok_or_else(|| "找不到 PC 存档目录".to_string())?;
    let snap = create_snapshot(game_id, "pre_apply", "pc", Some(false), "手机存档写回 PC 前自动快照")?;
    safe_extract_zip(Path::new(&staged.zip_path), Path::new(&pc_dir_str))?;
    let mut meta2 = load_game_meta(game_id);
    meta2.staged = None;
    save_game_meta(game_id, &meta2)?;
    Ok(serde_json::json!({ "ok": true, "undo_snapshot": snap.id }))
}

pub fn discard_staged(game_id: &str) -> Result<Value, String> {
    let mut meta = load_game_meta(game_id);
    if let Some(st) = meta.staged.take() {
        let _ = fs::remove_file(st.zip_path);
    }
    save_game_meta(game_id, &meta)?;
    Ok(serde_json::json!({ "ok": true }))
}

fn webdav_auth_header(wd: &WebDavConfig) -> String {
    let creds = format!("{}:{}", wd.username, wd.password);
    format!("Basic {}", base64::engine::general_purpose::STANDARD.encode(creds.as_bytes()))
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

pub fn sync_push(game_id: &str, ipad_addr: &str, channel_override: Option<&str>) -> Result<Value, String> {
    let cfg = load_config();
    let ch = channel_override.unwrap_or(&cfg.channel);
    let (pc_dir_str, ios_rel, _) = find_game_pc_dir(game_id)
        .ok_or_else(|| format!("未找到游戏 {game_id}"))?;
    let (zip_bytes, fc, tb) = write_dir_to_zip_bytes(Path::new(&pc_dir_str))?;
    let _ = create_snapshot(game_id, "auto_sync_push", "pc", None, "推送存档前自动保留");

    match ch {
        "lan" => {
            let res = device::push_ios_save(ipad_addr, game_id, &ios_rel, zip_bytes)?;
            Ok(serde_json::json!({ "ok": true, "channel": "lan", "file_count": fc, "total_bytes": tb, "device_response": res }))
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
            Ok(serde_json::json!({ "ok": true, "channel": "icloud", "path": dst.to_string_lossy(), "file_count": fc }))
        }
        "webdav" => {
            let client = reqwest::blocking::Client::builder().timeout(Duration::from_secs(30)).build().map_err(|e| e.to_string())?;
            let mkcol = reqwest::Method::from_bytes(b"MKCOL").unwrap();
            let _ = client.request(mkcol.clone(), webdav_url(&cfg.webdav, "")).header("Authorization", webdav_auth_header(&cfg.webdav)).send();
            let _ = client.request(mkcol, webdav_url(&cfg.webdav, game_id)).header("Authorization", webdav_auth_header(&cfg.webdav)).send();
            let put_url = webdav_url(&cfg.webdav, &format!("{game_id}/latest.zip"));
            let resp = client.put(&put_url).header("Authorization", webdav_auth_header(&cfg.webdav)).body(zip_bytes).send().map_err(|e| e.to_string())?;
            if !resp.status().is_success() {
                return Err(format!("WebDAV 上传失败 HTTP {}", resp.status()));
            }
            Ok(serde_json::json!({ "ok": true, "channel": "webdav", "url": put_url, "file_count": fc }))
        }
        other => Err(format!("不支持的同步通道: {other}")),
    }
}

pub fn sync_pull(game_id: &str, ipad_addr: &str, channel_override: Option<&str>) -> Result<Value, String> {
    let cfg = load_config();
    let ch = channel_override.unwrap_or(&cfg.channel);
    let (_, ios_rel, _) = find_game_pc_dir(game_id)
        .ok_or_else(|| format!("未找到游戏 {game_id}"))?;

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
            let client = reqwest::blocking::Client::builder().timeout(Duration::from_secs(30)).build().map_err(|e| e.to_string())?;
            let get_url = webdav_url(&cfg.webdav, &format!("{game_id}/latest.zip"));
            let resp = client.get(&get_url).header("Authorization", webdav_auth_header(&cfg.webdav)).send().map_err(|e| e.to_string())?;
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn incoming_zip_rejects_empty_and_zero_payload() {
        let (_, blockers_empty, _, _) = inspect_incoming_zip("nonexistent_test_game", &[], true);
        assert!(!blockers_empty.is_empty());

        let mut buf = Cursor::new(Vec::new());
        {
            let mut zf = ZipWriter::new(&mut buf);
            let opts = SimpleFileOptions::default();
            zf.start_file("save0.dat", opts).unwrap();
            zf.write_all(&[0u8; 64]).unwrap();
            zf.finish().unwrap();
        }
        let (_, blockers_zero, fc, _) = inspect_incoming_zip("nonexistent_test_game", &buf.into_inner(), true);
        assert_eq!(fc, 1);
        assert!(!blockers_zero.is_empty());
    }
}

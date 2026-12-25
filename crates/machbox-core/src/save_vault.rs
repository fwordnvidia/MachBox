//! Cross-platform 6-layer anti-overwrite Save Vault core.

use std::fs;
use std::io::{Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

use crate::archive;
use crate::inspector::format_bytes;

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

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct SafetyCheckReport {
    pub warnings: Vec<String>,
    pub blockers: Vec<String>,
    pub file_count: usize,
    pub total_bytes: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct RollbackResult {
    pub ok: bool,
    pub restored_snapshot: String,
    pub undo_snapshot: String,
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub fn game_vault_dir(vault_root: &Path, game_id: &str) -> PathBuf {
    let safe_id: String = game_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let d = vault_root.join("games").join(safe_id);
    let _ = fs::create_dir_all(d.join("snapshots"));
    let _ = fs::create_dir_all(d.join("staged"));
    d
}

pub fn load_game_meta_in_vault(vault_root: &Path, game_id: &str) -> GameVaultMeta {
    let p = game_vault_dir(vault_root, game_id).join("meta.json");
    let Ok(raw) = fs::read_to_string(p) else {
        return GameVaultMeta::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

pub fn save_game_meta_in_vault(
    vault_root: &Path,
    game_id: &str,
    meta: &GameVaultMeta,
) -> Result<(), String> {
    let p = game_vault_dir(vault_root, game_id).join("meta.json");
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

pub fn scan_dir_stats(dir: &Path) -> (usize, u64, String) {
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

pub fn write_dir_to_zip_bytes(dir: &Path) -> Result<(Vec<u8>, usize, u64), String> {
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

pub fn create_snapshot_in_vault(
    vault_root: &Path,
    game_id: &str,
    save_dir: &Path,
    reason: &str,
    source_device: &str,
    lock: Option<bool>,
    note: &str,
    max_snapshots: usize,
) -> Result<SnapshotMeta, String> {
    if !save_dir.is_dir() {
        return Err(format!("存档目录不存在: {}", save_dir.display()));
    }
    let (zip_bytes, fc, tb) = write_dir_to_zip_bytes(save_dir)?;
    if fc == 0 || tb == 0 {
        return Err("存档目录为空或全为空文件，拒绝创建空快照".to_string());
    }
    let sha = hex::encode(Sha256::digest(&zip_bytes));
    let ts = now_unix_secs();
    let snap_id = format!("snap_{ts}_{}", &sha[..6]);
    let zip_name = format!("{snap_id}.zip");
    let snap_p = game_vault_dir(vault_root, game_id)
        .join("snapshots")
        .join(&zip_name);
    fs::write(&snap_p, &zip_bytes).map_err(|e| e.to_string())?;

    let mut meta = load_game_meta_in_vault(vault_root, game_id);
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

    let max_keep = max_snapshots.max(3);
    while meta.snapshots.len() > max_keep {
        if let Some(pos) = meta.snapshots.iter().rposition(|s| !s.locked) {
            let rem = meta.snapshots.remove(pos);
            let _ = fs::remove_file(
                game_vault_dir(vault_root, game_id)
                    .join("snapshots")
                    .join(&rem.zip_name),
            );
        } else {
            break;
        }
    }
    save_game_meta_in_vault(vault_root, game_id, &meta)?;
    Ok(snap)
}

pub fn list_snapshots_in_vault(vault_root: &Path, game_id: &str) -> Vec<SnapshotMeta> {
    load_game_meta_in_vault(vault_root, game_id).snapshots
}

pub fn toggle_snapshot_lock_in_vault(
    vault_root: &Path,
    game_id: &str,
    snapshot_id: &str,
    locked: bool,
) -> Result<(), String> {
    let mut meta = load_game_meta_in_vault(vault_root, game_id);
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
    save_game_meta_in_vault(vault_root, game_id, &meta)
}

pub fn rollback_to_snapshot_in_vault(
    vault_root: &Path,
    game_id: &str,
    snapshot_id: &str,
    save_dir: &Path,
    max_snapshots: usize,
) -> Result<RollbackResult, String> {
    let meta = load_game_meta_in_vault(vault_root, game_id);
    let snap = meta
        .snapshots
        .iter()
        .find(|s| s.id == snapshot_id)
        .cloned()
        .ok_or_else(|| "找不到目标快照".to_string())?;
    let zip_p = game_vault_dir(vault_root, game_id)
        .join("snapshots")
        .join(&snap.zip_name);
    if !zip_p.is_file() {
        return Err("快照压缩文件缺失".to_string());
    }
    let zip_raw = fs::read(&zip_p).map_err(|e| format!("读取快照失败: {e}"))?;
    let actual_sha = hex::encode(Sha256::digest(&zip_raw));
    if !snap.sha256.is_empty() && actual_sha != snap.sha256 {
        return Err("快照 SHA-256 校验失败，文件可能已损坏，已中止回滚".to_string());
    }
    let pre_id = if scan_dir_stats(save_dir).0 > 0 {
        create_snapshot_in_vault(
            vault_root,
            game_id,
            save_dir,
            "pre_rollback",
            "pc",
            Some(false),
            &format!("回滚前自动保护 -> {snapshot_id}"),
            max_snapshots,
        )?
        .id
    } else {
        String::new()
    };
    archive::extract_zip_utf8_nfc(&zip_p, save_dir, None).map_err(|e| e.to_string())?;
    Ok(RollbackResult {
        ok: true,
        restored_snapshot: snapshot_id.to_string(),
        undo_snapshot: pre_id,
    })
}

/// 6-layer anti-overwrite inspection for incoming save archives.
pub fn inspect_incoming_zip(
    zip_bytes: &[u8],
    clean_exit: bool,
    existing_save_dir: Option<&Path>,
) -> SafetyCheckReport {
    let mut warnings = Vec::new();
    let mut blockers = Vec::new();
    if !clean_exit {
        blockers.push("上次游戏未正常退出（可能存在写入截断或闪退残留）".to_string());
    }
    if zip_bytes.is_empty() {
        blockers.push("存档压缩包为空".to_string());
        return SafetyCheckReport {
            warnings,
            blockers,
            file_count: 0,
            total_bytes: 0,
        };
    }
    let Ok(mut zf) = ZipArchive::new(Cursor::new(zip_bytes)) else {
        blockers.push("存档压缩包已损坏，无法读取".to_string());
        return SafetyCheckReport {
            warnings,
            blockers,
            file_count: 0,
            total_bytes: 0,
        };
    };

    let mut file_count = 0usize;
    let mut total_bytes = 0u64;
    let mut empty_or_zero_files = 0usize;
    for i in 0..zf.len() {
        let Ok(mut ent) = zf.by_index(i) else {
            blockers.push("压缩包条目损坏".to_string());
            break;
        };
        let raw_name = ent.name_raw();
        let utf8_flag = std::str::from_utf8(raw_name).is_ok()
            && ent.name() == std::str::from_utf8(raw_name).unwrap_or("");
        let decoded = archive::decode_zip_entry_name_utf8_nfc(raw_name, utf8_flag);
        if ent.is_dir() || decoded.ends_with('/') {
            continue;
        }
        if archive::sanitize_archive_rel_path(&decoded).is_err() || ent.enclosed_name().is_none() {
            blockers.push(format!("检测到非法越权路径: {decoded}"));
            continue;
        }
        let mut data = Vec::new();
        if ent.read_to_end(&mut data).is_err() {
            blockers.push(format!("读取存档文件 {decoded} 失败"));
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

    if let Some(dir) = existing_save_dir {
        let (_, pc_bytes, _) = scan_dir_stats(dir);
        if pc_bytes > 4096 && total_bytes * 100 < pc_bytes * 35 {
            blockers.push(format!(
                "体积异常缩小：当前 {}，新存档仅 {}，疑似损坏或新建空档",
                format_bytes(pc_bytes),
                format_bytes(total_bytes)
            ));
        }
    }

    SafetyCheckReport {
        warnings,
        blockers,
        file_count,
        total_bytes,
    }
}

pub fn stage_incoming_zip_in_vault(
    vault_root: &Path,
    game_id: &str,
    zip_bytes: &[u8],
    source_device: &str,
    clean_exit: bool,
    existing_save_dir: Option<&Path>,
) -> Result<StagedSave, String> {
    let report = inspect_incoming_zip(zip_bytes, clean_exit, existing_save_dir);
    let ts = now_unix_secs();
    let staged_zip = game_vault_dir(vault_root, game_id)
        .join("staged")
        .join(format!("staged_{ts}.zip"));
    fs::write(&staged_zip, zip_bytes).map_err(|e| e.to_string())?;
    let staged = StagedSave {
        game_id: game_id.to_string(),
        source_device: source_device.to_string(),
        clean_exit,
        received_at: ts,
        file_count: report.file_count,
        total_bytes: report.total_bytes,
        warnings: report.warnings,
        blockers: report.blockers,
        zip_path: staged_zip.to_string_lossy().into_owned(),
    };
    let mut meta = load_game_meta_in_vault(vault_root, game_id);
    meta.staged = Some(staged.clone());
    save_game_meta_in_vault(vault_root, game_id, &meta)?;
    Ok(staged)
}

pub fn apply_staged_in_vault(
    vault_root: &Path,
    game_id: &str,
    save_dir: &Path,
    safety_mode: &str,
    max_snapshots: usize,
    force: bool,
) -> Result<String, String> {
    if safety_mode == "pc_readonly" && !force {
        return Err(
            "当前策略为「PC 只读保险」，禁止自动回写 PC 存档（可改策略或在页面点击强制应用）。"
                .to_string(),
        );
    }
    let meta = load_game_meta_in_vault(vault_root, game_id);
    let staged = meta
        .staged
        .clone()
        .ok_or_else(|| "当前没有待审核的手机存档".to_string())?;
    if !staged.blockers.is_empty() && !force {
        return Err(format!(
            "6 项安全体检未通过，已拦截：{}",
            staged.blockers.join("；")
        ));
    }
    let snap_id = if scan_dir_stats(save_dir).0 > 0 {
        create_snapshot_in_vault(
            vault_root,
            game_id,
            save_dir,
            "pre_apply",
            "pc",
            Some(false),
            "手机存档写回前自动快照",
            max_snapshots,
        )?
        .id
    } else {
        String::new()
    };
    archive::extract_zip_utf8_nfc(Path::new(&staged.zip_path), save_dir, None)
        .map_err(|e| e.to_string())?;
    let mut meta2 = load_game_meta_in_vault(vault_root, game_id);
    meta2.staged = None;
    save_game_meta_in_vault(vault_root, game_id, &meta2)?;
    Ok(snap_id)
}

pub fn discard_staged_in_vault(vault_root: &Path, game_id: &str) -> Result<(), String> {
    let mut meta = load_game_meta_in_vault(vault_root, game_id);
    if let Some(st) = meta.staged.take() {
        let _ = fs::remove_file(st.zip_path);
    }
    save_game_meta_in_vault(vault_root, game_id, &meta)
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct WineSaveCollection {
    pub files: Vec<String>,
    pub file_count: usize,
    pub total_bytes: u64,
    pub non_zero_bytes: u64,
    pub content_hash: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct SyncEndpointState {
    pub label: String,
    #[serde(default)]
    pub engine_kind: String,
    pub file_count: usize,
    pub non_zero_bytes: u64,
    #[serde(default)]
    pub latest_mtime_unix: u64,
    pub tree_sha256: String,
    #[serde(default = "default_true_clean")]
    pub clean_exit: bool,
}

fn default_true_clean() -> bool {
    true
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum SyncDecision {
    UpToDate,
    PullDeviceToDesktop,
    PushDesktopToDevice,
    ConflictRequiresResolution,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct BidirectionalSyncPlan {
    pub decision: SyncDecision,
    pub blockers: Vec<String>,
    pub warnings: Vec<String>,
    pub reason: String,
}

/// Filters out OS, Wine system directories, caches, logs, and executable/library binaries
/// when snapshotting an x86 Wine Prefix.
pub fn should_exclude_wine_rel_path(rel_path: &str) -> bool {
    if should_exclude_rel_path(rel_path) {
        return true;
    }
    let norm = rel_path.replace('\\', "/").to_ascii_lowercase();
    let norm_trimmed = norm.trim_start_matches('/');
    if norm_trimmed.starts_with("drive_c/windows/")
        || norm_trimmed.starts_with("drive_c/program files/")
        || norm_trimmed.starts_with("drive_c/program files (x86)/")
        || norm_trimmed.starts_with("drive_c/programdata/microsoft/")
        || norm_trimmed.starts_with("dosdevices/")
        || norm_trimmed.contains("/temp/")
        || norm_trimmed.contains("/tmp/")
        || norm_trimmed.contains("/cache/")
        || norm_trimmed.contains("/shadercache/")
        || norm_trimmed.contains("/dxcache/")
        || norm_trimmed.contains("/d3dscache/")
        || norm_trimmed.contains("/crashdumps/")
        || norm_trimmed.contains("/inetcache/")
    {
        return true;
    }
    let base = norm_trimmed.rsplit('/').next().unwrap_or(norm_trimmed);
    base.ends_with(".dll")
        || base.ends_with(".exe")
        || base.ends_with(".sys")
        || base.ends_with(".ocx")
        || base.ends_with(".drv")
        || base.ends_with(".msi")
        || base.ends_with(".cab")
        || base.ends_with(".pdb")
        || base.ends_with(".dylib")
        || base.ends_with(".so")
        || base.ends_with(".reg")
}

fn is_wine_user_save_zone(rel_path: &str) -> bool {
    let norm = rel_path.replace('\\', "/").to_ascii_lowercase();
    let trimmed = norm.trim_start_matches('/');
    let Some(rest) = trimmed.strip_prefix("drive_c/users/") else {
        return false;
    };
    let Some((_, sub)) = rest.split_once('/') else {
        return false;
    };
    if sub.starts_with("appdata/local/microsoft/")
        || sub.starts_with("appdata/roaming/microsoft/")
        || sub.starts_with("appdata/local/temp/")
    {
        return false;
    }
    sub.starts_with("appdata/roaming/")
        || sub.starts_with("appdata/local/")
        || sub.starts_with("appdata/locallow/")
        || sub.starts_with("documents/")
        || sub.starts_with("my documents/")
        || sub.starts_with("saved games/")
}

/// Scans an x86 Wine Prefix (`drive_c/users/<user>/...`) for pure user save files,
/// strictly excluding system folders, executables, and GPU shader caches.
pub fn collect_wine_prefix_saves(prefix_root: &Path) -> WineSaveCollection {
    if !prefix_root.is_dir() {
        return WineSaveCollection::default();
    }
    let mut pairs: Vec<(String, PathBuf)> = Vec::new();
    for ent in WalkDir::new(prefix_root).into_iter().flatten() {
        if !ent.file_type().is_file() {
            continue;
        }
        let Ok(rel) = ent.path().strip_prefix(prefix_root) else {
            continue;
        };
        let rs = rel.to_string_lossy().replace('\\', "/");
        if should_exclude_wine_rel_path(&rs) || !is_wine_user_save_zone(&rs) {
            continue;
        }
        pairs.push((rs, ent.path().to_path_buf()));
    }
    pairs.sort_by(|a, b| a.0.cmp(&b.0));

    let mut total_bytes = 0u64;
    let mut non_zero_bytes = 0u64;
    let mut hasher = Sha256::new();
    let mut files = Vec::with_capacity(pairs.len());

    for (rs, fp) in &pairs {
        hasher.update(rs.as_bytes());
        hasher.update([0u8]);
        if let Ok(data) = fs::read(fp) {
            total_bytes += data.len() as u64;
            if !data.is_empty() && !data.iter().all(|&b| b == 0) {
                non_zero_bytes += data.len() as u64;
            }
            hasher.update(&(data.len() as u64).to_le_bytes());
            hasher.update(&data);
        }
        files.push(rs.clone());
    }

    let content_hash = if files.is_empty() {
        String::new()
    } else {
        hex::encode(hasher.finalize())
    };
    WineSaveCollection {
        file_count: files.len(),
        files,
        total_bytes,
        non_zero_bytes,
        content_hash,
    }
}

pub fn write_wine_prefix_saves_to_zip_bytes(prefix_root: &Path) -> Result<(Vec<u8>, usize, u64), String> {
    let col = collect_wine_prefix_saves(prefix_root);
    if col.file_count == 0 {
        return Err("Wine Prefix 内未检测到用户存档文件，拒绝创建空快照".to_string());
    }
    let mut buf = Cursor::new(Vec::new());
    let mut zf = ZipWriter::new(&mut buf);
    let opts = SimpleFileOptions::default().compression_method(CompressionMethod::Deflated);
    for rs in &col.files {
        let fp = prefix_root.join(rs);
        let data = fs::read(&fp).map_err(|e| format!("读取存档失败 {}: {e}", fp.display()))?;
        zf.start_file(rs, opts).map_err(|e| e.to_string())?;
        zf.write_all(&data).map_err(|e| e.to_string())?;
    }
    zf.finish().map_err(|e| e.to_string())?;
    Ok((buf.into_inner(), col.file_count, col.total_bytes))
}

pub fn create_wine_prefix_snapshot_in_vault(
    vault_root: &Path,
    game_id: &str,
    prefix_root: &Path,
    reason: &str,
    source_device: &str,
    lock: Option<bool>,
    note: &str,
    max_snapshots: usize,
) -> Result<SnapshotMeta, String> {
    if !prefix_root.is_dir() {
        return Err(format!("Wine Prefix 目录不存在: {}", prefix_root.display()));
    }
    let (zip_bytes, fc, tb) = write_wine_prefix_saves_to_zip_bytes(prefix_root)?;
    let sha = hex::encode(Sha256::digest(&zip_bytes));
    let ts = now_unix_secs();
    let snap_id = format!("snap_{ts}_{}", &sha[..6]);
    let zip_name = format!("{snap_id}.zip");
    let snap_p = game_vault_dir(vault_root, game_id)
        .join("snapshots")
        .join(&zip_name);
    fs::write(&snap_p, &zip_bytes).map_err(|e| e.to_string())?;

    let mut meta = load_game_meta_in_vault(vault_root, game_id);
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

    let max_keep = max_snapshots.max(3);
    while meta.snapshots.len() > max_keep {
        if let Some(pos) = meta.snapshots.iter().rposition(|s| !s.locked) {
            let rem = meta.snapshots.remove(pos);
            let _ = fs::remove_file(
                game_vault_dir(vault_root, game_id)
                    .join("snapshots")
                    .join(&rem.zip_name),
            );
        } else {
            break;
        }
    }
    save_game_meta_in_vault(vault_root, game_id, &meta)?;
    Ok(snap)
}

/// Scans either a regular save dir (`ARM`) or a Wine Prefix (`x86`) into a comparable endpoint state.
pub fn scan_endpoint_state(
    dir: &Path,
    is_wine_prefix: bool,
    label: &str,
    engine_kind: &str,
    clean_exit: bool,
) -> SyncEndpointState {
    if !dir.is_dir() {
        return SyncEndpointState {
            label: label.to_string(),
            engine_kind: engine_kind.to_string(),
            clean_exit,
            ..Default::default()
        };
    }

    if is_wine_prefix {
        let col = collect_wine_prefix_saves(dir);
        let mut latest = 0u64;
        for rs in &col.files {
            if let Ok(md) = fs::metadata(dir.join(rs)) {
                if let Ok(mt) = md.modified() {
                    if let Ok(sec) = mt.duration_since(UNIX_EPOCH) {
                        latest = latest.max(sec.as_secs());
                    }
                }
            }
        }
        return SyncEndpointState {
            label: label.to_string(),
            engine_kind: engine_kind.to_string(),
            file_count: col.file_count,
            non_zero_bytes: col.non_zero_bytes,
            latest_mtime_unix: latest,
            tree_sha256: col.content_hash,
            clean_exit,
        };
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

    let mut non_zero_bytes = 0u64;
    let mut latest = 0u64;
    let mut hasher = Sha256::new();
    for (rs, fp) in &files {
        hasher.update(rs.as_bytes());
        hasher.update([0u8]);
        if let Ok(md) = fs::metadata(fp) {
            if let Ok(mt) = md.modified() {
                if let Ok(sec) = mt.duration_since(UNIX_EPOCH) {
                    latest = latest.max(sec.as_secs());
                }
            }
        }
        if let Ok(data) = fs::read(fp) {
            if !data.is_empty() && !data.iter().all(|&b| b == 0) {
                non_zero_bytes += data.len() as u64;
            }
            hasher.update(&(data.len() as u64).to_le_bytes());
            hasher.update(&data);
        }
    }
    let tree_sha256 = if files.is_empty() {
        String::new()
    } else {
        hex::encode(hasher.finalize())
    };
    SyncEndpointState {
        label: label.to_string(),
        engine_kind: engine_kind.to_string(),
        file_count: files.len(),
        non_zero_bytes,
        latest_mtime_unix: latest,
        tree_sha256,
        clean_exit,
    }
}

/// Evaluates bidirectional Save Vault sync across ARM or x86 Wine Prefix device saves and
/// the desktop cold-backup vault while strictly enforcing anti-overwrite safety guards.
pub fn plan_bidirectional_sync(
    device: &SyncEndpointState,
    desktop: &SyncEndpointState,
    last_synced_sha256: Option<&str>,
) -> BidirectionalSyncPlan {
    let mut blockers = Vec::new();
    let mut warnings = Vec::new();

    let dev_valid = device.file_count > 0 && device.non_zero_bytes > 0;
    let pc_valid = desktop.file_count > 0 && desktop.non_zero_bytes > 0;

    if !dev_valid && !pc_valid {
        return BidirectionalSyncPlan {
            decision: SyncDecision::UpToDate,
            blockers,
            warnings,
            reason: "双端均无有效存档，无需同步。".to_string(),
        };
    }

    if dev_valid && pc_valid && !device.tree_sha256.is_empty() && device.tree_sha256 == desktop.tree_sha256 {
        return BidirectionalSyncPlan {
            decision: SyncDecision::UpToDate,
            blockers,
            warnings,
            reason: "双端存档 SHA-256 树哈希完全一致。".to_string(),
        };
    }

    // Anti-overwrite guard 1: empty / zero-byte device save (e.g. fresh Wine Prefix init) MUST NOT wipe PC history
    if !dev_valid && pc_valid {
        blockers.push(format!(
            "防覆盖拦截：手机端 ({}) 存档为空或全 0 字节，禁止覆盖电脑端既有冷备存档（{}）。",
            device.label,
            format_bytes(desktop.non_zero_bytes)
        ));
        return BidirectionalSyncPlan {
            decision: SyncDecision::PushDesktopToDevice,
            blockers,
            warnings,
            reason: "检测到设备端初始空目录/损坏存档，建议从电脑冷备推回设备。".to_string(),
        };
    }

    // Anti-overwrite guard 2: unclean previous exit on device
    if !device.clean_exit {
        blockers.push(format!(
            "防覆盖拦截：设备端 ({}) 上次未正常退出（无 06_CLEAN_EXIT 标记），可能存在写入截断。",
            device.label
        ));
        return BidirectionalSyncPlan {
            decision: SyncDecision::ConflictRequiresResolution,
            blockers,
            warnings,
            reason: "设备端未正常退出，已转入人工冲突裁决队列。".to_string(),
        };
    }

    // Anti-overwrite guard 3: drastic shrinkage guard
    if pc_valid && desktop.non_zero_bytes > 4096 && device.non_zero_bytes * 100 < desktop.non_zero_bytes * 35 {
        blockers.push(format!(
            "体积异常缩小拦截：电脑端 {} -> 设备端 {}，疑似空档覆盖风险。",
            format_bytes(desktop.non_zero_bytes),
            format_bytes(device.non_zero_bytes)
        ));
        return BidirectionalSyncPlan {
            decision: SyncDecision::ConflictRequiresResolution,
            blockers,
            warnings,
            reason: "设备存档体积异常缩水，需要人工确认冲突裁决。".to_string(),
        };
    }

    if dev_valid && !pc_valid {
        return BidirectionalSyncPlan {
            decision: SyncDecision::PullDeviceToDesktop,
            blockers,
            warnings,
            reason: "电脑冷备为空而设备存档健康，可安全拉取备份至电脑。".to_string(),
        };
    }

    // Both endpoints have valid different trees: check 3-way anchor if available
    if let Some(base) = last_synced_sha256.filter(|s| !s.is_empty()) {
        if desktop.tree_sha256 == base && device.tree_sha256 != base {
            return BidirectionalSyncPlan {
                decision: SyncDecision::PullDeviceToDesktop,
                blockers,
                warnings,
                reason: "仅手机端自上次同步后产生新进度，可安全拉取冷备至电脑。".to_string(),
            };
        }
        if device.tree_sha256 == base && desktop.tree_sha256 != base {
            return BidirectionalSyncPlan {
                decision: SyncDecision::PushDesktopToDevice,
                blockers,
                warnings,
                reason: "仅电脑端自上次同步后更新，可推送至设备。".to_string(),
            };
        }
    }

    if device.latest_mtime_unix > 0 && desktop.latest_mtime_unix > 0 {
        warnings.push("双端存档均已发生变更且哈希不一致，需保留快照并选择保留哪一侧。".to_string());
    }
    BidirectionalSyncPlan {
        decision: SyncDecision::ConflictRequiresResolution,
        blockers,
        warnings,
        reason: "双端存在独立变更或缺少同步基线，请手动裁决保留方向（已保留本地快照）。".to_string(),
    }
}

/// Deterministic Windows hardware fingerprint derived from `(device_salt, app_id)` so
/// legitimate Denuvo offline activation tokens stay valid across container upgrades (5/24h quota).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowsHwFingerprint {
    pub machine_guid: String,
    pub product_id: String,
    pub current_build_number: String,
    pub computer_name: String,
    pub volume_serial: String,
}

pub fn derive_windows_hw_fingerprint(device_salt: &str, app_id: &str) -> WindowsHwFingerprint {
    let mut h = Sha256::new();
    h.update(b"machbox-denuvo-hwfp-v1:");
    h.update(device_salt.as_bytes());
    h.update(b":");
    h.update(app_id.as_bytes());
    let d = h.finalize();
    let machine_guid = format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-4{:01x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        d[0], d[1], d[2], d[3],
        d[4], d[5],
        d[6] & 0x0f, d[7],
        (d[8] & 0x3f) | 0x80, d[9],
        d[10], d[11], d[12], d[13], d[14], d[15],
    );
    let product_id = format!("00330-80000-00000-AA{:02X}{:02X}", d[16], d[17]);
    let volume_serial = format!("{:02X}{:02X}{:02X}{:02X}", d[18], d[19], d[20], d[21]);
    WindowsHwFingerprint {
        machine_guid,
        product_id,
        current_build_number: "19045".to_string(),
        computer_name: "MACHBOX-WIN10".to_string(),
        volume_serial,
    }
}

/// Backs up Denuvo offline activation token files + `.machbox_hw_fingerprint.json` from a Wine prefix.
pub fn backup_denuvo_tokens(prefix_root: &Path, vault_token_dir: &Path) -> std::io::Result<usize> {
    let _ = fs::create_dir_all(vault_token_dir);
    let mut copied = 0usize;
    let rel_targets = [
        ".machbox_hw_fingerprint.json",
        "drive_c/.windows-serial",
        "drive_c/ProgramData",
        "drive_c/Program Files (x86)/Steam/userdata",
        "drive_c/users/mobile/AppData/Local/Denuvo",
        "drive_c/users/mythic/AppData/Local/Denuvo",
    ];
    for rel in rel_targets {
        let src = prefix_root.join(rel);
        if !src.exists() {
            continue;
        }
        if src.is_file() {
            let dst = vault_token_dir.join(rel);
            if let Some(p) = dst.parent() {
                fs::create_dir_all(p)?;
            }
            fs::copy(&src, &dst)?;
            copied += 1;
        } else if src.is_dir() {
            for ent in WalkDir::new(&src).max_depth(4).into_iter().filter_map(Result::ok) {
                if !ent.file_type().is_file() {
                    continue;
                }
                if ent.metadata().map(|m| m.len() > 4 * 1024 * 1024).unwrap_or(true) {
                    continue;
                }
                let sub = ent.path().strip_prefix(prefix_root).unwrap_or(ent.path());
                let dst = vault_token_dir.join(sub);
                if let Some(p) = dst.parent() {
                    fs::create_dir_all(p)?;
                }
                fs::copy(ent.path(), &dst)?;
                copied += 1;
            }
        }
    }
    Ok(copied)
}

/// Restores backed-up Denuvo tokens into a fresh/missing Wine prefix (never overwrites non-empty active files).
pub fn restore_denuvo_tokens_if_missing(vault_token_dir: &Path, prefix_root: &Path) -> std::io::Result<usize> {
    if !vault_token_dir.is_dir() {
        return Ok(0);
    }
    let mut restored = 0usize;
    for ent in WalkDir::new(vault_token_dir).into_iter().filter_map(Result::ok) {
        if !ent.file_type().is_file() {
            continue;
        }
        let sub = ent.path().strip_prefix(vault_token_dir).unwrap_or(ent.path());
        let dst = prefix_root.join(sub);
        let already_non_empty = dst.metadata().map(|m| m.len() > 0).unwrap_or(false);
        if already_non_empty {
            continue;
        }
        if let Some(p) = dst.parent() {
            fs::create_dir_all(p)?;
        }
        fs::copy(ent.path(), &dst)?;
        restored += 1;
    }
    Ok(restored)
}

#[cfg(test)]
mod denuvo_vault_tests {
    use super::*;

    #[test]
    fn hw_fingerprint_is_deterministic_and_scoped() {
        let a1 = derive_windows_hw_fingerprint("device-xyz", "2106840");
        let a2 = derive_windows_hw_fingerprint("device-xyz", "2106840");
        let b = derive_windows_hw_fingerprint("device-xyz", "646570");
        assert_eq!(a1, a2);
        assert_ne!(a1.machine_guid, b.machine_guid);
        assert_eq!(a1.machine_guid.len(), 36);
        assert_eq!(a1.volume_serial.len(), 8);
        assert_eq!(a1.current_build_number, "19045");
    }

    #[test]
    fn denuvo_token_vault_roundtrip_does_not_overwrite_newer_file() {
        let tmp = std::env::temp_dir().join(format!("mb_denuvo_vault_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let src = tmp.join("prefix1");
        let vault = tmp.join("vault");
        let dst = tmp.join("prefix2");
        fs::create_dir_all(src.join("drive_c/ProgramData/Steam")).unwrap();
        fs::write(src.join(".machbox_hw_fingerprint.json"), b"{\"machine_guid\":\"abc\"}").unwrap();
        fs::write(src.join("drive_c/ProgramData/Steam/token.dat"), b"TOKEN_V1").unwrap();

        assert_eq!(backup_denuvo_tokens(&src, &vault).unwrap(), 2);
        // Existing non-empty file in dst must NOT be overwritten
        fs::create_dir_all(dst.join("drive_c/ProgramData/Steam")).unwrap();
        fs::write(dst.join("drive_c/ProgramData/Steam/token.dat"), b"TOKEN_V2_NEWER").unwrap();
        assert_eq!(restore_denuvo_tokens_if_missing(&vault, &dst).unwrap(), 1);
        assert_eq!(
            fs::read(dst.join("drive_c/ProgramData/Steam/token.dat")).unwrap(),
            b"TOKEN_V2_NEWER"
        );
        assert!(dst.join(".machbox_hw_fingerprint.json").is_file());
        let _ = fs::remove_dir_all(&tmp);
    }
}

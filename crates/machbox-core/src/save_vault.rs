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
    if fc == 0 {
        return Err("存档目录为空，拒绝创建空快照".to_string());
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

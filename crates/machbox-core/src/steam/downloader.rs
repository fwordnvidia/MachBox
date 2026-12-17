//! Streaming CDN Depot Downloader with bounded memory (`<= 32 MB`),
//! cross-platform `pwrite` in-place assembly, UTF-8 NFC + Zip-Slip path sanitization,
//! atomic resume state (`.machbox_dl_state.json`), and instant cooperative cancellation.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use tokio::sync::Semaphore;
use tokio::task::JoinSet;
use unicode_normalization::UnicodeNormalization;

use super::cm::{CdnServer, CdnTransport, SteamBackend};
use super::crypto::decrypt_decompress_and_verify_chunk;
use super::manifest::DepotManifest;
use super::SteamError;

pub const DEFAULT_MAX_CONCURRENCY: usize = 6;
pub const MAX_WRITE_FDS: usize = 8;
pub const MAX_OPEN_WRITE_FDS: usize = 32;
pub const HARD_FD_POOL_LIMIT: usize = 64;
pub const MAX_INFLIGHT_MEMORY_BYTES: usize = 32 * 1024 * 1024;
pub const DEFAULT_MAX_CDN_RETRIES: usize = 3;
pub const RESUME_STATE_FILE: &str = ".machbox_dl_state.json";
pub const INSTALL_RECEIPT_FILE: &str = "install_receipt.json";

static JSON_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

struct FdPoolEntry {
    file: Arc<File>,
    last_used: u64,
}

/// Global bounded LRU pool of open writable file handles (`<= 64`, default `32`).
/// Ensures parallel chunk assembly across thousands of small files never hits `EMFILE (os error 24)`.
pub struct BoundedFdPool {
    cap: usize,
    tick: AtomicU64,
    peak_open: AtomicU64,
    entries: Mutex<HashMap<PathBuf, FdPoolEntry>>,
}

impl BoundedFdPool {
    pub fn new(capacity: usize) -> Self {
        Self {
            cap: capacity.clamp(1, HARD_FD_POOL_LIMIT),
            tick: AtomicU64::new(1),
            peak_open: AtomicU64::new(0),
            entries: Mutex::new(HashMap::new()),
        }
    }

    pub fn open_count(&self) -> usize {
        self.entries.lock().map(|g| g.len()).unwrap_or(0)
    }

    pub fn peak_open_count(&self) -> usize {
        self.peak_open.load(Ordering::Relaxed) as usize
    }

    pub fn get_or_open(&self, path: &Path) -> Result<Arc<File>, SteamError> {
        let now_tick = self.tick.fetch_add(1, Ordering::Relaxed);
        if let Ok(mut guard) = self.entries.lock() {
            if let Some(ent) = guard.get_mut(path) {
                ent.last_used = now_tick;
                return Ok(Arc::clone(&ent.file));
            }
        }

        if let Ok(meta) = fs::metadata(path) {
            let mut perms = meta.permissions();
            if perms.readonly() {
                perms.set_readonly(false);
                let _ = fs::set_permissions(path, perms);
            }
        }
        let file = Arc::new(OpenOptions::new().create(true).write(true).open(path)?);

        let mut guard = self
            .entries
            .lock()
            .map_err(|_| SteamError::Io("fd pool lock poisoned".to_string()))?;
        while guard.len() >= self.cap {
            if let Some(lru_key) = guard
                .iter()
                .min_by_key(|(_, v)| v.last_used)
                .map(|(k, _)| k.clone())
            {
                guard.remove(&lru_key);
            } else {
                break;
            }
        }
        guard.insert(
            path.to_path_buf(),
            FdPoolEntry {
                file: Arc::clone(&file),
                last_used: now_tick,
            },
        );
        let cur_len = guard.len() as u64;
        self.peak_open.fetch_max(cur_len, Ordering::Relaxed);
        Ok(file)
    }

    pub fn clear(&self) {
        if let Ok(mut guard) = self.entries.lock() {
            guard.clear();
        }
    }
}

/// Tuning configuration for streaming depot downloads.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DownloadConfig {
    pub max_concurrency: usize,
    pub max_inflight_bytes: usize,
    pub max_cdn_retries: usize,
    pub base_backoff_ms: u64,
}

impl Default for DownloadConfig {
    fn default() -> Self {
        Self {
            max_concurrency: DEFAULT_MAX_CONCURRENCY,
            max_inflight_bytes: MAX_INFLIGHT_MEMORY_BYTES,
            max_cdn_retries: DEFAULT_MAX_CDN_RETRIES,
            base_backoff_ms: 200,
        }
    }
}

/// Atomic resume state persisted to `.machbox_dl_state.json`.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct DownloadResumeState {
    pub depot_id: u32,
    pub manifest_id: u64,
    pub total_chunks: usize,
    pub total_bytes: u64,
    pub completed_chunks: HashSet<String>,
}

/// Completion receipt written to `install_receipt.json` after all chunks verify & flush.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InstallReceipt {
    pub app_id: u32,
    pub depot_id: u32,
    pub manifest_id: u64,
    pub files_written: usize,
    pub chunks_downloaded: usize,
    pub chunks_skipped_resume: usize,
    pub bytes_written: u64,
    pub completed_at_unix: u64,
}

/// Normalizes a manifest path to UTF-8 NFC and rejects any Zip-Slip / traversal / absolute components.
pub fn sanitize_manifest_path(dest_root: &Path, raw_rel: &str) -> Result<PathBuf, SteamError> {
    if raw_rel.contains('\0') {
        return Err(SteamError::ZipSlip("NUL byte in manifest path".to_string()));
    }
    let normalized = raw_rel.replace('\\', "/");
    if normalized.starts_with('/') || normalized.starts_with('\\') {
        return Err(SteamError::ZipSlip(format!(
            "absolute manifest path rejected: {raw_rel}"
        )));
    }
    // Reject Windows drive prefix like `C:...`
    if normalized.len() >= 2 && normalized.as_bytes()[0].is_ascii_alphabetic() && normalized.as_bytes()[1] == b':' {
        return Err(SteamError::ZipSlip(format!(
            "drive-prefixed path rejected: {raw_rel}"
        )));
    }

    let rel_path = Path::new(&normalized);
    let mut out = dest_root.to_path_buf();
    let mut has_component = false;
    for comp in rel_path.components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg
                    .to_str()
                    .ok_or_else(|| SteamError::InvalidInput("non-UTF8 manifest segment".to_string()))?;
                if s.is_empty() {
                    continue;
                }
                let nfc: String = s.nfc().collect();
                if nfc == "." || nfc == ".." {
                    return Err(SteamError::ZipSlip(format!(
                        "traversal segment rejected: {raw_rel}"
                    )));
                }
                out.push(&nfc);
                has_component = true;
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(SteamError::ZipSlip(format!(
                    "path traversal rejected: {raw_rel}"
                )));
            }
        }
    }

    if !has_component {
        return Err(SteamError::ZipSlip(format!(
            "empty normalized manifest path: {raw_rel}"
        )));
    }
    Ok(out)
}

fn validate_symlink_target_within_root(
    dest_root: &Path,
    link_path: &Path,
    link_target: &str,
) -> Result<(), SteamError> {
    if link_target.is_empty() || link_target.contains('\0') {
        return Err(SteamError::ZipSlip(format!(
            "empty or NUL symlink target rejected: {link_target}"
        )));
    }
    let norm = link_target.replace('\\', "/");
    if norm.starts_with('/') || (norm.len() >= 2 && norm.as_bytes()[0].is_ascii_alphabetic() && norm.as_bytes()[1] == b':') {
        return Err(SteamError::ZipSlip(format!(
            "absolute/drive symlink target rejected: {link_target}"
        )));
    }
    let rel_parent = link_path
        .parent()
        .and_then(|p| p.strip_prefix(dest_root).ok())
        .ok_or_else(|| SteamError::ZipSlip("symlink outside output root".to_string()))?;
    let mut stack: Vec<String> = rel_parent
        .components()
        .filter_map(|c| match c {
            Component::Normal(s) => s.to_str().map(|x| x.to_string()),
            _ => None,
        })
        .collect();
    for seg in norm.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            if stack.pop().is_none() {
                return Err(SteamError::ZipSlip(format!(
                    "symlink traversal escapes depot root: {link_target}"
                )));
            }
        } else {
            stack.push(seg.to_string());
        }
    }
    Ok(())
}

/// Writes `data` directly at `offset` in `file` without changing its seek cursor or staging temp files.
pub fn write_all_at_offset(file: &File, offset: u64, data: &[u8]) -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::FileExt;
        file.write_all_at(data, offset)
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::FileExt;
        let mut written = 0usize;
        while written < data.len() {
            let n = file.seek_write(&data[written..], offset + written as u64)?;
            if n == 0 {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::WriteZero,
                    "seek_write wrote 0 bytes",
                ));
            }
            written += n;
        }
        Ok(())
    }
    #[cfg(not(any(unix, windows)))]
    {
        compile_error!("pwrite requires unix or windows FileExt");
    }
}

fn atomic_write_json<T: Serialize>(path: &Path, val: &T) -> Result<(), SteamError> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let seq = JSON_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp = path.with_extension(format!("json.tmp.{seq}"));
    let json = serde_json::to_vec_pretty(val)
        .map_err(|e| SteamError::Io(format!("serialize {}: {e}", path.display())))?;
    {
        let mut f = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(&tmp)?;
        std::io::Write::write_all(&mut f, &json)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, path)?;
    Ok(())
}

struct ChunkWorkItem {
    chunk_key: String,
    file_index: usize,
    offset: u64,
    sha_hex: String,
    crc_adler32: u32,
    cb_original: u32,
    cb_compressed: u32,
}

/// Streams, decrypts, verifies, and `pwrite`-assembles a complete `DepotManifest` directly into `output_dir`.
pub async fn download_depot_manifest<F>(
    app_id: u32,
    manifest: &DepotManifest,
    depot_key: &[u8; 32],
    servers: &[CdnServer],
    cdn: Arc<dyn CdnTransport>,
    output_dir: &Path,
    cancel: Arc<AtomicBool>,
    config: DownloadConfig,
    on_progress: F,
) -> Result<InstallReceipt, SteamError>
where
    F: Fn(u64, u64) + Send + Sync + 'static,
{
    download_depot_manifest_with_backend(
        app_id,
        manifest,
        depot_key,
        servers,
        cdn,
        None,
        output_dir,
        cancel,
        config,
        on_progress,
    )
    .await
}

/// Streaming depot downloader with optional `SteamBackend` for live CDN Auth Token refresh on 401/403 expiry.
pub async fn download_depot_manifest_with_backend<F>(
    app_id: u32,
    manifest: &DepotManifest,
    depot_key: &[u8; 32],
    servers: &[CdnServer],
    cdn: Arc<dyn CdnTransport>,
    token_backend: Option<Arc<dyn SteamBackend>>,
    output_dir: &Path,
    cancel: Arc<AtomicBool>,
    config: DownloadConfig,
    on_progress: F,
) -> Result<InstallReceipt, SteamError>
where
    F: Fn(u64, u64) + Send + Sync + 'static,
{
    if servers.is_empty() {
        return Err(SteamError::Network(
            "cannot download depot with 0 CDN servers".to_string(),
        ));
    }
    if cancel.load(Ordering::SeqCst) {
        return Err(SteamError::Cancelled);
    }

    fs::create_dir_all(output_dir)?;

    let concurrency = config.max_concurrency.clamp(1, 8);
    let max_mem = config.max_inflight_bytes.max(2 * 1024 * 1024);
    let state_path = output_dir.join(RESUME_STATE_FILE);

    // Load resume bitmap if depot/manifest matches
    let mut resume_state = if state_path.exists() {
        fs::read(&state_path)
            .ok()
            .and_then(|b| serde_json::from_slice::<DownloadResumeState>(&b).ok())
            .filter(|s| s.depot_id == manifest.depot_id && s.manifest_id == manifest.manifest_id)
            .unwrap_or_else(|| DownloadResumeState {
                depot_id: manifest.depot_id,
                manifest_id: manifest.manifest_id,
                ..Default::default()
            })
    } else {
        DownloadResumeState {
            depot_id: manifest.depot_id,
            manifest_id: manifest.manifest_id,
            ..Default::default()
        }
    };

    // Sanitize all paths FIRST (fails fast on Zip-Slip before creating anything)
    let mut target_paths = Vec::with_capacity(manifest.files.len());
    for mf in &manifest.files {
        let p = sanitize_manifest_path(output_dir, &mf.filename)?;
        target_paths.push(p);
    }

    // Create directories and pre-allocate target files WITHOUT holding file descriptors open.
    // Holding one open FD per manifest entry exhausts iOS RLIMIT_NOFILE (256) -> EMFILE (os error 24).
    let mut file_paths: Vec<Option<PathBuf>> = Vec::with_capacity(manifest.files.len());
    let mut work_items: Vec<ChunkWorkItem> = Vec::new();
    let mut total_bytes: u64 = 0;

    for (file_idx, mf) in manifest.files.iter().enumerate() {
        let dst = &target_paths[file_idx];
        if mf.is_directory {
            fs::create_dir_all(dst)?;
            file_paths.push(None);
            continue;
        }
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)?;
        }
        if mf.is_symlink {
            validate_symlink_target_within_root(output_dir, dst, &mf.linktarget)?;
            #[cfg(unix)]
            {
                let _ = fs::remove_file(dst);
                let _ = std::os::unix::fs::symlink(&mf.linktarget, dst);
            }
            file_paths.push(None);
            continue;
        }

        if let Ok(meta) = fs::symlink_metadata(dst) {
            if meta.file_type().is_symlink() {
                let _ = fs::remove_file(dst);
            } else {
                let mut p = meta.permissions();
                if p.readonly() {
                    p.set_readonly(false);
                    let _ = fs::set_permissions(dst, p);
                }
            }
        }

        let need_resize = match fs::metadata(dst) {
            Ok(meta) => meta.len() != mf.size,
            Err(_) => true,
        };
        if need_resize {
            let file = OpenOptions::new()
                .create(true)
                .write(true)
                .open(dst)?;
            file.set_len(mf.size)?;
            drop(file);
        }
        file_paths.push(Some(dst.clone()));

        for (c_idx, chunk) in mf.chunks.iter().enumerate() {
            total_bytes = total_bytes.saturating_add(chunk.cb_original as u64);
            work_items.push(ChunkWorkItem {
                chunk_key: format!("{file_idx}:{c_idx}:{}", chunk.sha_hex),
                file_index: file_idx,
                offset: chunk.offset,
                sha_hex: chunk.sha_hex.clone(),
                crc_adler32: chunk.crc_adler32,
                cb_original: chunk.cb_original,
                cb_compressed: chunk.cb_compressed,
            });
        }
    }

    resume_state.total_chunks = work_items.len();
    resume_state.total_bytes = total_bytes;

    // Account for chunks already completed in previous interrupted run
    let mut pending_items = Vec::new();
    let mut already_done_bytes: u64 = 0;
    let mut skipped_count: usize = 0;
    for item in work_items {
        if resume_state.completed_chunks.contains(&item.chunk_key) {
            already_done_bytes = already_done_bytes.saturating_add(item.cb_original as u64);
            skipped_count += 1;
        } else {
            pending_items.push(item);
        }
    }

    let downloaded_counter = Arc::new(AtomicU64::new(already_done_bytes));
    let on_progress = Arc::new(on_progress);
    on_progress(already_done_bytes, total_bytes);

    let shared_state = Arc::new(Mutex::new(resume_state));
    let worker_sem = Arc::new(Semaphore::new(concurrency));
    let write_fd_sem = Arc::new(Semaphore::new(MAX_WRITE_FDS));
    let fd_pool = Arc::new(BoundedFdPool::new(MAX_OPEN_WRITE_FDS));
    let mem_sem = Arc::new(Semaphore::new(max_mem));
    let server_list = Arc::new(servers.to_vec());
    let server_penalties = Arc::new(std::sync::Mutex::new(vec![0u32; servers.len()]));
    let depot_id = manifest.depot_id;
    let key = *depot_key;
    let max_retries = config.max_cdn_retries.max(1);

    let mut join_set: JoinSet<Result<String, SteamError>> = JoinSet::new();
    let mut newly_downloaded: usize = 0;

    for (seq, item) in pending_items.into_iter().enumerate() {
        if cancel.load(Ordering::SeqCst) {
            break;
        }
        let target_path = file_paths[item.file_index]
            .as_ref()
            .expect("non-directory chunk must have target path")
            .clone();

        // Acquire worker slot & bounded memory budget (clamped to <= max_mem)
        let worker_permit = worker_sem
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| SteamError::Cancelled)?;
        let est_mem = ((item.cb_compressed as usize)
            .saturating_add(item.cb_original as usize))
        .clamp(1, max_mem);
        let mem_permit = mem_sem
            .clone()
            .acquire_many_owned(est_mem as u32)
            .await
            .map_err(|_| SteamError::Cancelled)?;

        let cdn = cdn.clone();
        let token_backend = token_backend.clone();
        let servers = server_list.clone();
        let server_penalties = server_penalties.clone();
        let cancel = cancel.clone();
        let shared_state = shared_state.clone();
        let downloaded_counter = downloaded_counter.clone();
        let on_progress = on_progress.clone();
        let state_path_clone = state_path.clone();
        let write_fd_sem = write_fd_sem.clone();
        let fd_pool = fd_pool.clone();
        let base_backoff_ms = config.base_backoff_ms;

        join_set.spawn(async move {
            let _wp = worker_permit;
            let _mp = mem_permit;

            let mut last_err = SteamError::Network("chunk retries exhausted".to_string());
            let mut plain_chunk: Option<Vec<u8>> = None;
            let mut prev_srv_idx: Option<usize> = None;

            for attempt in 0..max_retries {
                if cancel.load(Ordering::SeqCst) {
                    return Err(SteamError::Cancelled);
                }
                let srv_idx = {
                    let n = servers.len();
                    let start = (seq + attempt) % n;
                    if let Ok(penalties) = server_penalties.lock() {
                        (0..n)
                            .filter(|&offset| Some((start + offset) % n) != prev_srv_idx || n == 1)
                            .min_by_key(|&offset| {
                                let idx = (start + offset) % n;
                                (penalties[idx], offset)
                            })
                            .map(|offset| (start + offset) % n)
                            .unwrap_or(start)
                    } else {
                        start
                    }
                };
                prev_srv_idx = Some(srv_idx);
                let srv = &servers[srv_idx];
                match cdn
                    .fetch_chunk(srv, depot_id, &item.sha_hex, &cancel)
                    .await
                {
                    Ok(enc) => {
                        match decrypt_decompress_and_verify_chunk(
                            &enc,
                            &key,
                            item.cb_original,
                            item.crc_adler32,
                        ) {
                            Ok(plain) => {
                                if let Ok(mut penalties) = server_penalties.lock() {
                                    penalties[srv_idx] = 0;
                                }
                                plain_chunk = Some(plain);
                                break;
                            }
                            Err(e) => {
                                if let Ok(mut penalties) = server_penalties.lock() {
                                    penalties[srv_idx] = penalties[srv_idx].saturating_add(1);
                                }
                                last_err = e;
                            }
                        }
                    }
                    Err(SteamError::Cancelled) => return Err(SteamError::Cancelled),
                    Err(SteamError::AuthRequired(e)) => {
                        if let Ok(mut penalties) = server_penalties.lock() {
                            penalties[srv_idx] = penalties[srv_idx].saturating_add(1);
                        }
                        cdn.clear_auth_token(depot_id, &srv.host);
                        if let Some(ref bk) = token_backend {
                            bk.invalidate_cdn_auth_token(depot_id, &srv.host);
                            if let Ok(Some(fresh_tok)) = bk.fetch_cdn_auth_token(app_id, depot_id, &srv.host).await {
                                cdn.register_auth_token(depot_id, &srv.host, &fresh_tok);
                            }
                        }
                        last_err = SteamError::Network(e);
                    }
                    Err(e) => {
                        if let Ok(mut penalties) = server_penalties.lock() {
                            penalties[srv_idx] = penalties[srv_idx].saturating_add(2);
                        }
                        last_err = e;
                    }
                }

                let should_sleep = attempt + 1 < max_retries
                    && base_backoff_ms > 0
                    && (servers.len() <= 1 || attempt + 1 >= servers.len());
                if should_sleep {
                    let wait = base_backoff_ms.saturating_mul(1u64 << attempt.min(5));
                    tokio::time::sleep(Duration::from_millis(wait)).await;
                }
            }

            let data = plain_chunk.ok_or(last_err)?;
            let offset = item.offset;
            // Bounded LRU FD pool write path: <= MAX_OPEN_WRITE_FDS open handles globally -> pwrite.
            let write_permit = write_fd_sem
                .acquire_owned()
                .await
                .map_err(|_| SteamError::Cancelled)?;
            let cancel_wr = cancel.clone();
            tokio::task::spawn_blocking(move || -> Result<(), SteamError> {
                let _fd_guard = write_permit;
                if cancel_wr.load(Ordering::SeqCst) {
                    return Err(SteamError::Cancelled);
                }
                let file = fd_pool.get_or_open(&target_path)?;
                write_all_at_offset(&file, offset, &data)?;
                Ok(())
            })
            .await
            .map_err(|e| SteamError::Io(format!("pwrite join error: {e}")))??;

            // Record completed chunk in bitmap & flush periodically without holding lock across fsync
            let snapshot_to_flush = {
                let mut guard = shared_state
                    .lock()
                    .map_err(|_| SteamError::Io("state lock poisoned".to_string()))?;
                guard.completed_chunks.insert(item.chunk_key.clone());
                if guard.completed_chunks.len() % 16 == 0 {
                    Some(guard.clone())
                } else {
                    None
                }
            };
            if let Some(snap) = snapshot_to_flush {
                let _ = atomic_write_json(&state_path_clone, &snap);
            }

            let done = downloaded_counter
                .fetch_add(item.cb_original as u64, Ordering::SeqCst)
                .saturating_add(item.cb_original as u64);
            on_progress(done.min(total_bytes), total_bytes);
            Ok(item.chunk_key)
        });
    }

    let mut first_error: Option<SteamError> = None;
    while let Some(res) = join_set.join_next().await {
        match res {
            Ok(Ok(_)) => {
                newly_downloaded += 1;
            }
            Ok(Err(e)) => {
                if first_error.is_none() {
                    first_error = Some(e);
                }
                join_set.abort_all();
                break;
            }
            Err(join_err) => {
                if !join_err.is_cancelled() && first_error.is_none() {
                    first_error = Some(SteamError::Io(format!("worker panicked: {join_err}")));
                }
            }
        }
    }
    // Drain all remaining worker tasks cleanly and close pooled write FDs before returning.
    join_set.abort_all();
    while join_set.join_next().await.is_some() {}
    fd_pool.clear();

    if cancel.load(Ordering::SeqCst) {
        if let Ok(guard) = shared_state.lock() {
            atomic_write_json(&state_path, &*guard)?;
        }
        return Err(SteamError::Cancelled);
    }

    if let Some(err) = first_error {
        if let Ok(guard) = shared_state.lock() {
            let _ = atomic_write_json(&state_path, &*guard);
        }
        return Err(err);
    }

    // Apply executable mode bits on Unix targets
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for (idx, mf) in manifest.files.iter().enumerate() {
            if !mf.is_directory
                && !mf.is_symlink
                && (mf.is_executable || mf.filename.contains(".app/Contents/MacOS/"))
            {
                if let Ok(meta) = fs::metadata(&target_paths[idx]) {
                    let mut perms = meta.permissions();
                    perms.set_mode(perms.mode() | 0o755);
                    let _ = fs::set_permissions(&target_paths[idx], perms);
                }
            }
        }
    }

    // Clean up resume state and emit install_receipt.json
    let _ = fs::remove_file(&state_path);
    let _ = fs::remove_file(state_path.with_extension("json.tmp"));

    let completed_at_unix = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let files_written = manifest
        .files
        .iter()
        .filter(|f| !f.is_directory && !f.is_symlink)
        .count();
    let receipt = InstallReceipt {
        app_id,
        depot_id: manifest.depot_id,
        manifest_id: manifest.manifest_id,
        files_written,
        chunks_downloaded: newly_downloaded,
        chunks_skipped_resume: skipped_count,
        bytes_written: total_bytes,
        completed_at_unix,
    };
    atomic_write_json(&output_dir.join(INSTALL_RECEIPT_FILE), &receipt)?;

    Ok(receipt)
}

/// Convenience summary of currently cached resume state in `output_dir`.
pub fn load_resume_state(output_dir: &Path) -> Option<DownloadResumeState> {
    let p = output_dir.join(RESUME_STATE_FILE);
    fs::read(p)
        .ok()
        .and_then(|b| serde_json::from_slice::<DownloadResumeState>(&b).ok())
}

/// Checks if a given `open_files` map has leftover `.chunk`/`.zip` files (used in verification).
pub fn list_leftover_temp_files(root: &Path) -> HashMap<String, u64> {
    let mut found = HashMap::new();
    for entry in walkdir::WalkDir::new(root).into_iter().flatten() {
        if entry.file_type().is_file() {
            let name = entry.file_name().to_string_lossy();
            if name.ends_with(".chunk") || name.ends_with(".tmp") {
                found.insert(
                    entry.path().to_string_lossy().into_owned(),
                    entry.metadata().map(|m| m.len()).unwrap_or(0),
                );
            }
        }
    }
    found
}

//! Streaming ZIP64 packing and extraction with East Asian encoding detection,
//! UTF-8 NFC normalization (for iOS APFS compatibility), and Zip-Slip defense.

use std::fmt;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};
use unicode_normalization::UnicodeNormalization;
use walkdir::WalkDir;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ArchiveError {
    ZipSlip(String),
    Io(String),
    InvalidArchive(String),
}

impl fmt::Display for ArchiveError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ArchiveError::ZipSlip(p) => write!(f, "Zip-Slip path traversal rejected: {p}"),
            ArchiveError::Io(msg) => write!(f, "Archive I/O error: {msg}"),
            ArchiveError::InvalidArchive(msg) => write!(f, "Invalid archive: {msg}"),
        }
    }
}

impl std::error::Error for ArchiveError {}

impl From<ArchiveError> for String {
    fn from(err: ArchiveError) -> Self {
        err.to_string()
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExtractStats {
    pub files_extracted: usize,
    pub dirs_created: usize,
    pub total_bytes: u64,
}

/// Decodes raw ZIP entry filename bytes into a UTF-8 NFC-normalized string.
/// Automatically detects CP932 (Shift-JIS), GB18030, and Windows-1252 when the
/// entry is not valid UTF-8.
pub fn decode_zip_entry_name_utf8_nfc(raw: &[u8], is_utf8_flag: bool) -> String {
    let decoded = if is_utf8_flag {
        String::from_utf8_lossy(raw).into_owned()
    } else if let Ok(s) = std::str::from_utf8(raw) {
        s.to_string()
    } else {
        let mut det = chardetng::EncodingDetector::new();
        det.feed(raw, true);
        let guessed = det.guess(None, true);

        let candidates: [&'static encoding_rs::Encoding; 4] = [
            guessed,
            encoding_rs::SHIFT_JIS,
            encoding_rs::GB18030,
            encoding_rs::WINDOWS_1252,
        ];
        let mut chosen: Option<String> = None;
        for enc in candidates {
            if enc == encoding_rs::UTF_8 {
                continue;
            }
            let (cow, _, had_errors) = enc.decode(raw);
            if !had_errors {
                chosen = Some(cow.into_owned());
                break;
            }
        }
        chosen.unwrap_or_else(|| {
            let (cow, _, _) = guessed.decode(raw);
            cow.into_owned()
        })
    };

    decoded.nfc().collect::<String>()
}

/// Validates and normalizes an archive-relative path, rejecting absolute paths,
/// Windows drive prefixes, NUL bytes, and `..` traversal components.
pub fn sanitize_archive_rel_path(decoded: &str) -> Result<PathBuf, ArchiveError> {
    if decoded.contains('\0') {
        return Err(ArchiveError::ZipSlip(decoded.to_string()));
    }
    let normalized = decoded.replace('\\', "/");
    let trimmed = normalized.trim_end_matches('/');
    if trimmed.is_empty() {
        return Err(ArchiveError::ZipSlip("<empty>".to_string()));
    }
    if trimmed.starts_with('/') {
        return Err(ArchiveError::ZipSlip(decoded.to_string()));
    }
    let bytes = trimmed.as_bytes();
    if bytes.len() >= 2 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
        return Err(ArchiveError::ZipSlip(decoded.to_string()));
    }

    let mut clean = PathBuf::new();
    for comp in Path::new(trimmed).components() {
        match comp {
            Component::Normal(seg) => {
                let s = seg.to_string_lossy();
                if s == ".." {
                    return Err(ArchiveError::ZipSlip(decoded.to_string()));
                }
                clean.push(seg);
            }
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(ArchiveError::ZipSlip(decoded.to_string()));
            }
        }
    }

    if clean.as_os_str().is_empty() {
        return Err(ArchiveError::ZipSlip(decoded.to_string()));
    }
    Ok(clean)
}

/// Streams a ZIP/ZIP64 archive to `dest_dir`, decoding legacy East Asian filenames
/// to UTF-8 NFC and rejecting any Zip-Slip traversal before writing to disk.
pub fn extract_zip_utf8_nfc(
    zip_path: &Path,
    dest_dir: &Path,
    mut on_progress: Option<&mut dyn FnMut(u64, u64)>,
) -> Result<ExtractStats, ArchiveError> {
    let f = File::open(zip_path)
        .map_err(|e| ArchiveError::Io(format!("open zip {}: {e}", zip_path.display())))?;
    let mut zf = ZipArchive::new(f)
        .map_err(|e| ArchiveError::InvalidArchive(format!("bad zip {}: {e}", zip_path.display())))?;

    let count = zf.len();
    let mut entries_meta: Vec<(usize, PathBuf, bool, u64)> = Vec::with_capacity(count);
    let mut total_bytes: u64 = 0;

    for i in 0..count {
        let ent = zf
            .by_index(i)
            .map_err(|e| ArchiveError::InvalidArchive(format!("zip entry {i}: {e}")))?;
        let raw_name = ent.name_raw();
        let utf8_flag = std::str::from_utf8(raw_name).is_ok() && ent.name() == std::str::from_utf8(raw_name).unwrap_or("");
        let decoded = decode_zip_entry_name_utf8_nfc(raw_name, utf8_flag);
        let is_dir = ent.is_dir() || decoded.ends_with('/') || decoded.ends_with('\\');
        if decoded.trim_matches(['/', '\\']).is_empty() {
            continue;
        }
        let rel = sanitize_archive_rel_path(&decoded)?;
        let sz = ent.size();
        if !is_dir {
            total_bytes = total_bytes.saturating_add(sz);
        }
        entries_meta.push((i, rel, is_dir, sz));
    }

    fs::create_dir_all(dest_dir)
        .map_err(|e| ArchiveError::Io(format!("create_dir_all {}: {e}", dest_dir.display())))?;

    let mut stats = ExtractStats::default();
    let mut processed_bytes: u64 = 0;
    let mut buf = vec![0u8; 64 * 1024];

    if let Some(cb) = on_progress.as_deref_mut() {
        cb(0, total_bytes);
    }

    for (idx, rel, is_dir, _sz) in entries_meta {
        let out_path = dest_dir.join(&rel);
        if is_dir {
            fs::create_dir_all(&out_path)
                .map_err(|e| ArchiveError::Io(format!("mkdir {}: {e}", out_path.display())))?;
            stats.dirs_created += 1;
            continue;
        }
        if let Some(par) = out_path.parent() {
            fs::create_dir_all(par)
                .map_err(|e| ArchiveError::Io(format!("mkdir {}: {e}", par.display())))?;
        }
        // Clear read-only permissions or stale symlinks/files on target before overwriting (case-insensitive / repeat unpack).
        if let Ok(meta) = fs::symlink_metadata(&out_path) {
            if meta.file_type().is_symlink() {
                let _ = fs::remove_file(&out_path);
            } else {
                #[cfg(unix)]
                {
                    use std::os::unix::fs::PermissionsExt;
                    let mut p = meta.permissions();
                    if p.mode() & 0o200 == 0 {
                        p.set_mode(p.mode() | 0o600);
                        let _ = fs::set_permissions(&out_path, p);
                    }
                }
                #[cfg(not(unix))]
                {
                    let mut p = meta.permissions();
                    if p.readonly() {
                        p.set_readonly(false);
                        let _ = fs::set_permissions(&out_path, p);
                    }
                }
            }
        }
        let mut ent = zf
            .by_index(idx)
            .map_err(|e| ArchiveError::InvalidArchive(format!("zip entry {idx}: {e}")))?;
        let mut dst = File::create(&out_path)
            .map_err(|e| ArchiveError::Io(format!("create {}: {e}", out_path.display())))?;
        loop {
            let n = ent
                .read(&mut buf)
                .map_err(|e| ArchiveError::InvalidArchive(format!("read zip entry: {e}")))?;
            if n == 0 {
                break;
            }
            dst.write_all(&buf[..n])
                .map_err(|e| ArchiveError::Io(format!("write {}: {e}", out_path.display())))?;
            processed_bytes = processed_bytes.saturating_add(n as u64);
            stats.total_bytes = stats.total_bytes.saturating_add(n as u64);
            if let Some(cb) = on_progress.as_deref_mut() {
                cb(processed_bytes, total_bytes);
            }
        }
        drop(dst);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if let Ok(meta) = fs::metadata(&out_path) {
                let mut p = meta.permissions();
                if p.mode() & 0o600 != 0o600 {
                    p.set_mode(p.mode() | 0o600);
                    let _ = fs::set_permissions(&out_path, p);
                }
            }
        }
        stats.files_extracted += 1;
    }

    if let Some(cb) = on_progress.as_deref_mut() {
        cb(total_bytes, total_bytes);
    }

    Ok(stats)
}

fn is_already_compressed_ext(ext: &str) -> bool {
    matches!(
        ext,
        "png"
            | "jpg"
            | "jpeg"
            | "webp"
            | "gif"
            | "mp4"
            | "mov"
            | "m4v"
            | "webm"
            | "ogg"
            | "mp3"
            | "aac"
            | "m4a"
            | "flac"
            | "bank"
            | "zip"
            | "7z"
            | "gz"
            | "bz2"
            | "xz"
            | "assets"
            | "resource"
            | "pak"
            | "ress"
    )
}

pub fn create_game_zip(
    game_dir: &Path,
    zip_path: &Path,
    progress_cb: &dyn Fn(&str, &str, f32),
) -> Result<PathBuf, String> {
    if let Some(par) = zip_path.parent() {
        if !par.as_os_str().is_empty() {
            fs::create_dir_all(par)
                .map_err(|e| format!("create zip parent {}: {e}", par.display()))?;
        }
    }
    let mut files = Vec::new();
    for ent in WalkDir::new(game_dir).into_iter().flatten() {
        if ent.file_type().is_file() {
            let bn = ent.file_name().to_string_lossy();
            if bn == ".DS_Store" || bn.starts_with("._") {
                continue;
            }
            files.push(ent.path().to_path_buf());
        }
    }
    files.sort();
    let total = files.len().max(1);
    let out_f = File::create(zip_path)
        .map_err(|e| format!("create zip {}: {e}", zip_path.display()))?;
    let mut zf = ZipWriter::new(out_f);
    let mut buf = vec![0u8; 256 * 1024];

    for (idx, full) in files.iter().enumerate() {
        let Ok(rel) = full.strip_prefix(game_dir) else {
            continue;
        };
        let rel_str = rel
            .to_string_lossy()
            .replace('\\', "/")
            .nfc()
            .collect::<String>();
        let ext = full
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_lowercase();
        let comp = if is_already_compressed_ext(&ext) {
            CompressionMethod::Stored
        } else {
            CompressionMethod::Deflated
        };
        let fsize = fs::metadata(full).map(|m| m.len()).unwrap_or(0);
        let opts = SimpleFileOptions::default()
            .compression_method(comp)
            .large_file(fsize >= 0xFFFF_FFFF);
        zf.start_file(&rel_str, opts)
            .map_err(|e| format!("zip start {rel_str}: {e}"))?;
        let mut src = File::open(full).map_err(|e| format!("open {}: {e}", full.display()))?;
        loop {
            let n = src
                .read(&mut buf)
                .map_err(|e| format!("read {}: {e}", full.display()))?;
            if n == 0 {
                break;
            }
            zf.write_all(&buf[..n])
                .map_err(|e| format!("zip write {rel_str}: {e}"))?;
        }
        if idx % 40 == 0 || idx + 1 == files.len() {
            let frac = (idx + 1) as f32 / (total as f32);
            progress_cb(
                "zip",
                &format!("正在压缩游戏包 {}/{total}: {rel_str}", idx + 1),
                0.85 + 0.14 * frac,
            );
        }
    }
    zf.finish().map_err(|e| format!("zip finish: {e}"))?;
    Ok(zip_path.to_path_buf())
}

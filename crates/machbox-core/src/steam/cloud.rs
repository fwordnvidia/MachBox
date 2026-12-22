//! Steam Cloud UFS bidirectional sync engine, `remotecache.vdf` codec, and
//! 3-way SaveVault conflict/safety guardrails (`BOOT_MODE_X86` & `BOOT_MODE_ARM`).

use std::collections::BTreeMap;
use std::fs;
use std::io::{Cursor, Read};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};
use zip::ZipArchive;

use crate::save_vault::{create_snapshot_in_vault, SnapshotMeta};

use super::manifest::{PicsUfsInfo, UfsRootOverride};
use super::proto::{ProtoReader, ProtoWriter};
use super::SteamError;

/// Maximum single Steam Cloud file size accepted by host sync (128 MiB).
pub const MAX_CLOUD_FILE_BYTES: u64 = 128 * 1024 * 1024;
/// Hard ceiling for pre-launch Steam Cloud check timeout (ms).
pub const PRE_LAUNCH_MAX_TIMEOUT_MS: u64 = 3500;

/// Target execution environment for UFS root mapping.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BootArchMode {
    X86Madeira,
    ArmNative,
}

impl BootArchMode {
    pub fn from_mode_str(s: &str) -> Self {
        let lower = s.trim().to_ascii_lowercase();
        if lower.contains("x86") || lower.contains("madeira") || lower == "win" || lower == "windows" {
            BootArchMode::X86Madeira
        } else {
            BootArchMode::ArmNative
        }
    }
}

/// User or automation conflict resolution policy.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CloudConflictPolicy {
    Prompt,
    PreferCloud,
    PreferLocal,
    Skip,
}

impl CloudConflictPolicy {
    pub fn from_str_opt(s: Option<&str>) -> Self {
        match s.map(|v| v.trim().to_ascii_lowercase()).as_deref() {
            Some("prefer_cloud") | Some("cloud") => CloudConflictPolicy::PreferCloud,
            Some("prefer_local") | Some("local") => CloudConflictPolicy::PreferLocal,
            Some("skip") | Some("defer") | Some("none") => CloudConflictPolicy::Skip,
            _ => CloudConflictPolicy::Prompt,
        }
    }

    pub fn from_env() -> Self {
        let val = std::env::var("MC_STEAM_CLOUD_CONFLICT_POLICY").ok();
        Self::from_str_opt(val.as_deref())
    }
}

/// Minimal FIPS 180-4 SHA-1 implementation (zero extra crate dependency).
pub fn sha1_digest(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut msg = Vec::with_capacity(data.len() + 72);
    msg.extend_from_slice(data);
    msg.push(0x80);
    while (msg.len() % 64) != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bit_len.to_be_bytes());

    for block in msg.chunks_exact(64) {
        let mut w = [0u32; 80];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                block[i * 4],
                block[i * 4 + 1],
                block[i * 4 + 2],
                block[i * 4 + 3],
            ]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }
        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999u32),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1u32),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDCu32),
                _ => (b ^ c ^ d, 0xCA62_C1D6u32),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }
        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

pub fn sha1_hex(data: &[u8]) -> String {
    hex::encode(sha1_digest(data))
}

/// One Steam Cloud file entry from `Cloud.GetAppFileChangelist#1`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SteamCloudFileEntry {
    pub path: String,
    pub sha1_hex: String,
    pub timestamp: u64,
    pub size: u64,
    #[serde(default)]
    pub persist_state: u32,
}

/// Local save file record with SHA-1 matching Steam Cloud's digest.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalCloudFileEntry {
    pub cloud_path: String,
    pub local_path: PathBuf,
    pub sha1_hex: String,
    pub timestamp: u64,
    pub size: u64,
}

/// Complete manifest listing returned by `Cloud.GetAppFileChangelist#1`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudFileListResponse {
    pub change_number: u64,
    pub files: Vec<SteamCloudFileEntry>,
}

/// Download block descriptor returned by `Cloud.ClientFileDownload#1`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudDownloadInfo {
    pub url_host: String,
    pub url_path: String,
    pub use_https: bool,
    pub headers: Vec<(String, String)>,
    pub file_size: u64,
    pub raw_size: u64,
    pub encrypted: bool,
}

impl CloudDownloadInfo {
    pub fn https_url(&self) -> Option<String> {
        if self.url_host.is_empty()
            || self.url_host.contains('/')
            || self.url_host.contains('@')
        {
            return None;
        }
        let path = if self.url_path.starts_with('/') {
            self.url_path.clone()
        } else {
            format!("/{}", self.url_path)
        };
        Some(format!("https://{}{}", self.url_host, path))
    }
}

/// Upload block descriptor returned by `Cloud.ClientBeginFileUpload#1`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudUploadBlock {
    pub url_host: String,
    pub url_path: String,
    pub use_https: bool,
    pub http_method: i32,
    pub headers: Vec<(String, String)>,
    pub offset: u64,
    pub length: u64,
    pub explicit_body: Vec<u8>,
}

impl CloudUploadBlock {
    pub fn https_url(&self) -> Option<String> {
        if self.url_host.is_empty()
            || self.url_host.contains('/')
            || self.url_host.contains('@')
        {
            return None;
        }
        let path = if self.url_path.starts_with('/') {
            self.url_path.clone()
        } else {
            format!("/{}", self.url_path)
        };
        Some(format!("https://{}{}", self.url_host, path))
    }
}

// ---------------------------------------------------------------------------
// Protobuf codecs for Valve's published Cloud service methods
// ---------------------------------------------------------------------------

pub fn encode_get_app_file_changelist_req(app_id: u32, synced_change_number: u64) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, app_id);
    w.write_uint64(2, synced_change_number);
    w.into_bytes()
}

pub fn decode_get_app_file_changelist_resp(data: &[u8]) -> Result<CloudFileListResponse, SteamError> {
    let mut r = ProtoReader::new(data);
    let mut change_number = 0u64;
    let mut prefixes: Vec<String> = Vec::new();
    let mut raw: Vec<(String, String, u64, u64, u32, Option<usize>)> = Vec::new();

    while let Some((field, val)) = r.next_field()? {
        match field {
            1 => change_number = val.as_u64().unwrap_or(0),
            4 => {
                if let Some(p) = val.as_str() {
                    prefixes.push(p);
                }
            }
            2 => {
                if let Some(buf) = val.as_bytes() {
                    let mut sub = ProtoReader::new(buf);
                    let mut name = String::new();
                    let mut sha_hex = String::new();
                    let mut ts = 0u64;
                    let mut sz = 0u64;
                    let mut persist = 0u32;
                    let mut p_idx = None;
                    while let Some((sf, sv)) = sub.next_field()? {
                        match sf {
                            1 => name = sv.as_str().unwrap_or_default(),
                            2 => {
                                if let Some(b) = sv.as_bytes() {
                                    sha_hex = hex::encode(b);
                                }
                            }
                            3 => ts = sv.as_u64().unwrap_or(0),
                            4 => sz = sv.as_u64().unwrap_or(0),
                            5 => persist = sv.as_u32().unwrap_or(0),
                            7 => p_idx = sv.as_u64().map(|v| v as usize),
                            _ => {}
                        }
                    }
                    raw.push((name, sha_hex, ts, sz, persist, p_idx));
                    if raw.len() > 20_000 {
                        return Err(SteamError::Protocol("too many Steam Cloud files".to_string()));
                    }
                }
            }
            _ => {}
        }
    }

    let files = raw
        .into_iter()
        .map(|(name, sha1_hex, timestamp, size, persist_state, p_idx)| {
            let prefix = p_idx
                .and_then(|i| prefixes.get(i))
                .map(|s| s.as_str())
                .unwrap_or("");
            SteamCloudFileEntry {
                path: format!("{prefix}{name}"),
                sha1_hex,
                timestamp,
                size,
                persist_state,
            }
        })
        .collect();

    Ok(CloudFileListResponse {
        change_number,
        files,
    })
}

pub fn encode_client_file_download_req(app_id: u32, filename: &str) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, app_id);
    w.write_string(2, filename);
    w.into_bytes()
}

pub fn decode_client_file_download_resp(data: &[u8]) -> Result<CloudDownloadInfo, SteamError> {
    let mut r = ProtoReader::new(data);
    let mut info = CloudDownloadInfo {
        use_https: true,
        ..Default::default()
    };
    while let Some((field, val)) = r.next_field()? {
        match field {
            2 => info.raw_size = val.as_u64().unwrap_or(0),
            3 => info.file_size = val.as_u64().unwrap_or(0),
            5 => info.url_host = val.as_str().unwrap_or_default(),
            6 => info.url_path = val.as_str().unwrap_or_default(),
            7 => info.use_https = val.as_bool().unwrap_or(true),
            8 => {
                if let Some(hb) = val.as_bytes() {
                    let mut hr = ProtoReader::new(hb);
                    let mut k = String::new();
                    let mut v = String::new();
                    while let Some((hf, hv)) = hr.next_field()? {
                        match hf {
                            1 => k = hv.as_str().unwrap_or_default(),
                            2 => v = hv.as_str().unwrap_or_default(),
                            _ => {}
                        }
                    }
                    if !k.is_empty() && info.headers.len() < 32 {
                        info.headers.push((k, v));
                    }
                }
            }
            9 => info.encrypted = val.as_bool().unwrap_or(false),
            _ => {}
        }
    }
    Ok(info)
}

pub fn encode_client_begin_file_upload_req(
    app_id: u32,
    filename: &str,
    raw_size: u64,
    sha1: &[u8; 20],
    timestamp: u64,
    upload_batch_id: u64,
) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, app_id);
    w.write_uint32(2, raw_size as u32);
    w.write_uint32(3, raw_size as u32);
    w.write_bytes(4, sha1);
    w.write_uint64(5, timestamp);
    w.write_string(6, filename);
    w.write_uint32(7, 0xFFFF_FFFF);
    w.write_uint64(9, upload_batch_id);
    w.into_bytes()
}

pub fn decode_client_begin_file_upload_resp(
    data: &[u8],
) -> Result<(bool, Vec<CloudUploadBlock>), SteamError> {
    let mut r = ProtoReader::new(data);
    let mut encrypt = false;
    let mut blocks = Vec::new();
    while let Some((field, val)) = r.next_field()? {
        match field {
            1 => encrypt = val.as_bool().unwrap_or(false),
            2 => {
                if let Some(bb) = val.as_bytes() {
                    let mut br = ProtoReader::new(bb);
                    let mut blk = CloudUploadBlock {
                        use_https: true,
                        ..Default::default()
                    };
                    while let Some((bf, bv)) = br.next_field()? {
                        match bf {
                            1 => blk.url_host = bv.as_str().unwrap_or_default(),
                            2 => blk.url_path = bv.as_str().unwrap_or_default(),
                            3 => blk.use_https = bv.as_bool().unwrap_or(true),
                            4 => blk.http_method = bv.as_i32().unwrap_or(0),
                            5 => {
                                if let Some(hb) = bv.as_bytes() {
                                    let mut hr = ProtoReader::new(hb);
                                    let mut k = String::new();
                                    let mut v = String::new();
                                    while let Some((hf, hv)) = hr.next_field()? {
                                        match hf {
                                            1 => k = hv.as_str().unwrap_or_default(),
                                            2 => v = hv.as_str().unwrap_or_default(),
                                            _ => {}
                                        }
                                    }
                                    if !k.is_empty() && blk.headers.len() < 32 {
                                        blk.headers.push((k, v));
                                    }
                                }
                            }
                            6 => blk.offset = bv.as_u64().unwrap_or(0),
                            7 => blk.length = bv.as_u64().unwrap_or(0),
                            8 => {
                                if let Some(eb) = bv.as_bytes() {
                                    blk.explicit_body = eb.to_vec();
                                }
                            }
                            _ => {}
                        }
                    }
                    blocks.push(blk);
                    if blocks.len() > 4096 {
                        return Err(SteamError::Protocol("too many upload blocks".to_string()));
                    }
                }
            }
            _ => {}
        }
    }
    Ok((encrypt, blocks))
}

pub fn encode_client_commit_file_upload_req(
    app_id: u32,
    filename: &str,
    sha1: &[u8; 20],
    transfer_succeeded: bool,
) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_bool(1, transfer_succeeded);
    w.write_uint32_always(2, app_id);
    w.write_bytes(3, sha1);
    w.write_string(4, filename);
    w.into_bytes()
}

pub fn encode_begin_app_upload_batch_req(app_id: u32, files: &[String]) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, app_id);
    for f in files {
        w.write_string(4, f);
    }
    w.into_bytes()
}

pub fn decode_begin_app_upload_batch_resp(data: &[u8]) -> Result<u64, SteamError> {
    let mut r = ProtoReader::new(data);
    while let Some((field, val)) = r.next_field()? {
        if field == 1 {
            return Ok(val.as_u64().unwrap_or(0));
        }
    }
    Ok(0)
}

pub fn encode_complete_app_upload_batch_req(app_id: u32, batch_id: u64, eresult: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, app_id);
    w.write_uint64(2, batch_id);
    w.write_uint32(3, eresult);
    w.into_bytes()
}

// ---------------------------------------------------------------------------
// Cross-engine UFS path resolution (BOOT_MODE_X86 & BOOT_MODE_ARM)
// ---------------------------------------------------------------------------

/// Path context required to resolve Steam Cloud UFS save roots on disk.
#[derive(Clone, Debug)]
pub struct UfsPathContext {
    pub app_id: u32,
    pub steam_id: u64,
    pub mode: BootArchMode,
    pub game_dir: PathBuf,
    /// Wine prefix root (`BOOT_MODE_X86`). Ignored for `ArmNative`.
    pub wine_prefix_dir: Option<PathBuf>,
    /// Sandbox Documents directory (`BOOT_MODE_ARM`).
    pub sandbox_docs_dir: Option<PathBuf>,
    /// Sandbox Library/Application Support directory (`BOOT_MODE_ARM`).
    pub sandbox_app_support_dir: Option<PathBuf>,
    pub overrides: Vec<UfsRootOverride>,
}

impl UfsPathContext {
    pub fn remote_storage_dir(&self) -> PathBuf {
        let base = match self.mode {
            BootArchMode::X86Madeira => self
                .wine_prefix_dir
                .as_deref()
                .unwrap_or(self.game_dir.as_path()),
            BootArchMode::ArmNative => self.game_dir.as_path(),
        };
        base.join("steam_remote_storage").join(self.app_id.to_string())
    }

    pub fn legacy_bridge_save_dir(&self) -> Option<PathBuf> {
        let prefix = self.wine_prefix_dir.as_deref()?;
        let user = detect_wine_profile_user(prefix);
        Some(
            prefix
                .join("drive_c")
                .join("users")
                .join(user)
                .join("AppData")
                .join("Roaming")
                .join("MachBoxSteamSaves")
                .join(self.app_id.to_string())
                .join("remote"),
        )
    }

    pub fn root_folder(&self, root: &str) -> Option<PathBuf> {
        let r = root.trim().to_ascii_lowercase();
        match self.mode {
            BootArchMode::X86Madeira => {
                let prefix = self.wine_prefix_dir.as_deref().unwrap_or(&self.game_dir);
                let user_dir = prefix
                    .join("drive_c")
                    .join("users")
                    .join(detect_wine_profile_user(prefix));
                match r.as_str() {
                    "gameinstall" => Some(self.game_dir.clone()),
                    "winappdatalocal" => Some(user_dir.join("AppData").join("Local")),
                    "winappdatalocallow" => Some(user_dir.join("AppData").join("LocalLow")),
                    "winappdataroaming" => Some(user_dir.join("AppData").join("Roaming")),
                    "winmydocuments" => Some(user_dir.join("Documents")),
                    "winsavedgames" => Some(user_dir.join("Saved Games")),
                    _ => None,
                }
            }
            BootArchMode::ArmNative => {
                let docs = self
                    .sandbox_docs_dir
                    .clone()
                    .unwrap_or_else(|| self.game_dir.join("Documents"));
                let app_sup = self
                    .sandbox_app_support_dir
                    .clone()
                    .unwrap_or_else(|| self.game_dir.join("Library").join("Application Support"));
                match r.as_str() {
                    "gameinstall" => Some(self.game_dir.clone()),
                    "macappsupport" | "macapplicationdata" | "macosappsupport" => Some(app_sup),
                    "macdocuments" | "machomedocuments" => Some(docs),
                    "saves" | "winsavedgames" => Some(self.game_dir.join("Saves")),
                    "winmydocuments" => Some(docs),
                    "winappdatalocal" | "winappdatalocallow" | "winappdataroaming" => Some(app_sup),
                    _ => None,
                }
            }
        }
    }
}

/// Detects the Windows profile folder name from Wine `system.reg`, falling back to `steamuser`.
pub fn detect_wine_profile_user(prefix: &Path) -> String {
    let reg_path = prefix.join("system.reg");
    if let Ok(text) = fs::read_to_string(&reg_path) {
        let mut in_profile = false;
        for line in text.lines() {
            if line.starts_with('[') {
                in_profile = line.to_ascii_lowercase().contains(r"\\profilelist\\s-1-5-21-");
                continue;
            }
            if !in_profile || !line.starts_with("\"ProfileImagePath\"=") {
                continue;
            }
            if let Some((_, rhs)) = line.split_once('=') {
                let cleaned = rhs
                    .trim()
                    .trim_matches('"')
                    .replace("\\\\", "\\");
                let parts: Vec<&str> = cleaned.split('\\').collect();
                if let Some(idx) = parts
                    .iter()
                    .rposition(|p| p.eq_ignore_ascii_case("users"))
                {
                    if let Some(name) = parts.get(idx + 1) {
                        if !name.is_empty()
                            && !name.contains('/')
                            && *name != "."
                            && *name != ".."
                        {
                            return (*name).to_string();
                        }
                    }
                }
            }
        }
    }
    let users_dir = prefix.join("drive_c").join("users");
    if users_dir.join("steamuser").is_dir() {
        return "steamuser".to_string();
    }
    if let Ok(entries) = fs::read_dir(&users_dir) {
        for e in entries.flatten() {
            if e.file_type().map(|t| t.is_dir()).unwrap_or(false) {
                let n = e.file_name().to_string_lossy().into_owned();
                if !n.starts_with('.') && !n.eq_ignore_ascii_case("Public") {
                    return n;
                }
            }
        }
    }
    "steamuser".to_string()
}

/// Splits `"%Root%rel/path"` into `(Some("Root"), "rel/path")`, or `(None, path)`.
pub fn split_cloud_root(cloud_path: &str) -> (Option<String>, String) {
    if let Some(stripped) = cloud_path.strip_prefix('%') {
        if let Some(end) = stripped.find('%') {
            return (
                Some(stripped[..end].to_string()),
                stripped[end + 1..].to_string(),
            );
        }
    }
    (None, cloud_path.to_string())
}

fn expand_steam_tokens(raw: &str, steam_id: u64) -> String {
    let acc_id = (steam_id & 0xFFFF_FFFF).to_string();
    let sid = steam_id.to_string();
    let mut out = raw.replace('\\', "/");
    for (pat, rep) in [
        ("{64BitSteamID}", sid.as_str()),
        ("{64bitsteamid}", sid.as_str()),
        ("{Steam3AccountID}", acc_id.as_str()),
        ("{steam3accountid}", acc_id.as_str()),
    ] {
        out = replace_case_insensitive(&out, pat, rep);
    }
    out
}

fn replace_case_insensitive(haystack: &str, needle: &str, replacement: &str) -> String {
    let h_low = haystack.to_ascii_lowercase();
    let n_low = needle.to_ascii_lowercase();
    if n_low.is_empty() {
        return haystack.to_string();
    }
    let mut out = String::with_capacity(haystack.len());
    let mut start = 0usize;
    while let Some(pos) = h_low[start..].find(&n_low) {
        let abs = start + pos;
        out.push_str(&haystack[start..abs]);
        out.push_str(replacement);
        start = abs + needle.len();
    }
    out.push_str(&haystack[start..]);
    out
}

fn sanitize_rel_parts(raw: &str, steam_id: u64) -> Result<Vec<String>, SteamError> {
    let expanded = expand_steam_tokens(raw, steam_id);
    if expanded.starts_with('/') || expanded.contains(':') {
        return Err(SteamError::ZipSlip(format!(
            "cloud path must be relative: {raw}"
        )));
    }
    let mut parts = Vec::new();
    for seg in expanded.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." || seg.contains('\0') {
            return Err(SteamError::ZipSlip(format!(
                "path traversal rejected in cloud path: {raw}"
            )));
        }
        if seg.len() > 255 {
            return Err(SteamError::InvalidInput(format!(
                "cloud path segment too long: {seg}"
            )));
        }
        parts.push(seg.to_string());
    }
    if parts.is_empty() || parts.len() > 32 {
        return Err(SteamError::InvalidInput(format!(
            "invalid cloud path depth: {raw}"
        )));
    }
    Ok(parts)
}

fn os_matches_override(ov: &UfsRootOverride, mode: BootArchMode) -> bool {
    let target = match mode {
        BootArchMode::X86Madeira => "windows",
        BootArchMode::ArmNative => "macos",
    };
    let os_low = ov.os.to_ascii_lowercase();
    let matches = match mode {
        BootArchMode::X86Madeira => os_low == "windows" || os_low == "win",
        BootArchMode::ArmNative => os_low == "macos" || os_low == "osx" || os_low == "darwin",
    };
    let cmp = ov.oscompare.trim();
    if cmp == "!=" {
        !matches && os_low != target
    } else {
        matches
    }
}

/// Resolves a Steam Cloud path (e.g. `%WinAppDataRoaming%Game/save.bin` or `progress.save`)
/// to its concrete on-disk path under `BOOT_MODE_X86` or `BOOT_MODE_ARM`.
pub fn resolve_ufs_cloud_path(
    ctx: &UfsPathContext,
    cloud_path: &str,
) -> Result<PathBuf, SteamError> {
    let (mut root_opt, mut rest) = split_cloud_root(cloud_path);

    if let Some(ref root_name) = root_opt {
        if let Some(ov) = ctx.overrides.iter().find(|o| {
            o.root.eq_ignore_ascii_case(root_name) && os_matches_override(o, ctx.mode)
        }) {
            if !ov.useinstead.is_empty() {
                root_opt = Some(ov.useinstead.clone());
            }
            let mut normalized_rest = rest.replace('\\', "/");
            for pt in &ov.pathtransforms {
                let find_n = pt.find.replace('\\', "/");
                let rep_n = pt.replace.replace('\\', "/");
                normalized_rest = replace_case_insensitive(&normalized_rest, &find_n, &rep_n);
            }
            if !ov.addpath.is_empty() {
                let add = ov.addpath.replace('\\', "/").trim_matches('/').to_string();
                let tail = normalized_rest.trim_start_matches('/');
                rest = if tail.is_empty() {
                    add
                } else {
                    format!("{add}/{tail}")
                };
            } else {
                rest = normalized_rest;
            }
        }
    }

    let parts = sanitize_rel_parts(&rest, ctx.steam_id)?;
    let base = match root_opt {
        Some(ref r) => ctx.root_folder(r).ok_or_else(|| {
            SteamError::InvalidInput(format!("unsupported UFS root for mode {:?}: {r}", ctx.mode))
        })?,
        None => ctx.remote_storage_dir(),
    };

    let mut cur = base;
    for part in parts {
        if matches!(Path::new(&part).components().next(), Some(Component::ParentDir)) {
            return Err(SteamError::ZipSlip(format!("traversal rejected: {part}")));
        }
        // Case-insensitive lookup for existing Wine/iOS directories
        let exact = cur.join(&part);
        if exact.exists() {
            cur = exact;
        } else if let Ok(entries) = fs::read_dir(&cur) {
            let mut matched = None;
            for ent in entries.flatten() {
                let name = ent.file_name().to_string_lossy().into_owned();
                if name.eq_ignore_ascii_case(&part) {
                    matched = Some(ent.path());
                    break;
                }
            }
            cur = matched.unwrap_or(exact);
        } else {
            cur = exact;
        }
    }
    Ok(cur)
}

fn glob_matches(pattern: &str, filename: &str) -> bool {
    let pat = pattern.trim();
    if pat.is_empty() || pat == "*" || pat == "*.*" {
        return true;
    }
    let p_low = pat.to_ascii_lowercase();
    let f_low = filename.to_ascii_lowercase();
    let p_bytes = p_low.as_bytes();
    let f_bytes = f_low.as_bytes();
    let (mut pi, mut fi) = (0usize, 0usize);
    let (mut star_p, mut star_f) = (None, 0usize);
    while fi < f_bytes.len() {
        if pi < p_bytes.len() && (p_bytes[pi] == b'?' || p_bytes[pi] == f_bytes[fi]) {
            pi += 1;
            fi += 1;
        } else if pi < p_bytes.len() && p_bytes[pi] == b'*' {
            star_p = Some(pi);
            pi += 1;
            star_f = fi;
        } else if let Some(sp) = star_p {
            pi = sp + 1;
            star_f += 1;
            fi = star_f;
        } else {
            return false;
        }
    }
    while pi < p_bytes.len() && p_bytes[pi] == b'*' {
        pi += 1;
    }
    pi == p_bytes.len()
}

fn file_mtime_secs(meta: &fs::Metadata) -> u64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn collect_files_recursive(
    base: &Path,
    cur: &Path,
    pattern: &str,
    recursive: bool,
    cloud_prefix: &str,
    out: &mut BTreeMap<String, LocalCloudFileEntry>,
) {
    let Ok(entries) = fs::read_dir(cur) else {
        return;
    };
    for ent in entries.flatten() {
        let path = ent.path();
        let Ok(meta) = ent.metadata() else {
            continue;
        };
        if meta.is_dir() {
            if recursive {
                collect_files_recursive(base, &path, pattern, recursive, cloud_prefix, out);
            }
            continue;
        }
        if !meta.is_file() {
            continue;
        }
        let fname = ent.file_name().to_string_lossy().into_owned();
        if fname.eq_ignore_ascii_case("remotecache.vdf") || fname.starts_with('.') {
            continue;
        }
        if !glob_matches(pattern, &fname) {
            continue;
        }
        let Ok(rel) = path.strip_prefix(base) else {
            continue;
        };
        let rel_str = rel.to_string_lossy().replace('\\', "/");
        let Ok(bytes) = fs::read(&path) else {
            continue;
        };
        let cloud_path = if cloud_prefix.is_empty() {
            rel_str
        } else if cloud_prefix.ends_with('/') || cloud_prefix.ends_with('%') {
            format!("{cloud_prefix}{rel_str}")
        } else {
            format!("{cloud_prefix}/{rel_str}")
        };
        out.insert(
            cloud_path.to_ascii_lowercase(),
            LocalCloudFileEntry {
                cloud_path,
                local_path: path,
                sha1_hex: sha1_hex(&bytes),
                timestamp: file_mtime_secs(&meta),
                size: meta.len(),
            },
        );
    }
}

/// Enumerates all local save files matching `ufs.savefiles` rules plus the app's
/// `steam_remote_storage/<appid>/` (and legacy `MachBoxSteamSaves/<appid>/remote/`).
pub fn enumerate_ufs_local_saves(
    ctx: &UfsPathContext,
    ufs: &PicsUfsInfo,
) -> Vec<LocalCloudFileEntry> {
    let mut map: BTreeMap<String, LocalCloudFileEntry> = BTreeMap::new();

    for rule in &ufs.savefiles {
        let joined = if rule.path.is_empty() {
            format!("%{}%", rule.root)
        } else {
            format!("%{}%{}", rule.root, rule.path)
        };
        let dir = match resolve_ufs_cloud_path(ctx, &joined) {
            Ok(p) => p,
            Err(_) => {
                // Rule with root only (`%WinMyDocuments%`)
                if rule.path.is_empty() {
                    if let Some(base) = ctx.root_folder(&rule.root) {
                        base
                    } else {
                        continue;
                    }
                } else {
                    continue;
                }
            }
        };
        if !dir.is_dir() {
            continue;
        }
        let prefix = if rule.path.is_empty() {
            format!("%{}%", rule.root)
        } else {
            format!("%{}%{}", rule.root, rule.path.replace('\\', "/").trim_matches('/'))
        };
        collect_files_recursive(&dir, &dir, &rule.pattern, rule.recursive, &prefix, &mut map);
    }

    let remote_dir = ctx.remote_storage_dir();
    if remote_dir.is_dir() {
        collect_files_recursive(&remote_dir, &remote_dir, "*", true, "", &mut map);
    }

    if let Some(legacy_dir) = ctx.legacy_bridge_save_dir() {
        if legacy_dir != remote_dir && legacy_dir.is_dir() {
            collect_files_recursive(&legacy_dir, &legacy_dir, "*", true, "", &mut map);
        }
    }

    map.into_values().collect()
}

// ---------------------------------------------------------------------------
// `remotecache.vdf` read/write
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteCacheFileEntry {
    pub name: String,
    pub root: u32,
    pub size: u64,
    pub localtime: u64,
    pub time: u64,
    pub remotetime: u64,
    pub sha: String,
    pub syncstate: u32,
    pub persiststate: u32,
    pub platformstosync2: i32,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteCacheVdf {
    pub app_id: u32,
    pub change_number: u64,
    pub os_type: u32,
    pub files: Vec<RemoteCacheFileEntry>,
}

fn kv_escape(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"")
}

pub fn format_remotecache_vdf(rc: &RemoteCacheVdf) -> String {
    let mut out = format!(
        "\"{}\"\n{{\n\t\"ChangeNumber\"\t\t\"{}\"\n\t\"OSType\"\t\t\"{}\"\n",
        rc.app_id, rc.change_number, rc.os_type
    );
    for f in &rc.files {
        out.push_str(&format!(
            "\t\"{}\"\n\t{{\n\t\t\"root\"\t\t\"{}\"\n\t\t\"size\"\t\t\"{}\"\n\t\t\"localtime\"\t\t\"{}\"\n\t\t\"time\"\t\t\"{}\"\n\t\t\"remotetime\"\t\t\"{}\"\n\t\t\"sha\"\t\t\"{}\"\n\t\t\"syncstate\"\t\t\"{}\"\n\t\t\"persiststate\"\t\t\"{}\"\n\t\t\"platformstosync2\"\t\t\"{}\"\n\t}}\n",
            kv_escape(&f.name),
            f.root,
            f.size,
            f.localtime,
            f.time,
            f.remotetime,
            kv_escape(&f.sha),
            f.syncstate,
            f.persiststate,
            f.platformstosync2
        ));
    }
    out.push_str("}\n");
    out
}

pub fn parse_remotecache_vdf(text: &str) -> Option<RemoteCacheVdf> {
    let vdf = crate::vdf::parse_vdf(text);
    let (app_key, root_val) = vdf.iter().next()?;
    let root_map = root_val.as_map()?;
    let app_id = app_key.parse::<u32>().ok()?;
    let mut rc = RemoteCacheVdf {
        app_id,
        change_number: root_map
            .get("ChangeNumber")
            .and_then(|v| v.as_str())
            .and_then(|s| s.parse().ok())
            .unwrap_or(0),
        os_type: root_map
            .get("OSType")
            .and_then(|v| v.as_str())
            .and_then(|s| s.parse().ok())
            .unwrap_or(0),
        files: Vec::new(),
    };
    let mut keys: Vec<_> = root_map.keys().collect();
    keys.sort();
    for k in keys {
        if k == "ChangeNumber" || k == "OSType" {
            continue;
        }
        let Some(fm) = root_map.get(k).and_then(|v| v.as_map()) else {
            continue;
        };
        rc.files.push(RemoteCacheFileEntry {
            name: k.clone(),
            root: fm.get("root").and_then(|v| v.as_str()).and_then(|s| s.parse().ok()).unwrap_or(0),
            size: fm.get("size").and_then(|v| v.as_str()).and_then(|s| s.parse().ok()).unwrap_or(0),
            localtime: fm.get("localtime").and_then(|v| v.as_str()).and_then(|s| s.parse().ok()).unwrap_or(0),
            time: fm.get("time").and_then(|v| v.as_str()).and_then(|s| s.parse().ok()).unwrap_or(0),
            remotetime: fm.get("remotetime").and_then(|v| v.as_str()).and_then(|s| s.parse().ok()).unwrap_or(0),
            sha: fm.get("sha").and_then(|v| v.as_str()).unwrap_or("").to_string(),
            syncstate: fm.get("syncstate").and_then(|v| v.as_str()).and_then(|s| s.parse().ok()).unwrap_or(1),
            persiststate: fm.get("persiststate").and_then(|v| v.as_str()).and_then(|s| s.parse().ok()).unwrap_or(0),
            platformstosync2: fm.get("platformstosync2").and_then(|v| v.as_str()).and_then(|s| s.parse().ok()).unwrap_or(-1),
        });
    }
    Some(rc)
}

pub fn write_remotecache_vdf(remote_dir: &Path, rc: &RemoteCacheVdf) -> Result<PathBuf, SteamError> {
    fs::create_dir_all(remote_dir)?;
    let path = remote_dir.join("remotecache.vdf");
    let tmp = remote_dir.join(".remotecache.vdf.tmp");
    fs::write(&tmp, format_remotecache_vdf(rc))?;
    fs::rename(&tmp, &path)?;
    Ok(path)
}

// ---------------------------------------------------------------------------
// 3-way conflict planning & SaveVault safety rails
// ---------------------------------------------------------------------------

pub fn compute_manifest_sha256(entries: &[(String, String, u64)]) -> String {
    let mut sorted: Vec<_> = entries
        .iter()
        .map(|(p, sha, sz)| (p.to_ascii_lowercase(), sha.to_ascii_lowercase(), *sz))
        .collect();
    sorted.sort();
    let mut hasher = Sha256::new();
    for (p, sha, sz) in sorted {
        hasher.update(p.as_bytes());
        hasher.update(b":");
        hasher.update(sha.as_bytes());
        hasher.update(b":");
        hasher.update(sz.to_le_bytes());
        hasher.update(b"\n");
    }
    hex::encode(hasher.finalize())
}

/// Action plan produced by 3-way Steam Cloud comparison.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudSyncPlan {
    /// `"in_sync" | "pull" | "push" | "both" | "conflict" | "blocked_empty_local" | "skipped"`
    pub status: String,
    pub policy_applied: String,
    pub local_manifest_sha: String,
    pub cloud_manifest_sha: String,
    pub total_local_bytes: u64,
    pub total_cloud_bytes: u64,
    pub push_blocked_empty_local: bool,
    pub to_download: Vec<String>,
    pub to_upload: Vec<String>,
    pub conflicts: Vec<String>,
    pub warnings: Vec<String>,
}

/// Computes a safe 3-way Steam Cloud sync plan enforcing:
/// 1. Empty-directory anti-overwrite guard (`total_local_bytes == 0` blocks automatic `PUSH`).
/// 2. 3-way conflict detection via `last_synced_manifest_sha` and per-file `baseline_shas`.
/// 3. Policy override (`prefer_cloud` / `prefer_local` / `skip` / `prompt`).
pub fn plan_cloud_sync(
    local_files: &[LocalCloudFileEntry],
    cloud_files: &[SteamCloudFileEntry],
    last_synced_manifest_sha: Option<&str>,
    baseline_shas: &BTreeMap<String, String>,
    policy: CloudConflictPolicy,
) -> CloudSyncPlan {
    let active_cloud: Vec<&SteamCloudFileEntry> =
        cloud_files.iter().filter(|f| f.persist_state == 0).collect();

    let total_local_bytes: u64 = local_files.iter().map(|f| f.size).sum();
    let total_cloud_bytes: u64 = active_cloud.iter().map(|f| f.size).sum();

    let local_manifest_sha = compute_manifest_sha256(
        &local_files
            .iter()
            .map(|f| (f.cloud_path.clone(), f.sha1_hex.clone(), f.size))
            .collect::<Vec<_>>(),
    );
    let cloud_manifest_sha = compute_manifest_sha256(
        &active_cloud
            .iter()
            .map(|f| (f.path.clone(), f.sha1_hex.clone(), f.size))
            .collect::<Vec<_>>(),
    );

    let mut plan = CloudSyncPlan {
        status: "in_sync".to_string(),
        policy_applied: format!("{policy:?}").to_ascii_lowercase(),
        local_manifest_sha: local_manifest_sha.clone(),
        cloud_manifest_sha: cloud_manifest_sha.clone(),
        total_local_bytes,
        total_cloud_bytes,
        ..Default::default()
    };

    // Guardrail 2: Never push an empty/0-byte local directory over valid cloud saves.
    if total_local_bytes == 0 && total_cloud_bytes > 0 {
        plan.push_blocked_empty_local = true;
        plan.warnings.push(
            "Empty local save directory detected (0 valid bytes); automatic PUSH to Steam Cloud is blocked."
                .to_string(),
        );
        if policy == CloudConflictPolicy::PreferLocal {
            plan.status = "blocked_empty_local".to_string();
            return plan;
        }
        if policy == CloudConflictPolicy::Skip {
            plan.status = "skipped".to_string();
            return plan;
        }
        plan.to_download = active_cloud.iter().map(|f| f.path.clone()).collect();
        plan.status = "pull".to_string();
        return plan;
    }

    let mut local_map: BTreeMap<String, &LocalCloudFileEntry> = BTreeMap::new();
    for f in local_files {
        local_map.insert(f.cloud_path.to_ascii_lowercase(), f);
    }
    let mut cloud_map: BTreeMap<String, &SteamCloudFileEntry> = BTreeMap::new();
    for f in &active_cloud {
        cloud_map.insert(f.path.to_ascii_lowercase(), *f);
    }

    let mut keys: Vec<String> = local_map
        .keys()
        .chain(cloud_map.keys())
        .cloned()
        .collect();
    keys.sort();
    keys.dedup();

    let last_sha = last_synced_manifest_sha
        .map(|s| s.trim())
        .filter(|s| !s.is_empty());

    let both_manifests_changed = match last_sha {
        Some(prev) => prev != local_manifest_sha && prev != cloud_manifest_sha,
        None => false,
    };

    for key in keys {
        let loc = local_map.get(&key).copied();
        let cld = cloud_map.get(&key).copied();
        let base = baseline_shas
            .get(&key)
            .or_else(|| baseline_shas.get(loc.map(|l| l.cloud_path.as_str()).unwrap_or("")))
            .map(|s| s.to_ascii_lowercase());

        match (loc, cld) {
            (Some(l), Some(c)) => {
                if l.sha1_hex.eq_ignore_ascii_case(&c.sha1_hex) {
                    continue;
                }
                let l_sha = l.sha1_hex.to_ascii_lowercase();
                let c_sha = c.sha1_hex.to_ascii_lowercase();
                if let Some(ref b) = base {
                    if b == &c_sha && b != &l_sha {
                        plan.to_upload.push(l.cloud_path.clone());
                    } else if b == &l_sha && b != &c_sha {
                        plan.to_download.push(c.path.clone());
                    } else {
                        plan.conflicts.push(c.path.clone());
                    }
                } else if let Some(prev) = last_sha {
                    if prev == cloud_manifest_sha && prev != local_manifest_sha {
                        plan.to_upload.push(l.cloud_path.clone());
                    } else if prev == local_manifest_sha && prev != cloud_manifest_sha {
                        plan.to_download.push(c.path.clone());
                    } else {
                        plan.conflicts.push(c.path.clone());
                    }
                } else {
                    plan.conflicts.push(c.path.clone());
                }
            }
            (Some(l), None) => {
                if base.is_none() && l.size > 0 {
                    plan.to_upload.push(l.cloud_path.clone());
                }
            }
            (None, Some(c)) => {
                if base.is_none() {
                    plan.to_download.push(c.path.clone());
                } else {
                    plan.conflicts.push(c.path.clone());
                }
            }
            (None, None) => {}
        }
    }

    if both_manifests_changed && plan.conflicts.is_empty() && !plan.to_download.is_empty() && !plan.to_upload.is_empty() {
        plan.conflicts.extend(plan.to_download.iter().cloned());
        plan.conflicts.sort();
        plan.conflicts.dedup();
    }

    if !plan.conflicts.is_empty() {
        match policy {
            CloudConflictPolicy::Prompt => {
                plan.status = "conflict".to_string();
            }
            CloudConflictPolicy::PreferCloud => {
                for c in plan.conflicts.drain(..) {
                    if !plan.to_download.contains(&c) {
                        plan.to_download.push(c);
                    }
                }
                plan.to_upload.clear();
                plan.status = "pull".to_string();
            }
            CloudConflictPolicy::PreferLocal => {
                for c in plan.conflicts.drain(..) {
                    if !plan.to_upload.contains(&c) {
                        plan.to_upload.push(c);
                    }
                }
                plan.to_download.clear();
                plan.status = "push".to_string();
            }
            CloudConflictPolicy::Skip => {
                plan.to_download.clear();
                plan.to_upload.clear();
                plan.status = "skipped".to_string();
            }
        }
    } else if !plan.to_download.is_empty() && !plan.to_upload.is_empty() {
        plan.status = "both".to_string();
    } else if !plan.to_download.is_empty() {
        plan.status = "pull".to_string();
    } else if !plan.to_upload.is_empty() {
        plan.status = "push".to_string();
    } else {
        plan.status = "in_sync".to_string();
    }

    plan
}

/// Applies downloaded Steam Cloud files onto disk AFTER forcing a `SaveVault`
/// SHA-256 snapshot with reason `"pre_steam_cloud_pull"` whenever local data exists.
pub fn execute_cloud_pull_with_snapshot(
    ctx: &UfsPathContext,
    vault_root: &Path,
    game_id: &str,
    local_snapshot_dir: &Path,
    source_device: &str,
    incoming_files: &[(SteamCloudFileEntry, Vec<u8>)],
) -> Result<(Option<SnapshotMeta>, usize), SteamError> {
    if incoming_files.is_empty() {
        return Ok((None, 0));
    }

    // Verify all SHA-1 digests and destination paths before touching disk.
    let mut validated: Vec<(PathBuf, &SteamCloudFileEntry, &[u8])> = Vec::with_capacity(incoming_files.len());
    for (entry, bytes) in incoming_files {
        if bytes.len() as u64 > MAX_CLOUD_FILE_BYTES {
            return Err(SteamError::InvalidInput(format!(
                "cloud file exceeds max size: {}",
                entry.path
            )));
        }
        let got_sha = sha1_hex(bytes);
        if !entry.sha1_hex.is_empty() && !got_sha.eq_ignore_ascii_case(&entry.sha1_hex) {
            return Err(SteamError::Crypto(format!(
                "cloud file SHA-1 mismatch for {}: expected {}, got {}",
                entry.path, entry.sha1_hex, got_sha
            )));
        }
        let dst = resolve_ufs_cloud_path(ctx, &entry.path)?;
        validated.push((dst, entry, bytes.as_slice()));
    }

    // Mandatory Guardrail 1: SaveVault snapshot before PULL overwrite.
    let snapshot = if local_snapshot_dir.is_dir() {
        match create_snapshot_in_vault(
            vault_root,
            game_id,
            local_snapshot_dir,
            "pre_steam_cloud_pull",
            source_device,
            Some(false),
            "Auto snapshot before Steam Cloud PULL",
            20,
        ) {
            Ok(meta) => Some(meta),
            Err(msg) => {
                // Only proceed without snapshot when the local directory is genuinely empty.
                if msg.contains("为空") {
                    None
                } else {
                    return Err(SteamError::Io(format!("pre_steam_cloud_pull snapshot failed: {msg}")));
                }
            }
        }
    } else {
        None
    };

    let mut written = 0usize;
    for (dst, _entry, bytes) in validated {
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)?;
        }
        let tmp = dst.with_extension("mc_cloud_tmp");
        fs::write(&tmp, bytes)?;
        fs::rename(&tmp, &dst)?;
        written += 1;
    }

    Ok((snapshot, written))
}

/// Downloads a Steam Cloud file body (auto-unpacking ZIP if compressed) and checks SHA-1.
pub async fn download_cloud_file_bytes(
    client: &reqwest::Client,
    info: &CloudDownloadInfo,
    expected_sha1_hex: &str,
) -> Result<Vec<u8>, SteamError> {
    if info.encrypted {
        return Err(SteamError::Crypto(
            "encrypted Steam Cloud files are not supported".to_string(),
        ));
    }
    if info.file_size > MAX_CLOUD_FILE_BYTES || info.raw_size > MAX_CLOUD_FILE_BYTES {
        return Err(SteamError::InvalidInput(
            "Steam Cloud file exceeds 128 MiB limit".to_string(),
        ));
    }
    let url = info
        .https_url()
        .ok_or_else(|| SteamError::InvalidInput("invalid Steam Cloud download URL".to_string()))?;
    let mut req = client.get(&url);
    for (k, v) in &info.headers {
        req = req.header(k.as_str(), v.as_str());
    }
    let resp = req
        .send()
        .await
        .map_err(|e| SteamError::Network(format!("cloud download failed: {e}")))?;
    if !resp.status().is_success() {
        return Err(SteamError::Network(format!(
            "cloud download HTTP {}",
            resp.status()
        )));
    }
    let body = resp
        .bytes()
        .await
        .map_err(|e| SteamError::Network(format!("cloud download body: {e}")))?
        .to_vec();

    let decoded = if info.file_size != info.raw_size
        || (body.len() as u64 != info.raw_size && body.starts_with(b"PK\x03\x04"))
    {
        let mut arch = ZipArchive::new(Cursor::new(&body))
            .map_err(|e| SteamError::Protocol(format!("cloud zip open: {e}")))?;
        let mut entry = arch
            .by_index(0)
            .map_err(|e| SteamError::Protocol(format!("cloud zip entry: {e}")))?;
        let mut buf = Vec::with_capacity(entry.size() as usize);
        entry
            .read_to_end(&mut buf)
            .map_err(|e| SteamError::Protocol(format!("cloud zip read: {e}")))?;
        buf
    } else {
        body
    };

    if !expected_sha1_hex.is_empty() && !sha1_hex(&decoded).eq_ignore_ascii_case(expected_sha1_hex) {
        return Err(SteamError::Crypto(
            "downloaded Steam Cloud file SHA-1 mismatch".to_string(),
        ));
    }
    Ok(decoded)
}

/// Uploads chunk blocks returned by `Cloud.ClientBeginFileUpload#1`.
pub async fn upload_cloud_file_blocks(
    client: &reqwest::Client,
    data: &[u8],
    blocks: &[CloudUploadBlock],
) -> Result<Vec<u16>, SteamError> {
    let mut statuses = Vec::with_capacity(blocks.len());
    for blk in blocks {
        let url = blk
            .https_url()
            .ok_or_else(|| SteamError::InvalidInput("invalid Steam Cloud upload URL".to_string()))?;
        let payload = if !blk.explicit_body.is_empty() {
            blk.explicit_body.clone()
        } else {
            let start = blk.offset as usize;
            let end = start.saturating_add(blk.length as usize);
            if end > data.len() {
                return Err(SteamError::InvalidInput(
                    "upload block range exceeds file length".to_string(),
                ));
            }
            data[start..end].to_vec()
        };
        let mut req = if blk.http_method == 3 {
            client.post(&url)
        } else {
            client.put(&url)
        };
        for (k, v) in &blk.headers {
            req = req.header(k.as_str(), v.as_str());
        }
        let resp = req
            .body(payload)
            .send()
            .await
            .map_err(|e| SteamError::Network(format!("cloud upload failed: {e}")))?;
        let code = resp.status().as_u16();
        statuses.push(code);
        if !(200..300).contains(&code) {
            return Err(SteamError::Network(format!("cloud upload HTTP {code}")));
        }
    }
    Ok(statuses)
}

/// Executes a pre-launch cloud check future with a hard ceiling `<= 3.5s`.
/// Returns `Ok(Some(v))` on success, or `Ok(None)` when skipped by timeout.
pub async fn run_with_prelaunch_timeout<F, T>(timeout_ms: u64, fut: F) -> Result<Option<T>, SteamError>
where
    F: std::future::Future<Output = Result<T, SteamError>>,
{
    let capped = Duration::from_millis(timeout_ms.clamp(1, PRE_LAUNCH_MAX_TIMEOUT_MS));
    match tokio::time::timeout(capped, fut).await {
        Ok(res) => res.map(Some),
        Err(_) => Ok(None),
    }
}

pub fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::save_vault::list_snapshots_in_vault;
    use crate::steam::manifest::{parse_pics_appinfo_vdf, UfsPathTransform};

    #[test]
    fn test_sha1_rfc_vector() {
        assert_eq!(
            sha1_hex(b"abc"),
            "a9993e364706816aba3e25717850c26c9cd0d89d"
        );
        assert_eq!(
            sha1_hex(b""),
            "da39a3ee5e6b4b0d3255bfef95601890afd80709"
        );
    }

    #[test]
    fn test_ufs_path_mapping_x86_and_arm_and_traversal_reject() {
        let tmp = std::env::temp_dir().join(format!("mb_cloud_ufs_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let prefix = tmp.join("prefix");
        let game = tmp.join("game");
        let docs = tmp.join("docs");
        let app_sup = tmp.join("app_sup");
        fs::create_dir_all(prefix.join("drive_c/users/steamuser")).unwrap();
        fs::create_dir_all(&game).unwrap();

        let vdf = r#"
        "appinfo" {
            "common" { "name" "TestGame" "workshop_visible" "1" }
            "ufs" {
                "quota" "104857600"
                "maxnumfiles" "50"
                "savefiles" {
                    "0" { "root" "WinAppDataRoaming" "path" "TestGame/{64BitSteamID}" "pattern" "*.sav" "recursive" "1" }
                }
                "rootoverrides" {
                    "0" {
                        "root" "WinAppDataRoaming"
                        "os" "MacOS"
                        "oscompare" "="
                        "useinstead" "MacAppSupport"
                        "addpath" "TestGameMac"
                        "pathtransforms" {
                            "0" { "find" "win_saves" "replace" "mac_saves" }
                        }
                    }
                }
            }
        }"#;
        let info = parse_pics_appinfo_vdf(12345, vdf);
        assert!(info.workshop_visible);
        assert_eq!(info.ufs.savefiles.len(), 1);
        assert_eq!(info.ufs.rootoverrides.len(), 1);

        let x86_ctx = UfsPathContext {
            app_id: 12345,
            steam_id: 76561198000000001,
            mode: BootArchMode::X86Madeira,
            game_dir: game.clone(),
            wine_prefix_dir: Some(prefix.clone()),
            sandbox_docs_dir: None,
            sandbox_app_support_dir: None,
            overrides: info.ufs.rootoverrides.clone(),
        };
        let p_x86 = resolve_ufs_cloud_path(&x86_ctx, "%WinAppDataRoaming%TestGame/{64BitSteamID}/slot1.sav").unwrap();
        assert!(p_x86.ends_with("drive_c/users/steamuser/AppData/Roaming/TestGame/76561198000000001/slot1.sav"));

        let arm_ctx = UfsPathContext {
            app_id: 12345,
            steam_id: 76561198000000001,
            mode: BootArchMode::ArmNative,
            game_dir: game.clone(),
            wine_prefix_dir: None,
            sandbox_docs_dir: Some(docs),
            sandbox_app_support_dir: Some(app_sup.clone()),
            overrides: vec![UfsRootOverride {
                root: "WinAppDataRoaming".to_string(),
                os: "MacOS".to_string(),
                oscompare: "=".to_string(),
                useinstead: "MacAppSupport".to_string(),
                addpath: "TestGameMac".to_string(),
                pathtransforms: vec![UfsPathTransform {
                    find: "win_saves".to_string(),
                    replace: "mac_saves".to_string(),
                }],
            }],
        };
        let p_arm = resolve_ufs_cloud_path(&arm_ctx, "%WinAppDataRoaming%win_saves/slot1.sav").unwrap();
        assert!(p_arm.starts_with(&app_sup));
        assert!(p_arm.ends_with("TestGameMac/mac_saves/slot1.sav"));

        let p_rem = resolve_ufs_cloud_path(&arm_ctx, "progress.save").unwrap();
        assert!(p_rem.ends_with("steam_remote_storage/12345/progress.save"));

        assert!(matches!(
            resolve_ufs_cloud_path(&arm_ctx, "%WinAppDataRoaming%../../etc/passwd"),
            Err(SteamError::ZipSlip(_))
        ));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_empty_local_blocks_push_and_conflict_policies() {
        let cloud = vec![SteamCloudFileEntry {
            path: "slot1.sav".to_string(),
            sha1_hex: sha1_hex(b"cloud-v2"),
            timestamp: 200,
            size: 8,
            persist_state: 0,
        }];
        let plan_empty = plan_cloud_sync(&[], &cloud, None, &BTreeMap::new(), CloudConflictPolicy::PreferLocal);
        assert!(plan_empty.push_blocked_empty_local);
        assert!(plan_empty.to_upload.is_empty());
        assert_eq!(plan_empty.status, "blocked_empty_local");

        let local = vec![LocalCloudFileEntry {
            cloud_path: "slot1.sav".to_string(),
            local_path: PathBuf::from("/tmp/slot1.sav"),
            sha1_hex: sha1_hex(b"local-v2"),
            timestamp: 210,
            size: 8,
        }];
        let mut base = BTreeMap::new();
        base.insert("slot1.sav".to_string(), sha1_hex(b"common-v1"));

        let p_prompt = plan_cloud_sync(&local, &cloud, None, &base, CloudConflictPolicy::Prompt);
        assert_eq!(p_prompt.status, "conflict");
        let p_cloud = plan_cloud_sync(&local, &cloud, None, &base, CloudConflictPolicy::PreferCloud);
        assert_eq!(p_cloud.status, "pull");
        assert_eq!(p_cloud.to_download, vec!["slot1.sav"]);
        let p_local = plan_cloud_sync(&local, &cloud, None, &base, CloudConflictPolicy::PreferLocal);
        assert_eq!(p_local.status, "push");
        assert_eq!(p_local.to_upload, vec!["slot1.sav"]);
        let p_skip = plan_cloud_sync(&local, &cloud, None, &base, CloudConflictPolicy::Skip);
        assert_eq!(p_skip.status, "skipped");
        assert!(p_skip.to_download.is_empty() && p_skip.to_upload.is_empty());
    }

    #[test]
    fn test_pull_creates_savevault_snapshot_and_remotecache_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("mb_cloud_pull_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let game = tmp.join("game");
        let vault = tmp.join("vault");
        let ctx = UfsPathContext {
            app_id: 999,
            steam_id: 1,
            mode: BootArchMode::ArmNative,
            game_dir: game.clone(),
            wine_prefix_dir: None,
            sandbox_docs_dir: None,
            sandbox_app_support_dir: None,
            overrides: vec![],
        };
        let remote = ctx.remote_storage_dir();
        fs::create_dir_all(&remote).unwrap();
        fs::write(remote.join("slot1.sav"), b"old-local-data").unwrap();

        let new_bytes = b"fresh-cloud-data".to_vec();
        let entry = SteamCloudFileEntry {
            path: "slot1.sav".to_string(),
            sha1_hex: sha1_hex(&new_bytes),
            timestamp: 123456,
            size: new_bytes.len() as u64,
            persist_state: 0,
        };
        let (snap, written) = execute_cloud_pull_with_snapshot(
            &ctx,
            &vault,
            "game_999",
            &remote,
            "ipad-test",
            &[(entry, new_bytes.clone())],
        )
        .unwrap();
        assert_eq!(written, 1);
        let snap = snap.expect("pre_steam_cloud_pull snapshot must be created");
        assert_eq!(snap.reason, "pre_steam_cloud_pull");
        assert_eq!(list_snapshots_in_vault(&vault, "game_999").len(), 1);
        assert_eq!(fs::read(remote.join("slot1.sav")).unwrap(), new_bytes);

        let rc = RemoteCacheVdf {
            app_id: 999,
            change_number: 42,
            os_type: 0,
            files: vec![RemoteCacheFileEntry {
                name: "slot1.sav".to_string(),
                root: 0,
                size: new_bytes.len() as u64,
                localtime: 123456,
                time: 123456,
                remotetime: 123456,
                sha: sha1_hex(&new_bytes),
                syncstate: 1,
                persiststate: 0,
                platformstosync2: -1,
            }],
        };
        let vdf_path = write_remotecache_vdf(&remote, &rc).unwrap();
        let parsed = parse_remotecache_vdf(&fs::read_to_string(&vdf_path).unwrap()).unwrap();
        assert_eq!(parsed, rc);
        let _ = fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn test_prelaunch_timeout_fast_skip() {
        let start = std::time::Instant::now();
        let res = run_with_prelaunch_timeout(80, async {
            tokio::time::sleep(Duration::from_secs(5)).await;
            Ok::<_, SteamError>(42u32)
        })
        .await
        .unwrap();
        assert!(res.is_none());
        assert!(start.elapsed() < Duration::from_secs(2));
    }
}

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

    pub fn effective_url(&self) -> Option<String> {
        if self.url_host.is_empty()
            || self.url_host.contains('/')
            || self.url_host.contains('@')
        {
            return None;
        }
        let is_loopback = self.url_host.starts_with("127.0.0.1")
            || self.url_host.starts_with("localhost");
        let scheme = if !self.use_https && is_loopback {
            "http"
        } else {
            "https"
        };
        let path = if self.url_path.starts_with('/') {
            self.url_path.clone()
        } else {
            format!("/{}", self.url_path)
        };
        Some(format!("{scheme}://{}{}", self.url_host, path))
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

    pub fn effective_url(&self) -> Option<String> {
        if self.url_host.is_empty()
            || self.url_host.contains('/')
            || self.url_host.contains('@')
        {
            return None;
        }
        let is_loopback = self.url_host.starts_with("127.0.0.1")
            || self.url_host.starts_with("localhost");
        let scheme = if !self.use_https && is_loopback {
            "http"
        } else {
            "https"
        };
        let path = if self.url_path.starts_with('/') {
            self.url_path.clone()
        } else {
            format!("/{}", self.url_path)
        };
        Some(format!("{scheme}://{}{}", self.url_host, path))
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
            2 => info.file_size = val.as_u64().unwrap_or(0),
            3 => info.raw_size = val.as_u64().unwrap_or(0),
            7 => info.url_host = val.as_str().unwrap_or_default(),
            8 => info.url_path = val.as_str().unwrap_or_default(),
            9 => info.use_https = val.as_bool().unwrap_or(true),
            10 => {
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
            11 => info.encrypted = val.as_bool().unwrap_or(false),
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
    cell_id: u32,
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
    w.write_uint32(9, cell_id);
    w.write_uint64(13, upload_batch_id);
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
    w.write_string(2, "MachBox-iOS");
    for f in files {
        w.write_string(3, f);
    }
    w.write_uint64(5, 0x4D61_6368_426F_7801);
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

/// Returns true when a Wine user profile directory contains real game/save content
/// (ignoring default empty Wine skeleton directories like `Microsoft`, `Windows`, `Start Menu`).
fn user_dir_has_real_game_data(user_dir: &Path) -> bool {
    let is_real_entry = |name: &str| -> bool {
        if name.starts_with('.') {
            return false;
        }
        !matches!(
            name.to_ascii_lowercase().as_str(),
            "microsoft"
                | "windows"
                | "start menu"
                | "programs"
                | "temp"
                | "application data"
                | "local settings"
                | "desktop"
                | "downloads"
                | "music"
                | "pictures"
                | "videos"
                | "documents"
                | "saved games"
                | "appdata"
        )
    };
    let check_dir = |dir: &Path| -> bool {
        let Ok(rd) = fs::read_dir(dir) else {
            return false;
        };
        rd.flatten().any(|e| {
            let n = e.file_name().to_string_lossy().into_owned();
            is_real_entry(&n)
        })
    };
    check_dir(&user_dir.join("AppData").join("Roaming"))
        || check_dir(&user_dir.join("AppData").join("Local"))
        || check_dir(&user_dir.join("AppData").join("LocalLow"))
        || check_dir(&user_dir.join("Documents"))
        || check_dir(&user_dir.join("Saved Games"))
}

/// Detects the Windows profile folder name from Wine `system.reg` / prefix layout.
/// Prioritizes candidates (`mythic`, `mobile`, `steamuser`) that actually contain game/save data
/// so both `enumerate_ufs_local_saves` and `resolve_ufs_cloud_path` agree on the same user dir.
pub fn detect_wine_profile_user(prefix: &Path) -> String {
    let users_dir = prefix.join("drive_c").join("users");
    for cand in ["mythic", "mobile", "steamuser"] {
        let cand_dir = users_dir.join(cand);
        if cand_dir.is_dir() && user_dir_has_real_game_data(&cand_dir) {
            return cand.to_string();
        }
    }

    let mobile_dir = users_dir.join("mobile");
    let mobile_has_saves = mobile_dir.join("Documents").is_dir()
        || mobile_dir.join("AppData").join("LocalLow").is_dir();

    let reg_path = prefix.join("system.reg");
    let mut reg_match: Option<String> = None;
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
                            reg_match = Some((*name).to_string());
                            break;
                        }
                    }
                }
            }
        }
    }
    if let Some(name) = reg_match {
        let is_placeholder = name.eq_ignore_ascii_case("madeira")
            || name.eq_ignore_ascii_case("mythic");
        if !(is_placeholder && mobile_has_saves) && users_dir.join(&name).is_dir() {
            return name;
        }
    }
    if mobile_dir.is_dir() {
        return "mobile".to_string();
    }
    if users_dir.join("mythic").is_dir() {
        return "mythic".to_string();
    }
    if users_dir.join("steamuser").is_dir() {
        return "steamuser".to_string();
    }
    if let Ok(entries) = fs::read_dir(&users_dir) {
        let mut names: Vec<String> = entries
            .flatten()
            .filter(|e| e.file_type().map(|t| t.is_dir()).unwrap_or(false))
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .filter(|n| !n.starts_with('.') && !n.eq_ignore_ascii_case("Public"))
            .collect();
        names.sort();
        if let Some(first) = names.into_iter().next() {
            return first;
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

fn canonical_ufs_root(root: &str) -> &str {
    for cand in [
        "GameInstall",
        "WinMyDocuments",
        "WinAppDataLocal",
        "WinAppDataLocalLow",
        "WinAppDataRoaming",
        "WinSavedGames",
        "MacAppSupport",
        "MacDocuments",
    ] {
        if cand.eq_ignore_ascii_case(root) {
            return cand;
        }
    }
    root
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

    // Strip separator right after `%Root%` (e.g. `%WinAppDataRoaming%/SEGA/...`),
    // while continuing to reject rootless absolute paths and `..` traversal.
    if root_opt.is_some() {
        rest = rest.trim_start_matches(['/', '\\']).to_string();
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

pub fn normalize_cloud_path_key(raw: &str, steam_id: u64) -> String {
    let expanded = if steam_id > 0 {
        expand_steam_tokens(raw, steam_id)
    } else {
        raw.replace('\\', "/")
    };
    let mut collapsed = String::with_capacity(expanded.len());
    let mut prev_slash = false;
    for ch in expanded.chars() {
        if ch == '/' {
            if !prev_slash {
                collapsed.push('/');
            }
            prev_slash = true;
        } else {
            collapsed.push(ch);
            prev_slash = false;
        }
    }
    let (root_opt, rest) = split_cloud_root(&collapsed);
    if let Some(root) = root_opt {
        let clean = rest.trim_start_matches('/').trim_end_matches('/');
        format!("%{}%{}", root.to_ascii_lowercase(), clean.to_ascii_lowercase())
    } else {
        collapsed.trim_start_matches('/').trim_end_matches('/').to_ascii_lowercase()
    }
}

fn collect_files_recursive(
    base: &Path,
    cur: &Path,
    pattern: &str,
    recursive: bool,
    cloud_prefix: &str,
    steam_id: u64,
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
                collect_files_recursive(base, &path, pattern, recursive, cloud_prefix, steam_id, out);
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
            normalize_cloud_path_key(&cloud_path, steam_id),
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
            format!("%{}%", canonical_ufs_root(&rule.root))
        } else {
            let expanded = expand_steam_tokens(&rule.path, ctx.steam_id);
            let clean = expanded.replace('\\', "/").trim_matches('/').to_string();
            format!("%{}%{}", canonical_ufs_root(&rule.root), clean)
        };
        collect_files_recursive(&dir, &dir, &rule.pattern, rule.recursive, &prefix, ctx.steam_id, &mut map);
    }

    let remote_dir = ctx.remote_storage_dir();
    if remote_dir.is_dir() {
        collect_files_recursive(&remote_dir, &remote_dir, "*", true, "", ctx.steam_id, &mut map);
    }

    if let Some(legacy_dir) = ctx.legacy_bridge_save_dir() {
        if legacy_dir != remote_dir && legacy_dir.is_dir() {
            collect_files_recursive(&legacy_dir, &legacy_dir, "*", true, "", ctx.steam_id, &mut map);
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
    plan_cloud_sync_for_steam_id(local_files, cloud_files, last_synced_manifest_sha, baseline_shas, policy, 0)
}

pub fn plan_cloud_sync_for_steam_id(
    local_files: &[LocalCloudFileEntry],
    cloud_files: &[SteamCloudFileEntry],
    last_synced_manifest_sha: Option<&str>,
    baseline_shas: &BTreeMap<String, String>,
    policy: CloudConflictPolicy,
    steam_id: u64,
) -> CloudSyncPlan {
    let active_cloud: Vec<&SteamCloudFileEntry> =
        cloud_files.iter().filter(|f| f.persist_state == 0).collect();

    let total_local_bytes: u64 = local_files.iter().map(|f| f.size).sum();
    let total_cloud_bytes: u64 = active_cloud.iter().map(|f| f.size).sum();

    let local_manifest_sha = compute_manifest_sha256(
        &local_files
            .iter()
            .map(|f| (normalize_cloud_path_key(&f.cloud_path, steam_id), f.sha1_hex.clone(), f.size))
            .collect::<Vec<_>>(),
    );
    let cloud_manifest_sha = compute_manifest_sha256(
        &active_cloud
            .iter()
            .map(|f| (normalize_cloud_path_key(&f.path, steam_id), f.sha1_hex.clone(), f.size))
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
        local_map.insert(normalize_cloud_path_key(&f.cloud_path, steam_id), f);
    }
    let mut cloud_map: BTreeMap<String, &SteamCloudFileEntry> = BTreeMap::new();
    for f in &active_cloud {
        cloud_map.insert(normalize_cloud_path_key(&f.path, steam_id), *f);
    }
    let norm_base: BTreeMap<String, String> = baseline_shas
        .iter()
        .map(|(k, v)| (normalize_cloud_path_key(k, steam_id), v.to_ascii_lowercase()))
        .collect();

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
        let base = norm_base
            .get(&key)
            .cloned()
            .or_else(|| {
                loc.and_then(|l| norm_base.get(&normalize_cloud_path_key(&l.cloud_path, steam_id)).cloned())
            });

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
    let mut snapshot_dir_cand = if local_snapshot_dir.is_dir() {
        Some(local_snapshot_dir.to_path_buf())
    } else {
        None
    };
    if snapshot_dir_cand.as_ref().map(|d| dir_has_regular_files(d)).unwrap_or(false) == false {
        for (dst, _, _) in &validated {
            if dst.is_file() {
                if let Some(parent) = dst.parent() {
                    if parent.is_dir() && dir_has_regular_files(parent) {
                        snapshot_dir_cand = Some(parent.to_path_buf());
                        break;
                    }
                }
            }
        }
    }
    let snapshot = if let Some(ref snap_dir) = snapshot_dir_cand {
        match create_snapshot_in_vault(
            vault_root,
            game_id,
            snap_dir,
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

    let legacy_dir = if ctx.mode == BootArchMode::X86Madeira {
        ctx.legacy_bridge_save_dir()
    } else {
        None
    };
    let remote_dir = ctx.remote_storage_dir();

    let mut written = 0usize;
    for (dst, entry, bytes) in validated {
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)?;
        }
        let tmp = dst.with_extension("mc_cloud_tmp");
        fs::write(&tmp, bytes)?;
        fs::rename(&tmp, &dst)?;
        written += 1;

        // Keep legacy MachBoxSteamSaves/<appid>/remote aligned for root-less remote storage files.
        if let Some(ref leg) = legacy_dir {
            if split_cloud_root(&entry.path).0.is_none() && leg != &remote_dir {
                let is_same = fs::canonicalize(leg).ok().is_some()
                    && fs::canonicalize(leg).ok() == fs::canonicalize(&remote_dir).ok();
                if !is_same {
                    if let Ok(rel) = dst.strip_prefix(&remote_dir) {
                        let mirror = leg.join(rel);
                        if let Some(mp) = mirror.parent() {
                            let _ = fs::create_dir_all(mp);
                        }
                        let mtmp = mirror.with_extension("mc_cloud_tmp");
                        if fs::write(&mtmp, bytes).is_ok() {
                            let _ = fs::rename(&mtmp, &mirror);
                        }
                    }
                }
            }
        }
    }

    Ok((snapshot, written))
}

fn dir_has_regular_files(dir: &Path) -> bool {
    let Ok(entries) = fs::read_dir(dir) else {
        return false;
    };
    for ent in entries.flatten() {
        let p = ent.path();
        let name = ent.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') || name.eq_ignore_ascii_case("remotecache.vdf") {
            continue;
        }
        if let Ok(meta) = ent.metadata() {
            if meta.is_file() && meta.len() > 0 {
                return true;
            }
            if meta.is_dir() && dir_has_regular_files(&p) {
                return true;
            }
        }
    }
    false
}

/// Persisted PICS `ufs` rule cache path (`<game_dir>/.machbox_ufs_<appid>.json`).
pub fn ufs_cache_path(game_dir: &Path, app_id: u32) -> PathBuf {
    game_dir.join(format!(".machbox_ufs_{app_id}.json"))
}

pub fn load_cached_ufs(game_dir: &Path, app_id: u32) -> Option<PicsUfsInfo> {
    let raw = fs::read_to_string(ufs_cache_path(game_dir, app_id)).ok()?;
    serde_json::from_str(&raw).ok()
}

pub fn save_cached_ufs(game_dir: &Path, app_id: u32, ufs: &PicsUfsInfo) -> Result<PathBuf, SteamError> {
    fs::create_dir_all(game_dir)?;
    let path = ufs_cache_path(game_dir, app_id);
    let tmp = path.with_extension("json.tmp");
    let data = serde_json::to_vec_pretty(ufs)
        .map_err(|e| SteamError::Protocol(format!("serialize ufs cache: {e}")))?;
    fs::write(&tmp, data)?;
    fs::rename(&tmp, &path)?;
    Ok(path)
}

/// Persisted Steam Cloud sync state (`<game_dir>/.machbox_cloud_state_<appid>.json`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudSyncState {
    pub app_id: u32,
    #[serde(default)]
    pub steam_id: u64,
    #[serde(default)]
    pub change_number: u64,
    #[serde(default)]
    pub last_synced_manifest_sha: String,
    #[serde(default)]
    pub baseline_shas: BTreeMap<String, String>,
    #[serde(default)]
    pub updated_at: u64,
}

pub fn cloud_state_path(game_dir: &Path, app_id: u32) -> PathBuf {
    game_dir.join(format!(".machbox_cloud_state_{app_id}.json"))
}

pub fn load_cloud_sync_state(game_dir: &Path, app_id: u32) -> CloudSyncState {
    fs::read_to_string(cloud_state_path(game_dir, app_id))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or(CloudSyncState {
            app_id,
            ..Default::default()
        })
}

pub fn save_cloud_sync_state(game_dir: &Path, state: &CloudSyncState) -> Result<PathBuf, SteamError> {
    fs::create_dir_all(game_dir)?;
    let path = cloud_state_path(game_dir, state.app_id);
    let tmp = path.with_extension("json.tmp");
    let data = serde_json::to_vec_pretty(state)
        .map_err(|e| SteamError::Protocol(format!("serialize cloud state: {e}")))?;
    fs::write(&tmp, data)?;
    fs::rename(&tmp, &path)?;
    Ok(path)
}

/// Result returned by end-to-end Steam Cloud sync execution (`PULL` / `PUSH`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudFileDigest {
    pub path: String,
    pub bytes: u64,
    pub sha1_hex: String,
    pub host: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudExecutionReport {
    pub ok: bool,
    pub status: String,
    pub direction: String,
    pub app_id: u32,
    pub steam_id: u64,
    pub change_number: u64,
    pub ufs_source: String,
    pub ufs_rule_count: usize,
    pub downloaded_count: usize,
    pub downloaded_bytes: u64,
    pub uploaded_count: usize,
    pub uploaded_bytes: u64,
    pub download_hosts: Vec<String>,
    pub upload_hosts: Vec<String>,
    pub file_digests: Vec<CloudFileDigest>,
    pub snapshot_id: Option<String>,
    pub snapshot_reason: Option<String>,
    pub last_synced_manifest_sha: Option<String>,
    pub error: Option<String>,
    pub plan: CloudSyncPlan,
}

fn update_remotecache_after_sync(
    remote_dir: &Path,
    app_id: u32,
    change_number: u64,
    entries: &[LocalCloudFileEntry],
) {
    let mut files = Vec::new();
    let now = now_unix_secs();
    for e in entries {
        if split_cloud_root(&e.cloud_path).0.is_none() {
            files.push(RemoteCacheFileEntry {
                name: e.cloud_path.clone(),
                root: 0,
                size: e.size,
                localtime: if e.timestamp > 0 { e.timestamp } else { now },
                time: if e.timestamp > 0 { e.timestamp } else { now },
                remotetime: if e.timestamp > 0 { e.timestamp } else { now },
                sha: e.sha1_hex.clone(),
                syncstate: 1,
                persiststate: 0,
                platformstosync2: -1,
            });
        }
    }
    if !files.is_empty() || remote_dir.is_dir() {
        let rc = RemoteCacheVdf {
            app_id,
            change_number,
            os_type: 0,
            files,
        };
        let _ = write_remotecache_vdf(remote_dir, &rc);
    }
}

/// Executes a real end-to-end Steam Cloud sync over an authenticated CM backend + HTTPS client.
/// Never fakes success with a local snapshot — real errors propagate with `ok: false`.
pub async fn execute_cloud_sync_with_cm(
    ctx_in: &UfsPathContext,
    ufs_override: Option<PicsUfsInfo>,
    vault_root: &Path,
    game_id: &str,
    source_device: &str,
    direction: &str,
    policy: CloudConflictPolicy,
    backend: &super::cm::LiveSteamCmBackend,
    http_client: &reqwest::Client,
) -> CloudExecutionReport {
    use super::cm::SteamBackend as _;

    let dir_norm = direction.trim().to_ascii_lowercase();
    let mut report = CloudExecutionReport {
        ok: false,
        status: "error".to_string(),
        direction: dir_norm.clone(),
        app_id: ctx_in.app_id,
        steam_id: ctx_in.steam_id,
        ..Default::default()
    };

    // 1. Resolve PICS ufs rules (prefer live PICS, fall back to cache on disk).
    let (ufs, ufs_source) = if let Some(u) = ufs_override.filter(|u| !u.savefiles.is_empty() || !u.rootoverrides.is_empty()) {
        let _ = save_cached_ufs(&ctx_in.game_dir, ctx_in.app_id, &u);
        (u, "request".to_string())
    } else {
        match tokio::time::timeout(
            Duration::from_secs(6),
            backend.fetch_pics_appinfo(ctx_in.app_id),
        )
        .await
        {
            Ok(Ok(info)) => {
                let _ = save_cached_ufs(&ctx_in.game_dir, ctx_in.app_id, &info.ufs);
                (info.ufs, "pics_live".to_string())
            }
            _ => match load_cached_ufs(&ctx_in.game_dir, ctx_in.app_id) {
                Some(cached) => (cached, "cache".to_string()),
                None => (PicsUfsInfo::default(), "none".to_string()),
            },
        }
    };
    report.ufs_source = ufs_source;
    report.ufs_rule_count = ufs.savefiles.len();

    let mut ctx = ctx_in.clone();
    if ctx.overrides.is_empty() && !ufs.rootoverrides.is_empty() {
        ctx.overrides = ufs.rootoverrides.clone();
    }

    // 2. Load previous sync state & fetch live Cloud changelist.
    let mut state = load_cloud_sync_state(&ctx.game_dir, ctx.app_id);
    let cl_req = encode_get_app_file_changelist_req(ctx.app_id, 0);
    let cl_resp_bytes = match backend
        .call_service_method_checked("Cloud.GetAppFileChangelist#1", cl_req)
        .await
    {
        Ok(b) => b,
        Err(e) => {
            report.status = "error".to_string();
            report.error = Some(format!("GetAppFileChangelist failed: {e}"));
            return report;
        }
    };
    let cloud_list = match decode_get_app_file_changelist_resp(&cl_resp_bytes) {
        Ok(l) => l,
        Err(e) => {
            report.status = "error".to_string();
            report.error = Some(format!("decode GetAppFileChangelist failed: {e}"));
            return report;
        }
    };
    report.change_number = cloud_list.change_number;

    // 3. Enumerate local saves across UFS rules + remote_storage + legacy bridge dir.
    let local_files = enumerate_ufs_local_saves(&ctx, &ufs);
    let last_sha_opt = if state.last_synced_manifest_sha.is_empty() {
        None
    } else {
        Some(state.last_synced_manifest_sha.as_str())
    };
    let plan = plan_cloud_sync_for_steam_id(
        &local_files,
        &cloud_list.files,
        last_sha_opt,
        &state.baseline_shas,
        policy,
        ctx.steam_id,
    );
    report.plan = plan.clone();

    // Decide actual pull/push sets.
    let do_pull = match dir_norm.as_str() {
        "pull" => true,
        "push" => false,
        _ => plan.status == "pull" || plan.status == "both",
    };
    let do_push = match dir_norm.as_str() {
        "push" => true,
        "pull" => false,
        _ => plan.status == "push" || plan.status == "both",
    };

    if dir_norm == "auto" && plan.status == "conflict" {
        report.ok = true;
        report.status = "conflict".to_string();
        return report;
    }
    if dir_norm == "auto" && plan.status == "skipped" {
        report.ok = true;
        report.status = "skipped".to_string();
        return report;
    }

    // 4. Real PULL via Cloud.ClientFileDownload#1 + HTTPS GET + ZIP unpack + SHA-1 + SaveVault snapshot.
    if do_pull {
        let targets: Vec<SteamCloudFileEntry> = if dir_norm == "pull" {
            if !plan.to_download.is_empty() {
                cloud_list
                    .files
                    .iter()
                    .filter(|f| f.persist_state == 0 && plan.to_download.iter().any(|p| p.eq_ignore_ascii_case(&f.path)))
                    .cloned()
                    .collect()
            } else {
                cloud_list
                    .files
                    .iter()
                    .filter(|f| f.persist_state == 0)
                    .cloned()
                    .collect()
            }
        } else {
            cloud_list
                .files
                .iter()
                .filter(|f| f.persist_state == 0 && plan.to_download.iter().any(|p| p.eq_ignore_ascii_case(&f.path)))
                .cloned()
                .collect()
        };

        if !targets.is_empty() {
            let mut incoming: Vec<(SteamCloudFileEntry, Vec<u8>)> = Vec::with_capacity(targets.len());
            for entry in &targets {
                let dl_req = encode_client_file_download_req(ctx.app_id, &entry.path);
                let dl_resp = match backend
                    .call_service_method_checked("Cloud.ClientFileDownload#1", dl_req)
                    .await
                {
                    Ok(b) => b,
                    Err(e) => {
                        report.status = "error".to_string();
                        report.error = Some(format!("ClientFileDownload({}) failed: {e}", entry.path));
                        return report;
                    }
                };
                let dl_info = match decode_client_file_download_resp(&dl_resp) {
                    Ok(i) => i,
                    Err(e) => {
                        report.status = "error".to_string();
                        report.error = Some(format!("decode ClientFileDownload({}) failed: {e}", entry.path));
                        return report;
                    }
                };
                if dl_info.url_host.is_empty() {
                    report.status = "error".to_string();
                    report.error = Some(format!("Cloud.ClientFileDownload({}) returned empty url_host", entry.path));
                    return report;
                }
                let bytes = match download_cloud_file_bytes(http_client, &dl_info, &entry.sha1_hex).await {
                    Ok(b) => b,
                    Err(e) => {
                        report.status = "error".to_string();
                        report.error = Some(format!("download {} from {} failed: {e}", entry.path, dl_info.url_host));
                        return report;
                    }
                };
                let digest = sha1_hex(&bytes);
                if !report.download_hosts.contains(&dl_info.url_host) {
                    report.download_hosts.push(dl_info.url_host.clone());
                }
                report.downloaded_bytes += bytes.len() as u64;
                report.file_digests.push(CloudFileDigest {
                    path: entry.path.clone(),
                    bytes: bytes.len() as u64,
                    sha1_hex: digest,
                    host: dl_info.url_host.clone(),
                });
                incoming.push((entry.clone(), bytes));
            }

            let remote_dir = ctx.remote_storage_dir();
            match execute_cloud_pull_with_snapshot(
                &ctx,
                vault_root,
                game_id,
                &remote_dir,
                source_device,
                &incoming,
            ) {
                Ok((snap_opt, written)) => {
                    report.downloaded_count = written;
                    if let Some(meta) = snap_opt {
                        report.snapshot_id = Some(meta.id);
                        report.snapshot_reason = Some(meta.reason);
                    }
                }
                Err(e) => {
                    report.status = "error".to_string();
                    report.error = Some(format!("apply cloud pull failed: {e}"));
                    return report;
                }
            }

            let refreshed = enumerate_ufs_local_saves(&ctx, &ufs);
            update_remotecache_after_sync(&remote_dir, ctx.app_id, cloud_list.change_number, &refreshed);
            let mut next_baseline = state.baseline_shas.clone();
            for (e, b) in &incoming {
                next_baseline.insert(normalize_cloud_path_key(&e.path, ctx.steam_id), sha1_hex(b));
            }
            let new_sha = compute_manifest_sha256(
                &refreshed
                    .iter()
                    .map(|f| (normalize_cloud_path_key(&f.cloud_path, ctx.steam_id), f.sha1_hex.clone(), f.size))
                    .collect::<Vec<_>>(),
            );
            state.steam_id = ctx.steam_id;
            state.change_number = cloud_list.change_number;
            state.last_synced_manifest_sha = new_sha.clone();
            state.baseline_shas = next_baseline;
            state.updated_at = now_unix_secs();
            let _ = save_cloud_sync_state(&ctx.game_dir, &state);
            report.last_synced_manifest_sha = Some(new_sha);
        }
    }

    // 5. Real PUSH via BeginAppUploadBatch -> ClientBeginFileUpload -> HTTPS PUT/POST -> Commit -> Complete.
    if do_push {
        if plan.total_local_bytes == 0 {
            report.ok = false;
            report.status = "blocked_empty_local".to_string();
            report.error = Some("Empty local save directory (0 B); PUSH blocked to protect Steam Cloud saves".to_string());
            return report;
        }
        let upload_entries: Vec<LocalCloudFileEntry> = if !plan.to_upload.is_empty() {
            local_files
                .iter()
                .filter(|l| plan.to_upload.iter().any(|p| p.eq_ignore_ascii_case(&l.cloud_path)))
                .cloned()
                .collect()
        } else if dir_norm == "push" {
            // Explicit push with prefer_local: push all local saves whose SHA differs from cloud.
            local_files
                .iter()
                .filter(|l| {
                    !cloud_list.files.iter().any(|c| {
                        c.persist_state == 0
                            && c.path.eq_ignore_ascii_case(&l.cloud_path)
                            && c.sha1_hex.eq_ignore_ascii_case(&l.sha1_hex)
                    })
                })
                .cloned()
                .collect()
        } else {
            Vec::new()
        };

        if !upload_entries.is_empty() {
            let names: Vec<String> = upload_entries.iter().map(|e| e.cloud_path.clone()).collect();
            let batch_resp = match backend
                .call_service_method_checked(
                    "Cloud.BeginAppUploadBatch#1",
                    encode_begin_app_upload_batch_req(ctx.app_id, &names),
                )
                .await
            {
                Ok(b) => b,
                Err(e) => {
                    report.status = "error".to_string();
                    report.error = Some(format!("BeginAppUploadBatch failed: {e}"));
                    return report;
                }
            };
            let batch_id = decode_begin_app_upload_batch_resp(&batch_resp).unwrap_or(0);
            let mut batch_ok = true;
            let mut first_err: Option<String> = None;

            for entry in &upload_entries {
                let bytes = match fs::read(&entry.local_path) {
                    Ok(b) => b,
                    Err(e) => {
                        batch_ok = false;
                        first_err = Some(format!("read local save {} failed: {e}", entry.cloud_path));
                        break;
                    }
                };
                let sha = sha1_digest(&bytes);
                let sha_hex = hex::encode(sha);
                let begin_req = encode_client_begin_file_upload_req(
                    ctx.app_id,
                    &entry.cloud_path,
                    bytes.len() as u64,
                    &sha,
                    if entry.timestamp > 0 { entry.timestamp } else { now_unix_secs() },
                    backend.cell_id(),
                    batch_id,
                );
                let begin_resp = match backend
                    .call_service_method_checked("Cloud.ClientBeginFileUpload#1", begin_req)
                    .await
                {
                    Ok(b) => b,
                    Err(e) => {
                        batch_ok = false;
                        first_err = Some(format!("ClientBeginFileUpload({}) failed: {e}", entry.cloud_path));
                        break;
                    }
                };
                let (encrypt, blocks) = match decode_client_begin_file_upload_resp(&begin_resp) {
                    Ok(v) => v,
                    Err(e) => {
                        batch_ok = false;
                        first_err = Some(format!("decode ClientBeginFileUpload({}) failed: {e}", entry.cloud_path));
                        break;
                    }
                };
                if encrypt {
                    batch_ok = false;
                    first_err = Some(format!("Cloud upload requires unsupported encryption for {}", entry.cloud_path));
                    break;
                }
                if !blocks.is_empty() {
                    for blk in &blocks {
                        if !blk.url_host.is_empty() && !report.upload_hosts.contains(&blk.url_host) {
                            report.upload_hosts.push(blk.url_host.clone());
                        }
                    }
                    if let Err(e) = upload_cloud_file_blocks(http_client, &bytes, &blocks).await {
                        let _ = backend
                            .call_service_method(
                                "Cloud.ClientCommitFileUpload#1",
                                encode_client_commit_file_upload_req(ctx.app_id, &entry.cloud_path, &sha, false),
                            )
                            .await;
                        batch_ok = false;
                        first_err = Some(format!("upload {} failed: {e}", entry.cloud_path));
                        break;
                    }
                }
                match backend
                    .call_service_method_checked(
                        "Cloud.ClientCommitFileUpload#1",
                        encode_client_commit_file_upload_req(ctx.app_id, &entry.cloud_path, &sha, true),
                    )
                    .await
                {
                    Ok(commit_resp) => {
                        let mut cr = ProtoReader::new(&commit_resp);
                        let mut committed = false;
                        while let Ok(Some((cf, cv))) = cr.next_field() {
                            if cf == 1 {
                                committed = cv.as_bool().unwrap_or(false);
                            }
                        }
                        if !committed {
                            batch_ok = false;
                            first_err = Some(format!("ClientCommitFileUpload({}) returned file_committed=false", entry.cloud_path));
                            break;
                        }
                    }
                    Err(e) => {
                        batch_ok = false;
                        first_err = Some(format!("ClientCommitFileUpload({}) failed: {e}", entry.cloud_path));
                        break;
                    }
                }
                report.uploaded_count += 1;
                report.uploaded_bytes += bytes.len() as u64;
                let host = blocks
                    .first()
                    .map(|b| b.url_host.clone())
                    .unwrap_or_else(|| "steam-cloud-dedup".to_string());
                report.file_digests.push(CloudFileDigest {
                    path: entry.cloud_path.clone(),
                    bytes: bytes.len() as u64,
                    sha1_hex: sha_hex.clone(),
                    host,
                });
                state.baseline_shas.insert(normalize_cloud_path_key(&entry.cloud_path, ctx.steam_id), sha_hex);
            }

            let complete_eresult = if batch_ok { 1 } else { 2 };
            let complete_res = backend
                .call_service_method_checked(
                    "Cloud.CompleteAppUploadBatchBlocking#1",
                    encode_complete_app_upload_batch_req(ctx.app_id, batch_id, complete_eresult),
                )
                .await;
            if !batch_ok {
                report.status = "error".to_string();
                report.error = first_err;
                return report;
            }
            if let Err(e) = complete_res {
                report.status = "error".to_string();
                report.error = Some(format!("CompleteAppUploadBatchBlocking failed: {e}"));
                return report;
            }

            let remote_dir = ctx.remote_storage_dir();
            update_remotecache_after_sync(&remote_dir, ctx.app_id, cloud_list.change_number + 1, &local_files);
            let new_sha = compute_manifest_sha256(
                &local_files
                    .iter()
                    .map(|f| (normalize_cloud_path_key(&f.cloud_path, ctx.steam_id), f.sha1_hex.clone(), f.size))
                    .collect::<Vec<_>>(),
            );
            state.steam_id = ctx.steam_id;
            state.change_number = cloud_list.change_number + 1;
            state.last_synced_manifest_sha = new_sha.clone();
            state.updated_at = now_unix_secs();
            let _ = save_cloud_sync_state(&ctx.game_dir, &state);
            report.last_synced_manifest_sha = Some(new_sha);
        }
    }

    report.ok = true;
    report.status = if report.downloaded_count > 0 && report.uploaded_count > 0 {
        "both_synced".to_string()
    } else if report.downloaded_count > 0 {
        "pulled".to_string()
    } else if report.uploaded_count > 0 {
        "pushed".to_string()
    } else {
        "in_sync".to_string()
    };
    report
}

// ---------------------------------------------------------------------------
// Unified Steam Cloud inspect report (UI status bar + manifest sheet) &
// optional local mock HTTP gateway (exercises 100% of real UFS/SHA-1/SaveVault)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudInspectEntry {
    pub path: String,
    pub cloud_exists: bool,
    pub cloud_size: u64,
    pub cloud_timestamp: u64,
    pub cloud_sha1: String,
    pub local_path: String,
    pub local_exists: bool,
    pub local_size: u64,
    pub local_sha1: String,
    /// `"synced" | "cloud_newer" | "local_newer" | "conflict" | "cloud_only" | "local_only"`
    pub state: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudInspectReport {
    pub ok: bool,
    /// `"synced" | "cloud_newer" | "local_newer" | "cloud_empty" | "conflict" | "offline"`
    pub status: String,
    pub app_id: u32,
    pub steam_id: u64,
    pub change_number: u64,
    pub ufs_source: String,
    pub ufs_rule_count: usize,
    pub cloud_file_count: usize,
    pub cloud_total_bytes: u64,
    pub local_file_count: usize,
    pub local_total_bytes: u64,
    pub remote_storage_dir: String,
    pub wine_prefix_dir: Option<String>,
    pub checked_at: u64,
    pub last_synced_at: u64,
    pub source: String,
    pub error: Option<String>,
    pub entries: Vec<CloudInspectEntry>,
}

pub fn build_cloud_inspect_report(
    ctx: &UfsPathContext,
    ufs: &PicsUfsInfo,
    ufs_source: &str,
    cloud_list: &CloudFileListResponse,
    state: &CloudSyncState,
    source: &str,
) -> CloudInspectReport {
    let active_cloud: Vec<&SteamCloudFileEntry> =
        cloud_list.files.iter().filter(|f| f.persist_state == 0).collect();
    let local_files = enumerate_ufs_local_saves(ctx, ufs);
    let last_sha_opt = if state.last_synced_manifest_sha.is_empty() {
        None
    } else {
        Some(state.last_synced_manifest_sha.as_str())
    };
    let plan = plan_cloud_sync_for_steam_id(
        &local_files,
        &cloud_list.files,
        last_sha_opt,
        &state.baseline_shas,
        CloudConflictPolicy::Prompt,
        ctx.steam_id,
    );

    let mut local_map: BTreeMap<String, &LocalCloudFileEntry> = BTreeMap::new();
    for f in &local_files {
        local_map.insert(normalize_cloud_path_key(&f.cloud_path, ctx.steam_id), f);
    }
    let mut cloud_map: BTreeMap<String, &SteamCloudFileEntry> = BTreeMap::new();
    for f in &active_cloud {
        cloud_map.insert(normalize_cloud_path_key(&f.path, ctx.steam_id), *f);
    }
    let norm_base: BTreeMap<String, String> = state
        .baseline_shas
        .iter()
        .map(|(k, v)| (normalize_cloud_path_key(k, ctx.steam_id), v.to_ascii_lowercase()))
        .collect();

    let mut keys: Vec<String> = local_map.keys().chain(cloud_map.keys()).cloned().collect();
    keys.sort();
    keys.dedup();

    let mut entries = Vec::with_capacity(keys.len());
    let mut has_conflict = false;
    let mut has_cloud_newer = false;
    let mut has_local_newer = false;

    for key in keys {
        let loc = local_map.get(&key).copied();
        let cld = cloud_map.get(&key).copied();
        let display_path = cld
            .map(|c| c.path.clone())
            .or_else(|| loc.map(|l| l.cloud_path.clone()))
            .unwrap_or_else(|| key.clone());
        let resolved_local = loc
            .map(|l| l.local_path.clone())
            .or_else(|| resolve_ufs_cloud_path(ctx, &display_path).ok())
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();

        let (file_state, local_exists, local_size, local_sha1) = match (loc, cld) {
            (Some(l), Some(c)) => {
                if l.sha1_hex.eq_ignore_ascii_case(&c.sha1_hex) {
                    ("synced", true, l.size, l.sha1_hex.clone())
                } else if let Some(b) = norm_base.get(&key) {
                    if b == &c.sha1_hex.to_ascii_lowercase() && b != &l.sha1_hex.to_ascii_lowercase() {
                        has_local_newer = true;
                        ("local_newer", true, l.size, l.sha1_hex.clone())
                    } else if b == &l.sha1_hex.to_ascii_lowercase() && b != &c.sha1_hex.to_ascii_lowercase() {
                        has_cloud_newer = true;
                        ("cloud_newer", true, l.size, l.sha1_hex.clone())
                    } else {
                        has_conflict = true;
                        ("conflict", true, l.size, l.sha1_hex.clone())
                    }
                } else {
                    has_conflict = true;
                    ("conflict", true, l.size, l.sha1_hex.clone())
                }
            }
            (None, Some(_)) => {
                has_cloud_newer = true;
                ("cloud_only", false, 0, String::new())
            }
            (Some(l), None) => {
                has_local_newer = true;
                ("local_only", true, l.size, l.sha1_hex.clone())
            }
            (None, None) => continue,
        };

        entries.push(CloudInspectEntry {
            path: display_path,
            cloud_exists: cld.is_some(),
            cloud_size: cld.map(|c| c.size).unwrap_or(0),
            cloud_timestamp: cld.map(|c| c.timestamp).unwrap_or(0),
            cloud_sha1: cld.map(|c| c.sha1_hex.clone()).unwrap_or_default(),
            local_path: resolved_local,
            local_exists,
            local_size,
            local_sha1,
            state: file_state.to_string(),
        });
    }

    let status = if active_cloud.is_empty() && local_files.is_empty() {
        "cloud_empty"
    } else if has_conflict || plan.status == "conflict" {
        "conflict"
    } else if active_cloud.is_empty() && !local_files.is_empty() {
        "local_newer"
    } else if has_cloud_newer && !has_local_newer {
        "cloud_newer"
    } else if has_local_newer && !has_cloud_newer {
        "local_newer"
    } else if has_cloud_newer && has_local_newer {
        "conflict"
    } else {
        "synced"
    };

    CloudInspectReport {
        ok: true,
        status: status.to_string(),
        app_id: ctx.app_id,
        steam_id: ctx.steam_id,
        change_number: cloud_list.change_number,
        ufs_source: ufs_source.to_string(),
        ufs_rule_count: ufs.savefiles.len(),
        cloud_file_count: active_cloud.len(),
        cloud_total_bytes: active_cloud.iter().map(|f| f.size).sum(),
        local_file_count: local_files.len(),
        local_total_bytes: local_files.iter().map(|f| f.size).sum(),
        remote_storage_dir: ctx.remote_storage_dir().to_string_lossy().into_owned(),
        wine_prefix_dir: ctx.wine_prefix_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
        checked_at: now_unix_secs(),
        last_synced_at: state.updated_at,
        source: source.to_string(),
        error: None,
        entries,
    }
}

pub fn build_offline_cloud_inspect_report(
    ctx: &UfsPathContext,
    ufs: &PicsUfsInfo,
    ufs_source: &str,
    state: &CloudSyncState,
    source: &str,
    error: String,
) -> CloudInspectReport {
    let local_files = enumerate_ufs_local_saves(ctx, ufs);
    let mut entries = Vec::with_capacity(local_files.len());
    let mut local_total_bytes = 0u64;
    for l in &local_files {
        local_total_bytes = local_total_bytes.saturating_add(l.size);
        entries.push(CloudInspectEntry {
            path: l.cloud_path.clone(),
            cloud_exists: false,
            cloud_size: 0,
            cloud_timestamp: 0,
            cloud_sha1: String::new(),
            local_path: l.local_path.to_string_lossy().into_owned(),
            local_exists: true,
            local_size: l.size,
            local_sha1: l.sha1_hex.clone(),
            state: "local_only".to_string(),
        });
    }
    CloudInspectReport {
        ok: false,
        status: "offline".to_string(),
        app_id: ctx.app_id,
        steam_id: ctx.steam_id,
        change_number: 0,
        ufs_source: ufs_source.to_string(),
        ufs_rule_count: ufs.savefiles.len(),
        cloud_file_count: 0,
        cloud_total_bytes: 0,
        local_file_count: local_files.len(),
        local_total_bytes,
        remote_storage_dir: ctx.remote_storage_dir().to_string_lossy().into_owned(),
        wine_prefix_dir: ctx.wine_prefix_dir.as_ref().map(|p| p.to_string_lossy().into_owned()),
        checked_at: now_unix_secs(),
        last_synced_at: state.updated_at,
        source: source.to_string(),
        error: Some(error),
        entries,
    }
}

pub async fn inspect_cloud_status_with_cm(
    ctx_in: &UfsPathContext,
    ufs_override: Option<PicsUfsInfo>,
    timeout_ms: u64,
    backend: &super::cm::LiveSteamCmBackend,
) -> CloudInspectReport {
    use super::cm::SteamBackend as _;

    let capped_ms = timeout_ms.clamp(500, 10_000);
    let (ufs, ufs_source) = if let Some(u) = ufs_override.filter(|u| !u.savefiles.is_empty() || !u.rootoverrides.is_empty()) {
        let _ = save_cached_ufs(&ctx_in.game_dir, ctx_in.app_id, &u);
        (u, "request".to_string())
    } else {
        match tokio::time::timeout(
            Duration::from_millis(capped_ms),
            backend.fetch_pics_appinfo(ctx_in.app_id),
        )
        .await
        {
            Ok(Ok(info)) => {
                let _ = save_cached_ufs(&ctx_in.game_dir, ctx_in.app_id, &info.ufs);
                (info.ufs, "pics_live".to_string())
            }
            _ => match load_cached_ufs(&ctx_in.game_dir, ctx_in.app_id) {
                Some(cached) => (cached, "cache".to_string()),
                None => (PicsUfsInfo::default(), "none".to_string()),
            },
        }
    };

    let mut ctx = ctx_in.clone();
    if ctx.overrides.is_empty() && !ufs.rootoverrides.is_empty() {
        ctx.overrides = ufs.rootoverrides.clone();
    }
    let state = load_cloud_sync_state(&ctx.game_dir, ctx.app_id);
    let cl_req = encode_get_app_file_changelist_req(ctx.app_id, 0);
    let resp = tokio::time::timeout(
        Duration::from_millis(capped_ms),
        backend.call_service_method_checked("Cloud.GetAppFileChangelist#1", cl_req),
    )
    .await;
    match resp {
        Ok(Ok(bytes)) => match decode_get_app_file_changelist_resp(&bytes) {
            Ok(list) => build_cloud_inspect_report(&ctx, &ufs, &ufs_source, &list, &state, "valve_cm"),
            Err(e) => build_offline_cloud_inspect_report(
                &ctx,
                &ufs,
                &ufs_source,
                &state,
                "valve_cm",
                format!("decode changelist: {e}"),
            ),
        },
        Ok(Err(e)) => build_offline_cloud_inspect_report(
            &ctx,
            &ufs,
            &ufs_source,
            &state,
            "valve_cm",
            e.to_string(),
        ),
        Err(_) => build_offline_cloud_inspect_report(
            &ctx,
            &ufs,
            &ufs_source,
            &state,
            "valve_cm",
            format!("timeout after {capped_ms}ms"),
        ),
    }
}

#[derive(Deserialize)]
struct MockGatewayListResp {
    #[serde(default)]
    change_number: u64,
    #[serde(default)]
    ufs: Option<PicsUfsInfo>,
    #[serde(default)]
    files: Vec<SteamCloudFileEntry>,
}

fn mock_url_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len() * 2);
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

fn normalize_mock_base_url(raw: &str) -> Result<String, SteamError> {
    let trimmed = raw.trim().trim_end_matches('/');
    if !(trimmed.starts_with("http://") || trimmed.starts_with("https://")) {
        return Err(SteamError::InvalidInput(format!(
            "invalid mock_gateway_base_url: {raw}"
        )));
    }
    Ok(trimmed.to_string())
}

pub async fn inspect_cloud_status_mock_http(
    ctx_in: &UfsPathContext,
    ufs_override: Option<PicsUfsInfo>,
    mock_base_url: &str,
    http_client: &reqwest::Client,
) -> CloudInspectReport {
    let base = match normalize_mock_base_url(mock_base_url) {
        Ok(b) => b,
        Err(e) => {
            return CloudInspectReport {
                ok: false,
                status: "offline".to_string(),
                app_id: ctx_in.app_id,
                steam_id: ctx_in.steam_id,
                checked_at: now_unix_secs(),
                source: "mock_gateway".to_string(),
                error: Some(e.to_string()),
                ..Default::default()
            };
        }
    };
    let list_url = format!("{base}/cloud/{}/list", ctx_in.app_id);
    let resp = match http_client.get(&list_url).send().await {
        Ok(r) if r.status().is_success() => r,
        Ok(r) => {
            return CloudInspectReport {
                ok: false,
                status: "offline".to_string(),
                app_id: ctx_in.app_id,
                steam_id: ctx_in.steam_id,
                checked_at: now_unix_secs(),
                source: "mock_gateway".to_string(),
                error: Some(format!("mock gateway HTTP {}", r.status())),
                ..Default::default()
            };
        }
        Err(e) => {
            return CloudInspectReport {
                ok: false,
                status: "offline".to_string(),
                app_id: ctx_in.app_id,
                steam_id: ctx_in.steam_id,
                checked_at: now_unix_secs(),
                source: "mock_gateway".to_string(),
                error: Some(format!("mock gateway error: {e}")),
                ..Default::default()
            };
        }
    };
    let parsed: MockGatewayListResp = match resp.json().await {
        Ok(v) => v,
        Err(e) => {
            return CloudInspectReport {
                ok: false,
                status: "offline".to_string(),
                app_id: ctx_in.app_id,
                steam_id: ctx_in.steam_id,
                checked_at: now_unix_secs(),
                source: "mock_gateway".to_string(),
                error: Some(format!("mock gateway json: {e}")),
                ..Default::default()
            };
        }
    };
    let (ufs, ufs_source) = if let Some(u) = ufs_override.filter(|u| !u.savefiles.is_empty() || !u.rootoverrides.is_empty()) {
        let _ = save_cached_ufs(&ctx_in.game_dir, ctx_in.app_id, &u);
        (u, "request".to_string())
    } else if let Some(u) = parsed.ufs.filter(|u| !u.savefiles.is_empty() || !u.rootoverrides.is_empty()) {
        let _ = save_cached_ufs(&ctx_in.game_dir, ctx_in.app_id, &u);
        (u, "mock_ufs".to_string())
    } else if let Some(c) = load_cached_ufs(&ctx_in.game_dir, ctx_in.app_id) {
        (c, "cache".to_string())
    } else {
        (PicsUfsInfo::default(), "none".to_string())
    };
    let mut ctx = ctx_in.clone();
    if ctx.overrides.is_empty() && !ufs.rootoverrides.is_empty() {
        ctx.overrides = ufs.rootoverrides.clone();
    }
    let state = load_cloud_sync_state(&ctx.game_dir, ctx.app_id);
    let cl = CloudFileListResponse {
        change_number: parsed.change_number,
        files: parsed.files,
    };
    build_cloud_inspect_report(&ctx, &ufs, &ufs_source, &cl, &state, "mock_gateway")
}

pub async fn execute_cloud_sync_mock_http(
    ctx_in: &UfsPathContext,
    ufs_override: Option<PicsUfsInfo>,
    vault_root: &Path,
    game_id: &str,
    source_device: &str,
    direction: &str,
    policy: CloudConflictPolicy,
    mock_base_url: &str,
    http_client: &reqwest::Client,
) -> CloudExecutionReport {
    let dir_norm = direction.trim().to_ascii_lowercase();
    let mut report = CloudExecutionReport {
        ok: false,
        status: "error".to_string(),
        direction: dir_norm.clone(),
        app_id: ctx_in.app_id,
        steam_id: ctx_in.steam_id,
        ..Default::default()
    };
    let base = match normalize_mock_base_url(mock_base_url) {
        Ok(b) => b,
        Err(e) => {
            report.error = Some(e.to_string());
            return report;
        }
    };
    let list_url = format!("{base}/cloud/{}/list", ctx_in.app_id);
    let parsed: MockGatewayListResp = match http_client.get(&list_url).send().await {
        Ok(r) if r.status().is_success() => match r.json().await {
            Ok(v) => v,
            Err(e) => {
                report.error = Some(format!("mock list json: {e}"));
                return report;
            }
        },
        Ok(r) => {
            report.error = Some(format!("mock list HTTP {}", r.status()));
            return report;
        }
        Err(e) => {
            report.error = Some(format!("mock list error: {e}"));
            return report;
        }
    };
    let (ufs, ufs_source) = if let Some(u) = ufs_override.filter(|u| !u.savefiles.is_empty() || !u.rootoverrides.is_empty()) {
        let _ = save_cached_ufs(&ctx_in.game_dir, ctx_in.app_id, &u);
        (u, "request".to_string())
    } else if let Some(u) = parsed.ufs.filter(|u| !u.savefiles.is_empty() || !u.rootoverrides.is_empty()) {
        let _ = save_cached_ufs(&ctx_in.game_dir, ctx_in.app_id, &u);
        (u, "mock_ufs".to_string())
    } else if let Some(c) = load_cached_ufs(&ctx_in.game_dir, ctx_in.app_id) {
        (c, "cache".to_string())
    } else {
        (PicsUfsInfo::default(), "none".to_string())
    };
    report.ufs_source = ufs_source;
    report.ufs_rule_count = ufs.savefiles.len();
    report.change_number = parsed.change_number;

    let mut ctx = ctx_in.clone();
    if ctx.overrides.is_empty() && !ufs.rootoverrides.is_empty() {
        ctx.overrides = ufs.rootoverrides.clone();
    }
    let mut state = load_cloud_sync_state(&ctx.game_dir, ctx.app_id);
    let local_files = enumerate_ufs_local_saves(&ctx, &ufs);
    let last_sha_opt = if state.last_synced_manifest_sha.is_empty() {
        None
    } else {
        Some(state.last_synced_manifest_sha.as_str())
    };
    let plan = plan_cloud_sync_for_steam_id(
        &local_files,
        &parsed.files,
        last_sha_opt,
        &state.baseline_shas,
        policy,
        ctx.steam_id,
    );
    report.plan = plan.clone();

    let do_pull = match dir_norm.as_str() {
        "pull" => true,
        "push" => false,
        _ => plan.status == "pull" || plan.status == "both",
    };
    let do_push = match dir_norm.as_str() {
        "push" => true,
        "pull" => false,
        _ => plan.status == "push" || plan.status == "both",
    };
    if dir_norm == "auto" && (plan.status == "conflict" || plan.status == "skipped") {
        report.ok = true;
        report.status = plan.status.clone();
        return report;
    }

    if do_pull {
        let targets: Vec<SteamCloudFileEntry> = if dir_norm == "pull" && plan.to_download.is_empty() {
            parsed.files.iter().filter(|f| f.persist_state == 0).cloned().collect()
        } else {
            parsed
                .files
                .iter()
                .filter(|f| {
                    f.persist_state == 0
                        && plan.to_download.iter().any(|p| {
                            normalize_cloud_path_key(p, ctx.steam_id)
                                == normalize_cloud_path_key(&f.path, ctx.steam_id)
                        })
                })
                .cloned()
                .collect()
        };
        if !targets.is_empty() {
            let mut incoming: Vec<(SteamCloudFileEntry, Vec<u8>)> = Vec::with_capacity(targets.len());
            for entry in &targets {
                let dl_url = format!("{base}/cloud/{}/download?path={}", ctx.app_id, mock_url_encode(&entry.path));
                let r = match http_client.get(&dl_url).send().await {
                    Ok(v) if v.status().is_success() => v,
                    Ok(v) => {
                        report.error = Some(format!("mock download {} HTTP {}", entry.path, v.status()));
                        return report;
                    }
                    Err(e) => {
                        report.error = Some(format!("mock download {}: {e}", entry.path));
                        return report;
                    }
                };
                let raw_sz_hdr = r
                    .headers()
                    .get("x-machbox-raw-size")
                    .and_then(|h| h.to_str().ok())
                    .and_then(|s| s.parse::<u64>().ok())
                    .unwrap_or(entry.size);
                let body = match r.bytes().await {
                    Ok(b) => b.to_vec(),
                    Err(e) => {
                        report.error = Some(format!("mock download body {}: {e}", entry.path));
                        return report;
                    }
                };
                let decoded = if (body.len() as u64 != raw_sz_hdr) && body.starts_with(b"PK\x03\x04") {
                    let mut arch = match ZipArchive::new(Cursor::new(&body)) {
                        Ok(a) => a,
                        Err(e) => {
                            report.error = Some(format!("mock zip open: {e}"));
                            return report;
                        }
                    };
                    let mut zf = match arch.by_index(0) {
                        Ok(z) => z,
                        Err(e) => {
                            report.error = Some(format!("mock zip entry: {e}"));
                            return report;
                        }
                    };
                    let mut out = Vec::new();
                    if let Err(e) = zf.read_to_end(&mut out) {
                        report.error = Some(format!("mock zip read: {e}"));
                        return report;
                    }
                    out
                } else {
                    body
                };
                let got_sha = sha1_hex(&decoded);
                if !entry.sha1_hex.is_empty() && !got_sha.eq_ignore_ascii_case(&entry.sha1_hex) {
                    report.error = Some(format!("mock download SHA-1 mismatch for {}", entry.path));
                    return report;
                }
                let host = base.split("://").nth(1).unwrap_or(&base).to_string();
                if !report.download_hosts.contains(&host) {
                    report.download_hosts.push(host.clone());
                }
                report.downloaded_bytes += decoded.len() as u64;
                report.file_digests.push(CloudFileDigest {
                    path: entry.path.clone(),
                    bytes: decoded.len() as u64,
                    sha1_hex: got_sha,
                    host,
                });
                incoming.push((entry.clone(), decoded));
            }
            let remote_dir = ctx.remote_storage_dir();
            match execute_cloud_pull_with_snapshot(&ctx, vault_root, game_id, &remote_dir, source_device, &incoming) {
                Ok((snap_opt, written)) => {
                    report.downloaded_count = written;
                    if let Some(meta) = snap_opt {
                        report.snapshot_id = Some(meta.id);
                        report.snapshot_reason = Some(meta.reason);
                    }
                }
                Err(e) => {
                    report.error = Some(format!("apply mock pull failed: {e}"));
                    return report;
                }
            }
            let refreshed = enumerate_ufs_local_saves(&ctx, &ufs);
            update_remotecache_after_sync(&remote_dir, ctx.app_id, parsed.change_number, &refreshed);
            for (e, b) in &incoming {
                state
                    .baseline_shas
                    .insert(normalize_cloud_path_key(&e.path, ctx.steam_id), sha1_hex(b));
            }
            let new_sha = compute_manifest_sha256(
                &refreshed
                    .iter()
                    .map(|f| (normalize_cloud_path_key(&f.cloud_path, ctx.steam_id), f.sha1_hex.clone(), f.size))
                    .collect::<Vec<_>>(),
            );
            state.steam_id = ctx.steam_id;
            state.change_number = parsed.change_number;
            state.last_synced_manifest_sha = new_sha.clone();
            state.updated_at = now_unix_secs();
            let _ = save_cloud_sync_state(&ctx.game_dir, &state);
            report.last_synced_manifest_sha = Some(new_sha);
        }
    }

    if do_push {
        if plan.total_local_bytes == 0 {
            report.ok = false;
            report.status = "blocked_empty_local".to_string();
            report.error = Some("Empty local save directory (0 B); PUSH blocked to protect Steam Cloud saves".to_string());
            return report;
        }
        let upload_entries: Vec<LocalCloudFileEntry> = if !plan.to_upload.is_empty() {
            local_files
                .iter()
                .filter(|l| {
                    plan.to_upload.iter().any(|p| {
                        normalize_cloud_path_key(p, ctx.steam_id)
                            == normalize_cloud_path_key(&l.cloud_path, ctx.steam_id)
                    })
                })
                .cloned()
                .collect()
        } else if dir_norm == "push" {
            local_files
                .iter()
                .filter(|l| {
                    !parsed.files.iter().any(|c| {
                        c.persist_state == 0
                            && normalize_cloud_path_key(&c.path, ctx.steam_id)
                                == normalize_cloud_path_key(&l.cloud_path, ctx.steam_id)
                            && c.sha1_hex.eq_ignore_ascii_case(&l.sha1_hex)
                    })
                })
                .cloned()
                .collect()
        } else {
            Vec::new()
        };
        if !upload_entries.is_empty() {
            let mut next_cn = parsed.change_number;
            let host = base.split("://").nth(1).unwrap_or(&base).to_string();
            for entry in &upload_entries {
                let bytes = match fs::read(&entry.local_path) {
                    Ok(b) => b,
                    Err(e) => {
                        report.error = Some(format!("read local save {}: {e}", entry.cloud_path));
                        return report;
                    }
                };
                let sha_hex = sha1_hex(&bytes);
                let ts = if entry.timestamp > 0 { entry.timestamp } else { now_unix_secs() };
                let up_url = format!(
                    "{base}/cloud/{}/upload?path={}&sha1={}&timestamp={}",
                    ctx.app_id,
                    mock_url_encode(&entry.cloud_path),
                    sha_hex,
                    ts
                );
                let r = match http_client.put(&up_url).body(bytes.clone()).send().await {
                    Ok(v) if v.status().is_success() => v,
                    Ok(v) => {
                        report.error = Some(format!("mock upload {} HTTP {}", entry.cloud_path, v.status()));
                        return report;
                    }
                    Err(e) => {
                        report.error = Some(format!("mock upload {}: {e}", entry.cloud_path));
                        return report;
                    }
                };
                if let Ok(val) = r.json::<serde_json::Value>().await {
                    if let Some(cn) = val.get("change_number").and_then(|v| v.as_u64()) {
                        next_cn = cn;
                    } else {
                        next_cn += 1;
                    }
                } else {
                    next_cn += 1;
                }
                if !report.upload_hosts.contains(&host) {
                    report.upload_hosts.push(host.clone());
                }
                report.uploaded_count += 1;
                report.uploaded_bytes += bytes.len() as u64;
                report.file_digests.push(CloudFileDigest {
                    path: entry.cloud_path.clone(),
                    bytes: bytes.len() as u64,
                    sha1_hex: sha_hex.clone(),
                    host: host.clone(),
                });
                state
                    .baseline_shas
                    .insert(normalize_cloud_path_key(&entry.cloud_path, ctx.steam_id), sha_hex);
            }
            let remote_dir = ctx.remote_storage_dir();
            update_remotecache_after_sync(&remote_dir, ctx.app_id, next_cn, &local_files);
            let new_sha = compute_manifest_sha256(
                &local_files
                    .iter()
                    .map(|f| (normalize_cloud_path_key(&f.cloud_path, ctx.steam_id), f.sha1_hex.clone(), f.size))
                    .collect::<Vec<_>>(),
            );
            state.steam_id = ctx.steam_id;
            state.change_number = next_cn;
            state.last_synced_manifest_sha = new_sha.clone();
            state.updated_at = now_unix_secs();
            let _ = save_cloud_sync_state(&ctx.game_dir, &state);
            report.change_number = next_cn;
            report.last_synced_manifest_sha = Some(new_sha);
        }
    }

    report.ok = true;
    report.status = if report.downloaded_count > 0 && report.uploaded_count > 0 {
        "both_synced".to_string()
    } else if report.downloaded_count > 0 {
        "pulled".to_string()
    } else if report.uploaded_count > 0 {
        "pushed".to_string()
    } else {
        "in_sync".to_string()
    };
    report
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
        .effective_url()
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
            .effective_url()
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

    #[test]
    fn test_detect_wine_profile_prefers_mobile_over_placeholder() {
        let tmp = std::env::temp_dir().join(format!("mb_wine_prof_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        fs::create_dir_all(tmp.join("drive_c/users/madeira/Documents")).unwrap();
        fs::create_dir_all(tmp.join("drive_c/users/mobile/Documents/My Games")).unwrap();
        fs::create_dir_all(tmp.join("drive_c/users/mythic")).unwrap();
        fs::write(
            tmp.join("system.reg"),
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\ProfileList\\\\S-1-5-21-1]\n\"ProfileImagePath\"=\"C:\\\\users\\\\madeira\"\n",
        )
        .unwrap();
        assert_eq!(detect_wine_profile_user(&tmp), "mobile");
        let _ = fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn test_mock_http_cloud_upload_download_zip_and_snapshot_roundtrip() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;
        use std::io::Write;
        use std::sync::{Arc, Mutex};

        let store: Arc<Mutex<Vec<u8>>> = Arc::new(Mutex::new(Vec::new()));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let store_srv = Arc::clone(&store);

        let srv = tokio::spawn(async move {
            for _ in 0..3 {
                let Ok((mut sock, _)) = listener.accept().await else {
                    break;
                };
                let mut buf = vec![0u8; 65536];
                let mut total = 0usize;
                loop {
                    let n = sock.read(&mut buf[total..]).await.unwrap_or(0);
                    if n == 0 {
                        break;
                    }
                    total += n;
                    if let Some(hdr_end) = buf[..total].windows(4).position(|w| w == b"\r\n\r\n") {
                        let hdr = String::from_utf8_lossy(&buf[..hdr_end]);
                        let cl = hdr
                            .lines()
                            .find(|l| l.to_ascii_lowercase().starts_with("content-length:"))
                            .and_then(|l| l.split_once(':'))
                            .and_then(|(_, v)| v.trim().parse::<usize>().ok())
                            .unwrap_or(0);
                        if total >= hdr_end + 4 + cl {
                            break;
                        }
                    }
                }
                let hdr_end = buf[..total].windows(4).position(|w| w == b"\r\n\r\n").unwrap();
                let hdr = String::from_utf8_lossy(&buf[..hdr_end]).to_string();
                let body = buf[hdr_end + 4..total].to_vec();
                let first = hdr.lines().next().unwrap_or("");
                if first.starts_with("PUT ") {
                    *store_srv.lock().unwrap() = body;
                    sock.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
                        .await
                        .unwrap();
                } else if first.starts_with("GET /raw") {
                    let data = store_srv.lock().unwrap().clone();
                    let resp_hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        data.len()
                    );
                    sock.write_all(resp_hdr.as_bytes()).await.unwrap();
                    sock.write_all(&data).await.unwrap();
                } else if first.starts_with("GET /zip") {
                    let data = store_srv.lock().unwrap().clone();
                    let mut zbuf = Vec::new();
                    {
                        let mut zw = zip::ZipWriter::new(std::io::Cursor::new(&mut zbuf));
                        zw.start_file("save.bytes", zip::write::SimpleFileOptions::default()).unwrap();
                        zw.write_all(&data).unwrap();
                        zw.finish().unwrap();
                    }
                    let resp_hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        zbuf.len()
                    );
                    sock.write_all(resp_hdr.as_bytes()).await.unwrap();
                    sock.write_all(&zbuf).await.unwrap();
                }
            }
        });

        let payload = b"MACHBOX-REAL-SAVE-BYTES-V1-0123456789ABCDEF".to_vec();
        let expected_sha = sha1_hex(&payload);
        let client = reqwest::Client::new();
        let blk = CloudUploadBlock {
            url_host: addr.to_string(),
            url_path: "/upload/save.bytes".to_string(),
            use_https: false,
            http_method: 2, // PUT
            headers: vec![],
            offset: 0,
            length: payload.len() as u64,
            explicit_body: vec![],
        };
        let codes = upload_cloud_file_blocks(&client, &payload, &[blk]).await.unwrap();
        assert_eq!(codes, vec![200]);

        let raw_info = CloudDownloadInfo {
            url_host: addr.to_string(),
            url_path: "/raw".to_string(),
            use_https: false,
            headers: vec![],
            file_size: payload.len() as u64,
            raw_size: payload.len() as u64,
            encrypted: false,
        };
        let got_raw = download_cloud_file_bytes(&client, &raw_info, &expected_sha).await.unwrap();
        assert_eq!(got_raw, payload);

        let zip_info = CloudDownloadInfo {
            url_host: addr.to_string(),
            url_path: "/zip".to_string(),
            use_https: false,
            headers: vec![],
            file_size: payload.len() as u64 + 100,
            raw_size: payload.len() as u64,
            encrypted: false,
        };
        let got_zip = download_cloud_file_bytes(&client, &zip_info, &expected_sha).await.unwrap();
        assert_eq!(got_zip, payload);

        let tmp = std::env::temp_dir().join(format!("mb_cloud_e2e_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let prefix = tmp.join("prefix");
        let ufs_dir = prefix.join("drive_c/users/mobile/Documents/My Games/PARANORMASIGHT/Steam/76561198000000001");
        fs::create_dir_all(&ufs_dir).unwrap();
        fs::write(ufs_dir.join("save.bytes"), b"old-save-before-pull").unwrap();
        let vault = tmp.join("vault");
        let ctx = UfsPathContext {
            app_id: 2106840,
            steam_id: 76561198000000001,
            mode: BootArchMode::X86Madeira,
            game_dir: tmp.join("game"),
            wine_prefix_dir: Some(prefix),
            sandbox_docs_dir: None,
            sandbox_app_support_dir: None,
            overrides: vec![],
        };
        let entry = SteamCloudFileEntry {
            path: "%WinMyDocuments%My Games/PARANORMASIGHT/Steam/{64BitSteamID}/save.bytes".to_string(),
            sha1_hex: expected_sha,
            timestamp: 1700000000,
            size: got_zip.len() as u64,
            persist_state: 0,
        };
        let (snap, written) = execute_cloud_pull_with_snapshot(
            &ctx,
            &vault,
            "steam_2106840",
            &ctx.remote_storage_dir(),
            "iphone-mock-test",
            &[(entry, got_zip.clone())],
        )
        .unwrap();
        assert_eq!(written, 1);
        assert_eq!(snap.unwrap().reason, "pre_steam_cloud_pull");
        assert_eq!(fs::read(ufs_dir.join("save.bytes")).unwrap(), payload);

        srv.abort();
        let _ = fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    #[ignore]
    async fn test_probe_p5r_1687950_pics_ufs() {
        let backend = super::super::cm::LiveSteamCmBackend::new(
            super::super::auth::SteamSession::default(),
        )
        .expect("init anonymous CM backend");
        let info = backend
            .fetch_pics_appinfo_anonymous(1687950)
            .await
            .expect("fetch live PICS appinfo for 1687950");
        let out = serde_json::json!({
            "app_id": info.app_id,
            "name": info.name,
            "app_type": info.app_type,
            "ufs": info.ufs,
            "launches": info.launches,
        });
        let text = serde_json::to_string_pretty(&out).unwrap();
        let _ = fs::write("/tmp/machbox_t2603_p5r_pics_ufs.json", &text);
        println!("{text}");
    }

    #[test]
    fn test_p5r_1687950_multilevel_ufs_pull_push_and_prefix_consistency() {
        let tmp = std::env::temp_dir().join(format!("mb_p5r_1687950_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let prefix = tmp.join("wineprefix_persona_5_royal");
        let game = tmp.join("steam_1687950");
        let vault = tmp.join("vault");
        let sid: u64 = 76561199786386235;
        let savedata_root = prefix
            .join("drive_c/users/mobile/AppData/Roaming/SEGA/P5R/Steam")
            .join(sid.to_string())
            .join("savedata");
        fs::create_dir_all(savedata_root.join("SYSTEM")).unwrap();
        fs::create_dir_all(savedata_root.join("DATA01")).unwrap();
        fs::create_dir_all(&game).unwrap();

        let ufs = PicsUfsInfo {
            quota: 100_000_000,
            maxnumfiles: 32,
            savefiles: vec![crate::steam::manifest::UfsSaveFileRule {
                root: "WinAppDataRoaming".to_string(),
                path: "SEGA/P5R/Steam/{64BitSteamID}/savedata".to_string(),
                pattern: "*.DAT".to_string(),
                recursive: true,
                platforms: vec!["windows".to_string()],
            }],
            rootoverrides: vec![],
        };
        let ctx = UfsPathContext {
            app_id: 1687950,
            steam_id: sid,
            mode: BootArchMode::X86Madeira,
            game_dir: game.clone(),
            wine_prefix_dir: Some(prefix.clone()),
            sandbox_docs_dir: None,
            sandbox_app_support_dir: None,
            overrides: vec![],
        };

        // 0-byte local guard blocks auto-PUSH over existing cloud saves.
        let sys_cloud_bytes = b"P5R-SYS-CLOUD-V2".to_vec();
        let data01_cloud_bytes = b"P5R-DATA01-CLOUD-V2".to_vec();
        let cloud_entries = vec![
            SteamCloudFileEntry {
                path: format!("%WinAppDataRoaming%/SEGA\\P5R\\Steam\\{{64BitSteamID}}\\savedata\\SYSTEM\\SYSTEM.DAT"),
                sha1_hex: sha1_hex(&sys_cloud_bytes),
                timestamp: 1_735_200_000,
                size: sys_cloud_bytes.len() as u64,
                persist_state: 0,
            },
            SteamCloudFileEntry {
                path: format!("%WinAppDataRoaming%SEGA/P5R/Steam/{sid}/savedata/DATA01/DATA.DAT"),
                sha1_hex: sha1_hex(&data01_cloud_bytes),
                timestamp: 1_735_200_100,
                size: data01_cloud_bytes.len() as u64,
                persist_state: 0,
            },
        ];
        assert!(enumerate_ufs_local_saves(&ctx, &ufs).is_empty());
        let empty_plan = plan_cloud_sync_for_steam_id(&[], &cloud_entries, None, &BTreeMap::new(), CloudConflictPolicy::PreferLocal, sid);
        assert!(empty_plan.push_blocked_empty_local);
        assert_eq!(empty_plan.status, "blocked_empty_local");

        // Write existing local SYSTEM.DAT & DATA01/DATA.DAT; verify separator + token normalization matches.
        fs::write(savedata_root.join("SYSTEM/SYSTEM.DAT"), b"P5R-SYS-LOCAL-V1").unwrap();
        fs::write(savedata_root.join("DATA01/DATA.DAT"), &data01_cloud_bytes).unwrap();
        let locals = enumerate_ufs_local_saves(&ctx, &ufs);
        assert_eq!(locals.len(), 2);

        let mut base = BTreeMap::new();
        base.insert(
            format!("%winappdataroaming%sega/p5r/steam/{sid}/savedata/system/system.dat"),
            sha1_hex(b"P5R-SYS-LOCAL-V1"),
        );
        base.insert(
            format!("%winappdataroaming%sega/p5r/steam/{sid}/savedata/data01/data.dat"),
            sha1_hex(&data01_cloud_bytes),
        );
        let plan_pull = plan_cloud_sync_for_steam_id(&locals, &cloud_entries, None, &base, CloudConflictPolicy::Prompt, sid);
        assert_eq!(plan_pull.status, "pull");
        assert_eq!(plan_pull.to_download.len(), 1);
        assert!(plan_pull.to_download[0].contains("SYSTEM.DAT"));

        // PULL must snapshot existing local SYSTEM.DAT into SaveVault BEFORE overwriting.
        let (snap, written) = execute_cloud_pull_with_snapshot(
            &ctx,
            &vault,
            "persona_5_royal",
            &savedata_root,
            "test-host",
            &[(cloud_entries[0].clone(), sys_cloud_bytes.clone())],
        )
        .unwrap();
        assert_eq!(written, 1);
        assert_eq!(snap.unwrap().reason, "pre_steam_cloud_pull");
        assert_eq!(list_snapshots_in_vault(&vault, "persona_5_royal").len(), 1);
        assert_eq!(fs::read(savedata_root.join("SYSTEM/SYSTEM.DAT")).unwrap(), sys_cloud_bytes);

        let state = CloudSyncState {
            app_id: 1687950,
            steam_id: sid,
            change_number: 7,
            baseline_shas: base,
            updated_at: 1_735_200_200,
            ..Default::default()
        };
        let report = build_cloud_inspect_report(
            &ctx,
            &ufs,
            "pics_live",
            &CloudFileListResponse {
                change_number: 7,
                files: cloud_entries,
            },
            &state,
            "unit_test",
        );
        assert_eq!(report.status, "synced");
        assert_eq!(report.cloud_file_count, 2);
        assert_eq!(report.local_file_count, 2);
        let _ = fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn test_mock_gateway_inspect_pull_push_roundtrip() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;
        use std::sync::{Arc, Mutex};

        let store: Arc<Mutex<(u64, String, Vec<u8>)>> = Arc::new(Mutex::new((
            1,
            "save.txt".to_string(),
            b"CLOUD-SAVE-V1".to_vec(),
        )));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let s_srv = Arc::clone(&store);
        let srv = tokio::spawn(async move {
            loop {
                let Ok((mut sock, _)) = listener.accept().await else { break; };
                let mut buf = vec![0u8; 65536];
                let mut total = 0usize;
                loop {
                    let n = sock.read(&mut buf[total..]).await.unwrap_or(0);
                    if n == 0 { break; }
                    total += n;
                    if let Some(he) = buf[..total].windows(4).position(|w| w == b"\r\n\r\n") {
                        let hdr = String::from_utf8_lossy(&buf[..he]);
                        let cl = hdr
                            .lines()
                            .find(|l| l.to_ascii_lowercase().starts_with("content-length:"))
                            .and_then(|l| l.split_once(':'))
                            .and_then(|(_, v)| v.trim().parse::<usize>().ok())
                            .unwrap_or(0);
                        if total >= he + 4 + cl { break; }
                    }
                }
                let Some(he) = buf[..total].windows(4).position(|w| w == b"\r\n\r\n") else { continue; };
                let req_line = String::from_utf8_lossy(&buf[..he]).lines().next().unwrap_or("").to_string();
                let body = buf[he + 4..total].to_vec();
                if req_line.starts_with("GET /cloud/999001/list") {
                    let (cn, path, bytes) = s_srv.lock().unwrap().clone();
                    let j = serde_json::json!({
                        "change_number": cn,
                        "files": [{
                            "path": path,
                            "sha1_hex": sha1_hex(&bytes),
                            "timestamp": 1735200000u64 + cn,
                            "size": bytes.len(),
                            "persist_state": 0
                        }]
                    })
                    .to_string();
                    let r = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{j}", j.len());
                    let _ = sock.write_all(r.as_bytes()).await;
                } else if req_line.starts_with("GET /cloud/999001/download") {
                    let (_, _, bytes) = s_srv.lock().unwrap().clone();
                    let h = format!("HTTP/1.1 200 OK\r\nX-MachBox-Raw-Size: {}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", bytes.len(), bytes.len());
                    let _ = sock.write_all(h.as_bytes()).await;
                    let _ = sock.write_all(&bytes).await;
                } else if req_line.starts_with("PUT /cloud/999001/upload") {
                    let cn = {
                        let mut st = s_srv.lock().unwrap();
                        st.0 += 1;
                        st.2 = body;
                        st.0
                    };
                    let j = serde_json::json!({ "ok": true, "change_number": cn }).to_string();
                    let r = format!("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{j}", j.len());
                    let _ = sock.write_all(r.as_bytes()).await;
                }
            }
        });

        let tmp = std::env::temp_dir().join(format!("mb_mock_gw_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let game = tmp.join("game");
        let vault = tmp.join("vault");
        let ctx = UfsPathContext {
            app_id: 999001,
            steam_id: 76561199786386235,
            mode: BootArchMode::ArmNative,
            game_dir: game.clone(),
            wine_prefix_dir: None,
            sandbox_docs_dir: None,
            sandbox_app_support_dir: None,
            overrides: vec![],
        };
        let base_url = format!("http://{addr}");
        let client = reqwest::Client::new();

        let ins1 = inspect_cloud_status_mock_http(&ctx, None, &base_url, &client).await;
        assert!(ins1.ok);
        assert_eq!(ins1.status, "cloud_newer");
        assert_eq!(ins1.cloud_file_count, 1);

        let pull_rep = execute_cloud_sync_mock_http(&ctx, None, &vault, "mock_game", "unit", "pull", CloudConflictPolicy::PreferCloud, &base_url, &client).await;
        assert!(pull_rep.ok);
        assert_eq!(pull_rep.downloaded_count, 1);
        let local_save = ctx.remote_storage_dir().join("save.txt");
        assert_eq!(fs::read(&local_save).unwrap(), b"CLOUD-SAVE-V1");

        fs::write(&local_save, b"CLOUD-SAVE-V2-UPDATED").unwrap();
        let push_rep = execute_cloud_sync_mock_http(&ctx, None, &vault, "mock_game", "unit", "push", CloudConflictPolicy::PreferLocal, &base_url, &client).await;
        assert!(push_rep.ok);
        assert_eq!(push_rep.uploaded_count, 1);
        assert_eq!(push_rep.change_number, 2);

        let ins2 = inspect_cloud_status_mock_http(&ctx, None, &base_url, &client).await;
        assert_eq!(ins2.status, "synced");
        assert_eq!(ins2.change_number, 2);

        srv.abort();
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn p5r_mythic_user_profile_unified_scan_and_resolve() {
        let tmp = std::env::temp_dir().join(format!("mb_p5r_mythic_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let game = tmp.join("steam_1687950");
        let prefix = tmp.join("wineprefix_persona_5_royal");
        let sid: u64 = 76561199786386235;
        // Wine skeleton under madeira + system.reg pointing to madeira,
        // while real P5R SYSTEM.DAT (560 B) lives under drive_c/users/mythic.
        fs::create_dir_all(prefix.join("drive_c/users/madeira/AppData/Roaming/Microsoft/Windows")).unwrap();
        fs::write(
            prefix.join("system.reg"),
            "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\ProfileList\\\\S-1-5-21-1]\n\"ProfileImagePath\"=\"C:\\\\users\\\\madeira\"\n",
        )
        .unwrap();
        let sys_path = prefix
            .join("drive_c/users/mythic/AppData/Roaming/SEGA/P5R/Steam")
            .join(sid.to_string())
            .join("savedata/SYSTEM/SYSTEM.DAT");
        fs::create_dir_all(sys_path.parent().unwrap()).unwrap();
        let payload = vec![0x5Au8; 560];
        fs::write(&sys_path, &payload).unwrap();
        fs::create_dir_all(&game).unwrap();

        assert_eq!(detect_wine_profile_user(&prefix), "mythic");

        let ufs = PicsUfsInfo {
            quota: 100_000_000,
            maxnumfiles: 32,
            savefiles: vec![crate::steam::manifest::UfsSaveFileRule {
                root: "WinAppDataRoaming".to_string(),
                path: "SEGA/P5R/Steam/{64BitSteamID}/savedata".to_string(),
                pattern: "*.DAT".to_string(),
                recursive: true,
                platforms: vec!["windows".to_string()],
            }],
            rootoverrides: vec![],
        };
        let ctx = UfsPathContext {
            app_id: 1687950,
            steam_id: sid,
            mode: BootArchMode::X86Madeira,
            game_dir: game,
            wine_prefix_dir: Some(prefix),
            sandbox_docs_dir: None,
            sandbox_app_support_dir: None,
            overrides: vec![],
        };

        let locals = enumerate_ufs_local_saves(&ctx, &ufs);
        assert_eq!(locals.len(), 1);
        assert_eq!(locals[0].size, 560);
        let expected_key = format!(
            "%WinAppDataRoaming%SEGA/P5R/Steam/{sid}/savedata/SYSTEM/SYSTEM.DAT"
        );
        assert_eq!(
            locals[0].cloud_path.to_ascii_lowercase(),
            expected_key.to_ascii_lowercase()
        );
        let resolved = resolve_ufs_cloud_path(&ctx, &locals[0].cloud_path).unwrap();
        assert_eq!(resolved, sys_path);

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn offline_inspect_report_preserves_local_ufs_saves_on_timeout() {
        let tmp = std::env::temp_dir().join(format!("mb_cloud_offline_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let game = tmp.join("steam_1687950");
        let prefix = tmp.join("wineprefix_persona_5_royal");
        let sid: u64 = 76561199786386235;
        let sys_path = prefix
            .join("drive_c/users/mythic/AppData/Roaming/SEGA/P5R/Steam")
            .join(sid.to_string())
            .join("savedata/SYSTEM/SYSTEM.DAT");
        fs::create_dir_all(sys_path.parent().unwrap()).unwrap();
        fs::write(&sys_path, vec![0x33u8; 560]).unwrap();
        fs::create_dir_all(&game).unwrap();

        let ufs = PicsUfsInfo {
            quota: 100_000_000,
            maxnumfiles: 32,
            savefiles: vec![crate::steam::manifest::UfsSaveFileRule {
                root: "WinAppDataRoaming".to_string(),
                path: "SEGA/P5R/Steam/{64BitSteamID}/savedata".to_string(),
                pattern: "*.DAT".to_string(),
                recursive: true,
                platforms: vec!["windows".to_string()],
            }],
            rootoverrides: vec![],
        };
        let ctx = UfsPathContext {
            app_id: 1687950,
            steam_id: sid,
            mode: BootArchMode::X86Madeira,
            game_dir: game,
            wine_prefix_dir: Some(prefix),
            sandbox_docs_dir: None,
            sandbox_app_support_dir: None,
            overrides: vec![],
        };
        let state = CloudSyncState::default();
        let rep = build_offline_cloud_inspect_report(
            &ctx,
            &ufs,
            "cache",
            &state,
            "valve_cm",
            "timeout after 6500ms".to_string(),
        );
        assert!(!rep.ok);
        assert_eq!(rep.status, "offline");
        assert_eq!(rep.local_file_count, 1);
        assert_eq!(rep.local_total_bytes, 560);
        assert_eq!(rep.entries.len(), 1);
        assert!(rep.entries[0].local_exists);
        assert!(!rep.entries[0].cloud_exists);
        assert_eq!(rep.entries[0].state, "local_only");
        assert_eq!(rep.error.as_deref(), Some("timeout after 6500ms"));

        let _ = fs::remove_dir_all(&tmp);
    }
}

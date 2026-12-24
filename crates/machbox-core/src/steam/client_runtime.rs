//! Official Valve Windows client component puller (~73 MB) ported from upstream Madeira
//! (`docs/MADEIRA_DOCK.md` / `SteamRuntime.swift`).
//!
//! Fetches the three pinned archives directly from `https://client-update.akamai.steamstatic.com/`
//! with strict HTTPS + host allowlist, exact byte length + SHA-256 verification, ZIP traversal /
//! symlink / duplicate rejection, and no Wine launch required. Never bundles Valve binaries.

use std::collections::HashSet;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use super::SteamError;

pub const VALVE_CDN_ORIGIN: &str = "https://client-update.akamai.steamstatic.com/";
pub const VALVE_CDN_HOST: &str = "client-update.akamai.steamstatic.com";
pub const EXPECTED_STEAMCLIENT64_SHA256: &str =
    "71b391fe9f3e2006cbc81a5c75eef3eb4186012deabfdb2c8b7e8d4850ecf640";
pub const STEAM_RELATIVE_ROOT: &str = "Program Files (x86)/Steam";
pub const STEAM_WINDOWS_ROOT: &str = r"C:\Program Files (x86)\Steam";

#[derive(Clone, Copy, Debug)]
pub struct PinnedPackage {
    pub file: &'static str,
    pub bytes: usize,
    pub sha256: &'static str,
}

pub const PINNED_PACKAGES: &[PinnedPackage] = &[
    PinnedPackage {
        file: "bins_win32.zip.23e34a6d4b10596a44561a5100dac5585d2517da",
        bytes: 59_544_006,
        sha256: "8b712b2a3412a9066b7725f4e1c5cef9a7ca5b187b6585a5b92d25d09df0ba62",
    },
    PinnedPackage {
        file: "bins_win64_win32.zip.f29d67dc38a4be027f1734802697c668621a6da1",
        bytes: 10_509_550,
        sha256: "345f6e4bdc19b27ae53bf752c21e2d894e0e899d94823222fb426e890d1226b5",
    },
    PinnedPackage {
        file: "steam_win32.zip.3e96965d109fc2d4cc14206b2fc4ec960a746ed3",
        bytes: 2_307_664,
        sha256: "1369615c795b60de822876b4dc4042186cf58d0dc8f63ea1371167f667e16925",
    },
];

pub const REQUIRED_RUNTIME_FILES: &[&str] = &[
    "steam.exe",
    "steamclient64.dll",
    "tier0_s64.dll",
    "vstdlib_s64.dll",
];

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct SteamClientRuntimeStatus {
    pub installed: bool,
    pub verified: bool,
    pub cache_dir: String,
    pub total_pinned_bytes: usize,
    pub present_files: Vec<String>,
    pub missing_files: Vec<String>,
    pub steamclient64_sha256: Option<String>,
}

/// Validates a relative archive entry path against traversal, absolute paths, drive prefixes,
/// control characters, trailing dots/spaces, and symlinks.
pub fn validate_archive_entry_path(raw_name: &str) -> Result<String, SteamError> {
    let normalized = raw_name.replace('\\', "/");
    let trimmed = normalized.trim_end_matches('/');
    if trimmed.is_empty()
        || trimmed.len() >= 240
        || trimmed.contains(':')
        || trimmed.starts_with('/')
        || trimmed.chars().any(|c| (c as u32) < 32)
    {
        return Err(SteamError::ZipSlip(format!("invalid archive path: {raw_name}")));
    }
    for seg in trimmed.split('/') {
        if seg.is_empty()
            || seg == "."
            || seg == ".."
            || seg.ends_with('.')
            || seg.ends_with(' ')
        {
            return Err(SteamError::ZipSlip(format!("unsafe archive segment in {raw_name}")));
        }
    }
    Ok(trimmed.to_string())
}

/// Verifies URL uses HTTPS strictly on `client-update.akamai.steamstatic.com`.
pub fn is_allowed_valve_cdn_url(url: &str) -> bool {
    let parsed = match reqwest::Url::parse(url) {
        Ok(u) => u,
        Err(_) => return false,
    };
    parsed.scheme() == "https" && parsed.host_str() == Some(VALVE_CDN_HOST)
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(bytes);
    hex::encode(h.finalize())
}

fn sha256_file(path: &Path) -> Result<String, SteamError> {
    let mut f = std::fs::File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
    }
    Ok(hex::encode(h.finalize()))
}

pub fn status_in_cache(cache_root: &Path) -> SteamClientRuntimeStatus {
    let mut present = Vec::new();
    let mut missing = Vec::new();
    for rel in REQUIRED_RUNTIME_FILES {
        if cache_root.join(rel).is_file() {
            present.push((*rel).to_string());
        } else {
            missing.push((*rel).to_string());
        }
    }
    let client_path = cache_root.join("steamclient64.dll");
    let client_sha = if client_path.is_file() {
        sha256_file(&client_path).ok()
    } else {
        None
    };
    let installed = missing.is_empty();
    let verified = installed && client_sha.as_deref() == Some(EXPECTED_STEAMCLIENT64_SHA256);
    let total_pinned_bytes = PINNED_PACKAGES.iter().map(|p| p.bytes).sum();
    SteamClientRuntimeStatus {
        installed,
        verified,
        cache_dir: cache_root.to_string_lossy().to_string(),
        total_pinned_bytes,
        present_files: present,
        missing_files: missing,
        steamclient64_sha256: client_sha,
    }
}

/// Safely extracts a SHA-256-verified ZIP payload into `dest_dir`, rejecting traversal,
/// duplicate case-insensitive entries, symlinks, encrypted entries, and oversized totals.
pub fn extract_verified_zip(data: &[u8], dest_dir: &Path, seen: &mut HashSet<String>) -> Result<usize, SteamError> {
    let cursor = std::io::Cursor::new(data);
    let mut archive = zip::ZipArchive::new(cursor)
        .map_err(|e| SteamError::Crypto(format!("invalid steam zip archive: {e}")))?;
    if archive.len() > 256 {
        return Err(SteamError::Crypto("steam zip archive entry count exceeded 256".to_string()));
    }
    let mut total_written: usize = 0;
    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| SteamError::Crypto(format!("zip entry error: {e}")))?;
        if entry.encrypted() {
            return Err(SteamError::Crypto("encrypted zip entry rejected".to_string()));
        }
        if let Some(mode) = entry.unix_mode() {
            if (mode & 0o170000) == 0o120000 {
                return Err(SteamError::ZipSlip("symlink zip entry rejected".to_string()));
            }
        }
        let raw_name = entry.name().to_string();
        let is_dir = raw_name.ends_with('/') || raw_name.ends_with('\\');
        let clean = validate_archive_entry_path(&raw_name)?;
        if !seen.insert(clean.to_ascii_lowercase()) {
            return Err(SteamError::ZipSlip(format!("duplicate archive entry: {clean}")));
        }
        let out_path = dest_dir.join(&clean);
        if is_dir {
            std::fs::create_dir_all(&out_path)?;
            continue;
        }
        let declared = entry.size() as usize;
        if declared > 64 * 1024 * 1024 {
            return Err(SteamError::Crypto(format!("archive entry too large: {clean}")));
        }
        total_written = total_written.saturating_add(declared);
        if total_written > 256 * 1024 * 1024 {
            return Err(SteamError::Crypto("unpacked archive exceeded 256 MB cap".to_string()));
        }
        if let Some(parent) = out_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let mut out_file = std::fs::File::create(&out_path)?;
        let mut buf = Vec::with_capacity(declared.min(1024 * 1024));
        entry
            .read_to_end(&mut buf)
            .map_err(|e| SteamError::Crypto(format!("zip extract failed for {clean}: {e}")))?;
        out_file.write_all(&buf)?;
    }
    Ok(total_written)
}

/// Downloads, verifies, and unpacks the 3 pinned Valve client archives into `cache_root`.
pub async fn download_and_verify_components(cache_root: &Path) -> Result<SteamClientRuntimeStatus, SteamError> {
    let cur = status_in_cache(cache_root);
    if cur.verified {
        return Ok(cur);
    }
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(120))
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 4 {
                return attempt.error("too many redirects");
            }
            if is_allowed_valve_cdn_url(attempt.url().as_str()) {
                attempt.follow()
            } else {
                attempt.error("redirect escaped Valve update CDN host allowlist")
            }
        }))
        .use_rustls_tls()
        .build()
        .map_err(|e| SteamError::Network(e.to_string()))?;

    let stage = cache_root.with_extension("staging");
    if stage.exists() {
        let _ = std::fs::remove_dir_all(&stage);
    }
    std::fs::create_dir_all(&stage)?;

    let mut seen = HashSet::new();
    for pkg in PINNED_PACKAGES {
        let url = format!("{VALVE_CDN_ORIGIN}{}", pkg.file);
        if !is_allowed_valve_cdn_url(&url) {
            return Err(SteamError::InvalidInput(format!("disallowed CDN URL: {url}")));
        }
        let resp = client
            .get(&url)
            .send()
            .await
            .map_err(|e| SteamError::Network(format!("fetch {} failed: {e}", pkg.file)))?;
        if !resp.status().is_success() {
            return Err(SteamError::Network(format!(
                "Valve CDN HTTP {} for {}",
                resp.status(),
                pkg.file
            )));
        }
        let bytes = resp
            .bytes()
            .await
            .map_err(|e| SteamError::Network(format!("body {} failed: {e}", pkg.file)))?;
        if bytes.len() != pkg.bytes {
            let _ = std::fs::remove_dir_all(&stage);
            return Err(SteamError::Crypto(format!(
                "size mismatch for {}: got {}, expected {}",
                pkg.file,
                bytes.len(),
                pkg.bytes
            )));
        }
        let digest = sha256_hex(&bytes);
        if digest != pkg.sha256 {
            let _ = std::fs::remove_dir_all(&stage);
            return Err(SteamError::Crypto(format!(
                "SHA-256 mismatch for {}: got {digest}, expected {}",
                pkg.file, pkg.sha256
            )));
        }
        extract_verified_zip(&bytes, &stage, &mut seen)?;
    }

    let got_status = status_in_cache(&stage);
    if !got_status.verified {
        let _ = std::fs::remove_dir_all(&stage);
        return Err(SteamError::Crypto(format!(
            "unpacked steamclient64.dll verification failed: missing={:?} sha={:?}",
            got_status.missing_files, got_status.steamclient64_sha256
        )));
    }
    if cache_root.exists() {
        let _ = std::fs::remove_dir_all(cache_root);
    }
    if let Some(parent) = cache_root.parent() {
        std::fs::create_dir_all(parent)?;
    }
    std::fs::rename(&stage, cache_root)?;
    Ok(status_in_cache(cache_root))
}

/// Applies Valve Steam client discovery keys to `user.reg` and blocks `steamwebhelper.exe` via IFEO
/// in `system.reg` (idempotent, preserves unrelated registry sections).
pub fn patch_steam_registry_text(user_reg: &str, system_reg: &str) -> (String, String) {
    let mut u = user_reg.to_string();
    if !u.contains("[Software\\\\Valve\\\\Steam\\\\ActiveProcess]") {
        u.push_str(
            "\n[Software\\\\Valve\\\\Steam\\\\ActiveProcess]\n\
             \"SteamClientDll\"=\"C:\\\\Program Files (x86)\\\\Steam\\\\steamclient.dll\"\n\
             \"SteamClientDll64\"=\"C:\\\\Program Files (x86)\\\\Steam\\\\steamclient64.dll\"\n\
             \"Universe\"=\"Public\"\n",
        );
    }
    if !u.contains("[Software\\\\Valve\\\\Steam]") {
        u.push_str(
            "\n[Software\\\\Valve\\\\Steam]\n\
             \"SteamExe\"=\"C:\\\\Program Files (x86)\\\\Steam\\\\steam.exe\"\n\
             \"SteamPath\"=\"C:\\\\Program Files (x86)\\\\Steam\"\n",
        );
    }
    let mut s = system_reg.to_string();
    let ifeo_key = "[Software\\\\Microsoft\\\\Windows NT\\\\CurrentVersion\\\\Image File Execution Options\\\\steamwebhelper.exe]";
    if !s.contains(ifeo_key) {
        s.push_str(&format!(
            "\n{ifeo_key}\n\"Debugger\"=\"C:\\\\windows\\\\system32\\\\systray.exe\"\n"
        ));
    }
    (u, s)
}

/// Installs cached official Steam components into `<prefix_root>/drive_c/Program Files (x86)/Steam`
/// and writes registry discovery + `steamwebhelper.exe` block keys without starting Wine.
pub fn install_components_into_prefix(
    cache_root: &Path,
    prefix_root: &Path,
) -> Result<SteamClientRuntimeStatus, SteamError> {
    let st = status_in_cache(cache_root);
    if !st.verified {
        return Err(SteamError::InvalidInput(
            "official Steam components are not verified in cache yet".to_string(),
        ));
    }
    let dst_steam: PathBuf = prefix_root.join("drive_c").join(STEAM_RELATIVE_ROOT);
    std::fs::create_dir_all(&dst_steam)?;
    copy_tree_recursive(cache_root, &dst_steam)?;

    let user_reg_path = prefix_root.join("user.reg");
    let sys_reg_path = prefix_root.join("system.reg");
    let old_u = std::fs::read_to_string(&user_reg_path).unwrap_or_default();
    let old_s = std::fs::read_to_string(&sys_reg_path).unwrap_or_default();
    let (new_u, new_s) = patch_steam_registry_text(&old_u, &old_s);
    std::fs::write(&user_reg_path, new_u)?;
    std::fs::write(&sys_reg_path, new_s)?;
    Ok(st)
}

fn copy_tree_recursive(src: &Path, dst: &Path) -> Result<(), SteamError> {
    std::fs::create_dir_all(dst)?;
    for entry in std::fs::read_dir(src)? {
        let entry = entry?;
        let ty = entry.file_type()?;
        if ty.is_symlink() {
            continue;
        }
        let target = dst.join(entry.file_name());
        if ty.is_dir() {
            copy_tree_recursive(&entry.path(), &target)?;
        } else {
            std::fs::copy(entry.path(), target)?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_archive_path_validation_blocks_traversal_and_accepts_windows_slashes() {
        assert_eq!(
            validate_archive_entry_path(r"bin\steamclient64.dll").unwrap(),
            "bin/steamclient64.dll"
        );
        assert!(validate_archive_entry_path("../evil.dll").is_err());
        assert!(validate_archive_entry_path("/etc/passwd").is_err());
        assert!(validate_archive_entry_path(r"C:\windows\system32.dll").is_err());
        assert!(validate_archive_entry_path("foo/bar.").is_err());
        assert!(validate_archive_entry_path("foo/bar ").is_err());
    }

    #[test]
    fn test_valve_cdn_url_allowlist_and_registry_patch_idempotent() {
        assert!(is_allowed_valve_cdn_url(
            "https://client-update.akamai.steamstatic.com/steam_win32.zip.3e96965d109fc2d4cc14206b2fc4ec960a746ed3"
        ));
        assert!(!is_allowed_valve_cdn_url("http://client-update.akamai.steamstatic.com/a.zip"));
        assert!(!is_allowed_valve_cdn_url("https://evil.example.com/a.zip"));

        let (u1, s1) = patch_steam_registry_text("", "");
        assert!(u1.contains("steamclient64.dll"));
        assert!(s1.contains("steamwebhelper.exe"));
        let (u2, s2) = patch_steam_registry_text(&u1, &s1);
        assert_eq!(u1, u2);
        assert_eq!(s1, s2);
    }

    #[test]
    fn test_status_in_cache_detects_missing_and_pinned_total_bytes() {
        let tmp = std::env::temp_dir().join(format!("mb_steam_rt_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir_all(&tmp).unwrap();
        let st = status_in_cache(&tmp);
        assert!(!st.installed);
        assert!(!st.verified);
        assert_eq!(st.total_pinned_bytes, 59_544_006 + 10_509_550 + 2_307_664);
        assert_eq!(st.missing_files.len(), REQUIRED_RUNTIME_FILES.len());
        let _ = std::fs::remove_dir_all(&tmp);
    }
}

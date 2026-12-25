//! 100% offline, deterministic unit tests for `machbox_core::steam` and Steam C FFI.

use std::collections::HashMap;
use std::ffi::{CStr, CString};
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use rsa::traits::PublicKeyParts;
use rsa::{Pkcs1v15Encrypt, RsaPrivateKey};
use sha2::{Digest, Sha256};

use machbox_core::ffi::{
    machbox_free_string, machbox_steam_cancel_task, machbox_steam_download_depot_json,
    machbox_steam_login_credentials_json, machbox_steam_plan_install_json,
    machbox_steam_qr_poll_json, machbox_steam_restore_session_json, MACHBOX_ERR_NULL_PTR,
    MACHBOX_ERR_OPERATION_FAILED, MACHBOX_OK,
};
use machbox_core::inspector::ExecutionMode;
use machbox_core::macho::{
    CPU_TYPE_ARM64, CPU_TYPE_X86_64, FAT_MAGIC, MH_MAGIC_64,
};
use machbox_core::steam::auth::{
    login_with_credentials, poll_qr_login, restore_session_from_refresh_token, start_qr_login,
    AuthApiTransport, BoxFuture as AuthBoxFuture, CredentialsLoginRequest, SteamSession,
};
use machbox_core::steam::cm::{BoxFuture as CmBoxFuture, CdnServer, CdnTransport, SteamBackend};
use machbox_core::steam::crypto::{
    compress_pkzip, compress_vsza_raw_zstd, compress_vzip, decrypt_decompress_and_verify_chunk,
    steam_adler32, symmetric_decrypt_depot_chunk, symmetric_encrypt_depot_chunk,
};
use machbox_core::steam::downloader::{
    download_depot_manifest, list_leftover_temp_files, load_resume_state, DownloadConfig,
    INSTALL_RECEIPT_FILE, RESUME_STATE_FILE,
};
use machbox_core::steam::manifest::{
    parse_depot_manifest, parse_pics_appinfo_vdf, serialize_depot_manifest, DepotManifest,
    ManifestChunk, ManifestFile, PicsAppInfo,
};
use machbox_core::steam::planner::plan_install;
use machbox_core::steam::proto::{
    decode_get_manifest_request_code_resp, decode_pics_product_info_vdf,
    encode_get_manifest_request_code_req, encode_pics_product_info_req, AllowedConfirmation,
    BeginAuthViaCredentialsResponse, BeginAuthViaQrResponse, PasswordRsaPublicKey,
    PollAuthStatusResponse, ProtoReader, ProtoWriter,
};
use machbox_core::steam::{
    cancel_task, register_task, shared_runtime, SteamError, TaskRegistrationGuard,
};

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(prefix: &str) -> Self {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "machbox_steam_test_{prefix}_{}_{}",
            std::process::id(),
            nanos
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self { path }
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn test_depot_key() -> [u8; 32] {
    [
        0x10, 0x21, 0x32, 0x43, 0x54, 0x65, 0x76, 0x87, 0x98, 0xA9, 0xBA, 0xCB, 0xDC, 0xED,
        0xFE, 0x0F, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC,
        0xDD, 0xEE, 0xFF, 0x00,
    ]
}

fn sha1_fake_for_chunk(label: &[u8]) -> String {
    let digest = Sha256::digest(label);
    hex::encode(&digest[0..20])
}

fn build_thin_macho_header(cputype: u32) -> Vec<u8> {
    let mut b = vec![0u8; 64];
    b[0..4].copy_from_slice(&MH_MAGIC_64.to_le_bytes());
    b[4..8].copy_from_slice(&cputype.to_le_bytes());
    b[8..12].copy_from_slice(&0u32.to_le_bytes());
    b[12..16].copy_from_slice(&2u32.to_le_bytes()); // MH_EXECUTE
    b
}

fn build_fat_macho_header(cputypes: &[u32]) -> Vec<u8> {
    let mut b = Vec::new();
    b.extend_from_slice(&FAT_MAGIC.to_be_bytes());
    b.extend_from_slice(&(cputypes.len() as u32).to_be_bytes());
    let mut off = 4096u32;
    for &ct in cputypes {
        b.extend_from_slice(&ct.to_be_bytes());
        b.extend_from_slice(&0u32.to_be_bytes());
        b.extend_from_slice(&off.to_be_bytes());
        b.extend_from_slice(&4096u32.to_be_bytes());
        b.extend_from_slice(&12u32.to_be_bytes());
        off += 4096;
    }
    b.resize(64, 0);
    b
}

fn encode_encrypted_vzip_chunk(
    plain: &[u8],
    key: &[u8; 32],
    iv_seed: u8,
) -> (Vec<u8>, ManifestChunk) {
    let comp = compress_vzip(plain).unwrap();
    let iv = [iv_seed; 16];
    let enc = symmetric_encrypt_depot_chunk(&comp, key, &iv).unwrap();
    let sha_hex = sha1_fake_for_chunk(&enc);
    let crc_adler32 = steam_adler32(plain);
    let chunk = ManifestChunk {
        sha_hex,
        crc_adler32,
        offset: 0,
        cb_original: plain.len() as u32,
        cb_compressed: comp.len() as u32,
    };
    (enc, chunk)
}

// ---------- 1. Crypto & Decompression Tests ----------

#[test]
fn crypto_aes_ecb_cbc_roundtrip_and_bad_key_rejected() {
    let key = test_depot_key();
    let iv = [0x42u8; 16];
    let msg = b"Hello Steam Depot Encryption Pipeline!";
    let enc = symmetric_encrypt_depot_chunk(msg, &key, &iv).unwrap();
    let dec = symmetric_decrypt_depot_chunk(&enc, &key).unwrap();
    assert_eq!(dec, msg);

    let mut wrong_key = key;
    wrong_key[0] ^= 0xFF;
    let wrong_res = symmetric_decrypt_depot_chunk(&enc, &wrong_key);
    assert!(wrong_res.is_err() || wrong_res.unwrap() != msg);
}

#[test]
fn crypto_vzip_lzma_roundtrip_and_adler_check() {
    let key = test_depot_key();
    let payload: Vec<u8> = (0..16384u32).map(|i| ((i * 31) & 0xFF) as u8).collect();
    let (enc, chunk) = encode_encrypted_vzip_chunk(&payload, &key, 0x11);

    let out = decrypt_decompress_and_verify_chunk(
        &enc,
        &key,
        chunk.cb_original,
        chunk.crc_adler32,
    )
    .unwrap();
    assert_eq!(out, payload);

    // Wrong Adler-32 must fail
    let err = decrypt_decompress_and_verify_chunk(
        &enc,
        &key,
        chunk.cb_original,
        chunk.crc_adler32 ^ 1,
    )
    .unwrap_err();
    assert!(matches!(err, SteamError::Crypto(_)));
}

#[test]
fn crypto_vsza_zstd_ruzstd_roundtrip_and_crc_check() {
    let key = test_depot_key();
    let payload = b"MachBox pure-Rust VSZa Zstd payload verified by ruzstd!".repeat(120);
    let vsza = compress_vsza_raw_zstd(&payload).unwrap();
    let enc = symmetric_encrypt_depot_chunk(&vsza, &key, &[0x22; 16]).unwrap();

    let out = decrypt_decompress_and_verify_chunk(
        &enc,
        &key,
        payload.len() as u32,
        steam_adler32(&payload),
    )
    .unwrap();
    assert_eq!(out, payload);
}

#[test]
fn crypto_pkzip_roundtrip_and_size_mismatch_rejected() {
    let key = test_depot_key();
    let payload = b"PKZip Depot Chunk Verification Data 1234567890".to_vec();
    let zip_bytes = compress_pkzip(&payload).unwrap();
    let enc = symmetric_encrypt_depot_chunk(&zip_bytes, &key, &[0x33; 16]).unwrap();

    let out = decrypt_decompress_and_verify_chunk(
        &enc,
        &key,
        payload.len() as u32,
        steam_adler32(&payload),
    )
    .unwrap();
    assert_eq!(out, payload);

    let err = decrypt_decompress_and_verify_chunk(
        &enc,
        &key,
        (payload.len() + 1) as u32,
        steam_adler32(&payload),
    )
    .unwrap_err();
    assert!(matches!(err, SteamError::Crypto(_)));
}

// ---------- 2. Manifest Serialization & VDF Parsing Tests ----------

#[test]
fn manifest_serialize_and_parse_with_encrypted_filenames() {
    let key = test_depot_key();
    let orig = DepotManifest {
        depot_id: 413151,
        manifest_id: 9988776655443322,
        creation_time: 1_700_000_000,
        total_original_bytes: 2048,
        total_compressed_bytes: 512,
        files: vec![ManifestFile {
            filename: "Stardew Valley.app/Contents/MacOS/StardewValley".to_string(),
            size: 2048,
            flags: 0x100,
            is_directory: false,
            is_executable: true,
            is_symlink: false,
            linktarget: String::new(),
            chunks: vec![ManifestChunk {
                sha_hex: sha1_fake_for_chunk(b"chunk0"),
                crc_adler32: 0x12345678,
                offset: 0,
                cb_original: 2048,
                cb_compressed: 512,
            }],
        }],
    };
    let bin = serialize_depot_manifest(&orig, Some(&key), &[0x77; 16]).unwrap();
    assert!(parse_depot_manifest(&bin, None).is_err());

    let parsed = parse_depot_manifest(&bin, Some(&key)).unwrap();
    assert_eq!(parsed.depot_id, orig.depot_id);
    assert_eq!(parsed.manifest_id, orig.manifest_id);
    assert_eq!(parsed.files[0].filename, orig.files[0].filename);
    assert!(parsed.files[0].is_executable);
    assert_eq!(parsed.files[0].chunks[0].crc_adler32, 0x12345678);
}

#[test]
fn manifest_pics_vdf_parses_macos_windows_depots_and_launches() {
    let vdf = r#"
    "appinfo" {
        "common" { "name" "Celeste" }
        "config" {
            "launch" {
                "0" {
                    "executable" "Celeste.exe"
                    "config" { "oslist" "windows" }
                }
                "1" {
                    "executable" "Celeste.app/Contents/MacOS/Celeste"
                    "config" { "oslist" "macos" }
                }
            }
        }
        "depots" {
            "504231" {
                "config" { "oslist" "windows" "osarch" "64" }
                "manifests" { "public" { "gid" "111111" "size" "1200000000" } }
            }
            "504232" {
                "config" { "oslist" "macos" }
                "manifests" { "public" { "gid" "222222" "size" "1300000000" } }
            }
        }
    }
    "#;
    let pics = parse_pics_appinfo_vdf(504230, vdf);
    assert_eq!(pics.name, "Celeste");
    assert_eq!(pics.launches.len(), 2);
    assert_eq!(pics.depots.len(), 2);
    assert_eq!(pics.depots[0].depot_id, 504231);
    assert_eq!(pics.depots[0].oslist, vec!["windows"]);
    assert_eq!(pics.depots[1].depot_id, 504232);
    assert_eq!(pics.depots[1].public_manifest_id, Some(222222));
}

// ---------- 3. Streaming Downloader Mock Infrastructure ----------

type ChunkBehaviorFn =
    dyn Fn(&CdnServer, &str, usize) -> Result<(Vec<u8>, u64), SteamError> + Send + Sync;

struct MockCdn {
    chunks: HashMap<(u32, String), Vec<u8>>,
    fetch_counts: Mutex<HashMap<String, usize>>,
    total_fetches: AtomicUsize,
    delays_ms: HashMap<String, u64>,
    cancel_after_fetches: Option<(usize, u64)>,
    custom_behavior: Option<Box<ChunkBehaviorFn>>,
}

impl MockCdn {
    fn new() -> Self {
        Self {
            chunks: HashMap::new(),
            fetch_counts: Mutex::new(HashMap::new()),
            total_fetches: AtomicUsize::new(0),
            delays_ms: HashMap::new(),
            cancel_after_fetches: None,
            custom_behavior: None,
        }
    }

    fn count_for(&self, sha: &str) -> usize {
        self.fetch_counts
            .lock()
            .unwrap()
            .get(sha)
            .copied()
            .unwrap_or(0)
    }
}

impl CdnTransport for MockCdn {
    fn fetch_chunk<'a>(
        &'a self,
        server: &'a CdnServer,
        depot_id: u32,
        chunk_sha_hex: &'a str,
        cancel: &'a AtomicBool,
    ) -> CmBoxFuture<'a, Result<Vec<u8>, SteamError>> {
        Box::pin(async move {
            if cancel.load(Ordering::SeqCst) {
                return Err(SteamError::Cancelled);
            }
            let n = self.total_fetches.fetch_add(1, Ordering::SeqCst) + 1;
            let per_chunk_n = {
                let mut guard = self.fetch_counts.lock().unwrap();
                let entry = guard.entry(chunk_sha_hex.to_string()).or_insert(0);
                *entry += 1;
                *entry
            };

            if let Some(delay) = self.delays_ms.get(chunk_sha_hex) {
                tokio::time::sleep(Duration::from_millis(*delay)).await;
            }
            if let Some((threshold, task_id)) = self.cancel_after_fetches {
                if n >= threshold {
                    cancel_task(task_id);
                }
            }
            if cancel.load(Ordering::SeqCst) {
                return Err(SteamError::Cancelled);
            }
            if let Some(cb) = &self.custom_behavior {
                let (bytes, delay_ms) = cb(server, chunk_sha_hex, per_chunk_n)?;
                if delay_ms > 0 {
                    tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                }
                return Ok(bytes);
            }
            self.chunks
                .get(&(depot_id, chunk_sha_hex.to_string()))
                .cloned()
                .ok_or_else(|| {
                    SteamError::Network(format!("chunk {chunk_sha_hex} missing in mock CDN"))
                })
        })
    }
}

fn build_multi_chunk_manifest(
    depot_id: u32,
    manifest_id: u64,
    key: &[u8; 32],
    file1_name: &str,
    file1_data: &[u8],
    chunk_size: usize,
) -> (DepotManifest, HashMap<(u32, String), Vec<u8>>) {
    let mut chunks = Vec::new();
    let mut cdn_map = HashMap::new();
    let mut off = 0usize;
    let mut idx = 0u8;
    while off < file1_data.len() {
        let end = (off + chunk_size).min(file1_data.len());
        let slice = &file1_data[off..end];
        let (enc, mut c) = encode_encrypted_vzip_chunk(slice, key, idx.wrapping_add(1));
        c.offset = off as u64;
        cdn_map.insert((depot_id, c.sha_hex.clone()), enc);
        chunks.push(c);
        off = end;
        idx += 1;
    }

    let manifest = DepotManifest {
        depot_id,
        manifest_id,
        creation_time: 1_700_000_000,
        total_original_bytes: file1_data.len() as u64,
        total_compressed_bytes: 0,
        files: vec![ManifestFile {
            filename: file1_name.to_string(),
            size: file1_data.len() as u64,
            flags: 0x100,
            is_directory: false,
            is_executable: true,
            is_symlink: false,
            linktarget: String::new(),
            chunks,
        }],
    };
    (manifest, cdn_map)
}

#[test]
fn download_concurrent_out_of_order_pwrite_matches_sha256_zero_leftovers() {
    let td = TempDir::new("pwrite_ooo");
    let key = test_depot_key();
    let raw: Vec<u8> = (0..12_288u32)
        .map(|i| ((i * 17 + i / 7) & 0xFF) as u8)
        .collect();
    let expected_sha = Sha256::digest(&raw);

    let (manifest, cdn_map) =
        build_multi_chunk_manifest(5001, 777, &key, "bin/GameBinary", &raw, 2048);
    assert_eq!(manifest.files[0].chunks.len(), 6);

    let mut mock_cdn = MockCdn::new();
    // Stagger earlier chunks longer than later chunks to force out-of-order completion!
    for (i, c) in manifest.files[0].chunks.iter().enumerate() {
        let delay = ((5 - i) * 12) as u64;
        mock_cdn.delays_ms.insert(c.sha_hex.clone(), delay);
    }
    mock_cdn.chunks = cdn_map;
    let cdn = Arc::new(mock_cdn);
    let servers = vec![CdnServer {
        host: "mock1.cdn.local".to_string(),
        https_supported: true,
        priority: 0,
    }];

    let progress_calls = Arc::new(AtomicUsize::new(0));
    let progress_clone = progress_calls.clone();
    let rt = shared_runtime().unwrap();
    let guard = TaskRegistrationGuard::new(0);

    let receipt = rt
        .block_on(download_depot_manifest(
            12345,
            &manifest,
            &key,
            &servers,
            cdn,
            &td.path,
            guard.cancel_flag().clone(),
            DownloadConfig {
                max_concurrency: 4,
                base_backoff_ms: 1,
                ..Default::default()
            },
            move |_done, _tot| {
                progress_clone.fetch_add(1, Ordering::Relaxed);
            },
        ))
        .unwrap();

    assert_eq!(receipt.chunks_downloaded, 6);
    assert_eq!(receipt.bytes_written, raw.len() as u64);
    assert!(td.path.join(INSTALL_RECEIPT_FILE).exists());
    assert!(!td.path.join(RESUME_STATE_FILE).exists());
    assert!(list_leftover_temp_files(&td.path).is_empty());
    assert!(progress_calls.load(Ordering::Relaxed) >= 2);

    let disk_bytes = fs::read(td.path.join("bin/GameBinary")).unwrap();
    assert_eq!(Sha256::digest(&disk_bytes), expected_sha);
}

#[test]
fn download_midflight_cancel_at_50pct_then_zero_duplicate_resume() {
    let td = TempDir::new("cancel_resume");
    let key = test_depot_key();
    let raw: Vec<u8> = (0..12_288u32)
        .map(|i| ((i * 29 + 3) & 0xFF) as u8)
        .collect();
    let expected_sha = Sha256::digest(&raw);

    let (manifest, cdn_map) =
        build_multi_chunk_manifest(5002, 888, &key, "data/asset.bin", &raw, 2048);
    assert_eq!(manifest.files[0].chunks.len(), 6);

    let task_id = 424242u64;
    let mut mock_cdn = MockCdn::new();
    mock_cdn.chunks = cdn_map;
    // Sequential concurrency=1 so first 3 chunks succeed cleanly and fetch #4 cancels!
    mock_cdn.cancel_after_fetches = Some((4, task_id));
    let cdn = Arc::new(mock_cdn);
    let servers = vec![CdnServer {
        host: "mock1.cdn.local".to_string(),
        https_supported: true,
        priority: 0,
    }];

    let rt = shared_runtime().unwrap();
    let guard1 = TaskRegistrationGuard::new(task_id);
    let err = rt
        .block_on(download_depot_manifest(
            999,
            &manifest,
            &key,
            &servers,
            cdn.clone(),
            &td.path,
            guard1.cancel_flag().clone(),
            DownloadConfig {
                max_concurrency: 1,
                base_backoff_ms: 1,
                ..Default::default()
            },
            |_, _| {},
        ))
        .unwrap_err();
    assert_eq!(err, SteamError::Cancelled);
    drop(guard1);

    let resume_state = load_resume_state(&td.path).expect("resume state file must exist");
    assert_eq!(resume_state.completed_chunks.len(), 3);
    let first_phase_counts: HashMap<String, usize> =
        cdn.fetch_counts.lock().unwrap().clone();
    assert_eq!(first_phase_counts.values().filter(|&&v| v == 1).count(), 4);

    // Clear cancellation trigger & remove fetch #4 fail effect, resume download
    let mut resume_cdn = MockCdn::new();
    resume_cdn.chunks = cdn.chunks.clone();
    let resume_cdn = Arc::new(resume_cdn);

    let guard2 = TaskRegistrationGuard::new(0);
    let receipt = rt
        .block_on(download_depot_manifest(
            999,
            &manifest,
            &key,
            &servers,
            resume_cdn.clone(),
            &td.path,
            guard2.cancel_flag().clone(),
            DownloadConfig {
                max_concurrency: 4,
                base_backoff_ms: 1,
                ..Default::default()
            },
            |_, _| {},
        ))
        .unwrap();

    assert_eq!(receipt.chunks_skipped_resume, 3);
    assert_eq!(receipt.chunks_downloaded, 3);
    // Completed chunks from phase 1 were NEVER re-fetched during resume!
    for key_str in &resume_state.completed_chunks {
        let sha = key_str.split(':').nth(2).unwrap();
        assert_eq!(resume_cdn.count_for(sha), 0, "chunk {sha} was re-fetched!");
    }

    let final_bytes = fs::read(td.path.join("data/asset.bin")).unwrap();
    assert_eq!(Sha256::digest(&final_bytes), expected_sha);
}

#[test]
fn download_adler32_corruption_triggers_fallback_cdn_retry_success() {
    let td = TempDir::new("cdn_failover");
    let key = test_depot_key();
    let raw = b"Important verified asset payload bytes for retry test!".repeat(25);
    let expected_sha = Sha256::digest(&raw);
    let (manifest, cdn_map) =
        build_multi_chunk_manifest(5003, 101, &key, "game/ok.dat", &raw, 4096);

    let mut mock_cdn = MockCdn::new();
    let cdn_map_clone = cdn_map.clone();
    mock_cdn.custom_behavior = Some(Box::new(move |srv, sha, _attempt| {
        let mut bytes = cdn_map_clone.get(&(5003, sha.to_string())).unwrap().clone();
        if srv.host == "bad-cdn.local" {
            // Corrupt ciphertext so AES/Adler fails cleanly on bad CDN
            let last = bytes.len() - 1;
            bytes[last] ^= 0xFF;
        }
        Ok((bytes, 0))
    }));
    let cdn = Arc::new(mock_cdn);
    let servers = vec![
        CdnServer {
            host: "bad-cdn.local".to_string(),
            https_supported: true,
            priority: 0,
        },
        CdnServer {
            host: "good-cdn.local".to_string(),
            https_supported: true,
            priority: 1,
        },
    ];

    let rt = shared_runtime().unwrap();
    let guard = TaskRegistrationGuard::new(0);
    let receipt = rt
        .block_on(download_depot_manifest(
            111,
            &manifest,
            &key,
            &servers,
            cdn,
            &td.path,
            guard.cancel_flag().clone(),
            DownloadConfig {
                max_concurrency: 2,
                max_cdn_retries: 3,
                base_backoff_ms: 1,
                ..Default::default()
            },
            |_, _| {},
        ))
        .unwrap();

    assert_eq!(receipt.bytes_written, raw.len() as u64);
    assert_eq!(
        Sha256::digest(&fs::read(td.path.join("game/ok.dat")).unwrap()),
        expected_sha
    );
}

#[test]
fn download_exhausted_cdn_retries_returns_error() {
    let td = TempDir::new("cdn_exhaust");
    let key = test_depot_key();
    let raw = vec![0xABu8; 1024];
    let (manifest, _) = build_multi_chunk_manifest(5004, 102, &key, "broken.dat", &raw, 1024);

    let cdn = Arc::new(MockCdn::new()); // empty -> every fetch returns Network error
    let servers = vec![CdnServer {
        host: "down.local".to_string(),
        https_supported: true,
        priority: 0,
    }];

    let rt = shared_runtime().unwrap();
    let guard = TaskRegistrationGuard::new(0);
    let err = rt
        .block_on(download_depot_manifest(
            112,
            &manifest,
            &key,
            &servers,
            cdn.clone(),
            &td.path,
            guard.cancel_flag().clone(),
            DownloadConfig {
                max_concurrency: 1,
                max_cdn_retries: 3,
                base_backoff_ms: 1,
                ..Default::default()
            },
            |_, _| {},
        ))
        .unwrap_err();
    assert!(matches!(err, SteamError::Network(_)));
    assert_eq!(cdn.total_fetches.load(Ordering::SeqCst), 3);
}

#[test]
fn download_zip_slip_rejected_and_utf8_nfc_normalized() {
    let key = test_depot_key();
    let servers = vec![CdnServer {
        host: "cdn.local".to_string(),
        https_supported: true,
        priority: 0,
    }];
    let rt = shared_runtime().unwrap();

    for evil_path in ["../escape.bin", "/etc/passwd", r"C:\Windows\evil.dll"] {
        let td = TempDir::new("zipslip");
        let (manifest, cdn_map) =
            build_multi_chunk_manifest(5005, 1, &key, evil_path, b"evil", 1024);
        let mut cdn = MockCdn::new();
        cdn.chunks = cdn_map;
        let guard = TaskRegistrationGuard::new(0);
        let err = rt
            .block_on(download_depot_manifest(
                1,
                &manifest,
                &key,
                &servers,
                Arc::new(cdn),
                &td.path,
                guard.cancel_flag().clone(),
                DownloadConfig::default(),
                |_, _| {},
            ))
            .unwrap_err();
        assert!(matches!(err, SteamError::ZipSlip(_)), "failed to reject {evil_path}");
    }

    // NFD Japanese decomposed "テ\u{3099}" ("デ") must normalize to NFC "ゲーム_データ.dat"
    let td_nfc = TempDir::new("nfc");
    let nfd_name = "ゲーム_テ\u{3099}ータ.dat";
    let (manifest, cdn_map) =
        build_multi_chunk_manifest(5006, 2, &key, nfd_name, b"nfc ok", 1024);
    let mut cdn = MockCdn::new();
    cdn.chunks = cdn_map;
    let guard = TaskRegistrationGuard::new(0);
    rt.block_on(download_depot_manifest(
        2,
        &manifest,
        &key,
        &servers,
        Arc::new(cdn),
        &td_nfc.path,
        guard.cancel_flag().clone(),
        DownloadConfig::default(),
        |_, _| {},
    ))
    .unwrap();

    let expected_nfc = td_nfc.path.join("ゲーム_データ.dat");
    assert!(expected_nfc.exists(), "NFC normalized file missing");
    assert_eq!(fs::read(expected_nfc).unwrap(), b"nfc ok");
}

// ---------- 4. First-Chunk Anti-Spoofing Planner Decision Tree ----------

struct MockBackend {
    app_info: PicsAppInfo,
    keys: HashMap<u32, [u8; 32]>,
    manifests: HashMap<u32, DepotManifest>,
    servers: Vec<CdnServer>,
}

impl SteamBackend for MockBackend {
    fn fetch_pics_appinfo<'a>(&'a self, _app_id: u32) -> CmBoxFuture<'a, Result<PicsAppInfo, SteamError>> {
        Box::pin(async move { Ok(self.app_info.clone()) })
    }

    fn fetch_depot_key<'a>(
        &'a self,
        _app_id: u32,
        depot_id: u32,
    ) -> CmBoxFuture<'a, Result<[u8; 32], SteamError>> {
        Box::pin(async move {
            self.keys
                .get(&depot_id)
                .copied()
                .ok_or_else(|| SteamError::Protocol(format!("missing mock key {depot_id}")))
        })
    }

    fn fetch_depot_manifest<'a>(
        &'a self,
        _app_id: u32,
        depot_id: u32,
        _manifest_id: u64,
        _depot_key: Option<&'a [u8; 32]>,
    ) -> CmBoxFuture<'a, Result<DepotManifest, SteamError>> {
        Box::pin(async move {
            self.manifests
                .get(&depot_id)
                .cloned()
                .ok_or_else(|| SteamError::Protocol(format!("missing mock manifest {depot_id}")))
        })
    }

    fn fetch_cdn_servers<'a>(&'a self) -> CmBoxFuture<'a, Result<Vec<CdnServer>, SteamError>> {
        Box::pin(async move { Ok(self.servers.clone()) })
    }
}

fn empty_file(name: &str, size: u64) -> ManifestFile {
    ManifestFile {
        filename: name.to_string(),
        size,
        flags: 0,
        is_directory: false,
        is_executable: false,
        is_symlink: false,
        linktarget: String::new(),
        chunks: Vec::new(),
    }
}

#[test]
fn planner_spoofed_mac_x86_64_plus_fna_downgrades_to_l2_with_fmod_aux() {
    let key = test_depot_key();
    let vdf = r#"
    "appinfo" {
        "common" { "name" "Celeste" }
        "depots" {
            "504231" {
                "config" { "oslist" "windows" }
                "manifests" { "public" { "gid" "101" "size" "900000" } }
            }
            "504232" {
                "config" { "oslist" "macos" }
                "manifests" { "public" { "gid" "102" "size" "950000" } }
            }
        }
    }"#;
    let app_info = parse_pics_appinfo_vdf(504230, vdf);

    // Spoofed Mac binary is x86_64 ONLY, plus Mac depot contains libfmod.dylib
    let x86_macho = build_thin_macho_header(CPU_TYPE_X86_64);
    let (enc_mac, mac_c0) = encode_encrypted_vzip_chunk(&x86_macho, &key, 1);
    let mac_manifest = DepotManifest {
        depot_id: 504232,
        manifest_id: 102,
        creation_time: 1,
        total_original_bytes: 950_000,
        total_compressed_bytes: 400_000,
        files: vec![
            ManifestFile {
                filename: "Celeste.app/Contents/MacOS/Celeste".to_string(),
                size: x86_macho.len() as u64,
                flags: 0x100,
                is_directory: false,
                is_executable: true,
                is_symlink: false,
                linktarget: String::new(),
                chunks: vec![mac_c0.clone()],
            },
            empty_file("Celeste.app/Contents/MacOS/libfmod.dylib", 512_000),
        ],
    };

    let win_manifest = DepotManifest {
        depot_id: 504231,
        manifest_id: 101,
        creation_time: 1,
        total_original_bytes: 900_000,
        total_compressed_bytes: 380_000,
        files: vec![
            empty_file("Celeste.exe", 500_000),
            empty_file("FNA.dll", 250_000),
            empty_file("fmod.dll", 150_000),
        ],
    };

    let mut keys = HashMap::new();
    keys.insert(504231, key);
    keys.insert(504232, key);
    let mut manifests = HashMap::new();
    manifests.insert(504231, win_manifest);
    manifests.insert(504232, mac_manifest);

    let backend = MockBackend {
        app_info,
        keys,
        manifests,
        servers: vec![CdnServer {
            host: "cdn.local".to_string(),
            https_supported: true,
            priority: 0,
        }],
    };
    let mut cdn = MockCdn::new();
    cdn.chunks.insert((504232, mac_c0.sha_hex), enc_mac);

    let plan = shared_runtime()
        .unwrap()
        .block_on(plan_install(504230, &backend, &cdn, &AtomicBool::new(false)))
        .unwrap();

    assert_eq!(plan.tier, "L2");
    assert_eq!(plan.badge, "blue_repack");
    assert_eq!(plan.execution_mode, ExecutionMode::ArmRepack);
    assert!(!plan.requires_p12_resign);
    assert!(!plan.requires_jit);
    assert_eq!(plan.selected_depot_id, Some(504231));
    assert_eq!(plan.mac_arm64_verified, Some(false));
    assert!(plan.fmod_dependency);
    assert_eq!(plan.auxiliary_extractions.len(), 1);
    assert!(plan.auxiliary_extractions[0].filename.ends_with("libfmod.dylib"));
}

#[test]
fn planner_real_fat_universal_mac_arm64_selects_l0_with_single_chunk_probe() {
    let key = test_depot_key();
    let vdf = r#"
    "appinfo" {
        "common" { "name" "UniversalARMGame" }
        "depots" {
            "6001" {
                "config" { "oslist" "macos" }
                "manifests" { "public" { "gid" "901" "size" "2000000" } }
            }
        }
    }"#;
    let fat_hdr = build_fat_macho_header(&[CPU_TYPE_X86_64, CPU_TYPE_ARM64]);
    let (enc_c0, c0) = encode_encrypted_vzip_chunk(&fat_hdr, &key, 1);
    let (enc_c1, mut c1) = encode_encrypted_vzip_chunk(b"second chunk never probed", &key, 2);
    c1.offset = 1_048_576;

    let mac_manifest = DepotManifest {
        depot_id: 6001,
        manifest_id: 901,
        creation_time: 1,
        total_original_bytes: 2_000_000,
        total_compressed_bytes: 1_000_000,
        files: vec![ManifestFile {
            filename: "Uni.app/Contents/MacOS/Uni".to_string(),
            size: 2_000_000,
            flags: 0x100,
            is_directory: false,
            is_executable: true,
            is_symlink: false,
            linktarget: String::new(),
            chunks: vec![c0.clone(), c1.clone()],
        }],
    };

    let mut keys = HashMap::new();
    keys.insert(6001, key);
    let mut manifests = HashMap::new();
    manifests.insert(6001, mac_manifest);
    let backend = MockBackend {
        app_info: parse_pics_appinfo_vdf(6000, vdf),
        keys,
        manifests,
        servers: vec![CdnServer {
            host: "cdn.local".to_string(),
            https_supported: true,
            priority: 0,
        }],
    };
    let mut cdn = MockCdn::new();
    cdn.chunks.insert((6001, c0.sha_hex.clone()), enc_c0);
    cdn.chunks.insert((6001, c1.sha_hex.clone()), enc_c1);

    let plan = shared_runtime()
        .unwrap()
        .block_on(plan_install(6000, &backend, &cdn, &AtomicBool::new(false)))
        .unwrap();

    assert_eq!(plan.tier, "L0");
    assert_eq!(plan.badge, "green_native");
    assert_eq!(plan.execution_mode, ExecutionMode::ArmNative);
    assert!(plan.requires_p12_resign);
    assert!(!plan.requires_jit);
    assert_eq!(plan.mac_arm64_verified, Some(true));
    assert_eq!(cdn.total_fetches.load(Ordering::SeqCst), 1);
    assert_eq!(cdn.count_for(&c1.sha_hex), 0);
}

#[test]
fn planner_real_thin_arm64_mac_selects_l0() {
    let key = test_depot_key();
    let vdf = r#"
    "appinfo" {
        "common" { "name" "ThinArmGame" }
        "depots" {
            "6101" {
                "config" { "oslist" "macos" }
                "manifests" { "public" { "gid" "902" "size" "500000" } }
            }
        }
    }"#;
    let arm_hdr = build_thin_macho_header(CPU_TYPE_ARM64);
    let (enc_c0, c0) = encode_encrypted_vzip_chunk(&arm_hdr, &key, 5);
    let mac_manifest = DepotManifest {
        depot_id: 6101,
        manifest_id: 902,
        creation_time: 1,
        total_original_bytes: 500_000,
        total_compressed_bytes: 250_000,
        files: vec![ManifestFile {
            filename: "Arm.app/Contents/MacOS/Arm".to_string(),
            size: 500_000,
            flags: 0x100,
            is_directory: false,
            is_executable: true,
            is_symlink: false,
            linktarget: String::new(),
            chunks: vec![c0.clone()],
        }],
    };
    let mut keys = HashMap::new();
    keys.insert(6101, key);
    let mut manifests = HashMap::new();
    manifests.insert(6101, mac_manifest);
    let backend = MockBackend {
        app_info: parse_pics_appinfo_vdf(6100, vdf),
        keys,
        manifests,
        servers: vec![CdnServer {
            host: "cdn.local".to_string(),
            https_supported: true,
            priority: 0,
        }],
    };
    let mut cdn = MockCdn::new();
    cdn.chunks.insert((6101, c0.sha_hex), enc_c0);

    let plan = shared_runtime()
        .unwrap()
        .block_on(plan_install(6100, &backend, &cdn, &AtomicBool::new(false)))
        .unwrap();
    assert_eq!(plan.tier, "L0");
    assert_eq!(plan.execution_mode, ExecutionMode::ArmNative);
}

#[test]
fn planner_l1_cross_platform_engines_select_arm_repack() {
    let key = test_depot_key();
    let cases = [
        ("godot", "game.pck"),
        ("love2d", "balatro.love"),
        ("rpgmaker", "www/package.json"),
        ("renpy", "game/archive.rpa"),
    ];

    for (expected_engine, marker) in cases {
        let vdf = r#"
        "appinfo" {
            "common" { "name" "L1Game" }
            "depots" {
                "7001" {
                    "config" { "oslist" "windows" }
                    "manifests" { "public" { "gid" "1" "size" "1000" } }
                }
            }
        }"#;
        let win_manifest = DepotManifest {
            depot_id: 7001,
            manifest_id: 1,
            creation_time: 1,
            total_original_bytes: 1000,
            total_compressed_bytes: 500,
            files: vec![empty_file(marker, 1000)],
        };
        let mut keys = HashMap::new();
        keys.insert(7001, key);
        let mut manifests = HashMap::new();
        manifests.insert(7001, win_manifest);
        let backend = MockBackend {
            app_info: parse_pics_appinfo_vdf(7000, vdf),
            keys,
            manifests,
            servers: Vec::new(),
        };
        let cdn = MockCdn::new();
        let plan = shared_runtime()
            .unwrap()
            .block_on(plan_install(7000, &backend, &cdn, &AtomicBool::new(false)))
            .unwrap();
        assert_eq!(plan.tier, "L1");
        assert_eq!(plan.badge, "green_repack");
        assert_eq!(plan.execution_mode, ExecutionMode::ArmRepack);
        assert_eq!(plan.engine, expected_engine);
        assert!(!plan.requires_p12_resign);
        assert!(!plan.requires_jit);
    }
}

#[test]
fn planner_gamemaker_vm_vs_yyc_first_chunk_probe() {
    let key = test_depot_key();
    let vdf = r#"
    "appinfo" {
        "common" { "name" "GMGame" }
        "depots" {
            "7101" {
                "config" { "oslist" "windows" }
                "manifests" { "public" { "gid" "1" "size" "50000" } }
            }
        }
    }"#;

    // Case A: VM (FORM + GEN8 + CODE)
    let mut vm_bytes = Vec::new();
    vm_bytes.extend_from_slice(b"FORM\x00\x01\x00\x00GEN8\x10\x00\x00\x00CODE\x20\x00\x00\x00");
    let (enc_vm, c_vm) = encode_encrypted_vzip_chunk(&vm_bytes, &key, 7);

    let win_manifest = DepotManifest {
        depot_id: 7101,
        manifest_id: 1,
        creation_time: 1,
        total_original_bytes: 50_000,
        total_compressed_bytes: 25_000,
        files: vec![ManifestFile {
            filename: "data.win".to_string(),
            size: 50_000,
            flags: 0,
            is_directory: false,
            is_executable: false,
            is_symlink: false,
            linktarget: String::new(),
            chunks: vec![c_vm.clone()],
        }],
    };
    let mut keys = HashMap::new();
    keys.insert(7101, key);
    let mut manifests = HashMap::new();
    manifests.insert(7101, win_manifest.clone());
    let backend = MockBackend {
        app_info: parse_pics_appinfo_vdf(7100, vdf),
        keys: keys.clone(),
        manifests: manifests.clone(),
        servers: vec![CdnServer {
            host: "cdn.local".to_string(),
            https_supported: true,
            priority: 0,
        }],
    };
    let mut cdn = MockCdn::new();
    cdn.chunks.insert((7101, c_vm.sha_hex.clone()), enc_vm);

    let plan_vm = shared_runtime()
        .unwrap()
        .block_on(plan_install(7100, &backend, &cdn, &AtomicBool::new(false)))
        .unwrap();
    assert_eq!(plan_vm.tier, "L2");
    assert_eq!(plan_vm.engine, "gamemaker_vm");
    assert_eq!(plan_vm.execution_mode, ExecutionMode::ArmRepack);

    // Case B: YYC (FORM + GEN8 + YYC\0) -> Madeira L4 fallback
    let yyc_bytes = b"FORM\x00\x01\x00\x00GEN8\x10\x00\x00\x00YYC\0".to_vec();
    let (enc_yyc, c_yyc) = encode_encrypted_vzip_chunk(&yyc_bytes, &key, 8);
    let mut win_yyc = win_manifest;
    win_yyc.files[0].chunks = vec![c_yyc.clone()];
    let mut manifests_yyc = HashMap::new();
    manifests_yyc.insert(7101, win_yyc);
    let backend_yyc = MockBackend {
        app_info: parse_pics_appinfo_vdf(7100, vdf),
        keys,
        manifests: manifests_yyc,
        servers: vec![CdnServer {
            host: "cdn.local".to_string(),
            https_supported: true,
            priority: 0,
        }],
    };
    let mut cdn_yyc = MockCdn::new();
    cdn_yyc.chunks.insert((7101, c_yyc.sha_hex), enc_yyc);

    let plan_yyc = shared_runtime()
        .unwrap()
        .block_on(plan_install(
            7100,
            &backend_yyc,
            &cdn_yyc,
            &AtomicBool::new(false),
        ))
        .unwrap();
    assert_eq!(plan_yyc.tier, "L4");
    assert_eq!(plan_yyc.engine, "gamemaker_yyc");
    assert_eq!(plan_yyc.execution_mode, ExecutionMode::X86Madeira);
    assert!(plan_yyc.requires_jit);
}

#[test]
fn planner_pure_windows_pe_falls_back_to_l4_madeira() {
    let key = test_depot_key();
    let vdf = r#"
    "appinfo" {
        "common" { "name" "WinPEGame" }
        "depots" {
            "8001" {
                "config" { "oslist" "windows" "osarch" "64" }
                "manifests" { "public" { "gid" "1" "size" "15000000" } }
            }
        }
    }"#;
    let win_manifest = DepotManifest {
        depot_id: 8001,
        manifest_id: 1,
        creation_time: 1,
        total_original_bytes: 15_000_000,
        total_compressed_bytes: 7_000_000,
        files: vec![
            empty_file("Game.exe", 10_000_000),
            empty_file("steam_api64.dll", 5_000_000),
        ],
    };
    let mut keys = HashMap::new();
    keys.insert(8001, key);
    let mut manifests = HashMap::new();
    manifests.insert(8001, win_manifest);
    let backend = MockBackend {
        app_info: parse_pics_appinfo_vdf(8000, vdf),
        keys,
        manifests,
        servers: Vec::new(),
    };
    let plan = shared_runtime()
        .unwrap()
        .block_on(plan_install(
            8000,
            &backend,
            &MockCdn::new(),
            &AtomicBool::new(false),
        ))
        .unwrap();
    assert_eq!(plan.tier, "L4");
    assert_eq!(plan.badge, "red_madeira");
    assert_eq!(plan.execution_mode, ExecutionMode::X86Madeira);
    assert!(!plan.requires_p12_resign);
    assert!(plan.requires_jit);
}

#[test]
fn planner_selects_schinese_companion_depot_and_skips_english_and_french() {
    let key = test_depot_key();
    let vdf = r#"
    "appinfo" {
        "common" { "name" "Persona 5 Royal Mock" }
        "depots" {
            "1687951" {
                "config" { "oslist" "windows" "osarch" "64" }
                "manifests" { "public" { "gid" "11" "size" "40000000" } }
            }
            "1687952" {
                "config" { "language" "english" "oslist" "windows" }
                "manifests" { "public" { "gid" "12" "size" "700000" } }
            }
            "1687959" {
                "config" { "language" "schinese" "oslist" "windows" }
                "manifests" { "public" { "gid" "19" "size" "600000" } }
            }
            "1687953" {
                "config" { "language" "french" "oslist" "windows" }
                "manifests" { "public" { "gid" "13" "size" "650000" } }
            }
        }
    }"#;
    let mut keys = HashMap::new();
    let mut manifests = HashMap::new();
    for (did, mid, orig, comp, fname) in [
        (1687951u32, 11u64, 40_000_000u64, 20_000_000u64, "WinGame/P5R.exe"),
        (1687952u32, 12u64, 700_000u64, 500_000u64, "WinGame/CPK/EN.CPK"),
        (1687959u32, 19u64, 600_000u64, 450_000u64, "WinGame/CPK/SC.CPK"),
        (1687953u32, 13u64, 650_000u64, 480_000u64, "WinGame/CPK/FR.CPK"),
    ] {
        keys.insert(did, key);
        manifests.insert(
            did,
            DepotManifest {
                depot_id: did,
                manifest_id: mid,
                creation_time: 1,
                total_original_bytes: orig,
                total_compressed_bytes: comp,
                files: vec![empty_file(fname, orig)],
            },
        );
    }
    let backend = MockBackend {
        app_info: parse_pics_appinfo_vdf(1687950, vdf),
        keys,
        manifests,
        servers: Vec::new(),
    };
    let plan = shared_runtime()
        .unwrap()
        .block_on(plan_install(1687950, &backend, &MockCdn::new(), &AtomicBool::new(false)))
        .unwrap();
    assert_eq!(plan.selected_depot_id, Some(1687951));
    assert_eq!(plan.companion_depots.len(), 1);
    assert_eq!(plan.companion_depots[0].depot_id, 1687959);
    assert_eq!(plan.companion_depots[0].language.as_deref(), Some("schinese"));
    assert_eq!(plan.estimated_download_bytes, 20_450_000);
    assert_eq!(plan.estimated_disk_bytes, 40_600_000);
}

#[test]
fn planner_intel_only_mac_exclusive_selects_l3_jit() {
    let key = test_depot_key();
    let vdf = r#"
    "appinfo" {
        "common" { "name" "IntelOnlyMac" }
        "depots" {
            "8101" {
                "config" { "oslist" "macos" }
                "manifests" { "public" { "gid" "1" "size" "2000000" } }
            }
        }
    }"#;
    let x86_hdr = build_thin_macho_header(CPU_TYPE_X86_64);
    let (enc, c0) = encode_encrypted_vzip_chunk(&x86_hdr, &key, 9);
    let mac_manifest = DepotManifest {
        depot_id: 8101,
        manifest_id: 1,
        creation_time: 1,
        total_original_bytes: 2_000_000,
        total_compressed_bytes: 900_000,
        files: vec![ManifestFile {
            filename: "OldMac.app/Contents/MacOS/OldMac".to_string(),
            size: 2_000_000,
            flags: 0x100,
            is_directory: false,
            is_executable: true,
            is_symlink: false,
            linktarget: String::new(),
            chunks: vec![c0.clone()],
        }],
    };
    let mut keys = HashMap::new();
    keys.insert(8101, key);
    let mut manifests = HashMap::new();
    manifests.insert(8101, mac_manifest);
    let backend = MockBackend {
        app_info: parse_pics_appinfo_vdf(8100, vdf),
        keys,
        manifests,
        servers: vec![CdnServer {
            host: "cdn.local".to_string(),
            https_supported: true,
            priority: 0,
        }],
    };
    let mut cdn = MockCdn::new();
    cdn.chunks.insert((8101, c0.sha_hex), enc);

    let plan = shared_runtime()
        .unwrap()
        .block_on(plan_install(8100, &backend, &cdn, &AtomicBool::new(false)))
        .unwrap();
    assert_eq!(plan.tier, "L3");
    assert_eq!(plan.badge, "yellow_jit");
    assert!(plan.requires_p12_resign);
    assert!(plan.requires_jit);
    assert_eq!(plan.mac_arm64_verified, Some(false));
}

#[test]
fn planner_l5_anticheat_preblock_zero_chunk_fetches() {
    let key = test_depot_key();
    for marker in [
        "EasyAntiCheat/EasyAntiCheat_EOS.exe",
        "BattlEye/BEService_x64.exe",
        "Riot/vgk.sys",
    ] {
        let vdf = r#"
        "appinfo" {
            "common" { "name" "BlockedGame" }
            "depots" {
                "9001" {
                    "config" { "oslist" "windows" }
                    "manifests" { "public" { "gid" "1" "size" "5000000" } }
                }
            }
        }"#;
        let win_manifest = DepotManifest {
            depot_id: 9001,
            manifest_id: 1,
            creation_time: 1,
            total_original_bytes: 5_000_000,
            total_compressed_bytes: 2_500_000,
            files: vec![empty_file("Game.exe", 4_000_000), empty_file(marker, 500_000)],
        };
        let mut keys = HashMap::new();
        keys.insert(9001, key);
        let mut manifests = HashMap::new();
        manifests.insert(9001, win_manifest);
        let backend = MockBackend {
            app_info: parse_pics_appinfo_vdf(9000, vdf),
            keys,
            manifests,
            servers: Vec::new(),
        };
        let cdn = MockCdn::new();
        let plan = shared_runtime()
            .unwrap()
            .block_on(plan_install(9000, &backend, &cdn, &AtomicBool::new(false)))
            .unwrap();
        assert_eq!(plan.tier, "L5");
        assert_eq!(plan.badge, "gray_blocked");
        assert_eq!(plan.execution_mode, ExecutionMode::Blocked);
        assert!(plan.block_reason.is_some());
        assert_eq!(cdn.total_fetches.load(Ordering::SeqCst), 0);
    }
}

// ---------- 5. Auth & Secret Redaction Tests ----------

struct MockAuthTransport {
    handler: Box<dyn Fn(&str, &[u8]) -> Result<Vec<u8>, SteamError> + Send + Sync>,
}

impl AuthApiTransport for MockAuthTransport {
    fn call_service<'a>(
        &'a self,
        interface_method: &'a str,
        _use_post: bool,
        input_protobuf: &'a [u8],
    ) -> AuthBoxFuture<'a, Result<Vec<u8>, SteamError>> {
        Box::pin(async move { (self.handler)(interface_method, input_protobuf) })
    }
}

fn make_test_jwt(steam_id: u64, exp: u64) -> String {
    let hdr = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(br#"{"alg":"EdDSA"}"#);
    let pay = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(
        format!(r#"{{"sub":"{steam_id}","exp":{exp}}}"#).as_bytes(),
    );
    let sig = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(b"sig");
    format!("{hdr}.{pay}.{sig}")
}

#[test]
fn auth_qr_start_and_poll_transitions() {
    let poll_calls = Arc::new(AtomicUsize::new(0));
    let pc = poll_calls.clone();
    let jwt = make_test_jwt(76561198012345678, 4_102_444_800);

    let transport = MockAuthTransport {
        handler: Box::new(move |method, _body| match method {
            "IAuthenticationService/BeginAuthSessionViaQR/v1" => {
                Ok(BeginAuthViaQrResponse {
                    client_id: 987654,
                    challenge_url: "https://s.team/q/1/987654".to_string(),
                    request_id: b"req-qr-01".to_vec(),
                    interval: 3.0,
                    allowed_confirmations: vec![],
                }
                .encode())
            }
            "IAuthenticationService/PollAuthSessionStatus/v1" => {
                let n = pc.fetch_add(1, Ordering::SeqCst);
                if n == 0 {
                    Ok(PollAuthStatusResponse {
                        new_client_id: 0,
                        new_challenge_url: String::new(),
                        refresh_token: String::new(),
                        access_token: String::new(),
                        had_remote_interaction: false,
                        account_name: String::new(),
                        new_guard_data: String::new(),
                    }
                    .encode())
                } else if n == 1 {
                    Ok(PollAuthStatusResponse {
                        new_client_id: 987655,
                        new_challenge_url: "https://s.team/q/1/987655".to_string(),
                        refresh_token: String::new(),
                        access_token: String::new(),
                        had_remote_interaction: true,
                        account_name: String::new(),
                        new_guard_data: String::new(),
                    }
                    .encode())
                } else {
                    Ok(PollAuthStatusResponse {
                        new_client_id: 987655,
                        new_challenge_url: String::new(),
                        refresh_token: jwt.clone(),
                        access_token: "acc-token-qr-ok".to_string(),
                        had_remote_interaction: true,
                        account_name: "kurosaki_qr".to_string(),
                        new_guard_data: String::new(),
                    }
                    .encode())
                }
            }
            other => Err(SteamError::Protocol(format!("unexpected method {other}"))),
        }),
    };

    let rt = shared_runtime().unwrap();
    let ch = rt.block_on(start_qr_login(&transport)).unwrap();
    assert_eq!(ch.client_id, 987654);
    assert!(ch.challenge_url.starts_with("https://s.team/"));

    let p1 = rt
        .block_on(poll_qr_login(&transport, ch.client_id, &ch.request_id))
        .unwrap();
    assert_eq!(p1.status, "pending");
    assert!(!p1.had_remote_interaction);
    assert_eq!(p1.new_client_id, None);
    assert!(p1.session.is_none());

    let p_rot = rt
        .block_on(poll_qr_login(&transport, ch.client_id, &ch.request_id))
        .unwrap();
    assert_eq!(p_rot.status, "pending");
    assert!(p_rot.had_remote_interaction);
    assert_eq!(p_rot.new_client_id, Some(987655));
    assert_eq!(
        p_rot.new_challenge_url.as_deref(),
        Some("https://s.team/q/1/987655")
    );

    let p2 = rt
        .block_on(poll_qr_login(&transport, 987655, &ch.request_id))
        .unwrap();
    assert_eq!(p2.status, "authenticated");
    assert!(p2.had_remote_interaction);
    let sess = p2.session.unwrap();
    assert_eq!(sess.steam_id, 76561198012345678);
    assert_eq!(sess.account_name, "kurosaki_qr");
}

#[test]
fn auth_credentials_rsa_encrypt_and_steam_guard_two_step() {
    let mut rng = rand::rngs::OsRng;
    let priv_key = RsaPrivateKey::new(&mut rng, 1024).unwrap();
    let pub_key = priv_key.to_public_key();
    let mod_hex = hex::encode(pub_key.n().to_bytes_be());
    let exp_hex = hex::encode(pub_key.e().to_bytes_be());

    let code_submitted = Arc::new(AtomicBool::new(false));
    let cs = code_submitted.clone();
    let captured_pass = Arc::new(Mutex::new(String::new()));
    let cp = captured_pass.clone();
    let jwt = make_test_jwt(76561198099999999, 4_102_444_800);

    let transport = MockAuthTransport {
        handler: Box::new(move |method, body| match method {
            "IAuthenticationService/GetPasswordRSAPublicKey/v1" => Ok(PasswordRsaPublicKey {
                publickey_mod: mod_hex.clone(),
                publickey_exp: exp_hex.clone(),
                timestamp: 12345678,
            }
            .encode()),
            "IAuthenticationService/BeginAuthSessionViaCredentials/v1" => {
                let mut r = ProtoReader::new(body);
                let mut enc_b64 = String::new();
                while let Some((num, val)) = r.next_field()? {
                    if num == 3 {
                        enc_b64 = val.as_str().unwrap_or_default();
                    }
                }
                let enc_bytes = base64::engine::general_purpose::STANDARD
                    .decode(enc_b64)
                    .unwrap();
                let dec = priv_key.decrypt(Pkcs1v15Encrypt, &enc_bytes).unwrap();
                *cp.lock().unwrap() = String::from_utf8(dec).unwrap();

                Ok(BeginAuthViaCredentialsResponse {
                    client_id: 5555,
                    request_id: b"cred-req-5555".to_vec(),
                    interval: 5.0,
                    allowed_confirmations: vec![AllowedConfirmation {
                        confirmation_type: 3,
                        associated_message: String::new(),
                    }],
                    steamid: 76561198099999999,
                }
                .encode())
            }
            "IAuthenticationService/UpdateAuthSessionWithSteamGuardCode/v1" => {
                cs.store(true, Ordering::SeqCst);
                Ok(Vec::new())
            }
            "IAuthenticationService/PollAuthSessionStatus/v1" => {
                if cs.load(Ordering::SeqCst) {
                    Ok(PollAuthStatusResponse {
                        new_client_id: 5555,
                        new_challenge_url: String::new(),
                        refresh_token: jwt.clone(),
                        access_token: "acc-totp-ok".to_string(),
                        had_remote_interaction: true,
                        account_name: "alice".to_string(),
                        new_guard_data: String::new(),
                    }
                    .encode())
                } else {
                    Ok(PollAuthStatusResponse::default().encode())
                }
            }
            other => Err(SteamError::Protocol(format!("unexpected method {other}"))),
        }),
    };

    let rt = shared_runtime().unwrap();
    let step1 = rt
        .block_on(login_with_credentials(
            &transport,
            &CredentialsLoginRequest {
                account_name: "alice".to_string(),
                password: "SuperSecretPassword!".to_string(),
                ..Default::default()
            },
        ))
        .unwrap();

    assert_eq!(step1.status, "guard_required");
    assert_eq!(step1.guard_type.as_deref(), Some("totp"));
    assert_eq!(*captured_pass.lock().unwrap(), "SuperSecretPassword!");

    let step2 = rt
        .block_on(login_with_credentials(
            &transport,
            &CredentialsLoginRequest {
                account_name: "alice".to_string(),
                password: String::new(),
                guard_code: Some("X9K2M".to_string()),
                guard_type: Some("totp".to_string()),
                client_id: step1.client_id,
                request_id: step1.request_id,
                steam_id: step1.steam_id,
                guard_data: None,
            },
        ))
        .unwrap();

    assert_eq!(step2.status, "authenticated");
    assert_eq!(step2.session.unwrap().steam_id, 76561198099999999);
}

#[test]
fn auth_restore_session_from_jwt_refresh_token_and_expired_rejected() {
    let valid_jwt = make_test_jwt(76561198011112222, 4_102_444_800);
    let expired_jwt = make_test_jwt(76561198011112222, 1_500_000_000);

    let transport = MockAuthTransport {
        handler: Box::new(|method, _body| {
            assert_eq!(method, "IAuthenticationService/GenerateAccessTokenForApp/v1");
            let mut w = machbox_core::steam::proto::ProtoWriter::new();
            w.write_string(1, "minted-access-token");
            Ok(w.into_bytes())
        }),
    };

    let rt = shared_runtime().unwrap();
    let sess = rt
        .block_on(restore_session_from_refresh_token(
            &transport,
            &valid_jwt,
            Some("bob"),
        ))
        .unwrap();
    assert_eq!(sess.steam_id, 76561198011112222);
    assert_eq!(sess.access_token, "minted-access-token");
    assert_eq!(sess.account_name, "bob");

    let exp_err = rt
        .block_on(restore_session_from_refresh_token(&transport, &expired_jwt, None))
        .unwrap_err();
    assert!(matches!(exp_err, SteamError::AuthRequired(_)));
}

#[test]
fn auth_secret_redaction_never_leaks_credentials_in_debug() {
    let sess = SteamSession {
        steam_id: 76561198000000001,
        account_name: "public_user".to_string(),
        refresh_token: "TOP_SECRET_REFRESH_TOKEN_ABC".to_string(),
        access_token: "TOP_SECRET_ACCESS_TOKEN_XYZ".to_string(),
        client_id: 1,
    };
    let req = CredentialsLoginRequest {
        account_name: "public_user".to_string(),
        password: "TOP_SECRET_PASSWORD_999".to_string(),
        guard_code: Some("12345".to_string()),
        ..Default::default()
    };

    let s_dbg = format!("{sess:?}");
    let r_dbg = format!("{req:?}");
    assert!(!s_dbg.contains("TOP_SECRET_REFRESH_TOKEN_ABC"));
    assert!(!s_dbg.contains("TOP_SECRET_ACCESS_TOKEN_XYZ"));
    assert!(s_dbg.contains("[REDACTED]"));
    assert!(!r_dbg.contains("TOP_SECRET_PASSWORD_999"));
    assert!(!r_dbg.contains("12345"));
    assert!(r_dbg.contains("[REDACTED]"));
}

// ---------- 6. FFI & Concurrency Boundary Tests ----------

#[test]
fn ffi_steam_null_ptrs_and_invalid_json_safe() {
    unsafe {
        let p1 = machbox_steam_qr_poll_json(0, std::ptr::null());
        let s1 = CStr::from_ptr(p1).to_str().unwrap().to_string();
        machbox_free_string(p1);
        assert!(s1.contains("\"ok\":false"));

        let p2 = machbox_steam_login_credentials_json(std::ptr::null());
        let s2 = CStr::from_ptr(p2).to_str().unwrap().to_string();
        machbox_free_string(p2);
        assert!(s2.contains("\"ok\":false"));

        let bad_json = CString::new("{not valid json").unwrap();
        let p3 = machbox_steam_plan_install_json(100, bad_json.as_ptr());
        let s3 = CStr::from_ptr(p3).to_str().unwrap().to_string();
        machbox_free_string(p3);
        assert!(s3.contains("\"ok\":false"));

        let p4 = machbox_steam_restore_session_json(std::ptr::null());
        let s4 = CStr::from_ptr(p4).to_str().unwrap().to_string();
        machbox_free_string(p4);
        assert!(s4.contains("\"ok\":false"));

        let mut err_ptr: *mut std::os::raw::c_char = std::ptr::null_mut();
        let mut out_ptr: *mut std::os::raw::c_char = std::ptr::null_mut();
        let rc = machbox_steam_download_depot_json(
            900,
            std::ptr::null(),
            None,
            std::ptr::null_mut(),
            &mut out_ptr,
            &mut err_ptr,
        );
        assert_eq!(rc, MACHBOX_ERR_NULL_PTR);
        assert!(out_ptr.is_null());
        assert!(!err_ptr.is_null());
        machbox_free_string(err_ptr);
    }
}

#[test]
fn ffi_steam_cancel_task_active_and_unknown_threadsafe() {
    let (id, flag) = register_task(0);
    assert!(!flag.load(Ordering::SeqCst));

    let handle = std::thread::spawn(move || unsafe { machbox_steam_cancel_task(id) });
    assert_eq!(handle.join().unwrap(), MACHBOX_OK);
    assert!(flag.load(Ordering::SeqCst));

    let unknown_rc = unsafe { machbox_steam_cancel_task(999_999_888_777) };
    assert_eq!(unknown_rc, MACHBOX_ERR_OPERATION_FAILED);
}

#[test]
fn shared_runtime_concurrent_access_and_task_guard_cleanup() {
    let rt1 = shared_runtime().unwrap() as *const tokio::runtime::Runtime as usize;
    let rt2 = shared_runtime().unwrap() as *const tokio::runtime::Runtime as usize;
    assert_eq!(rt1, rt2);

    let tid;
    {
        let guard = TaskRegistrationGuard::new(0);
        tid = guard.task_id();
        assert_eq!(unsafe { machbox_steam_cancel_task(tid) }, MACHBOX_OK);
    }
    assert_eq!(
        unsafe { machbox_steam_cancel_task(tid) },
        MACHBOX_ERR_OPERATION_FAILED
    );
}

#[test]
fn pics_product_info_protobuf_fields_match_valve_schema() {
    let req_bytes = encode_pics_product_info_req(1091500, Some(424242));
    let mut r = ProtoReader::new(&req_bytes);
    let mut app_entry: Option<&[u8]> = None;
    let mut has_single_response = false;
    let mut has_legacy_field4 = false;
    while let Some((num, val)) = r.next_field().unwrap() {
        match num {
            2 => app_entry = val.as_bytes(),
            4 => has_legacy_field4 = true,
            7 => has_single_response = val.as_u64() == Some(1),
            _ => {}
        }
    }
    assert!(has_single_response, "CMsgClientPICSProductInfoRequest single_response must be field 7");
    assert!(!has_legacy_field4, "field 4 is num_prev_failed, not single_response");

    let mut ar = ProtoReader::new(app_entry.expect("missing AppInfo field 2"));
    let mut got_appid = None;
    let mut got_tok = None;
    let mut has_only_public_obsolete = false;
    while let Some((num, val)) = ar.next_field().unwrap() {
        match num {
            1 => got_appid = val.as_u32(),
            2 => got_tok = val.as_u64(),
            3 => has_only_public_obsolete = true,
            _ => {}
        }
    }
    assert_eq!(got_appid, Some(1091500));
    assert_eq!(got_tok, Some(424242));
    assert!(!has_only_public_obsolete, "AppInfo.only_public_obsolete (field 3) must not be set");

    // Encode realistic CMsgClientPICSProductInfoResponse with buffer=field 5 (NUL-terminated VDF) and only_public=field 6 (bool varint).
    let mut app_resp = ProtoWriter::new();
    app_resp.write_uint32(1, 1091500);
    app_resp.write_uint32(2, 999);
    app_resp.write_bytes(5, b"\"appinfo\"\n{\n\t\"common\"\n\t{\n\t\t\"name\" \"Cyberpunk 2077\"\n\t}\n}\0");
    app_resp.write_bool(6, true);
    let mut resp = ProtoWriter::new();
    resp.write_message(1, &app_resp.into_bytes());

    let decoded = decode_pics_product_info_vdf(&resp.into_bytes())
        .unwrap()
        .expect("should read buffer from AppInfo field 5");
    assert!(decoded.contains("Cyberpunk 2077"));
    assert!(!decoded.ends_with('\0'), "trailing NUL should be stripped");
}

#[test]
fn manifest_request_code_protobuf_round_trip() {
    let req = encode_get_manifest_request_code_req(1091500, 1091501, 888877776666, "public");
    let mut r = ProtoReader::new(&req);
    let mut fields = Vec::new();
    while let Some((num, val)) = r.next_field().unwrap() {
        match num {
            1 => fields.push((1, val.as_u64().unwrap())),
            2 => fields.push((2, val.as_u64().unwrap())),
            3 => fields.push((3, val.as_u64().unwrap())),
            4 => assert_eq!(val.as_str().as_deref(), Some("public")),
            _ => {}
        }
    }
    assert_eq!(fields, vec![(1, 1091500), (2, 1091501), (3, 888877776666)]);

    let mut resp_w = ProtoWriter::new();
    resp_w.write_uint64(1, 123456789012345);
    assert_eq!(
        decode_get_manifest_request_code_resp(&resp_w.into_bytes()).unwrap(),
        Some(123456789012345)
    );

    let zero_w = ProtoWriter::new();
    assert_eq!(
        decode_get_manifest_request_code_resp(&zero_w.into_bytes()).unwrap(),
        None
    );
}

#[test]
fn decrypt_manifest_filename_handles_mime_wrapped_base64() {
    use machbox_core::steam::crypto::{decrypt_manifest_filename, encrypt_manifest_filename};
    let key = test_depot_key();
    let iv = [0x3Au8; 16];
    let long_name = "Balatro.app/Contents/Frameworks/SomeVeryLongNestedFramework.framework/Versions/A/Resources/English.lproj/Main.nib";
    let b64 = encrypt_manifest_filename(long_name, &key, &iv).unwrap();
    assert!(b64.len() > 72);
    let wrapped = format!("{}\r\n{}\n", &b64[..72], &b64[72..]);
    let decoded = decrypt_manifest_filename(&wrapped, &key).unwrap();
    assert_eq!(decoded, long_name);
}

#[test]
fn cmsg_multi_gzip_and_zip_unpack_with_sanitized_logon_and_qr_packets() {
    use flate2::write::GzEncoder;
    use flate2::Compression;
    use machbox_core::steam::proto::{
        decode_client_logon_resp, unpack_cmsg_multi, BeginAuthViaQrResponse, CMsgProtoBufHeader,
        ProtoPacket, ProtoWriter, EMSG_CLIENT_LOGON_RESPONSE, EMSG_MULTI,
        EMSG_SERVICE_METHOD_RESPONSE_NON_AUTHED,
    };
    use std::io::Write;

    let mut logon_body = ProtoWriter::new();
    logon_body.write_int32(1, 1); // EResult::OK
    logon_body.write_int32(2, 30); // heartbeat
    logon_body.write_uint64(20, 76561197960265728);
    let logon_pkt = ProtoPacket {
        emsg: EMSG_CLIENT_LOGON_RESPONSE,
        header: CMsgProtoBufHeader {
            steamid: 76561197960265728,
            client_sessionid: 123456,
            ..Default::default()
        },
        body: logon_body.into_bytes(),
    }
    .encode();

    let qr_pkt = ProtoPacket {
        emsg: EMSG_SERVICE_METHOD_RESPONSE_NON_AUTHED,
        header: CMsgProtoBufHeader {
            jobid_target: 3,
            eresult: 1,
            ..Default::default()
        },
        body: BeginAuthViaQrResponse {
            client_id: 99887766,
            challenge_url: "https://s.team/q/1/99887766".to_string(),
            request_id: vec![1, 2, 3, 4],
            interval: 5.0,
            allowed_confirmations: vec![],
        }
        .encode(),
    }
    .encode();

    let mut stream = Vec::new();
    stream.extend_from_slice(&(logon_pkt.len() as u32).to_le_bytes());
    stream.extend_from_slice(&logon_pkt);
    stream.extend_from_slice(&(qr_pkt.len() as u32).to_le_bytes());
    stream.extend_from_slice(&qr_pkt);

    // 1. Gzip CMsgMulti
    let mut gz = GzEncoder::new(Vec::new(), Compression::default());
    gz.write_all(&stream).unwrap();
    let gz_bytes = gz.finish().unwrap();

    let mut multi_w = ProtoWriter::new();
    multi_w.write_uint32(1, stream.len() as u32);
    multi_w.write_bytes(2, &gz_bytes);
    let multi_pkt = ProtoPacket {
        emsg: EMSG_MULTI,
        header: CMsgProtoBufHeader::default(),
        body: multi_w.into_bytes(),
    };
    let decoded_multi = ProtoPacket::decode(&multi_pkt.encode()).unwrap();
    assert_eq!(decoded_multi.emsg, EMSG_MULTI);
    let subs = unpack_cmsg_multi(&decoded_multi.body).unwrap();
    assert_eq!(subs.len(), 2);

    let sub0 = ProtoPacket::decode(&subs[0]).unwrap();
    assert_eq!(sub0.emsg, EMSG_CLIENT_LOGON_RESPONSE);
    assert_eq!(sub0.header.client_sessionid, 123456);
    assert_eq!(
        decode_client_logon_resp(&sub0.body).unwrap(),
        (1, 30, 76561197960265728)
    );

    let sub1 = ProtoPacket::decode(&subs[1]).unwrap();
    assert_eq!(sub1.emsg, EMSG_SERVICE_METHOD_RESPONSE_NON_AUTHED);
    let qr = BeginAuthViaQrResponse::decode(&sub1.body).unwrap();
    assert_eq!(qr.client_id, 99887766);
    assert_eq!(qr.challenge_url, "https://s.team/q/1/99887766");

    // 2. Zip CMsgMulti fallback
    let mut zip_buf = std::io::Cursor::new(Vec::new());
    {
        let mut zw = zip::ZipWriter::new(&mut zip_buf);
        zw.start_file("multi.bin", zip::write::SimpleFileOptions::default())
            .unwrap();
        zw.write_all(&stream).unwrap();
        zw.finish().unwrap();
    }
    let mut zip_multi = ProtoWriter::new();
    zip_multi.write_uint32(1, stream.len() as u32);
    zip_multi.write_bytes(2, &zip_buf.into_inner());
    let zip_subs = unpack_cmsg_multi(&zip_multi.into_bytes()).unwrap();
    assert_eq!(zip_subs.len(), 2);
}

#[test]
#[ignore]
fn live_valve_cm_directory_websocket_and_qr_probe() {
    use machbox_core::steam::auth::start_qr_login;
    use machbox_core::steam::cm::{CmAuthTransport, LiveSteamCmBackend};

    let rt = shared_runtime().unwrap();
    let backend = LiveSteamCmBackend::new(SteamSession::default()).unwrap();
    let report = rt.block_on(backend.probe_live_cm_anonymous()).unwrap();

    println!(
        "[LIVE_CM_PROBE] hosts={} connected={} eresult={} hb={}s session_id={} steam_id={} multi_env={} multi_sub={} pics_440={:?} cm_qr={:?}",
        report.directory_hosts.len(),
        report.connected_endpoint,
        report.logon_eresult,
        report.heartbeat_secs,
        report.client_session_id,
        report.assigned_steam_id,
        report.multi_envelopes_seen,
        report.multi_subpackets_seen,
        report.pics_app_name,
        report.qr_challenge_url,
    );
    assert!(!report.directory_hosts.is_empty());
    assert!(
        report
            .directory_hosts
            .iter()
            .all(|h| !h.to_ascii_lowercase().contains("steamchina")),
        "directory_hosts leaked steamchina: {:?}",
        report.directory_hosts
    );
    assert_eq!(report.logon_eresult, 1);
    assert_ne!(report.client_session_id, 0);
    assert_ne!(report.assigned_steam_id, 0);
    assert!(report.multi_envelopes_seen >= 1);
    assert_eq!(report.pics_app_name.as_deref(), Some("Team Fortress 2"));
    assert!(report
        .qr_challenge_url
        .as_deref()
        .unwrap_or("")
        .starts_with("https://s.team/"));

    let cm_auth = CmAuthTransport::new().unwrap();
    let qr = rt.block_on(start_qr_login(&cm_auth)).unwrap();
    println!(
        "[LIVE_AUTH_QR] client_id={} url_prefix={} interval={}s",
        qr.client_id,
        &qr.challenge_url[..qr.challenge_url.len().min(22)],
        qr.interval_secs
    );
    assert!(qr.client_id != 0);
    assert!(qr.challenge_url.starts_with("https://s.team/"));
    assert!(!qr.challenge_url.contains("steamchina.com"));
}

fn make_test_jwt_with_aud(sub: &str, aud_json: &str, exp: u64) -> String {
    let header = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(br#"{"alg":"EdDSA","typ":"JWT"}"#);
    let payload_str = format!(r#"{{"sub":"{sub}","aud":{aud_json},"exp":{exp}}}"#);
    let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(payload_str.as_bytes());
    format!("{header}.{payload}.sig")
}

#[test]
fn jwt_claims_aud_exp_sub_and_session_steam_id_resolution() {
    use machbox_core::steam::auth::{parse_jwt_claims, resolve_session_steam_id};

    let jwt_arr = make_test_jwt_with_aud("76561198012345678", r#"["client","web"]"#, 2_000_000_000);
    let claims = parse_jwt_claims(&jwt_arr).unwrap();
    assert_eq!(claims.steam_id, 76561198012345678);
    assert_eq!(claims.exp, 2_000_000_000);
    assert!(claims.has_audience("client"));
    assert!(claims.has_audience("WEB"));
    assert!(claims.is_cm_compatible());
    assert!(!claims.is_expired(1_900_000_000, 60));
    assert!(claims.is_expired(1_999_999_950, 60));

    let jwt_str = make_test_jwt_with_aud("76561198099999999", r#""web""#, 2_000_000_000);
    let claims_str = parse_jwt_claims(&jwt_str).unwrap();
    assert_eq!(claims_str.aud, vec!["web"]);
    assert!(!claims_str.is_cm_compatible());

    let session = SteamSession {
        steam_id: 0,
        account_name: "player1".to_string(),
        access_token: String::new(),
        refresh_token: jwt_str,
        ..Default::default()
    };
    assert_eq!(resolve_session_steam_id(&session), 76561198099999999);
}

#[test]
fn client_hello_logon_wire_fields_and_heartbeat_resp() {
    use machbox_core::steam::proto::{
        decode_client_logon_resp, encode_client_hello, encode_client_logon_with_options,
        ClientLogonOptions, WireField,
    };

    let hello = encode_client_hello(65580);
    let mut pr_h = ProtoReader::new(&hello);
    let mut seen_proto = 0u32;
    while let Some((f, v)) = pr_h.next_field().unwrap() {
        if f == 1 {
            seen_proto = v.as_u32().unwrap();
        }
    }
    assert_eq!(seen_proto, 65580);

    let payload = encode_client_logon_with_options(&ClientLogonOptions {
        account_name: "kurosaki",
        access_token: "hdr.pl.sig",
        machine_name: "MachBox-Test",
        machine_id: b"machbox-mid-01",
        obfuscated_private_ip_v4: 0x12345678,
        client_os_type: 16,
    });

    let mut pr = ProtoReader::new(&payload);
    let mut proto_ver = 0u32;
    let mut pkg_ver = 0u32;
    let mut lang = String::new();
    let mut os_type = 0u32;
    let mut has_remember = false;
    let mut ip_v4 = None;
    let mut has_mid = false;
    let mut acct = String::new();
    let mut mname = String::new();
    let mut has_rate_limit = false;
    let mut token = String::new();
    while let Some((f, v)) = pr.next_field().unwrap() {
        match f {
            1 => proto_ver = v.as_u32().unwrap_or(0),
            5 => pkg_ver = v.as_u32().unwrap_or(0),
            6 => lang = v.as_str().unwrap_or_default(),
            7 => os_type = v.as_u32().unwrap_or(0),
            8 => has_remember = v.as_u64() == Some(1),
            11 => {
                // Must be length-delimited CMsgIPAddress submessage with field 1 = fixed32 v4
                if let WireField::Bytes(sub) = v {
                    let mut sr = ProtoReader::new(sub);
                    while let Some((sf, sv)) = sr.next_field().unwrap() {
                        if sf == 1 {
                            if let WireField::Fixed32(ip) = sv {
                                ip_v4 = Some(ip);
                            }
                        }
                    }
                } else {
                    panic!("field 11 obfuscated_private_ip must be CMsgIPAddress submessage, not varint");
                }
            }
            30 => {
                if let WireField::Bytes(b) = v {
                    has_mid = b == b"machbox-mid-01";
                }
            }
            50 => acct = v.as_str().unwrap_or_default(),
            96 => mname = v.as_str().unwrap_or_default(),
            102 => has_rate_limit = v.as_u64() == Some(1),
            108 => token = v.as_str().unwrap_or_default(),
            other => panic!("unexpected CMsgClientLogon field tag {other}"),
        }
    }
    assert_eq!(proto_ver, 65580);
    assert_eq!(pkg_ver, 1771);
    assert_eq!(lang, "english");
    assert_eq!(os_type, 16);
    assert!(has_remember);
    assert_eq!(ip_v4, Some(0x12345678));
    assert!(has_mid);
    assert_eq!(acct, "kurosaki");
    assert_eq!(mname, "MachBox-Test");
    assert!(has_rate_limit);
    assert_eq!(token, "hdr.pl.sig");

    // Verify CMsgProtoBufHeader unconditionally encodes fixed64 steamid=1 and int32 client_sessionid=2 even at 0
    let hdr_bytes = machbox_core::steam::proto::CMsgProtoBufHeader::default().encode();
    let mut hr = ProtoReader::new(&hdr_bytes);
    let mut seen_hdr_steamid = false;
    let mut seen_hdr_sess = false;
    while let Some((f, v)) = hr.next_field().unwrap() {
        match f {
            1 => {
                assert!(matches!(v, WireField::Fixed64(0)));
                seen_hdr_steamid = true;
            }
            2 => {
                assert_eq!(v.as_i32(), Some(0));
                seen_hdr_sess = true;
            }
            _ => {}
        }
    }
    assert!(seen_hdr_steamid && seen_hdr_sess);

    let mut resp = ProtoWriter::new();
    resp.write_int32(1, 1);
    resp.write_int32(3, 9);
    resp.write_uint64(20, 76561198012345678);
    assert_eq!(
        decode_client_logon_resp(&resp.into_bytes()).unwrap(),
        (1, 9, 76561198012345678)
    );
}

#[test]
fn select_cm_logon_token_prefers_client_refresh_over_web_access_and_never_triggers_logoff() {
    use machbox_core::steam::cm::select_cm_logon_token;

    let now = 1_900_000_000u64;
    let client_refresh = make_test_jwt_with_aud(
        "76561198000000001",
        r#"["client","web","renew","derive"]"#,
        now + 86400 * 30,
    );
    let web_only_access = make_test_jwt_with_aud("76561198000000001", r#"["web"]"#, now + 3600);
    let valid_client_access = make_test_jwt_with_aud("76561198000000001", r#"["client"]"#, now + 3600);

    // 1) Even when access_token has "web" audience from GenerateAccessTokenForApp,
    // CM logon selects the "client"-audience refresh_token directly with no proactive refresh.
    let s1 = SteamSession {
        steam_id: 76561198000000001,
        account_name: "u1".to_string(),
        access_token: web_only_access.clone(),
        refresh_token: client_refresh.clone(),
        ..Default::default()
    };
    let plan1 = select_cm_logon_token(&s1, now).unwrap();
    assert_eq!(plan1.primary_token, client_refresh);
    assert_eq!(plan1.fallback_token, None);
    assert!(!plan1.needs_proactive_refresh);

    // 2) If refresh_token already has valid client token AND access_token also has client audience,
    // still prefer refresh_token first and never overwrite it.
    let s2 = SteamSession {
        steam_id: 76561198000000001,
        account_name: "u1".to_string(),
        access_token: valid_client_access,
        refresh_token: client_refresh.clone(),
        ..Default::default()
    };
    let plan2 = select_cm_logon_token(&s2, now).unwrap();
    assert_eq!(plan2.primary_token, client_refresh);
    assert!(!plan2.needs_proactive_refresh);

    // 3) Both expired -> AuthRequired
    let expired_client = make_test_jwt_with_aud("76561198000000001", r#"["client"]"#, now - 10);
    let expired_refresh = make_test_jwt_with_aud("76561198000000001", r#"["client","renew"]"#, now - 5);
    let s3 = SteamSession {
        steam_id: 76561198000000001,
        account_name: "u1".to_string(),
        access_token: expired_client,
        refresh_token: expired_refresh,
        ..Default::default()
    };
    assert!(matches!(
        select_cm_logon_token(&s3, now),
        Err(SteamError::AuthRequired(_))
    ));

    // 4) Web-only refresh token must be rejected by select_cm_logon_token (never leak web aud to CM)
    let web_only_refresh = make_test_jwt_with_aud("76561198000000001", r#"["web"]"#, now + 3600);
    let s4 = SteamSession {
        steam_id: 76561198000000001,
        account_name: "u1".to_string(),
        access_token: web_only_access,
        refresh_token: web_only_refresh,
        ..Default::default()
    };
    assert!(matches!(
        select_cm_logon_token(&s4, now),
        Err(SteamError::AuthRequired(_))
    ));

    // 5) Non-logout paths in cm.rs must NEVER send EMSG_CLIENT_LOGOFF (706) or EMSG_CLIENT_HELLO (9805)
    let cm_src = fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/src/steam/cm.rs")).unwrap();
    assert!(!cm_src.contains("EMSG_CLIENT_LOGOFF"), "cm.rs must never send ClientLogOff(706)");
    assert!(!cm_src.contains("EMSG_CLIENT_HELLO"), "cm.rs must send ClientLogon(5514) directly");
}

#[test]
fn download_650_scattered_files_zero_emfile_and_exact_bytes() {
    let td = TempDir::new("stress_650_files");
    let key = test_depot_key();
    let file_count = 650usize;
    let mut files = Vec::with_capacity(file_count);
    let mut cdn_map = HashMap::new();
    let mut expected: Vec<(String, Vec<u8>)> = Vec::with_capacity(file_count);
    let mut total_bytes = 0u64;

    for i in 0..file_count {
        let rel = format!("assets/grp_{:02}/file_{:04}.bin", i % 13, i);
        let payload: Vec<u8> = (0..128)
            .map(|b| ((i * 31 + b * 17) & 0xFF) as u8)
            .collect();
        let (enc, mut chunk) = encode_encrypted_vzip_chunk(&payload, &key, ((i % 250) + 1) as u8);
        chunk.offset = 0;
        cdn_map.insert((6501, chunk.sha_hex.clone()), enc);
        total_bytes += payload.len() as u64;
        files.push(ManifestFile {
            filename: rel.clone(),
            size: payload.len() as u64,
            flags: 0,
            is_directory: false,
            is_executable: false,
            is_symlink: false,
            linktarget: String::new(),
            chunks: vec![chunk],
        });
        expected.push((rel, payload));
    }

    let manifest = DepotManifest {
        depot_id: 6501,
        manifest_id: 99650,
        creation_time: 1_700_000_000,
        total_original_bytes: total_bytes,
        total_compressed_bytes: 0,
        files,
    };

    let mut mock_cdn = MockCdn::new();
    mock_cdn.chunks = cdn_map;
    let cdn = Arc::new(mock_cdn);
    let servers = vec![CdnServer {
        host: "mock650.cdn.local".to_string(),
        https_supported: true,
        priority: 0,
    }];
    let rt = shared_runtime().unwrap();
    let guard = TaskRegistrationGuard::new(0);

    let receipt = rt
        .block_on(download_depot_manifest(
            65000,
            &manifest,
            &key,
            &servers,
            cdn,
            &td.path,
            guard.cancel_flag().clone(),
            DownloadConfig {
                max_concurrency: 8,
                base_backoff_ms: 1,
                ..Default::default()
            },
            |_done, _tot| {},
        ))
        .unwrap();

    assert_eq!(receipt.files_written, file_count);
    assert_eq!(receipt.chunks_downloaded, file_count);
    assert_eq!(receipt.bytes_written, total_bytes);
    for (rel, payload) in &expected {
        let got = fs::read(td.path.join(rel)).unwrap();
        assert_eq!(&got, payload, "mismatch on {rel}");
    }
}

#[test]
fn download_rejects_symlink_traversal_resumes_readonly_and_drains_rapid_cancel_restart() {
    let td = TempDir::new("chaos_symlink_readonly_cancel");
    let key = test_depot_key();

    // 1) Symlink traversal outside output_dir must be rejected before creating anything dangerous
    let bad_manifest = DepotManifest {
        depot_id: 7101,
        manifest_id: 1,
        creation_time: 1_700_000_000,
        total_original_bytes: 0,
        total_compressed_bytes: 0,
        files: vec![ManifestFile {
            filename: "sub/evil_link".to_string(),
            size: 0,
            flags: 0,
            is_directory: false,
            is_executable: false,
            is_symlink: true,
            linktarget: "../../etc/passwd".to_string(),
            chunks: vec![],
        }],
    };
    let cdn_empty: Arc<dyn CdnTransport> = Arc::new(MockCdn::new());
    let servers = vec![CdnServer {
        host: "mock.cdn.local".to_string(),
        https_supported: true,
        priority: 0,
    }];
    let rt = shared_runtime().unwrap();
    let res_sym = rt.block_on(download_depot_manifest(
        71001,
        &bad_manifest,
        &key,
        &servers,
        cdn_empty,
        &td.path,
        Arc::new(AtomicBool::new(false)),
        DownloadConfig::default(),
        |_, _| {},
    ));
    assert!(matches!(res_sym, Err(SteamError::ZipSlip(_))), "got {res_sym:?}");

    // 2) Pre-existing read-only target file + 3x rapid cancel then clean completion
    let ro_path = td.path.join("ro_dir/target.bin");
    fs::create_dir_all(ro_path.parent().unwrap()).unwrap();
    fs::write(&ro_path, b"LOCKED").unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mut p = fs::metadata(&ro_path).unwrap().permissions();
        p.set_mode(0o444);
        fs::set_permissions(&ro_path, p).unwrap();
    }

    let mut files = Vec::new();
    let mut cdn_map = HashMap::new();
    let mut expected = Vec::new();
    let mut total = 0u64;
    for i in 0..48usize {
        let rel = if i == 0 {
            "ro_dir/target.bin".to_string()
        } else {
            format!("ro_dir/part_{i:02}.bin")
        };
        let payload: Vec<u8> = (0..512).map(|b| ((i * 37 + b * 11) & 0xFF) as u8).collect();
        let (enc, mut chunk) = encode_encrypted_vzip_chunk(&payload, &key, ((i % 250) + 1) as u8);
        chunk.offset = 0;
        cdn_map.insert((7102, chunk.sha_hex.clone()), enc);
        total += payload.len() as u64;
        files.push(ManifestFile {
            filename: rel.clone(),
            size: payload.len() as u64,
            flags: 0,
            is_directory: false,
            is_executable: false,
            is_symlink: false,
            linktarget: String::new(),
            chunks: vec![chunk],
        });
        expected.push((rel, payload));
    }
    let manifest = DepotManifest {
        depot_id: 7102,
        manifest_id: 71022,
        creation_time: 1_700_000_000,
        total_original_bytes: total,
        total_compressed_bytes: 0,
        files,
    };
    let mut mock_cdn = MockCdn::new();
    mock_cdn.chunks = cdn_map;
    let cdn: Arc<dyn CdnTransport> = Arc::new(mock_cdn);

    for cancel_frac in [4usize, 2usize] {
        let cancel = Arc::new(AtomicBool::new(false));
        let cancel_cb = cancel.clone();
        let threshold = total / cancel_frac as u64;
        let _ = rt.block_on(download_depot_manifest(
            71002,
            &manifest,
            &key,
            &servers,
            cdn.clone(),
            &td.path,
            cancel,
            DownloadConfig {
                max_concurrency: 6,
                base_backoff_ms: 1,
                ..Default::default()
            },
            move |done, _| {
                if done >= threshold {
                    cancel_cb.store(true, std::sync::atomic::Ordering::SeqCst);
                }
            },
        ));
    }

    let receipt = rt
        .block_on(download_depot_manifest(
            71002,
            &manifest,
            &key,
            &servers,
            cdn,
            &td.path,
            Arc::new(AtomicBool::new(false)),
            DownloadConfig {
                max_concurrency: 6,
                base_backoff_ms: 1,
                ..Default::default()
            },
            |_, _| {},
        ))
        .unwrap();
    assert_eq!(receipt.files_written, 48);
    assert_eq!(receipt.bytes_written, total);
    for (rel, payload) in &expected {
        assert_eq!(&fs::read(td.path.join(rel)).unwrap(), payload);
    }
}

#[test]
fn via_qr_and_via_credentials_exact_protobuf_tags() {
    use machbox_core::steam::proto::{
        encode_begin_auth_credentials_req, encode_begin_auth_qr_req, ProtoReader,
    };

    let qr_bytes = encode_begin_auth_qr_req("MachBox iOS");
    let mut qr_r = ProtoReader::new(&qr_bytes);
    let mut qr_fields = Vec::new();
    let mut qr_details = Vec::new();
    while let Some((num, val)) = qr_r.next_field().unwrap() {
        qr_fields.push(num);
        match num {
            1 => assert_eq!(val.as_str().unwrap(), "MachBox iOS"),
            2 => assert_eq!(val.as_u32().unwrap(), 1),
            3 => {
                let mut dr = ProtoReader::new(val.as_bytes().unwrap());
                while let Some((dn, dv)) = dr.next_field().unwrap() {
                    qr_details.push((dn, dv.as_u64(), dv.as_str()));
                }
            }
            4 => assert_eq!(val.as_str().unwrap(), "Client"),
            other => panic!("unexpected ViaQR field {other}"),
        }
    }
    assert_eq!(qr_fields, vec![1, 2, 3, 4]);
    assert_eq!(qr_details.len(), 4);
    assert_eq!(qr_details[0].0, 1);
    assert_eq!(qr_details[0].2.as_deref(), Some("MachBox iOS"));
    assert_eq!((qr_details[1].0, qr_details[1].1), (2, Some(1)));
    assert_eq!((qr_details[2].0, qr_details[2].1), (3, Some(16)));
    assert_eq!((qr_details[3].0, qr_details[3].1), (4, Some(1)));

    let cred_bytes = encode_begin_auth_credentials_req("MachBox iOS", "alice", "encpw", 123456);
    let mut cr = ProtoReader::new(&cred_bytes);
    let mut cred_fields = Vec::new();
    let mut cred_details = Vec::new();
    while let Some((num, val)) = cr.next_field().unwrap() {
        cred_fields.push(num);
        match num {
            1 => assert_eq!(val.as_str().unwrap(), "MachBox iOS"),
            2 => assert_eq!(val.as_str().unwrap(), "alice"),
            3 => assert_eq!(val.as_str().unwrap(), "encpw"),
            4 => assert_eq!(val.as_u64().unwrap(), 123456),
            5 => assert_eq!(val.as_u64().unwrap(), 1),
            6 => assert_eq!(val.as_u32().unwrap(), 1),
            7 => assert_eq!(val.as_u32().unwrap(), 1),
            8 => assert_eq!(val.as_str().unwrap(), "Client"),
            9 => {
                let mut dr = ProtoReader::new(val.as_bytes().unwrap());
                while let Some((dn, dv)) = dr.next_field().unwrap() {
                    cred_details.push((dn, dv.as_u64()));
                }
            }
            other => panic!("unexpected ViaCredentials field {other}"),
        }
    }
    assert_eq!(cred_fields, vec![1, 2, 3, 4, 5, 6, 7, 8, 9]);
    assert_eq!(cred_details.iter().map(|d| (d.0, d.1)).collect::<Vec<_>>(), vec![
        (1, None),
        (2, Some(1)),
        (3, Some(16)),
        (4, Some(1)),
    ]);
}

#[test]
fn filter_international_cm_hosts_and_reject_steamchina_qr_url() {
    use machbox_core::steam::auth::start_qr_login;
    use machbox_core::steam::cm::filter_international_cm_hosts;
    use machbox_core::steam::proto::BeginAuthViaQrResponse;

    let filtered = filter_international_cm_hosts(vec![
        "cmp1-sha2.steamchina.com:443".to_string(),
        "ext1-pvg1.steamserver.net:443".to_string(),
        "cmp2-sha1.steamserver.net:443".to_string(),
        "cmp1-tyo1.steamserver.net:443".to_string(),
        "cmp1-sea1.steamserver.net:443".to_string(),
    ]);
    assert_eq!(
        filtered,
        vec![
            "cmp1-tyo1.steamserver.net:443".to_string(),
            "cmp1-sea1.steamserver.net:443".to_string(),
        ]
    );

    struct SingleQrMockAuth(Vec<u8>);
    impl AuthApiTransport for SingleQrMockAuth {
        fn call_service<'a>(
            &'a self,
            _interface_method: &'a str,
            _use_post: bool,
            _input_protobuf: &'a [u8],
        ) -> AuthBoxFuture<'a, Result<Vec<u8>, SteamError>> {
            let bytes = self.0.clone();
            Box::pin(async move { Ok(bytes) })
        }
    }

    let china_qr = BeginAuthViaQrResponse {
        client_id: 2727004476507452432,
        challenge_url: "https://store.steamchina.com/login/qr/abc".to_string(),
        request_id: vec![1, 2, 3, 4],
        interval: 5.0,
        allowed_confirmations: Vec::new(),
    };
    let mock = SingleQrMockAuth(china_qr.encode());
    let rt = shared_runtime().unwrap();
    let err = rt.block_on(start_qr_login(&mock)).unwrap_err();
    assert!(err.to_string().contains("Steam China"), "got {err}");
}

#[test]
fn consecutive_poll_new_client_id_above_2_pow_53_rotates_losslessly() {
    use machbox_core::steam::auth::{poll_qr_login, start_qr_login, CredentialsLoginRequest};
    use machbox_core::steam::proto::{BeginAuthViaQrResponse, PollAuthStatusResponse};
    use std::sync::{Arc, Mutex as StdMutex};

    struct CheckingPollAuth {
        seen_client_ids: Arc<StdMutex<Vec<u64>>>,
        step: Arc<StdMutex<usize>>,
    }
    impl AuthApiTransport for CheckingPollAuth {
        fn call_service<'a>(
            &'a self,
            interface_method: &'a str,
            _use_post: bool,
            input_protobuf: &'a [u8],
        ) -> AuthBoxFuture<'a, Result<Vec<u8>, SteamError>> {
            Box::pin(async move {
                if interface_method.contains("BeginAuthSessionViaQR") {
                    return Ok(BeginAuthViaQrResponse {
                        client_id: 9_007_199_254_740_995, // > 2^53
                        challenge_url: "https://s.team/q/1/9007199254740995".to_string(),
                        request_id: vec![9, 8, 7],
                        interval: 2.5,
                        allowed_confirmations: Vec::new(),
                    }
                    .encode());
                }
                let mut r = ProtoReader::new(input_protobuf);
                let mut req_cid = 0u64;
                while let Some((n, v)) = r.next_field()? {
                    if n == 1 {
                        req_cid = v.as_u64().unwrap_or(0);
                    }
                }
                self.seen_client_ids.lock().unwrap().push(req_cid);
                let mut st = self.step.lock().unwrap();
                *st += 1;
                let (new_cid, new_url) = if *st == 1 {
                    (9_007_199_254_741_2345u64, "https://s.team/q/1/rot1")
                } else {
                    (9_007_199_254_749_9999u64, "https://s.team/q/1/rot2")
                };
                Ok(PollAuthStatusResponse {
                    new_client_id: new_cid,
                    new_challenge_url: new_url.to_string(),
                    had_remote_interaction: *st >= 2,
                    ..Default::default()
                }
                .encode())
            })
        }
    }

    let seen = Arc::new(StdMutex::new(Vec::new()));
    let mock = CheckingPollAuth {
        seen_client_ids: seen.clone(),
        step: Arc::new(StdMutex::new(0)),
    };
    let rt = shared_runtime().unwrap();
    let ch = rt.block_on(start_qr_login(&mock)).unwrap();
    assert_eq!(ch.client_id, 9_007_199_254_740_995);

    let p1 = rt
        .block_on(poll_qr_login(&mock, ch.client_id, &ch.request_id))
        .unwrap();
    assert_eq!(p1.new_client_id, Some(9_007_199_254_741_2345));
    let p2 = rt
        .block_on(poll_qr_login(&mock, p1.new_client_id.unwrap(), &ch.request_id))
        .unwrap();
    assert_eq!(p2.new_client_id, Some(9_007_199_254_749_9999));
    assert!(p2.had_remote_interaction);
    assert_eq!(
        *seen.lock().unwrap(),
        vec![9_007_199_254_740_995, 9_007_199_254_741_2345]
    );

    let cred_json = r#"{"account_name":"a","password":"b","client_id":"90071992547412345","steam_id":"76561198012345679"}"#;
    let parsed: CredentialsLoginRequest = serde_json::from_str(cred_json).unwrap();
    assert_eq!(parsed.client_id, Some(9_007_199_254_741_2345));
    assert_eq!(parsed.steam_id, Some(76561198012345679));
}

#[test]
fn test_parse_international_cm_serverlist_filters_steamchina_realm_and_cn_cities() {
    use machbox_core::steam::cm::parse_international_cm_serverlist;

    let sample = serde_json::json!({
        "response": {
            "serverlist": [
                { "endpoint": "cmp1-ctu1.steamserver.net:27018", "realm": "steamchina" },
                { "endpoint": "cm1-wuh1.steamserver.net:27018", "realm": "steamglobal" },
                { "endpoint": "cm2-szx1.steamserver.net:27018" },
                { "endpoint": "cm1-hgh1.steamserver.net:27018", "realm": "steamchina" },
                { "endpoint": "cmp1-pek1.steamserver.net:27018", "realm": "steamglobal" },
                { "endpoint": "cm1-sha1.dl.steam.cn:27018", "realm": "steamglobal" },
                { "endpoint": "cmp2-tyo3.steamserver.net:27018", "realm": "steamglobal" },
                { "endpoint": "cmp1-hkg2.steamserver.net:443", "realm": "steamglobal" },
                { "endpoint": "ext1-iad1.steamserver.net:27018" },
                { "endpoint": "stcn-pw-node.steamserver.net:27018", "realm": "steamglobal" },
                { "endpoint": "cmp1-lax1.steamserver.net:27018", "realm": "steamchina" }
            ]
        }
    });
    let filtered = parse_international_cm_serverlist(&sample);
    assert_eq!(
        filtered,
        vec![
            "cmp2-tyo3.steamserver.net:27018",
            "cmp1-hkg2.steamserver.net:443",
            "ext1-iad1.steamserver.net:27018",
        ]
    );
}

#[test]
fn test_qr_cm_affinity_never_falls_back_to_http_and_forwards_new_challenge_url() {
    use machbox_core::steam::auth::{poll_qr_with_affinity, start_qr_with_affinity};
    use std::sync::Mutex as StdMutex;

    struct ScriptedCmAuth {
        poll_count: StdMutex<usize>,
    }
    impl AuthApiTransport for ScriptedCmAuth {
        fn call_service<'a>(
            &'a self,
            interface_method: &'a str,
            _use_post: bool,
            _input_protobuf: &'a [u8],
        ) -> AuthBoxFuture<'a, Result<Vec<u8>, SteamError>> {
            Box::pin(async move {
                if interface_method.contains("BeginAuthSessionViaQR") {
                    return Ok(BeginAuthViaQrResponse {
                        client_id: 2_727_004_476_507_452_432,
                        request_id: vec![0xaa; 16],
                        challenge_url: "https://s.team/q/1/init".to_string(),
                        interval: 2.5,
                        allowed_confirmations: Vec::new(),
                    }
                    .encode());
                }
                let mut cnt = self.poll_count.lock().unwrap();
                *cnt += 1;
                if *cnt == 1 {
                    return Err(SteamError::Network("simulated CM WS drop".to_string()));
                }
                Ok(PollAuthStatusResponse {
                    new_client_id: 2_727_004_476_507_999_001,
                    new_challenge_url: "https://s.team/q/1/refreshed".to_string(),
                    had_remote_interaction: true,
                    ..Default::default()
                }
                .encode())
            })
        }
    }

    struct BombHttpAuth {
        http_calls: AtomicUsize,
    }
    impl AuthApiTransport for BombHttpAuth {
        fn call_service<'a>(
            &'a self,
            _interface_method: &'a str,
            _use_post: bool,
            _input_protobuf: &'a [u8],
        ) -> AuthBoxFuture<'a, Result<Vec<u8>, SteamError>> {
            self.http_calls.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { Ok(Vec::new()) })
        }
    }

    let cm = ScriptedCmAuth {
        poll_count: StdMutex::new(0),
    };
    let http = BombHttpAuth {
        http_calls: AtomicUsize::new(0),
    };
    let affinity = AtomicBool::new(false);
    let rt = shared_runtime().unwrap();

    let ch = rt
        .block_on(start_qr_with_affinity(&cm, &http, &affinity))
        .unwrap();
    assert!(affinity.load(Ordering::SeqCst));
    assert_eq!(http.http_calls.load(Ordering::SeqCst), 0);

    // First poll hits transient CM network drop -> MUST NOT fall back to domestic GeoIP HTTP.
    let err = rt
        .block_on(poll_qr_with_affinity(
            &cm,
            &http,
            &affinity,
            ch.client_id,
            &ch.request_id,
        ))
        .unwrap_err();
    assert!(matches!(err, SteamError::Network(_)));
    assert_eq!(http.http_calls.load(Ordering::SeqCst), 0);

    // Next poll succeeds on reconnected CM and passes through both new_client_id & new_challenge_url.
    let res = rt
        .block_on(poll_qr_with_affinity(
            &cm,
            &http,
            &affinity,
            ch.client_id,
            &ch.request_id,
        ))
        .unwrap();
    assert_eq!(res.new_client_id, Some(2_727_004_476_507_999_001));
    assert_eq!(
        res.new_challenge_url.as_deref(),
        Some("https://s.team/q/1/refreshed")
    );
    assert!(res.had_remote_interaction);
    assert_eq!(http.http_calls.load(Ordering::SeqCst), 0);
}

#[test]
#[ignore]
fn live_international_qr_start_and_poll_probe() {
    use machbox_core::steam::cm::probe_live_international_qr_and_poll;

    let rt = shared_runtime().unwrap();
    let report = rt.block_on(probe_live_international_qr_and_poll()).unwrap();
    println!(
        "[LIVE_INTL_QR] endpoint={} client_id={} challenge_url={} poll1={} poll2={} poll3={} rotated_cid={:?}",
        report.endpoint,
        report.client_id,
        report.challenge_url,
        report.poll_status,
        report.second_poll_status,
        report.third_poll_status,
        report.poll_rotated_client_id
    );
    assert!(report.client_id != 0);
    assert!(report.challenge_url.starts_with("https://s.team/q/1/"));
    assert!(!report.challenge_url.contains("steamchina.com"));
    assert_eq!(report.poll_status, "pending");
    assert_eq!(report.second_poll_status, "pending");
    assert_eq!(report.third_poll_status, "pending");
}

#[test]
fn free_license_codec_and_plan_install_banana_2923300_auto_claim_and_pics_launch() {
    use machbox_core::stage::stage_game_for_ios;
    use machbox_core::steam::manifest::parse_pics_appinfo_vdf;
    use machbox_core::steam::proto::{
        decode_request_free_license_resp, encode_request_free_license_req, ProtoReader, ProtoWriter,
    };

    // 1. Wire codec roundtrip for ClientRequestFreeLicense (2923300 = Banana)
    let req_wire = encode_request_free_license_req(2923300);
    let mut r = ProtoReader::new(&req_wire);
    let mut appids = Vec::new();
    while let Some((num, val)) = r.next_field().unwrap() {
        if num == 2 {
            appids.push(val.as_u32().unwrap());
        }
    }
    assert_eq!(appids, vec![2923300]);

    let mut resp_w = ProtoWriter::new();
    resp_w.write_int32(1, 1);
    resp_w.write_uint32(2, 991122);
    resp_w.write_uint32(3, 2923300);
    let dec = decode_request_free_license_resp(&resp_w.into_bytes()).unwrap();
    assert_eq!(dec.eresult, 1);
    assert_eq!(dec.granted_packageids, vec![991122]);
    assert_eq!(dec.granted_appids, vec![2923300]);

    // 2. PICS config.launch extracts executable, workingdir, arguments numerically
    let vdf = r#"
    "appinfo" {
      "common" { "name" "Banana" }
      "config" {
        "launch" {
          "0" {
            "executable" "Bin\\Banana.exe"
            "workingdir" "Bin"
            "arguments" "-popupwindow -lang en"
            "config" { "oslist" "windows" }
          }
          "1" {
            "executable" "Tools\\Settings.exe"
            "type" "config"
            "config" { "oslist" "windows" }
          }
        }
      }
      "depots" {
        "2923301" {
          "config" { "oslist" "windows" }
          "manifests" { "public" { "gid" "777001" "size" "1024" } }
        }
      }
    }
    "#;
    let app_info = parse_pics_appinfo_vdf(2923300, vdf);
    assert_eq!(app_info.launches[0].executable, "Bin/Banana.exe");
    assert_eq!(app_info.launches[0].workingdir, "Bin");
    assert_eq!(app_info.launches[0].arguments, "-popupwindow -lang en");

    // 3. Mock backend returning EResult=15 until request_free_license(2923300) is invoked
    struct BananaFreeBackend {
        app_info: PicsAppInfo,
        claimed: AtomicBool,
        key: [u8; 32],
    }
    impl SteamBackend for BananaFreeBackend {
        fn fetch_pics_appinfo<'a>(&'a self, _app_id: u32) -> CmBoxFuture<'a, Result<PicsAppInfo, SteamError>> {
            let info = self.app_info.clone();
            Box::pin(async move { Ok(info) })
        }
        fn fetch_depot_key<'a>(&'a self, _app_id: u32, _depot_id: u32) -> CmBoxFuture<'a, Result<[u8; 32], SteamError>> {
            Box::pin(async move {
                if !self.claimed.load(Ordering::SeqCst) {
                    return Err(SteamError::Protocol("depot key request failed (eresult=15)".to_string()));
                }
                Ok(self.key)
            })
        }
        fn fetch_depot_manifest<'a>(
            &'a self,
            _app_id: u32,
            depot_id: u32,
            manifest_id: u64,
            _depot_key: Option<&'a [u8; 32]>,
        ) -> CmBoxFuture<'a, Result<DepotManifest, SteamError>> {
            Box::pin(async move {
                Ok(DepotManifest {
                    depot_id,
                    manifest_id,
                    creation_time: 1_700_000_000,
                    total_original_bytes: 2048,
                    total_compressed_bytes: 1024,
                    files: vec![
                        empty_file("Bin/Banana.exe", 2048),
                        empty_file("Bin/steam_api64.dll", 512),
                    ],
                })
            })
        }
        fn fetch_cdn_servers<'a>(&'a self) -> CmBoxFuture<'a, Result<Vec<CdnServer>, SteamError>> {
            Box::pin(async move { Ok(vec![]) })
        }
        fn request_free_license<'a>(&'a self, app_id: u32) -> CmBoxFuture<'a, Result<bool, SteamError>> {
            Box::pin(async move {
                assert_eq!(app_id, 2923300);
                self.claimed.store(true, Ordering::SeqCst);
                Ok(true)
            })
        }
    }

    let backend = BananaFreeBackend {
        app_info,
        claimed: AtomicBool::new(false),
        key: test_depot_key(),
    };
    let cdn = MockCdn::new();
    let rt = shared_runtime().unwrap();
    let plan = rt
        .block_on(plan_install(2923300, &backend, &cdn, &AtomicBool::new(false)))
        .unwrap();
    assert!(backend.claimed.load(Ordering::SeqCst));
    assert_eq!(plan.execution_mode, ExecutionMode::X86Madeira);
    assert_eq!(plan.launch_executable.as_deref(), Some("Bin/Banana.exe"));
    assert_eq!(plan.launch_workingdir.as_deref(), Some("Bin"));
    assert_eq!(plan.launch_arguments.as_deref(), Some("-popupwindow -lang en"));

    // 4. Verify stage_game_for_ios uses PICS launch_executable and writes steam_appid.txt to both dirs
    let td = TempDir::new("banana_stage");
    let raw_dir = td.path.join("raw");
    let staged_dir = td.path.join("staged");
    fs::create_dir_all(raw_dir.join("Bin")).unwrap();
    fs::write(raw_dir.join("Bin/Banana.exe"), b"MZ").unwrap();
    fs::write(raw_dir.join("Unins000.exe"), b"MZ_BIGGER_UNINSTALLER").unwrap();
    let staged = stage_game_for_ios(&raw_dir, &staged_dir, None, &plan).unwrap();
    assert_eq!(
        fs::read_to_string(staged_dir.join("WinGame/steam_appid.txt")).unwrap().trim(),
        "2923300"
    );
    assert_eq!(
        fs::read_to_string(staged_dir.join("WinGame/Bin/steam_appid.txt")).unwrap().trim(),
        "2923300"
    );
    let man: serde_json::Value = serde_json::from_str(&fs::read_to_string(&staged.manifest_path).unwrap()).unwrap();
    assert_eq!(man["entry_exe"], "WinGame/Bin/Banana.exe");
    assert_eq!(man["launch_workingdir"], "Bin");
    assert_eq!(man["launch_arguments"], "-popupwindow -lang en");
}

#[test]
fn download_2048_files_multichunk_cancel_resume_bounded_fd_peak() {
    use sha2::{Digest, Sha256};

    fn count_open_fds() -> usize {
        fs::read_dir("/dev/fd").map(|rd| rd.count()).unwrap_or(0)
    }

    let td = TempDir::new("stress_2048_files");
    let key = test_depot_key();
    let file_count = 2048usize;
    let mut files = Vec::with_capacity(file_count);
    let mut cdn_map = HashMap::new();
    let mut expected: Vec<(String, [u8; 32], usize)> = Vec::with_capacity(file_count);
    let mut total_bytes = 0u64;

    for i in 0..file_count {
        let rel = format!("dsr/sec_{:02}/sub_{:02}/asset_{:04}.dat", i % 17, (i / 17) % 8, i);
        // Make every 8th file multi-chunk (2 chunks) so multi-chunk pwrite offsets & resume combine.
        if i % 8 == 0 {
            let p1: Vec<u8> = (0..192).map(|b| ((i * 19 + b * 7) & 0xFF) as u8).collect();
            let p2: Vec<u8> = (0..160).map(|b| ((i * 23 + b * 13) & 0xFF) as u8).collect();
            let (e1, mut c1) = encode_encrypted_vzip_chunk(&p1, &key, ((i % 240) + 1) as u8);
            let (e2, mut c2) = encode_encrypted_vzip_chunk(&p2, &key, (((i + 7) % 240) + 1) as u8);
            c1.offset = 0;
            c2.offset = p1.len() as u64;
            cdn_map.insert((20481, c1.sha_hex.clone()), e1);
            cdn_map.insert((20481, c2.sha_hex.clone()), e2);
            let mut full = Vec::with_capacity(p1.len() + p2.len());
            full.extend_from_slice(&p1);
            full.extend_from_slice(&p2);
            let digest: [u8; 32] = Sha256::digest(&full).into();
            total_bytes += full.len() as u64;
            expected.push((rel.clone(), digest, full.len()));
            files.push(ManifestFile {
                filename: rel,
                size: full.len() as u64,
                flags: 0,
                is_directory: false,
                is_executable: false,
                is_symlink: false,
                linktarget: String::new(),
                chunks: vec![c1, c2],
            });
        } else {
            let payload: Vec<u8> = (0..128).map(|b| ((i * 31 + b * 17) & 0xFF) as u8).collect();
            let (enc, mut chunk) = encode_encrypted_vzip_chunk(&payload, &key, ((i % 240) + 1) as u8);
            chunk.offset = 0;
            cdn_map.insert((20481, chunk.sha_hex.clone()), enc);
            let digest: [u8; 32] = Sha256::digest(&payload).into();
            total_bytes += payload.len() as u64;
            expected.push((rel.clone(), digest, payload.len()));
            files.push(ManifestFile {
                filename: rel,
                size: payload.len() as u64,
                flags: 0,
                is_directory: false,
                is_executable: false,
                is_symlink: false,
                linktarget: String::new(),
                chunks: vec![chunk],
            });
        }
    }

    let manifest = DepotManifest {
        depot_id: 20481,
        manifest_id: 2048001,
        creation_time: 1_700_000_000,
        total_original_bytes: total_bytes,
        total_compressed_bytes: 0,
        files,
    };

    let mut mock_cdn = MockCdn::new();
    mock_cdn.chunks = cdn_map;
    let cdn = Arc::new(mock_cdn);
    let servers = vec![CdnServer {
        host: "mock2048.cdn.local".to_string(),
        https_supported: true,
        priority: 0,
    }];
    let rt = shared_runtime().unwrap();

    let baseline_fds = count_open_fds();
    let max_fds_observed = Arc::new(std::sync::atomic::AtomicUsize::new(baseline_fds));
    let cancel1 = Arc::new(AtomicBool::new(false));
    let cancel1_cb = cancel1.clone();
    let max_fds_cb1 = max_fds_observed.clone();

    // Pass 1: cancel at ~40% while sampling live OS open FD count
    let r1 = rt.block_on(download_depot_manifest(
        570940,
        &manifest,
        &key,
        &servers,
        cdn.clone(),
        &td.path,
        cancel1,
        DownloadConfig {
            max_concurrency: 8,
            base_backoff_ms: 0,
            ..Default::default()
        },
        move |done, tot| {
            max_fds_cb1.fetch_max(count_open_fds(), Ordering::Relaxed);
            if tot > 0 && done >= (tot * 2) / 5 {
                cancel1_cb.store(true, Ordering::SeqCst);
            }
        },
    ));
    assert!(matches!(r1, Err(SteamError::Cancelled) | Ok(_)));

    // Pass 2: resume to 100% completion while sampling live OS open FD count
    let cancel2 = Arc::new(AtomicBool::new(false));
    let max_fds_cb2 = max_fds_observed.clone();
    let receipt = rt
        .block_on(download_depot_manifest(
            570940,
            &manifest,
            &key,
            &servers,
            cdn,
            &td.path,
            cancel2,
            DownloadConfig {
                max_concurrency: 8,
                base_backoff_ms: 0,
                ..Default::default()
            },
            move |_done, _tot| {
                max_fds_cb2.fetch_max(count_open_fds(), Ordering::Relaxed);
            },
        ))
        .unwrap();

    let peak_delta = max_fds_observed
        .load(Ordering::Relaxed)
        .saturating_sub(baseline_fds);
    println!(
        "[FD_STRESS_2048] files={} total_bytes={} baseline_fds={} peak_fd_delta={}",
        file_count, total_bytes, baseline_fds, peak_delta
    );
    assert!(
        peak_delta <= 96,
        "expected bounded FD pool delta <= 96 across 2048 files, got {peak_delta}"
    );
    assert_eq!(receipt.files_written, file_count);
    assert_eq!(receipt.bytes_written, total_bytes);
    assert!(list_leftover_temp_files(&td.path).is_empty());

    for (rel, exp_sha, exp_len) in &expected {
        let got = fs::read(td.path.join(rel)).unwrap();
        assert_eq!(got.len(), *exp_len, "len mismatch on {rel}");
        let got_sha: [u8; 32] = Sha256::digest(&got).into();
        assert_eq!(&got_sha, exp_sha, "sha256 mismatch on {rel}");
    }
}

#[test]
fn blackhole_webapi_cm_steampipe_and_fast_cdn_failover() {
    use machbox_core::steam::cm::{
        parse_cdn_servers_from_steampipe_proto, LiveSteamCmBackend, SteamBackend,
    };
    use machbox_core::steam::proto::{
        decode_client_logon_resp_with_cell, encode_get_servers_for_steampipe_req,
        is_steam_china_cdn_host, ProtoReader, ProtoWriter,
    };

    // 1. Verify cell_id decode on CMsgClientLogonResponse & GetServersForSteamPipe request encoding.
    let mut logon_w = ProtoWriter::new();
    logon_w.write_int32(1, 1); // eresult = OK
    logon_w.write_int32(2, 30); // out_of_game_heartbeat_seconds
    logon_w.write_uint32(7, 42); // cell_id = 42
    let (eresult, hb, _steamid, cell_id) =
        decode_client_logon_resp_with_cell(&logon_w.into_bytes()).unwrap();
    assert_eq!((eresult, hb, cell_id), (1, 30, 42));

    let req_bytes = encode_get_servers_for_steampipe_req(42, 24);
    let mut r = ProtoReader::new(&req_bytes);
    let mut req_cell_id = None;
    let mut req_max_servers = None;
    while let Some((num, val)) = r.next_field().unwrap() {
        match num {
            1 => req_cell_id = val.as_u64(),
            2 => req_max_servers = val.as_u64(),
            _ => {}
        }
    }
    assert_eq!(req_cell_id, Some(42));
    assert_eq!(req_max_servers, Some(24));

    // 2. Build protobuf CContentServerDirectory_GetServersForSteamPipe_Response payload
    // matching CM WebSocket RPC response (mixing SteamChina, domestic CN CDN, restricted, & dead host).
    fn encode_server_entry(
        type_name: &str,
        host: &str,
        vhost: &str,
        https_support: &str,
        weighted_load: f32,
        steam_china_only: bool,
        preferred: bool,
        allowed_app_id: Option<u32>,
    ) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, type_name);
        w.write_float(5, weighted_load);
        w.write_bool(7, steam_china_only);
        w.write_string(8, host);
        w.write_string(9, vhost);
        w.write_string(12, https_support);
        if let Some(app) = allowed_app_id {
            w.write_uint32(13, app);
        }
        w.write_bool(14, preferred);
        w.into_bytes()
    }

    let mut resp_w = ProtoWriter::new();
    resp_w.write_bytes(
        1,
        &encode_server_entry(
            "SteamCache",
            "xz.cdn.steamchina.com",
            "xz.cdn.steamchina.com",
            "mandatory",
            1.0,
            true,
            true,
            None,
        ),
    );
    resp_w.write_bytes(
        1,
        &encode_server_entry(
            "CDN",
            "dead-blackhole.cdn.invalid",
            "dead-blackhole.cdn.invalid",
            "mandatory",
            1.0,
            false,
            true,
            None,
        ),
    );
    resp_w.write_bytes(
        1,
        &encode_server_entry(
            "CDN",
            "cdn-ali.content.steamstatic.com",
            "cdn-ali.content.steamstatic.com",
            "mandatory",
            5.0,
            false,
            false,
            None,
        ),
    );
    resp_w.write_bytes(
        1,
        &encode_server_entry(
            "CDN",
            "restricted.cdn.invalid",
            "restricted.cdn.invalid",
            "mandatory",
            0.5,
            false,
            false,
            Some(730),
        ),
    );
    let parsed_servers = parse_cdn_servers_from_steampipe_proto(&resp_w.into_bytes()).unwrap();
    assert_eq!(parsed_servers.len(), 2);
    assert_eq!(parsed_servers[0].host, "dead-blackhole.cdn.invalid");
    assert_eq!(parsed_servers[1].host, "cdn-ali.content.steamstatic.com");
    assert!(!is_steam_china_cdn_host("cdn-ali.content.steamstatic.com"));
    assert!(!is_steam_china_cdn_host("cdn-ws.content.steamchina.dl.example.cn".replace("steamchina.", "").as_str()));
    assert!(is_steam_china_cdn_host("st1.steamchina.com"));

    // 3. Point WebAPI to an unreachable local blackhole port -> planning & download still succeed
    // using CM-provided SteamPipe servers, with immediate failover off the dead CDN node.
    let blackhole_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let blackhole_port = blackhole_listener.local_addr().unwrap().port();
    drop(blackhole_listener);
    let cm_with_blackhole = LiveSteamCmBackend::new(SteamSession::default())
        .unwrap()
        .with_webapi_base_url(format!("http://127.0.0.1:{blackhole_port}"));

    struct CmPipeOverBlackholeBackend {
        inner_live: LiveSteamCmBackend,
        steampipe_servers: Vec<CdnServer>,
        apps: HashMap<u32, PicsAppInfo>,
        depot_keys: HashMap<(u32, u32), [u8; 32]>,
        manifests: HashMap<(u32, u32, u64), DepotManifest>,
    }
    impl SteamBackend for CmPipeOverBlackholeBackend {
        fn fetch_pics_appinfo<'a>(&'a self, app_id: u32) -> CmBoxFuture<'a, Result<PicsAppInfo, SteamError>> {
            let app = self.apps.get(&app_id).cloned();
            Box::pin(async move {
                app.ok_or_else(|| SteamError::Protocol(format!("missing app {app_id}")))
            })
        }
        fn fetch_depot_key<'a>(&'a self, app_id: u32, depot_id: u32) -> CmBoxFuture<'a, Result<[u8; 32], SteamError>> {
            let key = self.depot_keys.get(&(app_id, depot_id)).copied();
            Box::pin(async move {
                key.ok_or_else(|| SteamError::Protocol(format!("missing key {app_id}/{depot_id}")))
            })
        }
        fn fetch_depot_manifest<'a>(
            &'a self,
            app_id: u32,
            depot_id: u32,
            manifest_id: u64,
            _depot_key: Option<&'a [u8; 32]>,
        ) -> CmBoxFuture<'a, Result<DepotManifest, SteamError>> {
            let mf = self.manifests.get(&(app_id, depot_id, manifest_id)).cloned();
            Box::pin(async move {
                mf.ok_or_else(|| SteamError::Protocol("missing manifest".to_string()))
            })
        }
        fn fetch_cdn_auth_token<'a>(&'a self, _app_id: u32, _depot_id: u32, _host: &'a str) -> CmBoxFuture<'a, Result<Option<String>, SteamError>> {
            Box::pin(async move { Ok(None) })
        }
        fn fetch_cdn_servers<'a>(&'a self) -> CmBoxFuture<'a, Result<Vec<CdnServer>, SteamError>> {
            let servers = self.steampipe_servers.clone();
            Box::pin(async move { Ok(servers) })
        }
    }

    let key = [0x42u8; 32];
    let mut chunk_map = HashMap::new();
    let mut files = Vec::new();
    let mut total_bytes = 0u64;
    let mut expected_hashes = Vec::new();
    for i in 0..24usize {
        let payload: Vec<u8> = (0..256).map(|b| ((i * 19 + b) & 0xff) as u8).collect();
        let (enc, mut chunk) = encode_encrypted_vzip_chunk(&payload, &key, (i % 200 + 1) as u8);
        chunk.offset = 0;
        let rel = format!("assets/chunk_{i:02}.bin");
        expected_hashes.push((rel.clone(), <[u8; 32]>::from(Sha256::digest(&payload))));
        total_bytes += payload.len() as u64;
        chunk_map.insert((2923301, chunk.sha_hex.clone()), enc);
        files.push(ManifestFile {
            filename: rel,
            size: payload.len() as u64,
            flags: 0,
            is_directory: false,
            is_executable: false,
            is_symlink: false,
            linktarget: String::new(),
            chunks: vec![chunk],
        });
    }

    let manifest = DepotManifest {
        depot_id: 2923301,
        manifest_id: 9001,
        creation_time: 1_700_000_000,
        total_original_bytes: total_bytes,
        total_compressed_bytes: 0,
        files,
    };
    let vdf = r#"
    "appinfo" {
      "common" { "name" "Banana" }
      "config" {
        "launch" {
          "0" {
            "executable" "Banana.exe"
            "config" { "oslist" "windows" }
          }
        }
      }
      "depots" {
        "2923301" {
          "config" { "oslist" "windows" }
          "manifests" { "public" { "gid" "9001" "size" "1024" } }
        }
      }
    }
    "#;
    let app_info = parse_pics_appinfo_vdf(2923300, vdf);
    let mut apps = HashMap::new();
    apps.insert(2923300, app_info);
    let mut depot_keys = HashMap::new();
    depot_keys.insert((2923300, 2923301), key);
    let mut manifests = HashMap::new();
    manifests.insert((2923300, 2923301, 9001), manifest.clone());

    let backend = Arc::new(CmPipeOverBlackholeBackend {
        inner_live: cm_with_blackhole,
        steampipe_servers: parsed_servers.clone(),
        apps,
        depot_keys,
        manifests,
    });

    // Confirm HTTP fallback alone WOULD fail against the blackhole WebAPI port when CM WS has no session.
    let rt = shared_runtime().unwrap();
    let direct_webapi_err = rt.block_on(backend.inner_live.fetch_cdn_servers()).unwrap_err();
    assert!(matches!(direct_webapi_err, SteamError::Network(_) | SteamError::AuthRequired(_)));

    struct FailoverCountingCdn {
        chunks: HashMap<(u32, String), Vec<u8>>,
        dead_hits: AtomicUsize,
        healthy_hits: AtomicUsize,
    }
    impl CdnTransport for FailoverCountingCdn {
        fn register_auth_token(&self, _depot_id: u32, _host: &str, _token: &str) {}
        fn clear_auth_token(&self, _depot_id: u32, _host: &str) {}
        fn fetch_chunk<'a>(
            &'a self,
            server: &'a CdnServer,
            depot_id: u32,
            sha_hex: &'a str,
            _cancel: &'a AtomicBool,
        ) -> CmBoxFuture<'a, Result<Vec<u8>, SteamError>> {
            let host = server.host.clone();
            let data = self.chunks.get(&(depot_id, sha_hex.to_string())).cloned();
            Box::pin(async move {
                if host == "dead-blackhole.cdn.invalid" {
                    self.dead_hits.fetch_add(1, Ordering::SeqCst);
                    return Err(SteamError::Network(
                        "simulated GFW blackhole connect timeout".to_string(),
                    ));
                }
                self.healthy_hits.fetch_add(1, Ordering::SeqCst);
                data.ok_or_else(|| SteamError::Network("missing chunk".to_string()))
            })
        }
    }

    let cdn = Arc::new(FailoverCountingCdn {
        chunks: chunk_map,
        dead_hits: AtomicUsize::new(0),
        healthy_hits: AtomicUsize::new(0),
    });

    // Pre-check install plan passes using CM-delivered CDN servers despite blackholed WebAPI.
    let plan = rt
        .block_on(plan_install(
            2923300,
            backend.as_ref(),
            cdn.as_ref(),
            &AtomicBool::new(false),
        ))
        .unwrap();
    assert_eq!(plan.selected_depot_id, Some(2923301));
    assert_eq!(plan.selected_manifest_id, Some(9001));
    // Reset counters so downloader failover assertion measures pure chunk downloads.
    cdn.dead_hits.store(0, Ordering::SeqCst);
    cdn.healthy_hits.store(0, Ordering::SeqCst);

    let td = TempDir::new("cm_steampipe_failover");
    let cancel = Arc::new(AtomicBool::new(false));
    let receipt = rt
        .block_on(download_depot_manifest(
            2923300,
            &manifest,
            &key,
            &parsed_servers,
            cdn.clone(),
            &td.path,
            cancel,
            DownloadConfig {
                max_concurrency: 4,
                max_cdn_retries: 4,
                base_backoff_ms: 10,
                ..Default::default()
            },
            |_, _| {},
        ))
        .unwrap();

    assert_eq!(receipt.files_written, 24);
    assert_eq!(receipt.bytes_written, total_bytes);
    let dead_hits = cdn.dead_hits.load(Ordering::SeqCst);
    let healthy_hits = cdn.healthy_hits.load(Ordering::SeqCst);
    assert!(
        dead_hits <= 6,
        "expected penalty failover to starve dead CDN host (dead_hits={dead_hits}, healthy_hits={healthy_hits})"
    );
    assert_eq!(healthy_hits, 24);
    for (rel, exp) in expected_hashes {
        let got: [u8; 32] = Sha256::digest(fs::read(td.path.join(rel)).unwrap()).into();
        assert_eq!(got, exp);
    }
}

#[test]
#[ignore]
fn live_cm_steampipe_servers_and_reachability_probe() {
    use machbox_core::steam::cm::probe_live_cm_steampipe_servers;

    let rt = shared_runtime().unwrap();
    let report = rt
        .block_on(probe_live_cm_steampipe_servers())
        .expect("live CM GetServersForSteamPipe probe");
    println!(
        "[LIVE_CM_STEAMPIPE] cm_endpoint={} cell_id={} server_count={} first_reachable={:?} connect_ms={:?} top_hosts={:?}",
        report.cm_endpoint,
        report.cell_id,
        report.servers.len(),
        report.first_reachable_host,
        report.first_reachable_ms,
        report
            .servers
            .iter()
            .take(5)
            .map(|s| format!("{}(https={},prio={})", s.host, s.https_supported, s.priority))
            .collect::<Vec<_>>()
    );
    assert!(
        !report.servers.is_empty(),
        "expected non-empty SteamPipe CDN list from live CM WebSocket"
    );
    assert!(
        report
            .servers
            .iter()
            .all(|s| !s.host.to_ascii_lowercase().contains("steamchina")),
        "steamchina host leaked into live SteamPipe list"
    );
}

#[test]
fn encrypted_app_ticket_ffi_loopback_and_fast_auth_required() {
    use machbox_core::ffi::machbox_steam_request_encrypted_app_ticket_json;

    let td = TempDir::new("enc_ticket_ffi");
    let out_path = td.path.join("ticket.bin");
    let out_c = CString::new(out_path.to_str().unwrap()).unwrap();
    let ud = b"MACHBOX_DENUVO16";
    let ud_b64 = CString::new(base64::engine::general_purpose::STANDARD.encode(ud)).unwrap();
    let empty = CString::new("").unwrap();

    // 1. Loopback enabled -> deterministic SHA-256 signed ticket echoing userdata.
    std::env::set_var("MACHBOX_TICKET_BRIDGE_LOOPBACK_TEST", "1");
    let raw = unsafe {
        machbox_steam_request_encrypted_app_ticket_json(
            480,
            ud_b64.as_ptr(),
            empty.as_ptr(),
            out_c.as_ptr(),
        )
    };
    std::env::remove_var("MACHBOX_TICKET_BRIDGE_LOOPBACK_TEST");
    assert!(!raw.is_null());
    let json_str = unsafe { CStr::from_ptr(raw).to_string_lossy().into_owned() };
    unsafe { machbox_free_string(raw) };
    let v: serde_json::Value = serde_json::from_str(&json_str).unwrap();
    assert_eq!(v["ok"], true);
    assert_eq!(v["eresult"], 1);
    assert_eq!(v["loopback"], true);
    let ticket_bytes = fs::read(&out_path).unwrap();
    assert!(ticket_bytes.starts_with(b"MACHBOX_LOOPBACK_TEST_TICKET_V1\0"));
    assert_eq!(u32::from_le_bytes(ticket_bytes[32..36].try_into().unwrap()), 480);
    let mut hasher = Sha256::new();
    hasher.update(b"MACHBOX_LOOPBACK_HMAC_V1");
    hasher.update(480u32.to_le_bytes());
    hasher.update(ud);
    let expected_digest: [u8; 32] = hasher.finalize().into();
    assert_eq!(&ticket_bytes[36..68], &expected_digest);
    assert_eq!(u32::from_le_bytes(ticket_bytes[68..72].try_into().unwrap()), 16);
    assert_eq!(&ticket_bytes[72..], ud);

    // 2. Normal mode with empty session -> immediate AUTH_REQUIRED (eresult=3).
    std::env::remove_var("MACHBOX_DENUVO_PROBE_LOOPBACK");
    let start = std::time::Instant::now();
    let raw2 = unsafe {
        machbox_steam_request_encrypted_app_ticket_json(
            480,
            ud_b64.as_ptr(),
            empty.as_ptr(),
            out_c.as_ptr(),
        )
    };
    let elapsed_ms = start.elapsed().as_millis();
    assert!(!raw2.is_null());
    let json_str2 = unsafe { CStr::from_ptr(raw2).to_string_lossy().into_owned() };
    unsafe { machbox_free_string(raw2) };
    let v2: serde_json::Value = serde_json::from_str(&json_str2).unwrap();
    assert_eq!(v2["ok"], false);
    assert_eq!(v2["eresult"], 3);
    assert_eq!(v2["error_code"], "AUTH_REQUIRED");
    assert!(elapsed_ms < 150, "AUTH_REQUIRED took too long: {elapsed_ms}ms");
}

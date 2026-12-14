use std::fs::{self, File};
use std::io::Write;
use std::path::PathBuf;

use machbox_core::archive::{self, ArchiveError};
use machbox_core::vdf;
use unicode_normalization::UnicodeNormalization;
use uuid::Uuid;
use zip::write::SimpleFileOptions;
use zip::ZipWriter;

fn temp_dir(prefix: &str) -> PathBuf {
    let p = std::env::temp_dir().join(format!("mb_arch_{prefix}_{}", Uuid::new_v4()));
    fs::create_dir_all(&p).unwrap();
    p
}

/// Builds a minimal raw uncompressed ZIP file containing entries with arbitrary raw filename bytes
/// and general-purpose bit flags (so we can emit non-UTF-8 CP932/GB18030 or `../../evil` entries).
fn build_raw_zip(entries: &[(&[u8], &[u8], u16)]) -> Vec<u8> {
    let mut out = Vec::new();
    let mut cd = Vec::new();
    for &(name, data, flags) in entries {
        let local_off = out.len() as u32;
        // Local file header
        out.extend_from_slice(&0x04034B50u32.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&flags.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes()); // stored
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        let crc = crc32_simple(data);
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(name.len() as u16).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(name);
        out.extend_from_slice(data);

        // Central directory header
        cd.extend_from_slice(&0x02014B50u32.to_le_bytes());
        cd.extend_from_slice(&20u16.to_le_bytes());
        cd.extend_from_slice(&20u16.to_le_bytes());
        cd.extend_from_slice(&flags.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&crc.to_le_bytes());
        cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
        cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
        cd.extend_from_slice(&(name.len() as u16).to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u32.to_le_bytes());
        cd.extend_from_slice(&local_off.to_le_bytes());
        cd.extend_from_slice(name);
    }
    let cd_off = out.len() as u32;
    let cd_sz = cd.len() as u32;
    out.extend_from_slice(&cd);
    // EOCD
    out.extend_from_slice(&0x06054B50u32.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&cd_sz.to_le_bytes());
    out.extend_from_slice(&cd_off.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

fn crc32_simple(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

#[test]
fn archive_extracts_cp932_shift_jis_filename_to_utf8_nfc() {
    let tmp = temp_dir("cp932");
    let (cp932_bytes, _, had_err) = encoding_rs::SHIFT_JIS.encode("テスト音声.ogg");
    assert!(!had_err);
    let zip_bytes = build_raw_zip(&[(cp932_bytes.as_ref(), b"OGGDATA", 0)]);
    let zp = tmp.join("jp.zip");
    let dst = tmp.join("out");
    fs::write(&zp, &zip_bytes).unwrap();

    let stats = archive::extract_zip_utf8_nfc(&zp, &dst, None).unwrap();
    assert_eq!(stats.files_extracted, 1);
    let expected = dst.join("テスト音声.ogg");
    assert!(expected.is_file(), "expected {}", expected.display());
    assert_eq!(fs::read(&expected).unwrap(), b"OGGDATA");
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn archive_extracts_gb18030_chinese_filename_to_utf8_nfc() {
    let tmp = temp_dir("gb18030");
    let (gb_bytes, _, had_err) = encoding_rs::GB18030.encode("中文存档/角色数据.sav");
    assert!(!had_err);
    let zip_bytes = build_raw_zip(&[(gb_bytes.as_ref(), b"SAVEDATA", 0)]);
    let zp = tmp.join("cn.zip");
    let dst = tmp.join("out");
    fs::write(&zp, &zip_bytes).unwrap();

    let stats = archive::extract_zip_utf8_nfc(&zp, &dst, None).unwrap();
    assert_eq!(stats.files_extracted, 1);
    let expected = dst.join("中文存档/角色数据.sav");
    assert!(expected.is_file(), "expected {}", expected.display());
    assert_eq!(fs::read(&expected).unwrap(), b"SAVEDATA");
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn archive_normalizes_nfd_to_utf8_nfc() {
    let nfd_name = "Caf\u{0065}\u{0301}/\u{1100}\u{1161}.txt"; // e + combining acute + Hangul NFD
    let nfc_expected: String = nfd_name.nfc().collect();
    let decoded = archive::decode_zip_entry_name_utf8_nfc(nfd_name.as_bytes(), true);
    assert_eq!(decoded, nfc_expected);
    assert_ne!(decoded, nfd_name);
}

#[test]
fn archive_rejects_zip_slip_traversal_absolute_and_drive_paths() {
    for bad in [
        b"../../evil.txt".as_slice(),
        b"sub/../../../escape.txt".as_slice(),
        b"/etc/passwd".as_slice(),
        b"C:\\Windows\\evil.dll".as_slice(),
    ] {
        let tmp = temp_dir("zipslip");
        let zp = tmp.join("bad.zip");
        let dst = tmp.join("out");
        fs::write(&zp, build_raw_zip(&[(bad, b"pwn", 0)])).unwrap();
        let err = archive::extract_zip_utf8_nfc(&zp, &dst, None).unwrap_err();
        assert!(matches!(err, ArchiveError::ZipSlip(_)));
        assert!(!dst.exists(), "malicious zip should abort before creating dest_dir");
        let _ = fs::remove_dir_all(&tmp);
    }
}

#[test]
fn archive_extract_reports_monotonic_progress_callbacks() {
    let tmp = temp_dir("progress");
    let zp = tmp.join("prog.zip");
    let dst = tmp.join("out");
    {
        let mut zf = ZipWriter::new(File::create(&zp).unwrap());
        zf.start_file("a.bin", SimpleFileOptions::default()).unwrap();
        zf.write_all(&vec![1u8; 4096]).unwrap();
        zf.start_file("b.bin", SimpleFileOptions::default()).unwrap();
        zf.write_all(&vec![2u8; 4096]).unwrap();
        zf.finish().unwrap();
    }
    let mut events = Vec::new();
    let mut cb = |cur: u64, tot: u64| events.push((cur, tot));
    let stats = archive::extract_zip_utf8_nfc(&zp, &dst, Some(&mut cb)).unwrap();
    assert_eq!(stats.files_extracted, 2);
    assert_eq!(stats.total_bytes, 8192);
    assert!(!events.is_empty());
    assert_eq!(events.last().copied(), Some((8192, 8192)));
    for w in events.windows(2) {
        assert!(w[1].0 >= w[0].0);
    }
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn archive_create_game_zip_roundtrip_skips_ds_store() {
    let tmp = temp_dir("zip_roundtrip");
    let src = tmp.join("GameDir");
    fs::create_dir_all(&src).unwrap();
    fs::write(src.join(".DS_Store"), b"junk").unwrap();
    fs::write(src.join("._hidden"), b"junk").unwrap();
    fs::write(src.join("game_manifest.json"), br#"{"id":"g"}"#).unwrap();

    let zp = tmp.join("out.zip");
    archive::create_game_zip(&src, &zp, &|_, _, _| {}).unwrap();
    let ext = tmp.join("extracted");
    let stats = archive::extract_zip_utf8_nfc(&zp, &ext, None).unwrap();
    assert_eq!(stats.files_extracted, 1);
    assert!(ext.join("game_manifest.json").is_file());
    assert!(!ext.join(".DS_Store").exists());
    let _ = fs::remove_dir_all(&tmp);
}

#[test]
fn vdf_parse_text_acf_and_comments() {
    let raw = "// comment\n\"AppState\"\n{\n\t\"appid\"\t\t\"2379780\"\n\t\"name\"\t\t\"Balatro\\nDeluxe\"\n}\n";
    let map = vdf::parse_vdf(raw);
    let st = map.get("AppState").and_then(|v| v.as_map()).unwrap();
    assert_eq!(st.get("appid").and_then(|v| v.as_str()), Some("2379780"));
    assert_eq!(st.get("name").and_then(|v| v.as_str()), Some("Balatro\nDeluxe"));
}

#[test]
fn vdf_parse_appinfo_v28_oslist_and_osarch() {
    let mut kv = Vec::new();
    kv.push(0x00);
    kv.extend_from_slice(b"common\0");
    kv.push(0x01);
    kv.extend_from_slice(b"oslist\0");
    kv.extend_from_slice(b"windows,macos\0");
    kv.push(0x01);
    kv.extend_from_slice(b"osarch\0");
    kv.extend_from_slice(b"64\0");
    kv.push(0x08);
    kv.push(0x08);

    let mut body = vec![0u8; 60];
    body.extend_from_slice(&kv);

    let mut blob = Vec::new();
    blob.extend_from_slice(&0x07564428u32.to_le_bytes()); // v28
    blob.extend_from_slice(&1u32.to_le_bytes()); // universe
    blob.extend_from_slice(&2379780u32.to_le_bytes());
    blob.extend_from_slice(&(body.len() as u32).to_le_bytes());
    blob.extend_from_slice(&body);
    blob.extend_from_slice(&0u32.to_le_bytes());

    let res = vdf::parse_appinfo_platforms_bytes(&blob);
    let info = res.get("2379780").unwrap();
    assert_eq!(info.oslist, "windows,macos");
    assert_eq!(info.osarch, "64");
}

#[test]
fn vdf_parse_appinfo_v29_string_table_oslist_and_osarch() {
    let mut kv = Vec::new();
    kv.push(0x00);
    kv.extend_from_slice(&0u32.to_le_bytes()); // "common"
    kv.push(0x01);
    kv.extend_from_slice(&1u32.to_le_bytes()); // "oslist"
    kv.extend_from_slice(b"macos\0");
    kv.push(0x01);
    kv.extend_from_slice(&2u32.to_le_bytes()); // "osarch"
    kv.extend_from_slice(b"arm64\0");
    kv.push(0x08);
    kv.push(0x08);

    let mut body = vec![0u8; 60];
    body.extend_from_slice(&kv);

    let mut entries = Vec::new();
    entries.extend_from_slice(&1145360u32.to_le_bytes());
    entries.extend_from_slice(&(body.len() as u32).to_le_bytes());
    entries.extend_from_slice(&body);
    entries.extend_from_slice(&0u32.to_le_bytes());

    let str_table_off = 16 + entries.len();
    let mut blob = Vec::new();
    blob.extend_from_slice(&0x07564429u32.to_le_bytes()); // v29
    blob.extend_from_slice(&1u32.to_le_bytes());
    blob.extend_from_slice(&(str_table_off as i64).to_le_bytes());
    blob.extend_from_slice(&entries);
    blob.extend_from_slice(&3u32.to_le_bytes());
    blob.extend_from_slice(b"common\0oslist\0osarch\0");

    let res = vdf::parse_appinfo_platforms_bytes(&blob);
    let info = res.get("1145360").unwrap();
    assert_eq!(info.oslist, "macos");
    assert_eq!(info.osarch, "arm64");
}

#[test]
fn vdf_parse_truncated_appinfo_never_panics() {
    assert!(vdf::parse_appinfo_platforms_bytes(&[]).is_empty());
    assert!(vdf::parse_appinfo_platforms_bytes(&[0x29, 0x44, 0x56, 0x07, 0, 0, 0, 0, 0xFF, 0, 0, 0, 0, 0, 0, 0]).is_empty());
}

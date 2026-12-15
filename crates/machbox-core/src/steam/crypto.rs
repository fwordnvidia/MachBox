//! Pure-Rust Steam Depot Chunk encryption/decryption, decompression, and Adler-32 verification.

use std::io::{Cursor, Read, Write};

use aes::cipher::block_padding::Pkcs7;
use aes::cipher::{BlockDecrypt, BlockDecryptMut, BlockEncrypt, BlockEncryptMut, KeyInit, KeyIvInit};
use base64::Engine as _;
use crc32fast::Hasher as Crc32Hasher;
use ruzstd::decoding::StreamingDecoder;
use zip::write::SimpleFileOptions;
use zip::{CompressionMethod, ZipArchive, ZipWriter};

use super::SteamError;

type Aes256EcbEnc = aes::Aes256Enc;
type Aes256EcbDec = aes::Aes256Dec;
type Aes256CbcEnc = cbc::Encryptor<aes::Aes256>;
type Aes256CbcDec = cbc::Decryptor<aes::Aes256>;

/// Valve's Depot Chunk Adler-32 (`CryptoHelper.AdlerHash`): starts with `a = 0, b = 0` mod 65521.
pub fn steam_adler32(data: &[u8]) -> u32 {
    const MOD_ADLER: u32 = 65521;
    let mut a: u32 = 0;
    let mut b: u32 = 0;
    for chunk in data.chunks(5552) {
        for &byte in chunk {
            a += byte as u32;
            b += a;
        }
        a %= MOD_ADLER;
        b %= MOD_ADLER;
    }
    (b << 16) | a
}

/// Standard RFC 1950 Adler-32 wrapper via `adler2` (used for zlib compatibility checks).
pub fn standard_adler32(data: &[u8]) -> u32 {
    adler2::adler32_slice(data)
}

/// Decrypts Steam's depot cipher payload:
/// first 16 bytes AES-256-ECB decrypted into CBC IV, remaining bytes AES-256-CBC + PKCS7 decrypted.
pub fn symmetric_decrypt_depot_chunk(
    encrypted: &[u8],
    depot_key: &[u8; 32],
) -> Result<Vec<u8>, SteamError> {
    if encrypted.len() < 32 || (encrypted.len() - 16) % 16 != 0 {
        return Err(SteamError::Crypto(format!(
            "invalid encrypted chunk length {}",
            encrypted.len()
        )));
    }
    let ecb_dec = Aes256EcbDec::new_from_slice(depot_key)
        .map_err(|e| SteamError::Crypto(format!("aes-ecb init: {e}")))?;
    let mut iv_block = aes::Block::clone_from_slice(&encrypted[0..16]);
    ecb_dec.decrypt_block(&mut iv_block);
    let iv: [u8; 16] = iv_block.into();

    let mut buf = encrypted[16..].to_vec();
    let cbc_dec = Aes256CbcDec::new_from_slices(depot_key, &iv)
        .map_err(|e| SteamError::Crypto(format!("aes-cbc init: {e}")))?;
    let plain = cbc_dec
        .decrypt_padded_mut::<Pkcs7>(&mut buf)
        .map_err(|e| SteamError::Crypto(format!("aes-cbc pkcs7 decrypt failed: {e}")))?;
    Ok(plain.to_vec())
}

/// Encrypts a depot chunk/filename using Valve's AES-256-ECB(IV) + AES-256-CBC(PKCS7) scheme.
pub fn symmetric_encrypt_depot_chunk(
    plain: &[u8],
    depot_key: &[u8; 32],
    iv: &[u8; 16],
) -> Result<Vec<u8>, SteamError> {
    let ecb_enc = Aes256EcbEnc::new_from_slice(depot_key)
        .map_err(|e| SteamError::Crypto(format!("aes-ecb enc init: {e}")))?;
    let mut enc_iv = aes::Block::clone_from_slice(iv);
    ecb_enc.encrypt_block(&mut enc_iv);

    let pad_len = 16 - (plain.len() % 16);
    let mut buf = Vec::with_capacity(16 + plain.len() + pad_len);
    buf.extend_from_slice(&enc_iv);
    let msg_start = buf.len();
    buf.resize(msg_start + plain.len() + pad_len, 0);
    buf[msg_start..msg_start + plain.len()].copy_from_slice(plain);

    let cbc_enc = Aes256CbcEnc::new_from_slices(depot_key, iv)
        .map_err(|e| SteamError::Crypto(format!("aes-cbc enc init: {e}")))?;
    let cipher_slice = cbc_enc
        .encrypt_padded_mut::<Pkcs7>(&mut buf[msg_start..], plain.len())
        .map_err(|e| SteamError::Crypto(format!("aes-cbc pkcs7 encrypt failed: {e}")))?;
    let total_len = msg_start + cipher_slice.len();
    buf.truncate(total_len);
    Ok(buf)
}

/// Decrypts a Base64-encoded encrypted manifest filename using the 32-byte depot key.
pub fn decrypt_manifest_filename(
    encrypted_b64: &str,
    depot_key: &[u8; 32],
) -> Result<String, SteamError> {
    let cleaned: String = encrypted_b64
        .chars()
        .filter(|c| !c.is_ascii_whitespace())
        .collect();
    let cipher = base64::engine::general_purpose::STANDARD
        .decode(&cleaned)
        .map_err(|e| SteamError::Crypto(format!("base64 filename decode failed: {e}")))?;
    let mut plain = symmetric_decrypt_depot_chunk(&cipher, depot_key)?;
    while plain.last() == Some(&0) {
        plain.pop();
    }
    String::from_utf8(plain)
        .map_err(|e| SteamError::Crypto(format!("decrypted filename is not valid UTF-8: {e}")))
}

/// Encrypts a manifest filename into Base64 AES-ECB/CBC ciphertext (for tests/fixtures).
pub fn encrypt_manifest_filename(
    filename: &str,
    depot_key: &[u8; 32],
    iv: &[u8; 16],
) -> Result<String, SteamError> {
    let cipher = symmetric_encrypt_depot_chunk(filename.as_bytes(), depot_key, iv)?;
    Ok(base64::engine::general_purpose::STANDARD.encode(cipher))
}

/// Compresses bytes using Steam's VZip (`VZ` + LZMA + `zv` footer) format.
pub fn compress_vzip(raw: &[u8]) -> Result<Vec<u8>, SteamError> {
    let mut crc_h = Crc32Hasher::new();
    crc_h.update(raw);
    let crc = crc_h.finalize();

    let mut lzma_out = Vec::new();
    let mut cursor = Cursor::new(raw);
    lzma_rs::lzma_compress(&mut cursor, &mut lzma_out)
        .map_err(|e| SteamError::Crypto(format!("vzip lzma compress failed: {e}")))?;
    // Standard lzma_compress writes 5B props + 8B unpacked_size + compressed payload.
    if lzma_out.len() < 13 {
        return Err(SteamError::Crypto("unexpected lzma stream length".to_string()));
    }
    let props = &lzma_out[0..5];
    let payload = &lzma_out[13..];

    let mut out = Vec::with_capacity(7 + 5 + payload.len() + 10);
    out.extend_from_slice(b"VZ");
    out.push(b'a');
    out.extend_from_slice(&crc.to_le_bytes());
    out.extend_from_slice(props);
    out.extend_from_slice(payload);
    out.extend_from_slice(&crc.to_le_bytes());
    out.extend_from_slice(&(raw.len() as u32).to_le_bytes());
    out.extend_from_slice(b"zv");
    Ok(out)
}

/// Compresses bytes using Steam's `VSZa` Zstd container with a valid uncompressed-raw Zstd frame.
///
/// This produces 100% spec-compliant Zstd frames readable by `ruzstd` without needing C `zstd-sys`.
pub fn compress_vsza_raw_zstd(raw: &[u8]) -> Result<Vec<u8>, SteamError> {
    let mut crc_h = Crc32Hasher::new();
    crc_h.update(raw);
    let crc = crc_h.finalize();

    // Build minimal Zstd frame:
    // Magic 0xFD2FB528 (LE), Frame_Header_Descriptor = 0x20 (Single_Segment_Flag=1, FCS_Field_Size=0 -> 1B FCS? Wait:
    // With Single_Segment=1 & FCS_Field_Size=0, FCS is 1 byte (max 255). With FCS_Field_Size=2 (bits 7..6 = 0b10 -> 0xA0),
    // FCS is 4 bytes (u32 LE) and Window_Descriptor is omitted because Single_Segment=1).
    let mut zstd_frame = Vec::with_capacity(9 + raw.len() + (raw.len() / 128_000 + 1) * 3);
    zstd_frame.extend_from_slice(&0xFD2FB528u32.to_le_bytes());
    zstd_frame.push(0xA0); // Single_Segment=1, FCS=4 bytes, Content_Checksum=0
    zstd_frame.extend_from_slice(&(raw.len() as u32).to_le_bytes());

    const MAX_RAW_BLOCK: usize = 128 * 1024 - 1;
    if raw.is_empty() {
        // Last_Block=1, Block_Type=0 (Raw), Block_Size=0 -> header = 1
        let hdr: u32 = 1;
        zstd_frame.extend_from_slice(&hdr.to_le_bytes()[0..3]);
    } else {
        let mut off = 0usize;
        while off < raw.len() {
            let end = (off + MAX_RAW_BLOCK).min(raw.len());
            let chunk = &raw[off..end];
            let is_last = end == raw.len();
            let hdr: u32 = (if is_last { 1 } else { 0 }) | (0 << 1) | ((chunk.len() as u32) << 3);
            zstd_frame.extend_from_slice(&hdr.to_le_bytes()[0..3]);
            zstd_frame.extend_from_slice(chunk);
            off = end;
        }
    }

    let mut out = Vec::with_capacity(8 + zstd_frame.len() + 15);
    out.extend_from_slice(b"VSZa");
    out.extend_from_slice(&crc.to_le_bytes());
    out.extend_from_slice(&zstd_frame);
    out.extend_from_slice(&crc.to_le_bytes());
    out.extend_from_slice(&(raw.len() as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(b"zsv");
    Ok(out)
}

/// Compresses bytes using a single-entry PKZip container (`PK\x03\x04`).
pub fn compress_pkzip(raw: &[u8]) -> Result<Vec<u8>, SteamError> {
    let mut buf = Cursor::new(Vec::new());
    {
        let mut zw = ZipWriter::new(&mut buf);
        zw.start_file(
            "z",
            SimpleFileOptions::default().compression_method(CompressionMethod::Deflated),
        )
        .map_err(|e| SteamError::Crypto(format!("zip write start: {e}")))?;
        zw.write_all(raw)
            .map_err(|e| SteamError::Crypto(format!("zip write payload: {e}")))?;
        zw.finish()
            .map_err(|e| SteamError::Crypto(format!("zip finish: {e}")))?;
    }
    Ok(buf.into_inner())
}

fn decompress_vzip(buf: &[u8]) -> Result<Vec<u8>, SteamError> {
    // Format: "VZ" + 1B version ('a') + 4B timestamp/crc + 5B LZMA props + payload + [4B crc + 4B len + "zv"]
    if buf.len() < 22 || &buf[0..2] != b"VZ" || &buf[buf.len() - 2..] != b"zv" {
        return Err(SteamError::Crypto("invalid VZip header/footer".to_string()));
    }
    let footer_start = buf.len() - 10;
    let expected_crc = u32::from_le_bytes(buf[footer_start..footer_start + 4].try_into().unwrap());
    let expected_size =
        u32::from_le_bytes(buf[footer_start + 4..footer_start + 8].try_into().unwrap());
    let props = &buf[7..12];
    let payload = &buf[12..footer_start];

    // Reconstruct standard 13-byte LZMA header for lzma_rs
    let mut lzma_stream = Vec::with_capacity(13 + payload.len());
    lzma_stream.extend_from_slice(props);
    lzma_stream.extend_from_slice(&(expected_size as u64).to_le_bytes());
    lzma_stream.extend_from_slice(payload);

    let mut out = Vec::with_capacity(expected_size as usize);
    let mut reader = Cursor::new(lzma_stream);
    lzma_rs::lzma_decompress(&mut reader, &mut out)
        .map_err(|e| SteamError::Crypto(format!("VZip LZMA decompress failed: {e}")))?;

    if out.len() != expected_size as usize {
        return Err(SteamError::Crypto(format!(
            "VZip size mismatch: got {}, expected {}",
            out.len(),
            expected_size
        )));
    }
    let mut crc_h = Crc32Hasher::new();
    crc_h.update(&out);
    if crc_h.finalize() != expected_crc {
        return Err(SteamError::Crypto("VZip CRC32 mismatch".to_string()));
    }
    Ok(out)
}

fn decompress_vsza(buf: &[u8]) -> Result<Vec<u8>, SteamError> {
    // Format: "VSZa" + 4B crc + zstd_frame + [4B crc + 4B decomp_len + 4B unknown + "zsv"]
    if buf.len() < 23 || &buf[0..4] != b"VSZa" || &buf[buf.len() - 3..] != b"zsv" {
        return Err(SteamError::Crypto("invalid VSZa Zstd header/footer".to_string()));
    }
    let footer_start = buf.len() - 15;
    let expected_crc = u32::from_le_bytes(buf[footer_start..footer_start + 4].try_into().unwrap());
    let expected_size =
        u32::from_le_bytes(buf[footer_start + 4..footer_start + 8].try_into().unwrap());
    let zstd_payload = &buf[8..footer_start];

    let mut dec = StreamingDecoder::new(Cursor::new(zstd_payload))
        .map_err(|e| SteamError::Crypto(format!("VSZa zstd init failed: {e}")))?;
    let mut out = Vec::with_capacity(expected_size as usize);
    dec.read_to_end(&mut out)
        .map_err(|e| SteamError::Crypto(format!("VSZa zstd decompress failed: {e}")))?;

    if out.len() != expected_size as usize {
        return Err(SteamError::Crypto(format!(
            "VSZa size mismatch: got {}, expected {}",
            out.len(),
            expected_size
        )));
    }
    let mut crc_h = Crc32Hasher::new();
    crc_h.update(&out);
    if crc_h.finalize() != expected_crc {
        return Err(SteamError::Crypto("VSZa CRC32 mismatch".to_string()));
    }
    Ok(out)
}

fn decompress_pkzip(buf: &[u8]) -> Result<Vec<u8>, SteamError> {
    let mut arch = ZipArchive::new(Cursor::new(buf))
        .map_err(|e| SteamError::Crypto(format!("PKZip open failed: {e}")))?;
    if arch.is_empty() {
        return Err(SteamError::Crypto("empty PKZip chunk".to_string()));
    }
    let mut entry = arch
        .by_index(0)
        .map_err(|e| SteamError::Crypto(format!("PKZip entry 0 failed: {e}")))?;
    let mut out = Vec::with_capacity(entry.size() as usize);
    entry
        .read_to_end(&mut out)
        .map_err(|e| SteamError::Crypto(format!("PKZip read failed: {e}")))?;
    Ok(out)
}

/// Decrypts, decompresses (`VZ`, `VSZa`, `PK\x03\x04`, or raw), and verifies uncompressed
/// length + Valve Adler-32 checksum in memory.
pub fn decrypt_decompress_and_verify_chunk(
    encrypted_bytes: &[u8],
    depot_key: &[u8; 32],
    expected_uncompressed_len: u32,
    expected_adler32: u32,
) -> Result<Vec<u8>, SteamError> {
    let compressed = symmetric_decrypt_depot_chunk(encrypted_bytes, depot_key)?;

    let out = if compressed.starts_with(b"VZ") {
        decompress_vzip(&compressed)?
    } else if compressed.starts_with(b"VSZa") {
        decompress_vsza(&compressed)?
    } else if compressed.starts_with(b"PK\x03\x04") {
        decompress_pkzip(&compressed)?
    } else if compressed.len() == expected_uncompressed_len as usize {
        compressed
    } else {
        return Err(SteamError::Crypto(format!(
            "unknown chunk compression magic (len={})",
            compressed.len()
        )));
    };

    if out.len() != expected_uncompressed_len as usize {
        return Err(SteamError::Crypto(format!(
            "uncompressed chunk size mismatch: got {}, expected {}",
            out.len(),
            expected_uncompressed_len
        )));
    }
    let actual_adler = steam_adler32(&out);
    if actual_adler != expected_adler32 {
        return Err(SteamError::Crypto(format!(
            "chunk Adler-32 mismatch: got 0x{actual_adler:08x}, expected 0x{expected_adler32:08x}"
        )));
    }
    Ok(out)
}

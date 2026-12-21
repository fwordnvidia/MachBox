//! SPDX-License-Identifier: MIT OR GPL-3.0-or-later
//!
//! Offline MTLBinaryArchive shader cache bundle packer, unpacker, and integrity
//! verifier for MachBox v0.8.0 desktop companion tooling.
//!
//! Binary layout:
//!   [0..8]                  Magic header: `MBSC\x01\x00\x00\x00`
//!   [8..12]                 manifest_len (u32 little-endian)
//!   [12..12+manifest_len]   UTF-8 JSON `ShaderCacheManifest`
//!   [12+manifest_len..n-32] Concatenated raw archive payload bytes
//!   [n-32..n]               Trailing SHA-256 over bytes [0..n-32]

use std::fmt;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

pub const BUNDLE_MAGIC: [u8; 8] = *b"MBSC\x01\x00\x00\x00";
pub const BUNDLE_FORMAT_VERSION: u32 = 1;
const SHA256_LEN: usize = 32;
const HEADER_LEN: usize = 8 + 4;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct BundleSpec {
    pub engine_build_id: String,
    pub gpu_family: String,
    pub os_version: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExpectedTarget {
    pub engine_build_id: String,
    pub gpu_family: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShaderCacheEntry {
    pub name: String,
    pub offset: u64,
    pub len: u64,
    pub sha256_hex: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShaderCacheManifest {
    pub format_version: u32,
    pub engine_build_id: String,
    pub gpu_family: String,
    pub os_version: String,
    pub entry_count: u32,
    pub entries: Vec<ShaderCacheEntry>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BundleError {
    Truncated,
    InvalidMagic,
    UnsupportedVersion(u32),
    InvalidManifest(String),
    ChecksumMismatch,
    EngineBuildMismatch { expected: String, actual: String },
    GpuFamilyMismatch { expected: String, actual: String },
    EntryCountMismatch { manifest: u32, actual: usize },
    BoundsOutOfRange(String),
    EntryChecksumMismatch(String),
}

impl fmt::Display for BundleError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            BundleError::Truncated => write!(f, "shader cache bundle is truncated"),
            BundleError::InvalidMagic => write!(f, "invalid shader cache bundle magic header"),
            BundleError::UnsupportedVersion(v) => write!(f, "unsupported bundle version: {v}"),
            BundleError::InvalidManifest(e) => write!(f, "invalid manifest JSON: {e}"),
            BundleError::ChecksumMismatch => write!(f, "bundle trailing SHA-256 checksum mismatch"),
            BundleError::EngineBuildMismatch { expected, actual } => {
                write!(f, "engine build mismatch: expected '{expected}', got '{actual}'")
            }
            BundleError::GpuFamilyMismatch { expected, actual } => {
                write!(f, "GPU family mismatch: expected '{expected}', got '{actual}'")
            }
            BundleError::EntryCountMismatch { manifest, actual } => {
                write!(f, "entry count mismatch: manifest={manifest}, actual={actual}")
            }
            BundleError::BoundsOutOfRange(name) => write!(f, "entry '{name}' exceeds payload bounds"),
            BundleError::EntryChecksumMismatch(name) => {
                write!(f, "entry '{name}' SHA-256 checksum mismatch")
            }
        }
    }
}

impl std::error::Error for BundleError {}

fn sha256_bytes(data: &[u8]) -> [u8; SHA256_LEN] {
    let mut hasher = Sha256::new();
    hasher.update(data);
    let out = hasher.finalize();
    let mut arr = [0u8; SHA256_LEN];
    arr.copy_from_slice(&out);
    arr
}

/// Packs named shader archive blobs into a signed-by-checksum `MBSC` bundle.
pub fn pack_bundle(spec: &BundleSpec, entries: &[(&str, &[u8])]) -> Result<Vec<u8>, BundleError> {
    let mut manifest_entries = Vec::with_capacity(entries.len());
    let mut payload = Vec::new();
    for (name, bytes) in entries {
        let offset = payload.len() as u64;
        let len = bytes.len() as u64;
        let digest = hex::encode(sha256_bytes(bytes));
        payload.extend_from_slice(bytes);
        manifest_entries.push(ShaderCacheEntry {
            name: (*name).to_string(),
            offset,
            len,
            sha256_hex: digest,
        });
    }

    let manifest = ShaderCacheManifest {
        format_version: BUNDLE_FORMAT_VERSION,
        engine_build_id: spec.engine_build_id.clone(),
        gpu_family: spec.gpu_family.clone(),
        os_version: spec.os_version.clone(),
        entry_count: manifest_entries.len() as u32,
        entries: manifest_entries,
    };

    let manifest_json =
        serde_json::to_vec(&manifest).map_err(|e| BundleError::InvalidManifest(e.to_string()))?;
    let manifest_len = manifest_json.len() as u32;

    let mut out = Vec::with_capacity(HEADER_LEN + manifest_json.len() + payload.len() + SHA256_LEN);
    out.extend_from_slice(&BUNDLE_MAGIC);
    out.extend_from_slice(&manifest_len.to_le_bytes());
    out.extend_from_slice(&manifest_json);
    out.extend_from_slice(&payload);
    let total_hash = sha256_bytes(&out);
    out.extend_from_slice(&total_hash);
    Ok(out)
}

/// Verifies header magic, trailing SHA-256, manifest integrity, target GPU/build compatibility,
/// and per-entry bounds/hashes. Returns the parsed manifest on success.
pub fn verify_bundle(bundle: &[u8], expected: &ExpectedTarget) -> Result<ShaderCacheManifest, BundleError> {
    let (manifest, _) = unpack_bundle(bundle, expected)?;
    Ok(manifest)
}

/// Verifies and unpacks all named shader cache blobs from an `MBSC` bundle.
pub fn unpack_bundle(
    bundle: &[u8],
    expected: &ExpectedTarget,
) -> Result<(ShaderCacheManifest, Vec<(String, Vec<u8>)>), BundleError> {
    if bundle.len() < HEADER_LEN + SHA256_LEN {
        return Err(BundleError::Truncated);
    }
    if bundle[0..4] != BUNDLE_MAGIC[0..4] {
        return Err(BundleError::InvalidMagic);
    }
    if bundle[4..8] != BUNDLE_MAGIC[4..8] {
        let ver = u32::from_le_bytes([bundle[4], bundle[5], bundle[6], bundle[7]]);
        return Err(BundleError::UnsupportedVersion(ver));
    }

    let body_end = bundle.len() - SHA256_LEN;
    let body = &bundle[..body_end];
    let expected_hash = &bundle[body_end..];
    let actual_hash = sha256_bytes(body);
    if actual_hash.as_slice() != expected_hash {
        return Err(BundleError::ChecksumMismatch);
    }

    let manifest_len = u32::from_le_bytes([bundle[8], bundle[9], bundle[10], bundle[11]]) as usize;
    let manifest_end = HEADER_LEN
        .checked_add(manifest_len)
        .ok_or(BundleError::Truncated)?;
    if manifest_end > body_end {
        return Err(BundleError::Truncated);
    }

    let manifest: ShaderCacheManifest = serde_json::from_slice(&bundle[HEADER_LEN..manifest_end])
        .map_err(|e| BundleError::InvalidManifest(e.to_string()))?;

    if manifest.format_version != BUNDLE_FORMAT_VERSION {
        return Err(BundleError::UnsupportedVersion(manifest.format_version));
    }
    if manifest.engine_build_id != expected.engine_build_id {
        return Err(BundleError::EngineBuildMismatch {
            expected: expected.engine_build_id.clone(),
            actual: manifest.engine_build_id,
        });
    }
    if manifest.gpu_family != expected.gpu_family {
        return Err(BundleError::GpuFamilyMismatch {
            expected: expected.gpu_family.clone(),
            actual: manifest.gpu_family,
        });
    }
    if manifest.entry_count as usize != manifest.entries.len() {
        return Err(BundleError::EntryCountMismatch {
            manifest: manifest.entry_count,
            actual: manifest.entries.len(),
        });
    }

    let payload = &body[manifest_end..];
    let mut unpacked = Vec::with_capacity(manifest.entries.len());
    for entry in &manifest.entries {
        let start = entry.offset as usize;
        let end = start
            .checked_add(entry.len as usize)
            .ok_or_else(|| BundleError::BoundsOutOfRange(entry.name.clone()))?;
        if end > payload.len() {
            return Err(BundleError::BoundsOutOfRange(entry.name.clone()));
        }
        let slice = &payload[start..end];
        let digest = hex::encode(sha256_bytes(slice));
        if digest != entry.sha256_hex {
            return Err(BundleError::EntryChecksumMismatch(entry.name.clone()));
        }
        unpacked.push((entry.name.clone(), slice.to_vec()));
    }

    Ok((manifest, unpacked))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_spec() -> BundleSpec {
        BundleSpec {
            engine_build_id: "v0.7.0-bbe3a66".into(),
            gpu_family: "apple9".into(),
            os_version: "27.0".into(),
        }
    }

    fn sample_target() -> ExpectedTarget {
        ExpectedTarget {
            engine_build_id: "v0.7.0-bbe3a66".into(),
            gpu_family: "apple9".into(),
        }
    }

    #[test]
    fn roundtrip_pack_and_unpack() {
        let entries = vec![
            ("pso_graphics.binaryarchive", b"METAL_ARCHIVE_GFX_01".as_slice()),
            ("pso_compute.binaryarchive", b"METAL_ARCHIVE_CS_02".as_slice()),
        ];
        let blob = pack_bundle(&sample_spec(), &entries).unwrap();
        let (manifest, unpacked) = unpack_bundle(&blob, &sample_target()).unwrap();
        assert_eq!(manifest.entry_count, 2);
        assert_eq!(manifest.gpu_family, "apple9");
        assert_eq!(unpacked.len(), 2);
        assert_eq!(unpacked[0].0, "pso_graphics.binaryarchive");
        assert_eq!(unpacked[0].1, b"METAL_ARCHIVE_GFX_01");
        assert_eq!(unpacked[1].1, b"METAL_ARCHIVE_CS_02");
    }

    #[test]
    fn rejects_engine_build_mismatch() {
        let blob = pack_bundle(&sample_spec(), &[("a", b"123")]).unwrap();
        let bad = ExpectedTarget {
            engine_build_id: "v0.6.0-old".into(),
            gpu_family: "apple9".into(),
        };
        assert_eq!(
            verify_bundle(&blob, &bad),
            Err(BundleError::EngineBuildMismatch {
                expected: "v0.6.0-old".into(),
                actual: "v0.7.0-bbe3a66".into(),
            })
        );
    }

    #[test]
    fn rejects_gpu_family_mismatch() {
        let blob = pack_bundle(&sample_spec(), &[("a", b"123")]).unwrap();
        let bad = ExpectedTarget {
            engine_build_id: "v0.7.0-bbe3a66".into(),
            gpu_family: "apple8".into(),
        };
        assert_eq!(
            verify_bundle(&blob, &bad),
            Err(BundleError::GpuFamilyMismatch {
                expected: "apple8".into(),
                actual: "apple9".into(),
            })
        );
    }

    #[test]
    fn rejects_tampered_payload_byte() {
        let mut blob = pack_bundle(&sample_spec(), &[("a", b"PAYLOAD_DATA")]).unwrap();
        let mid = blob.len() - SHA256_LEN - 2;
        blob[mid] ^= 0xFF;
        assert_eq!(verify_bundle(&blob, &sample_target()), Err(BundleError::ChecksumMismatch));
    }

    #[test]
    fn rejects_tampered_entry_hash_with_resigned_footer() {
        let mut blob = pack_bundle(&sample_spec(), &[("a", b"PAYLOAD_DATA")]).unwrap();
        let body_end = blob.len() - SHA256_LEN;
        blob[body_end - 1] ^= 0x01;
        let new_hash = sha256_bytes(&blob[..body_end]);
        blob[body_end..].copy_from_slice(&new_hash);
        assert_eq!(
            verify_bundle(&blob, &sample_target()),
            Err(BundleError::EntryChecksumMismatch("a".into()))
        );
    }

    #[test]
    fn rejects_truncated_and_bad_magic() {
        assert_eq!(verify_bundle(&[0u8; 10], &sample_target()), Err(BundleError::Truncated));
        let mut bad_magic = pack_bundle(&sample_spec(), &[("a", b"x")]).unwrap();
        bad_magic[0..4].copy_from_slice(b"XXXX");
        assert_eq!(verify_bundle(&bad_magic, &sample_target()), Err(BundleError::InvalidMagic));
    }
}

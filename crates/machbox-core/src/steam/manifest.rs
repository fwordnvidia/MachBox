//! Depot Manifest binary parser/serializer and PICS appinfo depot VDF extractor.

use std::io::{Cursor, Read};

use serde::{Deserialize, Serialize};
use zip::ZipArchive;

use crate::vdf::{parse_vdf, VdfValue};

use super::crypto::decrypt_manifest_filename;
use super::proto::{
    ContentManifestMetadataProto, ContentManifestPayloadProto, RawChunkData, RawFileMapping,
};
use super::SteamError;

const MANIFEST_PAYLOAD_MAGIC: u32 = 0x71F6_17D0;
const MANIFEST_METADATA_MAGIC: u32 = 0x1F48_12BE;
const MANIFEST_SIGNATURE_MAGIC: u32 = 0x1B81_B817;
const MANIFEST_EOF_MAGIC: u32 = 0x32C4_15AB;

/// Normalized chunk descriptor inside a parsed depot manifest.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManifestChunk {
    pub sha_hex: String,
    pub crc_adler32: u32,
    pub offset: u64,
    pub cb_original: u32,
    pub cb_compressed: u32,
}

/// Normalized file mapping inside a parsed depot manifest.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ManifestFile {
    /// Forward-slash relative path normalized to UTF-8 NFC (not yet sandbox-checked until install).
    pub filename: String,
    pub size: u64,
    pub flags: u32,
    pub is_directory: bool,
    pub is_executable: bool,
    pub is_symlink: bool,
    pub linktarget: String,
    pub chunks: Vec<ManifestChunk>,
}

/// Parsed Steam Depot Manifest.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DepotManifest {
    pub depot_id: u32,
    pub manifest_id: u64,
    pub creation_time: u32,
    pub total_original_bytes: u64,
    pub total_compressed_bytes: u64,
    pub files: Vec<ManifestFile>,
}

fn normalize_manifest_relpath(raw: &str) -> String {
    let mut s = raw.replace('\\', "/");
    while let Some(rest) = s.strip_prefix("./") {
        s = rest.to_string();
    }
    s
}

/// Parses a Steam depot manifest from either a ZIP-wrapped container (`PK\x03\x04`) or
/// raw Valve manifest protobuf chunks (`0x71F617D0` / `0x1F4812BE`).
pub fn parse_depot_manifest(
    raw: &[u8],
    depot_key: Option<&[u8; 32]>,
) -> Result<DepotManifest, SteamError> {
    let inner_vec: Vec<u8>;
    let data: &[u8] = if raw.starts_with(b"PK\x03\x04") {
        let mut arch = ZipArchive::new(Cursor::new(raw))
            .map_err(|e| SteamError::Protocol(format!("manifest zip open: {e}")))?;
        if arch.is_empty() {
            return Err(SteamError::Protocol("empty manifest zip".to_string()));
        }
        let mut f = arch
            .by_index(0)
            .map_err(|e| SteamError::Protocol(format!("manifest zip entry: {e}")))?;
        let mut tmp = Vec::with_capacity(f.size() as usize);
        f.read_to_end(&mut tmp)
            .map_err(|e| SteamError::Protocol(format!("manifest zip read: {e}")))?;
        inner_vec = tmp;
        &inner_vec
    } else {
        raw
    };

    let mut pos = 0usize;
    let mut payload: Option<ContentManifestPayloadProto> = None;
    let mut metadata: Option<ContentManifestMetadataProto> = None;

    while pos + 4 <= data.len() {
        let magic = u32::from_le_bytes(data[pos..pos + 4].try_into().unwrap());
        pos += 4;
        if magic == MANIFEST_EOF_MAGIC {
            break;
        }
        if pos + 4 > data.len() {
            return Err(SteamError::Protocol("truncated manifest section length".to_string()));
        }
        let len = u32::from_le_bytes(data[pos..pos + 4].try_into().unwrap()) as usize;
        pos += 4;
        if pos.saturating_add(len) > data.len() {
            return Err(SteamError::Protocol("truncated manifest section body".to_string()));
        }
        let section = &data[pos..pos + len];
        pos += len;

        match magic {
            MANIFEST_PAYLOAD_MAGIC => {
                payload = Some(ContentManifestPayloadProto::decode(section)?);
            }
            MANIFEST_METADATA_MAGIC => {
                metadata = Some(ContentManifestMetadataProto::decode(section)?);
            }
            MANIFEST_SIGNATURE_MAGIC => {}
            other => {
                return Err(SteamError::Protocol(format!(
                    "unexpected depot manifest magic 0x{other:08x}"
                )));
            }
        }
    }

    let payload = payload.ok_or_else(|| {
        SteamError::Protocol("depot manifest missing payload section".to_string())
    })?;
    let meta = metadata.unwrap_or_default();

    let mut files = Vec::with_capacity(payload.mappings.len());
    for m in payload.mappings {
        let raw_name = if meta.filenames_encrypted {
            let key = depot_key.ok_or_else(|| {
                SteamError::Crypto("manifest filenames are encrypted but depot_key is missing".to_string())
            })?;
            decrypt_manifest_filename(&m.filename, key)?
        } else {
            m.filename
        };
        let filename = normalize_manifest_relpath(&raw_name);
        let is_directory = (m.flags & 0x40) != 0; // EDepotFileFlag::Directory (64)
        let is_executable = (m.flags & 0x100) != 0; // EDepotFileFlag::Executable (256)
        let is_symlink = (m.flags & 0x80) != 0 || !m.linktarget.is_empty();
        let linktarget_raw = if meta.filenames_encrypted && !m.linktarget.is_empty() {
            depot_key
                .and_then(|key| decrypt_manifest_filename(&m.linktarget, key).ok())
                .unwrap_or(m.linktarget)
        } else {
            m.linktarget
        };
        let chunks = m
            .chunks
            .into_iter()
            .map(|c| ManifestChunk {
                sha_hex: c.sha_hex(),
                crc_adler32: c.crc,
                offset: c.offset,
                cb_original: c.cb_original,
                cb_compressed: c.cb_compressed,
            })
            .collect();
        files.push(ManifestFile {
            filename,
            size: m.size,
            flags: m.flags,
            is_directory,
            is_executable,
            is_symlink,
            linktarget: normalize_manifest_relpath(&linktarget_raw),
            chunks,
        });
    }

    Ok(DepotManifest {
        depot_id: meta.depot_id,
        manifest_id: meta.gid_manifest,
        creation_time: meta.creation_time,
        total_original_bytes: meta.cb_disk_original,
        total_compressed_bytes: meta.cb_disk_compressed,
        files,
    })
}

/// Serializes a `DepotManifest` back into Valve's binary manifest format (optionally encrypting filenames).
pub fn serialize_depot_manifest(
    manifest: &DepotManifest,
    encrypt_with_key: Option<&[u8; 32]>,
    iv: &[u8; 16],
) -> Result<Vec<u8>, SteamError> {
    let mut mappings = Vec::with_capacity(manifest.files.len());
    let mut total_orig = 0u64;
    let mut total_comp = 0u64;
    let mut chunk_count = 0u32;

    for f in &manifest.files {
        let filename = if let Some(key) = encrypt_with_key {
            super::crypto::encrypt_manifest_filename(&f.filename, key, iv)?
        } else {
            f.filename.clone()
        };
        let mut raw_chunks = Vec::with_capacity(f.chunks.len());
        for c in &f.chunks {
            let sha_bytes = hex::decode(&c.sha_hex)
                .map_err(|e| SteamError::Protocol(format!("invalid chunk hex {}: {e}", c.sha_hex)))?;
            if sha_bytes.len() != 20 {
                return Err(SteamError::Protocol("chunk sha must be 20 bytes".to_string()));
            }
            let mut sha = [0u8; 20];
            sha.copy_from_slice(&sha_bytes);
            total_orig += c.cb_original as u64;
            total_comp += c.cb_compressed as u64;
            chunk_count += 1;
            raw_chunks.push(RawChunkData {
                sha,
                crc: c.crc_adler32,
                offset: c.offset,
                cb_original: c.cb_original,
                cb_compressed: c.cb_compressed,
            });
        }
        mappings.push(RawFileMapping {
            filename,
            size: f.size,
            flags: f.flags,
            sha_filename: Vec::new(),
            sha_content: Vec::new(),
            chunks: raw_chunks,
            linktarget: f.linktarget.clone(),
        });
    }

    let payload_bytes = ContentManifestPayloadProto { mappings }.encode();
    let meta_bytes = ContentManifestMetadataProto {
        depot_id: manifest.depot_id,
        gid_manifest: manifest.manifest_id,
        creation_time: manifest.creation_time,
        filenames_encrypted: encrypt_with_key.is_some(),
        cb_disk_original: if manifest.total_original_bytes > 0 {
            manifest.total_original_bytes
        } else {
            total_orig
        },
        cb_disk_compressed: if manifest.total_compressed_bytes > 0 {
            manifest.total_compressed_bytes
        } else {
            total_comp
        },
        unique_chunks: chunk_count,
        crc_encrypted: 0,
        crc_clear: 0,
    }
    .encode();

    let mut out = Vec::with_capacity(20 + payload_bytes.len() + meta_bytes.len());
    out.extend_from_slice(&MANIFEST_PAYLOAD_MAGIC.to_le_bytes());
    out.extend_from_slice(&(payload_bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(&payload_bytes);
    out.extend_from_slice(&MANIFEST_METADATA_MAGIC.to_le_bytes());
    out.extend_from_slice(&(meta_bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(&meta_bytes);
    out.extend_from_slice(&MANIFEST_EOF_MAGIC.to_le_bytes());
    Ok(out)
}

/// Depot descriptor extracted from Steam PICS `appinfo` VDF.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PicsDepotInfo {
    pub depot_id: u32,
    pub oslist: Vec<String>,
    pub osarch: Option<String>,
    pub public_manifest_id: Option<u64>,
    pub public_size_bytes: u64,
    pub shared_install: bool,
    pub depot_from_app: Option<u32>,
    #[serde(default)]
    pub dlc_app_id: Option<u32>,
    #[serde(default)]
    pub language: Option<String>,
}

/// Launch entry extracted from PICS `config.launch`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PicsLaunchEntry {
    pub executable: String,
    pub oslist: Vec<String>,
    #[serde(default)]
    pub workingdir: String,
    #[serde(default)]
    pub arguments: String,
    #[serde(default)]
    pub osarch: Option<String>,
    #[serde(default)]
    pub launch_type: String,
}

/// One `ufs.savefiles.<n>` entry from PICS `appinfo`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UfsSaveFileRule {
    pub root: String,
    pub path: String,
    #[serde(default)]
    pub pattern: String,
    #[serde(default)]
    pub recursive: bool,
    #[serde(default)]
    pub platforms: Vec<String>,
}

/// One `ufs.rootoverrides.<n>.pathtransforms.<m>` rule.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UfsPathTransform {
    pub find: String,
    pub replace: String,
}

/// One `ufs.rootoverrides.<n>` entry from PICS `appinfo`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UfsRootOverride {
    pub root: String,
    pub os: String,
    #[serde(default)]
    pub oscompare: String,
    #[serde(default)]
    pub useinstead: String,
    #[serde(default)]
    pub addpath: String,
    #[serde(default)]
    pub pathtransforms: Vec<UfsPathTransform>,
}

/// Structured PICS `ufs` metadata for Steam Cloud save path mapping.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PicsUfsInfo {
    #[serde(default)]
    pub quota: u64,
    #[serde(default)]
    pub maxnumfiles: u32,
    #[serde(default)]
    pub savefiles: Vec<UfsSaveFileRule>,
    #[serde(default)]
    pub rootoverrides: Vec<UfsRootOverride>,
}

/// Structured PICS `appinfo` subset required for install planning.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct PicsAppInfo {
    pub app_id: u32,
    pub name: String,
    /// PICS `common.type` (e.g. `Game`, `Application`, `DLC`, `Music`), empty if absent.
    #[serde(default)]
    pub app_type: String,
    /// True for VR titles (`openvrsupport` / `vrhmd_only` / `vrhmd` / `openxr` / `openvr`).
    #[serde(default)]
    pub is_vr: bool,
    /// True when `common.workshop_visible` is enabled.
    #[serde(default)]
    pub workshop_visible: bool,
    /// Parsed `ufs` Auto-Cloud rules and root overrides.
    #[serde(default)]
    pub ufs: PicsUfsInfo,
    pub depots: Vec<PicsDepotInfo>,
    pub launches: Vec<PicsLaunchEntry>,
}

fn find_key_ci<'a>(map: &'a std::collections::HashMap<String, VdfValue>, key: &str) -> Option<&'a VdfValue> {
    map.get(key).or_else(|| {
        map.iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(key))
            .map(|(_, v)| v)
    })
}

/// Parses Steam PICS `appinfo` text VDF into `PicsAppInfo`.
pub fn parse_pics_appinfo_vdf(app_id: u32, vdf_text: &str) -> PicsAppInfo {
    let parsed = parse_vdf(vdf_text);
    // Support either top-level `"appinfo" { ... }` or direct `common` / `depots` map.
    let root = find_key_ci(&parsed, "appinfo")
        .and_then(|v| v.as_map())
        .unwrap_or(&parsed);

    let name = find_key_ci(root, "common")
        .and_then(|v| v.as_map())
        .and_then(|m| find_key_ci(m, "name"))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string())
        .unwrap_or_else(|| format!("App {app_id}"));
    let common_map = find_key_ci(root, "common").and_then(|v| v.as_map());
    let app_type = common_map
        .and_then(|m| find_key_ci(m, "type"))
        .and_then(|v| v.as_str())
        .map(|s| s.trim().to_string())
        .unwrap_or_default();
    let is_vr = ["openvrsupport", "vrhmd_only", "vrhmd", "openxr", "openvr"]
        .iter()
        .any(|key| {
            common_map
                .and_then(|m| find_key_ci(m, key))
                .map(vdf_flag)
                .unwrap_or(false)
        });

    let mut launches = Vec::new();
    if let Some(cfg) = find_key_ci(root, "config").and_then(|v| v.as_map()) {
        if let Some(launch_map) = find_key_ci(cfg, "launch").and_then(|v| v.as_map()) {
            let mut keys: Vec<_> = launch_map.keys().collect();
            keys.sort_by(|a, b| {
                a.parse::<u32>()
                    .unwrap_or(u32::MAX)
                    .cmp(&b.parse::<u32>().unwrap_or(u32::MAX))
                    .then_with(|| a.cmp(b))
            });
            for k in keys {
                if let Some(entry) = launch_map.get(k).and_then(|v| v.as_map()) {
                    if let Some(exe) = find_key_ci(entry, "executable").and_then(|v| v.as_str()) {
                        let cfg_sub = find_key_ci(entry, "config").and_then(|v| v.as_map());
                        let os_str = cfg_sub
                            .and_then(|cm| find_key_ci(cm, "oslist"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("");
                        let oslist = os_str
                            .split(',')
                            .map(|s| s.trim().to_ascii_lowercase())
                            .filter(|s| !s.is_empty())
                            .collect();
                        let osarch = cfg_sub
                            .and_then(|cm| find_key_ci(cm, "osarch"))
                            .and_then(|v| v.as_str())
                            .map(|s| s.trim().to_ascii_lowercase())
                            .filter(|s| !s.is_empty());
                        let workingdir = find_key_ci(entry, "workingdir")
                            .and_then(|v| v.as_str())
                            .map(normalize_manifest_relpath)
                            .unwrap_or_default();
                        let arguments = find_key_ci(entry, "arguments")
                            .and_then(|v| v.as_str())
                            .map(|s| s.trim().to_string())
                            .unwrap_or_default();
                        let launch_type = find_key_ci(entry, "type")
                            .and_then(|v| v.as_str())
                            .map(|s| s.trim().to_ascii_lowercase())
                            .unwrap_or_default();
                        launches.push(PicsLaunchEntry {
                            executable: normalize_manifest_relpath(exe),
                            oslist,
                            workingdir,
                            arguments,
                            osarch,
                            launch_type,
                        });
                    }
                }
            }
        }
    }

    let mut depots = Vec::new();
    if let Some(depots_map) = find_key_ci(root, "depots").and_then(|v| v.as_map()) {
        for (k, v) in depots_map {
            let Ok(depot_id) = k.parse::<u32>() else {
                continue;
            };
            let Some(dm) = v.as_map() else {
                continue;
            };
            let cfg_map = find_key_ci(dm, "config").and_then(|c| c.as_map());
            let oslist = cfg_map
                .and_then(|cm| find_key_ci(cm, "oslist"))
                .and_then(|s| s.as_str())
                .map(|s| {
                    s.split(',')
                        .map(|item| item.trim().to_ascii_lowercase())
                        .filter(|item| !item.is_empty())
                        .collect()
                })
                .unwrap_or_default();
            let osarch = cfg_map
                .and_then(|cm| find_key_ci(cm, "osarch"))
                .and_then(|s| s.as_str())
                .map(|s| s.trim().to_ascii_lowercase());
            let shared_install = find_key_ci(dm, "sharedinstall")
                .and_then(|s| s.as_str())
                .map(|s| s == "1" || s.eq_ignore_ascii_case("true"))
                .unwrap_or(false);
            let depot_from_app = find_key_ci(dm, "depotfromapp")
                .and_then(|s| s.as_str())
                .and_then(|s| s.parse::<u32>().ok());
            let dlc_app_id = find_key_ci(dm, "dlcappid")
                .or_else(|| cfg_map.and_then(|cm| find_key_ci(cm, "dlcappid")))
                .and_then(|s| s.as_str())
                .and_then(|s| s.parse::<u32>().ok())
                .filter(|&id| id != 0);
            let language = cfg_map
                .and_then(|cm| find_key_ci(cm, "language"))
                .and_then(|s| s.as_str())
                .map(|s| s.trim().to_ascii_lowercase())
                .filter(|s| !s.is_empty());

            let public_map = find_key_ci(dm, "manifests")
                .and_then(|m| m.as_map())
                .and_then(|mm| find_key_ci(mm, "public"))
                .and_then(|p| p.as_map());
            let public_manifest_id = public_map
                .and_then(|pm| find_key_ci(pm, "gid"))
                .and_then(|s| s.as_str())
                .and_then(|s| s.parse::<u64>().ok());
            let public_size_bytes = public_map
                .and_then(|pm| find_key_ci(pm, "size"))
                .and_then(|s| s.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0);

            depots.push(PicsDepotInfo {
                depot_id,
                oslist,
                osarch,
                public_manifest_id,
                public_size_bytes,
                shared_install,
                depot_from_app,
                dlc_app_id,
                language,
            });
        }
    }
    depots.sort_by_key(|d| d.depot_id);

    let workshop_visible = common_map
        .and_then(|m| find_key_ci(m, "workshop_visible"))
        .map(vdf_flag)
        .unwrap_or(false);

    let mut ufs = PicsUfsInfo::default();
    if let Some(ufs_map) = find_key_ci(root, "ufs").and_then(|v| v.as_map()) {
        ufs.quota = find_key_ci(ufs_map, "quota")
            .and_then(|v| v.as_str())
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(0);
        ufs.maxnumfiles = find_key_ci(ufs_map, "maxnumfiles")
            .and_then(|v| v.as_str())
            .and_then(|s| s.trim().parse::<u32>().ok())
            .unwrap_or(0);
        if let Some(sf_map) = find_key_ci(ufs_map, "savefiles").and_then(|v| v.as_map()) {
            let mut keys: Vec<_> = sf_map.keys().collect();
            keys.sort_by_key(|k| (k.parse::<u32>().unwrap_or(u32::MAX), (*k).clone()));
            for k in keys {
                if let Some(entry) = sf_map.get(k).and_then(|v| v.as_map()) {
                    let sf_root = find_key_ci(entry, "root")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let sf_path = find_key_ci(entry, "path")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    if sf_root.is_empty() && sf_path.is_empty() {
                        continue;
                    }
                    let pattern = find_key_ci(entry, "pattern")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let recursive = find_key_ci(entry, "recursive")
                        .map(vdf_flag)
                        .unwrap_or(false);
                    let mut platforms = Vec::new();
                    if let Some(pm) = find_key_ci(entry, "platforms").and_then(|v| v.as_map()) {
                        for pv in pm.values() {
                            if let Some(ps) = pv.as_str() {
                                let t = ps.trim().to_ascii_lowercase();
                                if !t.is_empty() {
                                    platforms.push(t);
                                }
                            }
                        }
                    }
                    ufs.savefiles.push(UfsSaveFileRule {
                        root: sf_root,
                        path: sf_path,
                        pattern,
                        recursive,
                        platforms,
                    });
                }
            }
        }
        if let Some(ro_map) = find_key_ci(ufs_map, "rootoverrides").and_then(|v| v.as_map()) {
            let mut keys: Vec<_> = ro_map.keys().collect();
            keys.sort_by_key(|k| (k.parse::<u32>().unwrap_or(u32::MAX), (*k).clone()));
            for k in keys {
                if let Some(entry) = ro_map.get(k).and_then(|v| v.as_map()) {
                    let ro_root = find_key_ci(entry, "root")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let os = find_key_ci(entry, "os")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let oscompare = find_key_ci(entry, "oscompare")
                        .and_then(|v| v.as_str())
                        .unwrap_or("=")
                        .trim()
                        .to_string();
                    let useinstead = find_key_ci(entry, "useinstead")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let addpath = find_key_ci(entry, "addpath")
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .trim()
                        .to_string();
                    let mut pathtransforms = Vec::new();
                    if let Some(pt_map) = find_key_ci(entry, "pathtransforms").and_then(|v| v.as_map()) {
                        let mut pkeys: Vec<_> = pt_map.keys().collect();
                        pkeys.sort_by_key(|pk| (pk.parse::<u32>().unwrap_or(u32::MAX), (*pk).clone()));
                        for pk in pkeys {
                            if let Some(pt) = pt_map.get(pk).and_then(|v| v.as_map()) {
                                let find = find_key_ci(pt, "find")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                let replace = find_key_ci(pt, "replace")
                                    .and_then(|v| v.as_str())
                                    .unwrap_or("")
                                    .to_string();
                                if !find.is_empty() {
                                    pathtransforms.push(UfsPathTransform { find, replace });
                                }
                            }
                        }
                    }
                    if !ro_root.is_empty() && !os.is_empty() {
                        ufs.rootoverrides.push(UfsRootOverride {
                            root: ro_root,
                            os,
                            oscompare,
                            useinstead,
                            addpath,
                            pathtransforms,
                        });
                    }
                }
            }
        }
    }

    PicsAppInfo {
        app_id,
        name,
        app_type,
        is_vr,
        workshop_visible,
        ufs,
        depots,
        launches,
    }
}

fn vdf_flag(v: &VdfValue) -> bool {
    match v {
        VdfValue::Str(s) => {
            let t = s.trim();
            t == "1" || t.eq_ignore_ascii_case("true") || t.eq_ignore_ascii_case("yes")
        }
        VdfValue::Map(m) => m.values().any(vdf_flag),
    }
}

/// Extracts the AppIDs listed in a PICS package VDF (`package.appids` -> `"0" "123"`).
pub fn parse_pics_package_appids_vdf(vdf_text: &str) -> Vec<u32> {
    let parsed = parse_vdf(vdf_text);
    let root = find_key_ci(&parsed, "package")
        .and_then(|v| v.as_map())
        .or_else(|| find_key_ci(&parsed, "packageinfo").and_then(|v| v.as_map()))
        .unwrap_or(&parsed);
    let mut out = Vec::new();
    if let Some(appids) = find_key_ci(root, "appids").and_then(|v| v.as_map()) {
        for v in appids.values() {
            if let Some(s) = v.as_str() {
                if let Ok(id) = s.trim().parse::<u32>() {
                    if id != 0 {
                        out.push(id);
                    }
                }
            }
        }
    }
    out.sort_unstable();
    out.dedup();
    out
}

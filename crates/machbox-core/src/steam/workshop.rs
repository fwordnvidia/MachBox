//! Steam Workshop (`PublishedFile` service) codecs, dual download backend
//! (`hcontent_file` depot manifest & legacy `file_url` ZIP/file), Valve
//! `appworkshop_<appid>.acf` record, lossless `machbox_workshop_manifest.json`,
//! and `BOOT_MODE_ARM` symlink helper.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::archive::extract_zip_utf8_nfc;

use super::proto::{ProtoReader, ProtoWriter};
use super::SteamError;

/// Browse / query sort mode matching Steam's `EPublishedFileQueryType`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorkshopQueryOrder {
    Trend,
    Subscribed,
    Recent,
    Search,
}

impl WorkshopQueryOrder {
    pub fn query_type(self) -> u32 {
        match self {
            WorkshopQueryOrder::Trend => 3,
            WorkshopQueryOrder::Subscribed => 9,
            WorkshopQueryOrder::Recent => 1,
            WorkshopQueryOrder::Search => 12,
        }
    }

    pub fn from_str_lossy(s: &str) -> Self {
        match s.trim().to_ascii_lowercase().as_str() {
            "subscribed" | "popular" | "most_subscribed" => WorkshopQueryOrder::Subscribed,
            "recent" | "newest" => WorkshopQueryOrder::Recent,
            "search" | "text" => WorkshopQueryOrder::Search,
            _ => WorkshopQueryOrder::Trend,
        }
    }
}

/// One Steam Workshop item (`PublishedFileDetails`).
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkshopItem {
    pub id: u64,
    pub app_id: u32,
    pub result: u32,
    pub title: String,
    pub summary: String,
    pub preview_url: String,
    pub file_url: String,
    pub file_name: String,
    pub file_size: u64,
    pub hcontent_file: u64,
    pub time_updated: u32,
    pub file_type: u32,
    pub banned: bool,
    pub subscriptions: u32,
}

impl WorkshopItem {
    pub fn is_content(&self) -> bool {
        matches!(self.file_type, 0 | 1 | 15)
    }

    pub fn is_downloadable(&self) -> bool {
        self.result == 1
            && !self.banned
            && self.is_content()
            && (self.hcontent_file != 0 || !self.file_url.is_empty())
    }
}

/// Paged Workshop response.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkshopPage {
    pub total: u32,
    pub items: Vec<WorkshopItem>,
}

// ---------------------------------------------------------------------------
// PublishedFile protobuf codecs
// ---------------------------------------------------------------------------

pub fn encode_get_user_files_req(steam_id: u64, app_id: u32, page: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_fixed64(1, steam_id);
    w.write_uint32_always(2, app_id);
    w.write_uint32_always(4, page.max(1));
    w.write_uint32_always(5, 100);
    w.write_string(6, "mysubscriptions");
    w.write_bool(24, true);
    w.write_bool(32, true);
    w.into_bytes()
}

pub fn encode_query_files_req(
    app_id: u32,
    order: WorkshopQueryOrder,
    search_text: &str,
    page: u32,
) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, order.query_type());
    w.write_uint32_always(2, page.max(1));
    w.write_uint32_always(3, 30);
    w.write_uint32_always(5, app_id);
    if order == WorkshopQueryOrder::Search && !search_text.trim().is_empty() {
        let trimmed: String = search_text.trim().chars().take(200).collect();
        w.write_string(11, &trimmed);
    }
    if order == WorkshopQueryOrder::Trend {
        w.write_uint32_always(14, 7);
    }
    w.write_bool(22, true);
    w.write_bool(37, true);
    w.write_bool(38, true);
    w.into_bytes()
}

pub fn encode_get_details_req(app_id: u32, ids: &[u64]) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    for id in ids.iter().take(100) {
        w.write_fixed64(1, *id);
    }
    w.write_bool(8, true);
    w.write_uint32_always(14, app_id);
    w.write_bool(15, true);
    w.into_bytes()
}

pub fn encode_subscription_req(item_id: u64, app_id: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint64(1, item_id);
    w.write_uint32_always(2, 1); // EUCMListType subscribed
    w.write_int32_always(3, app_id as i32);
    w.write_bool(4, true); // notify_client
    w.into_bytes()
}

pub fn decode_workshop_item(buf: &[u8]) -> Result<WorkshopItem, SteamError> {
    let mut r = ProtoReader::new(buf);
    let mut item = WorkshopItem::default();
    while let Some((field, val)) = r.next_field()? {
        match field {
            1 => item.result = val.as_u32().unwrap_or(0),
            2 => item.id = val.as_u64().unwrap_or(0),
            5 => item.app_id = val.as_u32().unwrap_or(0),
            7 => item.file_name = sanitize_text(&val.as_str().unwrap_or_default(), 260),
            8 => item.file_size = val.as_u64().unwrap_or(0),
            10 => item.file_url = sanitize_text(&val.as_str().unwrap_or_default(), 2048),
            11 => item.preview_url = sanitize_text(&val.as_str().unwrap_or_default(), 2048),
            14 => item.hcontent_file = val.as_u64().unwrap_or(0),
            16 => item.title = sanitize_text(&val.as_str().unwrap_or_default(), 200),
            18 => item.summary = sanitize_text(&val.as_str().unwrap_or_default(), 600),
            20 => item.time_updated = val.as_u32().unwrap_or(0),
            28 => item.banned = val.as_bool().unwrap_or(false),
            34 => item.file_type = val.as_u32().unwrap_or(0),
            36 => item.subscriptions = val.as_u32().unwrap_or(0),
            _ => {}
        }
    }
    if item.title.is_empty() && item.id != 0 {
        item.title = format!("Item {}", item.id);
    }
    Ok(item)
}

pub fn decode_workshop_page(
    data: &[u8],
    items_field: u32,
    total_field: Option<u32>,
) -> Result<WorkshopPage, SteamError> {
    let mut r = ProtoReader::new(data);
    let mut page = WorkshopPage::default();
    while let Some((field, val)) = r.next_field()? {
        if field == items_field {
            if let Some(sub) = val.as_bytes() {
                let item = decode_workshop_item(sub)?;
                if item.id != 0 && page.items.len() < 1000 {
                    page.items.push(item);
                }
            }
        } else if Some(field) == total_field {
            page.total = val.as_u32().unwrap_or(0).min(1_000_000);
        }
    }
    Ok(page)
}

fn sanitize_text(s: &str, max_chars: usize) -> String {
    s.replace("\r\n", "\n")
        .trim()
        .chars()
        .filter(|&c| c >= ' ' || c == '\n')
        .take(max_chars)
        .collect()
}

// ---------------------------------------------------------------------------
// Valve `appworkshop_<appid>.acf` record
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkshopAcfEntry {
    pub installed: bool,
    pub size: u64,
    pub time_updated: u32,
    pub manifest: u64,
    pub time_touched: u32,
    pub subscribed_by: u32,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkshopAcfRecord {
    pub app_id: u32,
    pub entries: BTreeMap<u64, WorkshopAcfEntry>,
    pub time_last_app_ran: u32,
    pub last_build_id: u32,
}

impl WorkshopAcfRecord {
    pub fn acf_path(workshop_root: &Path, app_id: u32) -> PathBuf {
        workshop_root
            .join("steamapps")
            .join("workshop")
            .join(format!("appworkshop_{app_id}.acf"))
    }

    pub fn item_dir(workshop_root: &Path, app_id: u32, item_id: u64) -> PathBuf {
        workshop_root
            .join("steamapps")
            .join("workshop")
            .join("content")
            .join(app_id.to_string())
            .join(item_id.to_string())
    }

    pub fn parse(app_id: u32, text: &str) -> Self {
        let mut rec = WorkshopAcfRecord {
            app_id,
            ..Default::default()
        };
        let parsed = crate::vdf::parse_vdf(text);
        let root = parsed
            .get("AppWorkshop")
            .or_else(|| parsed.get("appworkshop"))
            .and_then(|v| v.as_map());
        let Some(root) = root else {
            return rec;
        };
        let num_u32 = |m: &std::collections::HashMap<String, crate::vdf::VdfValue>, k: &str| {
            m.get(k)
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u32>().ok())
                .unwrap_or(0)
        };
        let num_u64 = |m: &std::collections::HashMap<String, crate::vdf::VdfValue>, k: &str| {
            m.get(k)
                .and_then(|v| v.as_str())
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0)
        };
        rec.time_last_app_ran = num_u32(root, "TimeLastAppRan");
        rec.last_build_id = num_u32(root, "LastBuildID");

        if let Some(details) = root.get("WorkshopItemDetails").and_then(|v| v.as_map()) {
            for (k, v) in details {
                let Ok(id) = k.parse::<u64>() else { continue };
                let Some(dm) = v.as_map() else { continue };
                let entry = rec.entries.entry(id).or_default();
                entry.manifest = num_u64(dm, "manifest");
                entry.time_updated = num_u32(dm, "timeupdated");
                entry.time_touched = num_u32(dm, "timetouched");
                entry.subscribed_by = num_u32(dm, "subscribedby");
            }
        }
        if let Some(inst) = root.get("WorkshopItemsInstalled").and_then(|v| v.as_map()) {
            for (k, v) in inst {
                let Ok(id) = k.parse::<u64>() else { continue };
                let Some(im) = v.as_map() else { continue };
                let entry = rec.entries.entry(id).or_default();
                entry.installed = true;
                entry.size = num_u64(im, "size");
                let m = num_u64(im, "manifest");
                let u = num_u32(im, "timeupdated");
                if m != 0 {
                    entry.manifest = m;
                }
                if u != 0 {
                    entry.time_updated = u;
                }
            }
        }
        rec
    }

    pub fn format(&self, now: u32) -> String {
        let installed_ids: Vec<u64> = self
            .entries
            .iter()
            .filter(|(_, e)| e.installed)
            .map(|(&id, _)| id)
            .collect();
        let total_size: u64 = installed_ids
            .iter()
            .map(|id| self.entries[id].size)
            .fold(0u64, |acc, s| acc.saturating_add(s));
        let needs_dl = if installed_ids.len() == self.entries.len() { 0 } else { 1 };

        let mut out = format!(
            "\"AppWorkshop\"\n{{\n\t\"appid\"\t\t\"{}\"\n\t\"SizeOnDisk\"\t\t\"{}\"\n\t\"NeedsUpdate\"\t\t\"0\"\n\t\"NeedsDownload\"\t\t\"{}\"\n\t\"TimeLastUpdated\"\t\t\"{}\"\n\t\"TimeLastAppRan\"\t\t\"{}\"\n\t\"LastBuildID\"\t\t\"{}\"\n\t\"WorkshopItemsInstalled\"\n\t{{\n",
            self.app_id, total_size, needs_dl, now, self.time_last_app_ran, self.last_build_id
        );
        for id in &installed_ids {
            let e = &self.entries[id];
            out.push_str(&format!(
                "\t\t\"{}\"\n\t\t{{\n\t\t\t\"size\"\t\t\"{}\"\n\t\t\t\"timeupdated\"\t\t\"{}\"\n\t\t\t\"manifest\"\t\t\"{}\"\n\t\t}}\n",
                id, e.size, e.time_updated, e.manifest
            ));
        }
        out.push_str("\t}\n\t\"WorkshopItemDetails\"\n\t{\n");
        for (id, e) in &self.entries {
            let touched = if e.time_touched == 0 { now } else { e.time_touched };
            out.push_str(&format!(
                "\t\t\"{}\"\n\t\t{{\n\t\t\t\"manifest\"\t\t\"{}\"\n\t\t\t\"timeupdated\"\t\t\"{}\"\n\t\t\t\"timetouched\"\t\t\"{}\"\n\t\t\t\"subscribedby\"\t\t\"{}\"\n",
                id, e.manifest, e.time_updated, touched, e.subscribed_by
            ));
            if e.installed {
                out.push_str(&format!(
                    "\t\t\t\"latest_timeupdated\"\t\t\"{}\"\n\t\t\t\"latest_manifest\"\t\t\"{}\"\n",
                    e.time_updated, e.manifest
                ));
            }
            out.push_str("\t\t}\n");
        }
        out.push_str("\t}\n}\n");
        out
    }

    pub fn write(&self, workshop_root: &Path) -> Result<PathBuf, SteamError> {
        let p = Self::acf_path(workshop_root, self.app_id);
        if let Some(parent) = p.parent() {
            fs::create_dir_all(parent)?;
        }
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs() as u32)
            .unwrap_or(0);
        let tmp = p.with_extension("acf.tmp");
        fs::write(&tmp, self.format(now))?;
        fs::rename(&tmp, &p)?;
        Ok(p)
    }
}

// ---------------------------------------------------------------------------
// Lossless `machbox_workshop_manifest.json`
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkshopManifestItem {
    pub id: u64,
    pub title: String,
    pub enabled: bool,
    pub installed: bool,
    pub size_bytes: u64,
    pub time_updated: u32,
    pub manifest_id: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkshopManifest {
    pub app_id: u32,
    pub items: Vec<WorkshopManifestItem>,
}

impl WorkshopManifest {
    pub fn manifest_path(workshop_root: &Path, app_id: u32) -> PathBuf {
        workshop_root
            .join("steamapps")
            .join("workshop")
            .join(format!("machbox_workshop_manifest_{app_id}.json"))
    }

    pub fn canonical_manifest_path(workshop_root: &Path) -> PathBuf {
        workshop_root
            .join("steamapps")
            .join("workshop")
            .join("machbox_workshop_manifest.json")
    }

    pub fn load(workshop_root: &Path, app_id: u32) -> Self {
        for p in [
            Self::canonical_manifest_path(workshop_root),
            Self::manifest_path(workshop_root, app_id),
        ] {
            if let Ok(txt) = fs::read_to_string(&p) {
                if let Ok(m) = serde_json::from_str::<WorkshopManifest>(&txt) {
                    if m.app_id == app_id || m.app_id == 0 {
                        return WorkshopManifest {
                            app_id,
                            items: m.items,
                        };
                    }
                }
            }
        }
        WorkshopManifest {
            app_id,
            items: Vec::new(),
        }
    }

    /// Writes `machbox_workshop_manifest.json` AND keeps `appworkshop_<appid>.acf` synchronized
    /// so only enabled, installed items are exposed in the active `ISteamUGC` view.
    pub fn save_and_sync_acf(&mut self, workshop_root: &Path) -> Result<PathBuf, SteamError> {
        self.items.sort_by_key(|i| i.id);
        let path = Self::canonical_manifest_path(workshop_root);
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let json = serde_json::to_string_pretty(self)
            .map_err(|e| SteamError::Io(format!("serialize workshop manifest: {e}")))?;
        let tmp = path.with_extension("json.tmp");
        fs::write(&tmp, json)?;
        fs::rename(&tmp, &path)?;

        let mut acf = WorkshopAcfRecord {
            app_id: self.app_id,
            ..Default::default()
        };
        for item in &self.items {
            if item.enabled && item.installed {
                acf.entries.insert(
                    item.id,
                    WorkshopAcfEntry {
                        installed: true,
                        size: item.size_bytes,
                        time_updated: item.time_updated,
                        manifest: item.manifest_id,
                        time_touched: item.time_updated,
                        subscribed_by: 0,
                    },
                );
            }
        }
        acf.write(workshop_root)?;
        Ok(path)
    }

    /// Lossless enable/disable toggle — never deletes physical files.
    pub fn set_enabled(&mut self, item_id: u64, enabled: bool) -> bool {
        if let Some(it) = self.items.iter_mut().find(|i| i.id == item_id) {
            it.enabled = enabled;
            true
        } else {
            false
        }
    }

    /// Physically removes an item's files and drops it from the manifest.
    pub fn delete_item(&mut self, workshop_root: &Path, item_id: u64) -> Result<(), SteamError> {
        let dir = WorkshopAcfRecord::item_dir(workshop_root, self.app_id, item_id);
        if dir.exists() {
            fs::remove_dir_all(&dir)?;
        }
        self.items.retain(|i| i.id != item_id);
        self.save_and_sync_acf(workshop_root)?;
        Ok(())
    }

    pub fn enabled_installed_ids(&self, workshop_root: &Path) -> Vec<u64> {
        let mut ids: Vec<u64> = self
            .items
            .iter()
            .filter(|i| i.enabled && i.installed && WorkshopAcfRecord::item_dir(workshop_root, self.app_id, i.id).is_dir())
            .map(|i| i.id)
            .collect();
        ids.sort_unstable();
        ids
    }
}

/// Safe single-file name for legacy `file_url` Workshop items.
pub fn safe_legacy_filename(item: &WorkshopItem) -> String {
    let replaced = item.file_name.replace('\\', "/");
    let base = replaced
        .rsplit('/')
        .next()
        .unwrap_or("")
        .trim();
    if base.is_empty() || base == "." || base == ".." || base.contains('\0') {
        format!("{}_legacy.bin", item.id)
    } else {
        base.to_string()
    }
}

/// Downloads a legacy direct-URL Workshop item over HTTPS and unpacks `.zip` archives
/// via `extract_zip_utf8_nfc` (with Zip-Slip protection).
pub async fn download_legacy_workshop_item(
    client: &reqwest::Client,
    workshop_root: &Path,
    item: &WorkshopItem,
) -> Result<(PathBuf, u64), SteamError> {
    if item.file_url.is_empty() || !item.file_url.starts_with("https://") {
        return Err(SteamError::InvalidInput(
            "legacy workshop file_url must use https://".to_string(),
        ));
    }
    let resp = client
        .get(&item.file_url)
        .send()
        .await
        .map_err(|e| SteamError::Network(format!("workshop download: {e}")))?;
    if !resp.status().is_success() {
        return Err(SteamError::Network(format!(
            "workshop download HTTP {}",
            resp.status()
        )));
    }
    let bytes = resp
        .bytes()
        .await
        .map_err(|e| SteamError::Network(format!("workshop body: {e}")))?;

    let item_dir = WorkshopAcfRecord::item_dir(workshop_root, item.app_id, item.id);
    fs::create_dir_all(&item_dir)?;

    let fname = safe_legacy_filename(item);
    let is_zip = fname.to_ascii_lowercase().ends_with(".zip") || bytes.starts_with(b"PK\x03\x04");
    if is_zip {
        let tmp_zip = item_dir.join(".legacy_download.zip");
        fs::write(&tmp_zip, &bytes)?;
        let res = extract_zip_utf8_nfc(&tmp_zip, &item_dir, None);
        let _ = fs::remove_file(&tmp_zip);
        let stats = res.map_err(|e| SteamError::ZipSlip(format!("workshop zip extract: {e}")))?;
        Ok((item_dir, stats.total_bytes))
    } else {
        let out_file = item_dir.join(&fname);
        fs::write(&out_file, &bytes)?;
        Ok((item_dir, bytes.len() as u64))
    }
}

/// Ensures `<game_dir>/steamapps/workshop/content/<app_id>` symlinks to the shared
/// workshop content directory for `BOOT_MODE_ARM`, returning the target directory path
/// suitable for `MACHBOX_WORKSHOP_CONTENT_DIR`.
pub fn prepare_arm_workshop_symlink(
    workshop_root: &Path,
    app_id: u32,
    game_dir: &Path,
) -> Result<PathBuf, SteamError> {
    let target = workshop_root
        .join("steamapps")
        .join("workshop")
        .join("content")
        .join(app_id.to_string());
    fs::create_dir_all(&target)?;

    let link_parent = game_dir.join("steamapps").join("workshop").join("content");
    fs::create_dir_all(&link_parent)?;
    let link_path = link_parent.join(app_id.to_string());

    if link_path.canonicalize().ok() == target.canonicalize().ok() {
        return Ok(target);
    }
    if fs::symlink_metadata(&link_path).is_ok() {
        let meta = fs::symlink_metadata(&link_path)?;
        if meta.file_type().is_symlink() || meta.is_file() {
            fs::remove_file(&link_path)?;
        }
    }
    #[cfg(unix)]
    {
        if !link_path.exists() {
            std::os::unix::fs::symlink(&target, &link_path)?;
        }
    }
    Ok(target)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_workshop_manifest_and_acf_4_mods_3_enabled() {
        let tmp = std::env::temp_dir().join(format!("mb_ws_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp);
        let ws_root = tmp.join("ws");
        let game_dir = tmp.join("game");
        fs::create_dir_all(&game_dir).unwrap();

        let mut items = Vec::new();
        for (idx, id) in [1001u64, 1002, 1003, 1004].iter().enumerate() {
            let dir = WorkshopAcfRecord::item_dir(&ws_root, 2106840, *id);
            fs::create_dir_all(&dir).unwrap();
            fs::write(dir.join("mod.dat"), vec![idx as u8 + 1; 128]).unwrap();
            items.push(WorkshopManifestItem {
                id: *id,
                title: format!("Mod {id}"),
                enabled: idx < 3, // 3 enabled, 1 disabled
                installed: true,
                size_bytes: 128,
                time_updated: 1_700_000_000 + idx as u32,
                manifest_id: 9000 + *id,
            });
        }
        let mut manifest = WorkshopManifest {
            app_id: 2106840,
            items,
        };
        manifest.save_and_sync_acf(&ws_root).unwrap();

        let enabled = manifest.enabled_installed_ids(&ws_root);
        assert_eq!(enabled, vec![1001, 1002, 1003]);
        // Disabled mod's physical files stay untouched on disk!
        assert!(WorkshopAcfRecord::item_dir(&ws_root, 2106840, 1004).is_dir());

        let acf_txt = fs::read_to_string(WorkshopAcfRecord::acf_path(&ws_root, 2106840)).unwrap();
        let parsed = WorkshopAcfRecord::parse(2106840, &acf_txt);
        assert_eq!(parsed.entries.len(), 3);
        assert!(parsed.entries[&1001].installed);
        assert!(!parsed.entries.contains_key(&1004));

        // ARM symlink setup
        let content_dir = prepare_arm_workshop_symlink(&ws_root, 2106840, &game_dir).unwrap();
        assert!(content_dir.is_dir());
        #[cfg(unix)]
        assert_eq!(
            game_dir
                .join("steamapps/workshop/content/2106840")
                .canonicalize()
                .unwrap(),
            content_dir.canonicalize().unwrap()
        );

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn test_workshop_protobuf_requests_and_item_decode() {
        let req_sub = encode_get_user_files_req(76561198000000001, 2106840, 1);
        assert!(!req_sub.is_empty());
        let req_q = encode_query_files_req(2106840, WorkshopQueryOrder::Search, "hd texture", 1);
        assert!(!req_q.is_empty());
        let req_d = encode_get_details_req(2106840, &[1001, 1002]);
        assert!(!req_d.is_empty());
        let req_s = encode_subscription_req(1001, 2106840);
        assert!(!req_s.is_empty());

        let mut item_w = ProtoWriter::new();
        item_w.write_uint32_always(1, 1);
        item_w.write_fixed64(2, 424242);
        item_w.write_uint32_always(5, 2106840);
        item_w.write_uint64(14, 999888777);
        item_w.write_string(16, "Awesome Shader Mod");
        item_w.write_uint32_always(34, 0);
        let mut page_w = ProtoWriter::new();
        page_w.write_uint32_always(1, 1);
        page_w.write_message(2, &item_w.into_bytes());
        let page = decode_workshop_page(&page_w.into_bytes(), 2, Some(1)).unwrap();
        assert_eq!(page.total, 1);
        assert_eq!(page.items[0].id, 424242);
        assert_eq!(page.items[0].hcontent_file, 999888777);
        assert!(page.items[0].is_downloadable());
    }
}

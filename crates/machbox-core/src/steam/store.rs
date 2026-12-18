//! Pure-Rust Steam Store keyword search & owned library listing helpers.

use std::future::Future;
use std::pin::Pin;

use serde::{Deserialize, Serialize};

use super::auth::SteamSession;
use super::SteamError;

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Summary of a Steam Store or owned library title returned to the iOS UI.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoreAppSummary {
    pub app_id: u32,
    pub name: String,
    pub icon_url: String,
    pub price_text: Option<String>,
    pub platforms: Vec<String>,
    /// PICS `common.type` lowercased (`game`, `application`, `dlc`, `music`, ...); empty when unknown.
    #[serde(default)]
    pub app_type: String,
    /// True for VR titles; the display name carries the `[VR] ` prefix.
    #[serde(default)]
    pub is_vr: bool,
}

/// Pluggable HTTPS JSON GET transport for offline deterministic tests.
pub trait StoreHttpTransport: Send + Sync {
    fn get_json<'a>(&'a self, url: &'a str) -> BoxFuture<'a, Result<serde_json::Value, SteamError>>;
}

/// Live `reqwest` (`rustls` + `ring`) transport.
pub struct HttpStoreTransport {
    direct_v4_client: reqwest::Client,
    direct_dual_client: reqwest::Client,
    proxy_client: reqwest::Client,
}

impl HttpStoreTransport {
    pub fn new() -> Result<Self, SteamError> {
        let direct_v4_client = super::build_steam_http_client(8, true, false)?;
        let direct_dual_client = super::build_steam_http_client(8, false, false)?;
        let proxy_client = super::build_steam_http_client(8, false, true)?;
        Ok(Self {
            direct_v4_client,
            direct_dual_client,
            proxy_client,
        })
    }
}

impl StoreHttpTransport for HttpStoreTransport {
    fn get_json<'a>(&'a self, url: &'a str) -> BoxFuture<'a, Result<serde_json::Value, SteamError>> {
        Box::pin(async move {
            // Strictly target international Steam endpoints; never fall back to api.steamchina.com.
            let candidate_urls = [url.to_string()];
            let mut last_err: Option<SteamError> = None;
            for cand_url in &candidate_urls {
                let tiers: [(&reqwest::Client, u64); 3] =
                    if super::has_env_proxy() {
                        [
                            (&self.proxy_client, 0),
                            (&self.direct_v4_client, 100),
                            (&self.direct_dual_client, 200),
                        ]
                    } else {
                        [
                            (&self.direct_v4_client, 0),
                            (&self.direct_dual_client, 100),
                            (&self.proxy_client, 200),
                        ]
                    };
                for (active_client, delay_ms) in tiers {
                    if delay_ms > 0 {
                        tokio::time::sleep(std::time::Duration::from_millis(delay_ms)).await;
                    }
                    let resp = match active_client.get(cand_url).send().await {
                        Ok(r) => r,
                        Err(e) => {
                            last_err = Some(SteamError::Network(format!(
                                "store HTTP GET failed: {}",
                                super::format_reqwest_error(&e)
                            )));
                            continue;
                        }
                    };
                    if resp.status().as_u16() == 401 || resp.status().as_u16() == 403 {
                        return Err(SteamError::AuthRequired(format!(
                            "Steam API rejected token (HTTP {})",
                            resp.status()
                        )));
                    }
                    if !resp.status().is_success() {
                        let st = resp.status();
                        if st.is_server_error() {
                            last_err = Some(SteamError::Network(format!("Steam store API returned HTTP {st}")));
                            continue;
                        }
                        return Err(SteamError::Network(format!("Steam store API returned HTTP {st}")));
                    }
                    return resp
                        .json::<serde_json::Value>()
                        .await
                        .map_err(|e| SteamError::Protocol(format!("store JSON decode error: {e}")));
                }
            }
            Err(last_err.unwrap_or_else(|| SteamError::Network("store HTTP GET failed".to_string())))
        })
    }
}

fn percent_encode_query(input: &str) -> String {
    let mut out = String::with_capacity(input.len() * 3);
    for b in input.as_bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(*b as char);
            }
            b' ' => out.push_str("%20"),
            other => {
                out.push('%');
                out.push_str(&format!("{other:02X}"));
            }
        }
    }
    out
}

/// Parses raw Steam `storesearch` JSON payload into `Vec<StoreAppSummary>`.
pub fn parse_store_search_json(val: &serde_json::Value, limit: usize) -> Vec<StoreAppSummary> {
    let mut out = Vec::new();
    let Some(items) = val.get("items").and_then(|v| v.as_array()) else {
        return out;
    };
    for item in items.iter().take(limit.max(1)) {
        let Some(app_id) = item.get("id").and_then(|v| v.as_u64()).map(|n| n as u32) else {
            continue;
        };
        let Some(name) = item.get("name").and_then(|v| v.as_str()) else {
            continue;
        };
        let icon_url = item
            .get("tiny_image")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let price_text = item
            .get("price")
            .and_then(|p| p.get("final"))
            .and_then(|v| v.as_u64())
            .map(|cents| {
                if cents == 0 {
                    "Free".to_string()
                } else {
                    format!("${:.2}", (cents as f64) / 100.0)
                }
            });
        let mut platforms = Vec::new();
        if let Some(p) = item.get("platforms").and_then(|v| v.as_object()) {
            if p.get("mac").and_then(|v| v.as_bool()).unwrap_or(false) {
                platforms.push("macos".to_string());
            }
            if p.get("windows").and_then(|v| v.as_bool()).unwrap_or(false) {
                platforms.push("windows".to_string());
            }
            if p.get("linux").and_then(|v| v.as_bool()).unwrap_or(false) {
                platforms.push("linux".to_string());
            }
        }
        out.push(StoreAppSummary {
            app_id,
            name: name.to_string(),
            icon_url,
            price_text,
            platforms,
            app_type: String::new(),
            is_vr: false,
        });
    }
    out
}

/// Parses Steam `IPlayerService/GetOwnedGames/v1` JSON payload into sorted `Vec<StoreAppSummary>`.
pub fn parse_owned_games_json(val: &serde_json::Value) -> Vec<StoreAppSummary> {
    let mut out = Vec::new();
    let Some(games) = val
        .get("response")
        .and_then(|r| r.get("games"))
        .and_then(|g| g.as_array())
    else {
        return out;
    };
    for g in games {
        let Some(app_id) = g.get("appid").and_then(|v| v.as_u64()).map(|n| n as u32) else {
            continue;
        };
        let name = g
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string())
            .unwrap_or_else(|| format!("App {app_id}"));
        let icon_hash = g.get("img_icon_url").and_then(|v| v.as_str()).unwrap_or("");
        let icon_url = if icon_hash.is_empty() {
            format!("https://shared.fastly.steamstatic.com/store_item_assets/steam/apps/{app_id}/capsule_231x87.jpg")
        } else {
            format!("https://media.steampowered.com/steamcommunity/public/images/apps/{app_id}/{icon_hash}.jpg")
        };
        out.push(StoreAppSummary {
            app_id,
            name,
            icon_url,
            price_text: None,
            platforms: Vec::new(),
            app_type: String::new(),
            is_vr: false,
        });
    }
    out.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    out
}

/// Searches Steam public catalog by keyword.
pub async fn search_steam_store(
    transport: &dyn StoreHttpTransport,
    query: &str,
    limit: usize,
) -> Result<Vec<StoreAppSummary>, SteamError> {
    let q = query.trim();
    if q.is_empty() {
        return Err(SteamError::InvalidInput(
            "search query cannot be empty".to_string(),
        ));
    }
    let url = format!(
        "https://store.steampowered.com/api/storesearch/?term={}&l=english&cc=US",
        percent_encode_query(q)
    );
    let val = transport.get_json(&url).await?;
    Ok(parse_store_search_json(&val, limit.clamp(1, 50)))
}

fn owned_capsule_icon_url(app_id: u32) -> String {
    format!("https://shared.fastly.steamstatic.com/store_item_assets/steam/apps/{app_id}/capsule_231x87.jpg")
}

/// Owned-library filter policy (matches the iOS `全部 / 游戏 / 工具与VR` capsules):
/// keep `Game`, `Application`, VR titles and unknown types; drop `228980`, pure
/// runtime/redistributable packages (Proton / Steam Linux Runtime / Steamworks redist)
/// and pure `DLC` / `Music`.
pub fn should_skip_owned_app(app_id: u32, raw_name: &str, app_type: &str) -> bool {
    if app_id == 228980 {
        return true;
    }
    let t = app_type.trim().to_ascii_lowercase();
    if t == "dlc" || t == "music" {
        return true;
    }
    let low = raw_name.trim().to_ascii_lowercase();
    low.starts_with("proton")
        || low.contains("steam linux runtime")
        || low.contains("steamworks common redistributables")
        || low.starts_with("steam runtime")
}

/// Adds the `[VR] ` display tag to a VR title's name.
pub fn tag_vr_name(raw_name: &str, is_vr: bool) -> String {
    if is_vr && !raw_name.starts_with("[VR] ") {
        format!("[VR] {raw_name}")
    } else {
        raw_name.to_string()
    }
}

/// Whether an owned entry belongs to the UI `工具与VR` capsule.
pub fn is_tool_or_vr(entry: &StoreAppSummary) -> bool {
    entry.is_vr || (!entry.app_type.is_empty() && entry.app_type != "game")
}

/// Complete owned library plus diagnostics for the iOS stale-while-revalidate UI.
pub struct OwnedLibrary {
    pub items: Vec<StoreAppSummary>,
    pub license_synced: bool,
    pub warnings: Vec<String>,
    pub updated_session: Option<SteamSession>,
}

/// Lists Steam games owned by the authenticated session (uses `access_token`, redacted on errors).
pub async fn list_owned_steam_apps(
    transport: &dyn StoreHttpTransport,
    session: &SteamSession,
) -> Result<Vec<StoreAppSummary>, SteamError> {
    fetch_owned_games_webapi(transport, session, false).await
}

async fn fetch_owned_games_webapi(
    transport: &dyn StoreHttpTransport,
    session: &SteamSession,
    force_refresh: bool,
) -> Result<Vec<StoreAppSummary>, SteamError> {
    if session.steam_id == 0 || session.access_token.trim().is_empty() {
        return Err(SteamError::AuthRequired(
            "valid SteamSession with access_token is required".to_string(),
        ));
    }
    // `skip_unvetted_apps=0` is essential: Steam's default (true) hides brand-new /
    // unreviewed releases from GetOwnedGames, which is exactly how a new purchase
    // disappears from the library. `include_free_sub` adds free-to-keep licenses.
    let mut url = format!(
        "https://api.steampowered.com/IPlayerService/GetOwnedGames/v1/?access_token={}&steamid={}&include_appinfo=1&include_played_free_games=1&include_free_sub=1&skip_unvetted_apps=0&format=json",
        percent_encode_query(&session.access_token),
        session.steam_id
    );
    if force_refresh {
        url.push_str("&_mb_force=1");
    }
    match transport.get_json(&url).await {
        Ok(val) => Ok(parse_owned_games_json(&val)),
        Err(e) => Err(SteamError::Network(super::sanitize_error_msg(
            &e.to_string(),
            &[&session.access_token, &session.refresh_token],
        ))),
    }
}

/// Stale-while-revalidate backend: the WebAPI list is authoritative for names/icons, and the
/// live CM `ClientLicenseList` -> PICS package -> AppID union fills in anything GetOwnedGames
/// omits (new/unvetted purchases, free subscriptions, VR/tools). PICS `common.type` and VR
/// flags then drive the keep filter and the `[VR] ` tag.
pub async fn list_owned_steam_apps_complete(
    transport: &dyn StoreHttpTransport,
    session: &SteamSession,
    force_refresh: bool,
) -> Result<OwnedLibrary, SteamError> {
    let web = fetch_owned_games_webapi(transport, session, force_refresh).await?;
    let web_ids: Vec<u32> = web.iter().map(|a| a.app_id).collect();

    let mut warnings = Vec::new();
    let mut license_ids: Vec<u32> = Vec::new();
    let mut meta: std::collections::HashMap<u32, super::manifest::PicsAppInfo> =
        std::collections::HashMap::new();
    let mut updated_session = None;
    let mut license_synced = false;

    match super::cm::fetch_license_union(session, &web_ids).await {
        Ok(union) => {
            license_ids = union.app_ids;
            meta = union.meta;
            updated_session = union.updated_session;
            license_synced = true;
        }
        Err(e) => {
            warnings.push(format!(
                "license union unavailable: {}",
                super::sanitize_error_msg(
                    &e.to_string(),
                    &[&session.access_token, &session.refresh_token],
                )
            ));
        }
    }

    let items = merge_owned_library(web, &license_ids, &meta);
    Ok(OwnedLibrary {
        items,
        license_synced,
        warnings,
        updated_session,
    })
}

/// Pure union of the WebAPI list and the CM license-derived AppIDs, enriched with PICS
/// metadata: dedupes by AppID, filters redistributables/DLC/Music, keeps Game/Application/VR,
/// tags VR titles and sorts case-insensitively by name.
pub fn merge_owned_library(
    web: Vec<StoreAppSummary>,
    license_ids: &[u32],
    meta: &std::collections::HashMap<u32, super::manifest::PicsAppInfo>,
) -> Vec<StoreAppSummary> {
    let mut merged: std::collections::BTreeMap<u32, StoreAppSummary> =
        std::collections::BTreeMap::new();
    for mut item in web {
        let raw_name = item.name.clone();
        if let Some(m) = meta.get(&item.app_id) {
            item.app_type = m.app_type.trim().to_ascii_lowercase();
            item.is_vr = m.is_vr;
        }
        if should_skip_owned_app(item.app_id, &raw_name, &item.app_type) {
            continue;
        }
        item.name = tag_vr_name(&raw_name, item.is_vr);
        merged.insert(item.app_id, item);
    }
    for id in license_ids {
        if merged.contains_key(id) {
            continue;
        }
        let (raw_name, app_type, is_vr) = match meta.get(id) {
            Some(m) => (
                m.name.clone(),
                m.app_type.trim().to_ascii_lowercase(),
                m.is_vr,
            ),
            None => (format!("App {id}"), String::new(), false),
        };
        if should_skip_owned_app(*id, &raw_name, &app_type) {
            continue;
        }
        merged.entry(*id).or_insert(StoreAppSummary {
            app_id: *id,
            name: tag_vr_name(&raw_name, is_vr),
            icon_url: owned_capsule_icon_url(*id),
            price_text: None,
            platforms: Vec::new(),
            app_type,
            is_vr,
        });
    }
    let mut items: Vec<StoreAppSummary> = merged.into_values().collect();
    items.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    items
}

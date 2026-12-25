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

/// Returns true when the Web `access_token` should be proactively refreshed from `refresh_token`
/// (empty, equal to `refresh_token`, or JWT `exp` within 300s of `now_unix`).
pub fn access_token_needs_refresh(session: &SteamSession, now_unix: u64) -> bool {
    let access = session.access_token.trim();
    let refresh = session.refresh_token.trim();
    if access.is_empty() {
        return true;
    }
    if !refresh.is_empty() && access == refresh {
        return true;
    }
    if let Ok(claims) = super::auth::parse_jwt_claims(access) {
        if claims.exp > 0 && claims.exp <= now_unix.saturating_add(300) {
            return true;
        }
    }
    false
}

/// Returns true when an error represents an HTTP 401/403 or rejected-token auth failure.
pub fn is_auth_401_403_error(err: &SteamError) -> bool {
    match err {
        SteamError::AuthRequired(_) => true,
        other => {
            let s = other.to_string().to_ascii_lowercase();
            s.contains("http 401")
                || s.contains("http 403")
                || s.contains("401 unauthorized")
                || s.contains("403 forbidden")
                || s.contains("rejected token")
        }
    }
}

fn merge_refreshed_session(base: &SteamSession, mut updated: SteamSession) -> SteamSession {
    if updated.steam_id == 0 {
        updated.steam_id = base.steam_id;
    }
    if updated.client_id == 0 {
        updated.client_id = base.client_id;
    }
    if updated.account_name.is_empty() {
        updated.account_name = base.account_name.clone();
    }
    if updated.refresh_token.trim().is_empty() {
        updated.refresh_token = base.refresh_token.clone();
    }
    updated
}

/// Attempts to mint a fresh short-lived Web `access_token` from `session.refresh_token`:
/// Channel A: WebAPI `IAuthenticationService/GenerateAccessTokenForApp/v1`
/// Channel B: Steam CM `Authentication.GenerateAccessTokenForApp#1`
pub async fn try_refresh_web_access_token(
    session: &SteamSession,
) -> Result<SteamSession, SteamError> {
    if session.refresh_token.trim().is_empty() {
        return Err(SteamError::AuthRequired(
            "missing refresh_token for automatic access_token renewal".to_string(),
        ));
    }
    let hint = if session.account_name.trim().is_empty() {
        None
    } else {
        Some(session.account_name.as_str())
    };
    let web_err = match super::auth::HttpAuthApiTransport::new() {
        Ok(http) => match super::auth::restore_session_from_refresh_token(
            &http,
            &session.refresh_token,
            hint,
        )
        .await
        {
            Ok(updated) => return Ok(merge_refreshed_session(session, updated)),
            Err(e) => Some(e),
        },
        Err(e) => Some(e),
    };
    match super::cm::refresh_access_token_via_cm(session).await {
        Ok(updated) => Ok(merge_refreshed_session(session, updated)),
        Err(cm_err) => Err(web_err
            .map(|we| {
                SteamError::AuthRequired(format!(
                    "token refresh failed (web: {}; cm: {})",
                    super::sanitize_error_msg(&we.to_string(), &[&session.access_token, &session.refresh_token]),
                    super::sanitize_error_msg(&cm_err.to_string(), &[&session.access_token, &session.refresh_token]),
                ))
            })
            .unwrap_or(cm_err)),
    }
}

async fn fetch_owned_web_with_auto_refresh<RF>(
    transport: &dyn StoreHttpTransport,
    session: &SteamSession,
    force_refresh: bool,
    now_unix: u64,
    refresh_fn: &RF,
) -> (
    Result<Vec<StoreAppSummary>, SteamError>,
    SteamSession,
    Option<SteamSession>,
    Vec<String>,
)
where
    RF: for<'a> Fn(&'a SteamSession) -> BoxFuture<'a, Result<SteamSession, SteamError>>,
{
    let mut effective = session.clone();
    let mut refreshed: Option<SteamSession> = None;
    let mut warnings = Vec::new();
    let has_refresh = !effective.refresh_token.trim().is_empty();

    if has_refresh && access_token_needs_refresh(&effective, now_unix) {
        match refresh_fn(&effective).await {
            Ok(updated) => {
                let merged = merge_refreshed_session(&effective, updated);
                effective = merged.clone();
                refreshed = Some(merged);
            }
            Err(e) => {
                warnings.push(format!(
                    "access_token pre-refresh unavailable: {}",
                    super::sanitize_error_msg(
                        &e.to_string(),
                        &[&effective.access_token, &effective.refresh_token],
                    )
                ));
            }
        }
    }

    let first = fetch_owned_games_webapi(transport, &effective, force_refresh).await;
    match first {
        Ok(items) => (Ok(items), effective, refreshed, warnings),
        Err(e) if has_refresh && refreshed.is_none() && is_auth_401_403_error(&e) => {
            match refresh_fn(&effective).await {
                Ok(updated) => {
                    let merged = merge_refreshed_session(&effective, updated);
                    effective = merged.clone();
                    refreshed = Some(merged);
                    let retry =
                        fetch_owned_games_webapi(transport, &effective, force_refresh).await;
                    (retry, effective, refreshed, warnings)
                }
                Err(re) => {
                    warnings.push(format!(
                        "access_token refresh failed after 401: {}",
                        super::sanitize_error_msg(
                            &re.to_string(),
                            &[&effective.access_token, &effective.refresh_token],
                        )
                    ));
                    (Err(e), effective, refreshed, warnings)
                }
            }
        }
        Err(e) => (Err(e), effective, refreshed, warnings),
    }
}

fn finalize_owned_library(
    base_session: &SteamSession,
    web_res: Result<Vec<StoreAppSummary>, SteamError>,
    lic_res: Result<super::cm::LicenseUnion, SteamError>,
    mut refreshed_session: Option<SteamSession>,
    mut warnings: Vec<String>,
) -> Result<OwnedLibrary, SteamError> {
    let (web, web_err) = match web_res {
        Ok(w) => (w, None),
        Err(e) => {
            let msg = super::sanitize_error_msg(
                &e.to_string(),
                &[&base_session.access_token, &base_session.refresh_token],
            );
            warnings.push(format!("webapi owned list unavailable: {msg}"));
            (Vec::new(), Some(e))
        }
    };

    let (license_ids, meta, license_synced, lic_err) = match lic_res {
        Ok(union) => {
            if let Some(cm_updated) = union.updated_session {
                let merged = match refreshed_session.take() {
                    Some(mut web_u) => {
                        if web_u.access_token.trim().is_empty()
                            && !cm_updated.access_token.trim().is_empty()
                        {
                            web_u.access_token = cm_updated.access_token;
                        }
                        if !cm_updated.refresh_token.trim().is_empty()
                            && web_u.refresh_token.trim().is_empty()
                        {
                            web_u.refresh_token = cm_updated.refresh_token;
                        }
                        web_u
                    }
                    None => cm_updated,
                };
                refreshed_session = Some(merged);
            }
            (union.app_ids, union.meta, true, None)
        }
        Err(e) => {
            warnings.push(format!(
                "license union unavailable: {}",
                super::sanitize_error_msg(
                    &e.to_string(),
                    &[&base_session.access_token, &base_session.refresh_token],
                )
            ));
            (Vec::new(), std::collections::HashMap::new(), false, Some(e))
        }
    };

    // Fail ONLY when both WebAPI and CM LicenseList failed. If CM LicenseList succeeded,
    // return `ok: true` with the full PICS-enriched list so the UI never displays HTTP 401.
    if web_err.is_some() && !license_synced {
        let base_err = web_err
            .or(lic_err)
            .unwrap_or_else(|| SteamError::Network("owned library unavailable".to_string()));
        if !warnings.is_empty() {
            let joined = super::sanitize_error_msg(
                &warnings.join("; "),
                &[&base_session.access_token, &base_session.refresh_token],
            );
            let combined = format!("{base_err} [{joined}]");
            return Err(match base_err {
                SteamError::AuthRequired(_) => SteamError::AuthRequired(combined),
                _ => SteamError::Network(combined),
            });
        }
        return Err(base_err);
    }

    let items = merge_owned_library(web, &license_ids, &meta);
    Ok(OwnedLibrary {
        items,
        license_synced,
        warnings,
        updated_session: refreshed_session,
    })
}

/// Testable entry point for the 3-layer HTTP 401 self-healing owned library loader.
pub async fn list_owned_steam_apps_complete_with_hooks<RF, LF>(
    transport: &dyn StoreHttpTransport,
    session: &SteamSession,
    force_refresh: bool,
    now_unix: u64,
    refresh_fn: RF,
    license_fn: LF,
) -> Result<OwnedLibrary, SteamError>
where
    RF: for<'a> Fn(&'a SteamSession) -> BoxFuture<'a, Result<SteamSession, SteamError>>,
    LF: for<'a> Fn(
        &'a SteamSession,
        &'a [u32],
    ) -> BoxFuture<'a, Result<super::cm::LicenseUnion, SteamError>>,
{
    let (web_res, effective, refreshed_session, warnings) =
        fetch_owned_web_with_auto_refresh(transport, session, force_refresh, now_unix, &refresh_fn)
            .await;
    let web_ids: Vec<u32> = web_res
        .as_ref()
        .map(|w| w.iter().map(|a| a.app_id).collect())
        .unwrap_or_default();
    let lic_res = license_fn(&effective, &web_ids).await;
    finalize_owned_library(session, web_res, lic_res, refreshed_session, warnings)
}

/// Stale-while-revalidate backend: the WebAPI list is authoritative for names/icons, and the
/// live CM `ClientLicenseList` -> PICS package -> AppID union fills in anything GetOwnedGames
/// omits (new/unvetted purchases, free subscriptions, VR/tools). Automatically renews expired
/// short-lived `access_token` from `refresh_token` and falls back to CM `ClientLicenseList`
/// when WebAPI returns HTTP 401/403 so the user never sees a spurious auth banner.
pub async fn list_owned_steam_apps_complete(
    transport: &dyn StoreHttpTransport,
    session: &SteamSession,
    force_refresh: bool,
) -> Result<OwnedLibrary, SteamError> {
    let now_unix = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let (web_res, effective, refreshed_session, warnings) = fetch_owned_web_with_auto_refresh(
        transport,
        session,
        force_refresh,
        now_unix,
        &|s| Box::pin(try_refresh_web_access_token(s)),
    )
    .await;
    let web_ids: Vec<u32> = web_res
        .as_ref()
        .map(|w| w.iter().map(|a| a.app_id).collect())
        .unwrap_or_default();
    let lic_res = if refreshed_session.is_some() {
        super::cm::fetch_license_union(&effective, &web_ids).await
    } else {
        super::cm::fetch_license_union(session, &web_ids).await
    };
    finalize_owned_library(session, web_res, lic_res, refreshed_session, warnings)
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

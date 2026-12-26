//! Steam CM WebSocket client (`tokio-rustls` + `tokio-tungstenite`) and CDN chunk transport.
//!
//! Abstracted behind `SteamBackend` and `CdnTransport` traits so planning and streaming
//! downloads run identically against real Steam servers and deterministic offline mocks.

use std::collections::{HashMap, HashSet, VecDeque};
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex as StdMutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use tokio_rustls::TlsConnector;
use tokio_tungstenite::tungstenite::Message;

use super::auth::{parse_jwt_claims, resolve_session_steam_id, AuthApiTransport, SteamSession};
use super::manifest::{
    parse_depot_manifest, parse_pics_appinfo_vdf, parse_pics_package_appids_vdf, DepotManifest,
    PicsAppInfo,
};
use super::proto::{
    decode_client_friends_list, decode_client_license_list_resp, decode_client_logon_resp,
    decode_client_logon_resp_with_cell, decode_client_persona_state,
    decode_get_cdn_auth_token_resp, decode_get_depot_key_resp,
    decode_get_manifest_request_code_resp, decode_get_servers_for_steampipe_resp,
    decode_pics_access_token_resp, decode_pics_app_info_vdf, decode_pics_package_info_vdf,
    decode_pics_product_info_vdf, decode_request_free_license_resp,
    encode_client_change_status, encode_client_license_list_req, encode_client_logon,
    encode_client_logon_with_options, encode_client_request_friend_data,
    encode_get_cdn_auth_token_req, encode_get_depot_key_req,
    encode_get_manifest_request_code_req, encode_get_servers_for_steampipe_req,
    encode_pics_access_token_req, encode_pics_apps_req, encode_pics_packages_req,
    encode_pics_product_info_req, encode_request_free_license_req, is_steam_china_cdn_host,
    is_steam_china_endpoint, unpack_cmsg_multi, BeginAuthViaQrResponse, ClientLogonOptions,
    CMsgProtoBufHeader, ProtoPacket, ANON_STEAM_ID, EMSG_CLIENT_CHANGE_STATUS,
    EMSG_CLIENT_FRIENDS_LIST, EMSG_CLIENT_GET_DEPOT_KEY, EMSG_CLIENT_GET_DEPOT_KEY_RESP,
    EMSG_CLIENT_LICENSE_LIST, EMSG_CLIENT_LOGON, EMSG_CLIENT_LOGON_RESPONSE,
    EMSG_CLIENT_PERSONA_STATE, EMSG_CLIENT_PICS_ACCESS_TOKEN_REQ,
    EMSG_CLIENT_PICS_ACCESS_TOKEN_RESP, EMSG_CLIENT_PICS_PRODUCT_INFO_REQ,
    EMSG_CLIENT_PICS_PRODUCT_INFO_RESP, EMSG_CLIENT_REQUEST_FREE_LICENSE,
    EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET,
    EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET_RESPONSE,
    EMSG_CLIENT_REQUEST_FREE_LICENSE_RESP,
    EMSG_CLIENT_REQUEST_FRIEND_DATA, EMSG_MULTI,
    EMSG_SERVICE_METHOD_CALL_FROM_CLIENT, EMSG_SERVICE_METHOD_RESPONSE,
};
use super::SteamError;

const FALLBACK_INTERNATIONAL_CM_HOSTS: &[&str] = &[
    "cmp1-tyo1.steamserver.net:443",
    "cmp2-tyo1.steamserver.net:443",
    "cmp1-sea1.steamserver.net:443",
    "cmp1-iad1.steamserver.net:443",
    "cmp1-fra1.steamserver.net:443",
    "cmp1-sin1.steamserver.net:443",
];

/// Filters out Steam China (`steamchina` / CN mainland) CM hosts so auth & PICS
/// always route through international Steam WebSocket endpoints.
pub fn filter_international_cm_hosts(hosts: Vec<String>) -> Vec<String> {
    let mut out = Vec::new();
    for h in hosts {
        let trimmed = h.trim().to_string();
        if trimmed.is_empty() || is_steam_china_endpoint(&trimmed) {
            continue;
        }
        if !out.iter().any(|x: &String| x.eq_ignore_ascii_case(&trimmed)) {
            out.push(trimmed);
        }
    }
    out
}

pub fn parse_international_cm_serverlist(val: &serde_json::Value) -> Vec<String> {
    let Some(list) = val
        .get("response")
        .and_then(|r| r.get("serverlist"))
        .and_then(|s| s.as_array())
    else {
        return Vec::new();
    };
    let raw: Vec<String> = list
        .iter()
        .filter(|item| {
            if let Some(realm) = item.get("realm").and_then(|r| r.as_str()) {
                realm.trim().eq_ignore_ascii_case("steamglobal")
            } else {
                true
            }
        })
        .filter_map(|item| item.get("endpoint").and_then(|e| e.as_str()).map(|s| s.to_string()))
        .collect();
    filter_international_cm_hosts(raw)
}

const CM_IDLE_TIMEOUT: Duration = Duration::from_secs(180);
const CM_POOL_TTL: Duration = Duration::from_secs(300);
static LOGON_INSTANCE_SEQ: AtomicU32 = AtomicU32::new(1);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CmTokenPlan {
    pub steam_id: u64,
    pub primary_token: String,
    pub fallback_token: Option<String>,
    pub needs_proactive_refresh: bool,
}

/// Evaluates `refresh_token` vs `access_token` claims (`sub`, `exp`, `aud`) to pick the CM logon token.
///
/// Per Steam's JWT architecture, `CMsgClientLogon.access_token` (field 108) takes the long-lived
/// `refresh_token` whose `aud` includes `"client"` (or `"machine"`), whereas
/// `IAuthenticationService/GenerateAccessTokenForApp/v1` mints short-lived `"web"`-audience tokens
/// that CM servers reject. Never overwrite CM credentials via `GenerateAccessTokenForApp/v1`.
pub fn select_cm_logon_token(session: &SteamSession, now_unix: u64) -> Result<CmTokenPlan, SteamError> {
    let steam_id = resolve_session_steam_id(session);
    let access_trim = session.access_token.trim();
    let refresh_trim = session.refresh_token.trim();
    if access_trim.is_empty() && refresh_trim.is_empty() {
        return Err(SteamError::AuthRequired(
            "SteamSession has no access/refresh token".to_string(),
        ));
    }
    if steam_id == 0 {
        return Err(SteamError::AuthRequired(
            "SteamSession missing valid 64-bit steam_id".to_string(),
        ));
    }

    let refresh_claims = if !refresh_trim.is_empty() {
        parse_jwt_claims(refresh_trim).ok()
    } else {
        None
    };
    let refresh_expired = refresh_claims
        .as_ref()
        .map(|c| c.is_expired(now_unix, 0))
        .unwrap_or(false);
    let refresh_client_ok = refresh_claims
        .as_ref()
        .map(|c| c.aud.is_empty() || c.has_audience("client") || c.has_audience("machine"))
        .unwrap_or(!refresh_trim.is_empty());

    let access_claims = if !access_trim.is_empty() {
        parse_jwt_claims(access_trim).ok()
    } else {
        None
    };
    let access_expired = access_claims
        .as_ref()
        .map(|c| c.is_expired(now_unix, 60))
        .unwrap_or(false);
    let access_client_ok = access_claims
        .as_ref()
        .map(|c| c.aud.is_empty() || c.has_audience("client") || c.has_audience("machine"))
        .unwrap_or(!access_trim.is_empty());

    if refresh_expired && (access_trim.is_empty() || access_expired || !access_client_ok) {
        return Err(SteamError::AuthRequired(
            "stored refresh_token has expired; please sign in again".to_string(),
        ));
    }

    if !refresh_trim.is_empty() && !refresh_expired && refresh_client_ok {
        let fb = (!access_trim.is_empty() && !access_expired && access_client_ok && access_trim != refresh_trim)
            .then(|| access_trim.to_string());
        return Ok(CmTokenPlan {
            steam_id,
            primary_token: refresh_trim.to_string(),
            fallback_token: fb,
            needs_proactive_refresh: false,
        });
    }

    if !access_trim.is_empty() && !access_expired && access_client_ok {
        let fb = (!refresh_trim.is_empty() && !refresh_expired && refresh_client_ok && refresh_trim != access_trim)
            .then(|| refresh_trim.to_string());
        return Ok(CmTokenPlan {
            steam_id,
            primary_token: access_trim.to_string(),
            fallback_token: fb,
            needs_proactive_refresh: false,
        });
    }

    Err(SteamError::AuthRequired(
        "stored Steam tokens lack client audience or have expired; please sign in again".to_string(),
    ))
}

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Steam Pipe CDN host descriptor.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct CdnServer {
    pub host: String,
    pub https_supported: bool,
    pub priority: i32,
}

/// Abstract backend providing PICS appinfo, depot keys, manifests, and CDN server lists.
pub trait SteamBackend: Send + Sync {
    fn fetch_pics_appinfo<'a>(&'a self, app_id: u32) -> BoxFuture<'a, Result<PicsAppInfo, SteamError>>;

    fn fetch_depot_key<'a>(
        &'a self,
        app_id: u32,
        depot_id: u32,
    ) -> BoxFuture<'a, Result<[u8; 32], SteamError>>;

    fn fetch_depot_manifest<'a>(
        &'a self,
        app_id: u32,
        depot_id: u32,
        manifest_id: u64,
        depot_key: Option<&'a [u8; 32]>,
    ) -> BoxFuture<'a, Result<DepotManifest, SteamError>>;

    fn fetch_cdn_servers<'a>(&'a self) -> BoxFuture<'a, Result<Vec<CdnServer>, SteamError>>;

    fn fetch_cdn_auth_token<'a>(
        &'a self,
        _app_id: u32,
        _depot_id: u32,
        _host_name: &'a str,
    ) -> BoxFuture<'a, Result<Option<String>, SteamError>> {
        Box::pin(async move { Ok(None) })
    }

    fn invalidate_cdn_auth_token(&self, _depot_id: u32, _host_name: &str) {}

    fn request_free_license<'a>(&'a self, _app_id: u32) -> BoxFuture<'a, Result<bool, SteamError>> {
        Box::pin(async move { Ok(false) })
    }
}

/// Abstract CDN transport for downloading encrypted chunk blobs.
pub trait CdnTransport: Send + Sync {
    fn fetch_chunk<'a>(
        &'a self,
        server: &'a CdnServer,
        depot_id: u32,
        chunk_sha_hex: &'a str,
        cancel: &'a AtomicBool,
    ) -> BoxFuture<'a, Result<Vec<u8>, SteamError>>;

    fn register_auth_token(&self, _depot_id: u32, _host: &str, _token: &str) {}

    fn clear_auth_token(&self, _depot_id: u32, _host: &str) {}
}

pub(crate) fn append_cdn_token(base_url: &str, token: Option<&str>) -> String {
    let Some(tok) = token.map(str::trim).filter(|t| !t.is_empty()) else {
        return base_url.to_string();
    };
    if tok.starts_with('?') || tok.starts_with('&') {
        format!("{base_url}{tok}")
    } else {
        format!("{base_url}?{tok}")
    }
}

/// Best-effort pre-population of CDN auth tokens for top CDN hosts before chunk fetches.
pub async fn prefetch_cdn_auth_tokens(
    app_id: u32,
    depot_id: u32,
    servers: &[CdnServer],
    backend: &dyn SteamBackend,
    cdn: &dyn CdnTransport,
) {
    for srv in servers.iter().take(4) {
        if let Ok(Some(tok)) = backend.fetch_cdn_auth_token(app_id, depot_id, &srv.host).await {
            cdn.register_auth_token(depot_id, &srv.host, &tok);
        }
    }
}

const CDN_TOKEN_TTL: Duration = Duration::from_secs(240);
const CDN_SERVERS_TTL: Duration = Duration::from_secs(300);

/// Filters and ranks `ContentServerDirectory.GetServersForSteamPipe#1` protobuf entries,
/// excluding Steam China (`steamchina`) / app-restricted servers while preserving
/// international-issued domestic high-speed cache hosts.
pub fn parse_cdn_servers_from_steampipe_proto(data: &[u8]) -> Result<Vec<CdnServer>, SteamError> {
    let items = decode_get_servers_for_steampipe_resp(data)?;
    let mut out = Vec::new();
    for item in items {
        if item.steam_china_only || !item.allowed_app_ids.is_empty() {
            continue;
        }
        let host = if !item.vhost.trim().is_empty() {
            item.vhost.trim()
        } else {
            item.host.trim()
        };
        if host.is_empty() || is_steam_china_cdn_host(host) {
            continue;
        }
        if !item.server_type.is_empty()
            && !item.server_type.eq_ignore_ascii_case("SteamCache")
            && !item.server_type.eq_ignore_ascii_case("CDN")
            && !item.server_type.eq_ignore_ascii_case("OpenCache")
        {
            continue;
        }
        let https_supported = !item.https_support.eq_ignore_ascii_case("unavailable");
        let load_weight = if item.load >= 0 { item.load } else { 0 };
        let priority = (item.weighted_load * 10.0) as i32 + load_weight + if item.preferred_server { -500 } else { 0 };
        out.push(CdnServer {
            host: host.to_string(),
            https_supported,
            priority,
        });
    }
    out.sort_by_key(|s| (!s.https_supported, s.priority));
    Ok(out)
}

/// Live `reqwest` (`rustls` + `ring`) CDN chunk downloader with instant cancellation support.
pub struct HttpCdnTransport {
    clients: Vec<(&'static str, reqwest::Client)>,
    tokens: StdMutex<HashMap<(u32, String), (String, Instant)>>,
}

impl HttpCdnTransport {
    pub fn new() -> Result<Self, SteamError> {
        super::ensure_crypto_provider();
        let mut clients = Vec::new();
        if let Ok(c) = super::build_steam_http_client_with_timeouts(3, 15, true, false) {
            clients.push(("direct_v4", c));
        }
        if let Ok(c) = super::build_steam_http_client_with_timeouts(3, 15, false, false) {
            clients.push(("direct_dual", c));
        }
        if let Ok(c) = super::build_steam_http_client_with_timeouts(3, 15, false, true) {
            clients.push(("env_proxy", c));
        }
        if clients.is_empty() {
            return Err(SteamError::Network(
                "cdn http client init: all transport modes failed".to_string(),
            ));
        }
        Ok(Self {
            clients,
            tokens: StdMutex::new(HashMap::new()),
        })
    }
}

impl CdnTransport for HttpCdnTransport {
    fn register_auth_token(&self, depot_id: u32, host: &str, token: &str) {
        if token.is_empty() {
            return;
        }
        if let Ok(mut guard) = self.tokens.lock() {
            guard.insert((depot_id, host.to_string()), (token.to_string(), Instant::now()));
        }
    }

    fn clear_auth_token(&self, depot_id: u32, host: &str) {
        if let Ok(mut guard) = self.tokens.lock() {
            guard.remove(&(depot_id, host.to_string()));
        }
    }

    fn fetch_chunk<'a>(
        &'a self,
        server: &'a CdnServer,
        depot_id: u32,
        chunk_sha_hex: &'a str,
        cancel: &'a AtomicBool,
    ) -> BoxFuture<'a, Result<Vec<u8>, SteamError>> {
        Box::pin(async move {
            if cancel.load(Ordering::SeqCst) {
                return Err(SteamError::Cancelled);
            }
            let scheme = if server.https_supported { "https" } else { "http" };
            let base_url = format!("{scheme}://{}/depot/{depot_id}/chunk/{chunk_sha_hex}", server.host);
            let tok = self.tokens.lock().ok().and_then(|mut g| {
                let key = (depot_id, server.host.clone());
                if let Some((t, at)) = g.get(&key) {
                    if at.elapsed() < CDN_TOKEN_TTL {
                        return Some(t.clone());
                    }
                    g.remove(&key);
                }
                None
            });
            let url = append_cdn_token(&base_url, tok.as_deref());

            let cancel_fut = async {
                loop {
                    if cancel.load(Ordering::SeqCst) {
                        return;
                    }
                    tokio::time::sleep(Duration::from_millis(25)).await;
                }
            };

            let is_cdn_host = !server.host.ends_with("steampowered.com");
            let ordered: Vec<&(&'static str, reqwest::Client)> = if super::has_env_proxy() && !is_cdn_host {
                let mut v: Vec<_> = self.clients.iter().filter(|(m, _)| *m == "env_proxy").collect();
                v.extend(self.clients.iter().filter(|(m, _)| *m != "env_proxy"));
                v
            } else {
                self.clients.iter().collect()
            };

            tokio::select! {
                _ = cancel_fut => Err(SteamError::Cancelled),
                res = async {
                    let mut last_err = format!("CDN chunk GET failed ({})", server.host);
                    for (mode, client) in ordered {
                        match client.get(&url).send().await {
                            Ok(resp) => {
                                let status = resp.status();
                                if status.as_u16() == 401 || status.as_u16() == 403 {
                                    self.clear_auth_token(depot_id, &server.host);
                                    return Err(SteamError::AuthRequired(format!(
                                        "CDN {} returned HTTP {status} (token expired)",
                                        server.host
                                    )));
                                }
                                if !status.is_success() {
                                    return Err(SteamError::Network(format!(
                                        "CDN {} returned HTTP {status}",
                                        server.host
                                    )));
                                }
                                match resp.bytes().await {
                                    Ok(bytes) => return Ok(bytes.to_vec()),
                                    Err(e) => {
                                        last_err = format!(
                                            "CDN body read failed ({}/{mode}): {}",
                                            server.host,
                                            super::format_reqwest_error(&e)
                                        );
                                    }
                                }
                            }
                            Err(e) => {
                                last_err = format!(
                                    "CDN chunk GET failed ({}/{mode}): {}",
                                    server.host,
                                    super::format_reqwest_error(&e)
                                );
                            }
                        }
                    }
                    Err(SteamError::Network(last_err))
                } => res
            }
        })
    }
}

type WsStream = tokio_tungstenite::WebSocketStream<tokio_rustls::client::TlsStream<TcpStream>>;

struct CmConnectionState {
    ws: WsStream,
    steam_id: u64,
    client_session_id: i32,
    job_seq: u64,
    last_used: Instant,
}

/// Diagnostic summary returned by `LiveSteamCmBackend::probe_live_cm_anonymous`.
#[derive(Clone, Debug, PartialEq)]
pub struct LiveCmProbeReport {
    pub directory_hosts: Vec<String>,
    pub connected_endpoint: String,
    pub logon_eresult: i32,
    pub heartbeat_secs: i32,
    pub assigned_steam_id: u64,
    pub client_session_id: i32,
    pub multi_envelopes_seen: usize,
    pub multi_subpackets_seen: usize,
    pub pics_app_name: Option<String>,
    pub qr_challenge_url: Option<String>,
    pub qr_client_id: u64,
}

struct PooledCmEntry {
    backend: Arc<LiveSteamCmBackend>,
    last_acquired: Instant,
}

static CM_SESSION_POOL: OnceLock<StdMutex<HashMap<u64, PooledCmEntry>>> = OnceLock::new();

fn cm_pool() -> &'static StdMutex<HashMap<u64, PooledCmEntry>> {
    CM_SESSION_POOL.get_or_init(|| StdMutex::new(HashMap::new()))
}

/// Returns a pooled `LiveSteamCmBackend` keyed by canonical `steam_id`, reusing open CM sockets
/// when clicking across multiple owned/store games in the Steam UI.
pub fn acquire_shared_cm_backend(session: SteamSession) -> Result<Arc<LiveSteamCmBackend>, SteamError> {
    if SteamConnectionGate::global().is_held_for_dock() {
        return Err(SteamError::InvalidInput(
            "Steam CM connection held for OnlineMadeiraDock".to_string(),
        ));
    }
    let key = resolve_session_steam_id(&session);
    if key == 0 {
        return LiveSteamCmBackend::new(session).map(Arc::new);
    }
    if let Ok(mut pool) = cm_pool().lock() {
        pool.retain(|_, entry| entry.last_acquired.elapsed() < CM_POOL_TTL);
        if let Some(entry) = pool.get_mut(&key) {
            entry.last_acquired = Instant::now();
            entry.backend.sync_session(session);
            return Ok(Arc::clone(&entry.backend));
        }
        let backend = Arc::new(LiveSteamCmBackend::new(session)?);
        pool.insert(
            key,
            PooledCmEntry {
                backend: Arc::clone(&backend),
                last_acquired: Instant::now(),
            },
        );
        return Ok(backend);
    }
    LiveSteamCmBackend::new(session).map(Arc::new)
}

/// Live Steam CM WebSocket + WebAPI client using pure-Rust `tokio-rustls` (`ring`).
pub struct LiveSteamCmBackend {
    session: StdMutex<SteamSession>,
    session_refreshed: AtomicBool,
    http_clients: Vec<(&'static str, reqwest::Client)>,
    cdn_clients: Vec<(&'static str, reqwest::Client)>,
    webapi_base_url: String,
    conn: Mutex<Option<CmConnectionState>>,
    cell_id: AtomicU32,
    cdn_tokens: StdMutex<HashMap<(u32, String), (String, Instant)>>,
    cached_cdn_servers: StdMutex<Option<(Vec<CdnServer>, Instant)>>,
    claimed_free_apps: StdMutex<HashSet<u32>>,
    cached_friends_list: StdMutex<Option<Vec<(u64, u32)>>>,
    cached_personas: StdMutex<HashMap<u64, super::proto::SteamFriendPersona>>,
    cached_license_packages: StdMutex<Option<Vec<u32>>>,
}

impl LiveSteamCmBackend {
    pub fn new(session: SteamSession) -> Result<Self, SteamError> {
        super::ensure_crypto_provider();
        let mut http_clients = Vec::new();
        if let Ok(c) = super::build_steam_http_client_with_timeouts(4, 8, true, false) {
            http_clients.push(("direct_v4", c));
        }
        if let Ok(c) = super::build_steam_http_client_with_timeouts(4, 8, false, false) {
            http_clients.push(("direct_dual", c));
        }
        if let Ok(c) = super::build_steam_http_client_with_timeouts(4, 8, false, true) {
            http_clients.push(("env_proxy", c));
        }
        let mut cdn_clients = Vec::new();
        if let Ok(c) = super::build_steam_http_client_with_timeouts(3, 15, true, false) {
            cdn_clients.push(("direct_v4", c));
        }
        if let Ok(c) = super::build_steam_http_client_with_timeouts(3, 15, false, false) {
            cdn_clients.push(("direct_dual", c));
        }
        if let Ok(c) = super::build_steam_http_client_with_timeouts(3, 15, false, true) {
            cdn_clients.push(("env_proxy", c));
        }
        if http_clients.is_empty() || cdn_clients.is_empty() {
            return Err(SteamError::Network(
                "cm http client init: all transport modes failed".to_string(),
            ));
        }
        let mut normalized = session;
        let resolved_id = resolve_session_steam_id(&normalized);
        if normalized.steam_id == 0 && resolved_id != 0 {
            normalized.steam_id = resolved_id;
        }
        Ok(Self {
            session: StdMutex::new(normalized),
            session_refreshed: AtomicBool::new(false),
            http_clients,
            cdn_clients,
            webapi_base_url: "https://api.steampowered.com".to_string(),
            conn: Mutex::new(None),
            cell_id: AtomicU32::new(0),
            cdn_tokens: StdMutex::new(HashMap::new()),
            cached_cdn_servers: StdMutex::new(None),
            claimed_free_apps: StdMutex::new(HashSet::new()),
            cached_friends_list: StdMutex::new(None),
            cached_personas: StdMutex::new(HashMap::new()),
            cached_license_packages: StdMutex::new(None),
        })
    }

    pub fn cell_id(&self) -> u32 {
        self.cell_id.load(Ordering::Relaxed)
    }

    fn capture_friends_packet(&self, pkt: &ProtoPacket) {
        if pkt.emsg == EMSG_CLIENT_FRIENDS_LIST {
            if let Ok(list) = decode_client_friends_list(&pkt.body) {
                if let Ok(mut g) = self.cached_friends_list.lock() {
                    *g = Some(list);
                }
            }
        } else if pkt.emsg == EMSG_CLIENT_PERSONA_STATE {
            if let Ok(personas) = decode_client_persona_state(&pkt.body) {
                if let Ok(mut g) = self.cached_personas.lock() {
                    for p in personas {
                        g.insert(p.steam_id, p);
                    }
                }
            }
        } else if pkt.emsg == EMSG_CLIENT_LICENSE_LIST {
            if let Ok((eresult, packages)) = decode_client_license_list_resp(&pkt.body) {
                if eresult == 1 && !packages.is_empty() {
                    if let Ok(mut g) = self.cached_license_packages.lock() {
                        *g = Some(packages);
                    }
                }
            }
        }
    }

    pub fn with_webapi_base_url(mut self, base_url: impl Into<String>) -> Self {
        let trimmed = base_url.into().trim_end_matches('/').to_string();
        if !trimmed.is_empty() {
            self.webapi_base_url = trimmed;
        }
        self
    }

    pub fn current_session(&self) -> SteamSession {
        self.session.lock().map(|g| g.clone()).unwrap_or_default()
    }

    pub fn take_refreshed_session(&self) -> Option<SteamSession> {
        if self.session_refreshed.swap(false, Ordering::AcqRel) {
            Some(self.current_session())
        } else {
            None
        }
    }

    pub fn sync_session(&self, incoming: SteamSession) {
        let mut normalized = incoming;
        let resolved_id = resolve_session_steam_id(&normalized);
        if normalized.steam_id == 0 && resolved_id != 0 {
            normalized.steam_id = resolved_id;
        }
        let cm_token_changed = if let Ok(mut guard) = self.session.lock() {
            let changed = !normalized.refresh_token.trim().is_empty()
                && guard.refresh_token.trim() != normalized.refresh_token.trim();
            if !guard.account_name.is_empty() && normalized.account_name.is_empty() {
                normalized.account_name = guard.account_name.clone();
            }
            if !guard.refresh_token.is_empty() && normalized.refresh_token.is_empty() {
                normalized.refresh_token = guard.refresh_token.clone();
            }
            if guard.access_token != normalized.access_token && !normalized.access_token.is_empty() {
                guard.access_token = normalized.access_token.clone();
            }
            if changed {
                *guard = normalized;
            }
            changed
        } else {
            false
        };
        if cm_token_changed {
            if let Ok(mut g) = self.cached_license_packages.lock() {
                *g = None;
            }
            if let Ok(mut c) = self.conn.try_lock() {
                *c = None;
            }
        }
    }

    async fn http_get_bytes_from(
        &self,
        clients: &[(&'static str, reqwest::Client)],
        cand_url: &str,
        label: &str,
    ) -> Result<Vec<u8>, SteamError> {
        let mut last_err = format!("{label} failed: no HTTP client");
        let prefer_proxy = super::has_env_proxy()
            && (cand_url.contains("api.steampowered.com")
                || cand_url.starts_with(&self.webapi_base_url));
        let ordered: Vec<&(&'static str, reqwest::Client)> = if prefer_proxy {
            let mut v: Vec<_> = clients.iter().filter(|(m, _)| *m == "env_proxy").collect();
            v.extend(clients.iter().filter(|(m, _)| *m != "env_proxy"));
            v
        } else {
            clients.iter().collect()
        };
        for (mode, client) in ordered {
            match client.get(cand_url).send().await {
                Ok(resp) => {
                    let status = resp.status();
                    if !status.is_success() {
                        if status.is_server_error() || status.as_u16() == 429 {
                            last_err = format!("{label} ({mode}) HTTP {status}");
                            continue;
                        }
                        return Err(SteamError::Network(format!("{label} HTTP {status}")));
                    }
                    match resp.bytes().await {
                        Ok(b) => return Ok(b.to_vec()),
                        Err(e) => {
                            last_err = format!(
                                "{label} ({mode}) body read failed: {}",
                                super::format_reqwest_error(&e)
                            );
                        }
                    }
                }
                Err(e) => {
                    last_err = format!(
                        "{label} ({mode}) failed: {}",
                        super::format_reqwest_error(&e)
                    );
                }
            }
        }
        Err(SteamError::Network(last_err))
    }

    async fn http_get_bytes_with_clients(&self, cand_url: &str, label: &str) -> Result<Vec<u8>, SteamError> {
        self.http_get_bytes_from(&self.http_clients, cand_url, label)
            .await
    }

    async fn http_get_cdn_bytes(&self, url: &str, label: &str) -> Result<Vec<u8>, SteamError> {
        self.http_get_bytes_from(&self.cdn_clients, url, label).await
    }

    async fn http_get_bytes(&self, url: &str, label: &str) -> Result<Vec<u8>, SteamError> {
        // Strictly use international Steam endpoints; never fall back to api.steamchina.com.
        self.http_get_bytes_with_clients(url, label).await
    }

    async fn http_get_json(&self, url: &str, label: &str) -> Result<serde_json::Value, SteamError> {
        let bytes = self.http_get_bytes(url, label).await?;
        serde_json::from_slice(&bytes)
            .map_err(|e| SteamError::Protocol(format!("{label} JSON parse: {e}")))
    }

    async fn get_cm_hosts(&self) -> Result<Vec<String>, SteamError> {
        let url = format!(
            "{}/ISteamDirectory/GetCMListForConnect/v1/?cmtype=websockets&maxcount=20&realm=steamglobal",
            self.webapi_base_url
        );
        let mut filtered = Vec::new();
        if let Ok(bytes) = self.http_get_bytes_with_clients(&url, "GetCMListForConnect").await {
            if let Ok(val) = serde_json::from_slice::<serde_json::Value>(&bytes) {
                filtered = parse_international_cm_serverlist(&val);
            }
        }
        for &fb in FALLBACK_INTERNATIONAL_CM_HOSTS {
            if !filtered.iter().any(|h| h.eq_ignore_ascii_case(fb)) {
                filtered.push(fb.to_string());
            }
        }
        Ok(filtered)
    }

    /// Public read-only CM WebSocket directory query.
    pub async fn fetch_cm_websocket_hosts(&self) -> Result<Vec<String>, SteamError> {
        self.get_cm_hosts().await
    }

    async fn wait_for_emsg_counted_with_sink<F>(
        ws: &mut WsStream,
        target_emsgs: &[u32],
        target_job: Option<u64>,
        multi_envelopes: &mut usize,
        multi_subpackets: &mut usize,
        mut on_other: F,
    ) -> Result<ProtoPacket, SteamError>
    where
        F: FnMut(&ProtoPacket),
    {
        loop {
            let msg = ws
                .next()
                .await
                .ok_or_else(|| SteamError::Network("Steam CM websocket closed".to_string()))?
                .map_err(|e| SteamError::Network(format!("Steam CM websocket read: {e}")))?;

            let data = match msg {
                Message::Binary(b) => b.to_vec(),
                Message::Ping(p) => {
                    let _ = ws.send(Message::Pong(p)).await;
                    continue;
                }
                Message::Close(_) => {
                    return Err(SteamError::Network("Steam CM closed connection".to_string()));
                }
                _ => continue,
            };

            let pkt = ProtoPacket::decode(&data)?;
            if pkt.emsg == EMSG_MULTI {
                let mut queue: VecDeque<(ProtoPacket, u8)> = VecDeque::new();
                queue.push_back((pkt, 0));
                let mut found: Option<ProtoPacket> = None;
                while let Some((cur, depth)) = queue.pop_front() {
                    if cur.emsg == EMSG_MULTI {
                        if depth >= 4 {
                            continue;
                        }
                        *multi_envelopes += 1;
                        let subs = unpack_cmsg_multi(&cur.body)?;
                        *multi_subpackets += subs.len();
                        for sub_raw in subs {
                            if sub_raw.len() < 8 {
                                continue;
                            }
                            let sub_pkt = ProtoPacket::decode(&sub_raw)?;
                            if sub_pkt.emsg == EMSG_MULTI {
                                queue.push_back((sub_pkt, depth + 1));
                            } else if found.is_none()
                                && target_emsgs.contains(&sub_pkt.emsg)
                                && target_job.map_or(true, |j| {
                                    sub_pkt.header.jobid_target == j || sub_pkt.header.jobid_target == 0
                                })
                            {
                                found = Some(sub_pkt);
                            } else {
                                on_other(&sub_pkt);
                            }
                        }
                    }
                }
                if let Some(hit) = found {
                    return Ok(hit);
                }
            } else if target_emsgs.contains(&pkt.emsg)
                && target_job.map_or(true, |j| pkt.header.jobid_target == j || pkt.header.jobid_target == 0)
            {
                return Ok(pkt);
            } else {
                on_other(&pkt);
            }
        }
    }

    async fn wait_for_emsg_counted(
        ws: &mut WsStream,
        target_emsgs: &[u32],
        target_job: Option<u64>,
        multi_envelopes: &mut usize,
        multi_subpackets: &mut usize,
    ) -> Result<ProtoPacket, SteamError> {
        Self::wait_for_emsg_counted_with_sink(
            ws,
            target_emsgs,
            target_job,
            multi_envelopes,
            multi_subpackets,
            |_| {},
        )
        .await
    }

    /// Executes a read-only live protocol probe against Valve's CM directory, TLS WebSocket,
    /// anonymous `ClientLogon`, `EMsg::Multi` unpacking, anonymous PICS query, and QR challenge RPC.
    pub async fn probe_live_cm_anonymous(&self) -> Result<LiveCmProbeReport, SteamError> {
        let hosts = self.get_cm_hosts().await?;
        let connector = Self::build_rustls_connector()?;
        let mut last_err = "no CM hosts reachable".to_string();

        for endpoint in &hosts {
            let (host, port) = if let Some((h, p)) = endpoint.split_once(':') {
                (h.to_string(), p.parse::<u16>().unwrap_or(443))
            } else {
                (endpoint.clone(), 443)
            };

            let Ok(Ok(tcp)) =
                tokio::time::timeout(Duration::from_secs(6), TcpStream::connect((host.as_str(), port)))
                    .await
            else {
                last_err = format!("TCP connect failed to {endpoint}");
                continue;
            };
            let Ok(server_name) = rustls::pki_types::ServerName::try_from(host.clone()) else {
                continue;
            };
            let Ok(Ok(tls)) =
                tokio::time::timeout(Duration::from_secs(6), connector.connect(server_name, tcp)).await
            else {
                last_err = format!("TLS handshake failed to {endpoint}");
                continue;
            };

            let ws_url = format!("wss://{endpoint}/cmsocket/");
            let Ok(Ok((mut ws, _))) =
                tokio::time::timeout(Duration::from_secs(6), tokio_tungstenite::client_async(ws_url, tls))
                    .await
            else {
                last_err = format!("WebSocket upgrade failed to {endpoint}");
                continue;
            };

            let logon_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_LOGON,
                header: CMsgProtoBufHeader {
                    steamid: ANON_STEAM_ID,
                    client_sessionid: 0,
                    ..Default::default()
                },
                body: encode_client_logon("", ""),
            };
            if ws.send(Message::Binary(logon_pkt.encode().into())).await.is_err() {
                last_err = format!("anonymous ClientLogon send failed on {endpoint}");
                continue;
            }

            let mut multi_envelopes = 0usize;
            let mut multi_subpackets = 0usize;
            let logon_resp = tokio::time::timeout(
                Duration::from_secs(12),
                Self::wait_for_emsg_counted(
                    &mut ws,
                    &[EMSG_CLIENT_LOGON_RESPONSE],
                    None,
                    &mut multi_envelopes,
                    &mut multi_subpackets,
                ),
            )
            .await
            .map_err(|_| SteamError::Network("anonymous ClientLogon timed out".to_string()))??;

            let (eresult, hb, assigned_id) = decode_client_logon_resp(&logon_resp.body)?;
            let session_id = logon_resp.header.client_sessionid;
            let steam_id = if assigned_id != 0 {
                assigned_id
            } else {
                logon_resp.header.steamid
            };
            if eresult != 1 {
                return Err(SteamError::Protocol(format!(
                    "anonymous CM logon rejected on {endpoint} (EResult={eresult})"
                )));
            }

            // Query public PICS appinfo for Team Fortress 2 (440) to exercise real EMsg::Multi + Protobuf RPC
            let mut pics_app_name = None;
            let tok_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_PICS_ACCESS_TOKEN_REQ,
                header: CMsgProtoBufHeader {
                    steamid: steam_id,
                    client_sessionid: session_id,
                    jobid_source: 1,
                    ..Default::default()
                },
                body: encode_pics_access_token_req(440),
            };
            if ws.send(Message::Binary(tok_pkt.encode().into())).await.is_ok() {
                if let Ok(Ok(tok_resp)) = tokio::time::timeout(
                    Duration::from_secs(8),
                    Self::wait_for_emsg_counted(
                        &mut ws,
                        &[EMSG_CLIENT_PICS_ACCESS_TOKEN_RESP],
                        Some(1),
                        &mut multi_envelopes,
                        &mut multi_subpackets,
                    ),
                )
                .await
                {
                    let tok = decode_pics_access_token_resp(&tok_resp.body).ok().flatten();
                    let info_pkt = ProtoPacket {
                        emsg: EMSG_CLIENT_PICS_PRODUCT_INFO_REQ,
                        header: CMsgProtoBufHeader {
                            steamid: steam_id,
                            client_sessionid: session_id,
                            jobid_source: 2,
                            ..Default::default()
                        },
                        body: encode_pics_product_info_req(440, tok),
                    };
                    if ws.send(Message::Binary(info_pkt.encode().into())).await.is_ok() {
                        if let Ok(Ok(info_resp)) = tokio::time::timeout(
                            Duration::from_secs(10),
                            Self::wait_for_emsg_counted(
                                &mut ws,
                                &[EMSG_CLIENT_PICS_PRODUCT_INFO_RESP],
                                Some(2),
                                &mut multi_envelopes,
                                &mut multi_subpackets,
                            ),
                        )
                        .await
                        {
                            if let Ok(Some(vdf)) = decode_pics_product_info_vdf(&info_resp.body) {
                                let app = parse_pics_appinfo_vdf(440, &vdf);
                                if !app.name.is_empty() {
                                    pics_app_name = Some(app.name);
                                }
                            }
                        }
                    }
                }
            }

            // Request QR login challenge over CM ServiceMethod using the active anonymous session
            let mut qr_challenge_url = None;
            let mut qr_client_id = 0u64;
            let qr_pkt = ProtoPacket {
                emsg: EMSG_SERVICE_METHOD_CALL_FROM_CLIENT,
                header: CMsgProtoBufHeader {
                    steamid: steam_id,
                    client_sessionid: session_id,
                    jobid_source: 3,
                    target_job_name: "Authentication.BeginAuthSessionViaQR#1".to_string(),
                    ..Default::default()
                },
                body: super::proto::encode_begin_auth_qr_req("MachBox Probe"),
            };
            if ws.send(Message::Binary(qr_pkt.encode().into())).await.is_ok() {
                if let Ok(Ok(qr_resp)) = tokio::time::timeout(
                    Duration::from_secs(8),
                    Self::wait_for_emsg_counted(
                        &mut ws,
                        &[EMSG_SERVICE_METHOD_RESPONSE],
                        Some(3),
                        &mut multi_envelopes,
                        &mut multi_subpackets,
                    ),
                )
                .await
                {
                    if let Ok(decoded_qr) = BeginAuthViaQrResponse::decode(&qr_resp.body) {
                        if !decoded_qr.challenge_url.is_empty() {
                            qr_client_id = decoded_qr.client_id;
                            qr_challenge_url = Some(decoded_qr.challenge_url);
                        }
                    }
                }
            }

            let _ = ws.close(None).await;
            let connected_endpoint = endpoint.clone();
            return Ok(LiveCmProbeReport {
                directory_hosts: hosts,
                connected_endpoint,
                logon_eresult: eresult,
                heartbeat_secs: hb,
                assigned_steam_id: steam_id,
                client_session_id: session_id,
                multi_envelopes_seen: multi_envelopes,
                multi_subpackets_seen: multi_subpackets,
                pics_app_name,
                qr_challenge_url,
                qr_client_id,
            });
        }

        Err(SteamError::Network(last_err))
    }

    /// Queries public PICS `appinfo` VDF for `app_id` over an anonymous CM WebSocket session.
    pub async fn fetch_pics_appinfo_anonymous(&self, app_id: u32) -> Result<PicsAppInfo, SteamError> {
        let hosts = self.get_cm_hosts().await?;
        let connector = Self::build_rustls_connector()?;
        let mut last_err = "no CM hosts reachable".to_string();

        for endpoint in &hosts {
            let (host, port) = if let Some((h, p)) = endpoint.split_once(':') {
                (h.to_string(), p.parse::<u16>().unwrap_or(443))
            } else {
                (endpoint.clone(), 443)
            };
            let Ok(Ok(tcp)) =
                tokio::time::timeout(Duration::from_secs(6), TcpStream::connect((host.as_str(), port)))
                    .await
            else {
                last_err = format!("TCP connect failed to {endpoint}");
                continue;
            };
            let Ok(server_name) = rustls::pki_types::ServerName::try_from(host.clone()) else {
                continue;
            };
            let Ok(Ok(tls)) =
                tokio::time::timeout(Duration::from_secs(6), connector.connect(server_name, tcp)).await
            else {
                last_err = format!("TLS handshake failed to {endpoint}");
                continue;
            };
            let ws_url = format!("wss://{endpoint}/cmsocket/");
            let Ok(Ok((mut ws, _))) =
                tokio::time::timeout(Duration::from_secs(6), tokio_tungstenite::client_async(ws_url, tls))
                    .await
            else {
                last_err = format!("WebSocket upgrade failed to {endpoint}");
                continue;
            };
            let logon_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_LOGON,
                header: CMsgProtoBufHeader {
                    steamid: ANON_STEAM_ID,
                    client_sessionid: 0,
                    ..Default::default()
                },
                body: encode_client_logon("", ""),
            };
            if ws.send(Message::Binary(logon_pkt.encode().into())).await.is_err() {
                last_err = format!("anonymous ClientLogon send failed on {endpoint}");
                continue;
            }
            let logon_resp = tokio::time::timeout(
                Duration::from_secs(12),
                Self::wait_for_emsg(&mut ws, EMSG_CLIENT_LOGON_RESPONSE, None),
            )
            .await
            .map_err(|_| SteamError::Network("anonymous ClientLogon timed out".to_string()))??;
            let (eresult, _hb, assigned_id) = decode_client_logon_resp(&logon_resp.body)?;
            if eresult != 1 {
                last_err = format!("anonymous CM logon rejected on {endpoint} (EResult={eresult})");
                continue;
            }
            let session_id = logon_resp.header.client_sessionid;
            let steam_id = if assigned_id != 0 {
                assigned_id
            } else {
                logon_resp.header.steamid
            };
            let tok_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_PICS_ACCESS_TOKEN_REQ,
                header: CMsgProtoBufHeader {
                    steamid: steam_id,
                    client_sessionid: session_id,
                    jobid_source: 1,
                    ..Default::default()
                },
                body: encode_pics_access_token_req(app_id),
            };
            ws.send(Message::Binary(tok_pkt.encode().into()))
                .await
                .map_err(|e| SteamError::Network(format!("PICS token send failed: {e}")))?;
            let tok_resp = tokio::time::timeout(
                Duration::from_secs(8),
                Self::wait_for_emsg(&mut ws, EMSG_CLIENT_PICS_ACCESS_TOKEN_RESP, Some(1)),
            )
            .await
            .map_err(|_| SteamError::Network("PICS token timed out".to_string()))??;
            let tok = decode_pics_access_token_resp(&tok_resp.body).ok().flatten();

            let info_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_PICS_PRODUCT_INFO_REQ,
                header: CMsgProtoBufHeader {
                    steamid: steam_id,
                    client_sessionid: session_id,
                    jobid_source: 2,
                    ..Default::default()
                },
                body: encode_pics_product_info_req(app_id, tok),
            };
            ws.send(Message::Binary(info_pkt.encode().into()))
                .await
                .map_err(|e| SteamError::Network(format!("PICS info send failed: {e}")))?;
            let info_resp = tokio::time::timeout(
                Duration::from_secs(10),
                Self::wait_for_emsg(&mut ws, EMSG_CLIENT_PICS_PRODUCT_INFO_RESP, Some(2)),
            )
            .await
            .map_err(|_| SteamError::Network("PICS info timed out".to_string()))??;
            let _ = ws.close(None).await;
            let vdf = decode_pics_product_info_vdf(&info_resp.body)?.ok_or_else(|| {
                SteamError::Protocol(format!("PICS returned empty appinfo VDF for app {app_id}"))
            })?;
            return Ok(parse_pics_appinfo_vdf(app_id, &vdf));
        }
        Err(SteamError::Network(last_err))
    }

    fn build_rustls_connector() -> Result<TlsConnector, SteamError> {
        let mut root_store = rustls::RootCertStore::empty();
        root_store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        let cfg = rustls::ClientConfig::builder_with_provider(Arc::new(super::ring_crypto_provider()))
            .with_safe_default_protocol_versions()
            .map_err(|e| SteamError::Network(format!("rustls protocol init: {e}")))?
            .with_root_certificates(root_store)
            .with_no_client_auth();
        Ok(TlsConnector::from(Arc::new(cfg)))
    }

    async fn connect_once_with_token(
        &self,
        hosts: &[String],
        connector: &TlsConnector,
        steam_id: u64,
        account_name: &str,
        token: &str,
    ) -> Result<(WsStream, i32, u64, u32), (bool, SteamError)> {
        let mut last_err = SteamError::Network("no CM hosts reachable".to_string());
        for endpoint in hosts {
            let (host, port) = if let Some((h, p)) = endpoint.split_once(':') {
                (h.to_string(), p.parse::<u16>().unwrap_or(443))
            } else {
                (endpoint.clone(), 443)
            };

            let Ok(Ok(tcp)) =
                tokio::time::timeout(Duration::from_secs(6), TcpStream::connect((host.as_str(), port)))
                    .await
            else {
                last_err = SteamError::Network(format!("TCP connect failed to {endpoint}"));
                continue;
            };
            let Ok(server_name) = rustls::pki_types::ServerName::try_from(host.clone()) else {
                continue;
            };
            let Ok(Ok(tls)) =
                tokio::time::timeout(Duration::from_secs(6), connector.connect(server_name, tcp)).await
            else {
                last_err = SteamError::Network(format!("TLS handshake failed to {endpoint}"));
                continue;
            };

            let ws_url = format!("wss://{endpoint}/cmsocket/");
            let Ok(Ok((mut ws, _))) =
                tokio::time::timeout(Duration::from_secs(6), tokio_tungstenite::client_async(ws_url, tls))
                    .await
            else {
                last_err = SteamError::Network(format!("WebSocket upgrade failed to {endpoint}"));
                continue;
            };

            // Unique logon instance tag per connection so concurrent/reconnected CMs don't collide.
            let seq = LOGON_INSTANCE_SEQ.fetch_add(1, Ordering::Relaxed);
            let now_salt = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.subsec_nanos())
                .unwrap_or(seq);
            let unique_ip = (0x0A00_0000u32 | ((seq ^ now_salt) & 0x00FF_FFFFu32).max(1)) ^ 0xBAAD_F00Du32;
            let machine_id_bytes = format!("machbox-ios-{steam_id:x}-{seq}");

            // First frame after WebSocket upgrade must be EMsg::ClientLogon (5514 | 0x80000000).
            let logon_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_LOGON,
                header: CMsgProtoBufHeader {
                    steamid: steam_id,
                    client_sessionid: 0,
                    ..Default::default()
                },
                body: encode_client_logon_with_options(&ClientLogonOptions {
                    account_name,
                    access_token: token,
                    machine_name: "MachBox-iOS",
                    machine_id: machine_id_bytes.as_bytes(),
                    obfuscated_private_ip_v4: unique_ip,
                    client_os_type: 16,
                }),
            };
            if ws.send(Message::Binary(logon_pkt.encode().into())).await.is_err() {
                last_err = SteamError::Network(format!("ClientLogon send failed on {endpoint}"));
                continue;
            }

            let logon_resp = match tokio::time::timeout(
                Duration::from_secs(12),
                Self::wait_for_emsg_counted_with_sink(
                    &mut ws,
                    &[EMSG_CLIENT_LOGON_RESPONSE],
                    None,
                    &mut 0,
                    &mut 0,
                    |other| self.capture_friends_packet(other),
                ),
            )
            .await
            {
                Ok(Ok(pkt)) => pkt,
                Ok(Err(e)) => {
                    last_err = e;
                    continue;
                }
                Err(_) => {
                    last_err = SteamError::Network(format!("ClientLogon timed out on {endpoint}"));
                    continue;
                }
            };

            let (eresult, _hb, assigned_id, cell_id) =
                decode_client_logon_resp_with_cell(&logon_resp.body).map_err(|e| (false, e))?;
            if eresult == 48 {
                // EResult::TryAnotherCM -> rotate to next CM server
                last_err = SteamError::Network(format!("CM {endpoint} asked TryAnotherCM (48)"));
                continue;
            }
            if eresult != 1 {
                let _ = ws.close(None).await;
                let token_rejected = matches!(eresult, 5 | 15 | 63);
                return Err((
                    token_rejected,
                    SteamError::AuthRequired(format!(
                        "Steam CM logon rejected (EResult={eresult})"
                    )),
                ));
            }

            let session_id = logon_resp.header.client_sessionid;
            let final_steam_id = if assigned_id != 0 { assigned_id } else { steam_id };
            return Ok((ws, session_id, final_steam_id, cell_id));
        }

        Err((false, last_err))
    }

    async fn ensure_connected<'a>(
        &'a self,
        guard: &'a mut Option<CmConnectionState>,
    ) -> Result<&'a mut CmConnectionState, SteamError> {
        if let Some(ref mut existing) = guard {
            if existing.last_used.elapsed() < CM_IDLE_TIMEOUT {
                existing.last_used = Instant::now();
                return Ok(guard.as_mut().expect("active CM state"));
            }
            // IMPORTANT: Never send EMsg::ClientLogOff (706) during idle recycle / teardown —
            // Valve servers treat ClientLogOff on a JWT-authenticated CM session as explicit Sign Out
            // and revoke the refresh_token. Close only the transport WebSocket instead.
            let _ = existing.ws.close(None).await;
            *guard = None;
        }

        let now_unix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        if let Ok(mut g) = self.cached_license_packages.lock() {
            *g = None;
        }
        let cur_sess = self.current_session();
        let plan = select_cm_logon_token(&cur_sess, now_unix)?;

        let hosts = self.get_cm_hosts().await?;
        let connector = Self::build_rustls_connector()?;
        let acct_name = cur_sess.account_name;

        match self
            .connect_once_with_token(&hosts, &connector, plan.steam_id, &acct_name, &plan.primary_token)
            .await
        {
            Ok((ws, session_id, final_steam_id, cell_id)) => {
                if cell_id != 0 {
                    self.cell_id.store(cell_id, Ordering::Relaxed);
                }
                *guard = Some(CmConnectionState {
                    ws,
                    steam_id: final_steam_id,
                    client_session_id: session_id,
                    job_seq: 1,
                    last_used: Instant::now(),
                });
                Ok(guard.as_mut().expect("connected CM state"))
            }
            Err((true, first_auth_err)) => {
                let Some(tok2) = plan
                    .fallback_token
                    .filter(|t| !t.is_empty() && t != &plan.primary_token)
                else {
                    return Err(first_auth_err);
                };

                match self
                    .connect_once_with_token(&hosts, &connector, plan.steam_id, &acct_name, &tok2)
                    .await
                {
                    Ok((ws, session_id, final_steam_id, cell_id)) => {
                        if cell_id != 0 {
                            self.cell_id.store(cell_id, Ordering::Relaxed);
                        }
                        *guard = Some(CmConnectionState {
                            ws,
                            steam_id: final_steam_id,
                            client_session_id: session_id,
                            job_seq: 1,
                            last_used: Instant::now(),
                        });
                        Ok(guard.as_mut().expect("retried CM state"))
                    }
                    Err((_, retry_err)) => Err(retry_err),
                }
            }
            Err((false, err)) => Err(err),
        }
    }

    async fn wait_for_emsg(
        ws: &mut WsStream,
        target_emsg: u32,
        target_job: Option<u64>,
    ) -> Result<ProtoPacket, SteamError> {
        let mut dummy_env = 0usize;
        let mut dummy_sub = 0usize;
        Self::wait_for_emsg_counted(ws, &[target_emsg], target_job, &mut dummy_env, &mut dummy_sub).await
    }

    async fn rpc_packet_inner(
        &self,
        emsg: u32,
        resp_emsg: u32,
        target_job_name: Option<&str>,
        body: Vec<u8>,
    ) -> Result<ProtoPacket, SteamError> {
        let mut guard = self.conn.lock().await;
        for attempt in 0..2 {
            let state = self.ensure_connected(&mut guard).await?;
            state.last_used = Instant::now();
            let job_id = state.job_seq;
            state.job_seq += 1;

            let pkt = ProtoPacket {
                emsg,
                header: CMsgProtoBufHeader {
                    steamid: state.steam_id,
                    client_sessionid: state.client_session_id,
                    jobid_source: job_id,
                    target_job_name: target_job_name.unwrap_or_default().to_string(),
                    ..Default::default()
                },
                body: body.clone(),
            };
            if let Err(e) = state.ws.send(Message::Binary(pkt.encode().into())).await {
                *guard = None;
                if attempt == 0 {
                    continue;
                }
                return Err(SteamError::Network(format!("Steam CM send error: {e}")));
            }

            match tokio::time::timeout(
                Duration::from_secs(15),
                Self::wait_for_emsg_counted_with_sink(
                    &mut state.ws,
                    &[resp_emsg],
                    Some(job_id),
                    &mut 0,
                    &mut 0,
                    |other| self.capture_friends_packet(other),
                ),
            )
            .await
            {
                Ok(Ok(p)) => {
                    state.last_used = Instant::now();
                    return Ok(p);
                }
                Ok(Err(e)) => {
                    *guard = None;
                    if attempt == 0 && matches!(e, SteamError::Network(_)) {
                        continue;
                    }
                    return Err(e);
                }
                Err(_) => {
                    *guard = None;
                    return Err(SteamError::Network(format!("Steam CM RPC timed out (emsg={emsg})")));
                }
            }
        }
        Err(SteamError::Network(format!("Steam CM RPC retries exhausted (emsg={emsg})")))
    }

    async fn rpc_packet(&self, emsg: u32, resp_emsg: u32, body: Vec<u8>) -> Result<ProtoPacket, SteamError> {
        self.rpc_packet_inner(emsg, resp_emsg, None, body).await
    }

    async fn rpc_service_method(&self, method_name: &str, body: Vec<u8>) -> Result<ProtoPacket, SteamError> {
        self.rpc_packet_inner(
            EMSG_SERVICE_METHOD_CALL_FROM_CLIENT,
            EMSG_SERVICE_METHOD_RESPONSE,
            Some(method_name),
            body,
        )
        .await
    }

    /// Public ServiceMethod RPC helper for Steam Cloud / PublishedFile calls.
    pub async fn call_service_method(
        &self,
        method_name: &str,
        body: Vec<u8>,
    ) -> Result<Vec<u8>, SteamError> {
        let pkt = self.rpc_service_method(method_name, body).await?;
        Ok(pkt.body)
    }

    /// ServiceMethod RPC helper that enforces CM header `eresult` (`0` or `1`).
    pub async fn call_service_method_checked(
        &self,
        method_name: &str,
        body: Vec<u8>,
    ) -> Result<Vec<u8>, SteamError> {
        let pkt = self.rpc_service_method(method_name, body).await?;
        if pkt.header.eresult != 0 && pkt.header.eresult != 1 {
            return Err(SteamError::Protocol(format!(
                "{method_name} rejected (EResult={}{})",
                pkt.header.eresult,
                if pkt.header.error_message.is_empty() {
                    String::new()
                } else {
                    format!(", {}", pkt.header.error_message)
                }
            )));
        }
        Ok(pkt.body)
    }

    /// Queries the authenticated account's Steam friends list and persona states via CM.
    /// Returns `(cm_responded, friends)`.
    pub async fn fetch_friends_list(
        &self,
        timeout_ms: u64,
    ) -> Result<(bool, Vec<SteamFriendEntry>), SteamError> {
        let deadline = Duration::from_millis(timeout_ms.clamp(500, 12_000));
        let mut guard = self.conn.lock().await;
        let state = self.ensure_connected(&mut guard).await?;
        state.last_used = Instant::now();

        let cached_fl = self.cached_friends_list.lock().ok().and_then(|g| g.clone());
        let raw_friends = if let Some(list) = cached_fl {
            list
        } else {
            let status_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_CHANGE_STATUS,
                header: CMsgProtoBufHeader {
                    steamid: state.steam_id,
                    client_sessionid: state.client_session_id,
                    ..Default::default()
                },
                body: encode_client_change_status(1),
            };
            state
                .ws
                .send(Message::Binary(status_pkt.encode().into()))
                .await
                .map_err(|e| SteamError::Network(format!("Steam CM change status send error: {e}")))?;

            let fl_pkt = match tokio::time::timeout(
                deadline,
                Self::wait_for_emsg_counted_with_sink(
                    &mut state.ws,
                    &[EMSG_CLIENT_FRIENDS_LIST],
                    None,
                    &mut 0,
                    &mut 0,
                    |other| self.capture_friends_packet(other),
                ),
            )
            .await
            {
                Ok(Ok(p)) => p,
                Ok(Err(e)) => {
                    *guard = None;
                    return Err(e);
                }
                Err(_) => {
                    return Ok((false, Vec::new()));
                }
            };
            let list = decode_client_friends_list(&fl_pkt.body)?;
            if let Ok(mut g) = self.cached_friends_list.lock() {
                *g = Some(list.clone());
            }
            list
        };
        // efriendrelationship == 3 => Friend
        let friend_ids: Vec<u64> = raw_friends
            .into_iter()
            .filter_map(|(sid, rel)| if rel == 3 && sid != 0 { Some(sid) } else { None })
            .take(200)
            .collect();

        if friend_ids.is_empty() {
            state.last_used = Instant::now();
            return Ok((true, Vec::new()));
        }

        let req_pkt = ProtoPacket {
            emsg: EMSG_CLIENT_REQUEST_FRIEND_DATA,
            header: CMsgProtoBufHeader {
                steamid: state.steam_id,
                client_sessionid: state.client_session_id,
                ..Default::default()
            },
            body: encode_client_request_friend_data(0x35F, &friend_ids),
        };
        let _ = state.ws.send(Message::Binary(req_pkt.encode().into())).await;

        let mut persona_map: HashMap<u64, super::proto::SteamFriendPersona> = self
            .cached_personas
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default();
        let collect_until = Instant::now() + Duration::from_millis(1200);
        while Instant::now() < collect_until
            && friend_ids.iter().any(|id| !persona_map.contains_key(id))
        {
            let rem = collect_until.saturating_duration_since(Instant::now());
            match tokio::time::timeout(
                rem,
                Self::wait_for_emsg_counted_with_sink(
                    &mut state.ws,
                    &[EMSG_CLIENT_PERSONA_STATE],
                    None,
                    &mut 0,
                    &mut 0,
                    |other| self.capture_friends_packet(other),
                ),
            )
            .await
            {
                Ok(Ok(pp)) => {
                    if let Ok(list) = decode_client_persona_state(&pp.body) {
                        for p in list {
                            persona_map.insert(p.steam_id, p);
                        }
                    }
                }
                _ => break,
            }
        }
        state.last_used = Instant::now();

        let mut entries: Vec<SteamFriendEntry> = friend_ids
            .into_iter()
            .map(|sid| {
                let p = persona_map.remove(&sid);
                let (name, state_code, game_app_id, game_name) = match p {
                    Some(x) => (
                        if x.player_name.is_empty() {
                            format!("Steam {sid}")
                        } else {
                            x.player_name
                        },
                        x.persona_state,
                        x.game_app_id,
                        x.game_name,
                    ),
                    None => (format!("Steam {sid}"), 0, 0, String::new()),
                };
                let status = if game_app_id != 0 {
                    if !game_name.is_empty() {
                        format!("Playing {game_name}")
                    } else {
                        format!("Playing App {game_app_id}")
                    }
                } else {
                    match state_code {
                        1 => "Online".to_string(),
                        2 => "Busy".to_string(),
                        3 => "Away".to_string(),
                        4 => "Snooze".to_string(),
                        5 => "Looking to Trade".to_string(),
                        6 => "Looking to Play".to_string(),
                        _ => "Offline".to_string(),
                    }
                };
                SteamFriendEntry {
                    steam_id: sid.to_string(),
                    name,
                    persona_state: state_code,
                    status,
                    game_app_id,
                    game_name,
                }
            })
            .collect();
        entries.sort_by_key(|e| (e.game_app_id == 0, e.persona_state == 0, e.name.to_ascii_lowercase()));
        Ok((true, entries))
    }
}

/// Public friend entry returned to native UI via FFI.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SteamFriendEntry {
    pub steam_id: String,
    pub name: String,
    pub persona_state: u32,
    pub status: String,
    pub game_app_id: u32,
    pub game_name: String,
}

/// Result of resolving the live CM `ClientLicenseList` -> PICS packages -> AppIDs union,
/// enriched with PICS `common.type` / VR metadata for every known AppID.
pub struct LicenseUnion {
    pub app_ids: Vec<u32>,
    pub meta: HashMap<u32, PicsAppInfo>,
    pub updated_session: Option<SteamSession>,
}

impl LiveSteamCmBackend {
    /// Fetches the account's current owned package ids, reusing the fresh
    /// `EMSG_CLIENT_LICENSE_LIST (780)` push captured on the active CM connection
    /// (and falling back to a short push-wait + request if none has arrived yet).
    pub async fn fetch_owned_package_ids(&self) -> Result<Vec<u32>, SteamError> {
        {
            let mut guard = self.conn.lock().await;
            let state = self.ensure_connected(&mut guard).await?;
            state.last_used = Instant::now();
            if let Some(pkgs) = self
                .cached_license_packages
                .lock()
                .ok()
                .and_then(|g| g.clone())
            {
                return Ok(pkgs);
            }
            // Steam CM pushes EMSG_CLIENT_LICENSE_LIST (780) immediately after ClientLogon;
            // drain for a short window before sending an explicit fallback request.
            let wait_res = tokio::time::timeout(
                Duration::from_millis(1800),
                Self::wait_for_emsg_counted_with_sink(
                    &mut state.ws,
                    &[EMSG_CLIENT_LICENSE_LIST],
                    None,
                    &mut 0,
                    &mut 0,
                    |other| self.capture_friends_packet(other),
                ),
            )
            .await;
            if let Ok(Ok(pkt)) = wait_res {
                if let Ok((eresult, packages)) = decode_client_license_list_resp(&pkt.body) {
                    if eresult == 1 {
                        if !packages.is_empty() {
                            if let Ok(mut g) = self.cached_license_packages.lock() {
                                *g = Some(packages.clone());
                            }
                        }
                        return Ok(packages);
                    }
                    return Err(SteamError::Protocol(format!(
                        "ClientLicenseList eresult={eresult}"
                    )));
                }
            }
        }
        if let Some(pkgs) = self
            .cached_license_packages
            .lock()
            .ok()
            .and_then(|g| g.clone())
        {
            return Ok(pkgs);
        }
        let pkt = self
            .rpc_packet(
                EMSG_CLIENT_LICENSE_LIST,
                EMSG_CLIENT_LICENSE_LIST,
                encode_client_license_list_req(),
            )
            .await?;
        let (eresult, packages) = decode_client_license_list_resp(&pkt.body)?;
        if eresult != 1 {
            return Err(SteamError::Protocol(format!(
                "ClientLicenseList eresult={eresult}"
            )));
        }
        if !packages.is_empty() {
            if let Ok(mut g) = self.cached_license_packages.lock() {
                *g = Some(packages.clone());
            }
        }
        Ok(packages)
    }

    /// Resolves owner packages to AppIDs via PICS package VDF (`package.appids`).
    pub async fn fetch_package_appids(&self, package_ids: &[u32]) -> Result<Vec<u32>, SteamError> {
        let mut app_ids = Vec::new();
        for chunk in package_ids.chunks(64) {
            let pkt = self
                .rpc_packet(
                    EMSG_CLIENT_PICS_PRODUCT_INFO_REQ,
                    EMSG_CLIENT_PICS_PRODUCT_INFO_RESP,
                    encode_pics_packages_req(chunk),
                )
                .await?;
            for (_package_id, vdf) in decode_pics_package_info_vdf(&pkt.body)? {
                app_ids.extend(parse_pics_package_appids_vdf(&vdf));
            }
        }
        app_ids.sort_unstable();
        app_ids.dedup();
        Ok(app_ids)
    }

    /// Requests a Valve-signed EncryptedAppTicket via CM EMsg 5526 -> 5527.
    pub async fn request_encrypted_app_ticket(
        &self,
        app_id: u32,
        userdata: &[u8],
    ) -> Result<Vec<u8>, SteamError> {
        let body = super::proto::encode_request_encrypted_app_ticket_req(app_id, userdata);
        let mut guard = self.conn.lock().await;
        for attempt in 0..2 {
            let state = self.ensure_connected(&mut guard).await?;
            state.last_used = Instant::now();
            let job_id = state.job_seq;
            state.job_seq += 1;

            let pkt = ProtoPacket {
                emsg: EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET,
                header: CMsgProtoBufHeader {
                    steamid: state.steam_id,
                    client_sessionid: state.client_session_id,
                    jobid_source: job_id,
                    ..Default::default()
                },
                body: body.clone(),
            };
            if let Err(e) = state.ws.send(Message::Binary(pkt.encode().into())).await {
                *guard = None;
                if attempt == 0 {
                    continue;
                }
                return Err(SteamError::Network(format!("Steam CM send error: {e}")));
            }
            // EMsg 5527 does not always echo jobid_target, so match strictly by response EMsg 5527.
            match tokio::time::timeout(
                Duration::from_secs(12),
                Self::wait_for_emsg_counted_with_sink(
                    &mut state.ws,
                    &[EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET_RESPONSE],
                    None,
                    &mut 0,
                    &mut 0,
                    |other| self.capture_friends_packet(other),
                ),
            )
            .await
            {
                Ok(Ok(p)) => {
                    state.last_used = Instant::now();
                    let (eresult, _resp_app, ticket) =
                        super::proto::decode_request_encrypted_app_ticket_resp(&p.body)?;
                    if eresult != 1 {
                        return Err(SteamError::AuthRequired(format!(
                            "ClientRequestEncryptedAppTicket rejected (EResult={eresult})"
                        )));
                    }
                    if ticket.is_empty() {
                        return Err(SteamError::Protocol(
                            "ClientRequestEncryptedAppTicket returned empty ticket".to_string(),
                        ));
                    }
                    return Ok(ticket);
                }
                Ok(Err(e)) => {
                    *guard = None;
                    if attempt == 0 && matches!(e, SteamError::Network(_)) {
                        continue;
                    }
                    return Err(e);
                }
                Err(_) => {
                    *guard = None;
                    return Err(SteamError::Network(
                        "Steam CM RPC timed out (emsg=5526)".to_string(),
                    ));
                }
            }
        }
        Err(SteamError::Network(
            "Steam CM RPC retries exhausted (emsg=5526)".to_string(),
        ))
    }

    /// Fetches PICS appinfo (name / `common.type` / VR flags) for a set of AppIDs.
    pub async fn fetch_app_meta_batch(
        &self,
        app_ids: &[u32],
    ) -> Result<HashMap<u32, PicsAppInfo>, SteamError> {
        let mut out = HashMap::new();
        for chunk in app_ids.chunks(48) {
            let pkt = self
                .rpc_packet(
                    EMSG_CLIENT_PICS_PRODUCT_INFO_REQ,
                    EMSG_CLIENT_PICS_PRODUCT_INFO_RESP,
                    encode_pics_apps_req(chunk),
                )
                .await?;
            for (app_id, vdf) in decode_pics_app_info_vdf(&pkt.body)? {
                out.insert(app_id, parse_pics_appinfo_vdf(app_id, &vdf));
            }
        }
        Ok(out)
    }
}

/// Refreshes a short-lived Web `access_token` from `session.refresh_token` over the
/// international Steam CM `Authentication.GenerateAccessTokenForApp#1` RPC channel.
/// Attempts the authenticated shared CM connection first, then falls back to `CmAuthTransport`.
pub async fn refresh_access_token_via_cm(
    session: &SteamSession,
) -> Result<SteamSession, SteamError> {
    let trimmed = session.refresh_token.trim();
    if trimmed.is_empty() {
        return Err(SteamError::AuthRequired(
            "empty refresh_token cannot refresh via CM".to_string(),
        ));
    }
    let steam_id = resolve_session_steam_id(session);
    let authed_err = if steam_id != 0 {
        match acquire_shared_cm_backend(session.clone()) {
            Ok(backend) => {
                let req_bytes =
                    super::proto::encode_generate_access_token_req(trimmed, steam_id);
                match backend
                    .call_service_method_checked(
                        "Authentication.GenerateAccessTokenForApp#1",
                        req_bytes,
                    )
                    .await
                {
                    Ok(resp_bytes) => {
                        match super::proto::decode_generate_access_token_resp(&resp_bytes) {
                            Ok((access_token, rotated_refresh)) if !access_token.is_empty() => {
                                return Ok(SteamSession {
                                    steam_id,
                                    account_name: session.account_name.clone(),
                                    refresh_token: if rotated_refresh.is_empty() {
                                        trimmed.to_string()
                                    } else {
                                        rotated_refresh
                                    },
                                    access_token,
                                    client_id: session.client_id,
                                });
                            }
                            Ok(_) => Some(SteamError::AuthRequired(
                                "CM GenerateAccessTokenForApp returned empty access_token"
                                    .to_string(),
                            )),
                            Err(e) => Some(e),
                        }
                    }
                    Err(e) => Some(e),
                }
            }
            Err(e) => Some(e),
        }
    } else {
        None
    };

    let cm_auth = CmAuthTransport::new()?;
    let hint = if session.account_name.trim().is_empty() {
        None
    } else {
        Some(session.account_name.as_str())
    };
    let mut updated =
        match super::auth::restore_session_from_refresh_token(&cm_auth, trimmed, hint).await {
            Ok(u) => u,
            Err(fallback_err) => {
                if let Some(ae) = authed_err {
                    return Err(SteamError::AuthRequired(format!(
                        "CM auth refresh failed (authed: {}; anon: {})",
                        super::sanitize_error_msg(&ae.to_string(), &[&session.access_token, trimmed]),
                        super::sanitize_error_msg(&fallback_err.to_string(), &[&session.access_token, trimmed]),
                    )));
                }
                return Err(fallback_err);
            }
        };
    if updated.steam_id == 0 {
        updated.steam_id = session.steam_id;
    }
    if updated.client_id == 0 {
        updated.client_id = session.client_id;
    }
    if updated.account_name.is_empty() {
        updated.account_name = session.account_name.clone();
    }
    Ok(updated)
}

/// Process-wide CM connection gate used to yield MachBox's direct Steam CM socket
/// cleanly while an opt-in `OnlineMadeiraDock` (official Windows Steam client) session runs.
pub struct SteamConnectionGate {
    held_for_dock: std::sync::atomic::AtomicBool,
}

impl SteamConnectionGate {
    pub fn global() -> &'static Self {
        static GATE: std::sync::OnceLock<SteamConnectionGate> = std::sync::OnceLock::new();
        GATE.get_or_init(|| Self {
            held_for_dock: std::sync::atomic::AtomicBool::new(false),
        })
    }

    pub fn is_held_for_dock(&self) -> bool {
        self.held_for_dock.load(std::sync::atomic::Ordering::Acquire)
    }

    /// Returns the previous held state.
    pub fn set_held_for_dock(&self, held: bool) -> bool {
        self.held_for_dock.swap(held, std::sync::atomic::Ordering::AcqRel)
    }
}

/// Requests a Valve-signed `EncryptedAppTicket` for a legally owned Steam app.
pub async fn request_encrypted_app_ticket(
    session: &SteamSession,
    app_id: u32,
    userdata: &[u8],
) -> Result<Vec<u8>, SteamError> {
    let backend = acquire_shared_cm_backend(session.clone())?;
    backend.request_encrypted_app_ticket(app_id, userdata).await
}

/// Resolves the live owned-license union (ClientLicenseList -> PICS package -> AppID) and
/// fetches metadata for those AppIDs plus `extra_app_ids` (the WebAPI list) in one pass.
pub async fn fetch_license_union(
    session: &SteamSession,
    extra_app_ids: &[u32],
) -> Result<LicenseUnion, SteamError> {
    let backend = acquire_shared_cm_backend(session.clone())?;
    let packages = backend.fetch_owned_package_ids().await?;
    let license_ids = backend.fetch_package_appids(&packages).await?;

    let mut wanted: Vec<u32> = license_ids.clone();
    wanted.extend_from_slice(extra_app_ids);
    wanted.sort_unstable();
    wanted.dedup();
    let mut meta = backend.fetch_app_meta_batch(&wanted).await?;

    // License-only apps that the token-less batch did not return (private/unvetted) are
    // resolved with the regular access-token path so their real name still appears.
    let mut fallbacks = 0usize;
    for app_id in &license_ids {
        if meta.contains_key(app_id) || extra_app_ids.contains(app_id) || fallbacks >= 32 {
            continue;
        }
        fallbacks += 1;
        if let Ok(info) = backend.fetch_pics_appinfo(*app_id).await {
            meta.insert(*app_id, info);
        }
    }
    let updated_session = backend.take_refreshed_session();
    Ok(LicenseUnion {
        app_ids: license_ids,
        meta,
        updated_session,
    })
}

impl SteamBackend for LiveSteamCmBackend {
    fn fetch_pics_appinfo<'a>(&'a self, app_id: u32) -> BoxFuture<'a, Result<PicsAppInfo, SteamError>> {
        Box::pin(async move {
            let tok_pkt = self
                .rpc_packet(
                    EMSG_CLIENT_PICS_ACCESS_TOKEN_REQ,
                    EMSG_CLIENT_PICS_ACCESS_TOKEN_RESP,
                    encode_pics_access_token_req(app_id),
                )
                .await?;
            let access_token = decode_pics_access_token_resp(&tok_pkt.body)?;

            let info_pkt = self
                .rpc_packet(
                    EMSG_CLIENT_PICS_PRODUCT_INFO_REQ,
                    EMSG_CLIENT_PICS_PRODUCT_INFO_RESP,
                    encode_pics_product_info_req(app_id, access_token),
                )
                .await?;

            let vdf = decode_pics_product_info_vdf(&info_pkt.body)?.ok_or_else(|| {
                SteamError::Protocol(format!("PICS returned empty appinfo VDF for app {app_id}"))
            })?;
            Ok(parse_pics_appinfo_vdf(app_id, &vdf))
        })
    }

    fn fetch_depot_key<'a>(
        &'a self,
        app_id: u32,
        depot_id: u32,
    ) -> BoxFuture<'a, Result<[u8; 32], SteamError>> {
        Box::pin(async move {
            let pkt = self
                .rpc_packet(
                    EMSG_CLIENT_GET_DEPOT_KEY,
                    EMSG_CLIENT_GET_DEPOT_KEY_RESP,
                    encode_get_depot_key_req(app_id, depot_id),
                )
                .await?;
            match decode_get_depot_key_resp(&pkt.body) {
                Ok((_, key)) => Ok(key),
                Err(first_err) if first_err.to_string().contains("eresult=15") => {
                    if self.request_free_license(app_id).await.unwrap_or(false) {
                        for attempt in 0..2 {
                            if attempt > 0 {
                                tokio::time::sleep(std::time::Duration::from_millis(300)).await;
                            }
                            let pkt2 = self
                                .rpc_packet(
                                    EMSG_CLIENT_GET_DEPOT_KEY,
                                    EMSG_CLIENT_GET_DEPOT_KEY_RESP,
                                    encode_get_depot_key_req(app_id, depot_id),
                                )
                                .await?;
                            match decode_get_depot_key_resp(&pkt2.body) {
                                Ok((_, key)) => return Ok(key),
                                Err(e2) if attempt == 0 && e2.to_string().contains("eresult=15") => continue,
                                Err(e2) => return Err(e2),
                            }
                        }
                    }
                    Err(first_err)
                }
                Err(e) => Err(e),
            }
        })
    }

    fn fetch_depot_manifest<'a>(
        &'a self,
        app_id: u32,
        depot_id: u32,
        manifest_id: u64,
        depot_key: Option<&'a [u8; 32]>,
    ) -> BoxFuture<'a, Result<DepotManifest, SteamError>> {
        Box::pin(async move {
            let mut manifest_req_code: Option<u64> = None;
            let mut rpc_errs = Vec::new();
            let mut tried_free_license = false;
            'mrc_outer: for _pass in 0..2 {
                rpc_errs.clear();
                let mut saw_access_denied = false;
                for branch in ["public", ""] {
                    match self
                        .rpc_service_method(
                            "ContentServerDirectory.GetManifestRequestCode#1",
                            encode_get_manifest_request_code_req(app_id, depot_id, manifest_id, branch),
                        )
                        .await
                    {
                        Ok(pkt) => {
                            if pkt.header.eresult != 0 && pkt.header.eresult != 1 {
                                if pkt.header.eresult == 15 {
                                    saw_access_denied = true;
                                }
                                rpc_errs.push(format!(
                                    "branch={branch:?} eresult={} msg={}",
                                    pkt.header.eresult, pkt.header.error_message
                                ));
                                continue;
                            }
                            match decode_get_manifest_request_code_resp(&pkt.body) {
                                Ok(Some(code)) => {
                                    manifest_req_code = Some(code);
                                    break 'mrc_outer;
                                }
                                Ok(None) => {
                                    rpc_errs.push(format!(
                                        "branch={branch:?} returned zero code (body_len={}, eresult={})",
                                        pkt.body.len(),
                                        pkt.header.eresult
                                    ));
                                }
                                Err(e) => rpc_errs.push(format!("branch={branch:?} decode: {e}")),
                            }
                        }
                        Err(e) => rpc_errs.push(format!("branch={branch:?} rpc: {e}")),
                    }
                }
                if manifest_req_code.is_some() || tried_free_license || !saw_access_denied {
                    break;
                }
                tried_free_license = true;
                if !self.request_free_license(app_id).await.unwrap_or(false) {
                    break;
                }
            }
            if manifest_req_code.is_none() && !rpc_errs.is_empty() {
                return Err(SteamError::Protocol(format!(
                    "GetManifestRequestCode({app_id}/{depot_id}/{manifest_id}) failed: {}",
                    rpc_errs.join("; ")
                )));
            }

            let servers = self.fetch_cdn_servers().await?;
            let mut last_err = "no CDN server returned manifest".to_string();
            for srv in servers.iter().take(8) {
                let scheme = if srv.https_supported { "https" } else { "http" };
                let base_url = match manifest_req_code {
                    Some(code) => format!(
                        "{scheme}://{}/depot/{depot_id}/manifest/{manifest_id}/5/{code}",
                        srv.host
                    ),
                    None => format!(
                        "{scheme}://{}/depot/{depot_id}/manifest/{manifest_id}/5",
                        srv.host
                    ),
                };
                let token = self
                    .fetch_cdn_auth_token(app_id, depot_id, &srv.host)
                    .await
                    .ok()
                    .flatten();
                let url = append_cdn_token(&base_url, token.as_deref());
                match self
                    .http_get_cdn_bytes(&url, &format!("manifest({depot_id}) from {}", srv.host))
                    .await
                {
                    Ok(bytes) => return parse_depot_manifest(&bytes, depot_key),
                    Err(e) => {
                        self.invalidate_cdn_auth_token(depot_id, &srv.host);
                        last_err = e.to_string();
                    }
                }
            }
            Err(SteamError::Network(last_err))
        })
    }

    fn fetch_cdn_auth_token<'a>(
        &'a self,
        app_id: u32,
        depot_id: u32,
        host_name: &'a str,
    ) -> BoxFuture<'a, Result<Option<String>, SteamError>> {
        Box::pin(async move {
            if let Ok(mut guard) = self.cdn_tokens.lock() {
                let key = (depot_id, host_name.to_string());
                if let Some((tok, at)) = guard.get(&key) {
                    if at.elapsed() < CDN_TOKEN_TTL {
                        return Ok(Some(tok.clone()));
                    }
                    guard.remove(&key);
                }
            }
            let pkt = self
                .rpc_service_method(
                    "ContentServerDirectory.GetCDNAuthToken#1",
                    encode_get_cdn_auth_token_req(app_id, depot_id, host_name),
                )
                .await?;
            if pkt.header.eresult != 0 && pkt.header.eresult != 1 {
                return Err(SteamError::Protocol(format!(
                    "GetCDNAuthToken({app_id}/{depot_id}/{host_name}) rejected (EResult={})",
                    pkt.header.eresult
                )));
            }
            let tok = decode_get_cdn_auth_token_resp(&pkt.body)?;
            if let Some(ref t) = tok {
                if let Ok(mut guard) = self.cdn_tokens.lock() {
                    guard.insert((depot_id, host_name.to_string()), (t.clone(), Instant::now()));
                }
            }
            Ok(tok)
        })
    }

    fn invalidate_cdn_auth_token(&self, depot_id: u32, host_name: &str) {
        if let Ok(mut guard) = self.cdn_tokens.lock() {
            guard.remove(&(depot_id, host_name.to_string()));
        }
    }

    fn request_free_license<'a>(&'a self, app_id: u32) -> BoxFuture<'a, Result<bool, SteamError>> {
        Box::pin(async move {
            if app_id == 0 {
                return Ok(false);
            }
            if let Ok(guard) = self.claimed_free_apps.lock() {
                if guard.contains(&app_id) {
                    return Ok(false);
                }
            }
            let pkt = self
                .rpc_packet(
                    EMSG_CLIENT_REQUEST_FREE_LICENSE,
                    EMSG_CLIENT_REQUEST_FREE_LICENSE_RESP,
                    encode_request_free_license_req(app_id),
                )
                .await?;
            let resp = decode_request_free_license_resp(&pkt.body)?;
            let granted = resp.eresult == 1
                || !resp.granted_packageids.is_empty()
                || !resp.granted_appids.is_empty();
            if granted {
                if let Ok(mut guard) = self.claimed_free_apps.lock() {
                    guard.insert(app_id);
                }
                // Give Valve CM brief time to propagate the newly granted license before depot retry.
                tokio::time::sleep(std::time::Duration::from_millis(250)).await;
            }
            Ok(granted)
        })
    }

    fn fetch_cdn_servers<'a>(&'a self) -> BoxFuture<'a, Result<Vec<CdnServer>, SteamError>> {
        Box::pin(async move {
            if let Ok(mut guard) = self.cached_cdn_servers.lock() {
                if let Some((ref cached, fetched_at)) = *guard {
                    if !cached.is_empty() && fetched_at.elapsed() < CDN_SERVERS_TTL {
                        return Ok(cached.clone());
                    }
                    *guard = None;
                }
            }

            let cell_id = self.cell_id.load(Ordering::Relaxed);
            // Primary: active CM WebSocket Unified Service RPC so direct-connect / LocalDevVPN users
            // do not stall on api.steampowered.com WebAPI.
            let mut cm_err: Option<SteamError> = None;
            let req_cell = self.cell_id.load(Ordering::Relaxed);
            let try_cells: &[u32] = if req_cell != 0 { &[req_cell, 0] } else { &[0] };
            for &cid in try_cells {
                let req_body = encode_get_servers_for_steampipe_req(cid, 24);
                match self
                    .rpc_service_method("ContentServerDirectory.GetServersForSteamPipe#1", req_body)
                    .await
                {
                    Ok(pkt) => {
                        if pkt.header.eresult != 0 && pkt.header.eresult != 1 {
                            cm_err = Some(SteamError::Network(format!(
                                "CM GetServersForSteamPipe#1 failed (EResult={})",
                                pkt.header.eresult
                            )));
                            continue;
                        }
                        if let Ok(servers) = parse_cdn_servers_from_steampipe_proto(&pkt.body) {
                            if !servers.is_empty() {
                                if let Ok(mut guard) = self.cached_cdn_servers.lock() {
                                    *guard = Some((servers.clone(), Instant::now()));
                                }
                                return Ok(servers);
                            }
                        }
                    }
                    Err(e) => {
                        cm_err = Some(e);
                        break;
                    }
                }
            }

            // Secondary fallback: HTTP WebAPI (short 4s connect timeout) when CM RPC yielded nothing.
            let fallback_cid = if cell_id != 0 { cell_id } else { self.cell_id.load(Ordering::Relaxed) };
            let url = format!(
                "{}/IContentServerDirectoryService/GetServersForSteamPipe/v1/?cell_id={fallback_cid}&max_servers=24",
                self.webapi_base_url
            );
            let val = match self.http_get_json(&url, "GetServersForSteamPipe").await {
                Ok(v) => v,
                Err(http_err) => {
                    return Err(cm_err.unwrap_or(http_err));
                }
            };

            let list = val
                .get("response")
                .and_then(|r| r.get("servers"))
                .and_then(|s| s.as_array())
                .ok_or_else(|| SteamError::Protocol("missing CDN server array".to_string()))?;

            let mut out = Vec::new();
            for item in list {
                if item
                    .get("steam_china_only")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false)
                {
                    continue;
                }
                if item
                    .get("allowed_app_ids")
                    .and_then(|v| v.as_array())
                    .map(|a| !a.is_empty())
                    .unwrap_or(false)
                {
                    continue;
                }
                let Some(host) = item
                    .get("vhost")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| item.get("host").and_then(|v| v.as_str()))
                else {
                    continue;
                };
                if is_steam_china_cdn_host(host) {
                    continue;
                }
                let https_supported = item
                    .get("https_support")
                    .and_then(|v| v.as_str())
                    .map(|s| !s.eq_ignore_ascii_case("unavailable"))
                    .unwrap_or(true);
                let priority = item
                    .get("weighted_load")
                    .and_then(|v| v.as_i64())
                    .unwrap_or(0) as i32;
                out.push(CdnServer {
                    host: host.to_string(),
                    https_supported,
                    priority,
                });
            }
            if out.is_empty() {
                return Err(SteamError::Network("Steam returned 0 CDN servers".to_string()));
            }
            out.sort_by_key(|s| (!s.https_supported, s.priority));
            if let Ok(mut guard) = self.cached_cdn_servers.lock() {
                *guard = Some((out.clone(), Instant::now()));
            }
            Ok(out)
        })
    }
}

fn interface_method_to_cm_job_name(interface_method: &str) -> String {
    let mut parts = interface_method.split('/');
    let iface = parts.next().unwrap_or("");
    let method = parts.next().unwrap_or("");
    let ver = parts.next().unwrap_or("v1").strip_prefix('v').unwrap_or("1");
    let short_iface = iface
        .strip_prefix('I')
        .unwrap_or(iface)
        .strip_suffix("Service")
        .unwrap_or_else(|| iface.strip_prefix('I').unwrap_or(iface));
    format!("{short_iface}.{method}#{ver}")
}

struct CmAnonConn {
    ws: WsStream,
    endpoint: String,
    steam_id: u64,
    client_session_id: i32,
    job_seq: u64,
    last_used: Instant,
}

/// Persistent anonymous international CM WebSocket transport for `IAuthenticationService`
/// RPCs (`BeginAuthSessionViaQR#1`, `PollAuthSessionStatus#1`, credentials & 2FA).
/// Keeps QR start and all subsequent polls pinned to the same international CM session
/// without routing through Steam China WebAPI (`store.steamchina.com`).
pub struct CmAuthTransport {
    backend_helper: LiveSteamCmBackend,
    conn: Mutex<Option<CmAnonConn>>,
    rotate_offset: AtomicU32,
}

static SHARED_CM_AUTH_TRANSPORT: OnceLock<Arc<CmAuthTransport>> = OnceLock::new();

impl CmAuthTransport {
    pub fn new() -> Result<Self, SteamError> {
        Ok(Self {
            backend_helper: LiveSteamCmBackend::new(SteamSession::default())?,
            conn: Mutex::new(None),
            rotate_offset: AtomicU32::new(0),
        })
    }

    pub fn shared() -> Result<Arc<Self>, SteamError> {
        if let Some(existing) = SHARED_CM_AUTH_TRANSPORT.get() {
            return Ok(Arc::clone(existing));
        }
        let created = Arc::new(Self::new()?);
        let _ = SHARED_CM_AUTH_TRANSPORT.set(Arc::clone(&created));
        Ok(Arc::clone(SHARED_CM_AUTH_TRANSPORT.get().expect("cm auth transport")))
    }

    pub async fn reset_connection(&self) {
        self.rotate_offset.fetch_add(1, Ordering::Relaxed);
        let mut guard = self.conn.lock().await;
        if let Some(mut c) = guard.take() {
            let _ = c.ws.close(None).await;
        }
    }

    pub async fn current_endpoint(&self) -> Option<String> {
        let guard = self.conn.lock().await;
        guard.as_ref().map(|c| c.endpoint.clone())
    }

    async fn connect_anon(&self) -> Result<CmAnonConn, SteamError> {
        let mut hosts = self.backend_helper.get_cm_hosts().await?;
        if !hosts.is_empty() {
            let off = (self.rotate_offset.load(Ordering::Relaxed) as usize) % hosts.len();
            hosts.rotate_left(off);
        }
        let connector = LiveSteamCmBackend::build_rustls_connector()?;
        let mut last_err = "no international CM hosts reachable".to_string();

        for endpoint in &hosts {
            let (host, port) = if let Some((h, p)) = endpoint.split_once(':') {
                (h.to_string(), p.parse::<u16>().unwrap_or(443))
            } else {
                (endpoint.clone(), 443)
            };

            let Ok(Ok(tcp)) =
                tokio::time::timeout(Duration::from_secs(6), TcpStream::connect((host.as_str(), port)))
                    .await
            else {
                last_err = format!("TCP connect failed to {endpoint}");
                continue;
            };
            let Ok(server_name) = rustls::pki_types::ServerName::try_from(host.clone()) else {
                continue;
            };
            let Ok(Ok(tls)) =
                tokio::time::timeout(Duration::from_secs(6), connector.connect(server_name, tcp)).await
            else {
                last_err = format!("TLS handshake failed to {endpoint}");
                continue;
            };
            let ws_url = format!("wss://{endpoint}/cmsocket/");
            let Ok(Ok((mut ws, _))) =
                tokio::time::timeout(Duration::from_secs(6), tokio_tungstenite::client_async(ws_url, tls))
                    .await
            else {
                last_err = format!("WebSocket upgrade failed to {endpoint}");
                continue;
            };

            let logon_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_LOGON,
                header: CMsgProtoBufHeader {
                    steamid: ANON_STEAM_ID,
                    client_sessionid: 0,
                    ..Default::default()
                },
                body: encode_client_logon("", ""),
            };
            if ws.send(Message::Binary(logon_pkt.encode().into())).await.is_err() {
                last_err = format!("anonymous ClientLogon send failed on {endpoint}");
                continue;
            }

            let Ok(Ok(logon_resp)) = tokio::time::timeout(
                Duration::from_secs(10),
                LiveSteamCmBackend::wait_for_emsg(&mut ws, EMSG_CLIENT_LOGON_RESPONSE, None),
            )
            .await
            else {
                last_err = format!("anonymous ClientLogon timed out on {endpoint}");
                continue;
            };

            let Ok((eresult, _hb, assigned_id)) = decode_client_logon_resp(&logon_resp.body) else {
                last_err = format!("anonymous ClientLogon decode error on {endpoint}");
                continue;
            };
            if eresult != 1 {
                let _ = ws.close(None).await;
                last_err = format!("anonymous ClientLogon rejected on {endpoint} (EResult={eresult})");
                continue;
            }

            let steam_id = if assigned_id != 0 {
                assigned_id
            } else {
                logon_resp.header.steamid
            };
            return Ok(CmAnonConn {
                ws,
                endpoint: endpoint.clone(),
                steam_id,
                client_session_id: logon_resp.header.client_sessionid,
                job_seq: 1,
                last_used: Instant::now(),
            });
        }

        Err(SteamError::Network(last_err))
    }
}

impl AuthApiTransport for CmAuthTransport {
    fn call_service<'a>(
        &'a self,
        interface_method: &'a str,
        _use_post: bool,
        input_protobuf: &'a [u8],
    ) -> BoxFuture<'a, Result<Vec<u8>, SteamError>> {
        Box::pin(async move {
            let job_name = interface_method_to_cm_job_name(interface_method);
            let mut guard = self.conn.lock().await;
            for attempt in 0..2 {
                if let Some(ref mut existing) = *guard {
                    if existing.last_used.elapsed() >= CM_IDLE_TIMEOUT {
                        let _ = existing.ws.close(None).await;
                        *guard = None;
                    }
                }
                if guard.is_none() {
                    *guard = Some(self.connect_anon().await?);
                }
                let state = guard.as_mut().expect("anon CM state");
                state.last_used = Instant::now();
                let job_id = state.job_seq;
                state.job_seq += 1;

                let pkt = ProtoPacket {
                    emsg: EMSG_SERVICE_METHOD_CALL_FROM_CLIENT,
                    header: CMsgProtoBufHeader {
                        steamid: state.steam_id,
                        client_sessionid: state.client_session_id,
                        jobid_source: job_id,
                        target_job_name: job_name.clone(),
                        ..Default::default()
                    },
                    body: input_protobuf.to_vec(),
                };
                if let Err(e) = state.ws.send(Message::Binary(pkt.encode().into())).await {
                    *guard = None;
                    self.rotate_offset.fetch_add(1, Ordering::Relaxed);
                    if attempt == 0 {
                        continue;
                    }
                    return Err(SteamError::Network(format!("Steam CM auth send failed: {e}")));
                }

                match tokio::time::timeout(
                    Duration::from_secs(12),
                    LiveSteamCmBackend::wait_for_emsg(
                        &mut state.ws,
                        EMSG_SERVICE_METHOD_RESPONSE,
                        Some(job_id),
                    ),
                )
                .await
                {
                    Ok(Ok(resp)) => {
                        state.last_used = Instant::now();
                        let eresult = resp.header.eresult;
                        if eresult != 0 && eresult != 1 {
                            return match eresult {
                                5 => Err(SteamError::AuthRequired(
                                    "invalid account credentials or guard code (EResult=5)".to_string(),
                                )),
                                18 => Err(SteamError::AuthRequired(
                                    "account not found on selected region (EResult=18)".to_string(),
                                )),
                                27 | 42 => Err(SteamError::AuthRequired(format!(
                                    "auth session expired (EResult={eresult})"
                                ))),
                                84 => Err(SteamError::Network(
                                    "Steam auth rate limited (EResult=84)".to_string(),
                                )),
                                118 => Err(SteamError::AuthRequired(
                                    "Steam region/SSA agreement mismatch (EResult=118 MustAgreeToSSA)".to_string(),
                                )),
                                _ => Err(SteamError::AuthRequired(format!(
                                    "Steam CM {job_name} rejected (EResult={eresult})"
                                ))),
                            };
                        }
                        return Ok(resp.body);
                    }
                    Ok(Err(e)) => {
                        *guard = None;
                        self.rotate_offset.fetch_add(1, Ordering::Relaxed);
                        if attempt == 0 && matches!(e, SteamError::Network(_)) {
                            continue;
                        }
                        return Err(e);
                    }
                    Err(_) => {
                        *guard = None;
                        self.rotate_offset.fetch_add(1, Ordering::Relaxed);
                        if attempt == 0 {
                            continue;
                        }
                        return Err(SteamError::Network(format!(
                            "Steam CM auth {job_name} timed out"
                        )));
                    }
                }
            }
            Err(SteamError::Network(format!(
                "Steam CM auth {job_name} retries exhausted"
            )))
        })
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct LiveInternationalQrReport {
    pub endpoint: String,
    pub client_id: u64,
    pub challenge_url: String,
    pub poll_status: String,
    pub poll_rotated_client_id: Option<u64>,
    pub second_poll_status: String,
    pub third_poll_status: String,
}

/// Read-only live international QR challenge + three consecutive polls probe over `CmAuthTransport`.
pub async fn probe_live_international_qr_and_poll() -> Result<LiveInternationalQrReport, SteamError> {
    let cm = CmAuthTransport::new()?;
    let qr = super::auth::start_qr_login(&cm).await?;
    let endpoint = cm.current_endpoint().await.unwrap_or_default();
    let poll1 = super::auth::poll_qr_login(&cm, qr.client_id, &qr.request_id).await?;
    let cid2 = poll1.new_client_id.unwrap_or(qr.client_id);
    let poll2 = super::auth::poll_qr_login(&cm, cid2, &qr.request_id).await?;
    let cid3 = poll2.new_client_id.unwrap_or(cid2);
    let poll3 = super::auth::poll_qr_login(&cm, cid3, &qr.request_id).await?;
    Ok(LiveInternationalQrReport {
        endpoint,
        client_id: qr.client_id,
        challenge_url: qr.challenge_url,
        poll_status: poll1.status,
        poll_rotated_client_id: poll3.new_client_id.or(poll2.new_client_id).or(poll1.new_client_id),
        second_poll_status: poll2.status,
        third_poll_status: poll3.status,
    })
}

#[derive(Clone, Debug, PartialEq)]
pub struct LiveSteamPipeProbeReport {
    pub cm_endpoint: String,
    pub cell_id: u32,
    pub servers: Vec<CdnServer>,
    pub first_reachable_host: Option<String>,
    pub first_reachable_ms: Option<u128>,
}

/// Read-only live probe calling `ContentServerDirectory.GetServersForSteamPipe#1` over an
/// anonymous international CM WebSocket (`cmp1-*.steamserver.net:443`) and measuring TCP
/// reachability to returned CDN nodes.
pub async fn probe_live_cm_steampipe_servers() -> Result<LiveSteamPipeProbeReport, SteamError> {
    let hosts: Vec<String> = FALLBACK_INTERNATIONAL_CM_HOSTS
        .iter()
        .map(|s| (*s).to_string())
        .collect();
    let connector = LiveSteamCmBackend::build_rustls_connector()?;
    let mut last_err = "no international CM hosts reachable".to_string();

    for endpoint in &hosts {
        let (host, port) = if let Some((h, p)) = endpoint.split_once(':') {
            (h.to_string(), p.parse::<u16>().unwrap_or(443))
        } else {
            (endpoint.clone(), 443)
        };
        let Ok(Ok(tcp)) =
            tokio::time::timeout(Duration::from_secs(6), TcpStream::connect((host.as_str(), port))).await
        else {
            last_err = format!("TCP connect failed to {endpoint}");
            continue;
        };
        let Ok(server_name) = rustls::pki_types::ServerName::try_from(host.clone()) else {
            continue;
        };
        let Ok(Ok(tls)) =
            tokio::time::timeout(Duration::from_secs(6), connector.connect(server_name, tcp)).await
        else {
            last_err = format!("TLS handshake failed to {endpoint}");
            continue;
        };
        let ws_url = format!("wss://{endpoint}/cmsocket/");
        let Ok(Ok((mut ws, _))) =
            tokio::time::timeout(Duration::from_secs(6), tokio_tungstenite::client_async(ws_url, tls)).await
        else {
            last_err = format!("WebSocket upgrade failed to {endpoint}");
            continue;
        };

        let logon_pkt = ProtoPacket {
            emsg: EMSG_CLIENT_LOGON,
            header: CMsgProtoBufHeader {
                steamid: ANON_STEAM_ID,
                client_sessionid: 0,
                ..Default::default()
            },
            body: encode_client_logon("", ""),
        };
        if ws.send(Message::Binary(logon_pkt.encode().into())).await.is_err() {
            last_err = format!("anonymous ClientLogon send failed on {endpoint}");
            continue;
        }
        let logon_resp = match tokio::time::timeout(
            Duration::from_secs(12),
            LiveSteamCmBackend::wait_for_emsg(&mut ws, EMSG_CLIENT_LOGON_RESPONSE, None),
        )
        .await
        {
            Ok(Ok(p)) => p,
            _ => {
                last_err = format!("anonymous ClientLogon timed out on {endpoint}");
                continue;
            }
        };
        let (eresult, _hb, assigned_id, cell_id) = decode_client_logon_resp_with_cell(&logon_resp.body)?;
        if eresult != 1 {
            last_err = format!("anonymous ClientLogon rejected on {endpoint} (EResult={eresult})");
            continue;
        }
        let steam_id = if assigned_id != 0 {
            assigned_id
        } else {
            logon_resp.header.steamid
        };
        let session_id = logon_resp.header.client_sessionid;

        let req_pkt = ProtoPacket {
            emsg: EMSG_SERVICE_METHOD_CALL_FROM_CLIENT,
            header: CMsgProtoBufHeader {
                steamid: steam_id,
                client_sessionid: session_id,
                jobid_source: 1001,
                target_job_name: "ContentServerDirectory.GetServersForSteamPipe#1".to_string(),
                ..Default::default()
            },
            body: encode_get_servers_for_steampipe_req(cell_id, 24),
        };
        if ws.send(Message::Binary(req_pkt.encode().into())).await.is_err() {
            let _ = ws.close(None).await;
            return Err(SteamError::Network("GetServersForSteamPipe send failed".to_string()));
        }
        let resp_pkt = tokio::time::timeout(
            Duration::from_secs(10),
            LiveSteamCmBackend::wait_for_emsg(&mut ws, EMSG_SERVICE_METHOD_RESPONSE, Some(1001)),
        )
        .await
        .map_err(|_| SteamError::Network("CM GetServersForSteamPipe timed out".to_string()))??;
        let _ = ws.close(None).await;
        if resp_pkt.header.eresult != 0 && resp_pkt.header.eresult != 1 {
            return Err(SteamError::Protocol(format!(
                "CM GetServersForSteamPipe failed (EResult={})",
                resp_pkt.header.eresult
            )));
        }
        let servers = parse_cdn_servers_from_steampipe_proto(&resp_pkt.body)?;
        let mut first_reachable_host = None;
        let mut first_reachable_ms = None;
        for srv in servers.iter().take(10) {
            let port = if srv.https_supported { 443 } else { 80 };
            let t0 = Instant::now();
            if let Ok(Ok(_stream)) =
                tokio::time::timeout(Duration::from_secs(3), TcpStream::connect((srv.host.as_str(), port)))
                    .await
            {
                first_reachable_host = Some(srv.host.clone());
                first_reachable_ms = Some(t0.elapsed().as_millis());
                break;
            }
        }
        return Ok(LiveSteamPipeProbeReport {
            cm_endpoint: endpoint.clone(),
            cell_id,
            servers,
            first_reachable_host,
            first_reachable_ms,
        });
    }

    Err(SteamError::Network(last_err))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_steam_connection_gate_roundtrip() {
        let gate = SteamConnectionGate::global();
        let orig = gate.set_held_for_dock(false);
        assert!(!gate.is_held_for_dock());
        assert!(!gate.set_held_for_dock(true));
        assert!(gate.is_held_for_dock());
        assert!(gate.set_held_for_dock(false));
        assert!(!gate.is_held_for_dock());
        gate.set_held_for_dock(orig);
    }
}

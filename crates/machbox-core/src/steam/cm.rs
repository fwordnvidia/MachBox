//! Steam CM WebSocket client (`tokio-rustls` + `tokio-tungstenite`) and CDN chunk transport.
//!
//! Abstracted behind `SteamBackend` and `CdnTransport` traits so planning and streaming
//! downloads run identically against real Steam servers and deterministic offline mocks.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use tokio::net::TcpStream;
use tokio::sync::Mutex;
use tokio_rustls::TlsConnector;
use tokio_tungstenite::tungstenite::Message;

use super::auth::SteamSession;
use super::manifest::{parse_depot_manifest, parse_pics_appinfo_vdf, DepotManifest, PicsAppInfo};
use super::proto::{
    decode_client_logon_resp, decode_get_cdn_auth_token_resp, decode_get_depot_key_resp,
    decode_get_manifest_request_code_resp, decode_pics_access_token_resp,
    decode_pics_product_info_vdf, encode_client_logon, encode_get_cdn_auth_token_req,
    encode_get_depot_key_req, encode_get_manifest_request_code_req, encode_pics_access_token_req,
    encode_pics_product_info_req, unpack_cmsg_multi, BeginAuthViaQrResponse, CMsgProtoBufHeader,
    ProtoPacket, ANON_STEAM_ID, EMSG_CLIENT_GET_DEPOT_KEY, EMSG_CLIENT_GET_DEPOT_KEY_RESP,
    EMSG_CLIENT_LOGON, EMSG_CLIENT_LOGON_RESPONSE, EMSG_CLIENT_PICS_ACCESS_TOKEN_REQ,
    EMSG_CLIENT_PICS_ACCESS_TOKEN_RESP, EMSG_CLIENT_PICS_PRODUCT_INFO_REQ,
    EMSG_CLIENT_PICS_PRODUCT_INFO_RESP, EMSG_MULTI, EMSG_SERVICE_METHOD_CALL_FROM_CLIENT,
    EMSG_SERVICE_METHOD_RESPONSE,
};
use super::SteamError;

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

/// Live `reqwest` (`rustls` + `ring`) CDN chunk downloader with instant cancellation support.
pub struct HttpCdnTransport {
    clients: Vec<(&'static str, reqwest::Client)>,
    tokens: StdMutex<HashMap<(u32, String), String>>,
}

impl HttpCdnTransport {
    pub fn new() -> Result<Self, SteamError> {
        super::ensure_crypto_provider();
        let mut clients = Vec::new();
        if let Ok(c) = super::build_steam_http_client(30, true, false) {
            clients.push(("direct_v4", c));
        }
        if let Ok(c) = super::build_steam_http_client(30, false, false) {
            clients.push(("direct_dual", c));
        }
        if let Ok(c) = super::build_steam_http_client(30, false, true) {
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
            guard.insert((depot_id, host.to_string()), token.to_string());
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
            let tok = self
                .tokens
                .lock()
                .ok()
                .and_then(|g| g.get(&(depot_id, server.host.clone())).cloned());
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
                                if !resp.status().is_success() {
                                    return Err(SteamError::Network(format!(
                                        "CDN {} returned HTTP {}",
                                        server.host,
                                        resp.status()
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

/// Live Steam CM WebSocket + WebAPI client using pure-Rust `tokio-rustls` (`ring`).
pub struct LiveSteamCmBackend {
    session: SteamSession,
    http_clients: Vec<(&'static str, reqwest::Client)>,
    conn: Mutex<Option<CmConnectionState>>,
    cdn_tokens: StdMutex<HashMap<(u32, String), String>>,
}

impl LiveSteamCmBackend {
    pub fn new(session: SteamSession) -> Result<Self, SteamError> {
        super::ensure_crypto_provider();
        let mut http_clients = Vec::new();
        if let Ok(c) = super::build_steam_http_client(10, true, false) {
            http_clients.push(("direct_v4", c));
        }
        if let Ok(c) = super::build_steam_http_client(10, false, false) {
            http_clients.push(("direct_dual", c));
        }
        if let Ok(c) = super::build_steam_http_client(10, false, true) {
            http_clients.push(("env_proxy", c));
        }
        if http_clients.is_empty() {
            return Err(SteamError::Network(
                "cm http client init: all transport modes failed".to_string(),
            ));
        }
        Ok(Self {
            session,
            http_clients,
            conn: Mutex::new(None),
            cdn_tokens: StdMutex::new(HashMap::new()),
        })
    }

    async fn http_get_bytes(&self, url: &str, label: &str) -> Result<Vec<u8>, SteamError> {
        let candidate_urls: Vec<String> = match super::steam_api_fallback_url(url) {
            Some(alt) => vec![url.to_string(), alt],
            None => vec![url.to_string()],
        };

        let mut last_err = format!("{label} failed: no HTTP client");
        for cand_url in &candidate_urls {
            let prefer_proxy = super::has_env_proxy() && cand_url.contains("api.steampowered.com");
            let ordered: Vec<&(&'static str, reqwest::Client)> = if prefer_proxy {
                let mut v: Vec<_> = self.http_clients.iter().filter(|(m, _)| *m == "env_proxy").collect();
                v.extend(self.http_clients.iter().filter(|(m, _)| *m != "env_proxy"));
                v
            } else {
                self.http_clients.iter().collect()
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
        }
        Err(SteamError::Network(last_err))
    }

    async fn http_get_json(&self, url: &str, label: &str) -> Result<serde_json::Value, SteamError> {
        let bytes = self.http_get_bytes(url, label).await?;
        serde_json::from_slice(&bytes)
            .map_err(|e| SteamError::Protocol(format!("{label} JSON parse: {e}")))
    }

    async fn get_cm_hosts(&self) -> Result<Vec<String>, SteamError> {
        let url = "https://api.steampowered.com/ISteamDirectory/GetCMListForConnect/v1/?cmtype=websockets&maxcount=5";
        let val = self.http_get_json(url, "GetCMListForConnect").await?;

        let list = val
            .get("response")
            .and_then(|r| r.get("serverlist"))
            .and_then(|s| s.as_array())
            .ok_or_else(|| SteamError::Protocol("GetCMListForConnect missing serverlist".to_string()))?;

        let hosts: Vec<String> = list
            .iter()
            .filter_map(|item| item.get("endpoint").and_then(|e| e.as_str()).map(|s| s.to_string()))
            .collect();
        if hosts.is_empty() {
            return Err(SteamError::Network("no Steam CM websocket servers returned".to_string()));
        }
        Ok(hosts)
    }

    /// Public read-only CM WebSocket directory query.
    pub async fn fetch_cm_websocket_hosts(&self) -> Result<Vec<String>, SteamError> {
        self.get_cm_hosts().await
    }

    async fn wait_for_emsg_counted(
        ws: &mut WsStream,
        target_emsgs: &[u32],
        target_job: Option<u64>,
        multi_envelopes: &mut usize,
        multi_subpackets: &mut usize,
    ) -> Result<ProtoPacket, SteamError> {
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
                *multi_envelopes += 1;
                let subs = unpack_cmsg_multi(&pkt.body)?;
                *multi_subpackets += subs.len();
                for sub_raw in subs {
                    if sub_raw.len() < 8 {
                        continue;
                    }
                    let sub_pkt = ProtoPacket::decode(&sub_raw)?;
                    if target_emsgs.contains(&sub_pkt.emsg)
                        && target_job.map_or(true, |j| {
                            sub_pkt.header.jobid_target == j || sub_pkt.header.jobid_target == 0
                        })
                    {
                        return Ok(sub_pkt);
                    }
                }
            } else if target_emsgs.contains(&pkt.emsg)
                && target_job.map_or(true, |j| pkt.header.jobid_target == j || pkt.header.jobid_target == 0)
            {
                return Ok(pkt);
            }
        }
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

    async fn ensure_connected<'a>(
        &'a self,
        guard: &'a mut Option<CmConnectionState>,
    ) -> Result<&'a mut CmConnectionState, SteamError> {
        if guard.is_some() {
            return Ok(guard.as_mut().unwrap());
        }
        if self.session.refresh_token.is_empty() && self.session.access_token.is_empty() {
            return Err(SteamError::AuthRequired(
                "SteamSession has no access/refresh token".to_string(),
            ));
        }

        let hosts = self.get_cm_hosts().await?;
        let connector = Self::build_rustls_connector()?;
        let mut last_err = "no CM hosts reachable".to_string();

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

            // Send ClientLogon
            let token = if !self.session.refresh_token.is_empty() {
                &self.session.refresh_token
            } else {
                &self.session.access_token
            };
            let logon_pkt = ProtoPacket {
                emsg: EMSG_CLIENT_LOGON,
                header: CMsgProtoBufHeader {
                    steamid: self.session.steam_id,
                    client_sessionid: 0,
                    ..Default::default()
                },
                body: encode_client_logon(&self.session.account_name, token),
            };
            if ws.send(Message::Binary(logon_pkt.encode().into())).await.is_err() {
                last_err = format!("ClientLogon send failed on {endpoint}");
                continue;
            }

            let logon_resp = tokio::time::timeout(
                Duration::from_secs(12),
                Self::wait_for_emsg(&mut ws, EMSG_CLIENT_LOGON_RESPONSE, None),
            )
            .await
            .map_err(|_| SteamError::Network("ClientLogon timed out".to_string()))??;

            let (eresult, _hb, assigned_id) = decode_client_logon_resp(&logon_resp.body)?;
            if eresult != 1 {
                return Err(SteamError::AuthRequired(format!(
                    "Steam CM logon rejected (EResult={eresult})"
                )));
            }

            let session_id = logon_resp.header.client_sessionid;
            let steam_id = if assigned_id != 0 {
                assigned_id
            } else {
                self.session.steam_id
            };
            *guard = Some(CmConnectionState {
                ws,
                steam_id,
                client_session_id: session_id,
                job_seq: 1,
            });
            return Ok(guard.as_mut().unwrap());
        }

        Err(SteamError::Network(last_err))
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
        let state = self.ensure_connected(&mut guard).await?;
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
            body,
        };
        if let Err(e) = state.ws.send(Message::Binary(pkt.encode().into())).await {
            *guard = None;
            return Err(SteamError::Network(format!("Steam CM send error: {e}")));
        }

        match tokio::time::timeout(
            Duration::from_secs(15),
            Self::wait_for_emsg(&mut state.ws, resp_emsg, Some(job_id)),
        )
        .await
        {
            Ok(Ok(p)) => Ok(p),
            Ok(Err(e)) => {
                *guard = None;
                Err(e)
            }
            Err(_) => {
                *guard = None;
                Err(SteamError::Network(format!("Steam CM RPC timed out (emsg={emsg})")))
            }
        }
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
            let (_, key) = decode_get_depot_key_resp(&pkt.body)?;
            Ok(key)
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
                            rpc_errs.push(format!(
                                "branch={branch:?} eresult={} msg={}",
                                pkt.header.eresult, pkt.header.error_message
                            ));
                            continue;
                        }
                        match decode_get_manifest_request_code_resp(&pkt.body) {
                            Ok(Some(code)) => {
                                manifest_req_code = Some(code);
                                break;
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
            if manifest_req_code.is_none() && !rpc_errs.is_empty() {
                return Err(SteamError::Protocol(format!(
                    "GetManifestRequestCode({app_id}/{depot_id}/{manifest_id}) failed: {}",
                    rpc_errs.join("; ")
                )));
            }

            let servers = self.fetch_cdn_servers().await?;
            let mut last_err = "no CDN server returned manifest".to_string();
            for srv in servers.iter().take(5) {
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
                    .http_get_bytes(&url, &format!("manifest({depot_id}) from {}", srv.host))
                    .await
                {
                    Ok(bytes) => return parse_depot_manifest(&bytes, depot_key),
                    Err(e) => {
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
            if let Ok(guard) = self.cdn_tokens.lock() {
                if let Some(tok) = guard.get(&(depot_id, host_name.to_string())) {
                    return Ok(Some(tok.clone()));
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
                    guard.insert((depot_id, host_name.to_string()), t.clone());
                }
            }
            Ok(tok)
        })
    }

    fn fetch_cdn_servers<'a>(&'a self) -> BoxFuture<'a, Result<Vec<CdnServer>, SteamError>> {
        Box::pin(async move {
            let url = "https://api.steampowered.com/IContentServerDirectoryService/GetServersForSteamPipe/v1/?cell_id=0&max_servers=12";
            let val = self.http_get_json(url, "GetServersForSteamPipe").await?;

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
                    .get("host")
                    .and_then(|v| v.as_str())
                    .or_else(|| item.get("vhost").and_then(|v| v.as_str()))
                else {
                    continue;
                };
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
            out.sort_by_key(|s| s.priority);
            Ok(out)
        })
    }
}

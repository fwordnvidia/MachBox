//! Pure-Rust Steam authentication (`IAuthenticationService` over HTTPS + `rustls`/`ring`).
//!
//! Supports QR challenge/poll login, password + RSA + Steam Guard (email/TOTP/device confirm)
//! login, and silent `refresh_token` session restoration. Secrets are never written to logs.

use std::fmt;
use std::future::Future;
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine as _;
use rand::rngs::OsRng;
use rsa::BigUint;
use rsa::Pkcs1v15Encrypt;
use rsa::RsaPublicKey;
use serde::de::Deserializer;
use serde::{Deserialize, Serialize};

use super::proto::{
    decode_generate_access_token_resp, encode_begin_auth_credentials_req_with_guard,
    encode_begin_auth_qr_req, encode_generate_access_token_req, encode_get_rsa_key_req,
    encode_poll_auth_req, encode_update_steam_guard_code_req, is_steam_china_challenge_url,
    BeginAuthViaCredentialsResponse, BeginAuthViaQrResponse, PasswordRsaPublicKey,
    PollAuthStatusResponse,
};
use super::{redact_secret, SteamError};

fn deserialize_opt_u64_from_str_or_num<'de, D>(deserializer: D) -> Result<Option<u64>, D::Error>
where
    D: Deserializer<'de>,
{
    let val: Option<serde_json::Value> = Option::deserialize(deserializer)?;
    match val {
        None | Some(serde_json::Value::Null) => Ok(None),
        Some(serde_json::Value::Number(n)) => n
            .as_u64()
            .map(Some)
            .ok_or_else(|| serde::de::Error::custom("invalid u64 number")),
        Some(serde_json::Value::String(s)) => {
            let t = s.trim();
            if t.is_empty() {
                Ok(None)
            } else {
                t.parse::<u64>()
                    .map(Some)
                    .map_err(|_| serde::de::Error::custom("invalid u64 decimal string"))
            }
        }
        Some(_) => Err(serde::de::Error::custom("expected string or u64")),
    }
}

pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Serializable authenticated Steam session.
///
/// Custom `Debug` implementation redacts `refresh_token` and `access_token`.
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct SteamSession {
    pub steam_id: u64,
    pub account_name: String,
    pub refresh_token: String,
    pub access_token: String,
    #[serde(default)]
    pub client_id: u64,
}

impl fmt::Debug for SteamSession {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SteamSession")
            .field("steam_id", &self.steam_id)
            .field("account_name", &self.account_name)
            .field("refresh_token", &redact_secret(&self.refresh_token))
            .field("access_token", &redact_secret(&self.access_token))
            .field("client_id", &self.client_id)
            .finish()
    }
}

/// QR login challenge returned by `start_qr_login`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct QrChallenge {
    pub client_id: u64,
    pub request_id: String,
    pub challenge_url: String,
    pub interval_secs: f32,
}

/// Result of polling a QR login session.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct QrPollResult {
    /// `"pending"`, `"authenticated"`, or `"expired"`.
    pub status: String,
    pub new_challenge_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_client_id: Option<u64>,
    #[serde(default)]
    pub had_remote_interaction: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub guard_data: Option<String>,
    pub session: Option<SteamSession>,
}

/// Credentials login payload (deserializable from JSON).
///
/// Custom `Debug` redacts `password`.
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CredentialsLoginRequest {
    pub account_name: String,
    pub password: String,
    #[serde(default)]
    pub guard_code: Option<String>,
    /// Optional hint: `"email"`, `"totp"`, or `"device_confirm"`.
    #[serde(default)]
    pub guard_type: Option<String>,
    /// Optional existing challenge `client_id` / `request_id` when submitting a follow-up guard code.
    #[serde(default, deserialize_with = "deserialize_opt_u64_from_str_or_num")]
    pub client_id: Option<u64>,
    #[serde(default)]
    pub request_id: Option<String>,
    #[serde(default, deserialize_with = "deserialize_opt_u64_from_str_or_num")]
    pub steam_id: Option<u64>,
    /// Optional persisted `guard_data` returned from a previous authenticated session.
    #[serde(default)]
    pub guard_data: Option<String>,
}

impl fmt::Debug for CredentialsLoginRequest {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CredentialsLoginRequest")
            .field("account_name", &self.account_name)
            .field("password", &redact_secret(&self.password))
            .field("guard_code", &self.guard_code.as_deref().map(redact_secret))
            .field("guard_type", &self.guard_type)
            .field("client_id", &self.client_id)
            .field("steam_id", &self.steam_id)
            .field("guard_data", &self.guard_data.as_deref().map(redact_secret))
            .finish()
    }
}

/// Result of a credentials login attempt.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct CredentialsLoginResult {
    /// `"authenticated"`, `"guard_required"`, or `"device_confirm_pending"`.
    pub status: String,
    pub guard_type: Option<String>,
    pub client_id: Option<u64>,
    pub request_id: Option<String>,
    pub steam_id: Option<u64>,
    #[serde(default)]
    pub can_code_device: bool,
    #[serde(default)]
    pub can_code_email: bool,
    #[serde(default)]
    pub can_approve_device: bool,
    #[serde(default)]
    pub can_approve_email: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub email_hint: Option<String>,
    #[serde(default)]
    pub poll_interval_sec: f32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub guard_data: Option<String>,
    pub session: Option<SteamSession>,
}

/// Decoded non-secret claims from a Steam JWT token.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct JwtClaims {
    pub steam_id: u64,
    pub exp: u64,
    pub aud: Vec<String>,
}

impl JwtClaims {
    /// Returns `true` if `exp` is present and expires within `skew_secs` of `now_unix`.
    pub fn is_expired(&self, now_unix: u64, skew_secs: u64) -> bool {
        self.exp > 0 && self.exp <= now_unix.saturating_add(skew_secs)
    }

    /// Returns `true` if `aud` includes `needle` (case-insensitive).
    pub fn has_audience(&self, needle: &str) -> bool {
        self.aud.iter().any(|a| a.eq_ignore_ascii_case(needle))
    }

    /// Returns `true` when audiences include `"client"` or `"renew"` (or omitted in mock tokens).
    pub fn is_cm_compatible(&self) -> bool {
        self.aud.is_empty() || self.has_audience("client") || self.has_audience("renew")
    }
}

/// Resolves the canonical 64-bit SteamID from `session`, falling back to JWT `sub`.
pub fn resolve_session_steam_id(session: &SteamSession) -> u64 {
    if session.steam_id != 0 {
        return session.steam_id;
    }
    if let Ok(c) = parse_jwt_claims(&session.refresh_token) {
        if c.steam_id != 0 {
            return c.steam_id;
        }
    }
    if let Ok(c) = parse_jwt_claims(&session.access_token) {
        if c.steam_id != 0 {
            return c.steam_id;
        }
    }
    0
}

/// Parses non-secret `sub` (steam_id), `exp`, and `aud` fields from a Steam JWT.
pub fn parse_jwt_claims(jwt: &str) -> Result<JwtClaims, SteamError> {
    let mut parts = jwt.split('.');
    let _hdr = parts
        .next()
        .ok_or_else(|| SteamError::AuthRequired("malformed token header".to_string()))?;
    let payload_b64 = parts
        .next()
        .ok_or_else(|| SteamError::AuthRequired("malformed token payload".to_string()))?;
    let _sig = parts
        .next()
        .ok_or_else(|| SteamError::AuthRequired("malformed token signature".to_string()))?;

    let decoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(payload_b64)
        .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(payload_b64))
        .map_err(|_| SteamError::AuthRequired("token payload decoding failed".to_string()))?;

    let v: serde_json::Value = serde_json::from_slice(&decoded)
        .map_err(|_| SteamError::AuthRequired("token payload is not JSON".to_string()))?;
    let steam_id = v
        .get("sub")
        .and_then(|s| s.as_str())
        .and_then(|s| s.parse::<u64>().ok())
        .or_else(|| v.get("sub").and_then(|n| n.as_u64()))
        .unwrap_or(0);
    let exp = v.get("exp").and_then(|e| e.as_u64()).unwrap_or(0);
    let mut aud = Vec::new();
    match v.get("aud") {
        Some(serde_json::Value::Array(arr)) => {
            for item in arr {
                if let Some(s) = item.as_str() {
                    if !s.trim().is_empty() {
                        aud.push(s.trim().to_string());
                    }
                }
            }
        }
        Some(serde_json::Value::String(s)) => {
            if !s.trim().is_empty() {
                aud.push(s.trim().to_string());
            }
        }
        _ => {}
    }
    if steam_id == 0 {
        return Err(SteamError::AuthRequired(
            "token missing valid SteamID subject".to_string(),
        ));
    }
    Ok(JwtClaims { steam_id, exp, aud })
}

/// Pluggable transport trait for `IAuthenticationService` WebAPI requests.
pub trait AuthApiTransport: Send + Sync {
    fn call_service<'a>(
        &'a self,
        interface_method: &'a str,
        use_post: bool,
        input_protobuf: &'a [u8],
    ) -> BoxFuture<'a, Result<Vec<u8>, SteamError>>;
}

/// Live HTTPS transport using `reqwest` (`rustls` + `ring` + `webpki-roots`).
pub struct HttpAuthApiTransport {
    direct_v4_client: reqwest::Client,
    direct_dual_client: reqwest::Client,
    proxy_client: reqwest::Client,
    base_url: String,
}

impl HttpAuthApiTransport {
    pub fn new() -> Result<Self, SteamError> {
        let direct_v4_client = super::build_steam_http_client(10, true, false)?;
        let direct_dual_client = super::build_steam_http_client(10, false, false)?;
        let proxy_client = super::build_steam_http_client(10, false, true)?;
        Ok(Self {
            direct_v4_client,
            direct_dual_client,
            proxy_client,
            base_url: "https://api.steampowered.com".to_string(),
        })
    }
}

fn percent_encode_base64_param(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len() + 16);
    for b in raw.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            _ => {
                out.push('%');
                let hi = (b >> 4) & 0xF;
                let lo = b & 0xF;
                out.push(char::from_digit(hi as u32, 16).unwrap_or('0').to_ascii_uppercase());
                out.push(char::from_digit(lo as u32, 16).unwrap_or('0').to_ascii_uppercase());
            }
        }
    }
    out
}

impl AuthApiTransport for HttpAuthApiTransport {
    fn call_service<'a>(
        &'a self,
        interface_method: &'a str,
        use_post: bool,
        input_protobuf: &'a [u8],
    ) -> BoxFuture<'a, Result<Vec<u8>, SteamError>> {
        Box::pin(async move {
            let encoded = base64::engine::general_purpose::STANDARD.encode(input_protobuf);
            let encoded_pct = percent_encode_base64_param(&encoded);
            let url = format!("{}/{}/", self.base_url.trim_end_matches('/'), interface_method);

            let mut last_err: Option<SteamError> = None;

            let tiers = if super::has_env_proxy() {
                [
                    (0u64, &self.proxy_client),
                    (100u64, &self.direct_v4_client),
                    (200u64, &self.direct_dual_client),
                ]
            } else {
                [
                    (0u64, &self.direct_v4_client),
                    (100u64, &self.direct_dual_client),
                    (200u64, &self.proxy_client),
                ]
            };
            for (delay_ms, active_client) in tiers {
                if delay_ms > 0 {
                    tokio::time::sleep(std::time::Duration::from_millis(delay_ms)).await;
                }

                let send_res = if use_post {
                    let body = format!("input_protobuf_encoded={encoded_pct}");
                    active_client
                        .post(&url)
                        .header("Content-Type", "application/x-www-form-urlencoded")
                        .body(body)
                        .send()
                        .await
                } else {
                    let full_url = format!("{url}?input_protobuf_encoded={encoded_pct}");
                    active_client.get(&full_url).send().await
                };

                let resp = match send_res {
                    Ok(r) => r,
                    Err(e) => {
                        last_err = Some(SteamError::Network(format!(
                            "Steam auth request failed: {}",
                            super::format_reqwest_error(&e)
                        )));
                        continue;
                    }
                };

                let eresult = resp
                    .headers()
                    .get("x-eresult")
                    .and_then(|v| v.to_str().ok())
                    .and_then(|s| s.parse::<i32>().ok())
                    .unwrap_or(1);

                if !resp.status().is_success() {
                    let st = resp.status();
                    if st.is_server_error() || st.as_u16() == 429 {
                        last_err = Some(SteamError::Network(format!("Steam auth HTTP status {st}")));
                        continue;
                    }
                    return Err(SteamError::Network(format!("Steam auth HTTP status {st}")));
                }

                if eresult != 1 {
                    return match eresult {
                        5 => Err(SteamError::AuthRequired(
                            "invalid account credentials or guard code (EResult=5)".to_string(),
                        )),
                        18 => Err(SteamError::AuthRequired(
                            "account not found on selected region (EResult=18)".to_string(),
                        )),
                        20 => Err(SteamError::Network("Steam auth service unavailable".to_string())),
                        27 | 42 => Err(SteamError::AuthRequired(format!(
                            "auth session expired (EResult={eresult})"
                        ))),
                        84 => Err(SteamError::Network("Steam auth rate limited (try later)".to_string())),
                        118 => Err(SteamError::AuthRequired(
                            "Steam region/SSA agreement mismatch (EResult=118 MustAgreeToSSA)".to_string(),
                        )),
                        _ => Err(SteamError::AuthRequired(format!(
                            "Steam authentication rejected (EResult={eresult})"
                        ))),
                    };
                }

                match resp.bytes().await {
                    Ok(bytes) => return Ok(bytes.to_vec()),
                    Err(e) => {
                        last_err = Some(SteamError::Network(format!(
                            "Steam auth body read failed: {}",
                            super::format_reqwest_error(&e)
                        )));
                    }
                }
            }

            Err(last_err.unwrap_or_else(|| SteamError::Network("Steam auth request failed".to_string())))
        })
    }
}

/// Hybrid international transport: prefers Valve international CM WebSockets
/// (`CmAuthTransport`) so auth is never GeoIP-routed to Steam China (`store.steamchina.com`),
/// and locks QR poll affinity to the international CM channel once QR begins over CM.
pub struct HybridAuthTransport {
    cm: std::sync::Arc<super::cm::CmAuthTransport>,
    http: HttpAuthApiTransport,
    qr_cm_affinity: AtomicBool,
}

static SHARED_HYBRID_AUTH_TRANSPORT: std::sync::OnceLock<std::sync::Arc<HybridAuthTransport>> =
    std::sync::OnceLock::new();

impl HybridAuthTransport {
    pub fn shared() -> Result<std::sync::Arc<Self>, SteamError> {
        if let Some(existing) = SHARED_HYBRID_AUTH_TRANSPORT.get() {
            return Ok(std::sync::Arc::clone(existing));
        }
        let cm = super::cm::CmAuthTransport::shared()?;
        let http = HttpAuthApiTransport::new()?;
        let created = std::sync::Arc::new(Self {
            cm,
            http,
            qr_cm_affinity: AtomicBool::new(true),
        });
        let _ = SHARED_HYBRID_AUTH_TRANSPORT.set(std::sync::Arc::clone(&created));
        Ok(std::sync::Arc::clone(
            SHARED_HYBRID_AUTH_TRANSPORT.get().expect("hybrid auth transport"),
        ))
    }

    pub async fn reset_cm_connection(&self) {
        self.cm.reset_connection().await;
    }
}

pub async fn start_qr_with_affinity(
    cm: &dyn AuthApiTransport,
    http: &dyn AuthApiTransport,
    cm_affinity: &AtomicBool,
) -> Result<QrChallenge, SteamError> {
    match start_qr_login(cm).await {
        Ok(ch) => {
            cm_affinity.store(true, Ordering::SeqCst);
            Ok(ch)
        }
        Err(SteamError::Network(_)) => {
            let ch = start_qr_login(http).await?;
            cm_affinity.store(false, Ordering::SeqCst);
            Ok(ch)
        }
        Err(e) => Err(e),
    }
}

pub async fn poll_qr_with_affinity(
    cm: &dyn AuthApiTransport,
    http: &dyn AuthApiTransport,
    cm_affinity: &AtomicBool,
    client_id: u64,
    request_id_b64: &str,
) -> Result<QrPollResult, SteamError> {
    if cm_affinity.load(Ordering::SeqCst) {
        // Strict international CM session affinity: NEVER downgrade an active CM QR session
        // to domestic GeoIP HTTP WebAPI on transient WebSocket reconnects.
        poll_qr_login(cm, client_id, request_id_b64).await
    } else {
        poll_qr_login(http, client_id, request_id_b64).await
    }
}

impl AuthApiTransport for HybridAuthTransport {
    fn call_service<'a>(
        &'a self,
        interface_method: &'a str,
        use_post: bool,
        input_protobuf: &'a [u8],
    ) -> BoxFuture<'a, Result<Vec<u8>, SteamError>> {
        Box::pin(async move {
            match self
                .cm
                .call_service(interface_method, use_post, input_protobuf)
                .await
            {
                Ok(bytes) => Ok(bytes),
                Err(SteamError::Network(_)) => {
                    self.http
                        .call_service(interface_method, use_post, input_protobuf)
                        .await
                }
                Err(e) => Err(e),
            }
        })
    }
}

fn confirmation_label(code_type: u32) -> &'static str {
    match code_type {
        2 => "email",
        3 => "totp",
        4 => "device_confirm",
        5 => "email_confirm",
        _ => "guard",
    }
}

fn confirmation_code_type(hint: Option<&str>, allowed: &[super::proto::AllowedConfirmation]) -> u32 {
    if let Some(h) = hint {
        match h.to_ascii_lowercase().as_str() {
            "email" => return 2,
            "totp" | "device_code" | "mobile" => return 3,
            "device_confirm" => return 4,
            _ => {}
        }
    }
    if let Some(first) = allowed.iter().find(|c| matches!(c.confirmation_type, 2 | 3)) {
        return first.confirmation_type;
    }
    3
}

fn decode_hex_biguint(hex_str: &str, label: &str) -> Result<BigUint, SteamError> {
    let trimmed = hex_str.trim();
    if trimmed.is_empty() {
        return Err(SteamError::Crypto(format!("empty Steam RSA {label}")));
    }
    let padded = if trimmed.len() % 2 == 1 {
        format!("0{trimmed}")
    } else {
        trimmed.to_string()
    };
    let bytes = hex::decode(&padded)
        .map_err(|_| SteamError::Crypto(format!("invalid Steam RSA {label} hex")))?;
    Ok(BigUint::from_bytes_be(&bytes))
}

/// Encrypts a Steam password with Valve's hex RSA modulus & exponent using PKCS#1 v1.5.
pub fn encrypt_steam_password(password: &str, mod_hex: &str, exp_hex: &str) -> Result<String, SteamError> {
    let n = decode_hex_biguint(mod_hex, "modulus")?;
    let e = decode_hex_biguint(exp_hex, "exponent")?;
    let pub_key = RsaPublicKey::new(n, e)
        .map_err(|err| SteamError::Crypto(format!("invalid Steam RSA key: {err}")))?;
    let mut rng = OsRng;
    let encrypted = pub_key
        .encrypt(&mut rng, Pkcs1v15Encrypt, password.as_bytes())
        .map_err(|err| SteamError::Crypto(format!("RSA password encryption failed: {err}")))?;
    Ok(base64::engine::general_purpose::STANDARD.encode(encrypted))
}

/// Initiates a Steam QR code authentication session.
pub async fn start_qr_login(transport: &dyn AuthApiTransport) -> Result<QrChallenge, SteamError> {
    let req_bytes = encode_begin_auth_qr_req("MachBox iOS");
    let resp_bytes = transport
        .call_service("IAuthenticationService/BeginAuthSessionViaQR/v1", true, &req_bytes)
        .await?;
    let resp = BeginAuthViaQrResponse::decode(&resp_bytes)?;
    if resp.client_id == 0 || resp.challenge_url.is_empty() {
        return Err(SteamError::Protocol(
            "Steam BeginAuthSessionViaQR returned empty challenge".to_string(),
        ));
    }
    if is_steam_china_challenge_url(&resp.challenge_url) {
        return Err(SteamError::Protocol(format!(
            "region-polluted Steam China QR challenge rejected ({})",
            resp.challenge_url
        )));
    }
    Ok(QrChallenge {
        client_id: resp.client_id,
        request_id: base64::engine::general_purpose::STANDARD.encode(&resp.request_id),
        challenge_url: resp.challenge_url,
        interval_secs: if resp.interval > 0.0 { resp.interval } else { 5.0 },
    })
}

/// Initiates an international QR code login challenge, rotating international CM nodes if
/// a node ever returns a `steamchina.com` URL.
pub async fn start_international_qr_login(
    transport: &HybridAuthTransport,
) -> Result<QrChallenge, SteamError> {
    let mut last_err = None;
    for _ in 0..3 {
        match start_qr_with_affinity(
            transport.cm.as_ref(),
            &transport.http,
            &transport.qr_cm_affinity,
        )
        .await
        {
            Ok(ch) => return Ok(ch),
            Err(e) => {
                transport.reset_cm_connection().await;
                last_err = Some(e);
            }
        }
    }
    Err(last_err.unwrap_or_else(|| SteamError::Network("failed starting international QR login".to_string())))
}

/// Polls an active international QR login session with strict CM session affinity.
pub async fn poll_international_qr_login(
    transport: &HybridAuthTransport,
    client_id: u64,
    request_id_b64: &str,
) -> Result<QrPollResult, SteamError> {
    poll_qr_with_affinity(
        transport.cm.as_ref(),
        &transport.http,
        &transport.qr_cm_affinity,
        client_id,
        request_id_b64,
    )
    .await
}

/// Polls an active QR or Steam Guard authentication session.
pub async fn poll_qr_login(
    transport: &dyn AuthApiTransport,
    client_id: u64,
    request_id_b64: &str,
) -> Result<QrPollResult, SteamError> {
    if client_id == 0 || request_id_b64.trim().is_empty() {
        return Err(SteamError::InvalidInput(
            "client_id and request_id are required".to_string(),
        ));
    }
    let request_id = base64::engine::general_purpose::STANDARD
        .decode(request_id_b64.trim())
        .map_err(|e| SteamError::InvalidInput(format!("invalid base64 request_id: {e}")))?;

    let req_bytes = encode_poll_auth_req(client_id, &request_id);
    let resp_bytes = transport
        .call_service("IAuthenticationService/PollAuthSessionStatus/v1", true, &req_bytes)
        .await?;
    let resp = PollAuthStatusResponse::decode(&resp_bytes)?;

    if !resp.refresh_token.is_empty() {
        let steam_id = parse_jwt_claims(&resp.refresh_token)
            .map(|c| c.steam_id)
            .ok()
            .or_else(|| parse_jwt_claims(&resp.access_token).map(|c| c.steam_id).ok())
            .unwrap_or(0);
        return Ok(QrPollResult {
            status: "authenticated".to_string(),
            new_challenge_url: None,
            new_client_id: None,
            had_remote_interaction: true,
            guard_data: if resp.new_guard_data.is_empty() {
                None
            } else {
                Some(resp.new_guard_data)
            },
            session: Some(SteamSession {
                steam_id,
                account_name: resp.account_name,
                refresh_token: resp.refresh_token,
                access_token: resp.access_token,
                client_id: if resp.new_client_id != 0 {
                    resp.new_client_id
                } else {
                    client_id
                },
            }),
        });
    }

    Ok(QrPollResult {
        status: "pending".to_string(),
        new_challenge_url: if resp.new_challenge_url.is_empty() {
            None
        } else {
            Some(resp.new_challenge_url)
        },
        new_client_id: if resp.new_client_id != 0 {
            Some(resp.new_client_id)
        } else {
            None
        },
        had_remote_interaction: resp.had_remote_interaction,
        guard_data: if resp.new_guard_data.is_empty() {
            None
        } else {
            Some(resp.new_guard_data)
        },
        session: None,
    })
}

/// Authenticates using Steam account credentials + optional Steam Guard code.
pub async fn login_with_credentials(
    transport: &dyn AuthApiTransport,
    req: &CredentialsLoginRequest,
) -> Result<CredentialsLoginResult, SteamError> {
    // Follow-up 2FA code submission against an already-open auth session:
    if let (Some(cid), Some(req_id_b64), Some(code)) = (
        req.client_id,
        req.request_id.as_deref(),
        req.guard_code.as_deref(),
    ) {
        let steam_id = req.steam_id.ok_or_else(|| {
            SteamError::InvalidInput("steam_id is required when submitting follow-up guard code".to_string())
        })?;
        let code_type = confirmation_code_type(req.guard_type.as_deref(), &[]);
        let update_bytes = encode_update_steam_guard_code_req(cid, steam_id, code.trim(), code_type);
        transport
            .call_service(
                "IAuthenticationService/UpdateAuthSessionWithSteamGuardCode/v1",
                true,
                &update_bytes,
            )
            .await?;

        let poll = poll_qr_login(transport, cid, req_id_b64).await?;
        if let Some(session) = poll.session {
            return Ok(CredentialsLoginResult {
                status: "authenticated".to_string(),
                guard_type: None,
                client_id: Some(cid),
                request_id: Some(req_id_b64.to_string()),
                steam_id: Some(session.steam_id),
                guard_data: poll.guard_data,
                session: Some(session),
                ..Default::default()
            });
        }
        return Ok(CredentialsLoginResult {
            status: "device_confirm_pending".to_string(),
            guard_type: req.guard_type.clone(),
            client_id: Some(cid),
            request_id: Some(req_id_b64.to_string()),
            steam_id: Some(steam_id),
            can_approve_device: true,
            guard_data: poll.guard_data,
            session: None,
            ..Default::default()
        });
    }

    if req.account_name.trim().is_empty() || req.password.is_empty() {
        return Err(SteamError::InvalidInput(
            "account_name and password are required".to_string(),
        ));
    }

    // 1. Fetch RSA key for account
    let rsa_req = encode_get_rsa_key_req(req.account_name.trim());
    let rsa_resp_bytes = transport
        .call_service("IAuthenticationService/GetPasswordRSAPublicKey/v1", false, &rsa_req)
        .await?;
    let rsa_key = PasswordRsaPublicKey::decode(&rsa_resp_bytes)?;
    let encrypted_b64 =
        encrypt_steam_password(&req.password, &rsa_key.publickey_mod, &rsa_key.publickey_exp)?;

    // 2. Begin credentials session
    let cred_req = encode_begin_auth_credentials_req_with_guard(
        "MachBox iOS",
        req.account_name.trim(),
        &encrypted_b64,
        rsa_key.timestamp,
        req.guard_data.as_deref(),
    );
    let cred_resp_bytes = transport
        .call_service(
            "IAuthenticationService/BeginAuthSessionViaCredentials/v1",
            true,
            &cred_req,
        )
        .await?;
    let cred_resp = BeginAuthViaCredentialsResponse::decode(&cred_resp_bytes)?;
    let req_id_b64 = base64::engine::general_purpose::STANDARD.encode(&cred_resp.request_id);

    // 3. Submit Steam Guard code immediately if caller passed it up-front
    if let Some(code) = req.guard_code.as_deref().filter(|c| !c.trim().is_empty()) {
        let code_type =
            confirmation_code_type(req.guard_type.as_deref(), &cred_resp.allowed_confirmations);
        let update_bytes = encode_update_steam_guard_code_req(
            cred_resp.client_id,
            cred_resp.steamid,
            code.trim(),
            code_type,
        );
        transport
            .call_service(
                "IAuthenticationService/UpdateAuthSessionWithSteamGuardCode/v1",
                true,
                &update_bytes,
            )
            .await?;
    }

    // 4. Poll once to check whether tokens are already minted
    let poll = poll_qr_login(transport, cred_resp.client_id, &req_id_b64).await?;
    if let Some(mut session) = poll.session {
        if session.account_name.is_empty() {
            session.account_name = req.account_name.trim().to_string();
        }
        if session.steam_id == 0 {
            session.steam_id = cred_resp.steamid;
        }
        return Ok(CredentialsLoginResult {
            status: "authenticated".to_string(),
            guard_type: None,
            client_id: Some(cred_resp.client_id),
            request_id: Some(req_id_b64),
            steam_id: Some(session.steam_id),
            guard_data: poll.guard_data,
            session: Some(session),
            ..Default::default()
        });
    }

    // Inspect ALL allowed confirmations (1:1 with upstream SwiftSteam SteamCredentialAuth.swift).
    let can_code_email = cred_resp
        .allowed_confirmations
        .iter()
        .any(|c| c.confirmation_type == 2);
    let can_code_device = cred_resp
        .allowed_confirmations
        .iter()
        .any(|c| c.confirmation_type == 3);
    let can_approve_device = cred_resp
        .allowed_confirmations
        .iter()
        .any(|c| c.confirmation_type == 4);
    let can_approve_email = cred_resp
        .allowed_confirmations
        .iter()
        .any(|c| c.confirmation_type == 5);
    let email_hint = cred_resp
        .allowed_confirmations
        .iter()
        .find(|c| c.confirmation_type == 2 && !c.associated_message.trim().is_empty())
        .map(|c| c.associated_message.trim().to_string());
    let poll_interval_sec = if cred_resp.interval.is_finite() && cred_resp.interval > 0.0 {
        cred_resp.interval.clamp(1.0, 15.0)
    } else {
        3.0
    };

    let (status, label) = if can_code_device {
        ("guard_required".to_string(), confirmation_label(3).to_string())
    } else if can_code_email {
        ("guard_required".to_string(), confirmation_label(2).to_string())
    } else if can_approve_device {
        (
            "device_confirm_pending".to_string(),
            confirmation_label(4).to_string(),
        )
    } else if can_approve_email {
        (
            "device_confirm_pending".to_string(),
            confirmation_label(5).to_string(),
        )
    } else {
        let primary_conf = cred_resp
            .allowed_confirmations
            .first()
            .map(|c| c.confirmation_type)
            .unwrap_or(3);
        (
            if primary_conf == 4 {
                "device_confirm_pending".to_string()
            } else {
                "guard_required".to_string()
            },
            confirmation_label(primary_conf).to_string(),
        )
    };

    Ok(CredentialsLoginResult {
        status,
        guard_type: Some(label),
        client_id: Some(cred_resp.client_id),
        request_id: Some(req_id_b64),
        steam_id: Some(cred_resp.steamid),
        can_code_device,
        can_code_email,
        can_approve_device,
        can_approve_email,
        email_hint,
        poll_interval_sec,
        guard_data: poll.guard_data,
        session: None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    struct MockCredTransport {
        calls: Mutex<Vec<(String, bool, Vec<u8>)>>,
        rsa_resp: Vec<u8>,
        begin_resp: Vec<u8>,
        poll_resp: Vec<u8>,
    }

    impl AuthApiTransport for MockCredTransport {
        fn call_service<'a>(
            &'a self,
            method: &'a str,
            use_post: bool,
            input: &'a [u8],
        ) -> BoxFuture<'a, Result<Vec<u8>, SteamError>> {
            let m = method.to_string();
            let data = input.to_vec();
            Box::pin(async move {
                self.calls.lock().unwrap().push((m.clone(), use_post, data));
                if m.contains("GetPasswordRSAPublicKey") {
                    Ok(self.rsa_resp.clone())
                } else if m.contains("BeginAuthSessionViaCredentials") {
                    Ok(self.begin_resp.clone())
                } else if m.contains("PollAuthSessionStatus") {
                    Ok(self.poll_resp.clone())
                } else {
                    Ok(vec![])
                }
            })
        }
    }

    #[tokio::test]
    async fn test_credentials_multi_confirmation_and_guard_data_roundtrip() {
        let rsa_priv = rsa::RsaPrivateKey::new(&mut OsRng, 1024).unwrap();
        let rsa_key = rsa_priv.to_public_key();
        use rsa::traits::PublicKeyParts as _;
        let rsa_resp = PasswordRsaPublicKey {
            publickey_mod: hex::encode(rsa_key.n().to_bytes_be()),
            publickey_exp: hex::encode(rsa_key.e().to_bytes_be()),
            timestamp: 123456789,
        }
        .encode();
        let begin_resp = BeginAuthViaCredentialsResponse {
            client_id: 987654321,
            request_id: vec![1, 2, 3, 4],
            interval: 2.5,
            allowed_confirmations: vec![
                super::super::proto::AllowedConfirmation {
                    confirmation_type: 4,
                    associated_message: String::new(),
                },
                super::super::proto::AllowedConfirmation {
                    confirmation_type: 3,
                    associated_message: String::new(),
                },
                super::super::proto::AllowedConfirmation {
                    confirmation_type: 2,
                    associated_message: "example.com".to_string(),
                },
            ],
            steamid: 76561198000000001,
        }
        .encode();
        let poll_resp = PollAuthStatusResponse {
            new_client_id: 0,
            new_challenge_url: String::new(),
            refresh_token: String::new(),
            access_token: String::new(),
            had_remote_interaction: false,
            account_name: String::new(),
            new_guard_data: "GD_PREV_TOKEN".to_string(),
        }
        .encode();
        let mock = MockCredTransport {
            calls: Mutex::new(vec![]),
            rsa_resp,
            begin_resp,
            poll_resp,
        };
        let req = CredentialsLoginRequest {
            account_name: "alice".to_string(),
            password: "secret-password".to_string(),
            guard_data: Some("GD_SAVED_TOKEN".to_string()),
            ..Default::default()
        };
        let res = login_with_credentials(&mock, &req).await.unwrap();
        assert_eq!(res.status, "guard_required");
        assert!(res.can_code_device);
        assert!(res.can_code_email);
        assert!(res.can_approve_device);
        assert_eq!(res.email_hint.as_deref(), Some("example.com"));
        assert!((res.poll_interval_sec - 2.5).abs() < 0.01);
        assert_eq!(res.guard_data.as_deref(), Some("GD_PREV_TOKEN"));

        // Verify field 10 (guard_data) was sent on BeginAuthSessionViaCredentials via POST.
        let calls = mock.calls.lock().unwrap();
        assert_eq!(calls[0].1, false); // GET for GetPasswordRSAPublicKey
        assert_eq!(calls[1].1, true); // POST for BeginAuthSessionViaCredentials
        assert_eq!(calls[2].1, true); // POST for PollAuthSessionStatus
        let mut r = super::super::proto::ProtoReader::new(&calls[1].2);
        let mut found_guard = None;
        while let Some((num, val)) = r.next_field().unwrap() {
            if num == 10 {
                found_guard = val.as_str();
            }
        }
        assert_eq!(found_guard.as_deref(), Some("GD_SAVED_TOKEN"));
    }
}

/// Restores a session from a persisted `refresh_token` by validating JWT expiry and minting a fresh `access_token`.
pub async fn restore_session_from_refresh_token(
    transport: &dyn AuthApiTransport,
    refresh_token: &str,
    account_name_hint: Option<&str>,
) -> Result<SteamSession, SteamError> {
    let trimmed = refresh_token.trim();
    if trimmed.is_empty() {
        return Err(SteamError::AuthRequired(
            "empty refresh_token cannot restore Steam session".to_string(),
        ));
    }

    let claims = parse_jwt_claims(trimmed)?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    if claims.exp > 0 && claims.exp <= now {
        return Err(SteamError::AuthRequired(
            "stored refresh_token has expired; please sign in again".to_string(),
        ));
    }

    let req_bytes = encode_generate_access_token_req(trimmed, claims.steam_id);
    let resp_bytes = transport
        .call_service("IAuthenticationService/GenerateAccessTokenForApp/v1", true, &req_bytes)
        .await?;
    let (access_token, rotated_refresh) = decode_generate_access_token_resp(&resp_bytes)?;
    if access_token.is_empty() {
        return Err(SteamError::AuthRequired(
            "Steam did not issue an access_token for refresh_token".to_string(),
        ));
    }

    Ok(SteamSession {
        steam_id: claims.steam_id,
        account_name: account_name_hint.unwrap_or_default().to_string(),
        refresh_token: if rotated_refresh.is_empty() {
            trimmed.to_string()
        } else {
            rotated_refresh
        },
        access_token,
        client_id: 0,
    })
}

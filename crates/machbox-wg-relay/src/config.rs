#[cfg(feature = "server")]
use std::net::Ipv4Addr;

use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use boringtun::x25519::{PublicKey, StaticSecret};
use rand_core::OsRng;
#[cfg(feature = "server")]
use serde::{Deserialize, Serialize};

#[cfg(feature = "server")]
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PeerConfig {
    pub name: String,
    pub public_key: String,
    pub assigned_ip: String,
}

#[cfg(feature = "server")]
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RelayConfig {
    pub server_private_key: String,
    pub server_public_key: String,
    pub endpoint: String,
    #[serde(default = "default_loopback_ip")]
    pub loopback_ip: String,
    #[serde(default)]
    pub peers: Vec<PeerConfig>,
}

#[cfg(feature = "server")]
fn default_loopback_ip() -> String {
    "10.7.0.1".to_string()
}

/// Generates a Curve25519 keypair encoded as standard base64 strings `(private_b64, public_b64)`.
pub fn generate_keypair_b64() -> (String, String) {
    let secret = StaticSecret::random_from_rng(OsRng);
    let public = PublicKey::from(&secret);
    (B64.encode(secret.to_bytes()), B64.encode(public.as_bytes()))
}

pub fn decode_secret_key(b64: &str) -> Result<StaticSecret, String> {
    let raw = B64
        .decode(b64.trim())
        .map_err(|e| format!("invalid base64 private key: {e}"))?;
    let bytes: [u8; 32] = raw
        .try_into()
        .map_err(|_| "private key must decode to 32 bytes".to_string())?;
    Ok(StaticSecret::from(bytes))
}

pub fn decode_public_key(b64: &str) -> Result<PublicKey, String> {
    let raw = B64
        .decode(b64.trim())
        .map_err(|e| format!("invalid base64 public key: {e}"))?;
    let bytes: [u8; 32] = raw
        .try_into()
        .map_err(|_| "public key must decode to 32 bytes".to_string())?;
    Ok(PublicKey::from(bytes))
}

/// Renders a zero-credential WireGuard `.conf` routing ONLY `<loopback_ip>/32` through the relay.
#[cfg(feature = "server")]
pub fn render_wireguard_conf(
    client_private_key: &str,
    client_ip: &str,
    server_public_key: &str,
    endpoint: &str,
    loopback_ip: &str,
) -> String {
    format!(
        "[Interface]\nPrivateKey = {client_private_key}\nAddress = {client_ip}/24\n\n[Peer]\nPublicKey = {server_public_key}\nEndpoint = {endpoint}\nAllowedIPs = {loopback_ip}/32\nPersistentKeepalive = 25\n"
    )
}

/// Allocates sequential peer IPs starting at `10.7.0.2` through `10.7.254.254`, skipping `target_ip`.
#[cfg(feature = "server")]
pub fn allocate_next_peer_ip(existing: &[PeerConfig], target_ip: Ipv4Addr) -> Option<Ipv4Addr> {
    let mut used: std::collections::HashSet<u32> =
        std::collections::HashSet::with_capacity(existing.len() + 2);
    used.insert(u32::from(target_ip));
    used.insert(u32::from(Ipv4Addr::new(10, 7, 0, 0)));
    used.insert(u32::from(Ipv4Addr::new(10, 7, 0, 1)));

    for p in existing {
        if let Ok(ip) = p.assigned_ip.parse::<Ipv4Addr>() {
            used.insert(u32::from(ip));
        }
    }

    for third in 0u8..=254u8 {
        for fourth in 2u8..=254u8 {
            let cand = Ipv4Addr::new(10, 7, third, fourth);
            if !used.contains(&u32::from(cand)) {
                return Some(cand);
            }
        }
    }
    None
}

#[cfg(feature = "server")]
impl RelayConfig {
    pub fn init_new(endpoint: impl Into<String>) -> Self {
        let (priv_b64, pub_b64) = generate_keypair_b64();
        Self {
            server_private_key: priv_b64,
            server_public_key: pub_b64,
            endpoint: endpoint.into(),
            loopback_ip: default_loopback_ip(),
            peers: Vec::new(),
        }
    }

    pub fn provision_ephemeral_peer(&mut self, name: impl Into<String>, max_peers: usize) -> Result<(PeerConfig, String), String> {
        let target_ip: Ipv4Addr = self
            .loopback_ip
            .parse()
            .map_err(|_| format!("invalid loopback_ip: {}", self.loopback_ip))?;
        if self.peers.len() >= max_peers.max(1) {
            let trim = self.peers.len() - max_peers.max(1) + 1;
            self.peers.drain(0..trim);
        }
        let assigned = allocate_next_peer_ip(&self.peers, target_ip)
            .ok_or_else(|| "peer IP space exhausted".to_string())?;
        let (c_priv, c_pub) = generate_keypair_b64();
        let peer = PeerConfig {
            name: name.into(),
            public_key: c_pub,
            assigned_ip: assigned.to_string(),
        };
        let conf = render_wireguard_conf(
            &c_priv,
            &peer.assigned_ip,
            &self.server_public_key,
            &self.endpoint,
            &self.loopback_ip,
        );
        self.peers.push(peer.clone());
        Ok((peer, conf))
    }
}

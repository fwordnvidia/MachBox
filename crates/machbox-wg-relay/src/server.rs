use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use boringtun::noise::{Tunn, TunnResult};
use boringtun::x25519::{PublicKey, StaticSecret};
use serde::Serialize;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, UdpSocket};
use tokio::sync::watch;

use crate::config::{decode_public_key, decode_secret_key, generate_keypair_b64, render_wireguard_conf, PeerConfig, RelayConfig};
use crate::reflect::reflect_ipv4_loopback;

const MAX_WG_DATAGRAM: usize = 4096;

struct PeerSlot {
    index: u32,
    public_key_b64: String,
    assigned_ip: Ipv4Addr,
    tunn: Tunn,
    last_endpoint: Option<SocketAddr>,
}

pub struct PeerTable {
    server_private_key: StaticSecret,
    server_public_key_b64: String,
    endpoint: String,
    target_ip: Ipv4Addr,
    max_peers: usize,
    next_index: u32,
    slots: HashMap<u32, PeerSlot>,
    pubkey_to_index: HashMap<String, u32>,
    addr_to_index: HashMap<SocketAddr, u32>,
    lru_order: VecDeque<u32>,
}

impl PeerTable {
    pub fn from_config(cfg: &RelayConfig, max_peers: usize) -> Result<Self, String> {
        let server_private_key = decode_secret_key(&cfg.server_private_key)?;
        let target_ip: Ipv4Addr = cfg
            .loopback_ip
            .parse()
            .map_err(|_| format!("invalid loopback_ip: {}", cfg.loopback_ip))?;
        let mut table = Self {
            server_private_key,
            server_public_key_b64: cfg.server_public_key.clone(),
            endpoint: cfg.endpoint.clone(),
            target_ip,
            max_peers: max_peers.max(1),
            next_index: 1,
            slots: HashMap::new(),
            pubkey_to_index: HashMap::new(),
            addr_to_index: HashMap::new(),
            lru_order: VecDeque::new(),
        };
        for p in &cfg.peers {
            let ip: Ipv4Addr = p
                .assigned_ip
                .parse()
                .map_err(|_| format!("invalid peer IP {}: {}", p.name, p.assigned_ip))?;
            table.upsert_peer_raw(&p.public_key, ip)?;
        }
        Ok(table)
    }

    pub fn peer_count(&self) -> usize {
        self.slots.len()
    }

    fn evict_if_full(&mut self) {
        while self.slots.len() >= self.max_peers {
            if let Some(old_idx) = self.lru_order.pop_front() {
                if let Some(old) = self.slots.remove(&old_idx) {
                    self.pubkey_to_index.remove(&old.public_key_b64);
                    if let Some(ep) = old.last_endpoint {
                        self.addr_to_index.remove(&ep);
                    }
                }
            } else {
                break;
            }
        }
    }

    fn allocate_ip(&self) -> Option<Ipv4Addr> {
        let used: std::collections::HashSet<u32> =
            self.slots.values().map(|s| u32::from(s.assigned_ip)).collect();
        for third in 0u8..=254u8 {
            for fourth in 2u8..=254u8 {
                let ip = Ipv4Addr::new(10, 7, third, fourth);
                if ip != self.target_ip && !used.contains(&u32::from(ip)) {
                    return Some(ip);
                }
            }
        }
        None
    }

    pub fn upsert_peer_raw(&mut self, pub_b64: &str, assigned_ip: Ipv4Addr) -> Result<u32, String> {
        let pub_key: PublicKey = decode_public_key(pub_b64)?;
        if let Some(&existing_idx) = self.pubkey_to_index.get(pub_b64) {
            return Ok(existing_idx);
        }
        self.evict_if_full();
        let idx = loop {
            let candidate = self.next_index & 0x00FF_FFFF;
            self.next_index = self.next_index.wrapping_add(1).max(1);
            if candidate != 0 && !self.slots.contains_key(&candidate) {
                break candidate;
            }
        };
        let tunn = Tunn::new(
            self.server_private_key.clone(),
            pub_key,
            None,
            None,
            idx,
            None,
        );
        self.slots.insert(
            idx,
            PeerSlot {
                index: idx,
                public_key_b64: pub_b64.to_string(),
                assigned_ip,
                tunn,
                last_endpoint: None,
            },
        );
        self.pubkey_to_index.insert(pub_b64.to_string(), idx);
        self.lru_order.push_back(idx);
        Ok(idx)
    }

    pub fn provision_new_peer(&mut self, endpoint_override: Option<&str>) -> Result<ProvisionResponse, String> {
        self.evict_if_full();
        let ip = self
            .allocate_ip()
            .ok_or_else(|| "relay peer pool exhausted".to_string())?;
        let (priv_b64, pub_b64) = generate_keypair_b64();
        let _idx = self.upsert_peer_raw(&pub_b64, ip)?;
        let ep = endpoint_override.unwrap_or(&self.endpoint).to_string();
        let client_ip = ip.to_string();
        let wg_conf = render_wireguard_conf(
            &priv_b64,
            &client_ip,
            &self.server_public_key_b64,
            &ep,
            &self.target_ip.to_string(),
        );
        Ok(ProvisionResponse {
            ok: true,
            client_address: format!("{client_ip}/24"),
            client_private_key: priv_b64,
            client_public_key: pub_b64,
            server_public_key: self.server_public_key_b64.clone(),
            endpoint: ep,
            loopback_ip: self.target_ip.to_string(),
            wg_conf,
        })
    }

    pub fn list_peers(&self) -> Vec<PeerConfig> {
        let mut peers: Vec<(u32, PeerConfig)> = self
            .slots
            .values()
            .map(|s| {
                (
                    s.index,
                    PeerConfig {
                        name: format!("peer-{}", s.index),
                        public_key: s.public_key_b64.clone(),
                        assigned_ip: s.assigned_ip.to_string(),
                    },
                )
            })
            .collect();
        peers.sort_by_key(|(idx, _)| *idx);
        peers.into_iter().map(|(_, p)| p).collect()
    }

    pub fn to_relay_config(&self) -> RelayConfig {
        RelayConfig {
            server_private_key: B64.encode(self.server_private_key.to_bytes()),
            server_public_key: self.server_public_key_b64.clone(),
            endpoint: self.endpoint.clone(),
            loopback_ip: self.target_ip.to_string(),
            peers: self.list_peers(),
        }
    }

    fn process_slot_datagram(
        slot: &mut PeerSlot,
        target_ip: Ipv4Addr,
        src_addr: SocketAddr,
        datagram: &[u8],
        outbound: &mut Vec<(SocketAddr, Vec<u8>)>,
    ) -> Result<(), ()> {
        let mut buf = vec![0u8; MAX_WG_DATAGRAM];
        let src_ip: Option<IpAddr> = Some(src_addr.ip());
        match slot.tunn.decapsulate(src_ip, datagram, &mut buf) {
            TunnResult::Done => {
                slot.last_endpoint = Some(src_addr);
                Ok(())
            }
            TunnResult::WriteToNetwork(pkt) => {
                slot.last_endpoint = Some(src_addr);
                outbound.push((src_addr, pkt.to_vec()));
                // Drain any queued packets after handshake completion.
                for _ in 0..8 {
                    let mut extra = vec![0u8; MAX_WG_DATAGRAM];
                    match slot.tunn.decapsulate(None, &[], &mut extra) {
                        TunnResult::WriteToNetwork(p) => outbound.push((src_addr, p.to_vec())),
                        TunnResult::WriteToTunnelV4(inner, _) => {
                            let mut reflected = inner.to_vec();
                            if reflect_ipv4_loopback(&mut reflected, slot.assigned_ip, target_ip) {
                                let mut enc = vec![0u8; reflected.len() + 128];
                                if let TunnResult::WriteToNetwork(w) = slot.tunn.encapsulate(&reflected, &mut enc) {
                                    outbound.push((src_addr, w.to_vec()));
                                }
                            }
                        }
                        _ => break,
                    }
                }
                Ok(())
            }
            TunnResult::WriteToTunnelV4(inner, _) => {
                slot.last_endpoint = Some(src_addr);
                let mut reflected = inner.to_vec();
                if reflect_ipv4_loopback(&mut reflected, slot.assigned_ip, target_ip) {
                    let mut enc = vec![0u8; reflected.len() + 128];
                    if let TunnResult::WriteToNetwork(w) = slot.tunn.encapsulate(&reflected, &mut enc) {
                        outbound.push((src_addr, w.to_vec()));
                    }
                }
                Ok(())
            }
            TunnResult::WriteToTunnelV6(_, _) => {
                slot.last_endpoint = Some(src_addr);
                Ok(())
            }
            TunnResult::Err(_) => Err(()),
        }
    }

    pub fn handle_datagram(&mut self, src_addr: SocketAddr, datagram: &[u8]) -> Vec<(SocketAddr, Vec<u8>)> {
        let mut outbound = Vec::new();
        if datagram.len() < 8 {
            return outbound;
        }
        let msg_type = datagram[0];
        let target_ip = self.target_ip;

        // Data / Cookie Reply carry our receiver index in bytes 4..8 (`index << 8`).
        if msg_type == 4 || msg_type == 3 {
            let receiver_idx = u32::from_le_bytes([datagram[4], datagram[5], datagram[6], datagram[7]]);
            let slot_id = receiver_idx >> 8;
            if let Some(slot) = self.slots.get_mut(&slot_id) {
                let _ = Self::process_slot_datagram(slot, target_ip, src_addr, datagram, &mut outbound);
                self.addr_to_index.insert(src_addr, slot_id);
            }
            return outbound;
        }

        // Handshake initiation: try cached endpoint slot first, then scan peers.
        if let Some(&cached_id) = self.addr_to_index.get(&src_addr) {
            if let Some(slot) = self.slots.get_mut(&cached_id) {
                if Self::process_slot_datagram(slot, target_ip, src_addr, datagram, &mut outbound).is_ok() {
                    return outbound;
                }
            }
        }

        let keys: Vec<u32> = self.slots.keys().copied().collect();
        for id in keys {
            if let Some(slot) = self.slots.get_mut(&id) {
                if Self::process_slot_datagram(slot, target_ip, src_addr, datagram, &mut outbound).is_ok() {
                    self.addr_to_index.insert(src_addr, id);
                    return outbound;
                }
            }
        }

        outbound
    }

    pub fn tick_timers(&mut self) -> Vec<(SocketAddr, Vec<u8>)> {
        let mut outbound = Vec::new();
        for slot in self.slots.values_mut() {
            let Some(ep) = slot.last_endpoint else { continue };
            let mut buf = vec![0u8; MAX_WG_DATAGRAM];
            if let TunnResult::WriteToNetwork(pkt) = slot.tunn.update_timers(&mut buf) {
                outbound.push((ep, pkt.to_vec()));
            }
        }
        outbound
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct ProvisionResponse {
    pub ok: bool,
    pub client_address: String,
    pub client_private_key: String,
    pub client_public_key: String,
    pub server_public_key: String,
    pub endpoint: String,
    pub loopback_ip: String,
    pub wg_conf: String,
}

pub struct RelayServer {
    pub table: Arc<Mutex<PeerTable>>,
    config_path: Option<PathBuf>,
}

fn persist_relay_config(path: &Path, cfg: &RelayConfig) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent).map_err(|e| format!("create config dir failed: {e}"))?;
        }
    }
    let json = serde_json::to_string_pretty(cfg).map_err(|e| format!("serialize relay config failed: {e}"))?;
    let tmp = path.with_extension("json.tmp");
    if std::fs::write(&tmp, &json).is_ok() && std::fs::rename(&tmp, path).is_ok() {
        return Ok(());
    }
    let _ = std::fs::remove_file(&tmp);
    std::fs::write(path, json).map_err(|e| format!("write relay config failed: {e}"))
}

impl RelayServer {
    pub fn new(cfg: &RelayConfig, max_peers: usize) -> Result<Self, String> {
        Self::with_config_path(cfg, max_peers, None)
    }

    pub fn with_config_path(
        cfg: &RelayConfig,
        max_peers: usize,
        config_path: Option<PathBuf>,
    ) -> Result<Self, String> {
        Ok(Self {
            table: Arc::new(Mutex::new(PeerTable::from_config(cfg, max_peers)?)),
            config_path,
        })
    }

    pub async fn run_udp_loop(
        &self,
        socket: Arc<UdpSocket>,
        mut shutdown: watch::Receiver<bool>,
    ) -> std::io::Result<()> {
        let mut buf = vec![0u8; MAX_WG_DATAGRAM];
        let mut ticker = tokio::time::interval(Duration::from_millis(250));
        loop {
            tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        break;
                    }
                }
                _ = ticker.tick() => {
                    let packets = self.table.lock().unwrap().tick_timers();
                    for (dst, pkt) in packets {
                        let _ = socket.send_to(&pkt, dst).await;
                    }
                }
                recv = socket.recv_from(&mut buf) => {
                    let (n, src) = recv?;
                    let packets = self.table.lock().unwrap().handle_datagram(src, &buf[..n]);
                    for (dst, pkt) in packets {
                        let _ = socket.send_to(&pkt, dst).await;
                    }
                }
            }
        }
        Ok(())
    }

    pub async fn run_http_provisioner(
        &self,
        listener: TcpListener,
        endpoint_override: Option<String>,
        mut shutdown: watch::Receiver<bool>,
    ) -> std::io::Result<()> {
        loop {
            tokio::select! {
                _ = shutdown.changed() => {
                    if *shutdown.borrow() {
                        break;
                    }
                }
                accepted = listener.accept() => {
                    let (mut stream, _) = accepted?;
                    let table = Arc::clone(&self.table);
                    let ep_override = endpoint_override.clone();
                    let cfg_path = self.config_path.clone();
                    tokio::spawn(async move {
                        let mut req_buf = [0u8; 2048];
                        let n = match tokio::time::timeout(Duration::from_secs(3), stream.read(&mut req_buf)).await {
                            Ok(Ok(n)) if n > 0 => n,
                            _ => return,
                        };
                        let req = String::from_utf8_lossy(&req_buf[..n]);
                        let first_line = req.lines().next().unwrap_or("");
                        let path = first_line.split_whitespace().nth(1).unwrap_or("/");
                        let (status, body) = if path.starts_with("/health") {
                            let peers = table.lock().unwrap().peer_count();
                            ("200 OK", format!(r#"{{"ok":true,"peers":{peers},"loopback":"10.7.0.1"}}"#))
                        } else if path.starts_with("/api/v1/provision") {
                            let (prov_res, snapshot) = {
                                let mut guard = table.lock().unwrap();
                                let res = guard.provision_new_peer(ep_override.as_deref());
                                let snap = if res.is_ok() { Some(guard.to_relay_config()) } else { None };
                                (res, snap)
                            };
                            if let (Some(p), Some(cfg_snap)) = (cfg_path.as_deref(), snapshot.as_ref()) {
                                if let Err(err) = persist_relay_config(p, cfg_snap) {
                                    eprintln!("machbox-wg-relay failed to persist {}: {err}", p.display());
                                }
                            }
                            match prov_res {
                                Ok(resp) => ("200 OK", serde_json::to_string(&resp).unwrap_or_default()),
                                Err(e) => ("500 Internal Server Error", format!(r#"{{"ok":false,"error":{}}}"#, serde_json::to_string(&e).unwrap_or_default())),
                            }
                        } else {
                            ("404 Not Found", r#"{"ok":false,"error":"not found"}"#.to_string())
                        };
                        let http = format!(
                            "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        );
                        let _ = stream.write_all(http.as_bytes()).await;
                    });
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn provision_persists_peers_to_config_for_restart() {
        let dir = std::env::temp_dir().join(format!("machbox_wg_persist_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let cfg_path = dir.join("relay.json");

        let initial = RelayConfig::init_new("192.168.50.150:51820");
        persist_relay_config(&cfg_path, &initial).unwrap();

        let srv = Arc::new(
            RelayServer::with_config_path(&initial, 64, Some(cfg_path.clone())).unwrap(),
        );
        let tcp = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = tcp.local_addr().unwrap().port();
        let (tx, rx) = watch::channel(false);
        let srv_bg = Arc::clone(&srv);
        let h = tokio::spawn(async move {
            let _ = srv_bg.run_http_provisioner(tcp, None, rx).await;
        });

        let mut sock = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        sock.write_all(b"GET /api/v1/provision HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .await
            .unwrap();
        let mut resp_bytes = Vec::new();
        sock.read_to_end(&mut resp_bytes).await.unwrap();
        let resp_str = String::from_utf8_lossy(&resp_bytes);
        assert!(resp_str.contains("\"client_public_key\""));

        let _ = tx.send(true);
        let _ = h.await;

        let reloaded: RelayConfig =
            serde_json::from_str(&std::fs::read_to_string(&cfg_path).unwrap()).unwrap();
        assert_eq!(reloaded.peers.len(), 1);
        assert_eq!(reloaded.server_public_key, initial.server_public_key);

        let srv_reloaded = RelayServer::with_config_path(&reloaded, 64, Some(cfg_path.clone())).unwrap();
        assert_eq!(srv_reloaded.table.lock().unwrap().peer_count(), 1);

        let _ = std::fs::remove_dir_all(&dir);
    }
}

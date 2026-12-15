use std::net::Ipv4Addr;
use std::sync::Arc;
use std::time::Duration;

use boringtun::noise::{Tunn, TunnResult};
use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, UdpSocket};
use tokio::sync::watch;

use machbox_wg_relay::config::{decode_public_key, decode_secret_key, RelayConfig};
use machbox_wg_relay::reflect::{ipv4_header_checksum, reflect_ipv4_loopback};
use machbox_wg_relay::server::RelayServer;

fn build_synthetic_ipv4_tcp_syn(src: Ipv4Addr, dst: Ipv4Addr, sport: u16, dport: u16) -> Vec<u8> {
    let mut pkt = vec![0u8; 40];
    pkt[0] = 0x45; // IPv4, IHL=5 (20 bytes)
    pkt[2..4].copy_from_slice(&(40u16).to_be_bytes());
    pkt[8] = 64; // TTL
    pkt[9] = 6; // TCP
    pkt[12..16].copy_from_slice(&src.octets());
    pkt[16..20].copy_from_slice(&dst.octets());
    let csum = ipv4_header_checksum(&pkt[..20]);
    pkt[10..12].copy_from_slice(&csum.to_be_bytes());
    // TCP ports
    pkt[20..22].copy_from_slice(&sport.to_be_bytes());
    pkt[22..24].copy_from_slice(&dport.to_be_bytes());
    pkt[32] = 0x50; // data offset 5
    pkt[33] = 0x02; // SYN
    pkt
}

#[test]
fn reflect_swaps_src_and_dst_preserving_checksum() {
    let peer = Ipv4Addr::new(10, 7, 0, 2);
    let target = Ipv4Addr::new(10, 7, 0, 1);
    let mut pkt = build_synthetic_ipv4_tcp_syn(peer, target, 50000, 62078);
    let orig_csum = u16::from_be_bytes([pkt[10], pkt[11]]);

    assert!(reflect_ipv4_loopback(&mut pkt, peer, target));
    assert_eq!(&pkt[12..16], &target.octets());
    assert_eq!(&pkt[16..20], &peer.octets());
    assert_eq!(u16::from_be_bytes([pkt[10], pkt[11]]), orig_csum);
    assert_eq!(ipv4_header_checksum(&pkt[..20]), 0);
}

#[test]
fn reflect_rejects_external_dest_and_spoofed_source() {
    let peer = Ipv4Addr::new(10, 7, 0, 2);
    let target = Ipv4Addr::new(10, 7, 0, 1);

    let mut ext = build_synthetic_ipv4_tcp_syn(peer, Ipv4Addr::new(1, 1, 1, 1), 50000, 443);
    assert!(!reflect_ipv4_loopback(&mut ext, peer, target));

    let mut spoof = build_synthetic_ipv4_tcp_syn(Ipv4Addr::new(10, 7, 0, 99), target, 50000, 62078);
    assert!(!reflect_ipv4_loopback(&mut spoof, peer, target));
}

#[tokio::test]
async fn live_wireguard_handshake_and_loopback_reflection_roundtrip() {
    let mut cfg = RelayConfig::init_new("127.0.0.1:0");
    let server = Arc::new(RelayServer::new(&cfg, 64).expect("server init"));

    let udp_srv = Arc::new(UdpSocket::bind("127.0.0.1:0").await.expect("bind udp server"));
    let srv_addr = udp_srv.local_addr().unwrap();
    cfg.endpoint = srv_addr.to_string();

    // Provision a client peer via live server PeerTable
    let prov = server
        .table
        .lock()
        .unwrap()
        .provision_new_peer(Some(&cfg.endpoint))
        .expect("provision peer");
    let client_ip: Ipv4Addr = prov.client_address.split('/').next().unwrap().parse().unwrap();
    let client_priv = decode_secret_key(&prov.client_private_key).unwrap();
    let server_pub = decode_public_key(&prov.server_public_key).unwrap();

    let (tx, rx) = watch::channel(false);
    let srv_clone = Arc::clone(&server);
    let udp_clone = Arc::clone(&udp_srv);
    tokio::spawn(async move {
        let _ = srv_clone.run_udp_loop(udp_clone, rx).await;
    });

    let client_udp = UdpSocket::bind("127.0.0.1:0").await.expect("bind client udp");
    client_udp.connect(srv_addr).await.unwrap();
    let mut client_tunn = Tunn::new(client_priv, server_pub, None, None, 10, None);

    // 1. Initiate WireGuard Noise_IK handshake
    let mut hs_out = vec![0u8; 256];
    let TunnResult::WriteToNetwork(hs_init) = client_tunn.format_handshake_initiation(&mut hs_out, false) else {
        panic!("expected handshake initiation");
    };
    client_udp.send(hs_init).await.unwrap();

    // 2. Receive handshake response from relay
    let mut wire_in = vec![0u8; 4096];
    let n = tokio::time::timeout(Duration::from_secs(3), client_udp.recv(&mut wire_in))
        .await
        .expect("handshake response timeout")
        .unwrap();
    let mut decap = vec![0u8; 4096];
    match client_tunn.decapsulate(None, &wire_in[..n], &mut decap) {
        TunnResult::WriteToNetwork(keepalive) => {
            client_udp.send(keepalive).await.unwrap();
        }
        other => panic!("unexpected handshake result: {other:?}"),
    }

    // 3. Send IPv4 TCP SYN -> 10.7.0.1:62078 through encrypted tunnel & assert reflected packet
    let syn = build_synthetic_ipv4_tcp_syn(client_ip, Ipv4Addr::new(10, 7, 0, 1), 54321, 62078);
    let mut enc_out = vec![0u8; syn.len() + 128];
    let TunnResult::WriteToNetwork(wg_data) = client_tunn.encapsulate(&syn, &mut enc_out) else {
        panic!("expected encrypted data packet");
    };
    client_udp.send(wg_data).await.unwrap();

    let mut reflected_wire = vec![0u8; 4096];
    let rn = tokio::time::timeout(Duration::from_secs(3), client_udp.recv(&mut reflected_wire))
        .await
        .expect("reflected packet timeout")
        .unwrap();
    let mut plain_buf = vec![0u8; 4096];
    match client_tunn.decapsulate(None, &reflected_wire[..rn], &mut plain_buf) {
        TunnResult::WriteToTunnelV4(inner, src_ip) => {
            assert_eq!(src_ip, Ipv4Addr::new(10, 7, 0, 1));
            assert_eq!(&inner[12..16], &[10, 7, 0, 1]);
            assert_eq!(&inner[16..20], &client_ip.octets());
            assert_eq!(u16::from_be_bytes([inner[20], inner[21]]), 54321);
            assert_eq!(u16::from_be_bytes([inner[22], inner[23]]), 62078);
        }
        other => panic!("expected reflected WriteToTunnelV4, got {other:?}"),
    }

    let _ = tx.send(true);
}

#[tokio::test]
async fn http_provisioner_health_and_unique_peer_conf() {
    let cfg = RelayConfig::init_new("relay.example.com:51820");
    let server = Arc::new(RelayServer::new(&cfg, 8).unwrap());
    let tcp = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = tcp.local_addr().unwrap();

    let (tx, rx) = watch::channel(false);
    let srv_clone = Arc::clone(&server);
    tokio::spawn(async move {
        let _ = srv_clone.run_http_provisioner(tcp, None, rx).await;
    });

    async fn http_get(addr: std::net::SocketAddr, path: &str) -> Value {
        let mut s = tokio::net::TcpStream::connect(addr).await.unwrap();
        let req = format!("GET {path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        s.write_all(req.as_bytes()).await.unwrap();
        let mut resp = String::new();
        s.read_to_string(&mut resp).await.unwrap();
        let (_, body) = resp.split_once("\r\n\r\n").unwrap();
        serde_json::from_str(body).unwrap()
    }

    let p1 = http_get(addr, "/api/v1/provision").await;
    let p2 = http_get(addr, "/api/v1/provision").await;
    let health = http_get(addr, "/health").await;

    assert_eq!(p1["ok"], true);
    assert_eq!(p2["ok"], true);
    assert_ne!(p1["client_address"], p2["client_address"]);
    assert_ne!(p1["client_private_key"], p2["client_private_key"]);
    assert!(p1["wg_conf"].as_str().unwrap().contains("AllowedIPs = 10.7.0.1/32"));
    assert!(p1["wg_conf"].as_str().unwrap().contains("Endpoint = relay.example.com:51820"));
    assert_eq!(health["peers"], 2);

    let _ = tx.send(true);
}

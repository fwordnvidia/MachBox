//! Synchronous single-peer in-process WireGuard loopback reflector C FFI.
//!
//! Designed specifically for `MachBoxJITHelper.appex`: binds `127.0.0.1:<port>` strictly on demand
//! during DDI mount / debugserver attach and tears down immediately upon detach, keeping
//! `MacContainer` completely isolated from UDP socket lifecycle and avoiding suspend deadlocks.

use std::ffi::{c_char, c_void, CStr};
use std::io::ErrorKind;
use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use boringtun::noise::{Tunn, TunnResult};

use crate::config::{decode_public_key, decode_secret_key, generate_keypair_b64};
use crate::reflect::reflect_ipv4_loopback;

const MAX_WG_DATAGRAM: usize = 4096;

#[derive(Default)]
struct LocalWgStats {
    rx_packets: AtomicU64,
    handshake_ok: AtomicU64,
    decrypt_errors: AtomicU64,
    reflected_packets: AtomicU64,
}

pub struct LocalWgHandle {
    stop: Arc<AtomicBool>,
    stats: Arc<LocalWgStats>,
    bound_port: u16,
    thread: Option<JoinHandle<()>>,
}

unsafe fn write_c_str(dst: *mut c_char, cap: usize, s: &str) -> bool {
    if dst.is_null() || cap == 0 {
        return false;
    }
    let bytes = s.as_bytes();
    let copy_len = bytes.len().min(cap - 1);
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), dst as *mut u8, copy_len);
    *dst.add(copy_len) = 0;
    bytes.len() < cap
}

unsafe fn read_c_str<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok()
}

pub fn render_local_wireguard_conf(
    client_private_key: &str,
    server_public_key: &str,
    port: u16,
) -> String {
    let eff_port = if port == 0 { 51821 } else { port };
    format!(
        "[Interface]\nPrivateKey = {}\nAddress = 10.7.0.2/32\nMTU = 1280\n\n[Peer]\nPublicKey = {}\nEndpoint = 127.0.0.1:{}\nAllowedIPs = 10.7.0.1/32\n",
        client_private_key.trim(),
        server_public_key.trim(),
        eff_port
    )
}

#[no_mangle]
pub unsafe extern "C" fn machbox_wg_generate_keypair(
    out_priv_b64: *mut c_char,
    priv_cap: usize,
    out_pub_b64: *mut c_char,
    pub_cap: usize,
) -> i32 {
    let (priv_b64, pub_b64) = generate_keypair_b64();
    if write_c_str(out_priv_b64, priv_cap, &priv_b64) && write_c_str(out_pub_b64, pub_cap, &pub_b64) {
        0
    } else {
        -1
    }
}

#[no_mangle]
pub unsafe extern "C" fn machbox_wg_render_local_conf(
    client_priv_b64: *const c_char,
    server_pub_b64: *const c_char,
    port: u16,
    out_conf: *mut c_char,
    out_cap: usize,
) -> i32 {
    let Some(priv_s) = read_c_str(client_priv_b64) else {
        return -1;
    };
    let Some(pub_s) = read_c_str(server_pub_b64) else {
        return -1;
    };
    if decode_secret_key(priv_s).is_err() || decode_public_key(pub_s).is_err() {
        return -1;
    }
    let conf = render_local_wireguard_conf(priv_s, pub_s, port);
    if write_c_str(out_conf, out_cap, &conf) {
        0
    } else {
        -1
    }
}

fn handle_tunnel_datagram(
    tunn: &mut Tunn,
    socket: &UdpSocket,
    last_endpoint: &mut Option<SocketAddr>,
    client_ip: Ipv4Addr,
    target_ip: Ipv4Addr,
    src: SocketAddr,
    datagram: &[u8],
    stats: &LocalWgStats,
) {
    stats.rx_packets.fetch_add(1, Ordering::Relaxed);
    let mut scratch = [0u8; MAX_WG_DATAGRAM];
    match tunn.decapsulate(Some(src.ip()), datagram, &mut scratch) {
        TunnResult::Done => {
            *last_endpoint = Some(src);
        }
        TunnResult::WriteToNetwork(pkt) => {
            *last_endpoint = Some(src);
            stats.handshake_ok.fetch_add(1, Ordering::Relaxed);
            let _ = socket.send_to(pkt, src);
            for _ in 0..8 {
                let mut extra = [0u8; MAX_WG_DATAGRAM];
                match tunn.decapsulate(None, &[], &mut extra) {
                    TunnResult::WriteToNetwork(p) => {
                        stats.handshake_ok.fetch_add(1, Ordering::Relaxed);
                        let _ = socket.send_to(p, src);
                    }
                    TunnResult::WriteToTunnelV4(inner, _) => {
                        let mut reflected = inner.to_vec();
                        if reflect_ipv4_loopback(&mut reflected, client_ip, target_ip) {
                            let mut enc = vec![0u8; reflected.len() + 128];
                            if let TunnResult::WriteToNetwork(w) = tunn.encapsulate(&reflected, &mut enc) {
                                stats.reflected_packets.fetch_add(1, Ordering::Relaxed);
                                let _ = socket.send_to(w, src);
                            }
                        }
                    }
                    _ => break,
                }
            }
        }
        TunnResult::WriteToTunnelV4(inner, _) => {
            *last_endpoint = Some(src);
            let mut reflected = inner.to_vec();
            if reflect_ipv4_loopback(&mut reflected, client_ip, target_ip) {
                let mut enc = vec![0u8; reflected.len() + 128];
                if let TunnResult::WriteToNetwork(w) = tunn.encapsulate(&reflected, &mut enc) {
                    stats.reflected_packets.fetch_add(1, Ordering::Relaxed);
                    let _ = socket.send_to(w, src);
                }
            }
        }
        TunnResult::WriteToTunnelV6(_, _) => {
            *last_endpoint = Some(src);
        }
        TunnResult::Err(_) => {
            stats.decrypt_errors.fetch_add(1, Ordering::Relaxed);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn machbox_wg_local_start(
    server_priv_b64: *const c_char,
    client_pub_b64: *const c_char,
    client_ip: *const c_char,
    loopback_ip: *const c_char,
    port: u16,
    err_buf: *mut c_char,
    err_cap: usize,
) -> *mut c_void {
    let set_err = |msg: &str| {
        write_c_str(err_buf, err_cap, msg);
    };

    let Some(s_priv_str) = read_c_str(server_priv_b64) else {
        set_err("null server private key");
        return std::ptr::null_mut();
    };
    let Some(c_pub_str) = read_c_str(client_pub_b64) else {
        set_err("null client public key");
        return std::ptr::null_mut();
    };
    let server_secret = match decode_secret_key(s_priv_str) {
        Ok(k) => k,
        Err(e) => {
            set_err(&e);
            return std::ptr::null_mut();
        }
    };
    let client_public = match decode_public_key(c_pub_str) {
        Ok(k) => k,
        Err(e) => {
            set_err(&e);
            return std::ptr::null_mut();
        }
    };

    let peer_ip_str = read_c_str(client_ip).unwrap_or("10.7.0.2");
    let target_ip_str = read_c_str(loopback_ip).unwrap_or("10.7.0.1");
    let peer_ip: Ipv4Addr = match peer_ip_str.parse() {
        Ok(ip) => ip,
        Err(_) => {
            set_err("invalid client_ip");
            return std::ptr::null_mut();
        }
    };
    let target_ip: Ipv4Addr = match target_ip_str.parse() {
        Ok(ip) => ip,
        Err(_) => {
            set_err("invalid loopback_ip");
            return std::ptr::null_mut();
        }
    };

    let bind_addr = SocketAddr::from(([127, 0, 0, 1], port));
    let socket = match UdpSocket::bind(bind_addr) {
        Ok(s) => s,
        Err(e) => {
            set_err(&format!("bind 127.0.0.1:{port} failed: {e}"));
            return std::ptr::null_mut();
        }
    };
    let bound_port = socket.local_addr().map(|a| a.port()).unwrap_or(port);
    if let Err(e) = socket.set_read_timeout(Some(Duration::from_millis(40))) {
        set_err(&format!("set_read_timeout failed: {e}"));
        return std::ptr::null_mut();
    }

    let stop = Arc::new(AtomicBool::new(false));
    let stop_worker = Arc::clone(&stop);
    let stats = Arc::new(LocalWgStats::default());
    let stats_worker = Arc::clone(&stats);
    let handle = thread::Builder::new()
        .name("machbox-wg-local".to_string())
        .spawn(move || {
            let mut tunn = Tunn::new(server_secret, client_public, None, None, 1, None);
            let mut last_endpoint: Option<SocketAddr> = None;
            let mut recv_buf = [0u8; MAX_WG_DATAGRAM];
            let mut last_tick = Instant::now();
            while !stop_worker.load(Ordering::Acquire) {
                match socket.recv_from(&mut recv_buf) {
                    Ok((n, src)) if n > 0 => {
                        handle_tunnel_datagram(
                            &mut tunn,
                            &socket,
                            &mut last_endpoint,
                            peer_ip,
                            target_ip,
                            src,
                            &recv_buf[..n],
                            &stats_worker,
                        );
                    }
                    Ok(_) => {}
                    Err(ref e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {}
                    Err(_) => break,
                }
                if last_tick.elapsed() >= Duration::from_millis(250) {
                    last_tick = Instant::now();
                    if let Some(ep) = last_endpoint {
                        let mut out = [0u8; MAX_WG_DATAGRAM];
                        if let TunnResult::WriteToNetwork(pkt) = tunn.update_timers(&mut out) {
                            let _ = socket.send_to(pkt, ep);
                        }
                    }
                }
            }
        });

    match handle {
        Ok(join) => Box::into_raw(Box::new(LocalWgHandle {
            stop,
            stats,
            bound_port,
            thread: Some(join),
        })) as *mut c_void,
        Err(e) => {
            set_err(&format!("spawn worker failed: {e}"));
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn machbox_wg_local_bound_port(handle: *const c_void) -> u16 {
    if handle.is_null() {
        return 0;
    }
    let h = &*(handle as *const LocalWgHandle);
    h.bound_port
}

#[no_mangle]
pub unsafe extern "C" fn machbox_wg_local_stats(
    handle: *const c_void,
    out_rx_packets: *mut u64,
    out_handshake_ok: *mut u64,
    out_decrypt_errors: *mut u64,
    out_reflected_packets: *mut u64,
) -> i32 {
    if handle.is_null() {
        return -1;
    }
    let h = &*(handle as *const LocalWgHandle);
    if !out_rx_packets.is_null() {
        *out_rx_packets = h.stats.rx_packets.load(Ordering::Relaxed);
    }
    if !out_handshake_ok.is_null() {
        *out_handshake_ok = h.stats.handshake_ok.load(Ordering::Relaxed);
    }
    if !out_decrypt_errors.is_null() {
        *out_decrypt_errors = h.stats.decrypt_errors.load(Ordering::Relaxed);
    }
    if !out_reflected_packets.is_null() {
        *out_reflected_packets = h.stats.reflected_packets.load(Ordering::Relaxed);
    }
    0
}

#[no_mangle]
pub unsafe extern "C" fn machbox_wg_local_stop(handle: *mut c_void) {
    if handle.is_null() {
        return;
    }
    let mut boxed = Box::from_raw(handle as *mut LocalWgHandle);
    boxed.stop.store(true, Ordering::Release);
    if let Some(join) = boxed.thread.take() {
        let _ = join.join();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::reflect::ipv4_header_checksum;

    #[test]
    fn generates_keypair_and_renders_local_conf() {
        let mut s_priv = [0i8; 64];
        let mut s_pub = [0i8; 64];
        let mut c_priv = [0i8; 64];
        let mut c_pub = [0i8; 64];
        unsafe {
            assert_eq!(machbox_wg_generate_keypair(s_priv.as_mut_ptr(), 64, s_pub.as_mut_ptr(), 64), 0);
            assert_eq!(machbox_wg_generate_keypair(c_priv.as_mut_ptr(), 64, c_pub.as_mut_ptr(), 64), 0);
            let mut conf_buf = [0i8; 512];
            assert_eq!(
                machbox_wg_render_local_conf(
                    c_priv.as_ptr(),
                    s_pub.as_ptr(),
                    51821,
                    conf_buf.as_mut_ptr(),
                    conf_buf.len()
                ),
                0
            );
            let conf = CStr::from_ptr(conf_buf.as_ptr()).to_str().unwrap();
            assert!(conf.contains("Address = 10.7.0.2/32"), "conf={conf}");
            assert!(conf.contains("Endpoint = 127.0.0.1:51821"), "conf={conf}");
            assert!(conf.contains("AllowedIPs = 10.7.0.1/32"), "conf={conf}");
            assert!(!conf.contains("PersistentKeepalive"), "conf={conf}");
        }
    }

    #[test]
    fn local_udp_handshake_reflects_ipv4_and_releases_port() {
        let (s_priv_b64, s_pub_b64) = generate_keypair_b64();
        let (c_priv_b64, c_pub_b64) = generate_keypair_b64();
        let s_priv_c = std::ffi::CString::new(s_priv_b64).unwrap();
        let c_pub_c = std::ffi::CString::new(c_pub_b64).unwrap();
        let cli_ip_c = std::ffi::CString::new("10.7.0.2").unwrap();
        let lo_ip_c = std::ffi::CString::new("10.7.0.1").unwrap();
        let mut err = [0i8; 256];

        let handle = unsafe {
            machbox_wg_local_start(
                s_priv_c.as_ptr(),
                c_pub_c.as_ptr(),
                cli_ip_c.as_ptr(),
                lo_ip_c.as_ptr(),
                0,
                err.as_mut_ptr(),
                err.len(),
            )
        };
        assert!(!handle.is_null(), "err={:?}", unsafe { CStr::from_ptr(err.as_ptr()) });
        let port = unsafe { machbox_wg_local_bound_port(handle) };
        assert_ne!(port, 0);

        let srv_addr = SocketAddr::from(([127, 0, 0, 1], port));
        let cli_sock = UdpSocket::bind("127.0.0.1:0").unwrap();
        cli_sock.set_read_timeout(Some(Duration::from_secs(2))).unwrap();

        let client_secret = decode_secret_key(&c_priv_b64).unwrap();
        let server_public = decode_public_key(&s_pub_b64).unwrap();
        let mut client_tunn = Tunn::new(client_secret, server_public, None, None, 2, None);

        // Minimal valid 40-byte IPv4+TCP SYN packet: 10.7.0.2:41234 -> 10.7.0.1:62078
        let mut ip_pkt = [0u8; 40];
        ip_pkt[0] = 0x45;
        ip_pkt[2..4].copy_from_slice(&40u16.to_be_bytes());
        ip_pkt[8] = 64;
        ip_pkt[9] = 6; // TCP
        ip_pkt[12..16].copy_from_slice(&[10, 7, 0, 2]);
        ip_pkt[16..20].copy_from_slice(&[10, 7, 0, 1]);
        let hdr_ck = ipv4_header_checksum(&ip_pkt[..20]);
        ip_pkt[10..12].copy_from_slice(&hdr_ck.to_be_bytes());
        ip_pkt[20..22].copy_from_slice(&41234u16.to_be_bytes());
        ip_pkt[22..24].copy_from_slice(&62078u16.to_be_bytes());
        ip_pkt[32] = 0x50;
        ip_pkt[33] = 0x02;

        // Send encapsulated packet (triggers Noise IK handshake initiation first)
        let mut out = [0u8; 2048];
        if let TunnResult::WriteToNetwork(init_pkt) = client_tunn.encapsulate(&ip_pkt, &mut out) {
            cli_sock.send_to(init_pkt, srv_addr).unwrap();
        } else {
            panic!("expected handshake initiation packet");
        }

        // Complete handshake and wait for reflected packet back from local FFI server
        let mut recv = [0u8; 2048];
        let mut reflected_pkt: Option<Vec<u8>> = None;
        for _ in 0..8 {
            let (n, _) = cli_sock.recv_from(&mut recv).unwrap();
            let mut dec = [0u8; 2048];
            match client_tunn.decapsulate(Some(srv_addr.ip()), &recv[..n], &mut dec) {
                TunnResult::WriteToNetwork(p) => {
                    cli_sock.send_to(p, srv_addr).unwrap();
                    // Drain any queued transport packet after handshake response
                    for _ in 0..4 {
                        let mut qdec = [0u8; 2048];
                        match client_tunn.decapsulate(None, &[], &mut qdec) {
                            TunnResult::WriteToNetwork(qp) => {
                                cli_sock.send_to(qp, srv_addr).unwrap();
                            }
                            _ => break,
                        }
                    }
                    // Also explicitly re-send ip_pkt once session is established
                    let mut pbuf = [0u8; 2048];
                    if let TunnResult::WriteToNetwork(dp) = client_tunn.encapsulate(&ip_pkt, &mut pbuf) {
                        cli_sock.send_to(dp, srv_addr).unwrap();
                    }
                }
                TunnResult::WriteToTunnelV4(inner, _) => {
                    reflected_pkt = Some(inner.to_vec());
                    break;
                }
                TunnResult::Done => {}
                TunnResult::Err(e) => panic!("unexpected tunn error: {e:?}"),
                _ => {}
            }
        }

        let got = reflected_pkt.expect("did not receive reflected packet from local WG relay");
        assert_eq!(&got[12..16], &[10, 7, 0, 1]);
        assert_eq!(&got[16..20], &[10, 7, 0, 2]);
        assert_eq!(ipv4_header_checksum(&got[..20]), 0);

        let (mut rx, mut hs, mut err_cnt, mut refl) = (0u64, 0u64, 0u64, 0u64);
        assert_eq!(
            unsafe { machbox_wg_local_stats(handle, &mut rx, &mut hs, &mut err_cnt, &mut refl) },
            0
        );
        assert!(rx >= 2, "expected rx >= 2, got {rx}");
        assert!(hs >= 1, "expected hs >= 1, got {hs}");
        assert!(refl >= 1, "expected refl >= 1, got {refl}");
        assert_eq!(err_cnt, 0, "expected decrypt_errors == 0, got {err_cnt}");

        unsafe { machbox_wg_local_stop(handle) };
        // Port must be cleanly closed and immediately re-bindable
        let rebind = UdpSocket::bind(srv_addr);
        assert!(rebind.is_ok(), "port {port} was not released on stop: {:?}", rebind.err());
    }

    #[test]
    fn local_udp_key_mismatch_increments_decrypt_errors() {
        let (s_priv_b64, _s_pub_b64) = generate_keypair_b64();
        let (_expected_c_priv_b64, expected_c_pub_b64) = generate_keypair_b64();
        let (_wrong_s_priv_b64, wrong_s_pub_b64) = generate_keypair_b64();
        let (wrong_c_priv_b64, _wrong_c_pub_b64) = generate_keypair_b64();

        let s_priv_c = std::ffi::CString::new(s_priv_b64).unwrap();
        let c_pub_c = std::ffi::CString::new(expected_c_pub_b64).unwrap();
        let cli_ip_c = std::ffi::CString::new("10.7.0.2").unwrap();
        let lo_ip_c = std::ffi::CString::new("10.7.0.1").unwrap();
        let mut err = [0i8; 256];

        let handle = unsafe {
            machbox_wg_local_start(
                s_priv_c.as_ptr(),
                c_pub_c.as_ptr(),
                cli_ip_c.as_ptr(),
                lo_ip_c.as_ptr(),
                0,
                err.as_mut_ptr(),
                err.len(),
            )
        };
        assert!(!handle.is_null());
        let port = unsafe { machbox_wg_local_bound_port(handle) };
        let srv_addr = SocketAddr::from(([127, 0, 0, 1], port));
        let cli_sock = UdpSocket::bind("127.0.0.1:0").unwrap();

        let wrong_secret = decode_secret_key(&wrong_c_priv_b64).unwrap();
        let wrong_server_pub = decode_public_key(&wrong_s_pub_b64).unwrap();
        let mut wrong_client = Tunn::new(wrong_secret, wrong_server_pub, None, None, 3, None);
        let mut out = [0u8; 2048];
        if let TunnResult::WriteToNetwork(init_pkt) = wrong_client.format_handshake_initiation(&mut out, false) {
            cli_sock.send_to(init_pkt, srv_addr).unwrap();
        } else {
            panic!("expected handshake initiation");
        }

        let mut rx = 0u64;
        let mut hs = 0u64;
        let mut dec_err = 0u64;
        let mut refl = 0u64;
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            unsafe { machbox_wg_local_stats(handle, &mut rx, &mut hs, &mut dec_err, &mut refl) };
            if dec_err >= 1 {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
        assert!(rx >= 1, "expected rx >= 1, got {rx}");
        assert!(dec_err >= 1, "expected dec_err >= 1, got {dec_err}");
        assert_eq!(hs, 0, "expected hs == 0, got {hs}");
        assert_eq!(refl, 0, "expected refl == 0, got {refl}");

        unsafe { machbox_wg_local_stop(handle) };
    }
}

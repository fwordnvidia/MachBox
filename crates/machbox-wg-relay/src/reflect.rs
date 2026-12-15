//! Strict IPv4 loopback packet reflection (`peer_ip <-> target_ip`).
//!
//! Never forwards packets externally, so the relay cannot be abused as an open VPN/proxy.

use std::net::Ipv4Addr;

/// Reflects an IPv4 packet in place if and only if:
/// - IP version is 4 and header length is valid (`ihl >= 5`, buffer covers header);
/// - Source IP equals `peer_ip` and destination IP equals `target_ip` (e.g. `10.7.0.1`).
///
/// Swaps `src` (`bytes 12..16`) and `dst` (`bytes 16..20`). Because 1's-complement checksums
/// in IPv4 header and TCP/UDP pseudo-headers are symmetric over addition, swapping `src` and
/// `dst` leaves both IPv4 and L4 checksums mathematically invariant.
pub fn reflect_ipv4_loopback(packet: &mut [u8], peer_ip: Ipv4Addr, target_ip: Ipv4Addr) -> bool {
    if packet.len() < 20 {
        return false;
    }
    let version = packet[0] >> 4;
    let ihl = (packet[0] & 0x0F) as usize;
    if version != 4 || ihl < 5 || packet.len() < ihl * 4 {
        return false;
    }

    let total_len = u16::from_be_bytes([packet[2], packet[3]]) as usize;
    if total_len < ihl * 4 || total_len > packet.len() {
        return false;
    }

    let src = Ipv4Addr::new(packet[12], packet[13], packet[14], packet[15]);
    let dst = Ipv4Addr::new(packet[16], packet[17], packet[18], packet[19]);
    if src != peer_ip || dst != target_ip {
        return false;
    }

    let peer_octets = peer_ip.octets();
    let target_octets = target_ip.octets();
    packet[12..16].copy_from_slice(&target_octets);
    packet[16..20].copy_from_slice(&peer_octets);
    true
}

/// Computes RFC 1071 1's-complement Internet checksum over `data` (for unit tests).
pub fn ipv4_header_checksum(header: &[u8]) -> u16 {
    let mut sum: u32 = 0;
    let mut i = 0;
    while i + 1 < header.len() {
        let word = u16::from_be_bytes([header[i], header[i + 1]]) as u32;
        sum += word;
        i += 2;
    }
    if i < header.len() {
        sum += (header[i] as u32) << 8;
    }
    while (sum >> 16) != 0 {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    !(sum as u16)
}

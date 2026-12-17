//! Pure-Rust RFC 7748 X25519 keypair generation and local WireGuard `.conf` rendering.
//!
//! Keeps keypair generation inside `machbox-core` so `MacContainer` never links `machbox-wg-relay`
//! or `boringtun`, isolating all UDP WireGuard reflection inside `MachBoxJITHelper.appex`.

use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use rand::RngCore;

type Gf = [i64; 16];

const GF_ZERO: Gf = [0; 16];
const GF_ONE: Gf = [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
const GF_121665: Gf = [0xDB41, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
const X25519_BASEPOINT: [u8; 32] = [9, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0];

fn car25519(o: &mut Gf) {
    for i in 0..16 {
        o[i] += 1 << 16;
        let c = o[i] >> 16;
        if i < 15 {
            o[i + 1] += c - 1;
        } else {
            o[0] += (c - 1) * 38;
        }
        o[i] -= c << 16;
    }
}

fn sel25519(p: &mut Gf, q: &mut Gf, b: i64) {
    let c = !(b - 1);
    for i in 0..16 {
        let t = c & (p[i] ^ q[i]);
        p[i] ^= t;
        q[i] ^= t;
    }
}

fn gf_add(a: &Gf, b: &Gf) -> Gf {
    let mut o = GF_ZERO;
    for i in 0..16 {
        o[i] = a[i] + b[i];
    }
    o
}

fn gf_sub(a: &Gf, b: &Gf) -> Gf {
    let mut o = GF_ZERO;
    for i in 0..16 {
        o[i] = a[i] - b[i];
    }
    o
}

fn gf_mul(a: &Gf, b: &Gf) -> Gf {
    let mut t = [0i64; 31];
    for i in 0..16 {
        for j in 0..16 {
            t[i + j] += a[i] * b[j];
        }
    }
    for i in 0..15 {
        t[i] += 38 * t[i + 16];
    }
    let mut o = GF_ZERO;
    o.copy_from_slice(&t[..16]);
    car25519(&mut o);
    car25519(&mut o);
    o
}

fn gf_sq(a: &Gf) -> Gf {
    gf_mul(a, a)
}

fn gf_inv(a: &Gf) -> Gf {
    let mut c = *a;
    for i in (0..=253).rev() {
        c = gf_sq(&c);
        if i != 2 && i != 4 {
            c = gf_mul(&c, a);
        }
    }
    c
}

fn unpack25519(n: &[u8; 32]) -> Gf {
    let mut o = GF_ZERO;
    for i in 0..16 {
        o[i] = (n[2 * i] as i64) + ((n[2 * i + 1] as i64) << 8);
    }
    o[15] &= 0x7FFF;
    o
}

fn pack25519(n: &Gf) -> [u8; 32] {
    let mut t = *n;
    car25519(&mut t);
    car25519(&mut t);
    car25519(&mut t);
    let mut m = GF_ZERO;
    for _ in 0..2 {
        m[0] = t[0] - 0xFFED;
        for i in 1..15 {
            m[i] = t[i] - 0xFFFF - ((m[i - 1] >> 16) & 1);
            m[i - 1] &= 0xFFFF;
        }
        m[15] = t[15] - 0x7FFF - ((m[14] >> 16) & 1);
        let b = (m[15] >> 16) & 1;
        m[14] &= 0xFFFF;
        sel25519(&mut t, &mut m, 1 - b);
    }
    let mut o = [0u8; 32];
    for i in 0..16 {
        o[2 * i] = (t[i] & 0xFF) as u8;
        o[2 * i + 1] = ((t[i] >> 8) & 0xFF) as u8;
    }
    o
}

/// Computes RFC 7748 X25519 scalar multiplication `X25519(scalar, u_coord)`.
pub fn x25519(scalar: &[u8; 32], u_coord: &[u8; 32]) -> [u8; 32] {
    let mut z = *scalar;
    z[0] &= 248;
    z[31] = (z[31] & 127) | 64;

    let x = unpack25519(u_coord);
    let mut a = GF_ONE;
    let mut b = x;
    let mut c = GF_ZERO;
    let mut d = GF_ONE;

    for i in (0..=254).rev() {
        let r = ((z[i >> 3] >> (i & 7)) & 1) as i64;
        sel25519(&mut a, &mut b, r);
        sel25519(&mut c, &mut d, r);
        let mut e = gf_add(&a, &c);
        a = gf_sub(&a, &c);
        c = gf_add(&b, &d);
        b = gf_sub(&b, &d);
        d = gf_sq(&e);
        let f = gf_sq(&a);
        a = gf_mul(&c, &a);
        c = gf_mul(&b, &e);
        e = gf_add(&a, &c);
        a = gf_sub(&a, &c);
        b = gf_sq(&a);
        c = gf_sub(&d, &f);
        a = gf_mul(&c, &GF_121665);
        a = gf_add(&a, &d);
        c = gf_mul(&c, &a);
        a = gf_mul(&d, &f);
        d = gf_mul(&b, &x);
        b = gf_sq(&e);
        sel25519(&mut a, &mut b, r);
        sel25519(&mut c, &mut d, r);
    }

    let inv_c = gf_inv(&c);
    let out = gf_mul(&a, &inv_c);
    pack25519(&out)
}

/// Generates a random RFC 7748 WireGuard keypair as `(private_b64, public_b64)`.
pub fn generate_keypair_b64() -> (String, String) {
    let mut priv_bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut priv_bytes);
    priv_bytes[0] &= 248;
    priv_bytes[31] = (priv_bytes[31] & 127) | 64;
    let pub_bytes = x25519(&priv_bytes, &X25519_BASEPOINT);
    (B64.encode(priv_bytes), B64.encode(pub_bytes))
}

/// Validates a base64-encoded 32-byte WireGuard key.
pub fn validate_key_b64(key_b64: &str) -> Result<[u8; 32], String> {
    let raw = B64
        .decode(key_b64.trim())
        .map_err(|e| format!("invalid base64 key: {e}"))?;
    raw.try_into()
        .map_err(|_| "WireGuard key must decode to 32 bytes".to_string())
}

/// Renders an offline single-device WireGuard `.conf` (`10.7.0.2/32` -> `127.0.0.1:<port>`, `AllowedIPs = 10.7.0.1/32`).
/// Intentionally omits `PersistentKeepalive` so iOS WireGuard emits zero idle packets when `.appex` is inactive.
pub fn render_local_wg_conf(client_priv_b64: &str, server_pub_b64: &str, port: u16) -> Result<String, String> {
    validate_key_b64(client_priv_b64)?;
    validate_key_b64(server_pub_b64)?;
    let eff_port = if port == 0 { 51821 } else { port };
    Ok(format!(
        "[Interface]\nPrivateKey = {}\nAddress = 10.7.0.2/32\nMTU = 1280\n\n[Peer]\nPublicKey = {}\nEndpoint = 127.0.0.1:{}\nAllowedIPs = 10.7.0.1/32\n",
        client_priv_b64.trim(),
        server_pub_b64.trim(),
        eff_port
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn decode_hex32(s: &str) -> [u8; 32] {
        let bytes = hex::decode(s).unwrap();
        bytes.try_into().unwrap()
    }

    #[test]
    fn rfc7748_section_6_1_vectors() {
        // Alice
        let alice_priv = decode_hex32("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a");
        let alice_pub_expected = decode_hex32("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a");
        assert_eq!(x25519(&alice_priv, &X25519_BASEPOINT), alice_pub_expected);

        // Bob
        let bob_priv = decode_hex32("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb");
        let bob_pub_expected = decode_hex32("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f");
        assert_eq!(x25519(&bob_priv, &X25519_BASEPOINT), bob_pub_expected);

        // Shared secret check
        let shared_expected = decode_hex32("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742");
        assert_eq!(x25519(&alice_priv, &bob_pub_expected), shared_expected);
        assert_eq!(x25519(&bob_priv, &alice_pub_expected), shared_expected);
    }

    #[test]
    fn keygen_and_render_local_conf() {
        let (priv_b64, pub_b64) = generate_keypair_b64();
        let priv_raw = validate_key_b64(&priv_b64).unwrap();
        let pub_raw = validate_key_b64(&pub_b64).unwrap();
        assert_eq!(x25519(&priv_raw, &X25519_BASEPOINT), pub_raw);

        let conf = render_local_wg_conf(&priv_b64, &pub_b64, 51821).unwrap();
        assert!(conf.contains("Address = 10.7.0.2/32"));
        assert!(conf.contains("Endpoint = 127.0.0.1:51821"));
        assert!(conf.contains("AllowedIPs = 10.7.0.1/32"));
        assert!(!conf.contains("PersistentKeepalive"));
    }
}

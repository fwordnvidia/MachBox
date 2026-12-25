//! Minimal pure-Rust Protobuf wire codec and Valve CM/Auth/Manifest message types.

use std::io::{Cursor, Read};

use flate2::read::GzDecoder;

use super::SteamError;

const WIRE_VARINT: u32 = 0;
const WIRE_FIXED64: u32 = 1;
const WIRE_LEN: u32 = 2;
const WIRE_FIXED32: u32 = 5;

/// Minimal protobuf binary writer.
#[derive(Default, Clone)]
pub struct ProtoWriter {
    buf: Vec<u8>,
}

impl ProtoWriter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn into_bytes(self) -> Vec<u8> {
        self.buf
    }

    pub fn write_varint_raw(&mut self, mut v: u64) {
        loop {
            let mut b = (v & 0x7F) as u8;
            v >>= 7;
            if v != 0 {
                b |= 0x80;
            }
            self.buf.push(b);
            if v == 0 {
                break;
            }
        }
    }

    fn write_tag(&mut self, field: u32, wire: u32) {
        self.write_varint_raw(((field as u64) << 3) | (wire as u64));
    }

    pub fn write_uint32(&mut self, field: u32, v: u32) {
        if v != 0 {
            self.write_tag(field, WIRE_VARINT);
            self.write_varint_raw(v as u64);
        }
    }

    pub fn write_uint32_always(&mut self, field: u32, v: u32) {
        self.write_tag(field, WIRE_VARINT);
        self.write_varint_raw(v as u64);
    }

    pub fn write_int32(&mut self, field: u32, v: i32) {
        if v != 0 {
            self.write_tag(field, WIRE_VARINT);
            self.write_varint_raw(v as i64 as u64);
        }
    }

    pub fn write_int32_always(&mut self, field: u32, v: i32) {
        self.write_tag(field, WIRE_VARINT);
        self.write_varint_raw(v as i64 as u64);
    }

    pub fn write_uint64(&mut self, field: u32, v: u64) {
        if v != 0 {
            self.write_tag(field, WIRE_VARINT);
            self.write_varint_raw(v);
        }
    }

    pub fn write_bool(&mut self, field: u32, v: bool) {
        if v {
            self.write_tag(field, WIRE_VARINT);
            self.write_varint_raw(1);
        }
    }

    pub fn write_fixed32(&mut self, field: u32, v: u32) {
        if v != 0 {
            self.write_tag(field, WIRE_FIXED32);
            self.buf.extend_from_slice(&v.to_le_bytes());
        }
    }

    pub fn write_fixed64(&mut self, field: u32, v: u64) {
        if v != 0 {
            self.write_tag(field, WIRE_FIXED64);
            self.buf.extend_from_slice(&v.to_le_bytes());
        }
    }

    pub fn write_fixed64_always(&mut self, field: u32, v: u64) {
        self.write_tag(field, WIRE_FIXED64);
        self.buf.extend_from_slice(&v.to_le_bytes());
    }

    pub fn write_float(&mut self, field: u32, v: f32) {
        if v != 0.0 {
            self.write_tag(field, WIRE_FIXED32);
            self.buf.extend_from_slice(&v.to_le_bytes());
        }
    }

    pub fn write_bytes(&mut self, field: u32, data: &[u8]) {
        if !data.is_empty() {
            self.write_tag(field, WIRE_LEN);
            self.write_varint_raw(data.len() as u64);
            self.buf.extend_from_slice(data);
        }
    }

    pub fn write_bytes_always(&mut self, field: u32, data: &[u8]) {
        self.write_tag(field, WIRE_LEN);
        self.write_varint_raw(data.len() as u64);
        self.buf.extend_from_slice(data);
    }

    pub fn write_string(&mut self, field: u32, s: &str) {
        if !s.is_empty() {
            self.write_bytes(field, s.as_bytes());
        }
    }

    pub fn write_message(&mut self, field: u32, sub: &[u8]) {
        self.write_tag(field, WIRE_LEN);
        self.write_varint_raw(sub.len() as u64);
        self.buf.extend_from_slice(sub);
    }
}

/// Decoded wire value for a single protobuf field.
pub enum WireField<'a> {
    Varint(u64),
    Fixed64(u64),
    Fixed32(u32),
    Bytes(&'a [u8]),
}

impl<'a> WireField<'a> {
    pub fn as_u64(&self) -> Option<u64> {
        match *self {
            WireField::Varint(v) | WireField::Fixed64(v) => Some(v),
            WireField::Fixed32(v) => Some(v as u64),
            WireField::Bytes(_) => None,
        }
    }

    pub fn as_u32(&self) -> Option<u32> {
        self.as_u64().map(|v| v as u32)
    }

    pub fn as_i32(&self) -> Option<i32> {
        self.as_u64().map(|v| v as i64 as i32)
    }

    pub fn as_bool(&self) -> Option<bool> {
        self.as_u64().map(|v| v != 0)
    }

    pub fn as_f32(&self) -> Option<f32> {
        match *self {
            WireField::Fixed32(v) => Some(f32::from_bits(v)),
            _ => None,
        }
    }

    pub fn as_bytes(&self) -> Option<&'a [u8]> {
        match *self {
            WireField::Bytes(b) => Some(b),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<String> {
        self.as_bytes()
            .map(|b| String::from_utf8_lossy(b).into_owned())
    }
}

/// Minimal zero-copy protobuf binary reader.
pub struct ProtoReader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> ProtoReader<'a> {
    pub fn new(data: &'a [u8]) -> Self {
        Self { data, pos: 0 }
    }

    fn read_varint(&mut self) -> Result<u64, SteamError> {
        let mut out = 0u64;
        let mut shift = 0u32;
        while self.pos < self.data.len() {
            let b = self.data[self.pos];
            self.pos += 1;
            out |= ((b & 0x7F) as u64) << shift;
            if (b & 0x80) == 0 {
                return Ok(out);
            }
            shift += 7;
            if shift >= 64 {
                return Err(SteamError::Protocol("protobuf varint overflow".to_string()));
            }
        }
        Err(SteamError::Protocol("truncated protobuf varint".to_string()))
    }

    pub fn next_field(&mut self) -> Result<Option<(u32, WireField<'a>)>, SteamError> {
        if self.pos >= self.data.len() {
            return Ok(None);
        }
        let tag = self.read_varint()?;
        let field_num = (tag >> 3) as u32;
        let wire_type = (tag & 0x07) as u32;
        if field_num == 0 {
            return Err(SteamError::Protocol("protobuf field number 0".to_string()));
        }
        let val = match wire_type {
            WIRE_VARINT => WireField::Varint(self.read_varint()?),
            WIRE_FIXED64 => {
                if self.pos + 8 > self.data.len() {
                    return Err(SteamError::Protocol("truncated fixed64".to_string()));
                }
                let v = u64::from_le_bytes(self.data[self.pos..self.pos + 8].try_into().unwrap());
                self.pos += 8;
                WireField::Fixed64(v)
            }
            WIRE_LEN => {
                let len = self.read_varint()? as usize;
                if self.pos.saturating_add(len) > self.data.len() {
                    return Err(SteamError::Protocol("truncated length-delimited field".to_string()));
                }
                let slice = &self.data[self.pos..self.pos + len];
                self.pos += len;
                WireField::Bytes(slice)
            }
            WIRE_FIXED32 => {
                if self.pos + 4 > self.data.len() {
                    return Err(SteamError::Protocol("truncated fixed32".to_string()));
                }
                let v = u32::from_le_bytes(self.data[self.pos..self.pos + 4].try_into().unwrap());
                self.pos += 4;
                WireField::Fixed32(v)
            }
            // Start/End group (legacy proto2 wire types 3/4) are not expected here.
            other => {
                return Err(SteamError::Protocol(format!(
                    "unsupported protobuf wire type {other}"
                )));
            }
        };
        Ok(Some((field_num, val)))
    }
}

// ---------- Steam EMsg constants ----------
pub const PROTO_MASK: u32 = 0x8000_0000;
pub const ANON_STEAM_ID: u64 = (1u64 << 56) | (10u64 << 52);
pub const EMSG_MULTI: u32 = 1;
pub const EMSG_CLIENT_HEARTBEAT: u32 = 703;
pub const EMSG_CLIENT_LOGOFF: u32 = 706;
pub const EMSG_CLIENT_CHANGE_STATUS: u32 = 716;
pub const EMSG_CLIENT_LOGON_RESPONSE: u32 = 751;
pub const EMSG_CLIENT_PERSONA_STATE: u32 = 766;
pub const EMSG_CLIENT_FRIENDS_LIST: u32 = 767;
pub const EMSG_CLIENT_REQUEST_FRIEND_DATA: u32 = 815;
pub const EMSG_CLIENT_LOGON: u32 = 5514;
pub const EMSG_CLIENT_REQUEST_FREE_LICENSE: u32 = 5594;
pub const EMSG_CLIENT_REQUEST_FREE_LICENSE_RESP: u32 = 5595;
pub const EMSG_CLIENT_HELLO: u32 = 9805;
pub const EMSG_CLIENT_PICS_ACCESS_TOKEN_REQ: u32 = 8905;
pub const EMSG_CLIENT_PICS_ACCESS_TOKEN_RESP: u32 = 8906;
pub const EMSG_CLIENT_PICS_PRODUCT_INFO_REQ: u32 = 8903;
pub const EMSG_CLIENT_PICS_PRODUCT_INFO_RESP: u32 = 8904;
pub const EMSG_CLIENT_GET_DEPOT_KEY: u32 = 5438;
pub const EMSG_CLIENT_GET_DEPOT_KEY_RESP: u32 = 5439;
pub const EMSG_CLIENT_LICENSE_LIST: u32 = 780;
pub const EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET: u32 = 5526;
pub const EMSG_CLIENT_REQUEST_ENCRYPTED_APP_TICKET_RESPONSE: u32 = 5527;
pub const EMSG_SERVICE_METHOD_CALL_FROM_CLIENT: u32 = 151;
pub const EMSG_SERVICE_METHOD_CALL_FROM_CLIENT_NON_AUTHED: u32 = 9804;
pub const EMSG_SERVICE_METHOD_RESPONSE: u32 = 147;
pub const EMSG_SERVICE_METHOD_RESPONSE_NON_AUTHED: u32 = 152;

#[derive(Clone, Debug, Default)]
pub struct CMsgProtoBufHeader {
    pub steamid: u64,
    pub client_sessionid: i32,
    pub jobid_source: u64,
    pub jobid_target: u64,
    pub target_job_name: String,
    pub eresult: i32,
    pub error_message: String,
}

impl CMsgProtoBufHeader {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_fixed64_always(1, self.steamid);
        w.write_int32_always(2, self.client_sessionid);
        w.write_fixed64(10, self.jobid_source);
        w.write_fixed64(11, self.jobid_target);
        w.write_string(12, &self.target_job_name);
        w.write_int32(13, self.eresult);
        w.write_string(14, &self.error_message);
        w.into_bytes()
    }

    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut h = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => h.steamid = val.as_u64().unwrap_or(0),
                2 => h.client_sessionid = val.as_i32().unwrap_or(0),
                10 => h.jobid_source = val.as_u64().unwrap_or(0),
                11 => h.jobid_target = val.as_u64().unwrap_or(0),
                12 => h.target_job_name = val.as_str().unwrap_or_default(),
                13 => h.eresult = val.as_i32().unwrap_or(0),
                14 => h.error_message = val.as_str().unwrap_or_default(),
                _ => {}
            }
        }
        Ok(h)
    }
}

/// Framed CM protobuf packet: `[u32 raw_emsg | 0x80000000][u32 header_len][header][body]`.
#[derive(Clone, Debug)]
pub struct ProtoPacket {
    pub emsg: u32,
    pub header: CMsgProtoBufHeader,
    pub body: Vec<u8>,
}

impl ProtoPacket {
    pub fn encode(&self) -> Vec<u8> {
        let hdr = self.header.encode();
        let mut out = Vec::with_capacity(8 + hdr.len() + self.body.len());
        out.extend_from_slice(&(self.emsg | PROTO_MASK).to_le_bytes());
        out.extend_from_slice(&(hdr.len() as u32).to_le_bytes());
        out.extend_from_slice(&hdr);
        out.extend_from_slice(&self.body);
        out
    }

    pub fn decode(raw: &[u8]) -> Result<Self, SteamError> {
        if raw.len() < 8 {
            return Err(SteamError::Protocol("CM packet shorter than 8 bytes".to_string()));
        }
        let raw_emsg = u32::from_le_bytes(raw[0..4].try_into().unwrap());
        let is_proto = (raw_emsg & PROTO_MASK) != 0;
        let emsg = raw_emsg & !PROTO_MASK;
        if is_proto {
            let hdr_len = u32::from_le_bytes(raw[4..8].try_into().unwrap()) as usize;
            if 8usize.saturating_add(hdr_len) > raw.len() {
                return Err(SteamError::Protocol("truncated CM proto header".to_string()));
            }
            let header = CMsgProtoBufHeader::decode(&raw[8..8 + hdr_len])?;
            let body = raw[8 + hdr_len..].to_vec();
            Ok(Self { emsg, header, body })
        } else {
            // Legacy non-proto packet (e.g. heartbeat/logon): preserve body after minimal 8B
            Ok(Self {
                emsg,
                header: CMsgProtoBufHeader::default(),
                body: raw[4..].to_vec(),
            })
        }
    }
}

/// Unpacks a `CMsgMulti` payload into individual CM packet byte slices (supports gzip & zip payloads).
pub fn unpack_cmsg_multi(body: &[u8]) -> Result<Vec<Vec<u8>>, SteamError> {
    let mut size_unzipped: u32 = 0;
    let mut payload: &[u8] = &[];
    let mut r = ProtoReader::new(body);
    while let Some((num, val)) = r.next_field()? {
        match num {
            1 => size_unzipped = val.as_u32().unwrap_or(0),
            2 => payload = val.as_bytes().unwrap_or(&[]),
            _ => {}
        }
    }
    let decoded_vec: Vec<u8>;
    const MAX_MULTI_UNZIPPED: usize = 16 * 1024 * 1024;
    let stream: &[u8] = if size_unzipped > 0 {
        if (size_unzipped as usize) > MAX_MULTI_UNZIPPED {
            return Err(SteamError::Protocol(format!(
                "CMsgMulti declared uncompressed size {} exceeds {} limit",
                size_unzipped, MAX_MULTI_UNZIPPED
            )));
        }
        let cap = (size_unzipped as usize).min(MAX_MULTI_UNZIPPED);
        let mut tmp = Vec::with_capacity(cap);
        if payload.starts_with(b"PK\x03\x04") {
            let mut archive = zip::ZipArchive::new(Cursor::new(payload))
                .map_err(|e| SteamError::Protocol(format!("CMsgMulti zip error: {e}")))?;
            if archive.len() == 0 {
                return Err(SteamError::Protocol("CMsgMulti zip archive is empty".to_string()));
            }
            let entry = archive
                .by_index(0)
                .map_err(|e| SteamError::Protocol(format!("CMsgMulti zip entry error: {e}")))?;
            entry
                .take((MAX_MULTI_UNZIPPED + 1) as u64)
                .read_to_end(&mut tmp)
                .map_err(|e| SteamError::Protocol(format!("CMsgMulti zip read error: {e}")))?;
        } else {
            let gz = GzDecoder::new(payload);
            gz.take((MAX_MULTI_UNZIPPED + 1) as u64)
                .read_to_end(&mut tmp)
                .map_err(|e| SteamError::Protocol(format!("CMsgMulti gzip error: {e}")))?;
        }
        if tmp.len() > MAX_MULTI_UNZIPPED {
            return Err(SteamError::Protocol(
                "CMsgMulti decompressed payload exceeds 16 MiB safety limit".to_string(),
            ));
        }
        decoded_vec = tmp;
        &decoded_vec
    } else {
        payload
    };

    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos + 4 <= stream.len() {
        let sz = u32::from_le_bytes(stream[pos..pos + 4].try_into().unwrap()) as usize;
        pos += 4;
        if pos.saturating_add(sz) > stream.len() {
            return Err(SteamError::Protocol("truncated subpacket in CMsgMulti".to_string()));
        }
        out.push(stream[pos..pos + sz].to_vec());
        pos += sz;
    }
    Ok(out)
}

// ---------- Authentication Protobuf Messages ----------

#[derive(Clone, Debug, Default)]
pub struct AllowedConfirmation {
    pub confirmation_type: u32,
    pub associated_message: String,
}

impl AllowedConfirmation {
    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => out.confirmation_type = val.as_u32().unwrap_or(0),
                2 => out.associated_message = val.as_str().unwrap_or_default(),
                _ => {}
            }
        }
        Ok(out)
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.confirmation_type);
        w.write_string(2, &self.associated_message);
        w.into_bytes()
    }
}

#[derive(Clone, Debug, Default)]
pub struct BeginAuthViaQrResponse {
    pub client_id: u64,
    pub challenge_url: String,
    pub request_id: Vec<u8>,
    pub interval: f32,
    pub allowed_confirmations: Vec<AllowedConfirmation>,
}

impl BeginAuthViaQrResponse {
    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => out.client_id = val.as_u64().unwrap_or(0),
                2 => out.challenge_url = val.as_str().unwrap_or_default(),
                3 => out.request_id = val.as_bytes().unwrap_or(&[]).to_vec(),
                4 => out.interval = val.as_f32().unwrap_or(5.0),
                5 => {
                    if let Some(sub) = val.as_bytes() {
                        out.allowed_confirmations.push(AllowedConfirmation::decode(sub)?);
                    }
                }
                _ => {}
            }
        }
        Ok(out)
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint64(1, self.client_id);
        w.write_string(2, &self.challenge_url);
        w.write_bytes(3, &self.request_id);
        w.write_float(4, self.interval);
        for c in &self.allowed_confirmations {
            w.write_message(5, &c.encode());
        }
        w.into_bytes()
    }
}

#[derive(Clone, Default)]
pub struct PollAuthStatusResponse {
    pub new_client_id: u64,
    pub new_challenge_url: String,
    pub refresh_token: String,
    pub access_token: String,
    pub had_remote_interaction: bool,
    pub account_name: String,
    pub new_guard_data: String,
}

impl PollAuthStatusResponse {
    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => out.new_client_id = val.as_u64().unwrap_or(0),
                2 => out.new_challenge_url = val.as_str().unwrap_or_default(),
                3 => out.refresh_token = val.as_str().unwrap_or_default(),
                4 => out.access_token = val.as_str().unwrap_or_default(),
                5 => out.had_remote_interaction = val.as_u64().unwrap_or(0) != 0,
                6 => out.account_name = val.as_str().unwrap_or_default(),
                7 => out.new_guard_data = val.as_str().unwrap_or_default(),
                _ => {}
            }
        }
        Ok(out)
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint64(1, self.new_client_id);
        w.write_string(2, &self.new_challenge_url);
        w.write_string(3, &self.refresh_token);
        w.write_string(4, &self.access_token);
        w.write_bool(5, self.had_remote_interaction);
        w.write_string(6, &self.account_name);
        if !self.new_guard_data.is_empty() {
            w.write_string(7, &self.new_guard_data);
        }
        w.into_bytes()
    }
}

#[derive(Clone, Debug, Default)]
pub struct PasswordRsaPublicKey {
    pub publickey_mod: String,
    pub publickey_exp: String,
    pub timestamp: u64,
}

impl PasswordRsaPublicKey {
    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => out.publickey_mod = val.as_str().unwrap_or_default(),
                2 => out.publickey_exp = val.as_str().unwrap_or_default(),
                3 => out.timestamp = val.as_u64().unwrap_or(0),
                _ => {}
            }
        }
        Ok(out)
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.publickey_mod);
        w.write_string(2, &self.publickey_exp);
        w.write_uint64(3, self.timestamp);
        w.into_bytes()
    }
}

#[derive(Clone, Debug, Default)]
pub struct BeginAuthViaCredentialsResponse {
    pub client_id: u64,
    pub request_id: Vec<u8>,
    pub interval: f32,
    pub allowed_confirmations: Vec<AllowedConfirmation>,
    pub steamid: u64,
}

impl BeginAuthViaCredentialsResponse {
    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => out.client_id = val.as_u64().unwrap_or(0),
                2 => out.request_id = val.as_bytes().unwrap_or(&[]).to_vec(),
                3 => out.interval = val.as_f32().unwrap_or(5.0),
                4 => {
                    if let Some(sub) = val.as_bytes() {
                        out.allowed_confirmations.push(AllowedConfirmation::decode(sub)?);
                    }
                }
                5 => out.steamid = val.as_u64().unwrap_or(0),
                _ => {}
            }
        }
        Ok(out)
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint64(1, self.client_id);
        w.write_bytes(2, &self.request_id);
        w.write_float(3, self.interval);
        for c in &self.allowed_confirmations {
            w.write_message(4, &c.encode());
        }
        w.write_uint64(5, self.steamid);
        w.into_bytes()
    }
}

pub fn is_steam_china_endpoint(endpoint: &str) -> bool {
    let host_port = endpoint.trim().to_ascii_lowercase();
    let host = host_port.split(':').next().unwrap_or("");
    if host.is_empty() {
        return false;
    }
    if host.contains("steamchina") || host.ends_with(".cn") {
        return true;
    }
    if host.starts_with("pw-") || host.starts_with("stcn-") {
        return true;
    }
    let first_label = host.split('.').next().unwrap_or("");
    let cn_city_markers = [
        "-sha", "-pvg", "-can", "-tsn", "-bjs", "-ctu", "-wuh", "-szx",
        "-hgh", "-pek", "-csx", "-nkg", "-xmn", "-tao", "-dlc", "-ckg",
    ];
    cn_city_markers.iter().any(|m| first_label.contains(m))
}

pub fn is_steam_china_challenge_url(url: &str) -> bool {
    url.trim().to_ascii_lowercase().contains("steamchina.com")
}

/// Strict filter ONLY for SteamChina CDN domains, preserving legitimate international-issued
/// domestic CDN caches (e.g. `.cn` / Alibaba / Baishan / Wangsu encrypted content nodes).
pub fn is_steam_china_cdn_host(host: &str) -> bool {
    host.trim().to_ascii_lowercase().contains("steamchina")
}

pub fn encode_begin_auth_qr_req(device_name: &str) -> Vec<u8> {
    let mut details = ProtoWriter::new();
    details.write_string(1, device_name); // device_friendly_name
    details.write_uint32_always(2, 1); // platform_type: SteamClient
    details.write_int32_always(3, 16); // os_type: Win10 (positive EOSType)
    details.write_uint32(4, 1); // gaming_device_type

    let mut w = ProtoWriter::new();
    w.write_string(1, device_name);
    w.write_uint32_always(2, 1); // EAuthTokenPlatformType::k_EAuthTokenPlatformType_SteamClient
    w.write_message(3, &details.into_bytes());
    w.write_string(4, "Client"); // website_id
    w.into_bytes()
}

pub fn encode_poll_auth_req(client_id: u64, request_id: &[u8]) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint64(1, client_id);
    w.write_bytes(2, request_id);
    w.into_bytes()
}

pub fn encode_get_rsa_key_req(account_name: &str) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_string(1, account_name);
    w.into_bytes()
}

pub fn encode_begin_auth_credentials_req(
    device_name: &str,
    account_name: &str,
    encrypted_password_b64: &str,
    encryption_timestamp: u64,
) -> Vec<u8> {
    encode_begin_auth_credentials_req_with_guard(
        device_name,
        account_name,
        encrypted_password_b64,
        encryption_timestamp,
        None,
    )
}

pub fn encode_begin_auth_credentials_req_with_guard(
    device_name: &str,
    account_name: &str,
    encrypted_password_b64: &str,
    encryption_timestamp: u64,
    guard_data: Option<&str>,
) -> Vec<u8> {
    let mut details = ProtoWriter::new();
    details.write_string(1, device_name); // device_friendly_name
    details.write_uint32_always(2, 1); // platform_type: k_EAuthTokenPlatformType_SteamClient
    details.write_int32_always(3, 16); // os_type: Win10 (positive EOSType)
    details.write_uint32(4, 1); // gaming_device_type

    let mut w = ProtoWriter::new();
    w.write_string(1, device_name);
    w.write_string(2, account_name);
    w.write_string(3, encrypted_password_b64);
    w.write_uint64(4, encryption_timestamp);
    w.write_bool(5, true); // remember_login
    w.write_uint32_always(6, 1); // SteamClient
    w.write_uint32_always(7, 1); // Persistent
    w.write_string(8, "Client");
    w.write_message(9, &details.into_bytes());
    if let Some(gd) = guard_data.map(str::trim).filter(|s| !s.is_empty()) {
        w.write_string(10, gd); // guard_data
    }
    w.into_bytes()
}

pub fn encode_update_steam_guard_code_req(
    client_id: u64,
    steamid: u64,
    code: &str,
    code_type: u32,
) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint64(1, client_id);
    w.write_fixed64(2, steamid);
    w.write_string(3, code);
    w.write_uint32_always(4, code_type);
    w.into_bytes()
}

pub fn encode_generate_access_token_req(refresh_token: &str, steamid: u64) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_string(1, refresh_token);
    w.write_fixed64(2, steamid);
    w.write_uint32(3, 0);
    w.into_bytes()
}

pub fn decode_generate_access_token_resp(data: &[u8]) -> Result<(String, String), SteamError> {
    let mut access_token = String::new();
    let mut refresh_token = String::new();
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        match num {
            1 => access_token = val.as_str().unwrap_or_default(),
            2 => refresh_token = val.as_str().unwrap_or_default(),
            _ => {}
        }
    }
    Ok((access_token, refresh_token))
}

// ---------- CM Logon / PICS / Depot Key Messages ----------

pub fn encode_client_hello(protocol_version: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32(1, if protocol_version == 0 { 65580 } else { protocol_version });
    w.into_bytes()
}

/// Optional parameters controlling `CMsgClientLogon` wire encoding.
#[derive(Clone, Debug)]
pub struct ClientLogonOptions<'a> {
    pub account_name: &'a str,
    pub access_token: &'a str,
    pub machine_name: &'a str,
    pub machine_id: &'a [u8],
    pub obfuscated_private_ip_v4: u32,
    pub client_os_type: u32,
}

impl<'a> Default for ClientLogonOptions<'a> {
    fn default() -> Self {
        Self {
            account_name: "",
            access_token: "",
            machine_name: "MachBox-iOS",
            machine_id: b"machbox-ios-device",
            // Non-zero obfuscated IPv4 (10.0.0.1 ^ 0xBAADF00D) per login.proto field 11 CMsgIPAddress.
            obfuscated_private_ip_v4: 0x0A00_0001u32 ^ 0xBAAD_F00Du32,
            client_os_type: 16, // k_EOSTypeWin10 (positive uint32 matching login.proto)
        }
    }
}

pub fn encode_client_logon_with_options(opts: &ClientLogonOptions<'_>) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32(1, 65580); // protocol_version
    w.write_uint32(5, 1771); // client_package_version
    w.write_string(6, "english"); // client_language
    w.write_uint32_always(7, opts.client_os_type); // client_os_type (uint32)
    w.write_bool(8, true); // should_remember_password
    // obfuscated_private_ip = 11 (CMsgIPAddress submessage with field 1 = fixed32 v4)
    let obf = if opts.obfuscated_private_ip_v4 != 0 {
        opts.obfuscated_private_ip_v4
    } else {
        0x0A00_0001u32 ^ 0xBAAD_F00Du32
    };
    let mut ip_w = ProtoWriter::new();
    ip_w.write_fixed32(1, obf);
    w.write_message(11, &ip_w.into_bytes());
    if !opts.machine_id.is_empty() {
        w.write_bytes(30, opts.machine_id);
    }
    w.write_string(50, opts.account_name);
    if !opts.machine_name.is_empty() {
        w.write_string(96, opts.machine_name);
    }
    w.write_bool(102, true); // supports_rate_limit_response
    w.write_string(108, opts.access_token);
    w.into_bytes()
}

pub fn encode_client_logon(account_name: &str, access_token: &str) -> Vec<u8> {
    encode_client_logon_with_options(&ClientLogonOptions {
        account_name,
        access_token,
        ..Default::default()
    })
}

pub fn decode_client_logon_resp_with_cell(data: &[u8]) -> Result<(i32, i32, u64, u32), SteamError> {
    let mut eresult = 0;
    let mut heartbeat = 30;
    let mut steamid = 0u64;
    let mut cell_id = 0u32;
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        match num {
            1 => eresult = val.as_i32().unwrap_or(0),
            2 | 3 => heartbeat = val.as_i32().unwrap_or(30),
            7 => cell_id = val.as_u32().unwrap_or(0),
            20 => steamid = val.as_u64().unwrap_or(0),
            _ => {}
        }
    }
    Ok((eresult, heartbeat, steamid, cell_id))
}

pub fn decode_client_logon_resp(data: &[u8]) -> Result<(i32, i32, u64), SteamError> {
    let (eresult, heartbeat, steamid, _) = decode_client_logon_resp_with_cell(data)?;
    Ok((eresult, heartbeat, steamid))
}

pub fn encode_pics_access_token_req(app_id: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32(2, app_id);
    w.into_bytes()
}

pub fn decode_pics_access_token_resp(data: &[u8]) -> Result<Option<u64>, SteamError> {
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        if num == 3 {
            if let Some(sub) = val.as_bytes() {
                let mut sr = ProtoReader::new(sub);
                let mut token = None;
                while let Some((sn, sv)) = sr.next_field()? {
                    if sn == 2 {
                        token = sv.as_u64();
                    }
                }
                if token.is_some() {
                    return Ok(token);
                }
            }
        }
    }
    Ok(None)
}

pub fn encode_pics_product_info_req(app_id: u32, access_token: Option<u64>) -> Vec<u8> {
    let mut app_msg = ProtoWriter::new();
    app_msg.write_uint32(1, app_id);
    if let Some(tok) = access_token {
        app_msg.write_uint64(2, tok);
    }
    let mut w = ProtoWriter::new();
    w.write_message(2, &app_msg.into_bytes());
    w.write_bool(7, true); // single_response
    w.into_bytes()
}

pub fn decode_pics_product_info_vdf(data: &[u8]) -> Result<Option<String>, SteamError> {
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        if num == 1 {
            if let Some(sub) = val.as_bytes() {
                let mut sr = ProtoReader::new(sub);
                while let Some((sn, sv)) = sr.next_field()? {
                    if sn == 5 {
                        if let Some(buf) = sv.as_bytes() {
                            let text = String::from_utf8_lossy(buf)
                                .trim_end_matches('\0')
                                .to_string();
                            if !text.is_empty() {
                                return Ok(Some(text));
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(None)
}

/// A `CMsgClientLicenseList` request carries no body fields; the CM replies with the
/// account's currently owned packages.
pub fn encode_client_license_list_req() -> Vec<u8> {
    Vec::new()
}

/// Decodes `CMsgClientLicenseList`: returns `(eresult, package_ids)`.
pub fn decode_client_license_list_resp(data: &[u8]) -> Result<(i32, Vec<u32>), SteamError> {
    let mut r = ProtoReader::new(data);
    let mut eresult: i32 = 2;
    let mut packages = Vec::new();
    while let Some((num, val)) = r.next_field()? {
        match num {
            1 => {
                if let Some(v) = val.as_u64() {
                    eresult = v as i32;
                }
            }
            2 => {
                if let Some(sub) = val.as_bytes() {
                    let mut sr = ProtoReader::new(sub);
                    while let Some((sn, sv)) = sr.next_field()? {
                        if sn == 1 {
                            if let Some(pid) = sv.as_u64() {
                                if pid != 0 {
                                    packages.push(pid as u32);
                                }
                            }
                        }
                    }
                }
            }
            _ => {}
        }
    }
    packages.sort_unstable();
    packages.dedup();
    Ok((eresult, packages))
}

/// Encodes `CMsgClientPICSProductInfoRequest` for package info lookups.
pub fn encode_pics_packages_req(package_ids: &[u32]) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    for pid in package_ids {
        let mut p = ProtoWriter::new();
        p.write_uint32(1, *pid);
        if *pid == 0 {
            continue;
        }
        w.write_message(1, &p.into_bytes());
    }
    w.write_bool(7, true); // single_response
    w.into_bytes()
}

/// Decodes package VDF buffers (`packageid`, `buffer`) from a PICS product-info response.
pub fn decode_pics_package_info_vdf(data: &[u8]) -> Result<Vec<(u32, String)>, SteamError> {
    let mut r = ProtoReader::new(data);
    let mut out = Vec::new();
    while let Some((num, val)) = r.next_field()? {
        if num == 3 {
            if let Some(sub) = val.as_bytes() {
                let mut sr = ProtoReader::new(sub);
                let mut package_id = 0u32;
                let mut buffer = String::new();
                while let Some((sn, sv)) = sr.next_field()? {
                    match sn {
                        1 => {
                            if let Some(v) = sv.as_u64() {
                                package_id = v as u32;
                            }
                        }
                        5 => {
                            if let Some(buf) = sv.as_bytes() {
                                buffer = String::from_utf8_lossy(buf)
                                    .trim_end_matches('\0')
                                    .to_string();
                            }
                        }
                        _ => {}
                    }
                }
                if package_id != 0 {
                    out.push((package_id, buffer));
                }
            }
        }
    }
    Ok(out)
}

/// Encodes `CMsgClientPICSProductInfoRequest` for app info lookups (no access tokens).
pub fn encode_pics_apps_req(app_ids: &[u32]) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    for app_id in app_ids {
        if *app_id == 0 {
            continue;
        }
        let mut a = ProtoWriter::new();
        a.write_uint32(1, *app_id);
        w.write_message(2, &a.into_bytes());
    }
    w.write_bool(7, true); // single_response
    w.into_bytes()
}

/// Decodes app VDF buffers (`appid`, `buffer`) from a PICS product-info response.
pub fn decode_pics_app_info_vdf(data: &[u8]) -> Result<Vec<(u32, String)>, SteamError> {
    let mut r = ProtoReader::new(data);
    let mut out = Vec::new();
    while let Some((num, val)) = r.next_field()? {
        if num == 1 {
            if let Some(sub) = val.as_bytes() {
                let mut sr = ProtoReader::new(sub);
                let mut app_id = 0u32;
                let mut buffer = String::new();
                while let Some((sn, sv)) = sr.next_field()? {
                    match sn {
                        1 => {
                            if let Some(v) = sv.as_u64() {
                                app_id = v as u32;
                            }
                        }
                        5 => {
                            if let Some(buf) = sv.as_bytes() {
                                buffer = String::from_utf8_lossy(buf)
                                    .trim_end_matches('\0')
                                    .to_string();
                            }
                        }
                        _ => {}
                    }
                }
                if app_id != 0 && !buffer.is_empty() {
                    out.push((app_id, buffer));
                }
            }
        }
    }
    Ok(out)
}

pub fn encode_get_manifest_request_code_req(
    app_id: u32,
    depot_id: u32,
    manifest_id: u64,
    app_branch: &str,
) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32(1, app_id);
    w.write_uint32(2, depot_id);
    w.write_uint64(3, manifest_id);
    w.write_string(4, app_branch);
    w.into_bytes()
}

pub fn decode_get_manifest_request_code_resp(data: &[u8]) -> Result<Option<u64>, SteamError> {
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        if num == 1 {
            let code = val.as_u64().unwrap_or(0);
            return Ok((code != 0).then_some(code));
        }
    }
    Ok(None)
}

pub fn encode_get_cdn_auth_token_req(app_id: u32, depot_id: u32, host_name: &str) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32(1, depot_id);
    w.write_string(2, host_name);
    w.write_uint32(3, app_id);
    w.into_bytes()
}

pub fn decode_get_cdn_auth_token_resp(data: &[u8]) -> Result<Option<String>, SteamError> {
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        if num == 1 {
            let tok = val.as_str().unwrap_or_default();
            if !tok.is_empty() {
                return Ok(Some(tok));
            }
        }
    }
    Ok(None)
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct SteamPipeServerInfo {
    pub server_type: String,
    pub cell_id: i32,
    pub load: i32,
    pub weighted_load: f32,
    pub steam_china_only: bool,
    pub host: String,
    pub vhost: String,
    pub https_support: String,
    pub allowed_app_ids: Vec<u32>,
    pub preferred_server: bool,
    pub priority_class: u32,
}

pub fn encode_get_servers_for_steampipe_req(cell_id: u32, max_servers: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, cell_id);
    w.write_uint32_always(2, max_servers);
    w.into_bytes()
}

fn decode_packed_u32(bytes: &[u8], out: &mut Vec<u32>) -> Result<(), SteamError> {
    let mut pos = 0usize;
    while pos < bytes.len() {
        let mut val = 0u64;
        let mut shift = 0u32;
        loop {
            if pos >= bytes.len() {
                return Err(SteamError::Protocol("truncated packed uint32".to_string()));
            }
            let b = bytes[pos];
            pos += 1;
            val |= ((b & 0x7F) as u64) << shift;
            if (b & 0x80) == 0 {
                break;
            }
            shift += 7;
            if shift >= 64 {
                return Err(SteamError::Protocol("packed uint32 varint overflow".to_string()));
            }
        }
        out.push(val as u32);
    }
    Ok(())
}

pub fn decode_get_servers_for_steampipe_resp(
    data: &[u8],
) -> Result<Vec<SteamPipeServerInfo>, SteamError> {
    let mut out = Vec::new();
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        if num != 1 {
            continue;
        }
        let Some(sub) = val.as_bytes() else {
            continue;
        };
        let mut info = SteamPipeServerInfo::default();
        let mut sr = ProtoReader::new(sub);
        while let Some((f, fv)) = sr.next_field()? {
            match f {
                1 => info.server_type = fv.as_str().unwrap_or_default(),
                3 => info.cell_id = fv.as_i32().unwrap_or(0),
                4 => info.load = fv.as_i32().unwrap_or(0),
                5 => info.weighted_load = fv.as_f32().unwrap_or(0.0),
                7 => info.steam_china_only = fv.as_bool().unwrap_or(false),
                8 => info.host = fv.as_str().unwrap_or_default(),
                9 => info.vhost = fv.as_str().unwrap_or_default(),
                12 => info.https_support = fv.as_str().unwrap_or_default(),
                13 => match fv {
                    WireField::Varint(v) => info.allowed_app_ids.push(v as u32),
                    WireField::Bytes(b) => decode_packed_u32(b, &mut info.allowed_app_ids)?,
                    _ => {}
                },
                14 => info.preferred_server = fv.as_bool().unwrap_or(false),
                15 => info.priority_class = fv.as_u32().unwrap_or(0),
                _ => {}
            }
        }
        out.push(info);
    }
    Ok(out)
}

pub fn encode_request_free_license_req(app_id: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32(2, app_id); // repeated uint32 appids = 2
    w.into_bytes()
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FreeLicenseResponse {
    pub eresult: i32,
    pub granted_packageids: Vec<u32>,
    pub granted_appids: Vec<u32>,
}

pub fn decode_request_free_license_resp(data: &[u8]) -> Result<FreeLicenseResponse, SteamError> {
    let mut out = FreeLicenseResponse::default();
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        match num {
            1 => out.eresult = val.as_i32().unwrap_or(0),
            2 => {
                if let Some(pid) = val.as_u32() {
                    out.granted_packageids.push(pid);
                }
            }
            3 => {
                if let Some(aid) = val.as_u32() {
                    out.granted_appids.push(aid);
                }
            }
            _ => {}
        }
    }
    Ok(out)
}

pub fn encode_get_depot_key_req(app_id: u32, depot_id: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32(1, depot_id);
    w.write_uint32(2, app_id);
    w.into_bytes()
}

pub fn decode_get_depot_key_resp(data: &[u8]) -> Result<(i32, [u8; 32]), SteamError> {
    let mut eresult = 0;
    let mut key = [0u8; 32];
    let mut has_key = false;
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        match num {
            1 => eresult = val.as_i32().unwrap_or(0),
            3 => {
                if let Some(b) = val.as_bytes() {
                    if b.len() == 32 {
                        key.copy_from_slice(b);
                        has_key = true;
                    }
                }
            }
            _ => {}
        }
    }
    if eresult != 1 || !has_key {
        return Err(SteamError::Protocol(format!(
            "depot key request failed (eresult={eresult})"
        )));
    }
    Ok((eresult, key))
}

// ---------- Depot Manifest Protobuf Messages ----------

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RawChunkData {
    pub sha: [u8; 20],
    pub crc: u32,
    pub offset: u64,
    pub cb_original: u32,
    pub cb_compressed: u32,
}

impl RawChunkData {
    pub fn sha_hex(&self) -> String {
        hex::encode(self.sha)
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_bytes(1, &self.sha);
        w.write_fixed32(2, self.crc);
        w.write_uint64(3, self.offset);
        w.write_uint32_always(4, self.cb_original);
        w.write_uint32_always(5, self.cb_compressed);
        w.into_bytes()
    }

    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => {
                    if let Some(b) = val.as_bytes() {
                        if b.len() != 20 {
                            return Err(SteamError::Protocol(format!(
                                "invalid chunk sha length: {}",
                                b.len()
                            )));
                        }
                        out.sha.copy_from_slice(b);
                    }
                }
                2 => out.crc = val.as_u32().unwrap_or(0),
                3 => out.offset = val.as_u64().unwrap_or(0),
                4 => out.cb_original = val.as_u32().unwrap_or(0),
                5 => out.cb_compressed = val.as_u32().unwrap_or(0),
                _ => {}
            }
        }
        Ok(out)
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RawFileMapping {
    pub filename: String,
    pub size: u64,
    pub flags: u32,
    pub sha_filename: Vec<u8>,
    pub sha_content: Vec<u8>,
    pub chunks: Vec<RawChunkData>,
    pub linktarget: String,
}

impl RawFileMapping {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_string(1, &self.filename);
        w.write_uint64(2, self.size);
        w.write_uint32(3, self.flags);
        w.write_bytes(4, &self.sha_filename);
        w.write_bytes(5, &self.sha_content);
        for c in &self.chunks {
            w.write_message(6, &c.encode());
        }
        w.write_string(7, &self.linktarget);
        w.into_bytes()
    }

    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => out.filename = val.as_str().unwrap_or_default(),
                2 => out.size = val.as_u64().unwrap_or(0),
                3 => out.flags = val.as_u32().unwrap_or(0),
                4 => out.sha_filename = val.as_bytes().unwrap_or(&[]).to_vec(),
                5 => out.sha_content = val.as_bytes().unwrap_or(&[]).to_vec(),
                6 => {
                    if let Some(sub) = val.as_bytes() {
                        out.chunks.push(RawChunkData::decode(sub)?);
                    }
                }
                7 => out.linktarget = val.as_str().unwrap_or_default(),
                _ => {}
            }
        }
        Ok(out)
    }
}

#[derive(Clone, Debug, Default)]
pub struct ContentManifestPayloadProto {
    pub mappings: Vec<RawFileMapping>,
}

impl ContentManifestPayloadProto {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        for m in &self.mappings {
            w.write_message(1, &m.encode());
        }
        w.into_bytes()
    }

    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            if num == 1 {
                if let Some(sub) = val.as_bytes() {
                    out.mappings.push(RawFileMapping::decode(sub)?);
                }
            }
        }
        Ok(out)
    }
}

#[derive(Clone, Debug, Default)]
pub struct ContentManifestMetadataProto {
    pub depot_id: u32,
    pub gid_manifest: u64,
    pub creation_time: u32,
    pub filenames_encrypted: bool,
    pub cb_disk_original: u64,
    pub cb_disk_compressed: u64,
    pub unique_chunks: u32,
    pub crc_encrypted: u32,
    pub crc_clear: u32,
}

impl ContentManifestMetadataProto {
    pub fn encode(&self) -> Vec<u8> {
        let mut w = ProtoWriter::new();
        w.write_uint32(1, self.depot_id);
        w.write_uint64(2, self.gid_manifest);
        w.write_uint32(3, self.creation_time);
        w.write_bool(4, self.filenames_encrypted);
        w.write_uint64(5, self.cb_disk_original);
        w.write_uint64(6, self.cb_disk_compressed);
        w.write_uint32(7, self.unique_chunks);
        w.write_uint32(8, self.crc_encrypted);
        w.write_uint32(9, self.crc_clear);
        w.into_bytes()
    }

    pub fn decode(data: &[u8]) -> Result<Self, SteamError> {
        let mut out = Self::default();
        let mut r = ProtoReader::new(data);
        while let Some((num, val)) = r.next_field()? {
            match num {
                1 => out.depot_id = val.as_u32().unwrap_or(0),
                2 => out.gid_manifest = val.as_u64().unwrap_or(0),
                3 => out.creation_time = val.as_u32().unwrap_or(0),
                4 => out.filenames_encrypted = val.as_u64().unwrap_or(0) != 0,
                5 => out.cb_disk_original = val.as_u64().unwrap_or(0),
                6 => out.cb_disk_compressed = val.as_u64().unwrap_or(0),
                7 => out.unique_chunks = val.as_u32().unwrap_or(0),
                8 => out.crc_encrypted = val.as_u32().unwrap_or(0),
                9 => out.crc_clear = val.as_u32().unwrap_or(0),
                _ => {}
            }
        }
        Ok(out)
    }
}

// ---------------------------------------------------------------------------
// Steam Friends / PersonaState CM protobuf codecs
// ---------------------------------------------------------------------------

/// `CMsgClientChangeStatus`: announces persona state so CM pushes `ClientFriendsList`.
pub fn encode_client_change_status(persona_state: u32) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, persona_state);
    w.into_bytes()
}

/// Decodes `CMsgClientFriendsList` returning `(steam_id, efriendrelationship)` pairs.
pub fn decode_client_friends_list(data: &[u8]) -> Result<Vec<(u64, u32)>, SteamError> {
    let mut r = ProtoReader::new(data);
    let mut friends = Vec::new();
    while let Some((field, val)) = r.next_field()? {
        if field == 3 {
            if let Some(buf) = val.as_bytes() {
                let mut fr = ProtoReader::new(buf);
                let mut ulfriendid = 0u64;
                let mut rel = 0u32;
                while let Some((ff, fv)) = fr.next_field()? {
                    match ff {
                        1 => ulfriendid = fv.as_u64().unwrap_or(0),
                        2 => rel = fv.as_u32().unwrap_or(0),
                        _ => {}
                    }
                }
                if ulfriendid != 0 {
                    friends.push((ulfriendid, rel));
                }
            }
        }
    }
    Ok(friends)
}

/// Encodes `CMsgClientRequestFriendData` for persona name/presence lookup.
pub fn encode_client_request_friend_data(persona_state_requested: u32, friend_ids: &[u64]) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, persona_state_requested);
    for &fid in friend_ids {
        w.write_fixed64_always(2, fid);
    }
    w.into_bytes()
}

/// Decoded entry from `CMsgClientPersonaState.friends`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SteamFriendPersona {
    pub steam_id: u64,
    pub persona_state: u32,
    pub game_app_id: u32,
    pub player_name: String,
    pub game_name: String,
}

/// Decodes `CMsgClientPersonaState`.
pub fn decode_client_persona_state(data: &[u8]) -> Result<Vec<SteamFriendPersona>, SteamError> {
    let mut r = ProtoReader::new(data);
    let mut out = Vec::new();
    while let Some((field, val)) = r.next_field()? {
        if field == 2 {
            if let Some(buf) = val.as_bytes() {
                let mut fr = ProtoReader::new(buf);
                let mut p = SteamFriendPersona::default();
                while let Some((ff, fv)) = fr.next_field()? {
                    match ff {
                        1 => p.steam_id = fv.as_u64().unwrap_or(0),
                        2 => p.persona_state = fv.as_u32().unwrap_or(0),
                        3 => p.game_app_id = fv.as_u64().unwrap_or(0) as u32,
                        15 => p.player_name = fv.as_str().unwrap_or_default(),
                        55 => p.game_name = fv.as_str().unwrap_or_default(),
                        56 => {
                            if p.game_app_id == 0 {
                                let gid = fv.as_u64().unwrap_or(0);
                                let app = (gid & 0x00FF_FFFF) as u32;
                                if app != 0 {
                                    p.game_app_id = app;
                                }
                            }
                        }
                        _ => {}
                    }
                }
                if p.steam_id != 0 {
                    out.push(p);
                }
            }
        }
    }
    Ok(out)
}

/// Encodes `CMsgClientRequestEncryptedAppTicket` (EMsg 5526).
pub fn encode_request_encrypted_app_ticket_req(app_id: u32, userdata: &[u8]) -> Vec<u8> {
    let mut w = ProtoWriter::new();
    w.write_uint32_always(1, app_id);
    if !userdata.is_empty() {
        w.write_bytes(2, userdata);
    }
    w.into_bytes()
}

/// Decodes `CMsgClientRequestEncryptedAppTicketResponse` (EMsg 5527) -> `(eresult, app_id, ticket_bytes)`.
pub fn decode_request_encrypted_app_ticket_resp(
    data: &[u8],
) -> Result<(i32, u32, Vec<u8>), SteamError> {
    let mut app_id = 0u32;
    let mut eresult = 0i32;
    let mut ticket = Vec::new();
    let mut r = ProtoReader::new(data);
    while let Some((num, val)) = r.next_field()? {
        match num {
            1 => app_id = val.as_u64().unwrap_or(0) as u32,
            2 => eresult = val.as_u64().unwrap_or(0) as i32,
            3 => {
                if let Some(b) = val.as_bytes() {
                    ticket = b.to_vec();
                }
            }
            _ => {}
        }
    }
    Ok((eresult, app_id, ticket))
}

#[cfg(test)]
mod friends_proto_tests {
    use super::*;

    #[test]
    fn test_friends_list_and_persona_codec() {
        let mut fl = ProtoWriter::new();
        fl.write_bool(1, false);
        let mut f1 = ProtoWriter::new();
        f1.write_fixed64_always(1, 76561198000000042);
        f1.write_uint32_always(2, 3);
        fl.write_message(3, &f1.into_bytes());
        let mut f2 = ProtoWriter::new();
        f2.write_fixed64_always(1, 76561198000000099);
        f2.write_uint32_always(2, 2);
        fl.write_message(3, &f2.into_bytes());

        let decoded = decode_client_friends_list(&fl.into_bytes()).unwrap();
        assert_eq!(decoded.len(), 2);
        assert_eq!(decoded[0], (76561198000000042, 3));
        assert_eq!(decoded[1], (76561198000000099, 2));

        let mut ps = ProtoWriter::new();
        ps.write_uint32_always(1, 0x35F);
        let mut p1 = ProtoWriter::new();
        p1.write_fixed64_always(1, 76561198000000042);
        p1.write_uint32_always(2, 1);
        p1.write_uint64(3, 646570);
        p1.write_string(15, "Alice");
        p1.write_string(55, "Slay the Spire");
        p1.write_fixed64_always(56, 646570);
        ps.write_message(2, &p1.into_bytes());

        let personas = decode_client_persona_state(&ps.into_bytes()).unwrap();
        assert_eq!(personas.len(), 1);
        assert_eq!(personas[0].player_name, "Alice");
        assert_eq!(personas[0].game_app_id, 646570);
        assert_eq!(personas[0].game_name, "Slay the Spire");

        // Fallback to gameid (field 56) when game_played_app_id (field 3) is 0
        let mut ps2 = ProtoWriter::new();
        let mut p2 = ProtoWriter::new();
        p2.write_fixed64_always(1, 76561198000000055);
        p2.write_uint32_always(2, 1);
        p2.write_string(15, "Bob");
        p2.write_fixed64_always(56, 2106840);
        ps2.write_message(2, &p2.into_bytes());
        let personas2 = decode_client_persona_state(&ps2.into_bytes()).unwrap();
        assert_eq!(personas2[0].player_name, "Bob");
        assert_eq!(personas2[0].game_app_id, 2106840);
    }

    #[test]
    fn test_encrypted_app_ticket_1030_1031_codec() {
        let req = encode_request_encrypted_app_ticket_req(2106840, b"0123456789abcdef");
        let mut r = ProtoReader::new(&req);
        let mut app_id = 0u32;
        let mut ud = Vec::new();
        while let Some((num, val)) = r.next_field().unwrap() {
            match num {
                1 => app_id = val.as_u64().unwrap() as u32,
                2 => ud = val.as_bytes().unwrap().to_vec(),
                _ => {}
            }
        }
        assert_eq!(app_id, 2106840);
        assert_eq!(ud.as_slice(), b"0123456789abcdef");

        let fake_ticket = vec![0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x02, 0x03, 0x04];
        let mut resp = ProtoWriter::new();
        resp.write_uint32_always(1, 2106840);
        resp.write_int32_always(2, 1);
        resp.write_bytes(3, &fake_ticket);
        let (er, out_app, out_bytes) =
            decode_request_encrypted_app_ticket_resp(&resp.into_bytes()).unwrap();
        assert_eq!(er, 1);
        assert_eq!(out_app, 2106840);
        assert_eq!(out_bytes, fake_ticket);
    }
}

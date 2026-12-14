//! Valve text VDF/ACF parser and binary `appinfo.vdf` platform parser.

use std::collections::HashMap;
use std::fs;
use std::path::Path;

use serde::{Deserialize, Serialize};

#[derive(Clone, Debug)]
pub enum VdfValue {
    Str(String),
    Map(HashMap<String, VdfValue>),
}

impl VdfValue {
    pub fn as_map(&self) -> Option<&HashMap<String, VdfValue>> {
        match self {
            VdfValue::Map(m) => Some(m),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            VdfValue::Str(s) => Some(s.as_str()),
            _ => None,
        }
    }
}

/// Platform metadata extracted from Steam's binary `appinfo.vdf`.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AppInfoPlatform {
    pub oslist: String,
    pub osarch: String,
}

pub fn parse_vdf(text: &str) -> HashMap<String, VdfValue> {
    #[derive(Clone, Debug)]
    enum Tok {
        LBrace,
        RBrace,
        Str(String),
    }

    let bytes = text.strip_prefix('\u{feff}').unwrap_or(text).as_bytes();
    let mut toks = Vec::new();
    let mut i = 0usize;
    let n = bytes.len();
    while i < n {
        let c = bytes[i];
        if matches!(c, b' ' | b'\t' | b'\r' | b'\n') {
            i += 1;
        } else if c == b'/' && i + 1 < n && bytes[i + 1] == b'/' {
            while i < n && bytes[i] != b'\n' {
                i += 1;
            }
        } else if c == b'{' {
            toks.push(Tok::LBrace);
            i += 1;
        } else if c == b'}' {
            toks.push(Tok::RBrace);
            i += 1;
        } else if c == b'"' {
            i += 1;
            let mut buf = Vec::new();
            while i < n {
                let ch = bytes[i];
                if ch == b'\\' && i + 1 < n {
                    let nxt = bytes[i + 1];
                    buf.push(match nxt {
                        b'n' => b'\n',
                        b't' => b'\t',
                        b'r' => b'\r',
                        _ => nxt,
                    });
                    i += 2;
                } else if ch == b'"' {
                    i += 1;
                    break;
                } else {
                    buf.push(ch);
                    i += 1;
                }
            }
            toks.push(Tok::Str(String::from_utf8_lossy(&buf).into_owned()));
        } else {
            let j = i;
            while i < n && !matches!(bytes[i], b' ' | b'\t' | b'\r' | b'\n' | b'{' | b'}' | b'"') {
                i += 1;
            }
            toks.push(Tok::Str(String::from_utf8_lossy(&bytes[j..i]).into_owned()));
        }
    }

    fn parse_map(toks: &[Tok], pos: &mut usize) -> HashMap<String, VdfValue> {
        let mut out = HashMap::new();
        while *pos < toks.len() {
            match &toks[*pos] {
                Tok::RBrace => {
                    *pos += 1;
                    break;
                }
                Tok::Str(k) => {
                    let key = k.clone();
                    *pos += 1;
                    if *pos < toks.len() {
                        match &toks[*pos] {
                            Tok::LBrace => {
                                *pos += 1;
                                let m = parse_map(toks, pos);
                                out.insert(key, VdfValue::Map(m));
                            }
                            Tok::Str(v) => {
                                let val = v.clone();
                                *pos += 1;
                                out.insert(key, VdfValue::Str(val));
                            }
                            Tok::RBrace => {
                                out.insert(key, VdfValue::Str(String::new()));
                            }
                        }
                    }
                }
                Tok::LBrace => {
                    *pos += 1;
                }
            }
        }
        out
    }

    let mut pos = 0;
    parse_map(&toks, &mut pos)
}

/// Parses binary `appinfo.vdf` bytes (v27/v28/v29+) and returns `appid -> AppInfoPlatform`.
pub fn parse_appinfo_platforms_bytes(data: &[u8]) -> HashMap<String, AppInfoPlatform> {
    let mut out = HashMap::new();
    if data.len() < 16 {
        return out;
    }
    let magic = u32::from_le_bytes(data[0..4].try_into().unwrap());
    let ver = magic & 0xFF;
    let mut strings: Option<Vec<String>> = None;
    let (mut cur, limit, entry_hdr) = if ver >= 0x29 {
        let str_off_i64 = i64::from_le_bytes(data[8..16].try_into().unwrap());
        if str_off_i64 <= 16 {
            return out;
        }
        let str_off = str_off_i64 as usize;
        if str_off + 4 > data.len() {
            return out;
        }
        let str_cnt = u32::from_le_bytes(data[str_off..str_off + 4].try_into().unwrap()) as usize;
        let mut pos = str_off + 4;
        let mut pool = Vec::with_capacity(str_cnt.min(200_000));
        for _ in 0..str_cnt {
            if pos >= data.len() {
                break;
            }
            let z = data[pos..].iter().position(|&b| b == 0).unwrap_or(data.len() - pos);
            pool.push(String::from_utf8_lossy(&data[pos..pos + z]).into_owned());
            pos += z + 1;
        }
        strings = Some(pool);
        (16usize, str_off, 60usize)
    } else if ver == 0x28 {
        (8usize, data.len(), 60usize)
    } else if ver == 0x27 {
        (8usize, data.len(), 40usize)
    } else {
        return out;
    };

    fn walk_platform(
        buf: &[u8],
        mut off: usize,
        strings: Option<&[String]>,
        found: &mut AppInfoPlatform,
        depth: u8,
    ) -> usize {
        if depth > 6 {
            return buf.len();
        }
        let n = buf.len();
        while off < n {
            let t = buf[off];
            off += 1;
            if t == 0x08 {
                break;
            }
            let key = if let Some(pool) = strings {
                if off + 4 > n {
                    break;
                }
                let kidx = u32::from_le_bytes(buf[off..off + 4].try_into().unwrap()) as usize;
                off += 4;
                pool.get(kidx).map(|s| s.as_str()).unwrap_or("")
            } else {
                let z = buf[off..].iter().position(|&b| b == 0).unwrap_or(n - off);
                let s = std::str::from_utf8(&buf[off..off + z]).unwrap_or("");
                off = n.min(off + z + 1);
                s
            };
            match t {
                0x00 => {
                    off = walk_platform(buf, off, strings, found, depth + 1);
                }
                0x01 => {
                    let z = buf[off..].iter().position(|&b| b == 0).unwrap_or(n - off);
                    if key.eq_ignore_ascii_case("oslist") && found.oslist.is_empty() {
                        found.oslist = String::from_utf8_lossy(&buf[off..off + z]).into_owned();
                    } else if key.eq_ignore_ascii_case("osarch") && found.osarch.is_empty() {
                        found.osarch = String::from_utf8_lossy(&buf[off..off + z]).into_owned();
                    }
                    off = n.min(off + z + 1);
                }
                0x02 | 0x03 | 0x04 | 0x06 => {
                    off = n.min(off + 4);
                }
                0x07 | 0x0A => {
                    off = n.min(off + 8);
                }
                0x05 => {
                    let z = buf[off..].windows(2).position(|w| w == [0, 0]).unwrap_or(n - off);
                    off = n.min(off + z + 2);
                }
                _ => break,
            }
        }
        off
    }

    while cur + 8 <= limit {
        let appid = u32::from_le_bytes(data[cur..cur + 4].try_into().unwrap());
        let size = u32::from_le_bytes(data[cur + 4..cur + 8].try_into().unwrap()) as usize;
        if appid == 0 {
            break;
        }
        let body_start = cur + 8;
        let next_cur = body_start.saturating_add(size);
        if next_cur > limit || size < entry_hdr {
            break;
        }
        let mut info = AppInfoPlatform::default();
        walk_platform(
            &data[..next_cur],
            body_start + entry_hdr,
            strings.as_deref(),
            &mut info,
            0,
        );
        info.oslist = info.oslist.to_lowercase();
        info.osarch = info.osarch.to_lowercase();
        if !info.oslist.is_empty() || !info.osarch.is_empty() {
            out.insert(appid.to_string(), info);
        }
        cur = next_cur;
    }
    out
}

pub fn parse_appinfo_platforms(appinfo_path: &Path) -> HashMap<String, AppInfoPlatform> {
    let Ok(data) = fs::read(appinfo_path) else {
        return HashMap::new();
    };
    parse_appinfo_platforms_bytes(&data)
}

pub fn parse_appinfo_oslist(appinfo_path: &Path) -> HashMap<String, String> {
    parse_appinfo_platforms(appinfo_path)
        .into_iter()
        .filter(|(_, v)| !v.oslist.is_empty())
        .map(|(k, v)| (k, v.oslist))
        .collect()
}

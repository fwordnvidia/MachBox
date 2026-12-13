use std::collections::{BTreeSet, HashSet};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct UsbDevice {
    pub udid: String,
    pub connection_type: String,
    pub product_id: u64,
    pub device_id: u64,
    pub name: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct LanDevice {
    pub url: String,
    pub ip: String,
    pub device_name: String,
    pub app_version: String,
    pub release_channel: String,
    pub cert_loaded: bool,
    pub games_count: usize,
}

pub fn normalize_device_url(raw: &str) -> String {
    let mut s = raw.trim().trim_end_matches('/').to_string();
    if s.is_empty() {
        return String::new();
    }
    if !s.starts_with("http://") && !s.starts_with("https://") {
        s = format!("http://{s}");
    }
    if let Some(after_scheme) = s.strip_prefix("http://") {
        let host_part = after_scheme.split('/').next().unwrap_or("");
        if !host_part.contains(':') {
            s = format!("http://{host_part}:18420");
        }
    }
    s
}

pub fn url_encode_component(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            _ => out.push_str(&format!("%{:02X}", b)),
        }
    }
    out
}

pub fn discover_usb_devices() -> Vec<UsbDevice> {
    let plist_body = b"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\"><dict><key>MessageType</key><string>ListDevices</string><key>ClientVersionString</key><string>MachBox-Rust</string><key>ProgName</key><string>MachBoxDesktop</string></dict></plist>\n";
    let total_len = (16 + plist_body.len()) as u32;
    let mut packet = Vec::with_capacity(total_len as usize);
    packet.extend_from_slice(&total_len.to_le_bytes());
    packet.extend_from_slice(&1u32.to_le_bytes()); // protocol version = 1 (plist)
    packet.extend_from_slice(&8u32.to_le_bytes()); // msg type = 8 (PLIST)
    packet.extend_from_slice(&1u32.to_le_bytes()); // tag
    packet.extend_from_slice(plist_body);

    let mut stream: Option<Box<dyn ReadWrite>> = None;
    #[cfg(unix)]
    {
        if let Ok(us) = std::os::unix::net::UnixStream::connect("/var/run/usbmuxd") {
            let _ = us.set_read_timeout(Some(Duration::from_millis(800)));
            let _ = us.set_write_timeout(Some(Duration::from_millis(800)));
            stream = Some(Box::new(us));
        }
    }
    if stream.is_none() {
        if let Ok(ts) = TcpStream::connect_timeout(
            &SocketAddr::from(([127, 0, 0, 1], 27015)),
            Duration::from_millis(600),
        ) {
            let _ = ts.set_read_timeout(Some(Duration::from_millis(800)));
            let _ = ts.set_write_timeout(Some(Duration::from_millis(800)));
            stream = Some(Box::new(ts));
        }
    }

    let Some(mut io) = stream else {
        return Vec::new();
    };
    if io.write_all(&packet).is_err() || io.flush().is_err() {
        return Vec::new();
    }
    let mut hdr = [0u8; 16];
    if io.read_exact(&mut hdr).is_err() {
        return Vec::new();
    }
    let resp_len = u32::from_le_bytes(hdr[0..4].try_into().unwrap()) as usize;
    if resp_len <= 16 || resp_len > 2 * 1024 * 1024 {
        return Vec::new();
    }
    let mut payload = vec![0u8; resp_len - 16];
    if io.read_exact(&mut payload).is_err() {
        return Vec::new();
    }
    let Ok(val) = plist::Value::from_reader_xml(&payload[..]) else {
        return Vec::new();
    };
    let Some(arr) = val
        .as_dictionary()
        .and_then(|d| d.get("DeviceList"))
        .and_then(|v| v.as_array())
    else {
        return Vec::new();
    };

    let mut out = Vec::new();
    for item in arr {
        let Some(props) = item
            .as_dictionary()
            .and_then(|d| d.get("Properties"))
            .and_then(|v| v.as_dictionary())
        else {
            continue;
        };
        let udid = props
            .get("SerialNumber")
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_string();
        let conn = props
            .get("ConnectionType")
            .and_then(|v| v.as_string())
            .unwrap_or("USB")
            .to_string();
        let pid = props.get("ProductID").and_then(|v| v.as_unsigned_integer()).unwrap_or(0);
        let did = props.get("DeviceID").and_then(|v| v.as_unsigned_integer()).unwrap_or(0);
        if !udid.is_empty() {
            out.push(UsbDevice {
                udid: udid.clone(),
                connection_type: conn,
                product_id: pid,
                device_id: did,
                name: format!("iOS USB ({})", &udid[..udid.len().min(8)]),
            });
        }
    }
    out
}

trait ReadWrite: Read + Write {}
impl<T: Read + Write> ReadWrite for T {}

pub fn probe_device_status(raw_addr: &str, timeout_ms: u64) -> Result<serde_json::Value, String> {
    let base = normalize_device_url(raw_addr);
    if base.is_empty() {
        return Err("请先输入手机端 MachBox 显示的局域网地址".to_string());
    }
    let url = format!("{base}/api/status");
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_millis(timeout_ms))
        .build()
        .map_err(|e| e.to_string())?;
    let resp = client.get(&url).send().map_err(|e| {
        if e.is_timeout() {
            format!("连接超时，请确认手机与电脑在同一 Wi-Fi 且手机上已打开 MachBox（{base}）")
        } else {
            format!("无法连接到设备 {base}：{e}")
        }
    })?;
    if !resp.status().is_success() {
        return Err(format!("设备返回异常状态 HTTP {}", resp.status()));
    }
    let mut v: serde_json::Value = resp.json().map_err(|e| format!("解析设备状态失败: {e}"))?;
    if let Some(obj) = v.as_object_mut() {
        obj.entry("ok").or_insert(serde_json::Value::Bool(true));
        obj.insert("normalized_url".to_string(), serde_json::Value::String(base));
    }
    Ok(v)
}

pub fn discover_lan_devices(saved_addr: Option<&str>) -> Vec<LanDevice> {
    let mut targets: BTreeSet<String> = BTreeSet::new();
    let mut local_ips: HashSet<Ipv4Addr> = HashSet::new();

    if let Some(s) = saved_addr {
        let norm = normalize_device_url(s);
        if !norm.is_empty() {
            targets.insert(norm);
        }
    }

    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        for iface in ifaces {
            if iface.is_loopback() {
                continue;
            }
            if let IpAddr::V4(v4) = iface.ip() {
                let oct = v4.octets();
                if oct[0] == 169 && oct[1] == 254 {
                    continue;
                }
                local_ips.insert(v4);
                for last in 1u8..=254u8 {
                    let cand = Ipv4Addr::new(oct[0], oct[1], oct[2], last);
                    if !local_ips.contains(&cand) {
                        targets.insert(format!("http://{cand}:18420"));
                    }
                }
            }
        }
    }

    let queue = Arc::new(Mutex::new(targets.into_iter().collect::<Vec<String>>()));
    let found = Arc::new(Mutex::new(Vec::<LanDevice>::new()));
    let mut handles = Vec::new();
    let workers = 32;

    for _ in 0..workers {
        let q = queue.clone();
        let f = found.clone();
        handles.push(std::thread::spawn(move || {
            loop {
                let next_url = {
                    let Ok(mut guard) = q.lock() else {
                        break;
                    };
                    guard.pop()
                };
                let Some(base_url) = next_url else {
                    break;
                };
                let host_port = base_url.strip_prefix("http://").unwrap_or(&base_url);
                let Ok(sock_addr) = host_port.parse::<SocketAddr>() else {
                    continue;
                };
                if TcpStream::connect_timeout(&sock_addr, Duration::from_millis(220)).is_err() {
                    continue;
                }
                if let Ok(st) = probe_device_status(&base_url, 700) {
                    let ip = host_port.split(':').next().unwrap_or(host_port).to_string();
                    let dev = LanDevice {
                        url: base_url,
                        ip,
                        device_name: st
                            .get("device_name")
                            .or_else(|| st.get("device"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("iPhone / iPad")
                            .to_string(),
                        app_version: st
                            .get("app_version")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        release_channel: st
                            .get("release_channel")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        cert_loaded: st.get("cert_loaded").and_then(|v| v.as_bool()).unwrap_or(false),
                        games_count: st
                            .get("games")
                            .and_then(|v| v.as_array())
                            .map(|a| a.len())
                            .unwrap_or(0),
                    };
                    if let Ok(mut out) = f.lock() {
                        out.push(dev);
                    }
                }
            }
        }));
    }

    for h in handles {
        let _ = h.join();
    }
    let mut list = found.lock().map(|g| g.clone()).unwrap_or_default();
    list.sort_by(|a, b| a.ip.cmp(&b.ip));
    list.dedup_by(|a, b| a.url == b.url);
    list
}

struct ProgressReader<F: Fn(u64, u64) + Send + 'static> {
    file: File,
    sent: u64,
    total: u64,
    cb: F,
}

impl<F: Fn(u64, u64) + Send + 'static> Read for ProgressReader<F> {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        let n = self.file.read(buf)?;
        if n > 0 {
            self.sent += n as u64;
            (self.cb)(self.sent, self.total);
        }
        Ok(n)
    }
}

pub fn push_game_zip(
    addr: &str,
    zip_path: &Path,
    progress_cb: impl Fn(&str, &str, f32) + Send + Sync + Clone + 'static,
) -> Result<serde_json::Value, String> {
    let base = normalize_device_url(addr);
    if base.is_empty() {
        return Err("未指定手机设备地址".to_string());
    }
    let fname = zip_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("game.zip")
        .to_string();
    let total = fs::metadata(zip_path).map(|m| m.len()).unwrap_or(1);
    let file = File::open(zip_path).map_err(|e| format!("打开游戏压缩包失败: {e}"))?;
    let last_pct = Arc::new(Mutex::new(0u32));
    let reader = ProgressReader {
        file,
        sent: 0,
        total,
        cb: {
            let fn_cb = progress_cb.clone();
            let lp = last_pct.clone();
            move |sent, tot| {
                let pct = ((sent as f64 / tot.max(1) as f64) * 100.0) as u32;
                let mut g = lp.lock().unwrap();
                if pct >= *g + 2 || sent == tot {
                    *g = pct;
                    let mb_s = sent as f32 / 1048576.0;
                    let mb_t = tot as f32 / 1048576.0;
                    fn_cb(
                        "push",
                        &format!("正在推送到手机 ({mb_s:.1} / {mb_t:.1} MB, {pct}%)..."),
                        0.85 + 0.14 * (sent as f32 / tot.max(1) as f32),
                    );
                }
            }
        },
    };

    let url = format!("{base}/api/import/game?filename={}", url_encode_component(&fname));
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(1800))
        .build()
        .map_err(|e| e.to_string())?;
    let body = reqwest::blocking::Body::sized(reader, total);
    let resp = client
        .post(&url)
        .header("Content-Type", "application/octet-stream")
        .header("X-Filename", url_encode_component(&fname))
        .body(body)
        .send()
        .map_err(|e| format!("推送到手机失败: {e}"))?;
    let status = resp.status();
    let val: serde_json::Value = resp
        .json()
        .unwrap_or_else(|_| serde_json::json!({ "ok": status.is_success() }));
    if !status.is_success() || !val.get("ok").and_then(|v| v.as_bool()).unwrap_or(true) {
        let msg = val.get("error").and_then(|v| v.as_str()).unwrap_or("设备接收失败");
        return Err(msg.to_string());
    }
    Ok(val)
}

pub fn push_p12(addr: &str, p12_path: &Path, password: &str) -> Result<serde_json::Value, String> {
    let base = normalize_device_url(addr);
    if base.is_empty() {
        return Err("请先填写或扫描连接手机设备".to_string());
    }
    let data = fs::read(p12_path).map_err(|e| format!("读取 .p12 证书失败: {e}"))?;
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
        .map_err(|e| e.to_string())?;
    let resp = client
        .post(format!("{base}/api/import/p12"))
        .header("Content-Type", "application/octet-stream")
        .header("X-P12-Password", password)
        .body(data)
        .send()
        .map_err(|e| format!("推送 .p12 证书失败: {e}"))?;
    resp.json::<serde_json::Value>()
        .map_err(|e| format!("解析设备响应失败: {e}"))
}

pub fn set_device_config(addr: &str, body: &serde_json::Value) -> Result<serde_json::Value, String> {
    let base = normalize_device_url(addr);
    if base.is_empty() {
        return Err("请先连接手机设备".to_string());
    }
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()
        .map_err(|e| e.to_string())?;
    let resp = client
        .post(format!("{base}/api/config"))
        .json(body)
        .send()
        .map_err(|e| format!("下发配置失败: {e}"))?;
    resp.json::<serde_json::Value>()
        .map_err(|e| format!("解析设备响应失败: {e}"))
}

pub fn list_ios_saves(addr: &str) -> Result<serde_json::Value, String> {
    let base = normalize_device_url(addr);
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(8))
        .build()
        .map_err(|e| e.to_string())?;
    client
        .get(format!("{base}/api/saves/list"))
        .send()
        .map_err(|e| e.to_string())?
        .json::<serde_json::Value>()
        .map_err(|e| e.to_string())
}

pub fn pull_ios_save(addr: &str, game_id: &str, save_rel: &str) -> Result<(Vec<u8>, bool), String> {
    let base = normalize_device_url(addr);
    let url = format!(
        "{base}/api/saves/pull?game_id={}&save_rel={}",
        url_encode_component(game_id),
        url_encode_component(save_rel)
    );
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(45))
        .build()
        .map_err(|e| e.to_string())?;
    let resp = client.get(url).send().map_err(|e| format!("拉取手机存档失败: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("手机端未找到可拉取的存档 (HTTP {})", resp.status()));
    }
    let clean_exit = resp
        .headers()
        .get("X-MachBox-Clean-Exit")
        .and_then(|v| v.to_str().ok())
        .map(|s| s != "0" && !s.eq_ignore_ascii_case("false"))
        .unwrap_or(true);
    let bytes = resp.bytes().map_err(|e| e.to_string())?.to_vec();
    Ok((bytes, clean_exit))
}

pub fn push_ios_save(addr: &str, game_id: &str, save_rel: &str, zip_bytes: Vec<u8>) -> Result<serde_json::Value, String> {
    let base = normalize_device_url(addr);
    let url = format!(
        "{base}/api/saves/push?game_id={}&save_rel={}",
        url_encode_component(game_id),
        url_encode_component(save_rel)
    );
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(60))
        .build()
        .map_err(|e| e.to_string())?;
    let resp = client
        .post(url)
        .header("Content-Type", "application/octet-stream")
        .body(zip_bytes)
        .send()
        .map_err(|e| format!("推送存档到手机失败: {e}"))?;
    resp.json::<serde_json::Value>().map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_urls_for_beginners() {
        assert_eq!(normalize_device_url("192.168.1.12"), "http://192.168.1.12:18420");
        assert_eq!(normalize_device_url("192.168.1.12:18420/"), "http://192.168.1.12:18420");
        assert_eq!(normalize_device_url(" http://192.168.1.12:18421/ "), "http://192.168.1.12:18421");
        assert_eq!(normalize_device_url(""), "");
    }
}

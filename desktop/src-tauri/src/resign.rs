use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::device;
use crate::paths::home_dir;

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ResignConfig {
    pub enabled: bool,
    pub trigger_usb: bool,
    pub trigger_lan: bool,
    pub renew_threshold_hours: f64,
    pub backend: String,
    pub profile_path: String,
    pub p12_path: String,
    pub bundle_id: String,
    pub team_id: String,
    pub identity: String,
    pub udid: String,
    pub ipa_path: String,
    pub iphone_mode: bool,
    pub last_renew_at: u64,
    #[serde(default)]
    pub last_prompt_at: u64,
    pub last_status: String,
}

impl Default for ResignConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            trigger_usb: true,
            trigger_lan: true,
            renew_threshold_hours: 48.0,
            backend: "auto".to_string(),
            profile_path: String::new(),
            p12_path: String::new(),
            bundle_id: String::new(),
            team_id: String::new(),
            identity: String::new(),
            udid: String::new(),
            ipa_path: String::new(),
            iphone_mode: false,
            last_renew_at: 0,
            last_prompt_at: 0,
            last_status: "idle".to_string(),
        }
    }
}

pub fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn config_path() -> PathBuf {
    let dir = home_dir().join(".maccontainer");
    let _ = fs::create_dir_all(&dir);
    dir.join("resign_config.json")
}

pub fn load_resign_config() -> ResignConfig {
    let p = config_path();
    let Ok(raw) = fs::read_to_string(p) else {
        return ResignConfig::default();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

pub fn save_resign_config(cfg: &ResignConfig) -> Result<ResignConfig, String> {
    let p = config_path();
    let json = serde_json::to_string_pretty(cfg).map_err(|e| e.to_string())?;
    fs::write(p, json).map_err(|e| e.to_string())?;
    Ok(cfg.clone())
}

pub fn find_sideloadly() -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        for p in [
            PathBuf::from("/Applications/Sideloadly.app"),
            home_dir().join("Applications/Sideloadly.app"),
        ] {
            if p.exists() {
                return Some(p);
            }
        }
    }
    #[cfg(windows)]
    {
        for env_k in ["LOCALAPPDATA", "ProgramFiles", "ProgramFiles(x86)"] {
            if let Ok(base) = std::env::var(env_k) {
                for exe in ["Sideloadly.exe", "sideloadly.exe"] {
                    let cand = PathBuf::from(&base).join("Sideloadly").join(exe);
                    if cand.is_file() {
                        return Some(cand);
                    }
                }
            }
        }
    }
    None
}

pub fn auto_detect_local_ipa(iphone_mode: bool) -> String {
    let dl = crate::paths::machbox_updates_dir();
    if dl.is_dir() {
        if let Ok(rd) = fs::read_dir(&dl) {
            let mut cands: Vec<_> = rd
                .flatten()
                .map(|e| e.path())
                .filter(|p| {
                    p.is_file()
                        && p.extension()
                            .and_then(|s| s.to_str())
                            .map(|s| s.eq_ignore_ascii_case("ipa"))
                            .unwrap_or(false)
                })
                .collect();
            cands.sort_by(|a, b| b.file_name().cmp(&a.file_name()));
            for p in &cands {
                let low = p.to_string_lossy().to_lowercase();
                if iphone_mode == low.contains("iphone") {
                    return p.to_string_lossy().into_owned();
                }
            }
            if let Some(first) = cands.first() {
                return first.to_string_lossy().into_owned();
            }
        }
    }
    String::new()
}

pub fn inspect_mobileprovision(path: &str, now_ts: Option<u64>) -> Value {
    let p = Path::new(path);
    if path.trim().is_empty() || !p.is_file() {
        return serde_json::json!({ "ok": false, "path": path, "error": "Profile file not found" });
    }
    let Ok(raw) = fs::read(p) else {
        return serde_json::json!({ "ok": false, "path": path, "error": "Failed to read profile" });
    };
    let start = raw
        .windows(5)
        .position(|w| w == b"<?xml")
        .or_else(|| raw.windows(6).position(|w| w == b"<plist"));
    let end = raw.windows(8).position(|w| w == b"</plist>");
    let (Some(s), Some(e)) = (start, end) else {
        return serde_json::json!({ "ok": false, "path": path, "error": "Invalid .mobileprovision payload" });
    };
    if e < s {
        return serde_json::json!({ "ok": false, "path": path, "error": "Malformed .mobileprovision payload" });
    }
    let xml = &raw[s..e + 8];
    let Ok(val) = plist::Value::from_reader_xml(xml) else {
        return serde_json::json!({ "ok": false, "path": path, "error": "Plist parse error" });
    };
    let Some(d) = val.as_dictionary() else {
        return serde_json::json!({ "ok": false, "path": path, "error": "Root plist is not dict" });
    };

    let to_secs = |v: Option<&plist::Value>| -> u64 {
        v.and_then(|x| x.as_date())
            .and_then(|dt| SystemTime::from(dt).duration_since(UNIX_EPOCH).ok())
            .map(|dur| dur.as_secs())
            .unwrap_or(0)
    };
    let c_ts = to_secs(d.get("CreationDate"));
    let e_ts = to_secs(d.get("ExpirationDate"));
    let now = now_ts.unwrap_or_else(now_unix_secs);

    let total_days = if c_ts > 0 && e_ts > c_ts {
        (((e_ts - c_ts) as f64 / 86400.0) * 100.0).round() / 100.0
    } else {
        0.0
    };
    let hours_rem = if e_ts > 0 {
        let diff = (e_ts as f64) - (now as f64);
        ((diff / 3600.0) * 100.0).round() / 100.0
    } else {
        0.0
    };
    let expired = e_ts > 0 && now >= e_ts;
    let is_free = total_days > 0.0 && total_days <= 14.0;

    let ents = d.get("Entitlements").and_then(|v| v.as_dictionary());
    let team_id = d
        .get("TeamIdentifier")
        .and_then(|v| v.as_array())
        .and_then(|a| a.first())
        .and_then(|v| v.as_string())
        .or_else(|| {
            ents.and_then(|ed| ed.get("com.apple.developer.team-identifier"))
                .and_then(|v| v.as_string())
        })
        .unwrap_or("")
        .to_string();
    let has_iml = ents
        .and_then(|ed| ed.get("com.apple.developer.kernel.increased-memory-limit"))
        .and_then(|v| v.as_boolean())
        .unwrap_or(false);
    let has_eva = ents
        .and_then(|ed| ed.get("com.apple.developer.kernel.extended-virtual-addressing"))
        .and_then(|v| v.as_boolean())
        .unwrap_or(false);
    let app_id = ents
        .and_then(|ed| ed.get("application-identifier"))
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();

    serde_json::json!({
        "ok": true,
        "path": path,
        "name": d.get("Name").and_then(|v| v.as_string()).unwrap_or(""),
        "uuid": d.get("UUID").and_then(|v| v.as_string()).unwrap_or(""),
        "team_id": team_id,
        "team_name": d.get("TeamName").and_then(|v| v.as_string()).unwrap_or(""),
        "app_id": app_id,
        "expiration_ts": e_ts,
        "total_days": total_days,
        "hours_remaining": hours_rem,
        "expired": expired,
        "is_free_account": is_free,
        "has_iml": has_iml,
        "has_eva": has_eva,
        "device_count": d.get("ProvisionedDevices").and_then(|v| v.as_array()).map(|a| a.len()).unwrap_or(0),
    })
}

pub fn evaluate_resign_due(
    cfg: &ResignConfig,
    profile_info: &Value,
    usb_connected: bool,
    lan_reachable: bool,
    now_ts: Option<u64>,
) -> Value {
    if !cfg.enabled {
        return serde_json::json!({ "due": false, "urgency": "disabled", "trigger": "", "hours_remaining": null });
    }
    let now = now_ts.unwrap_or_else(now_unix_secs);
    let mut hours_rem: Option<f64> = None;
    let mut expired = false;
    if profile_info.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
        hours_rem = profile_info.get("hours_remaining").and_then(|v| v.as_f64());
        expired = profile_info.get("expired").and_then(|v| v.as_bool()).unwrap_or(false);
    } else if cfg.last_renew_at > 0 {
        let elapsed_h = (now.saturating_sub(cfg.last_renew_at)) as f64 / 3600.0;
        let rem = (((168.0 - elapsed_h) * 100.0).round()) / 100.0;
        hours_rem = Some(rem);
        expired = rem <= 0.0;
    }

    let threshold = cfg.renew_threshold_hours.max(1.0);
    let due_time = expired || hours_rem.map(|h| h <= threshold).unwrap_or(false);
    let urgency = if expired {
        "expired"
    } else if due_time {
        "soon"
    } else {
        "ok"
    };
    if !due_time {
        return serde_json::json!({ "due": false, "urgency": urgency, "trigger": "", "hours_remaining": hours_rem });
    }
    let trigger = if usb_connected && cfg.trigger_usb {
        "usb"
    } else if lan_reachable && cfg.trigger_lan {
        "lan"
    } else {
        ""
    };
    let mut due = !trigger.is_empty();
    if due && cfg.last_prompt_at > 0 && now.saturating_sub(cfg.last_prompt_at) < 4 * 3600 {
        due = false;
    }
    serde_json::json!({ "due": due, "urgency": urgency, "trigger": trigger, "hours_remaining": hours_rem })
}

pub fn launch_sideloadly(ipa_path: &str) -> Value {
    let Some(sl) = find_sideloadly() else {
        return serde_json::json!({
            "ok": false,
            "error": "未检测到 Sideloadly，点击打开官网下载安装。",
            "install_url": "https://sideloadly.io/"
        });
    };
    #[cfg(target_os = "macos")]
    let res = if !ipa_path.trim().is_empty() && Path::new(ipa_path.trim()).is_file() {
        Command::new("open").args(["-a"]).arg(&sl).arg(ipa_path.trim()).spawn()
    } else {
        Command::new("open").args(["-a"]).arg(&sl).spawn()
    };
    #[cfg(windows)]
    let res = if !ipa_path.trim().is_empty() && Path::new(ipa_path.trim()).is_file() {
        Command::new(&sl).arg(ipa_path.trim()).spawn()
    } else {
        Command::new(&sl).spawn()
    };
    #[cfg(all(not(target_os = "macos"), not(windows)))]
    let res = Command::new(&sl).spawn();

    match res {
        Ok(_) => serde_json::json!({ "ok": true, "launched": sl.to_string_lossy() }),
        Err(e) => serde_json::json!({ "ok": false, "error": format!("启动 Sideloadly 失败: {e}") }),
    }
}

pub fn run_resign_tick(ipad_addr: &str, force: bool) -> Value {
    let mut cfg = load_resign_config();
    if cfg.ipa_path.is_empty() {
        cfg.ipa_path = auto_detect_local_ipa(cfg.iphone_mode);
    }
    let usb_devs = device::discover_usb_devices();
    let lan_ok = !ipad_addr.trim().is_empty() && device::probe_device_status(ipad_addr, 1200).is_ok();
    let prof = inspect_mobileprovision(&cfg.profile_path, None);
    let eval = evaluate_resign_due(&cfg, &prof, !usb_devs.is_empty(), lan_ok, None);
    let due = eval.get("due").and_then(|v| v.as_bool()).unwrap_or(false);

    if !force && !due {
        return serde_json::json!({
            "ok": true,
            "acted": false,
            "reason": "签名仍在有效窗口内，或设备暂未触发 USB/LAN 条件。",
            "eval": eval
        });
    }

    if !cfg.p12_path.trim().is_empty() && Path::new(cfg.p12_path.trim()).is_file() && lan_ok {
        match device::push_p12(ipad_addr, Path::new(cfg.p12_path.trim()), "") {
            Ok(r) if r.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) => {
                cfg.last_renew_at = now_unix_secs();
                cfg.last_status = "ok".to_string();
                let _ = save_resign_config(&cfg);
                return serde_json::json!({ "ok": true, "acted": true, "backend": "lan_p12", "message": "已通过局域网同步最新 .p12 证书到设备 ✓" });
            }
            Err(e) => {
                cfg.last_status = e.clone();
                let _ = save_resign_config(&cfg);
                return serde_json::json!({ "ok": false, "acted": true, "backend": "lan_p12", "error": e });
            }
            _ => {}
        }
    }

    let sl = launch_sideloadly(&cfg.ipa_path);
    if sl.get("ok").and_then(|v| v.as_bool()).unwrap_or(false) {
        cfg.last_prompt_at = now_unix_secs();
        cfg.last_status = "sideloadly_launched".to_string();
        let _ = save_resign_config(&cfg);
        return serde_json::json!({
            "ok": true,
            "acted": true,
            "backend": "sideloadly",
            "message": "已拉起 Sideloadly，点击 Start 即可完成 7 天免费签名续期"
        });
    }
    sl
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_cms_wrapped_mobileprovision() {
        let tmp = std::env::temp_dir().join(format!("mb_prov_{}.mobileprovision", uuid::Uuid::new_v4()));
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Name</key><string>TestProfile</string>
  <key>UUID</key><string>1111-2222</string>
  <key>TeamIdentifier</key><array><string>TEAM9999</string></array>
  <key>Entitlements</key>
  <dict>
    <key>application-identifier</key><string>TEAM9999.com.test.app</string>
    <key>com.apple.developer.kernel.increased-memory-limit</key><true/>
  </dict>
</dict>
</plist>"#;
        let mut blob = b"\x30\x82\x01\x00FAKECMS".to_vec();
        blob.extend_from_slice(xml.as_bytes());
        blob.extend_from_slice(b"\x00\x00SIG");
        fs::write(&tmp, blob).unwrap();
        let info = inspect_mobileprovision(&tmp.to_string_lossy(), None);
        assert_eq!(info["ok"], true);
        assert_eq!(info["team_id"], "TEAM9999");
        assert_eq!(info["has_iml"], true);
        let _ = fs::remove_file(&tmp);
    }
}

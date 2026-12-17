use std::cmp::Ordering;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::paths::{machbox_data_dir, machbox_updates_dir, ResourceLocator};
use crate::resign;

pub const GITHUB_REPO: &str = "fwordnvidia/MachBox";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct UpdateConfig {
    pub channel: String,
    pub auto_check: bool,
    pub last_check_ts: u64,
    pub skipped_version: String,
}

impl UpdateConfig {
    pub fn default_for(version: &str) -> Self {
        Self {
            channel: if version.contains('-') {
                "beta".to_string()
            } else {
                "stable".to_string()
            },
            auto_check: true,
            last_check_ts: 0,
            skipped_version: String::new(),
        }
    }
}

fn config_path() -> PathBuf {
    machbox_data_dir().join("update_config.json")
}

pub fn load_update_config(current_ver: &str) -> UpdateConfig {
    let p = config_path();
    let Ok(raw) = fs::read_to_string(p) else {
        return UpdateConfig::default_for(current_ver);
    };
    let mut cfg: UpdateConfig = serde_json::from_str(&raw).unwrap_or_else(|_| UpdateConfig::default_for(current_ver));
    if cfg.channel != "stable" && cfg.channel != "beta" {
        cfg.channel = "stable".to_string();
    }
    cfg
}

pub fn save_update_config(channel: Option<&str>, auto_check: Option<bool>, current_ver: &str) -> Result<UpdateConfig, String> {
    let mut cfg = load_update_config(current_ver);
    if let Some(ch) = channel {
        if ch == "stable" || ch == "beta" {
            cfg.channel = ch.to_string();
        }
    }
    if let Some(ac) = auto_check {
        cfg.auto_check = ac;
    }
    let json = serde_json::to_string_pretty(&cfg).map_err(|e| e.to_string())?;
    fs::write(config_path(), json).map_err(|e| e.to_string())?;
    Ok(cfg)
}

#[derive(Clone, Debug, Eq, PartialEq)]
struct ParsedVer {
    core: (u64, u64, u64),
    is_stable: bool,
    pre_tokens: Vec<(u8, u64, String)>,
}

impl Ord for ParsedVer {
    fn cmp(&self, other: &Self) -> Ordering {
        self.core
            .cmp(&other.core)
            .then_with(|| self.is_stable.cmp(&other.is_stable))
            .then_with(|| self.pre_tokens.cmp(&other.pre_tokens))
    }
}

impl PartialOrd for ParsedVer {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

fn parse_version(raw: &str) -> ParsedVer {
    let trimmed = raw.trim().trim_start_matches(['v', 'V']);
    let main_part = trimmed.split('+').next().unwrap_or(trimmed);
    let mut split = main_part.splitn(2, '-');
    let core_s = split.next().unwrap_or("0");
    let pre_s = split.next();
    let nums: Vec<u64> = core_s
        .split('.')
        .filter_map(|p| p.parse::<u64>().ok())
        .collect();
    let core = (
        nums.first().copied().unwrap_or(0),
        nums.get(1).copied().unwrap_or(0),
        nums.get(2).copied().unwrap_or(0),
    );
    let Some(pre) = pre_s else {
        return ParsedVer {
            core,
            is_stable: true,
            pre_tokens: Vec::new(),
        };
    };
    let tokens = pre
        .split('.')
        .map(|tok| {
            if let Ok(n) = tok.parse::<u64>() {
                (0u8, n, String::new())
            } else {
                (1u8, 0u64, tok.to_lowercase())
            }
        })
        .collect();
    ParsedVer {
        core,
        is_stable: false,
        pre_tokens: tokens,
    }
}

pub fn is_newer(candidate: &str, current: &str) -> bool {
    parse_version(candidate) > parse_version(current)
}

fn is_prerelease(rel: &Value) -> bool {
    if rel.get("prerelease").and_then(|v| v.as_bool()).unwrap_or(false) {
        return true;
    }
    let tag = rel.get("tag_name").and_then(|v| v.as_str()).unwrap_or("").to_lowercase();
    tag.contains("-alpha") || tag.contains("-beta") || tag.contains("-rc") || tag.contains("-preview")
}

fn extract_release_assets(
    rel: &Value,
) -> (Option<Value>, Option<Value>, Option<Value>, Option<Value>, Option<Value>) {
    let mut ipad_ipa: Option<Value> = None;
    let mut iphone_ipa: Option<Value> = None;
    let mut universal_ipa: Option<Value> = None;
    let mut macos_dmg: Option<Value> = None;
    let mut win_inst: Option<Value> = None;

    if let Some(assets) = rel.get("assets").and_then(|v| v.as_array()) {
        for a in assets {
            let name = a.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let dl_url = a.get("browser_download_url").and_then(|v| v.as_str()).unwrap_or("");
            let size = a.get("size").and_then(|v| v.as_u64()).unwrap_or(0);
            if name.is_empty() || dl_url.is_empty() {
                continue;
            }
            let item = serde_json::json!({ "name": name, "url": dl_url, "size": size });
            let low = name.to_lowercase();
            if low.ends_with(".ipa") {
                if low.contains("ipad") && ipad_ipa.is_none() {
                    ipad_ipa = Some(item);
                } else if low.contains("iphone") && iphone_ipa.is_none() {
                    iphone_ipa = Some(item);
                } else if !low.contains("ipad") && !low.contains("iphone") {
                    let cur_is_universal = universal_ipa
                        .as_ref()
                        .and_then(|v| v.get("name").and_then(|n| n.as_str()))
                        .map(|n| n.to_lowercase().contains("universal"))
                        .unwrap_or(false);
                    if universal_ipa.is_none() || (low.contains("universal") && !cur_is_universal) {
                        universal_ipa = Some(item);
                    }
                }
            } else if low.ends_with(".dmg") && macos_dmg.is_none() {
                macos_dmg = Some(item);
            } else if (low.ends_with(".exe") || low.ends_with(".msi")) && win_inst.is_none() {
                win_inst = Some(item);
            }
        }
    }

    if ipad_ipa.is_none() {
        ipad_ipa = universal_ipa.clone();
    }
    if iphone_ipa.is_none() {
        iphone_ipa = universal_ipa.clone();
    }

    (ipad_ipa, iphone_ipa, universal_ipa, macos_dmg, win_inst)
}

pub fn check_updates(channel_override: Option<&str>, locator: &ResourceLocator) -> Value {
    let cur_ver = locator.read_version();
    let mut cfg = load_update_config(&cur_ver);
    let ch = match channel_override {
        Some("beta") => "beta".to_string(),
        Some("stable") => "stable".to_string(),
        _ => cfg.channel.clone(),
    };

    let client = match reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(15))
        .user_agent(format!("MachBox-Desktop/{}", env!("CARGO_PKG_VERSION")))
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            return serde_json::json!({ "ok": false, "current_version": cur_ver, "channel": ch, "error": e.to_string() });
        }
    };

    let url = format!("https://api.github.com/repos/{GITHUB_REPO}/releases?per_page=20");
    let releases: Vec<Value> = match client.get(url).send().and_then(|r| r.json()) {
        Ok(v) => v,
        Err(e) => {
            return serde_json::json!({ "ok": false, "current_version": cur_ver, "channel": ch, "error": format!("检查更新失败: {e}") });
        }
    };

    let chosen = releases
        .into_iter()
        .filter(|rel| {
            let draft = rel.get("draft").and_then(|v| v.as_bool()).unwrap_or(false);
            let tag = rel.get("tag_name").and_then(|v| v.as_str()).unwrap_or("");
            !draft && !tag.is_empty() && !(ch == "stable" && is_prerelease(rel))
        })
        .max_by_key(|rel| parse_version(rel.get("tag_name").and_then(|v| v.as_str()).unwrap_or("")));

    let Some(rel) = chosen else {
        return serde_json::json!({
            "ok": true,
            "current_version": cur_ver,
            "channel": ch,
            "update_available": false,
            "latest_tag": "",
            "error": "暂无该通道的已发布版本"
        });
    };

    cfg.last_check_ts = resign::now_unix_secs();
    let _ = fs::write(config_path(), serde_json::to_string_pretty(&cfg).unwrap_or_default());

    let latest_tag = rel.get("tag_name").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let (ipad_ipa, iphone_ipa, universal_ipa, macos_dmg, win_inst) = extract_release_assets(&rel);

    let rec_desktop = if cfg!(windows) {
        win_inst.clone()
    } else if cfg!(target_os = "macos") {
        macos_dmg.clone()
    } else {
        None
    };

    serde_json::json!({
        "ok": true,
        "current_version": cur_ver,
        "channel": ch,
        "latest_tag": latest_tag,
        "is_prerelease": is_prerelease(&rel),
        "update_available": is_newer(&latest_tag, &cur_ver),
        "html_url": rel.get("html_url").and_then(|v| v.as_str()).unwrap_or(""),
        "notes": rel.get("body").and_then(|v| v.as_str()).unwrap_or(""),
        "recommended_desktop_asset": rec_desktop,
        "ios_assets": {
            "ipad_ipa": ipad_ipa,
            "iphone_ipa": iphone_ipa,
            "universal_ipa": universal_ipa,
        }
    })
}

pub fn download_asset(url: &str, filename: &str, progress_cb: &dyn Fn(&str, &str, f32)) -> Result<Value, String> {
    if !(url.starts_with("https://") || url.starts_with("http://")) {
        return Err("无效的下载地址".to_string());
    }
    let clean_name = PathBuf::from(filename)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("machbox-update.bin")
        .to_string();
    let dst = machbox_updates_dir().join(&clean_name);
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(600))
        .user_agent(format!("MachBox-Desktop/{}", env!("CARGO_PKG_VERSION")))
        .build()
        .map_err(|e| e.to_string())?;
    let mut resp = client.get(url).send().map_err(|e| format!("下载失败: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("下载失败 (HTTP {})", resp.status()));
    }
    let total = resp.content_length().unwrap_or(0);
    let mut f = File::create(&dst).map_err(|e| e.to_string())?;
    let mut buf = [0u8; 65536];
    let mut got = 0u64;
    let mut last_pct = 0u32;
    loop {
        let n = resp.read(&mut buf).map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        f.write_all(&buf[..n]).map_err(|e| e.to_string())?;
        got += n as u64;
        if total > 0 {
            let pct = ((got as f64 / total as f64) * 100.0) as u32;
            if pct >= last_pct + 2 || got == total {
                last_pct = pct;
                progress_cb(
                    "download",
                    &format!("正在下载 {clean_name} ({pct}%)..."),
                    (got as f32 / total as f32).min(0.98),
                );
            }
        }
    }

    if clean_name.to_lowercase().ends_with(".ipa") {
        let mut rcfg = resign::load_resign_config();
        rcfg.ipa_path = dst.to_string_lossy().into_owned();
        if clean_name.to_lowercase().contains("iphone") {
            rcfg.iphone_mode = true;
        }
        let _ = resign::save_resign_config(&rcfg);
    }

    Ok(serde_json::json!({
        "ok": true,
        "path": dst.to_string_lossy(),
        "filename": clean_name,
        "size": got
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn semver_ordering_prefers_stable_over_beta() {
        assert!(is_newer("v0.3.0", "v0.3.0-beta.3"));
        assert!(is_newer("v0.3.0-beta.4", "v0.3.0-beta.3"));
        assert!(!is_newer("v0.3.0-beta.3", "0.3.0"));
    }

    #[test]
    fn extract_release_assets_supports_universal_ipa_and_distinct_per_device_ipas() {
        let universal_rel = serde_json::json!({
            "assets": [
                {
                    "name": "MachBox-v0.4.0-universal-unsigned.ipa",
                    "browser_download_url": "https://example.invalid/MachBox-v0.4.0-universal-unsigned.ipa",
                    "size": 198521056
                },
                {
                    "name": "MachBox.Desktop_0.4.0_aarch64.dmg",
                    "browser_download_url": "https://example.invalid/MachBox.dmg",
                    "size": 123456
                }
            ]
        });
        let (ipad, iphone, universal, dmg, win) = extract_release_assets(&universal_rel);
        assert_eq!(
            universal.as_ref().and_then(|v| v["name"].as_str()),
            Some("MachBox-v0.4.0-universal-unsigned.ipa")
        );
        assert_eq!(
            ipad.as_ref().and_then(|v| v["name"].as_str()),
            Some("MachBox-v0.4.0-universal-unsigned.ipa")
        );
        assert_eq!(
            iphone.as_ref().and_then(|v| v["name"].as_str()),
            Some("MachBox-v0.4.0-universal-unsigned.ipa")
        );
        assert_eq!(
            dmg.as_ref().and_then(|v| v["name"].as_str()),
            Some("MachBox.Desktop_0.4.0_aarch64.dmg")
        );
        assert!(win.is_none());

        let split_rel = serde_json::json!({
            "assets": [
                { "name": "MachBox-iPad.ipa", "browser_download_url": "https://example.invalid/ipad.ipa", "size": 100 },
                { "name": "MachBox-iPhone.ipa", "browser_download_url": "https://example.invalid/iphone.ipa", "size": 90 }
            ]
        });
        let (s_ipad, s_iphone, s_univ, _, _) = extract_release_assets(&split_rel);
        assert_eq!(s_ipad.as_ref().and_then(|v| v["name"].as_str()), Some("MachBox-iPad.ipa"));
        assert_eq!(s_iphone.as_ref().and_then(|v| v["name"].as_str()), Some("MachBox-iPhone.ipa"));
        assert!(s_univ.is_none());
    }
}

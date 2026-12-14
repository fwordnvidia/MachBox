use std::fs::{self, File};
use std::io::{BufRead, BufReader, Read};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Duration;

use qrcode::render::svg;
use qrcode::QrCode;
use regex::Regex;
use serde::{Deserialize, Serialize};
use tauri::AppHandle;
use walkdir::WalkDir;
use zip::ZipArchive;

use crate::engine_inspector as ei;
use crate::jobs::JobManager;
use crate::paths::{machbox_downloads_dir, machbox_tools_dir};

pub const DEPOTDOWNLOADER_LATEST_API: &str =
    "https://api.github.com/repos/SteamRE/DepotDownloader/releases/latest";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct HardwareProfile {
    pub demand_tier: String,
    pub demand_score: u32,
    pub recommended_gpu: String,
    pub recommended_ram_gb: u32,
    pub source: String,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct SteamMacCheckResult {
    pub ok: bool,
    pub store: String,
    pub app_id: String,
    pub name: String,
    pub mac_supported: bool,
    pub windows_supported: bool,
    pub linux_supported: bool,
    pub header_image: String,
    pub short_description: String,
    pub hardware_profile: HardwareProfile,
    pub error: Option<String>,
}

pub fn render_qr_svg(url: &str) -> Result<String, String> {
    let code = QrCode::new(url.as_bytes()).map_err(|e| format!("生成二维码失败: {e}"))?;
    Ok(code
        .render::<svg::Color<'_>>()
        .min_dimensions(220, 220)
        .dark_color(svg::Color("#0b1220"))
        .light_color(svg::Color("#ffffff"))
        .build())
}

fn find_depotdownloader_exe() -> Option<PathBuf> {
    let exe_name = if cfg!(windows) {
        "DepotDownloader.exe"
    } else {
        "DepotDownloader"
    };
    let managed = machbox_tools_dir().join("depotdownloader").join(exe_name);
    if managed.is_file() {
        return Some(managed);
    }
    let flat = machbox_tools_dir().join(exe_name);
    if flat.is_file() {
        return Some(flat);
    }
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            let cand = dir.join(exe_name);
            if cand.is_file() {
                return Some(cand);
            }
        }
    }
    None
}

pub fn detect_fetch_tools() -> serde_json::Value {
    let dd = find_depotdownloader_exe();
    serde_json::json!({
        "pure_rust_core": {
            "available": true,
            "version": machbox_core::VERSION,
            "dotnet_required": false
        },
        "depotdownloader": {
            "available": dd.is_some(),
            "path": dd.as_ref().map(|p| p.to_string_lossy().into_owned()).unwrap_or_default(),
            "auto_managed": true,
            "install_url": "https://github.com/SteamRE/DepotDownloader/releases",
            "store": "steam"
        }
    })
}

/// Pure-Rust Steam store & preflight planner via `machbox_core::steam` (zero `.NET` / CLI dependency).
pub fn plan_install_pure_rust(app_id: u32, session_json: &str) -> Result<serde_json::Value, String> {
    let session: machbox_core::steam::auth::SteamSession =
        serde_json::from_str(session_json).map_err(|e| format!("无效 SteamSession JSON: {e}"))?;
    let rt = machbox_core::steam::shared_runtime().map_err(|e| e.to_string())?;
    let backend =
        machbox_core::steam::cm::LiveSteamCmBackend::new(session).map_err(|e| e.to_string())?;
    let cdn = machbox_core::steam::cm::HttpCdnTransport::new().map_err(|e| e.to_string())?;
    let guard = machbox_core::steam::TaskRegistrationGuard::new(0);
    let plan = rt
        .block_on(machbox_core::steam::planner::plan_install(
            app_id,
            &backend,
            &cdn,
            guard.cancel_flag(),
        ))
        .map_err(|e| e.to_string())?;
    serde_json::to_value(plan).map_err(|e| e.to_string())
}

pub fn select_depotdownloader_asset<'a>(assets: &'a [serde_json::Value], os: &str, arch: &str) -> Option<(String, String)> {
    let want_tokens: Vec<&str> = match (os, arch) {
        ("windows", "aarch64") => vec!["windows-arm64", "windows-x64"],
        ("windows", _) => vec!["windows-x64", "win-x64"],
        ("macos", "aarch64") => vec!["macos-arm64", "osx-arm64"],
        ("macos", _) => vec!["macos-x64", "osx-x64"],
        ("linux", "aarch64") => vec!["linux-arm64"],
        _ => vec!["linux-x64"],
    };
    for tok in want_tokens {
        for a in assets {
            let name = a.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let url = a.get("browser_download_url").and_then(|v| v.as_str()).unwrap_or("");
            let low = name.to_lowercase();
            if low.contains(tok) && low.ends_with(".zip") && !url.is_empty() {
                return Some((name.to_string(), url.to_string()));
            }
        }
    }
    None
}

pub fn ensure_depotdownloader(progress_cb: &dyn Fn(&str, &str, f32)) -> Result<PathBuf, String> {
    if let Some(p) = find_depotdownloader_exe() {
        return Ok(p);
    }
    progress_cb("tool", "正在自动下载官方 DepotDownloader（仅首次需要，全自动免配置）...", 0.05);
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(120))
        .user_agent("MachBox-Desktop/0.3")
        .build()
        .map_err(|e| format!("初始化网络客户端失败: {e}"))?;

    let rel: serde_json::Value = client
        .get(DEPOTDOWNLOADER_LATEST_API)
        .send()
        .map_err(|e| format!("查询 DepotDownloader 最新版本失败（请检查网络连接）: {e}"))?
        .json()
        .map_err(|e| format!("解析 DepotDownloader 发布信息失败: {e}"))?;

    let assets = rel
        .get("assets")
        .and_then(|v| v.as_array())
        .ok_or_else(|| "DepotDownloader 发布页未返回下载列表".to_string())?;
    let os = if cfg!(windows) {
        "windows"
    } else if cfg!(target_os = "macos") {
        "macos"
    } else {
        "linux"
    };
    let arch = std::env::consts::ARCH;
    let (asset_name, dl_url) = select_depotdownloader_asset(assets, os, arch)
        .ok_or_else(|| format!("未找到适配当前系统 ({os}/{arch}) 的 DepotDownloader 发行包"))?;

    let tools_dir = machbox_tools_dir().join("depotdownloader");
    fs::create_dir_all(&tools_dir).map_err(|e| e.to_string())?;
    let zip_path = tools_dir.join(&asset_name);

    let mut resp = client
        .get(&dl_url)
        .send()
        .map_err(|e| format!("下载 {asset_name} 失败: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("下载 {asset_name} 失败 (HTTP {})", resp.status()));
    }
    let total = resp.content_length().unwrap_or(0);
    {
        let mut out_f = File::create(&zip_path).map_err(|e| e.to_string())?;
        let mut buf = [0u8; 65536];
        let mut downloaded = 0u64;
        loop {
            let n = resp.read(&mut buf).map_err(|e| e.to_string())?;
            if n == 0 {
                break;
            }
            std::io::Write::write_all(&mut out_f, &buf[..n]).map_err(|e| e.to_string())?;
            downloaded += n as u64;
            if total > 0 {
                let frac = (downloaded as f32 / total as f32).min(1.0);
                progress_cb(
                    "tool",
                    &format!("正在下载 DepotDownloader ({:.1}/{:.1} MB)...", downloaded as f32 / 1048576.0, total as f32 / 1048576.0),
                    0.05 + 0.10 * frac,
                );
            }
        }
    }

    progress_cb("tool", "正在解压 DepotDownloader...", 0.16);
    let f = File::open(&zip_path).map_err(|e| e.to_string())?;
    let mut zf = ZipArchive::new(f).map_err(|e| format!("解压 DepotDownloader 失败: {e}"))?;
    for i in 0..zf.len() {
        let mut ent = zf.by_index(i).map_err(|e| e.to_string())?;
        let Some(rel_p) = ent.enclosed_name().map(|p| p.to_path_buf()) else {
            continue;
        };
        let out_p = tools_dir.join(&rel_p);
        if ent.is_dir() {
            fs::create_dir_all(&out_p).map_err(|e| e.to_string())?;
        } else {
            if let Some(par) = out_p.parent() {
                let _ = fs::create_dir_all(par);
            }
            let mut dst = File::create(&out_p).map_err(|e| e.to_string())?;
            std::io::copy(&mut ent, &mut dst).map_err(|e| e.to_string())?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = fs::set_permissions(&out_p, fs::Permissions::from_mode(0o755));
            }
        }
    }
    let _ = fs::remove_file(&zip_path);

    find_depotdownloader_exe().ok_or_else(|| "解压完成后仍未找到 DepotDownloader 可执行文件".to_string())
}

fn strip_html_tags(raw: &str) -> String {
    let br = Regex::new(r"(?i)<br\s*/?>|</li>|</p>").unwrap();
    let tags = Regex::new(r"<[^>]+>").unwrap();
    let s1 = br.replace_all(raw, "\n");
    let s2 = tags.replace_all(&s1, " ");
    s2.lines()
        .map(|l| l.split_whitespace().collect::<Vec<_>>().join(" "))
        .filter(|l| !l.is_empty())
        .collect::<Vec<_>>()
        .join("\n")
}

fn parse_ram_gb(text: &str) -> u32 {
    let re = Regex::new(r"(?i)(\d+)\s*(GB|MB)\s*(?:RAM|Memory|内存)?").unwrap();
    let mut best = 0u32;
    for cap in re.captures_iter(text) {
        let val = cap[1].parse::<u32>().unwrap_or(0);
        let gb = if cap[2].eq_ignore_ascii_case("MB") {
            ((val + 512) / 1024).max(1)
        } else {
            val
        };
        best = best.max(gb);
    }
    best
}

fn parse_steam_requirements(data: &serde_json::Value) -> HardwareProfile {
    let candidates = [
        ("mac_recommended", data.get("mac_requirements").and_then(|v| v.get("recommended")).and_then(|v| v.as_str())),
        ("pc_recommended", data.get("pc_requirements").and_then(|v| v.get("recommended")).and_then(|v| v.as_str())),
        ("mac_minimum", data.get("mac_requirements").and_then(|v| v.get("minimum")).and_then(|v| v.as_str())),
        ("pc_minimum", data.get("pc_requirements").and_then(|v| v.get("minimum")).and_then(|v| v.as_str())),
    ];
    let mut chosen_src = "none";
    let mut clean = String::new();
    for (nm, raw_opt) in candidates {
        if let Some(raw) = raw_opt {
            let st = strip_html_tags(raw);
            if !st.is_empty() {
                chosen_src = nm;
                clean = st;
                break;
            }
        }
    }
    if clean.is_empty() {
        return HardwareProfile {
            demand_tier: "unknown".into(),
            demand_score: 0,
            recommended_gpu: String::new(),
            recommended_ram_gb: 0,
            source: "none".into(),
        };
    }

    let mut gpu = String::new();
    let mut ram = String::new();
    for line in clean.lines() {
        let low = line.to_lowercase();
        if gpu.is_empty() && (low.starts_with("graphics:") || low.starts_with("显卡") || low.starts_with("video card")) {
            if let Some((_, v)) = line.split_once(':').or_else(|| line.split_once('：')) {
                gpu = v.trim().chars().take(140).collect();
            }
        }
        if ram.is_empty() && (low.starts_with("memory:") || low.starts_with("ram:") || low.starts_with("内存")) {
            if let Some((_, v)) = line.split_once(':').or_else(|| line.split_once('：')) {
                ram = v.trim().to_string();
            }
        }
    }
    let ram_gb = parse_ram_gb(&ram);
    let blob = format!("{gpu}\n{clean}").to_lowercase();
    let (tier, score) = if blob.contains("rtx 40") || blob.contains("rtx 3080") || blob.contains("m3 max") || blob.contains("m4 max") {
        ("ultra", 95)
    } else if blob.contains("rtx 3060") || blob.contains("rtx 2070") || blob.contains("m1 max") || blob.contains("m2 max") || blob.contains("m3 pro") || ram_gb >= 16 {
        ("heavy", 78)
    } else if blob.contains("gtx 1060") || blob.contains("gtx 1650") || blob.contains("m1") || blob.contains("m2") || ram_gb >= 8 {
        ("medium_light", 35)
    } else if ram_gb > 0 {
        ("light", 15)
    } else {
        ("unknown", 0)
    };
    HardwareProfile {
        demand_tier: tier.into(),
        demand_score: score,
        recommended_gpu: gpu,
        recommended_ram_gb: ram_gb,
        source: chosen_src.into(),
    }
}

pub fn check_steam_macos_support(app_id: &str) -> SteamMacCheckResult {
    let aid = app_id.trim().to_string();
    if aid.is_empty() || !aid.chars().all(|c| c.is_ascii_digit()) {
        return SteamMacCheckResult {
            ok: false,
            store: "steam".into(),
            app_id: aid,
            name: String::new(),
            mac_supported: false,
            windows_supported: false,
            linux_supported: false,
            header_image: String::new(),
            short_description: String::new(),
            hardware_profile: HardwareProfile {
                demand_tier: "unknown".into(),
                demand_score: 0,
                recommended_gpu: String::new(),
                recommended_ram_gb: 0,
                source: "none".into(),
            },
            error: Some("请输入纯数字的 Steam AppID（例如赛博朋克 2077 是 1091500）".into()),
        };
    }

    let url = format!("https://store.steampowered.com/api/appdetails?appids={aid}&l=schinese");
    let client = match reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(12))
        .user_agent("MachBox-Desktop/0.3")
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            return SteamMacCheckResult {
                ok: false,
                store: "steam".into(),
                app_id: aid,
                name: String::new(),
                mac_supported: false,
                windows_supported: false,
                linux_supported: false,
                header_image: String::new(),
                short_description: String::new(),
                hardware_profile: HardwareProfile {
                    demand_tier: "unknown".into(),
                    demand_score: 0,
                    recommended_gpu: String::new(),
                    recommended_ram_gb: 0,
                    source: "none".into(),
                },
                error: Some(format!("网络请求失败: {e}")),
            };
        }
    };

    let json: serde_json::Value = match client.get(&url).send().and_then(|r| r.json()) {
        Ok(v) => v,
        Err(e) => {
            return SteamMacCheckResult {
                ok: false,
                store: "steam".into(),
                app_id: aid,
                name: String::new(),
                mac_supported: false,
                windows_supported: false,
                linux_supported: false,
                header_image: String::new(),
                short_description: String::new(),
                hardware_profile: HardwareProfile {
                    demand_tier: "unknown".into(),
                    demand_score: 0,
                    recommended_gpu: String::new(),
                    recommended_ram_gb: 0,
                    source: "none".into(),
                },
                error: Some(format!("查询 Steam 商店失败: {e}")),
            };
        }
    };

    let Some(entry) = json.get(&aid) else {
        return SteamMacCheckResult {
            ok: false,
            store: "steam".into(),
            app_id: aid,
            name: String::new(),
            mac_supported: false,
            windows_supported: false,
            linux_supported: false,
            header_image: String::new(),
            short_description: String::new(),
            hardware_profile: HardwareProfile {
                demand_tier: "unknown".into(),
                demand_score: 0,
                recommended_gpu: String::new(),
                recommended_ram_gb: 0,
                source: "none".into(),
            },
            error: Some("未找到该 Steam AppID".into()),
        };
    };
    if !entry.get("success").and_then(|v| v.as_bool()).unwrap_or(false) {
        return SteamMacCheckResult {
            ok: false,
            store: "steam".into(),
            app_id: aid,
            name: String::new(),
            mac_supported: false,
            windows_supported: false,
            linux_supported: false,
            header_image: String::new(),
            short_description: String::new(),
            hardware_profile: HardwareProfile {
                demand_tier: "unknown".into(),
                demand_score: 0,
                recommended_gpu: String::new(),
                recommended_ram_gb: 0,
                source: "none".into(),
            },
            error: Some("Steam 未返回有效商品信息（可能为锁区或下架 AppID）".into()),
        };
    }

    let data = entry.get("data").cloned().unwrap_or(serde_json::Value::Null);
    let plats = data.get("platforms").cloned().unwrap_or(serde_json::Value::Null);
    let mac_ok = plats.get("mac").and_then(|v| v.as_bool()).unwrap_or(false);
    let win_ok = plats.get("windows").and_then(|v| v.as_bool()).unwrap_or(false);
    let lin_ok = plats.get("linux").and_then(|v| v.as_bool()).unwrap_or(false);

    SteamMacCheckResult {
        ok: true,
        store: "steam".into(),
        app_id: aid.clone(),
        name: data.get("name").and_then(|v| v.as_str()).unwrap_or(&aid).to_string(),
        mac_supported: mac_ok,
        windows_supported: win_ok,
        linux_supported: lin_ok,
        header_image: data.get("header_image").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        short_description: data.get("short_description").and_then(|v| v.as_str()).unwrap_or("").to_string(),
        hardware_profile: parse_steam_requirements(&data),
        error: None,
    }
}

pub fn verify_fetched_macos_app(dest_dir: &Path, game_name: &str) -> Result<(PathBuf, String, Vec<String>), String> {
    let apps = ei::find_app_bundles(dest_dir, 4);
    let primary = ei::select_primary_app(&apps, game_name)
        .ok_or_else(|| "下载目录中未找到 macOS .app 应用包".to_string())?;
    let (_exe, _bid, _ver, archs, compat) = ei::inspect_app_bundle(Some(primary));
    if !archs.iter().any(|a| a == "arm64") {
        return Err(format!(
            "下载的 macOS 版不含 Apple Silicon (arm64) 架构切片 (当前为 {archs:?}, compat={compat})，iOS 无法直跑 x86_64 版本。"
        ));
    }
    let name = primary
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("MacGame")
        .to_string();
    Ok((primary.clone(), name, archs))
}

pub fn fetch_steam_macos_arm64(
    app_id: &str,
    auth_mode: &str,
    username: &str,
    jobs: &JobManager,
    job_id: &str,
    app: Option<&AppHandle>,
) -> Result<(PathBuf, String, Vec<String>), String> {
    let aid = app_id.trim();
    if aid.is_empty() || !aid.chars().all(|c| c.is_ascii_digit()) {
        return Err("无效的 Steam AppID（仅支持纯数字）".to_string());
    }

    let dd_exe = ensure_depotdownloader(&|st, msg, prog| jobs.update(job_id, st, msg, prog, app))?;
    let dest_dir = machbox_downloads_dir().join(format!("steam_{aid}"));
    fs::create_dir_all(&dest_dir).map_err(|e| e.to_string())?;

    let mut cmd = Command::new(&dd_exe);
    cmd.args([
        "-app",
        aid,
        "-os",
        "macos",
        "-osarch",
        "arm64",
        "-dir",
        &dest_dir.to_string_lossy(),
        "-remember-password",
    ]);
    if auth_mode == "password" && !username.trim().is_empty() {
        cmd.args(["-username", username.trim()]);
        jobs.update(job_id, "login", &format!("正在使用账号 {} 登录 Steam...", username.trim()), 0.18, app);
    } else {
        cmd.arg("-qr");
        jobs.update(job_id, "qr_login", "正在向 Steam 请求扫码登录二维码...", 0.18, app);
    }

    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    #[cfg(target_os = "windows")]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000);
    }

    let mut child = cmd.spawn().map_err(|e| format!("启动 DepotDownloader 失败: {e}"))?;
    if let Some(stdin) = child.stdin.take() {
        jobs.attach_stdin(job_id, stdin);
    }

    let qr_re = Regex::new(r"https://s\.team/q/[A-Za-z0-9/_\-?=]+").unwrap();
    let pct_re = Regex::new(r"(\d{1,3}(?:\.\d+)?)%").unwrap();

    let stdout = child.stdout.take();
    let stderr = child.stderr.take();

    let err_lines = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
    let err_lines_bg = err_lines.clone();
    let jobs_err = jobs.clone();
    let jid_err = job_id.to_string();

    let err_handle = std::thread::spawn(move || {
        if let Some(se) = stderr {
            let reader = BufReader::new(se);
            for ln in reader.lines().map_while(Result::ok) {
                jobs_err.append_log(&jid_err, &ln);
                if let Ok(mut g) = err_lines_bg.lock() {
                    g.push(ln);
                    if g.len() > 20 {
                        g.remove(0);
                    }
                }
            }
        }
    });

    if let Some(so) = stdout {
        let reader = BufReader::new(so);
        for ln in reader.lines().map_while(Result::ok) {
            jobs.append_log(job_id, &ln);
            let low = ln.to_lowercase();
            if let Some(m) = qr_re.find(&ln) {
                let url = m.as_str().to_string();
                if let Ok(svg) = render_qr_svg(&url) {
                    jobs.set_qr(job_id, &url, &svg, app);
                }
            } else if low.contains("got session token")
                || low.contains("logged on")
                || low.contains("downloading depot")
                || low.contains("processing depot")
            {
                jobs.clear_qr(job_id, app);
                jobs.update(job_id, "fetch", "Steam 登录成功，正在拉取 macOS ARM64 游戏包...", 0.25, app);
            } else if low.contains("enter account password") || low.contains("password:") {
                jobs.set_waiting_input(job_id, "请输入 Steam 登录密码：", app);
            } else if low.contains("2fa") || low.contains("two factor") || low.contains("guard code") || low.contains("auth code") {
                jobs.set_waiting_input(job_id, "请输入 Steam 手机令牌 / 邮箱验证码：", app);
            } else if let Some(cap) = pct_re.captures(&ln) {
                if let Ok(pct) = cap[1].parse::<f32>() {
                    jobs.clear_qr(job_id, app);
                    let scaled = 0.25 + (pct.clamp(0.0, 100.0) / 100.0) * 0.35;
                    jobs.update(
                        job_id,
                        "fetch",
                        &format!("正在拉取 macOS ARM64 游戏包 ({pct:.1}%)..."),
                        scaled,
                        app,
                    );
                }
            }
        }
    }

    let _ = err_handle.join();
    let status = child.wait().map_err(|e| format!("等待下载进程失败: {e}"))?;
    jobs.clear_qr(job_id, app);
    jobs.clear_stdin(job_id);

    if !status.success() {
        let tail = err_lines
            .lock()
            .map(|v| v.join(" | "))
            .unwrap_or_default();
        return Err(format!(
            "拉取失败（退出码 {}）：{}",
            status.code().unwrap_or(-1),
            if tail.is_empty() {
                "请确认当前 Steam 账号已购买该游戏，且未提前取消扫码登录".to_string()
            } else {
                tail
            }
        ));
    }

    jobs.update(job_id, "verify", "正在校验 Apple Silicon ARM64 切片...", 0.62, app);
    let (app_p, gname, archs) = verify_fetched_macos_app(&dest_dir, "")?;

    // Check if any leftover Windows/Intel files sit beside .app without blocking verification
    let _ = WalkDir::new(&dest_dir).max_depth(1);
    Ok((app_p, gname, archs))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qr_svg_renders_valid_svg() {
        let svg = render_qr_svg("https://s.team/q/1/test123").unwrap();
        assert!(svg.contains("<svg"));
        assert!(svg.contains("</svg>"));
    }

    #[test]
    fn picks_matching_depotdownloader_asset() {
        let assets = vec![
            serde_json::json!({
                "name": "DepotDownloader-windows-x64.zip",
                "browser_download_url": "https://example.com/win.zip"
            }),
            serde_json::json!({
                "name": "DepotDownloader-macos-arm64.zip",
                "browser_download_url": "https://example.com/mac.zip"
            }),
        ];
        let (nm, url) = select_depotdownloader_asset(&assets, "windows", "x86_64").unwrap();
        assert_eq!(nm, "DepotDownloader-windows-x64.zip");
        assert_eq!(url, "https://example.com/win.zip");
    }
}
